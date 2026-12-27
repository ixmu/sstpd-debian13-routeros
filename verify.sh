#!/usr/bin/env bash
# verify.sh — SSTP(SSTPD) 服务端自检；只读，不修改任何配置。
# 用法: sudo bash verify.sh          (加 -x 看细节: sudo bash -x verify.sh)
set -uo pipefail
INI=/etc/sstpd/sstpd.ini
MAP=/etc/sstpd/routes.map
NFT_TABLE="inet sstpd"
P=0; W=0; F=0
ok(){   printf '  \033[1;32mPASS\033[0m %s\n' "$*"; P=$((P+1)); }
warn(){ printf '  \033[1;33mWARN\033[0m %s\n' "$*"; W=$((W+1)); }
bad(){  printf '  \033[1;31mFAIL\033[0m %s\n' "$*"; F=$((F+1)); }
info(){ printf '       %s\n' "$*"; }
sec(){  printf '\n\033[1m── %s ──\033[0m\n' "$*"; }
inival(){ awk -F= -v k="$1" '$1~"^[ \t]*"k"[ \t]*$"{gsub(/^[ \t]+|[ \t]+$/,"",$2);print $2;exit}' "$INI" 2>/dev/null; }

[ "$EUID" -eq 0 ] || { echo "请用 root 运行"; exit 1; }
[ -r "$INI" ] || { echo "找不到 $INI，先跑 install-sstpd.sh"; exit 1; }

PORT=$(inival listen_port); PORT=${PORT:-443}
ADDR=$(inival listen);     ADDR=${ADDR:-0.0.0.0}
POOL=$(inival remote);     POOL=${POOL:-?}
LOCAL=$(inival local);     LOCAL=${LOCAL:-?}
CRT=$(inival pem_cert);    KEY=$(inival pem_key)

sec "1. 服务与监听"
systemctl is-active --quiet sstpd && ok "sstpd.service active (enabled=$(systemctl is-enabled sstpd 2>/dev/null))" || bad "sstpd.service 未运行; 看: journalctl -u sstpd -n 50"
if systemctl is-active --quiet sstpd-firewall; then ok "sstpd-firewall.service active"; else warn "sstpd-firewall.service 未运行(ENABLE_FW=0? 自建防火墙?)"; fi
L=$(ss -tlnpH "sport = :$PORT" 2>/dev/null)
if grep -q sstpd <<<"$L"; then ok "$ADDR:$PORT 由 sstpd 监听"; else bad "$PORT 上没有 sstpd 监听：${L:-（无进程）}"; fi
if [ -n "$ADDR" ] && [ "$ADDR" != "0.0.0.0" ]; then
    ip -4 addr show | grep -qF "$ADDR " && ok "监听地址 $ADDR 属于本机" || bad "监听地址 $ADDR 不在本机任何接口上"
fi

sec "2. TLS 证书"
if [ -f "$CRT" ] && [ -f "$KEY" ]; then
    ok "证书 $CRT / 私钥 $KEY 都存在"
    MODE=$(stat -c %a "$KEY"); [ "$MODE" = 600 ] || [ "$MODE" = 640 ] && ok "私钥权限 $MODE" || warn "私钥权限 $MODE（建议 600）"
    SUBJECT=$(openssl x509 -in "$CRT" -noout -subject 2>/dev/null); ISSUER=$(openssl x509 -in "$CRT" -noout -issuer 2>/dev/null)
    info "subject: ${SUBJECT#subject=}"; info "issuer : ${ISSUER#issuer=}"
    info "SAN    : $(openssl x509 -in "$CRT" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr -d ' ' | tr '\n' ' ')"
    info "链张数 : $(openssl crl2pkcs7 -nocrl -certfile "$CRT" 2>/dev/null | openssl pkcs7 -print_certs -noout 2>/dev/null | grep -c '^subject')"
    info "指纹   : $(openssl x509 -in "$CRT" -noout -fingerprint -sha256 | sed 's/.*=//')"
    if openssl x509 -in "$CRT" -checkend 0 >/dev/null 2>&1; then ok "证书未过期"; else bad "证书已过期"; fi
    if openssl x509 -in "$CRT" -checkend $((86400*21)) >/dev/null 2>&1; then ok "剩余有效期 > 21 天 ($(openssl x509 -in "$CRT" -noout -enddate | cut -d= -f2))"
    else warn "21 天内到期: $(openssl x509 -in "$CRT" -noout -enddate | cut -d= -f2) → 续期后 systemctl restart sstpd"; fi
    # fullchain 里有多张证书，只取第一段(叶子)；公钥比较要 -pubin
    CM=$(awk '/BEGIN CERT/{n++} n>1{exit} {print}' "$CRT" | openssl x509 -noout -pubkey 2>/dev/null \
         | openssl pkey -pubin -pubout -outform DER 2>/dev/null | sha256sum | cut -c1-16)
    KM=$(openssl pkey -in "$KEY" -pubout -outform DER 2>/dev/null | sha256sum | cut -c1-16)
    if [ -n "$CM" ] && [ "$CM" = "$KM" ]; then ok "证书与私钥的公钥一致"
    else bad "证书与私钥不匹配（cert=$CM key=$KM）→ sstpd 会起不来或握手失败"; fi
