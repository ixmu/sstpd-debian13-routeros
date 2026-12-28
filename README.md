# Debian 13 SSTP 服务端 · 手动部署与使用手册

> 目标：把 **sstpd**（SSTP VPN 服务端）装到一台 **Debian 13（trixie）** 机器上，
> 供 **RouterOS** 通过 TCP 端口 + TLS(SSL) 拨入，做站点间组网（例如「国外端 ↔ 国内端」）。
>
> 本手册是**手动部署**版：端口 / SSL / 网段 / 用户名 / 密码这 5 项都由你显式写进配置文件，
> 之后所有调整也都是「改配置文件 + `systemctl`」，不再依赖任何一键脚本。

> 更深入的工程细节（性能实测、accel-ppp 对比、Windows 原生客户端扩展、完整自检清单）
> 见 [`README.detailed.md`](README.detailed.md)。

---

## 1. 项目介绍

| 项 | 说明 |
|---|---|
| 服务端 | `sstpd`（PyPI `sstp-server` 0.7.x，MIT）+ Debian 自带 `pppd` |
| 协议 | SSTP = PPP over TLS over TCP，默认 **TCP/443** |
| 认证 | **MS-CHAPv2**，用户名/密码写在 `/etc/ppp/chap-secrets` |
| 隧道网段 | 默认 `172.16.2.0/24`，服务端 `172.16.2.1`，客户端从池里自动分配 |
| TLS | 自签或正式证书，路径写进 `sstpd.ini` |
| 路由 | 隧道建立后按 `/etc/sstpd/routes.map` 自动注入回程路由 |
| 防火墙 | nftables 表 `inet sstpd`（开放端口 + 转发 + SNAT + MSS clamp） |
| 管理 | systemd：`sstpd.service`（主服务）+ `sstpd-firewall.service`（防火墙） |

**适用对端**：RouterOS（MikroTik）SSTP 客户端，用 `allow=mschap2`。
Debian 13 的 `ppp` 包**不含 EAP 插件**，所以 Windows 原生 SSTP（强制 EAP-MSCHAPv2）不能用。

---

## 2. 拓扑与数据流

```
站点B 内网 ── RouterOS ──(SSTP over TCP/443 over 公网)──> Debian 13(sstpd) ── 站点A 内网
               隧道网段 172.16.2.0/24
               服务端网关 172.16.2.1 / 客户端 172.16.2.2 .3 .4 ...
```

- 隧道只负责「两端之间」这一段；两端**内网互通**还需要：
  1. 服务端 `/etc/sstpd/routes.map` 里登记站点 B 的内网网段（服务端回程路由）；
  2. RouterOS 侧加一条到站点 A 内网网段的静态路由（见 §9）。
- 客户端「借服务端出公网」通过 nftables 的 `masquerade` 完成（§5.5 默认开启）。

---

## 3. 部署前要确定的 5 项配置

| # | 配置项 | 写进哪个文件 | 默认 / 示例 |
|---|---|---|---|
| 1 | 端口 | `sstpd.ini` 的 `listen_port` + `sstpd.nft` 的 `tcp dport` | `443` |
| 2 | SSL 证书 | `sstpd.ini` 的 `pem_cert` / `pem_key` | `/etc/sstpd/certs/fullchain.pem` + `privkey.key` |
| 3 | 网段 | `sstpd.ini` 的 `local` / `remote` + `sstpd.nft` 的地址池 | `172.16.2.1` / `172.16.2.0/24` |
| 4 | 用户名 | `/etc/ppp/chap-secrets` 第 1 列 | `ros1` |
| 5 | 密码 | `/etc/ppp/chap-secrets` 第 3 列 | `ChangeMe123`（**务必改掉**） |

> 端口若被占用就改 `4443`；网段必须选一段**和两端已有内网都不重叠**的私有网段。

---

## 4. 配置文件总览（核心）

