# =============================================================================
#  RouterOS v7  SSTP 客户端  ->  Debian 13 sstpd  接入脚本
#  配合 install-sstpd.sh（隧道网段默认 172.16.2.0/24，服务端 172.16.2.1）
#
#  用法（任选其一）
#    A) WinBox/WebFig: Files 里上传本文件，然后在 Terminal 执行
#         /import file-name=routeros-sstp-client.rsc
#    B) System -> Scripts -> 新建 -> 把内容粘进去 -> Run（推荐：可以先改参数再跑）
#
#  RouterOS 的参数名在不同大版本里略有差异。若报 "unknown parameter"，
#  先执行 /interface sstp-client set [find name=sstp-deb] ?   查看本版本支持的参数，
#  删掉本脚本里不认识的那几个即可（allow / mtu / mru 是最常见的差异点）。
# =============================================================================

# ---------- 0. 只改这 8 行 ----------
:local server "sstp.example.com"
:local port 443
:local user "ros1"
:local pass "Passw0rdA"
:local ifname "sstp-deb"
:local vpnnet "172.16.2.0/24"
:local siteA "10.0.0.0/24"
:local lanlist "LAN"

# ---------- 1. 建 SSTP 客户端接口 ----------
# 服务端只接受 MS-CHAPv2（Debian 的 ppp 包没有 EAP 插件），所以优先带 allow=mschap2；
# 老版本没有 allow 参数时，第二条命令兜底（RouterOS SSTP 客户端默认就用 MS-CHAPv2）。
:do {
/interface sstp-client add name=$ifname comment="Debian sstpd" connect-to=$server port=$port user=$user password=$pass domain="" allow=mschap2 use-ssl=yes verify-server-certificate=no peer-certificate-required=no add-default-route=no use-peer-dns=yes mtu=1400 mru=1400 disabled=no
} on-error={
/interface sstp-client add name=$ifname comment="Debian sstpd" connect-to=$server port=$port user=$user password=$pass domain="" use-ssl=yes verify-server-certificate=no peer-certificate-required=no add-default-route=no use-peer-dns=yes mtu=1400 mru=1400 disabled=no
}

# ---------- 2. 让防火墙接受隧道来包 ----------
# RouterOS 默认配置里有 "input/forward from not-LAN 接口 drop" 的规则，
# 隧道接口不在 LAN 列表时，对端内网发起的连接会被静默丢弃（最容易漏的一步）。
/interface list member add list=$lanlist interface=$ifname comment="sstp tunnel"

# 不想动 interface list 的话，改成下面两条显式放行（二选一）：
#/ip firewall filter add chain=input action=accept in-interface=$ifname place-before=[find where chain=input action=drop connection-state=!established] comment="sstp in"
#/ip firewall filter add chain=forward action=accept in-interface=$ifname comment="sstp fwd"

# ---------- 3. 回程路由（两端内网互通的必需项） ----------
# 3.1 让本端知道隧道网段
/ip route add dst-address=$vpnnet gateway=$ifname comment="sstp vpn net" disabled=no

# 3.2 让本端知道服务端那一侧的内网网段（把 siteA 换成 Debian 所在内网网段）
/ip route add dst-address=$siteA gateway=$ifname comment="sstp siteA" disabled=no

# 3.3 本端站点网段要写进服务端的 /etc/sstpd/routes.map（格式 ros1=192.168.30.0/24），
#     否则服务端不会把回程路由注入，站点B 能连进来但站点A 找不到回来这条路。

# ---------- 4. 可选：站点B 借服务端出网（DNS 也走隧道时建议开） ----------
# 默认配置一般已有 out-interface-list=WAN 的 masquerade；没有就加一条：
#/ip firewall nat add chain=srcnat out-interface-list=WAN action=masquerade comment="sstp masq"

# ---------- 5. 校验 ----------
:put "----- sstp 接口状态（remote-address 非空 = 隧道已建立）-----"
/interface sstp-client print detail where name=$ifname
:put "----- 路由 -----"
/ip route print where gateway=$ifname
:put "----- 最近 sstp 日志 -----"
/log print where topics~"sstp" limit-lines=15

# 站点A 内网主机 ping 测试（换成 Debian 机器内网 IP）：
#:put "----- ping 10.0.0.4 -----"
#/ping address=10.0.0.4 interface=$ifname count=3

# ---------- 6. 证书严格校验（想用域名的正式证书校验时再打开） ----------
# 6.1 把签发链（CA，不含私钥）上传到 /files，例如 ca-chain.pem
# 6.2 导入并启用校验：
#/certificate import file-name=ca-chain.pem name=sstp-ca password=""
#/interface sstp-client set [find name=$ifname] verify-server-certificate=yes ca-certificate=sstp-ca
#     要求：/system clock 时间正确（配 NTP），connect-to 用的主机名在证书 SAN 里，
#     服务端 fullchain 里含中间证书。否则先保持 verify-server-certificate=no。

# ---------- 7. 回滚 ----------
#/interface sstp-client remove [find name=$ifname]
#/interface list member remove [find interface=$ifname]
#/ip route remove [find gateway=$ifname]
#/ip firewall filter remove [find comment="sstp in" or comment="sstp fwd"]
