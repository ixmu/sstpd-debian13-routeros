#!/usr/bin/env bash
#
# install-sstpd.sh — Debian 13 (trixie) SSTP VPN 服务端一键部署
#   服务端 : sstpd (PyPI: sstp-server 0.7.x, github.com/sorz/sstp-server, MIT)
#   PPP 层 : 发行版 pppd（Debian 13: ppp 2.5.2）
#   防火墙 : nftables 表 inet sstpd
#
# 用法:
#   # A) 已有域名证书（推荐）：证书路径由你手工指定，脚本原地引用、不复制不改权限，
#   #    并把路径登记到 /etc/sstpd/cert-path.env；以后 ACME 续期直接往这两个文件写就行，
#   #    sstpd-cert.path/timer 会校验通过后自动重启生效（见 deploy-cert.sh）。
#   sudo TLS_CERT=/etc/sstpd/certs/fullchain.pem TLS_KEY=/etc/sstpd/certs/privkey.pem \
#        CLIENT_USERS="ros1:Pwd1 ros2:Pwd2" bash install-sstpd.sh
#
#   # A2) 证书在别处（例如 /root/sstp/cert 或 /etc/letsencrypt/live/xx），先登记再用：
#   sudo bash deploy-cert.sh set --cert /root/sstp/cert/fullchain.pem --key /root/sstp/cert/privkey.key --host sstp.example.com
#
#   # B) 没有证书，自动生成自签（脚本会打印 SAN/指纹）
#   sudo CERT_CN=sstp.example.com CLIENT_USERS="ros1" bash install-sstpd.sh
#
#   # C) 换端口/网段
#   sudo LISTEN_PORT=4443 PPP_POOL=10.99.0.0/24 PPP_LOCAL=10.99.0.1 bash install-sstpd.sh
#
# 幂等：可反复执行；本脚本生成的文件带 managed-by 标记，覆盖他人文件前先备份。
set -euo pipefail

# ================================ CONFIG（均可用环境变量覆盖）================================
LISTEN_ADDR="${LISTEN_ADDR:-0.0.0.0}"        # sstpd 0.7.x 仅 AF_INET，IPv6 需自建 v4-mapped 监听
LISTEN_PORT="${LISTEN_PORT:-443}"            # SSTP 标准端口；冲突时改 4443 并在客户端指定 :4443
PPP_LOCAL="${PPP_LOCAL:-172.16.2.1}"      # 隧道内服务端地址（= 客户端网关）
PPP_POOL="${PPP_POOL:-172.16.2.0/24}"     # 客户端地址池，勿与任何已有网段重叠
PPP_RANGE="${PPP_RANGE:-}"                   # 可选: 172.16.2.10-172.16.2.50
PPP_DNS="${PPP_DNS:-223.5.5.5 8.8.8.8}"      # 下发给客户端的 DNS
PPP_MTU="${PPP_MTU:-1400}"                   # SSTP 承载开销大，别贪大
TLS_CERT="${TLS_CERT:-}"                     # 你的证书(含中间链)；留空则自签
TLS_KEY="${TLS_KEY:-}"                        # 你的私钥
CERT_CN="${CERT_CN:-sstp.example.com}"       # 自签用 CN/SAN
CERT_SAN="${CERT_SAN:-}"                      # 覆盖 SAN: "DNS:sstp.example.com,IP:203.0.113.10"
CERT_DAYS="${CERT_DAYS:-825}"
CERT_HOST="${CERT_HOST:-}"                    # 证书里必须出现的域名；留空=自动取证书 SAN 的第一条 DNS
CERT_AUTO_RELOAD="${CERT_AUTO_RELOAD:-1}"     # 1 = 装 deploy-cert.sh + 证书变更自动生效单元
CLIENT_USERS="${CLIENT_USERS:-ros1}"          # 空格分隔: "user" 或 "user:password"
MASQ="${MASQ:-1}"                             # 1 = 加载 SNAT 规则
KEEP_SOURCE="${KEEP_SOURCE:-1}"             # 1 = 内网之间不 NAT(需两端有回程路由)
                                              # 0 = 隧道来包全部 SNAT(免配回程路由, 但丢失真实源IP)