所有配置都是普通文本文件。改完用 `systemctl restart` 生效，见 §8 的对应表。

| 路径 | 权限 | 作用 |
|---|---|---|
| `/etc/sstpd/sstpd.ini` | `640` | sstpd 主配置：监听地址/端口、证书路径、隧道地址池 |
| `/etc/ppp/options.sstpd` | `644` | pppd 参数：认证策略、MTU、DNS、保活 |
| `/etc/ppp/chap-secrets` | `600` | 拨入账号（用户名/密码） |
| `/etc/sstpd/routes.map` | `640` | 站点回程路由映射：`用户名=内网网段` |
| `/etc/sstpd/sstpd.nft` | `644` | nftables 防火墙/NAT/MSS 规则 |
| `/etc/systemd/system/sstpd.service` | `644` | 主服务 unit |
| `/etc/systemd/system/sstpd-firewall.service` | `644` | 防火墙 unit |
| `/etc/sysctl.d/99-sstpd.conf` | `644` | 开启 IP 转发 |
| `/etc/ppp/ip-up.d/95-sstpd-routes` | `755` | 隧道建立时注入回程路由 |
| `/etc/ppp/ip-down.d/95-sstpd-routes` | `755` | 隧道断开时回收回程路由 |

---

## 5. 完整配置文件内容

> 下面每个文件都可**整段照抄**，只需替换 §3 里你确定的 5 项值。
> 本手册示例统一用：端口 `443`、证书 `/etc/sstpd/certs/fullchain.pem`/`privkey.key`、
> 网段 `172.16.2.0/24`/网关 `172.16.2.1`、账号 `ros1:ChangeMe123`、对端内网 `192.168.30.0/24`。

### 5.1 `/etc/sstpd/sstpd.ini`

```ini
[DEFAULT]
log_level = 20
pppd = /usr/sbin/pppd

[sstpd]
listen = 0.0.0.0
listen_port = 443
pem_cert = /etc/sstpd/certs/fullchain.pem
pem_key  = /etc/sstpd/certs/privkey.key
local  = 172.16.2.1
remote = 172.16.2.0/24
pppd_config = /etc/ppp/options.sstpd
```

### 5.2 `/etc/ppp/options.sstpd`

```text
name sstpd
refuse-eap
refuse-pap
refuse-chap
refuse-mschap
require-mschap-v2
auth
nodefaultroute
nologfd
nopcomp
noaccomp
noccp
nobsdcomp
novj
mtu 1400
mru 1400
lcp-echo-interval 20
lcp-echo-failure 4
lcp-restart 5
lcp-max-configure 10
ms-dns 223.5.5.5
ms-dns 8.8.8.8
```

> `require-mschap-v2` 表示**只接受 MS-CHAPv2**；RouterOS 侧要用 `allow=mschap2`。

### 5.3 `/etc/ppp/chap-secrets`（用户名 / 密码）

每行 4 个字段，**用 Tab 分隔**：`"用户名"  *  "密码"  *`

```text
# Secrets for authentication using CHAP
# client        server  secret                  IP addresses
"ros1"          *       "ChangeMe123"           *
```

用命令安全追加（避免手工打 Tab 出错）：

```bash
printf '"%s"\t*\t"%s"\t*\n' "ros1" "ChangeMe123" >> /etc/ppp/chap-secrets
chmod 600 /etc/ppp/chap-secrets
```

### 5.4 `/etc/sstpd/routes.map`（站点回程路由）

格式：`<chap-secrets 里的用户名>=<该站点内网网段>[,<网段>...]`

```text
# 隧道建立后由 ip-up.d 自动注入，无需手工 ip route
ros1=192.168.30.0/24
```

- 站点 B 的内网网段写这里；多个网段用逗号隔开。
- 改完本文件，让对应隧道**断开重连一次**（或 `systemctl restart sstpd`）即生效。

### 5.5 `/etc/sstpd/sstpd.nft`

