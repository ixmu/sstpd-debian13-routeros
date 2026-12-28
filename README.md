# accel-ppp SSTP 服务端 · Debian 13 手动部署与使用手册

> 把 **accel-ppp** 装到一台 **Debian 13（trixie）** 机器上作为 SSTP VPN 服务端，
> 供 **RouterOS（MikroTik）** 通过 TCP + TLS(SSL) 拨入，做站点间组网（例如「国外端 ↔ 国内端」）。
>
> 本项目是**手动部署**方案：**端口 / SSL 证书 / 隧道网段 / 用户名 / 密码**这 5 项都由你
> 显式写进配置文件；之后所有调整都是「改配置文件 + `systemctl`」，不依赖一键安装脚本，
> 也不包含证书自动续期 / 自动重启等组件。证书配好后直接 `systemctl restart sstpd` 生效。

---

## 1. 项目介绍

| 项 | 说明 |
|---|---|
| 服务端 | [accel-ppp](https://github.com/accel-ppp/accel-ppp) 1.15.0，源码编译安装到 `/usr/local` |
| 协议 | SSTP = PPP over TLS over TCP，默认 **TCP/443** |
| 认证 | **MS-CHAPv2**，用户名/密码写在 `/etc/ppp/chap-secrets` |
| 隧道网段 | 默认 `172.16.2.0/24`，服务端网关 `172.16.2.1`，客户端从地址池自动分配 |
| TLS | 自签或正式证书，路径写进 `/etc/sstpd/sstpd.ini` |
| 回程路由 | 隧道建立后按 `/etc/sstpd/routes.map` 自动注入站点回程路由 |
| 防火墙 | nftables 表 `inet sstpd`（开放端口 + 转发 + SNAT + MSS clamp） |
| 管理 | systemd：`sstpd.service`（主服务，含启动前加载防火墙 / 开启 IP 转发） |

**适用对端**：RouterOS（MikroTik）SSTP 客户端，认证用 MS-CHAPv2（RouterOS 默认支持）。
本构建只启用了 `auth_mschap_v2` / `auth_chap_md5` / `auth_pap` 认证模块，**没有启用 EAP 模块**，
因此 Windows 原生 SSTP 客户端（强制 EAP-MSCHAPv2）不在本方案支持范围内。

---

## 2. 拓扑与数据流

```
站点B 内网 ── RouterOS ──(SSTP over TCP/443 over 公网)──> Debian 13(accel-ppp) ── 站点A 内网
               隧道网段 172.16.2.0/24
               服务端网关 172.16.2.1 / 客户端 172.16.2.10 .11 .12 ...
```

- 隧道只负责「两端之间」这一段；两端**内网互通**还需要：
  1. 服务端 `/etc/sstpd/routes.map` 里登记站点 B 的内网网段（服务端回程路由）；
  2. RouterOS 侧加一条到站点 A 内网网段的静态路由（见 §9）。
- 客户端「借服务端出公网」通过 nftables 的 `masquerade` 完成（默认开启）。
- 站点间互访的流量**不做 SNAT**（`site_nets` 集合），保持源地址可见；只有「借道出公网」的流量才 SNAT。

---

## 3. 部署前要确定的 5 项配置

| # | 配置项 | 写进哪个文件 | 默认 / 示例 |
|---|---|---|---|
| 1 | 端口 | `sstpd.ini` 的 `[sstp] port` + `sstpd.nft` 的 `sstp_port` | `443` |
| 2 | SSL 证书 | `sstpd.ini` 的 `[sstp] ssl-pemfile` / `ssl-keyfile` | `/etc/sstpd/certs/fullchain.pem` + `privkey.key` |
| 3 | 隧道网段 | `sstpd.ini` 的 `[ip-pool] gw-ip-address` + 地址池 + `[client-ip-range]` + `sstpd.nft` 的 `sstp_net` | `172.16.2.1` / `172.16.2.0/24` |
| 4 | 用户名 | `/etc/ppp/chap-secrets` 第 1 列 | `ros1` |
| 5 | 密码 | `/etc/ppp/chap-secrets` 第 3 列 | `ChangeMe123`（**务必改掉**） |

> 端口若被占用就改 `4443`；网段必须选一段**和两端已有内网都不重叠**的私有网段。

---

## 4. 仓库文件 → 部署位置

| 仓库路径 | 部署到 | 权限 | 作用 |
|---|---|---|---|
| `etc/sstpd/sstpd.ini` | `/etc/sstpd/sstpd.ini` | `640` | accel-ppp 主配置：端口 / 证书 / 网段 / 日志 / CLI |
| `etc/sstpd/sstpd.nft` | `/etc/sstpd/sstpd.nft` | `644` | nftables 防火墙 / 转发 / SNAT / MSS |
| `etc/sstpd/routes.map` | `/etc/sstpd/routes.map` | `640` | 站点回程路由映射：`用户名=内网网段` |
| `etc/ppp/chap-secrets` | `/etc/ppp/chap-secrets` | `600` | 拨入账号（用户名 / 密码） |
| `etc/ppp/ip-up.d/95-sstpd-routes` | `/etc/ppp/ip-up.d/95-sstpd-routes` | `755` | 隧道建立时注入回程路由 |
| `etc/ppp/ip-down.d/95-sstpd-routes` | `/etc/ppp/ip-down.d/95-sstpd-routes` | `755` | 隧道断开时回收回程路由 |
| `etc/sysctl.d/99-sstpd.conf` | `/etc/sysctl.d/99-sstpd.conf` | `644` | 开启 IPv4 转发 |
| `etc/systemd/system/sstpd.service` | `/etc/systemd/system/sstpd.service` | `644` | systemd 主服务 |
| `build-accel-ppp.sh` | 任意位置（部署机） | `755` | 编译安装 accel-ppp |
| `verify.sh` | 任意位置（部署机） | `755` | 部署自检 |
| `uninstall.sh` | 任意位置（部署机） | `755` | 卸载本方案 |
| `routeros-sstp-client.rsc` | RouterOS | — | 对端 SSTP 客户端脚本 |

---

## 5. 快速部署步骤

以下均在 **Debian 13 的远端机器（服务端）** 上执行。仓库先放到服务端，例如 `/root/sstp`。

### 5.1 编译安装 accel-ppp

```bash
cd /root/sstp
sudo bash build-accel-ppp.sh
```

脚本会安装编译依赖（以及 `ppp` 包）、克隆并编译 accel-ppp，安装到 `/usr/local`：
- `/usr/local/sbin/accel-pppd`（服务端主程序）
- `/usr/local/bin/accel-cmd`（管理命令，`systemctl reload` 依赖它）

> `ppp` 包只是为了提供 `/etc/ppp/ip-up(.d)` / `ip-down(.d)` 这套 `pppd_compat`
> 回调脚本和目录，accel-ppp 自己处理 PPP，**不需要 pppd 参与拨号**。

### 5.2 复制配置文件到 `/etc`

```bash
cd /root/sstp
sudo install -D -m 640 etc/sstpd/sstpd.ini /etc/sstpd/sstpd.ini
sudo install -D -m 644 etc/sstpd/sstpd.nft /etc/sstpd/sstpd.nft
sudo install -D -m 640 etc/sstpd/routes.map /etc/sstpd/routes.map
sudo install -D -m 644 etc/systemd/system/sstpd.service /etc/systemd/system/sstpd.service
sudo install -D -m 644 etc/sysctl.d/99-sstpd.conf /etc/sysctl.d/99-sstpd.conf
sudo install -D -m 755 etc/ppp/ip-up.d/95-sstpd-routes /etc/ppp/ip-up.d/95-sstpd-routes
sudo install -D -m 755 etc/ppp/ip-down.d/95-sstpd-routes /etc/ppp/ip-down.d/95-sstpd-routes
```

`/etc/ppp/chap-secrets` 可能已存在（可能包含系统原有拨号账号），**不要直接覆盖**。
先备份，再把本仓库示例账号合并进去：

```bash
sudo cp -a /etc/ppp/chap-secrets /etc/ppp/chap-secrets.bak.$(date +%s) 2>/dev/null || true
sudo sh -c 'cat etc/ppp/chap-secrets >> /etc/ppp/chap-secrets'
sudo chmod 600 /etc/ppp/chap-secrets
```

### 5.3 放置证书

把证书链和私钥放到配置里写的路径，并确保权限：

```bash
sudo mkdir -p /etc/sstpd/certs
# 示例：从你自己的证书目录复制（路径按实际情况改）
sudo install -m 600 /path/to/privkey.key /etc/sstpd/certs/privkey.key
sudo install -m 644 /path/to/fullchain.pem /etc/sstpd/certs/fullchain.pem
```

> 只有自签测试证书、想先本地验证时，可临时生成（**正式部署请用正式证书**）：
> ```bash
> sudo mkdir -p /etc/sstpd/certs
> sudo openssl req -x509 -nodes -newkey rsa:2048 -days 365 \
>   -keyout /etc/sstpd/certs/privkey.key -out /etc/sstpd/certs/fullchain.pem \
>   -subj "/CN=sstp.example.com"
> sudo chmod 600 /etc/sstpd/certs/privkey.key
> ```

### 5.4 改 5 项配置

按 §3 的表格，编辑以下文件：

```bash
sudo nano /etc/sstpd/sstpd.ini      # 端口 / 证书路径 / 网段
sudo nano /etc/sstpd/sstpd.nft      # 端口 / 网段（两处变量）
sudo nano /etc/ppp/chap-secrets     # 用户名 / 密码
```

### 5.5 启动并设置开机自启

```bash
sudo sysctl --system                  # 让 ip_forward=1 立即生效（也可由服务启动时设置）
sudo systemctl daemon-reload
sudo systemctl enable --now sstpd
sudo systemctl status sstpd --no-pager
```

---

## 6. 完整配置文件

> 下面每个文件都可在仓库 `etc/` 下找到，内容与本手册一致。
> 示例统一用：端口 `443`、证书 `/etc/sstpd/certs/fullchain.pem`/`privkey.key`、
> 网段 `172.16.2.0/24`/网关 `172.16.2.1`、账号 `ros1:ChangeMe123`、对端内网 `192.168.30.0/24`。

### 6.1 `/etc/sstpd/sstpd.ini`

```ini
# =============================================================================
#  /etc/sstpd/sstpd.ini — SSTP 服务端主配置（accel-ppp）
#
#  端口 / SSL 证书 / 隧道网段都在这里改；
#  用户名和密码在 /etc/ppp/chap-secrets（见 6.4）。
# =============================================================================

[modules]
log_file
sstp
auth_mschap_v2
auth_chap_md5
auth_pap
chap-secrets
ippool
connlimit
pppd_compat

[core]
log-error=/var/log/accel-ppp/error.log
thread-count=4

[cli]
# 本机管理通道（systemctl reload 依赖 tcp 通道）
telnet=127.0.0.1:2000
tcp=127.0.0.1:2001

[ppp]
verbose=1
mtu=1400
mru=1400
ipv6=deny
lcp-echo-interval=20
lcp-echo-timeout=120

[sstp]
verbose=1
bind=0.0.0.0
# <改1> 监听端口：需与 /etc/sstpd/sstpd.nft 顶部的 sstp_port 一致
port=443
accept=ssl
# 单站点保持下面这行注释；多域名/需要按 SNI 区分时才启用
#host-name=sstp.example.com
cert-hash-proto=sha256
# <改2> 证书链与私钥（证书配置好之后直接 systemctl restart sstpd 生效，无自动续期）
ssl-pemfile=/etc/sstpd/certs/fullchain.pem
ssl-keyfile=/etc/sstpd/certs/privkey.key
ssl-protocol=tls1.2,tls1.3
ppp-max-mtu=1400
ip-pool=sstp
ifname=sstp%d
hello-interval=60

[chap-secrets]
chap-secrets=/etc/ppp/chap-secrets

[ip-pool]
# <改3> 隧道内服务端地址（= 客户端默认网关）
gw-ip-address=172.16.2.1
attr=Framed-Pool
# <改3> 客户端地址池（需与隧道网段 / sstpd.nft 的 sstp_net 一致）
172.16.2.10-172.16.2.200,sstp

[pppd-compat]
# 必须保留：隧道建立/断开时调用 /etc/ppp/ip-up(.d)/ip-down(.d) 注入回程路由
verbose=1
ip-up=/etc/ppp/ip-up
ip-down=/etc/ppp/ip-down

[log]
level=3
copy=1
log-file=/var/log/accel-ppp/accel-ppp.log
log-emerg=/var/log/accel-ppp/emerg.log
# 排障时临时打开（会产生大量日志）：
#log-debug=/var/log/accel-ppp/debug.log

[client-ip-range]
# <改3> 隧道网段：必须与 ip-pool / sstpd.nft 的 sstp_net 一致
172.16.2.0/24

[connlimit]
limit=10/min
burst=3
timeout=60
```

### 6.2 `/etc/sstpd/sstpd.nft`

```nft
#!/usr/sbin/nft -f
# =============================================================================
#  /etc/sstpd/sstpd.nft — nftables 防火墙 / 转发 / NAT / MSS clamp
#
#  只需改下面两行：
#    sstp_port : 与 /etc/sstpd/sstpd.ini 的 [sstp] port 一致
#    sstp_net  : 与 /etc/sstpd/sstpd.ini 的 [ip-pool] / [client-ip-range] 一致
# =============================================================================

define sstp_port = 443
define sstp_net  = 172.16.2.0/24

table inet sstpd {
    set site_nets {
        type ipv4_addr
        flags interval
        auto-merge
    }

    chain input {
        type filter hook input priority filter; policy accept;
        tcp dport $sstp_port ct state { new, established, related } accept
    }

    chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "sstp+" accept
        oifname "sstp+" ct state { established, related } accept
        ip saddr $sstp_net oifname != "sstp+" accept
        ip daddr $sstp_net ct state { established, related } accept
    }

    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip daddr $sstp_net accept
        ip saddr @site_nets accept
        ip daddr @site_nets accept
        iifname "sstp+" masquerade
    }

    chain mss_clamp {
        type filter hook forward priority mangle; policy accept;
        meta l4proto tcp tcp flags & (syn | rst) == syn tcp option maxseg size set rt mtu
    }
}
```

### 6.3 `/etc/systemd/system/sstpd.service`

```ini
[Unit]
Description=SSTP VPN server (accel-ppp)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
# 启动前：确保日志/运行目录存在，加载防火墙，开启 IP 转发
ExecStartPre=/bin/mkdir -p /var/log/accel-ppp /var/lib/accel-ppp
ExecStartPre=/usr/sbin/nft -f /etc/sstpd/sstpd.nft
ExecStartPre=/usr/sbin/sysctl -q net.ipv4.ip_forward=1
ExecStart=/usr/local/sbin/accel-pppd -c /etc/sstpd/sstpd.ini
# reload：让 accel-ppp 重读 /etc/sstpd/sstpd.ini（通过本机 CLI 通道）
ExecReload=/usr/local/bin/accel-cmd -H 127.0.0.1 -p 2001 reload
Restart=on-failure
RestartSec=3
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
```

### 6.4 `/etc/ppp/chap-secrets`（用户名 / 密码）

```text
# /etc/ppp/chap-secrets — SSTP 拨入账号（accel-ppp chap-secrets 后端）
# 格式: 用户名   服务名   密码           客户端IP(一般 *)
"ros1"  *  "ChangeMe123"  *
```

- 每行一个账号，用户名/密码两侧的引号保留，避免特殊字符被解析。
- 改完：执行 `systemctl reload sstpd`（或 `restart`）让新账号/新密码对**新拨号**生效；
  已建立的隧道不受影响。

### 6.5 `/etc/sstpd/routes.map`（站点回程路由）

```text
# 格式:  <chap-secrets 里的用户名>=<该站点内网网段>[,<网段>...]
ros1=192.168.30.0/24
#ros2=192.168.40.0/24,192.168.41.0/24
```

- 左值 = chap-secrets 里的用户名，右值 = 该站点（RouterOS 那一侧）的内网网段。
- 隧道建立后，服务端自动执行 `ip route replace <网段> via <客户端隧道IP> dev sstpN`
  并把网段加入 nft 的 `site_nets`（站点间互访免 SNAT）。
- 改完：让该隧道**断开重连一次**，或 `systemctl restart sstpd`。

### 6.6 `/etc/ppp/ip-up.d/95-sstpd-routes` 与 `ip-down.d/95-sstpd-routes`

这两个脚本由 accel-ppp 的 `pppd_compat` 通过 `/etc/ppp/ip-up` / `/etc/ppp/ip-down`
间接调用，负责按 `routes.map` 注入/回收站点回程路由和 `site_nets` 元素。仓库里已提供，
直接复制即可（见 §5.2），内容如下：

```sh
#!/bin/sh
# accel-ppp pppd_compat ip-up 钩子：隧道建立时注入站点回程路由
MAP=/etc/sstpd/routes.map
[ -r "$MAP" ] || exit 0

IFACE="${PPP_IFACE:-$1}"
REMOTE="${PPP_REMOTE:-$5}"
PEER="${PEERNAME:-}"

[ -n "$PEER" ] && [ -n "$IFACE" ] && [ -n "$REMOTE" ] || exit 0
case "$IFACE" in sstp*) ;; *) exit 0 ;; esac

grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$MAP" | while IFS= read -r pair; do
    u=${pair%%=*}
    nets=${pair#*=}
    [ "$u" = "$PEER" ] || continue
    for n in $(printf '%s' "$nets" | tr ',' ' '); do
        ip route replace "$n" via "$REMOTE" dev "$IFACE" 2>/dev/null \
            || logger -t sstpd-route "route replace failed: $n via $REMOTE dev $IFACE"
        nft add element inet sstpd site_nets "{ $n }" 2>/dev/null || true
    done
done
exit 0
```

`ip-down.d/95-sstpd-routes` 与上面逻辑对称，把 `ip route replace` 换成 `ip route del`、
`nft add element` 换成 `nft delete element`。仓库里已有完整文件。

### 6.7 `/etc/sysctl.d/99-sstpd.conf`

```text
# 开启 IPv4 转发（站点间路由 / NAT 必需）
net.ipv4.ip_forward = 1
```

---

## 7. systemd 管理命令

| 操作 | 命令 |
|---|---|
| 启动 | `systemctl start sstpd` |
| 停止 | `systemctl stop sstpd` |
| 重启 | `systemctl restart sstpd` |
| 重载配置 | `systemctl reload sstpd`（等价 `accel-cmd -H 127.0.0.1 -p 2001 reload`） |
| 开机自启 | `systemctl enable sstpd` |
| 取消自启 | `systemctl disable sstpd` |
| 查看日志 | `journalctl -u sstpd -f` |

> `reload` 只让 accel-ppp 重读 `/etc/sstpd/sstpd.ini`；改了 nft 规则、systemd unit、
> 证书文件路径以外的系统级配置时，用 `restart` 更稳妥。

---

## 8. 后续改配置：改哪个文件 + 怎么生效

| 想改什么 | 改哪个文件 | 生效命令 |
|---|---|---|
| 端口 | `sstpd.ini`(`[sstp] port`) + `sstpd.nft`(`sstp_port`) | `systemctl restart sstpd` |
| SSL 证书 | 覆盖证书文件，或改 `sstpd.ini` 的 `ssl-pemfile`/`ssl-keyfile` | `systemctl restart sstpd` |
| 隧道网段 | `sstpd.ini`(`[ip-pool]` + `[client-ip-range]`) + `sstpd.nft`(`sstp_net`) | `systemctl restart sstpd` |
| 用户名/密码 | `/etc/ppp/chap-secrets` | `systemctl reload sstpd`（或 restart）；已建立隧道不受影响 |
| 对端内网回程网段 | `/etc/sstpd/routes.map` | 让该隧道断开重连，或 `systemctl restart sstpd` |
| 防火墙规则 | `/etc/sstpd/sstpd.nft` | `systemctl restart sstpd`（ExecStartPre 会重新加载） |
| IP 转发 | `/etc/sysctl.d/99-sstpd.conf` | `sysctl --system` 或 `systemctl restart sstpd` |

> 记不清依赖关系时，保守做法：改完配置后 `systemctl restart sstpd`。

---

## 9. RouterOS 对端配置

仓库里的 [`routeros-sstp-client.rsc`](routeros-sstp-client.rsc) 是完整的 RouterOS v7
导入脚本，可在 `System → Scripts` 新建脚本、改参数后 Run。核心参数如下：

```routeros
:local server "sstp.example.com"   ; # 服务端公网 IP 或域名
:local port 443
:local user "ros1"
:local pass "ChangeMe123"
:local ifname "sstp-deb"
:local vpnnet "172.16.2.0/24"
:local siteA "10.0.0.0/24"         ; # Debian 那一侧的内网网段

/interface sstp-client add name=$ifname connect-to=$server port=$port \
  user=$user password=$pass \
  verify-server-certificate=no add-default-route=no use-peer-dns=yes \
  max-mtu=1400 disabled=no

/interface list member add list=LAN interface=$ifname
/ip route add dst-address=$vpnnet gateway=$ifname
/ip route add dst-address=$siteA gateway=$ifname
```

关键点：

- **必须**把隧道接口加进 `LAN` 接口列表，否则 RouterOS 默认防火墙会静默丢弃对端内网发来的包。
- `siteA` 换成 Debian 所在内网网段；RouterOS 自己的内网网段（站点 B）写进服务端 `routes.map`。
- 服务端只接受 MS-CHAPv2，RouterOS SSTP 客户端默认支持，通常无需额外设置；
  若你的版本支持认证协议限制，可再显式设为仅 MS-CHAPv2（参数名因版本而异，见脚本注释）。
- 自签证书阶段保持 `verify-server-certificate=no`；上正式证书后再按脚本 §6 打开校验。

---

## 10. 验证与排障

### 10.1 部署自检

```bash
sudo bash /root/sstp/verify.sh
```

会检查：accel-ppp 二进制与配置、证书与私钥匹配、systemd 状态、端口监听、TLS 握手、
nft 表 `inet sstpd`、IP 转发、`pppd_compat` / `chap-secrets` 等关键配置。

### 10.2 手工验证

```bash
ss -tlnp 'sport = :443' | grep accel-pppd   # 1. 端口在听吗
journalctl -u sstpd -f                       # 2. 拨号时的日志
ip route show                                # 3. 隧道建立后应出现到站点B网段的路由
nft list table inet sstpd                    # 4. 规则是否加载
```

> 注意：accel-ppp 的隧道接口名是 `sstp0` / `sstp1`（`sstp+`），不是旧方案的 `ppp+`。

### 10.3 连不上先查这 4 层（按顺序）

1. **TCP 层**：公网到 `443` 是否通（安全组 / 云防火墙 / 端口映射是否放行）。
2. **TLS 层**：`openssl s_client -connect 127.0.0.1:443 -servername sstp.example.com </dev/null` 能否拿到证书。
3. **PPP 认证**：用户名/密码是否和 `/etc/ppp/chap-secrets` 一致；RouterOS 认证方式应能用 MS-CHAPv2（默认支持）。
4. **路由层**：`routes.map` 是否写了站点 B 网段；RouterOS 是否把隧道接口加进 LAN 列表。

### 10.4 常见坑

| 现象 | 原因 / 处理 |
|---|---|
| 隧道建立后两端内网 ping 不通 | 回程路由没配对：查 `routes.map`、RouterOS 的 `siteA` 路由 + LAN 接口列表 |
| 改了 `chap-secrets` 新密码不生效 | 老隧道还连着，断开重连；不影响新账号 |
| 拨号立即断开、日志有 TLS 报错 | 证书路径/权限不对；`ssl-pemfile`/`ssl-keyfile` 与文件不一致 |
| 客户端用域名拨入、SNI 不匹配导致 TLS 失败 | 单域名场景保持 `sstpd.ini` 里 `host-name` 注释；多域名再启用 |
| `systemctl reload sstpd` 报连不上 2001 | `[cli] tcp=127.0.0.1:2001` 没配，或服务未启动 |

---

## 11. 证书维护（配置好证书后直接重启）

**本项目不包含证书部署脚本，也不包含证书自动续期。** 证书路径/文件配置好后，
直接 `systemctl restart sstpd` 生效（accel-ppp 在启动时读取证书）。

- **自签 → 正式证书**：把正式 `fullchain.pem` + `privkey.key` 覆盖到 `/etc/sstpd/certs/`，
  确认 `sstpd.ini` 里 `ssl-pemfile`/`ssl-keyfile` 路径一致，然后 `systemctl restart sstpd`。
- **到期续期**：用你的 ACME 工具续期后，把新证书覆盖到上述路径，`systemctl restart sstpd`。
- **RouterOS 开证书校验**：先配 NTP 对时，把 CA 链导入 `/certificate`，再对 `sstp-deb`
  打开 `verify-server-certificate=yes`（选择 CA 的参数名因版本而异，用 `?` 查看，
  常见为 `certificate` 或 `ca-certificate`）；要求 `connect-to` 用的主机名在证书 SAN 里，
  fullchain 含中间证书。

---

## 12. 卸载

```bash
sudo bash /root/sstp/uninstall.sh --yes --users ros1
```

脚本会：停止并禁用 `sstpd` 及相关旧单元、删除本仓库写入的配置 / 脚本 / 二进制 /
模块目录、删除 nft 表 `inet sstpd`，并按 `--users` 删除 `/etc/ppp/chap-secrets` 里的账号。
默认删除 `/etc/sstpd`（含证书目录）；想保留证书用 `--keep-certs`。
手工卸载等价命令（不删 chap-secrets 账号）：

```bash
sudo systemctl disable --now sstpd
sudo rm -f /etc/systemd/system/sstpd.service
sudo rm -rf /etc/sstpd
sudo rm -f /etc/ppp/ip-up.d/95-sstpd-routes /etc/ppp/ip-down.d/95-sstpd-routes
sudo rm -f /etc/sysctl.d/99-sstpd.conf
sudo rm -f /usr/local/sbin/accel-pppd /usr/local/bin/accel-cmd
sudo rm -rf /usr/local/lib64/accel-ppp
sudo nft delete table inet sstpd 2>/dev/null || true
sudo systemctl daemon-reload
```

> `/etc/ppp/chap-secrets` 里可能还有别的拨号账号，删除时请只删你新增的那几行，别整文件删。

---

## 13. 文件版本与许可

- 项目代码许可见 [`LICENSE`](LICENSE)。
- accel-ppp 本身由 [accel-ppp/accel-ppp](https://github.com/accel-ppp/accel-ppp) 提供，使用其自身许可。
- 本仓库只提供配置示例、systemd 单元、辅助脚本和使用文档。