ENABLE_FW="${ENABLE_FW:-1}"                   # 0 = 不动防火墙，自己接管
# ============================================================================================

VENV=/opt/sstpd
CONF_DIR=/etc/sstpd
INI=$CONF_DIR/sstpd.ini
PPPOPT=/etc/ppp/options.sstpd
NFT=$CONF_DIR/sstpd.nft
NFT_TABLE="inet sstpd"
CERT_ENV=$CONF_DIR/cert-path.env
DEPLOY_BIN=/usr/local/bin/sstpd-deploy-cert
CERT_STATE=/var/lib/sstpd
SRC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd) || SRC_DIR=.
TAG="# managed-by: install-sstpd.sh"
TS=$(date +%Y%m%d-%H%M%S)
TMP=$(mktemp); trap 'rm -f "$TMP"' EXIT

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }
genpass(){ openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c 16; }
putf() {   # putf <mode> <dest> ；内容取自 $TMP
    local mode=$1 dest=$2
    if [ -e "$dest" ] && ! grep -qF "$TAG" "$dest" 2>/dev/null; then
        cp -a "$dest" "$dest.bak.$TS"; warn "$dest 非本脚本生成，已备份为 $dest.bak.$TS"
    fi
    install -m "$mode" "$TMP" "$dest"
}

[ "$EUID" -eq 0 ] || die "请用 root 运行: sudo bash $0"
. /etc/os-release 2>/dev/null || true
log "目标: ${PRETTY_NAME:-?}  内核 $(uname -r)  $(nproc) 核 / $(awk '/MemTotal/{printf "%.0fMB",$2/1024}' /proc/meminfo)"
ss -tlnH "sport = :$LISTEN_PORT" 2>/dev/null | grep -q . && {
    warn "端口 $LISTEN_PORT 已被占用（下方进程），sstpd 可能绑不上："; ss -tlnp "sport = :$LISTEN_PORT" || true; }

# 地址池与本机已有网段重叠是最常见的坑，先算一遍
if POOL="$PPP_POOL" python3 - <<'PYCHK'
import ipaddress, os, subprocess, sys
pool = ipaddress.ip_network(os.environ["POOL"], strict=False)
bad = []
out = subprocess.run(["ip", "-4", "-o", "addr", "show", "scope", "global"],
                     capture_output=True, text=True).stdout
for line in out.splitlines():
    parts = line.split()
    if len(parts) < 4:
        continue
    try:
        net = ipaddress.ip_network(parts[3], strict=False)
    except ValueError:
        continue
    if net.overlaps(pool) and net != pool:
        bad.append(f"{net} on {parts[-1]}")
if bad:
    print("OVERLAP: " + ", ".join(bad))
    sys.exit(1)
PYCHK
then :; else warn "地址池 $PPP_POOL 与本机已有网段重叠(见上)，客户端可能取不到可达地址"; fi
if ip route | awk '{print $1}' | grep -qx "$PPP_POOL"; then
    warn "路由表里已存在完全相同的 $PPP_POOL 条目，注意确认回程方向"
fi

# ---------------------------------- 1. 依赖 ----------------------------------
log "1/7 安装依赖 (ppp openssl python3-venv nftables)"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends ca-certificates ppp openssl python3-venv python3-pip nftables >/dev/null
# 注意：故意不装 sstp-client。见下方 crypto binding 检测。

# --------------------------------- 2. sstpd ----------------------------------
log "2/7 安装 sstpd 到 $VENV"
[ -x "$VENV/bin/python" ] || python3 -m venv "$VENV"
"$VENV/bin/python" -m pip install -q --upgrade pip wheel
if ! "$VENV/bin/python" -m pip install -q sstp-server 2>/tmp/sstp-pip.err; then
    warn "没有匹配的 wheel，回退源码编译（需要 gcc/python3-dev）"
    apt-get install -y --no-install-recommends build-essential python3-dev >/dev/null
    "$VENV/bin/python" -m pip install -q sstp-server || die "sstp-server 安装失败: $(tail -5 /tmp/sstp-pip.err)"
fi
VER=$("$VENV/bin/pip" show sstp-server | awk '/^Version/{print $2}')
[ -x "$VENV/bin/sstpd" ] || die "sstpd 可执行文件缺失"
log "sstp-server $VER   pppd: $(pppd --version 2>&1 | head -1)"