```nft
table inet sstpd {
    set site_nets {
        type ipv4_addr
        flags interval
        auto-merge
    }

    chain input {
        type filter hook input priority filter; policy accept;
        tcp dport 443 ct state { new, established, related } accept
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
        iifname "ppp+" accept
        oifname "ppp+" ct state { established, related } accept
        ip saddr 172.16.2.0/24 oifname != "ppp+" accept
        ip daddr 172.16.2.0/24 ct state { established, related } accept
    }
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        ip daddr 172.16.2.0/24 accept
        ip daddr @site_nets accept
        iifname "ppp+" masquerade
    }
    chain mss_clamp {
        type filter hook forward priority mangle; policy accept;
        meta l4proto tcp tcp flags & (syn | rst) == syn tcp option maxseg size set rt mtu
    }
}
```

> 改端口时，`tcp dport 443` 和 `sstpd.ini` 的 `listen_port` 要一起改。
> 改网段时，`172.16.2.0/24` 三处（forward + postrouting）和 `sstpd.ini` 的 `local`/`remote` 要一起改。

### 5.6 `/etc/systemd/system/sstpd.service`

```ini
[Unit]
Description=SSTP VPN server (sstpd)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/opt/sstpd/bin/sstpd -f /etc/sstpd/sstpd.ini -s sstpd
Restart=always
RestartSec=3
LimitNOFILE=8192

[Install]
WantedBy=multi-user.target
```

### 5.7 `/etc/systemd/system/sstpd-firewall.service`

```ini
[Unit]
Description=SSTP nftables rules
Before=sstpd.service
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStartPre=-/usr/sbin/nft delete table inet sstpd
ExecStart=/usr/sbin/nft -f /etc/sstpd/sstpd.nft
ExecStop=-/usr/sbin/nft delete table inet sstpd

[Install]
WantedBy=multi-user.target
```

### 5.8 `/etc/sysctl.d/99-sstpd.conf`

```text
net.ipv4.ip_forward = 1
net.ipv4.conf.all.rp_filter = 1
```

### 5.9 `/etc/ppp/ip-up.d/95-sstpd-routes`

```sh
#!/bin/sh
# pppd 2.5.2 的 ip-up 只传 5 个参数，用户名在环境变量 PEERNAME 里。
# $1=接口 $2=tty $3=速率 $4=本端IP $5=对端IP / IFNAME PPP_LOCAL PPP_REMOTE PEERNAME
MAP=/etc/sstpd/routes.map
[ -r "$MAP" ] || exit 0
IFACE="${IFNAME:-$1}"; REMOTE="${PPP_REMOTE:-$5}"; PEER="${PEERNAME:-$6}"
[ -n "$PEER" ] && [ -n "$IFACE" ] && [ -n "$REMOTE" ] || exit 0
case "$IFACE" in ppp*) ;; *) exit 0 ;; esac
grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$MAP" | while IFS= read -r pair; do
    u=${pair%%=*}; nets=${pair#*=}
    [ "$u" = "$PEER" ] || continue
    for n in $(echo "$nets" | tr ',' ' '); do
        ip route replace "$n" via "$REMOTE" dev "$IFACE" \
            || logger -t sstpd-route "route replace failed: $n via $REMOTE dev $IFACE"
        nft add element inet sstpd site_nets "{ $n }" 2>/dev/null || true
    done
done
exit 0
```

### 5.10 `/etc/ppp/ip-down.d/95-sstpd-routes`

```sh
#!/bin/sh
MAP=/etc/sstpd/routes.map
[ -r "$MAP" ] || exit 0
IFACE="${IFNAME:-$1}"; REMOTE="${PPP_REMOTE:-$5}"; PEER="${PEERNAME:-$6}"
[ -n "$PEER" ] && [ -n "$REMOTE" ] || exit 0
grep -vE '^[[:space:]]*#|^[[:space:]]*$' "$MAP" | while IFS= read -r pair; do
    u=${pair%%=*}; nets=${pair#*=}
    [ "$u" = "$PEER" ] || continue
    for n in $(echo "$nets" | tr ',' ' '); do
        ip route del "$n" via "$REMOTE" 2>/dev/null
        nft delete element inet sstpd site_nets "{ $n }" 2>/dev/null || true
    done
done
exit 0
```

