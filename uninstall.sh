#!/usr/bin/env bash
# =============================================================================
#  uninstall.sh — 移除本仓库部署的 accel-ppp SSTP 服务端
#
#  用法:
#    sudo bash uninstall.sh [--yes] [--keep-certs] [--users ros1 ros2]
#
#  说明:
#    - 停止并禁用 sstpd 及相关旧单元，删除本仓库写入的配置/脚本/二进制。
#    - 默认删除 /etc/sstpd（包含 /etc/sstpd/certs 证书目录）；
#      想保留证书用 --keep-certs。
#    - /etc/ppp/chap-secrets 只删除 --users 指定的账号，不会整文件删除。
# =============================================================================
set -uo pipefail

ASSUME_NO=1
KEEP_CERTS=0
NEXT_USERS=0
USERS=()

for a in "$@"; do
    case "$a" in
        --yes)        ASSUME_NO=0 ;;
        --keep-certs) KEEP_CERTS=1 ;;
        --users)      NEXT_USERS=1 ;;
        *)            [ "$NEXT_USERS" = 1 ] && { USERS+=("$a"); NEXT_USERS=0; } ;;
    esac
done

[ "$(id -u)" -eq 0 ] || { echo "需要 root：sudo bash uninstall.sh" >&2; exit 1; }

UNITS=(sstpd sstpd-firewall sstpd-cert.path sstpd-cert.timer sstpd-cert.service)
FILES=(
    /etc/systemd/system/sstpd.service
    /etc/systemd/system/sstpd-firewall.service
    /etc/systemd/system/sstpd-cert.service
    /etc/systemd/system/sstpd-cert.path
    /etc/systemd/system/sstpd-cert.timer
    /usr/local/bin/sstpd-deploy-cert
    /etc/ppp/ip-up.d/95-sstpd-routes
    /etc/ppp/ip-down.d/95-sstpd-routes
    /etc/sysctl.d/99-sstpd.conf
)
BIN=(
    /usr/local/sbin/accel-pppd
    /usr/local/bin/accel-cmd
)
LIB=/usr/local/lib64/accel-ppp

echo "将要停止/禁用 systemd 单元: ${UNITS[*]}"
echo "将要删除配置/脚本文件:"
for f in "${FILES[@]}"; do echo "  $f"; done
echo "将要删除二进制: ${BIN[*]}"
echo "将要删除模块目录: $LIB"
if [ "$KEEP_CERTS" = 1 ]; then
    echo "将要保留 /etc/sstpd/certs（--keep-certs）"
else
    echo "将要删除整个 /etc/sstpd（含 /etc/sstpd/certs，如需保留加 --keep-certs）"
fi
echo "将要删除 nft 表 inet sstpd"
if [ "${#USERS[@]}" -gt 0 ]; then
    echo "将从 /etc/ppp/chap-secrets 删除账号: ${USERS[*]}"
else
    echo "将保留 /etc/ppp/chap-secrets（--users u1 u2 可删除本工具添加的账号）"
fi

if [ "$ASSUME_NO" = 1 ]; then
    printf '\n确认执行? [y/N] '
    read -r a
    [ "${a,,}" = y ] || { echo "已取消"; exit 0; }
fi

for u in "${UNITS[@]}"; do
    systemctl disable --now "$u" >/dev/null 2>&1 || true
    systemctl reset-failed "$u" >/dev/null 2>&1 || true
done
systemctl daemon-reload

nft delete table inet sstpd 2>/dev/null && echo "[-] nft 表 inet sstpd" || true

for f in "${FILES[@]}"; do
    [ -e "$f" ] && { rm -f "$f"; echo "[-] $f"; }
done
for b in "${BIN[@]}"; do
    [ -e "$b" ] && { rm -f "$b"; echo "[-] $b"; }
done
[ -d "$LIB" ] && { rm -rf "$LIB"; echo "[-] $LIB"; }

if [ "$KEEP_CERTS" = 1 ] && [ -d /etc/sstpd/certs ]; then
    for e in /etc/sstpd/*; do
        [ "$e" = /etc/sstpd/certs ] && continue
        rm -rf "$e"
    done
    rmdir /etc/sstpd 2>/dev/null || true
    echo "[i] 已保留 /etc/sstpd/certs"
else
    [ -d /etc/sstpd ] && { rm -rf /etc/sstpd; echo "[-] /etc/sstpd"; }
fi

for u in ${USERS[@]+"${USERS[@]}"}; do
    if [ -r /etc/ppp/chap-secrets ]; then
        sed -i "/^[[:space:]]*\"\?${u}\"\?[[:space:]]*\*/d" /etc/ppp/chap-secrets \
            && echo "[-] chap-secrets 账号: $u"
    fi
done

# 残留隧道接口会随服务停止而消失；这里兜底 down 一下。
for i in $(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | grep -E '^sstp[0-9]+$'); do
    ip link set dev "$i" down 2>/dev/null && echo "[i] 已 down 残留隧道接口 $i"
done

echo "完成。"