# ---------------------------------- 3. 证书 ----------------------------------
log "3/7 服务端证书"
mkdir -p "$CONF_DIR/certs"
CRT=${TLS_CERT:-$CONF_DIR/certs/sstpd.crt}
KEY=${TLS_KEY:-$CONF_DIR/certs/sstpd.key}
if [ -n "$TLS_CERT" ] || [ -n "$TLS_KEY" ]; then
    [ -n "$TLS_CERT" ] && [ -n "$TLS_KEY" ] || die "TLS_CERT 与 TLS_KEY 必须同时给出"
    [ -f "$CRT" ] && [ -f "$KEY" ] || die "找不到证书/私钥: $CRT $KEY"
    openssl x509 -in "$CRT" -noout >/dev/null 2>&1 || die "$CRT 不是可解析的 PEM 证书"
    openssl x509 -in "$CRT" -noout -checkkey 2>/dev/null 1>/dev/null || \
        openssl rsa -in "$KEY" -check >/dev/null 2>&1 || \
        openssl pkey  -in "$KEY" -check >/dev/null 2>&1 || warn "私钥与证书可能不匹配，请核对"
    log "使用外部证书: $CRT"
    GEN=0
else
    if [ -f "$CRT" ] && [ -f "$KEY" ]; then
        log "沿用已有自签证书 $CRT"; GEN=0
    else
        SAN="${CERT_SAN:-DNS:${CERT_CN},IP:127.0.0.1,IP:${PPP_LOCAL}}"
        openssl req -x509 -newkey rsa:3072 -sha256 -days "$CERT_DAYS" -nodes \
            -keyout "$KEY" -out "$CRT" -subj "/CN=${CERT_CN}" \
            -addext "subjectAltName=${SAN}" -addext "basicConstraints=critical,CA:TRUE" \
            -addext "keyUsage=digitalSignature,keyEncipherment,keyCertSign" \
            -addext "extendedKeyUsage=serverAuth" 2>/dev/null || die "openssl 生成证书失败"
        log "已生成自签证书 (SAN: ${SAN})；换成正式证书时用 TLS_CERT/TLS_KEY 重跑本脚本即可"; GEN=1
    fi
fi
if [ "$GEN" = "1" ]; then
    chmod 600 "$KEY"; chmod 644 "$CRT"
else
    KMODE=$(stat -c %a "$KEY" 2>/dev/null || echo '?')
    case "$KMODE" in 400|600|640) : ;; *) warn "私钥权限 $KMODE（建议 600）。脚本不会替你改你手工指定的文件";; esac
    log "外部证书：脚本原地引用 $CRT，不复制、不改权限、不改路径"
    case "$CRT" in /root/*|/home/*) warn "证书在 $CRT（属主目录常为 0700）。sstpd 以 root 运行能读；将来若改用非 root 用户跑要调整";; esac
fi
[ -n "$CERT_HOST" ] || CERT_HOST=$(openssl x509 -in "$CRT" -noout -ext subjectAltName 2>/dev/null \
    | tail -n +2 | tr -d ' ' | tr ',' '\n' | sed -n 's/^DNS://p' | head -1)
[ -n "$CERT_HOST" ] || CERT_HOST=$(openssl x509 -in "$CRT" -noout -subject 2>/dev/null | sed -n 's/.*CN *= *//p' | cut -d, -f1)
[ -n "$CERT_HOST" ] || CERT_HOST=$CERT_CN
SUBJ=$(openssl x509 -in "$CRT" -noout -subject | sed 's/^subject=//')
SANLINE=$(openssl x509 -in "$CRT" -noout -ext subjectAltName 2>/dev/null | tail -n +2 | tr -d ' ' | tr '\n' ';')
ISSUER=$(openssl x509 -in "$CRT" -noout -issuer | sed 's/^issuer=//')
EXP=$(openssl x509 -in "$CRT" -noout -enddate | sed 's/.*=//')
openssl x509 -checkend 0 >/dev/null 2>&1 < "$CRT" || warn "证书已过期或即将过期: $EXP"
SHA1=$(openssl x509 -in "$CRT" -noout -fingerprint -sha1 | sed 's/.*=//')
SHA256=$(openssl x509 -in "$CRT" -noout -fingerprint -sha256 | sed 's/.*=//')
CHAIN=$(openssl crl2pkcs7 -nocrl -certfile "$CRT" 2>/dev/null | openssl pkcs7 -print_certs -noout 2>/dev/null | grep -c '^subject' || echo 1)