---

## 6. 部署步骤（按顺序执行）

以下命令都假设你以 `root` 执行（否则每行前面加 `sudo`）。

### 6.1 装依赖

```bash
apt-get update
apt-get install -y --no-install-recommends ca-certificates ppp openssl python3-venv python3-pip nftables
```

### 6.2 装 sstpd

```bash
python3 -m venv /opt/sstpd
/opt/sstpd/bin/pip install -U pip wheel
/opt/sstpd/bin/pip install sstp-server
/opt/sstpd/bin/sstpd --help   # 确认可执行文件存在
```

> **不要** `apt install sstp-client`：它会带入 `sstp-pppd-plugin.so`，
> 让 sstpd 启用 Crypto Binding，实测会导致 RouterOS 客户端被服务端 ABORT。

### 6.3 准备证书（SSL）

**A. 自签（先把链路跑通，之后可换正式证书）**

```bash
mkdir -p /etc/sstpd/certs
openssl req -x509 -newkey rsa:3072 -sha256 -days 825 -nodes \
  -keyout /etc/sstpd/certs/privkey.key \
  -out    /etc/sstpd/certs/fullchain.pem \
  -subj "/CN=sstp.example.com" \
  -addext "subjectAltName=DNS:sstp.example.com,IP:127.0.0.1,IP:172.16.2.1" \
  -addext "basicConstraints=critical,CA:TRUE" \
  -addext "keyUsage=digitalSignature,keyEncipherment,keyCertSign" \
  -addext "extendedKeyUsage=serverAuth"
chmod 600 /etc/sstpd/certs/privkey.key
chmod 644 /etc/sstpd/certs/fullchain.pem
```

**B. 已有证书**：直接把 `fullchain.pem`（叶子证书在前、中间 CA 依次在后）和私钥放到
`/etc/sstpd/certs/`，文件名对上 `sstpd.ini` 里的路径即可。私钥建议 `600`。

> RouterOS 侧若开 `verify-server-certificate=yes`，`connect-to` 用的主机名必须在证书 SAN 里；
> 自签阶段先保持 `verify-server-certificate=no`。

### 6.4 写配置文件

把 §5 的 5.1 ~ 5.10 逐个写进对应路径。快速写法（`mkdir` + `install` 生成目录和权限）：

```bash
mkdir -p /etc/sstpd /etc/ppp /etc/systemd/system /etc/sysctl.d /etc/ppp/ip-up.d /etc/ppp/ip-down.d
# 把 5.1~5.10 的正文粘贴到各文件后，统一收紧权限：
chmod 640 /etc/sstpd/sstpd.ini /etc/sstpd/routes.map
chmod 644 /etc/ppp/options.sstpd /etc/sstpd/sstpd.nft
chmod 644 /etc/systemd/system/sstpd.service /etc/systemd/system/sstpd-firewall.service
chmod 644 /etc/sysctl.d/99-sstpd.conf
chmod 600 /etc/ppp/chap-secrets
chmod 755 /etc/ppp/ip-up.d/95-sstpd-routes /etc/ppp/ip-down.d/95-sstpd-routes
```

### 6.5 应用 sysctl 与防火墙，启动服务

```bash
sysctl --system
nft -c -f /etc/sstpd/sstpd.nft          # 语法自检，无输出即通过
systemctl daemon-reload
systemctl enable --now sstpd-firewall sstpd
```

### 6.6 验证