else
    bad "证书或私钥缺失: $CRT / $KEY"
fi
if timeout 3 bash -c "exec 3<>/dev/tcp/127.0.0.1/$PORT" 2>/dev/null; then
    ok "本机 TCP/$PORT 可连接（注意: 不要用 HTTP GET 做健康检查，SSTP 不是 HTTP 服务）"
else
    bad "本机 TCP/$PORT 连不上"
fi
PLUGIN=$(ls /usr/lib/pppd/*/sstp-pppd-plugin.so 2>/dev/null | head -1)
if [ -n "$PLUGIN" ]; then
    warn "存在 $PLUGIN → sstpd 会启用 Crypto Binding；实测 RouterOS/Linux(sstpc) 客户端可能因此 ABORT(status 8)"
    info "关闭: mv $PLUGIN ${PLUGIN}.disabled && systemctl restart sstpd（服务端不需要 sstp-client 这个包）"
else
    ok "未发现 sstp-pppd-plugin.so（Crypto Binding 关闭，客户端兼容性最好）"
fi


# ---- 证书路径登记 / 自动续期生效链路（deploy-cert.sh）----
ENVF=/etc/sstpd/cert-path.env
if [ -r "$ENVF" ]; then
    ok "证书路径已登记: $ENVF（续期工具直接写这个固定路径即可）"
    EC=$(awk -F= '/^SSTP_CERT=/{print $2}' "$ENVF"); EK=$(awk -F= '/^SSTP_KEY=/{print $2}' "$ENVF")
    EH=$(awk -F= '/^SSTP_HOSTNAME=/{print $2}' "$ENVF")
    if [ "$EC" = "$CRT" ] && [ "$EK" = "$KEY" ]; then ok "登记路径与 sstpd.ini 一致: $EC"
    else bad "登记路径($EC | $EK) 与 sstpd.ini($CRT | $KEY) 不一致 → 重跑 install-sstpd.sh"; fi
    [ -n "$EH" ] && ok "会校验证书 SAN 含域名: $EH" || warn "未登记 SSTP_HOSTNAME → 不校验 SAN"
else
    warn "缺少 $ENVF：deploy-cert.sh 无法工作（重跑 install-sstpd.sh 生成）"
fi
if [ -x /usr/local/bin/sstpd-deploy-cert ]; then
    ok "/usr/local/bin/sstpd-deploy-cert 已安装"
    if /usr/local/bin/sstpd-deploy-cert check >/tmp/sstpd-dc-check.out 2>&1; then
        ok "deploy-cert check：叶子/链序/私钥匹配/SAN 全部通过"
    else
        bad "deploy-cert check 失败: $(tr -d '\r' < /tmp/sstpd-dc-check.out | sed 's/\x1b\[[0-9;]*m//g' | grep -v '^$' | head -3 | tr '\n' ' ')"
    fi
    info "$(for f in '剩余天数' '已部署' '自动生效'; do /usr/local/bin/sstpd-deploy-cert status 2>/dev/null | grep "^$f" | sed 's/^/        /'; done)"
else
    warn "未安装 sstpd-deploy-cert（CERT_AUTO_RELOAD=0）→ 换证书要手工 systemctl restart sstpd"
fi
for u in sstpd-cert.path sstpd-cert.timer; do
    st=$(systemctl is-enabled "$u" 2>/dev/null || echo '-')
    case "$st" in
        enabled) ok "$u enabled/$(systemctl is-active "$u" 2>/dev/null)";;
        -|"")    warn "$u 不存在：续期后不会自动生效";;
        *)       warn "$u 状态=$st（修: systemctl enable --now $u）";;
    esac
done
DEPLOYED=$(awk '{print $1; exit}' /var/lib/sstpd/cert-deployed.fpr 2>/dev/null)
NOWFP=$(awk '/BEGIN CERT/{n++} n>1{exit}{print}' "$CRT" 2>/dev/null | openssl x509 -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//')
if [ -z "$DEPLOYED" ]; then
    warn "无已部署指纹（/var/lib/sstpd/cert-deployed.fpr）→ 下次 reload 会多重启一次"
elif [ "$DEPLOYED" = "$NOWFP" ]; then
    ok "运行中的证书与磁盘文件一致"
else
    warn "磁盘证书 != 已生效指纹 → /usr/local/bin/sstpd-deploy-cert reload（或等 path/timer 触发）"
fi

sec "3. pppd 选项与账号"
O=/etc/ppp/options.sstpd
grep -q '^\s*require-mschap-v2' "$O" && ok "只允许 MS-CHAPv2（RouterOS 必需）" || bad "$O 缺 require-mschap-v2"
grep -q '^\s*refuse-eap' "$O" && ok "已拒绝 EAP" || warn "未 refuse-eap"
grep -qE '^\s*max-configs' "$O" && bad "出现 max-configs：ppp 2.5.2 不认识该选项，pppd 会直接退出（应写 lcp-max-configure）" || ok "无非法选项 max-configs"
grep -qE '^\s*nodefaultroute' "$O" && ok "nodefaultroute（不会污染服务端默认路由）" || warn "未设 nodefaultroute"
info "mtu/mru: $(awk '$1=="mtu"{print $2}' "$O")/$(awk '$1=="mru"{print $2}' "$O")   dns: $(awk '$1=="ms-dns"{printf "%s ",$2}' "$O")"
S=/etc/ppp/chap-secrets
if [ -s "$S" ]; then
    [ "$(stat -c %a "$S")" = 600 ] && ok "$S 权限 600" || warn "$S 权限 $(stat -c %a "$S")（建议 600）"
    grep -vE '^\s*#|^\s*$' "$S" | awk '{gsub(/"/,"",$1);print "    接入账号: "$1}'
else
    warn "$S 为空，没有可拨入的账号"
fi

sec "4. 回程路由 / 免 NAT 集合"
if [ -r "$MAP" ]; then
    ENT=$(grep -cvE '^\s*#|^\s*$' "$MAP"); info "$MAP 条目数: $ENT"
    python3 - "$MAP" <<'PY' || F=$((F+1))
import ipaddress, sys
bad = []
for line in open(sys.argv[1]):
    line = line.strip()
    if not line or line.startswith("#") or "=" not in line:
        continue
    user, nets = line.split("=", 1)
    for n in nets.replace(",", " ").split():
        try:
            ipaddress.ip_network(n)
        except ValueError:
            bad.append(f"{user}: {n}")
if bad:
    print("  \033[1;31mFAIL\033[0m routes.map 里这些不是合法网段: " + ", ".join(bad)); sys.exit(1)
print("  \033[1;32mPASS\033[0m routes.map 网段格式合法")
sys.exit(0)
PY
else
    warn "$MAP 不存在：多站点内网互通需要它"
fi
if nft list set $NFT_TABLE site_nets >/dev/null 2>&1; then
    info "site_nets: $(nft list set $NFT_TABLE site_nets | tr -s ' \t' ' ' | sed -n 's/.*elements = \(.*\)/\1/p')"
    while read -r net; do
        if nft get element $NFT_TABLE site_nets "{ $net }" >/dev/null 2>&1; then
            ok "site_nets 覆盖 $net"
        else
            warn "site_nets 缺 $net（隧道重连时由 ip-up.d 自动补；或手动 nft add element $NFT_TABLE site_nets \"{ $net }\"）"
        fi
    done < <(grep -vE '^\s*#|^\s*$' "$MAP" 2>/dev/null | cut -d= -f2- | tr ',' ' ' | tr -s ' ' '\n' | grep -E '/' | sort -u)
else
    warn "nft 集合 $NFT_TABLE site_nets 不存在（ENABLE_FW=0/MASQ=0? 那样内网互访会被 SNAT）"
fi
if [ "$(cat /proc/sys/net/ipv4/ip_forward)" = 1 ]; then ok "net.ipv4.ip_forward=1"; else bad "ip_forward=0，跨站点流量不通"; fi
grep -q 'net.ipv4.ip_forward = 1' /etc/sysctl.d/99-sstpd.conf 2>/dev/null && ok "重启后仍生效(/etc/sysctl.d/99-sstpd.conf)" || warn "缺少 sysctl 持久化文件"

sec "5. 当前隧道"
PPP=$(ip -o addr show scope global | awk '$2 ~ /^ppp[0-9]+$/ && $3=="inet"{printf "%s=%s ",$2,$4}')
if [ -n "$PPP" ]; then ok "在线隧道: $PPP"
else info "当前没有已建立的隧道（正常：等客户端拨入）"; fi
for net in $(grep -vE '^\s*#|^\s*$' "$MAP" 2>/dev/null | cut -d= -f2- | tr ',' ' ' | tr -s ' ' '\n' | grep -E '/'); do
    R=$(ip route show "$net" 2>/dev/null)
    if [ -n "$R" ]; then
        case "$R" in *"dev ppp"*) ok "站点网段 $net 已指向隧道: $R";; *) warn "$net 的路由不是隧道接口: $R";; esac
    else
        info "$net 暂无路由（对端未连接，或该用户没拨上来）"
    fi
done

sec "6. 防火墙与 MSS"
nft list table $NFT_TABLE >/dev/null 2>&1 && { ok "nft 表 $NFT_TABLE 已加载"; nft list chain $NFT_TABLE mss_clamp 2>/dev/null | grep -q 'maxseg size set rt mtu' && ok "MSS 钳制规则就位" || warn "没找到 MSS 钳制规则（写 maxseg size set rt mtu，不是 rt MSS）"; } || warn "nft 表 $NFT_TABLE 不存在"
info "本机出接口: $(ip -4 -o route get 1.1.1.1 2>/dev/null | tr ' ' '\n' | awk '/^dev$/{getline;print;exit}')"
info "本机内网地址: $(ip -o addr show scope global | awk '$3=="inet" && $2!~/^ppp[0-9]+$/{printf "%s=%s ",$2,$4}')"
if ip -4 -o addr show scope global | grep -qE "inet [0-9.]+/32"; then
    warn "检测到 /32 公网直连地址：SSTP 客户端要能连到 $PORT，需确认域名解析到的地址确有到本机的 TCP/$PORT 通路"
fi

sec "7. 最近 10 分钟日志特征"
J=$(journalctl -u sstpd --since "-10 min" --no-pager -o cat 2>/dev/null)
cnt(){ grep -ciE "$1" <<<"$J"; }
for pat in 'failed CHAP authentication' 'Crypto Binding is invalid' 'SSTP ABORT' 'pppd exited with code ([1-9]|1[0-5789])$' "SSL_ERROR|sslv3 alert"; do
    n=$(cnt "$pat"); [ "$n" != 0 ] && { warn "日志里出现 ${n} 次: $pat"; }
done
grep -qiE 'failed CHAP' <<<"$J" && info "口令/用户名不匹配 → 核对 /etc/ppp/chap-secrets 与客户端 user/password（注意 domain 留空）"
grep -qiE 'Crypto Binding' <<<"$J" && info "见第 2 节：移走 sstp-pppd-plugin.so 后 systemctl restart sstpd"
[ "$F" = 0 ] && [ "$W" = 0 ] && ok "近 10 分钟无异常日志"
grep -qE 'pppd exited with code ([1-9]|1[0-5789])$' <<<"$J" && info "pppd 非正常退出（16=客户端断开，属正常）多为 options.sstpd 含 pppd 不认识的选项：journalctl -u sstpd -n 80 看第一行报错"

sec "结论"
printf '  PASS=%d  WARN=%d  FAIL=%d\n' "$P" "$W" "$F"
echo "  下一步（RouterOS 侧，两端内网互通必需）:"
echo "    1) /ip route add dst-address=$POOL gateway=<sstp-client接口名>"
echo "    2) /ip route add dst-address=<服务端内网网段> gateway=<sstp-client接口名>"
echo "    3) 把该接口加入 /interface list（LAN），否则默认防火墙会丢弃隧道来包"
echo "    4) 服务端站点的路由器上加 <对端站点网段> -> 本机内网地址 的静态路由"
echo "       (本机内网地址: $(ip -o addr show scope global | awk '$3=="inet" && $2!~/^ppp[0-9]+$/{print $4; exit}'))"
[ "$F" -gt 0 ] && exit 1 || exit 0
