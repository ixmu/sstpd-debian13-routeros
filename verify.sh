#!/usr/bin/env bash
# =============================================================================
#  verify.sh — 部署自检（accel-ppp SSTP 服务端）
#
#  用法:  sudo bash verify.sh
#  只读检查为主，不修改配置。
# =============================================================================
set -u

PASS=0; WARN=0; FAIL=0
ok()  { PASS=$((PASS+1)); printf '  \033[32m[PASS]\033[0m %s\n' "$*"; }
warn(){ WARN=$((WARN+1)); printf '  \033[33m[WARN]\033[0m %s\n' "$*"; }
bad() { FAIL=$((FAIL+1)); printf '  \033[31m[FAIL]\033[0m %s\n' "$*"; }
sec(){ printf '\n\033[1m== %s ==\033[0m\n' "$*"; }

[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行: sudo bash verify.sh" >&2; exit 1; }

INI=/etc/sstpd/sstpd.ini
UNIT=/etc/systemd/system/sstpd.service
NFT=/etc/sstpd/sstpd.nft
ACCEL=/usr/local/sbin/accel-pppd
CMD=/usr/local/bin/accel-cmd

sec "1. 二进制与配置文件"
[ -x "$ACCEL" ] && ok "accel-pppd 存在" || bad "缺少 $ACCEL（先运行 build-accel-ppp.sh）"
[ -x "$CMD" ] && ok "accel-cmd 存在" || bad "缺少 $CMD"
[ -r "$INI" ] && ok "主配置 $INI" || bad "缺少 $INI"
[ -r "$NFT" ] && ok "防火墙 $NFT" || bad "缺少 $NFT"
[ -r /etc/ppp/chap-secrets ] && ok "账号文件 /etc/ppp/chap-secrets" || warn "缺少 /etc/ppp/chap-secrets"

PORT=$(sed -n 's/^[[:space:]]*port=[[:space:]]*\([0-9]*\).*/\1/p' "$INI" | head -1)
PORT=${PORT:-443}
CERT=$(sed -n 's/^[[:space:]]*ssl-pemfile=//p' "$INI" | head -1)
KEY=$(sed -n 's/^[[:space:]]*ssl-keyfile=//p' "$INI" | head -1)

sec "2. 证书"
[ -n "$CERT" ] && [ -r "$CERT" ] && ok "证书链可读: $CERT" || { bad "证书链不可读: ${CERT:-未配置}"; CERT=""; }
[ -n "$KEY" ] && [ -r "$KEY" ] && ok "私钥可读: $KEY" || bad "私钥不可读: ${KEY:-未配置}"
if [ -n "$CERT" ] && [ -n "$KEY" ]; then
    CERTHASH=$(openssl x509 -in "$CERT" -noout -fingerprint -sha256 2>/dev/null | sed 's/.*=//')
    KEYMOD=$(openssl pkey -in "$KEY" -pubout -outform DER 2>/dev/null | openssl dgst -sha256 2>/dev/null)
    CERTMOD=$(openssl x509 -in "$CERT" -pubkey -noout 2>/dev/null | openssl pkey -pubin -pubout -outform DER 2>/dev/null | openssl dgst -sha256 2>/dev/null)
    if [ -n "$CERTHASH" ] && [ "$KEYMOD" = "$CERTMOD" ] && [ -n "$KEYMOD" ]; then
        ok "证书/私钥匹配 (sha256=$CERTHASH)"
    else
        bad "证书与私钥不匹配"
    fi
    EXP=$(openssl x509 -in "$CERT" -noout -enddate 2>/dev/null | sed 's/.*=//')
    [ -n "$EXP" ] && ok "证书有效期至: $EXP" || warn "无法读取证书有效期"
fi

sec "3. systemd"
[ -r "$UNIT" ] && ok "单元文件存在" || { bad "缺少 $UNIT"; UNIT=""; }
if [ -n "$UNIT" ]; then
    systemctl is-enabled sstpd >/dev/null 2>&1 && ok "sstpd 已 enable" || warn "sstpd 未 enable（systemctl enable sstpd）"
    systemctl is-active sstpd >/dev/null 2>&1 && ok "sstpd 正在运行" || warn "sstpd 未运行（systemctl start sstpd）"
fi

sec "4. 端口与 TLS"
if ss -tlnH "sport = :$PORT" 2>/dev/null | grep -q .; then
    ok "TCP/$PORT 在监听"
else
    bad "TCP/$PORT 未监听"
fi
if [ -n "$CERT" ]; then
    TLS=$(timeout 8 openssl s_client -connect "127.0.0.1:$PORT" -servername sstp.example.com </dev/null 2>/dev/null)
    if printf '%s' "$TLS" | grep -q 'BEGIN CERTIFICATE'; then
        ok "TLS 握手成功（可拿到证书）"
    else
        warn "TLS 握手未拿到证书（服务未起/端口不对/防火墙拦截）"
    fi
fi

sec "5. 防火墙 / 转发"
if nft list table inet sstpd >/dev/null 2>&1; then
    ok "nft 表 inet sstpd 已加载"
else
    bad "nft 表 inet sstpd 未加载（systemctl restart sstpd 会 ExecStartPre 加载）"
fi
FW=$(sysctl -n net.ipv4.ip_forward 2>/dev/null)
[ "$FW" = "1" ] && ok "ip_forward=1" || warn "ip_forward=$FW（应为 1，见 /etc/sysctl.d/99-sstpd.conf）"

sec "6. 配置关键项"
grep -q '^\[sstp\]' "$INI" 2>/dev/null && grep -q '^pppd_compat$' "$INI" 2>/dev/null && ok "[modules] 含 pppd_compat" || warn "未发现 pppd_compat 模块（回程路由不会生效）"
grep -q '^ip-up=/etc/ppp/ip-up' "$INI" 2>/dev/null && ok "[pppd-compat] ip-up 已配置" || warn "缺少 [pppd-compat] ip-up"
grep -q '^chap-secrets=/etc/ppp/chap-secrets' "$INI" 2>/dev/null && ok "chap-secrets 后端已配置" || warn "未显式配置 chap-secrets 路径"
grep -q '^172\.' "$INI" 2>/dev/null || warn "未发现 172.16.2.0/24 网段（确认你是否改了网段，需同步 sstpd.nft）"

sec "结论"
printf '  PASS=%d  WARN=%d  FAIL=%d\n' "$PASS" "$WARN" "$FAIL"
[ "$FAIL" -gt 0 ] && exit 1 || exit 0