```bash
systemctl is-active sstpd sstpd-firewall
ss -tlnp 'sport = :443'                 # 应看到 sstpd 在监听
journalctl -u sstpd -f                  # 看实时日志
```

---

## 7. systemd 管理 sstpd（启动 / 停止 / 重启 / 重载 / 状态）

配置文件固定为 `/etc/sstpd/sstpd.ini`，服务由 systemd 管理：主服务 `sstpd.service`，防火墙 `sstpd-firewall.service`。

| 操作 | 命令 |
|---|---|
| 启动 | `systemctl start sstpd` |
| 停止 | `systemctl stop sstpd` |
| 重启 | `systemctl restart sstpd` |
| 重载 | sstpd 无热重载，统一用重启（见下） |
| 状态 | `systemctl status sstpd` |
| 开机自启 | `systemctl enable sstpd sstpd-firewall` |
| 日志 | `journalctl -u sstpd -f` |

```bash
systemctl start sstpd                      # 启动
systemctl stop sstpd                       # 停止
systemctl restart sstpd                    # 重启（改配置后生效）
systemctl status sstpd sstpd-firewall      # 看状态
systemctl enable sstpd sstpd-firewall      # 开机自启
systemctl restart sstpd-firewall           # 单独重载 nft 防火墙规则
journalctl -u sstpd -n 100 --no-pager      # 最近日志
journalctl -u sstpd -f                     # 跟随日志
```

> **关于「重载」**：sstpd 不处理 SIGHUP，证书和 `sstpd.ini` 只在启动时读一次，因此没有真正的热重载。
> 改配置后一律 `systemctl restart sstpd`，不要依赖 `systemctl reload sstpd`。
> 防火墙规则改动用 `systemctl restart sstpd-firewall` 生效。
> 新增/修改 unit 文件后要先 `systemctl daemon-reload`，再 `enable --now`。

---

## 8. 后续改配置：改哪个文件 + 怎么生效

| 想改什么 | 改哪个文件 | 生效命令 |
|---|---|---|
| 端口 | `sstpd.ini`(`listen_port`) + `sstpd.nft`(`tcp dport`) | `systemctl restart sstpd-firewall sstpd` |
| SSL 证书 | `sstpd.ini`(`pem_cert`/`pem_key`)，或直接覆盖证书文件 | `systemctl restart sstpd` |
| 隧道网段 | `sstpd.ini`(`local`/`remote`) + `sstpd.nft`(3 处地址池) | `systemctl restart sstpd-firewall sstpd` |
| 用户名/密码 | `/etc/ppp/chap-secrets` | **新拨号立即生效**（已建立的隧道不受影响）；无需重启 |
| DNS / MTU / 保活 | `/etc/ppp/options.sstpd` | `systemctl restart sstpd` |
| 对端内网回程网段 | `/etc/sstpd/routes.map` | 让该隧道**断开重连一次**，或 `systemctl restart sstpd` |
| IP 转发 | `/etc/sysctl.d/99-sstpd.conf` | `sysctl --system` |
| 防火墙规则 | `/etc/sstpd/sstpd.nft` | `systemctl restart sstpd-firewall` |

> 记不住谁依赖谁？保守做法：改任何文件后 `systemctl restart sstpd-firewall sstpd`。

---

## 9. RouterOS 对端配置

在 RouterOS 侧建 SSTP 客户端（`System → Scripts` 新建，改完参数 Run）：

```routeros
:local server "sstp.example.com"   ; # 服务端公网 IP 或域名
:local port 443
:local user "ros1"
:local pass "ChangeMe123"
:local ifname "sstp-deb"
:local vpnnet "172.16.2.0/24"
:local siteA "10.0.0.0/24"         ; # Debian 那一侧的内网网段

/interface sstp-client add name=$ifname connect-to=$server port=$port \
  user=$user password=$pass domain="" allow=mschap2 \
  use-ssl=yes verify-server-certificate=no peer-certificate-required=no \
  add-default-route=no use-peer-dns=yes mtu=1400 mru=1400 disabled=no

/interface list member add list=LAN interface=$ifname
/ip route add dst-address=$vpnnet gateway=$ifname
/ip route add dst-address=$siteA gateway=$ifname
```

