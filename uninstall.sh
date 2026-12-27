#!/usr/bin/env bash
#
# uninstall.sh — 移除 install-sstpd.sh 部署的 SSTP 服务端
#   sudo bash uninstall.sh --yes [--users ros1 ros2] [--keep-accounts]
#
# 原则：只删本工具生成的文件（内容里带 managed-by 标记 / 属于我们的专用目录），
#       你手工指定路径的证书（例如 /root/sstp/cert/*.pem）不会被删。
set -uo pipefail
TAG="managed-by: install-sstpd.sh"
ASSUME_NO=1; KEEP_ACCTS=0; NEXT_USERS=0; USERS=()
for a in "$@"; do
    case "$a" in
        --yes)             ASSUME_NO=0 ;;
        --keep-accounts)   KEEP_ACCTS=1 ;;
        --users)           NEXT_USERS=1 ;;
        *)                 if [ "$NEXT_USERS" = 1 ]; then USERS+=("$a"); NEXT_USERS=0; fi ;;
    esac
done
[ "$(id -u)" = 0 ] || { echo "需要 root: sudo bash uninstall.sh"; exit 1; }

FILES=(/etc/ppp/options.sstpd /etc/sysctl.d/99-sstpd.conf
       /etc/ppp/ip-up.d/95-sstpd-routes /etc/ppp/ip-down.d/95-sstpd-routes
       /etc/systemd/system/sstpd.service /etc/systemd/system/sstpd-firewall.service
       /etc/systemd/system/sstpd-cert.service /etc/systemd/system/sstpd-cert.path
       /etc/systemd/system/sstpd-cert.timer /usr/local/bin/sstpd-deploy-cert)
DIRS=(/etc/sstpd /opt/sstpd /var/lib/sstpd)
UNITS=(sstpd-cert.path sstpd-cert.timer sstpd sstpd-firewall)

echo "将停止单元: ${UNITS[*]/%/.service/}"
for f in "${FILES[@]}" "${DIRS[@]}"; do [ -e "$f" ] && echo "  删除 $f"; done
echo "  删除 nft 表 inet sstpd"
if [ "$KEEP_ACCTS" = 0 ] && [ "${#USERS[@]}" -gt 0 ]; then
    echo "  从 /etc/ppp/chap-secrets 删除账号: ${USERS[*]}"
else
    echo "  /etc/ppp/chap-secrets 保持不动（--users u1 u2 可删指定账号）"
fi
echo "  保留：你登记的证书文件本身、/root/sstp 项目目录"
if [ "$ASSUME_NO" = 1 ]; then printf '\n确认执行? [y/N] '; read -r a; [ "${a,,}" = y ] || { echo 取消; exit 0; }; fi

for u in "${UNITS[@]}"; do systemctl disable --now "$u" >/dev/null 2>&1 || true; done
systemctl reset-failed "${UNITS[@]}" >/dev/null 2>&1 || true
nft delete table inet sstpd 2>/dev/null && echo "[-] nft table inet sstpd" || true

known=(sstpd.ini routes.map sstpd.nft cert-path.env certs)
for f in "${FILES[@]}"; do
    [ -e "$f" ] || continue
    if grep -q "$TAG" "$f" 2>/dev/null || grep -q 'deploy-cert.sh' "$f" 2>/dev/null; then
        rm -f "$f"; echo "[-] $f"
    else
        mv "$f" "$f.uninstalled.$(date +%s)"; echo "[!] $f 无 managed-by 标记 → 保留并改名 $f.uninstalled.*"
    fi
done
for d in "${DIRS[@]}"; do
    [ -d "$d" ] || continue
    unknown=""
    while IFS= read -r e; do
        base=${e##*/}; hit=0
        for k in "${known[@]}"; do [ "$base" = "$k" ] && hit=1; done
        [ "$hit" = 0 ] && [ -n "$base" ] && unknown="$unknown $e"
    done < <(find "$d" -mindepth 1 -maxdepth 1 -printf '/%p\n' 2>/dev/null; find "$d" -mindepth 2 -printf '/%p\n' 2>/dev/null)
    if [ -n "$unknown" ]; then
        mv "$d" "$d.uninstalled.$(date +%s)"; echo "[!] $d 内含非本工具文件($unknown) → 整体改名为 $d.uninstalled.*"
    else
        rm -rf "$d"; echo "[-] $d"
    fi
done
systemctl daemon-reload
for i in $(ip -o link show type ppp 2>/dev/null | cut -d: -f2 | tr -d ' '); do
    ip link set dev "$i" down 2>/dev/null && echo "[!] 已 down 残留隧道 $i（客户端会自动重连）"
done
if [ "$KEEP_ACCTS" = 0 ]; then
    for u in ${USERS[@]+"${USERS[@]}"}; do
        sed -i "/^\"\?${u}\"\?[[:space:]]*\*/d" /etc/ppp/chap-secrets && echo "[-] chap-secrets: $u"
    done
fi
echo "完成。跨站点路由是 ip-up.d 注入在 ppp 接口上的，接口消失即失效，无需清理。"