cat > "$TMP" <<EOF
$TAG
# 证书/私钥的固定路径（你手工指定，便于 ACME/certbot 直接写入实现自动续期）
# 换证书: 覆盖这两个文件即可，sstpd-cert.path 校验通过后会 try-restart sstpd
# 手工生效: $DEPLOY_BIN reload    查看: $DEPLOY_BIN status
SSTP_CERT=$CRT
SSTP_KEY=$KEY
SSTP_HOSTNAME=$CERT_HOST
SSTP_RESTART_CMD=systemctl try-restart sstpd
EOF
putf 640 "$CERT_ENV"
log "证书路径已登记: $CRT / $KEY（校验域名 $CERT_HOST）"

# crypto binding：只要 sstp-pppd-plugin.so 存在，sstpd 就自动启用；实测部分客户端(含 RouterOS 一类
# 不带该扩展的实现)会因校验不过被服务端 ABORT(status 8)。所以这里检测并给出关闭手段。
PLUGIN=$(ls /usr/lib/pppd/*/sstp-pppd-plugin.so 2>/dev/null | head -1 || true)
if [ -n "$PLUGIN" ]; then
    warn "检测到 $PLUGIN（来自 sstp-client）→ sstpd 将启用 Crypto Binding。"
    warn "  实测: 客户端 CMAC 对不上时报 'Crypto Binding is invalid' 并 ABORT，RouterOS 客户端会连不上。"
    warn "  关闭: mv $PLUGIN ${PLUGIN}.disabled && systemctl restart sstpd"
fi

# ------------------------------ 4. pppd / 接入用户 ------------------------------
log "4/7 PPP 参数与接入用户"
{
    echo "$TAG"
    echo "# sstpd 为每条隧道拉起一个 pppd，本文件即其选项"
    echo "name sstpd"
    echo "# 只允许 MS-CHAPv2。Debian 13 的 ppp 包不含任何 EAP 插件，"
    echo "# 故 RouterOS 侧必须 allow=mschap2；Windows 原生 SSTP(强制 EAP) 见 README 扩展C"
    echo "refuse-eap"; echo "refuse-pap"; echo "refuse-chap"; echo "refuse-mschap"
    echo "require-mschap-v2"
    echo "auth"
    echo "nodefaultroute"      # 不许 pppd 改动服务端默认路由
    echo "nologfd"
    echo "nopcomp"; echo "noaccomp"; echo "noccp"; echo "nobsdcomp"; echo "novj"
    echo "mtu $PPP_MTU"
    echo "mru $PPP_MTU"
    echo "lcp-echo-interval 20"
    echo "lcp-echo-failure 4"
    echo "lcp-restart 5"
    echo "lcp-max-configure 10"    # 注意: ppp 2.5.2 无 max-configs 这个名字
    echo "#proxyarp                 # 需要内网 ARP 到 VPN 客户端时再开"
    echo "# 服务端不在 PPP 层反向认证自己；Linux/sstpc 客户端请加 noauth，RouterOS 不需要"
    for d in $PPP_DNS; do echo "ms-dns $d"; done
} > "$TMP"
putf 644 "$PPPOPT"

touch /etc/ppp/chap-secrets; chmod 600 /etc/ppp/chap-secrets
NEW_USERS=(); SKIP_USERS=()
for entry in $CLIENT_USERS; do
    u=${entry%%:*}
    if [ "$u" = "$entry" ]; then p=$(genpass); else p=${entry#*:}; fi
    if grep -qE "^[\"']?${u}[\"']?[[:space:]]" /etc/ppp/chap-secrets; then
        SKIP_USERS+=("$u"); continue
    fi
    printf '"%s"\t*\t"%s"\t*\n' "$u" "$p" >> /etc/ppp/chap-secrets
    NEW_USERS+=("$u|$p")
done
log "接入用户: 新增 ${#NEW_USERS[@]}，跳过 ${#SKIP_USERS[@]}（声明: ${CLIENT_USERS}）"

if [ ! -f "$CONF_DIR/routes.map" ]; then
    {
        echo "$TAG"
        echo "# 站点回程路由：隧道建立后由 ip-up.d 自动注入，无需手工 ip route"
        echo "# 格式  <chap-secrets 里的用户名>=<该站点内网网段>[,<网段>...]"
        echo "# 例    ros1=192.168.30.0/24,192.168.31.0/24"
        echo "# 只访问 VPN 内网 / 经服务端上网的站点，留空即可"
        echo "#ros1=192.168.30.0/24"
    } > "$CONF_DIR/routes.map"; chmod 640 "$CONF_DIR/routes.map"
    log "已生成 $CONF_DIR/routes.map（多站点内网互通在这里填）"
fi
cat > "$TMP" <<'EOF'
#!/bin/sh
# managed-by: install-sstpd.sh
# pppd 2.5.2 的 ip-up 只传 5 个参数($6 为空)，用户名在环境变量 PEERNAME 里。
#   $1=接口 $2=tty $3=速率 $4=本端IP $5=对端IP   /  IFNAME PPP_LOCAL PPP_REMOTE PEERNAME
MAP=/etc/sstpd/routes.map
[ -r "$MAP" ] || exit 0
IFACE="${IFNAME:-$1}"; REMOTE="${PPP_REMOTE:-$5}"; PEER="${PEERNAME:-$6}"
# 只有服务端这一侧(隧道对端通过了 MS-CHAPv2 认证)才会有 PEERNAME
[ -n "$PEER" ] && [ -n "$IFACE" ] && [ -n "$REMOTE" ] || exit 0
case "$IFACE" in ppp*) ;; *) exit 0 ;; esac
grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$MAP" | while IFS= read -r pair; do
    u=${pair%%=*}; nets=${pair#*=}
    [ "$u" = "$PEER" ] || continue
    for n in $(echo "$nets" | tr ',' ' '); do
        ip route replace "$n" via "$REMOTE" dev "$IFACE" \
            || logger -t sstpd-route "route replace failed: $n via $REMOTE dev $IFACE"
        nft add element inet sstpd site_nets "{ $n }" 2>/dev/null || true   # 内网互访免 NAT
    done
done
exit 0
EOF
putf 755 /etc/ppp/ip-up.d/95-sstpd-routes
cat > "$TMP" <<'EOF'
#!/bin/sh
# managed-by: install-sstpd.sh  (与 ip-up.d/95-sstpd-routes 对称)
MAP=/etc/sstpd/routes.map
[ -r "$MAP" ] || exit 0
IFACE="${IFNAME:-$1}"; REMOTE="${PPP_REMOTE:-$5}"; PEER="${PEERNAME:-$6}"
[ -n "$PEER" ] && [ -n "$REMOTE" ] || exit 0
grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$MAP" | while IFS= read -r pair; do
    u=${pair%%=*}; nets=${pair#*=}
    [ "$u" = "$PEER" ] || continue
    for n in $(echo "$nets" | tr ',' ' '); do
        # iproute2 允许用 前缀+下一跳 删除；已消失的忽略
        ip route del "$n" via "$REMOTE" 2>/dev/null
        nft delete element inet sstpd site_nets "{ $n }" 2>/dev/null || true
    done
done
exit 0
EOF
putf 755 /etc/ppp/ip-down.d/95-sstpd-routes

# ------------------------------ 5. sstpd 配置 ------------------------------
log "5/7 写入 $INI"
{
    echo "$TAG"
    echo "[DEFAULT]"
    echo "log_level = 20"
    echo "pppd = /usr/sbin/pppd"
    echo ""
    echo "[sstpd]"
    echo "listen = $LISTEN_ADDR"
    echo "listen_port = $LISTEN_PORT"
    echo "pem_cert = $CRT"
    echo "pem_key  = $KEY"
    echo "local  = $PPP_LOCAL"
    echo "remote = $PPP_POOL"
    [ -n "$PPP_RANGE" ] && echo "range  = $PPP_RANGE"
    echo "pppd_config = $PPPOPT"
} > "$TMP"
putf 640 "$INI"

# ------------------------------ 6. systemd ------------------------------
log "6/7 systemd 服务"
{
    echo "$TAG"
    cat <<EOF
[Unit]
Description=SSTP VPN server (sstpd)
Documentation=https://github.com/sorz/sstp-server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=$VENV/bin/sstpd -f $INI -s sstpd
Restart=always
RestartSec=3
LimitNOFILE=8192

[Install]
WantedBy=multi-user.target
EOF
} > "$TMP"
putf 644 /etc/systemd/system/sstpd.service

if [ "$CERT_AUTO_RELOAD" = "1" ]; then
    if [ -f "$SRC_DIR/deploy-cert.sh" ]; then
        [ -e "$DEPLOY_BIN" ] && ! grep -q 'deploy-cert.sh' "$DEPLOY_BIN" 2>/dev/null \
            && { cp -a "$DEPLOY_BIN" "$DEPLOY_BIN.bak.$TS"; warn "$DEPLOY_BIN 非本项目文件，已备份"; }
        install -m 755 "$SRC_DIR/deploy-cert.sh" "$DEPLOY_BIN"
        log "已安装 $DEPLOY_BIN"
    elif [ -x "$DEPLOY_BIN" ]; then
        warn "$SRC_DIR 里没有 deploy-cert.sh，沿用已安装的 $DEPLOY_BIN"
    else
        warn "$SRC_DIR/deploy-cert.sh 不存在，跳过证书自动生效组件（把 4 个脚本放同一个目录再跑）"
        CERT_AUTO_RELOAD=0
    fi
fi
if [ "$CERT_AUTO_RELOAD" = "1" ]; then
    { echo "$TAG"; cat <<EOF
[Unit]
Description=Watch SSTP server certificate and apply renewals
Documentation=https://github.com/ixmu/sstpd-debian13-routeros

[Path]
PathModified=$CRT
PathChanged=$CRT
PathModified=$KEY
PathChanged=$KEY
Unit=sstpd-cert.service

[Install]
WantedBy=multi-user.target
EOF
    } > "$TMP"; putf 644 /etc/systemd/system/sstpd-cert.path
    { echo "$TAG"; cat <<EOF
[Unit]
Description=Apply renewed SSTP server certificate (validated, with rollback)
After=sstpd.service

[Service]
Type=oneshot
Nice=10
ExecStart=$DEPLOY_BIN maybe --yes --reason path-or-timer
EOF
    } > "$TMP"; putf 644 /etc/systemd/system/sstpd-cert.service
    { echo "$TAG"; cat <<EOF
[Unit]
Description=Hourly SSTP certificate drift check

[Timer]
OnCalendar=hourly
RandomizedDelaySec=10min
AccuracySec=1min
Persistent=true

[Install]
WantedBy=timers.target
EOF
    } > "$TMP"; putf 644 /etc/systemd/system/sstpd-cert.timer
    log "证书变更 → 校验 → 自动生效: sstpd-cert.path(+timer 兜底，certbot 那种 symlink 换指向时 inotify 可能收不到)"
fi

# --------------------------- 7. 转发 / 防火墙 ---------------------------
log "7/7 IP 转发与防火墙"
{ echo "$TAG"; echo "net.ipv4.ip_forward = 1"; echo "net.ipv4.conf.all.rp_filter = 1"; } > "$TMP"
putf 644 /etc/sysctl.d/99-sstpd.conf
sysctl --system >/dev/null 2>&1 || true

if [ "$ENABLE_FW" = "1" ]; then
    WAN_HINT=$(ip -4 -o route get 1.1.1.1 2>/dev/null | tr ' ' '\n' | awk '/^dev$/{getline; print; exit}')
    SITE_SET=$(grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$CONF_DIR/routes.map" 2>/dev/null \
        | cut -d= -f2- | tr ',' ' ' | tr -s ' ' ' ' | xargs -n1 2>/dev/null | sort -u \
        | paste -sd, -)
    [ -n "$SITE_SET" ] && log "站点内网网段(来自 routes.map): $SITE_SET"
    nft_gen() {
        echo "$TAG"; echo "table inet sstpd {"
        cat <<EOF
    set site_nets {
        type ipv4_addr
        flags interval
        auto-merge
    }

    chain input {
        type filter hook input priority filter; policy accept;
        tcp dport $LISTEN_PORT ct state { new, established, related } accept
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "ppp+" accept                                   # 隧道来包放行(含站点内网源地址)
        oifname "ppp+" ct state { established, related } accept # 服务端站点主动访问隧道侧
        ip saddr $PPP_POOL oifname != "ppp+" accept
        ip daddr $PPP_POOL ct state { established, related } accept
    }
EOF
        if [ "$MASQ" = "1" ]; then
            echo '    chain postrouting {'
            echo '        type nat hook postrouting priority srcnat; policy accept;'
            if [ "$KEEP_SOURCE" = "1" ]; then
                echo "        ip daddr $PPP_POOL accept                          # 隧道内互访不 NAT"
                echo '        ip daddr @site_nets accept                         # 站点内网之间保留真实源地址'
                echo '        iifname "ppp+" masquerade                          # 其余(上网) SNAT'
                echo '        # site_nets 由 /etc/ppp/ip-up.d/95-sstpd-routes 按 routes.map 动态增删,'
                echo '        # 改完 routes.map 无需重跑本脚本: 让隧道重连一次即可生效'
            else
                echo '        iifname "ppp+" oifname != "ppp+" masquerade            # 隧道来包全部 SNAT'
            fi
            echo '    }'
        fi
        cat <<'NFTTAIL'
    chain mss_clamp {
        type filter hook forward priority mangle; policy accept;
        meta l4proto tcp tcp flags & (syn | rst) == syn tcp option maxseg size set rt mtu
    }
}
NFTTAIL
    }
    nft_gen > "$TMP"
    putf 644 "$NFT"
    {
        echo "$TAG"
        cat <<EOF
[Unit]
Description=SSTP nftables rules
Before=sstpd.service
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=-/usr/sbin/nft delete table $NFT_TABLE
ExecStart=/usr/sbin/nft -f $NFT
ExecStop=-/usr/sbin/nft delete table $NFT_TABLE

[Install]
WantedBy=multi-user.target
EOF
    } > "$TMP"
    putf 644 /etc/systemd/system/sstpd-firewall.service
    nft -c -f "$NFT" 2>/tmp/nft.err || die "nft 规则语法自检失败: $(cat /tmp/nft.err)"
    log "nft 规则语法自检通过（出接口探测 ${WAN_HINT:-?}）"
fi

systemctl daemon-reload
systemctl enable sstpd-firewall.service sstpd.service >/dev/null 2>&1
[ "$ENABLE_FW" = "1" ] && systemctl restart sstpd-firewall.service || true
# 预先把 routes.map 里的站点网段灌进 site_nets，省得等第一次拨号
if [ "${MASQ}" = "1" ] && [ -f "$CONF_DIR/routes.map" ]; then
    while IFS= read -r pair; do
        for n in $(echo "${pair#*=}" | tr ',' ' '); do
            nft add element $NFT_TABLE site_nets "{ $n }" 2>/dev/null \
                && log "site_nets += $n" || warn "site_nets 添加失败: $n（表不存在? ENABLE_FW/MASQ）"
        done
    done < <(grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$CONF_DIR/routes.map" | grep '=')
fi
systemctl restart sstpd.service
sleep 2
systemctl is-active --quiet sstpd.service || { journalctl -u sstpd -n 40 --no-pager; die "sstpd 未运行"; }
if [ "$CERT_AUTO_RELOAD" = "1" ]; then
    mkdir -p "$CERT_STATE/prev"; chmod 700 "$CERT_STATE" "$CERT_STATE/prev"
    FP=$(awk '/BEGIN CERT/{n++} n>1{exit}{print}' "$CRT" | openssl x509 -noout -fingerprint -sha256 | sed 's/.*=//')
    printf '%s\t%s\t%s\n' "$FP" "$(date -Is)" "install" > "$CERT_STATE/cert-deployed.fpr"; chmod 600 "$CERT_STATE/cert-deployed.fpr"
    systemctl daemon-reload
    systemctl enable --now sstpd-cert.path sstpd-cert.timer >/dev/null 2>&1 \
        && log "已记录当前证书指纹，续期时不会误重启" || warn "sstpd-cert.path/timer 启用失败"
fi
ss -tlnp "sport = :$LISTEN_PORT" | grep -q sstpd || warn "sstpd 没在 $LISTEN_PORT 上监听，检查上面的占用提示"

echo
echo "========================= 部署完成 ========================="
echo " 监听      : ${LISTEN_ADDR}:${LISTEN_PORT}      systemctl {status,restart} sstpd"
echo " 隧道网段  : ${PPP_POOL}  网关 ${PPP_LOCAL}  MTU ${PPP_MTU}   DNS ${PPP_DNS}"
echo " 证书      : $CRT"
echo "             subject : ${SUBJ}"
echo "             issuer  : ${ISSUER}"
echo "             SAN     : ${SANLINE:-无}"
echo "             证书链  : ${CHAIN} 张（客户端校验建议含中间证书）"
echo "             有效期  : 到 ${EXP}"
echo "             SHA1    : ${SHA1}"
echo "             SHA256  : ${SHA256}"
[ "$GEN" = "1" ] && echo "             （自签。换正式证书: TLS_CERT=... TLS_KEY=... 重跑本脚本）"
echo "             登记文件: $CERT_ENV   校验域名: ${CERT_HOST}"
if [ "$CERT_AUTO_RELOAD" = "1" ]; then
    echo "             自动生效: 覆盖上面两个文件即可（sstpd-cert.path 触发 → 校验 → try-restart，失败自动回滚）"
    echo "             acme.sh : acme.sh --install-cert -d ${CERT_HOST} --key-file ${KEY} --fullchain-file ${CRT} --renew-hook \"$DEPLOY_BIN maybe\""
    echo "             certbot : certbot renew --deploy-hook \"$DEPLOY_BIN install --certbot\""
    echo "             手工    : $DEPLOY_BIN status | check | reload [--force]"
else
    echo "             自动生效: 未启用（CERT_AUTO_RELOAD=1 可开启）；换证书后 systemctl restart sstpd"
fi
[ -n "$PLUGIN" ] && echo " 警告      : Crypto Binding 已启用（$PLUGIN），RouterOS 可能连不上，见上"
echo " 日志      : journalctl -u sstpd -f        口令: /etc/ppp/chap-secrets (0600)"
if [ "${#NEW_USERS[@]}" -gt 0 ]; then
    echo " 新建用户  :"; for up in "${NEW_USERS[@]}"; do echo "             ${up%%|*}  密码: ${up##*|}"; done
fi
[ "${#SKIP_USERS[@]}" -gt 0 ] && echo " 已存在用户: ${SKIP_USERS[*]}（口令未改动）"
cat <<EOF

 RouterOS(v7) 侧接入（connect-to 用你的域名，它必须能解析到本机对外可达地址）:
   /interface sstp-client
   add name=sstp-deb comment="Debian SSTP" connect-to=<域名> port=$LISTEN_PORT \\
       user=ros1 password=<上面密码> allow=mschap2 domain="" \\
       verify-server-certificate=no peer-certificate-required=no \\
       add-default-route=no use-peer-dns=yes mtu=$PPP_MTU mru=$PPP_MTU disabled=no
   /interface list member add list=LAN interface=sstp-deb     # 否则默认防火墙丢弃隧道来包
   /ip route add dst-address=$PPP_POOL gateway=sstp-deb
   /ip route add dst-address=<服务端内网网段> gateway=sstp-deb
  两端内网互通(核心三步，缺一不可):
   1) 本机: 把对端站点网段写进 $CONF_DIR/routes.map（格式 user=192.168.30.0/24）
           # 隧道建立时 ip-up.d 自动 ip route replace + nft add element site_nets
           # 改完 routes.map 只需让该隧道断开重连；已建立的隧道不自动更新
   2) 对端 RouterOS: /ip route add dst-address=$PPP_POOL gateway=<接口名>
   3) 服务端站点的路由器: 要有回到对端站点网段、下一跳=$本机内网IP 的静态路由
      (KEEP_SOURCE=1 时保留真实源地址; 想省事就 KEEP_SOURCE=0 全量 SNAT)
 自检: bash $SRC_DIR/verify.sh            # 只读自检（PASS/WARN/FAIL）
EOF