关键点：

- **必须**把隧道接口加进 `LAN` 接口列表，否则 RouterOS 默认防火墙会静默丢弃对端内网发来的包。
- `siteA` 换成 Debian 所在内网网段；RouterOS 自己的内网网段（站点 B）写进服务端 `routes.map`。
- 自签证书阶段保持 `verify-server-certificate=no`；上正式证书后再开校验（见 §11）。

---

## 10. 验证与排障

**服务端自检**

```bash
ss -tlnp 'sport = :443' | grep sstpd       # 1. 端口在听吗
journalctl -u sstpd -f                     # 2. 拨号时的日志
ip route show                             # 3. 隧道建立后应出现到站点B网段的路由
nft list table inet sstpd                 # 4. 规则是否加载
```

**连不上先查这 4 层（按顺序）**

1. **TCP 层**：公网到 `443` 是否通（安全组/云防火墙/端口映射是否放行）。
2. **TLS 层**：`openssl s_client -connect 127.0.0.1:443 </dev/null` 能拿到证书指纹吗。
3. **PPP 认证**：用户名/密码是否和 `/etc/ppp/chap-secrets` 一致；RouterOS 是否 `allow=mschap2`。
4. **路由层**：`routes.map` 是否写了站点 B 网段；RouterOS 是否把隧道接口加进 LAN 列表。

**常见坑**

| 现象 | 原因 / 处理 |
|---|---|
| 拨号后立即断开，日志 `Crypto Binding is invalid` | 误装了 `sstp-client`，`mv /usr/lib/pppd/*/sstp-pppd-plugin.so{,.disabled}` 后重启 |
| 隧道能建立、两端 ping 不通 | 回程路由没配对：查 `routes.map` 和 RouterOS 的 `siteA` 路由 + LAN 接口列表 |
| 改了 `chap-secrets` 新密码不生效 | 老隧道还连着，断开重连；不影响新账号 |
| `pppd: unrecognized option 'max-configs'` | ppp 2.5.2 没有该选项，应写 `lcp-max-configure` |

---

## 11. 证书维护（配置好证书后直接重启即可）

> 不需要任何证书部署脚本：证书路径/文件配置好后，直接 `systemctl restart sstpd` 生效
> （sstpd 只在启动时读证书）。

- **自签 → 正式证书**：把正式 `fullchain.pem` + `privkey.key` 覆盖到 `/etc/sstpd/certs/`，
  确认 `sstpd.ini` 里 `pem_cert`/`pem_key` 路径一致，然后 `systemctl restart sstpd`。
- **到期续期**：续期后同样覆盖文件 + `systemctl restart sstpd`。
- **RouterOS 开证书校验**：先配 NTP 对时，上传 CA 链，然后
  `/interface sstp-client set [find name=sstp-deb] verify-server-certificate=yes ca-certificate=你的CA`；
  要求 `connect-to` 的主机名在证书 SAN 里，fullchain 含中间证书。

---

## 12. 卸载

```bash
systemctl disable --now sstpd sstpd-firewall
rm -f /etc/systemd/system/sstpd.service /etc/systemd/system/sstpd-firewall.service
rm -rf /etc/sstpd /opt/sstpd
rm -f /etc/ppp/options.sstpd /etc/ppp/ip-up.d/95-sstpd-routes /etc/ppp/ip-down.d/95-sstpd-routes
rm -f /etc/sysctl.d/99-sstpd.conf
nft delete table inet sstpd 2>/dev/null || true
systemctl daemon-reload
```

> `/etc/ppp/chap-secrets` 里可能还有别的拨号账号，删除时请只删你新增的那几行，别整文件删。
