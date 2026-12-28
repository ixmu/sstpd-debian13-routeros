# Debian 13 SSTP 服务端 + RouterOS 组网（隧道网段 172.16.2.0/24，两端内网互通）

## 0. 结论速览

| 项目 | 选择 | 原因 |
|---|---|---|
| 服务端软件 | **sstpd**（PyPI `sstp-server` 0.7.x，<https://github.com/sorz/sstp-server>，MIT） | Debian 13 仓库里**没有**任何 SSTP 服务端（`apt-cache search sstp` 只有 `sstp-client`，是客户端）；也没有 accel-ppp 包。sstp-server 有 **cp313 manylinux x86_64 wheel、零第三方依赖**，Debian 13 上不需要 gcc/make |
| PPP/认证层 | 发行版自带 **pppd 2.5.2** | sstpd 自己只做 SSTP 帧封装，PPP/IPCP/认证交给 pppd，行为与 openswan/L2TP 一致，排障手段成熟 |
| 认证 | **MS-CHAPv2**（用户名/口令写在 `/etc/ppp/chap-secrets`） | Debian 的 ppp 包**不含任何 EAP 插件**，所以 Windows 原生 SSTP（强制 EAP-MSCHAPv2）不能用，见「扩展 C」；RouterOS 的 SSTP 客户端用的正是 MS-CHAPv2 |
| 防火墙 | **nftables**（独立表 `inet sstpd`，不动你已有规则） | Debian 13 默认 nftables；脚本用独立表，可单独停/删 |
| 隧道网段 | **172.16.2.0/24**，服务端 `172.16.2.1` | 按你的要求固定；客户端从池里自动分配（实测拿到 .2/.3/.4…） |
| 端口 | **TCP/443** | SSTP 标准端口，穿透性好；冲突时改 4443 |
| 证书 | **路径由你手工指定**（`TLS_CERT`/`TLS_KEY` 绝对路径），脚本原地引用，不复制不搬动 | 后续 `acme.sh --install-cert` / `certbot --deploy-hook` 直接往同一路径写新证书即可，见 §4 |
| 续期自动化 | `sstpd-cert.path` + 每小时 `sstpd-cert.timer` → `sstpd-deploy-cert`：校验（链序/私钥匹配/未过期/SAN）通过才 `try-restart`，起不来自动回滚上一版 | sstpd 不响应 SIGHUP，证书只在启动时读一次 → 「自动续期」= 「校验后自动重启」，中断 1~3 秒，RouterOS 自己会重连 |
| 交付物 | 项目目录 **`/root/sstp/`**：`install-sstpd.sh`（幂等一键）、`deploy-cert.sh`（证书部署/回滚）、`verify.sh`（只读自检）、`uninstall.sh`（卸载）、`routeros-sstp-client.rsc`（对端脚本）、`examples/`、本 README | 在 Debian 13 沙箱里跑通完整拨号 + 跨站点转发 + 证书轮换/回滚（见 §12）；脚本不依赖自身所在位置，放哪都能跑 |

```
站点A（Debian 所在内网 10.0.0.0/24）             站点B（RouterOS 后面 192.168.30.0/24）
+------------------+   TCP/443 TLS   +-------------------+
| 10.0.0.10 业务机 |  <------------> | 192.168.30.50 PC  |
+------------------+                 +-------------------+
        ^                                     |
        |                                     | (SSTP 客户端拨出)
+------------------+                          v
| Debian 13 sstpd  |   ppp0     SSTP 隧道   +------------------+
| 10.0.0.4 (eth0)  |  172.16.2.1 <=======>  | RouterOS v7      |
| 隧道池           |  172.16.2.0/24          | sstp-client 接口 |
| 172.16.2.0/24    |                        | 172.16.2.2       |
+------------------+                        | LAN 192.168.30.1 |
                                            +------------------+

互通 = 三张路由表各就各位：
  Debian:   192.168.30.0/24 via 172.16.2.2 dev ppp0   ← 脚本自动注入（隧道建立时）
  RouterOS: 172.16.2.0/24   via sstp 接口             ← 你要手工加（.rsc 里有）
            10.0.0.0/24     via sstp 接口             ← 你要手工加（.rsc 里有）
  站点A路由器: 192.168.30.0/24 -> 10.0.0.4            ← 你要在站点A的路由器上加
```

> **重要**：sstpd 是 **单进程 Python**，TLS 与 SSTP 帧封装全部在那一个线程里完成。沙箱实测：**单会话跑到 272 Mbit/s 时已经占满 1 个核，两条会话并发合计只有 299 Mbit/s**（加 vCPU 不解决问题，见 §15.1）。跑几条隧道做内网互通/运维通道完全够，但**不适合当大流量出口**。大流量建议 WireGuard，或把 SSTP 只作为“只能出 443”时的兜底通道；确实需要 SSTP 高吞吐时看 §15（accel-ppp 同机实测对比）。

---

## 1. 前置条件（先自查，能省一小时）

**你的域名必须解析到「客户端真能连到这台 Debian 机器 443」的地址。** 你这台机器 `eth0 = 10.0.0.4/24`（RFC1918），默认路由走 `tun0`（openconnect-gateway），所以它**没有公网网卡地址**，上游必须做端口转发：

```
互联网 -> 公网IP:443 -> (DNAT/端口映射) -> 10.0.0.4:443
```

自查清单（**在 Debian 机器上执行**）：

```bash
# a. 443 是否被占用（openconnect 用的是 2443，一般不冲突，但要确认）
ss -tlnp 'sport = :443'

# b. 当前防火墙规则（为空最好；有 default-deny 的话 install 脚本会另建独立表，不会覆盖你）
nft list ruleset | head -40; iptables -S | head -20

# c. 内核/发行版
. /etc/os-release; echo $PRETTY_NAME; uname -r

# d. 有没有 /dev/ppp（pppd 需要；Debian 的 ppp 包自带 ppp 模块/udev 规则）
ls -l /dev/ppp || modprobe ppp_generic && ls -l /dev/ppp
```

**在站点B（RouterOS 或任意能出公网的机器）验证外部可达**：

```bash
nc -vz <你的域名> 443           # 或 /tool fetch /ping；Windows 用 Test-NetConnection
```

连不上就先解决端口映射/安全组，**别在服务端找原因**——SSTP 建不出来的头号原因就是 TCP 层不通。

其它前提：`apt` 能出网（要装 ppp/nftables/python3-venv/python3-pip 并从 PyPI 拉 wheel）；时间同步正确（TLS 证书校验）；机器上别装 `sstp-client`（见 §8 的 Crypto Binding 坑）。

---

## 2. 一键安装（你有域名证书，用这条）

**项目目录固定为 `/root/sstp/`**（配置产物不在这里，见下面的路径分工）。

### 2.0 放到 Debian 上（在你自己的机器上执行）

```bash
SERVER=root@<这台Debian的SSH地址>        # 直连公网填 IP；经跳板/非常规端口加 -p

# 方式一（推荐）：从 GitHub 克隆，以后 git pull 就能更新
ssh $SERVER 'git clone https://github.com/ixmu/sstpd-debian13-routeros.git /root/sstp'

# 方式二：直接 scp 整个目录
ssh $SERVER 'install -d -m 700 /root/sstp /root/sstp/cert'
scp install-sstpd.sh deploy-cert.sh verify.sh uninstall.sh \
    routeros-sstp-client.rsc README.md LICENSE $SERVER:/root/sstp/
scp -r examples $SERVER:/root/sstp/
scp fullchain.pem privkey.key $SERVER:/root/sstp/cert/       # 文件名/目录随你，路径记准就行
```

仓库里应有的东西（`cert/`、`*.pem`、`*.key` 已在 `.gitignore` 里，**私钥不会被提交**）：

```
/root/sstp/
├── install-sstpd.sh              # 幂等一键安装（7 步，可反复重跑）
├── deploy-cert.sh                # 证书登记/校验/部署/回滚（安装时复制成 /usr/local/bin/sstpd-deploy-cert）
├── verify.sh                     # 只读自检，PASS/WARN/FAIL 计数
├── uninstall.sh                  # 卸载，只删带 managed-by 标记的自己人
├── routeros-sstp-client.rsc      # 对端 RouterOS 脚本（参数集中在开头 8 行）
├── examples/                     # routes.map / cert-path.env 样例 + 续期接法
└── cert/                         # 你的证书原件（只是示例位置，放哪都行）
```

路径分工（记住这三条就不迷路）：

| 目录 | 内容 | 谁写的 |
|---|---|---|
| `/root/sstp/` | 交付脚本 + 你的证书原件（示例路径） | 你 |
| `/etc/sstpd/` | 运行配置：`sstpd.ini`、`routes.map`、`sstpd.nft`、`cert-path.env` | 安装脚本 |
| `/var/lib/sstpd/` | 已生效证书指纹 + 上一版证书备份（回滚用） | `deploy-cert.sh` |
| `/opt/sstpd/` | Python venv（sstpd 程序本体） | 安装脚本 |

### 2.1 安装（在 Debian 上执行，2 条命令）

```bash
TLS_CERT=/root/sstp/cert/fullchain.pem \
TLS_KEY=/root/sstp/cert/privkey.key \
CERT_HOST=sstp.example.com \
CLIENT_USERS="ros1:改成强口令" \
bash /root/sstp/install-sstpd.sh

bash /root/sstp/verify.sh          # 只读自检：PASS/WARN/FAIL 计数，FAIL 才需要处理
```

**证书路径就是你给的这两个绝对路径**，脚本原地引用：不复制、不改名、不改权限、不改属主，`sstpd.ini` 里的 `pem_cert`/`pem_key` 直接写它们（细节见 §4.1）。sstpd 以 root 运行，所以路径在 0700 的 `/root/` 下也没问题；权限建议 `644`/`600`。

证书链要求：叶子在前、中间 CA 依次在后，拼在同一个文件里（`cat leaf.pem intermediate.pem > fullchain.pem`），**不要**塞根证书。

`CERT_HOST` 可以省略（脚本自动取证书 SAN 的第一条 DNS 名），显式给的好处是路径写错、SAN 对不上会**在装的时候**就报出来。

也可以先登记再装（`deploy-cert.sh set` 会当场校验一次，路径写错立刻知道）：

```bash
bash /root/sstp/deploy-cert.sh set \
     --cert /root/sstp/cert/fullchain.pem --key /root/sstp/cert/privkey.key \
     --host sstp.example.com
bash /root/sstp/install-sstpd.sh          # 会读 /etc/sstpd/cert-path.env，不用再给 TLS_CERT/TLS_KEY
```

脚本结束会打印证书 subject/issuer/SAN/链张数/到期时间/SHA1+SHA256 指纹（**记下来，RouterOS 校验证书时要用**）、新建账号的口令、以及 acme.sh / certbot 的现成接法。

还没有证书、想先把链路跑通（自签兜底，之后用同一套命令换成正式证书即可）：

```bash
CERT_CN=sstp.example.com CLIENT_USERS="ros1" bash /root/sstp/install-sstpd.sh
```

常用覆盖项（全部是环境变量，改完直接重跑同一个脚本，幂等）：

| 变量 | 默认 | 说明 |
|---|---|---|
| `LISTEN_ADDR` / `LISTEN_PORT` | `0.0.0.0` / `443` | sstpd 0.7.x 只监听 IPv4；端口冲突就改 4443 |
| `PPP_LOCAL` / `PPP_POOL` | `172.16.2.1` / `172.16.2.0/24` | 隧道网关 / 客户端池。脚本会检查它是否和本机已有网段重叠 |
| `PPP_RANGE` | 空（整段） | 想限制分配范围写 `172.16.2.10-172.16.2.50` |
| `PPP_DNS` | `223.5.5.5 8.8.8.8` | 下发给客户端的 DNS；想让站点B用站点A内网 DNS 就改成内网 DNS 地址 |
| `PPP_MTU` | `1400` | SSTP 开销大（TLS+HTTP+IP+TCP），**不要**调回 1500 |
| `CLIENT_USERS` | `ros1` | 空格分隔：`user` 自动生成强口令，`user:口令` 指定口令；已存在的用户不会被改口令 |
| `MASQ` | `1` | 0 = 不生成 SNAT 规则 |
| `KEEP_SOURCE` | `1` | 1 = 站点内网之间保留真实源地址（需要两端有回程路由）；0 = 隧道来包全 SNAT（省事，但对端看不到真实源 IP） |
| `ENABLE_FW` | `1` | 0 = 完全不碰防火墙，你自己接管 |
| `TLS_CERT` / `TLS_KEY` | 空 | **你的证书/私钥绝对路径**（原地引用）；都不给则自签到 `/etc/sstpd/certs/` |
| `CERT_HOST` | 自动取 SAN | 校验用域名：`deploy-cert.sh` 用它检查新证书 SAN、`connect-to` 用它 |
| `CERT_CN` / `CERT_SAN` | `sstp.example.com` | 只在自签时用到 |
| `CERT_AUTO_RELOAD` | `1` | 1 = 安装 `sstpd-deploy-cert` + `sstpd-cert.path`/`.timer`（证书覆盖即自动生效）；0 = 关掉，换证书手工 `systemctl restart sstpd` |

### 2.2 改参数 / 换证书 / 卸载

```bash
# 改参数（网段、端口、加用户…）：改环境变量重跑同一个脚本，幂等，不会重复追加配置
bash /root/sstp/install-sstpd.sh            # 按需在前面加环境变量

# 只改对端站点网段：编辑 routes.map 后，让那条隧道断开重连一次即可（钩子会重新注入路由），不必重跑脚本
vi /etc/sstpd/routes.map                    # 格式  ros1=192.168.30.0/24
                                            #       ros2=192.168.40.0/24,192.168.41.0/24

# 换证书：把新文件覆盖到登记路径就行，1 分钟内自动校验并生效（校验不过不会重启，会回滚）
/usr/local/bin/sstpd-deploy-cert status     # 看当前生效的指纹/剩余天数
/usr/local/bin/sstpd-deploy-cert check      # 只校验不重启（换之前先跑它心里有底）
/usr/local/bin/sstpd-deploy-cert install --cert /path/new-fullchain.pem --key /path/new-privkey.key   # 想立刻生效

# 卸载（只删自己创建的东西；你的证书、/root/sstp 项目目录、routes.map 默认保留）
bash /root/sstp/uninstall.sh --yes
bash /root/sstp/uninstall.sh --yes --users ros1,ros2   # 顺带删掉这两个账号
bash /root/sstp/uninstall.sh --yes --keep-accounts     # 连 /etc/ppp/chap-secrets 的改动也不动
```

`uninstall.sh` 只删文件里带 `managed-by: sstpd-debian13` 标记的配置和 `/etc/sstpd`、`/opt/sstpd`、`/var/lib/sstpd` 三个自有目录，不会碰你原有的 nftables 表和 ppp 配置。


---

## 3. 手工等价步骤（脚本不方便用、或想理解每一步时）

```bash
apt-get update && apt-get install -y --no-install-recommends ca-certificates ppp openssl python3-venv python3-pip nftables
python3 -m venv /opt/sstpd && /opt/sstpd/bin/pip install -U pip && /opt/sstpd/bin/pip install sstp-server
# 不要 apt install sstp-client：它带来 sstp-pppd-plugin.so，会让 sstpd 启用 Crypto Binding（§8）

# 手工版把证书放在 /etc/sstpd/certs/ 下（脚本版不搬：pem_cert/pem_key 直接写你给的路径）
cat > /etc/sstpd/sstpd.ini <<'INI'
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
INI
chmod 640 /etc/sstpd/sstpd.ini

cat > /etc/ppp/options.sstpd <<'OPT'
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
OPT
# 注意：ppp 2.5.2 里没有 max-configs 这个选项名，写它会 pppd exit 2

printf '"ros1"\t*\t"改成强口令"\t*\n' >> /etc/ppp/chap-secrets; chmod 600 /etc/ppp/chap-secrets

# /etc/systemd/system/sstpd.service 、/etc/sstpd/sstpd.nft 、/etc/ppp/ip-up.d/95-sstpd-routes
# 三个文件直接跑一次 install-sstpd.sh 生成再抄出来最省事（本脚本幂等，可随时重跑）

sysctl -w net.ipv4.ip_forward=1
nft -f /etc/sstpd/sstpd.nft
systemctl daemon-reload && systemctl enable --now sstpd-firewall sstpd
journalctl -u sstpd -f
```

生成物清单（都在 `/etc/sstpd/` 或标注位置，均带 `# managed-by: install-sstpd.sh` 标记）：

| 路径 | 权限 | 作用 |
|---|---|---|
| `/opt/sstpd/` | – | Python venv + sstpd 可执行文件 |
| `/etc/sstpd/sstpd.ini` | 640 | sstpd 主配置（监听/证书/池） |
| `/etc/sstpd/certs/` | 600 | 自签时证书落这里；外部证书原地引用 |
| `/etc/ppp/options.sstpd` | 644 | pppd 参数（认证策略、MTU、DNS、保活） |
| `/etc/ppp/chap-secrets` | 600 | 拨入账号（脚本只追加，不改已存在用户） |
| `/etc/sstpd/routes.map` | 640 | **多站点内网互通的核心表**：`用户名=站点网段` |
| `/etc/ppp/ip-up.d/95-sstpd-routes`<br>`/etc/ppp/ip-down.d/95-sstpd-routes` | 755 | 隧道 up/down 时自动 `ip route replace/del` + 增删 nft `site_nets` 元素 |
| `/etc/systemd/system/sstpd.service` | 644 | 服务本体 |
| `/etc/sstpd/sstpd.nft` + `/etc/systemd/system/sstpd-firewall.service` | 644 | 独立 nft 表：放行 443、放行 ppp+ 转发、MSS 钳制、按 `site_nets` 决定是否 SNAT |
| `/etc/sysctl.d/99-sstpd.conf` | 644 | `ip_forward=1` 持久化 |

端口/进程：`TCP/443`（sstpd，TLS）→ 每条隧道 fork 一个 `/usr/sbin/pppd`，接口名 `ppp0 ppp1 …`。日志：`journalctl -u sstpd -f`。

---

## 4. 证书：路径手填 + 续期自动生效
### 4.1 路径由你手工指定，脚本原地引用（不复制、不改名、不动权限）

`sstpd.ini` 里的 `pem_cert`/`pem_key` 就是**你给的那个路径**（脚本不复制、不改名、不改权限、不改属主）。
所以续期工具把新证书写到同一路径，服务立刻就能用新证书；`/etc/sstpd/cert-path.env` 只是把这两个路径 +
要校验的域名登记下来，供 `deploy-cert.sh` 使用：

```ini
SSTP_CERT=/root/sstp/cert/fullchain.pem
SSTP_KEY=/root/sstp/cert/privkey.key
SSTP_HOSTNAME=sstp.example.com
SSTP_RESTART_CMD=systemctl try-restart sstpd
```

指定路径的两种方式（等价）：

```bash
# ① 装的时候给
TLS_CERT=/root/sstp/cert/fullchain.pem TLS_KEY=/root/sstp/cert/privkey.key bash install-sstpd.sh
# ② 先登记再装（deploy-cert.sh 会顺便校验一次，路径写错当场就知道）
bash deploy-cert.sh set --cert /root/sstp/cert/fullchain.pem --key /root/sstp/cert/privkey.key --host sstp.example.com
```

### 4.2 为什么必须重启（不能 reload）

`sstpd`（sstp-server 0.7.2）源码里**没有任何信号处理**，不响应 `SIGHUP`，证书只在启动时读一次。
于是「自动续期」等价于「自动重启」，而重启会把隧道打断 1~3 秒（RouterOS 会自己重连）。
为了不让一张坏证书把服务打死，`deploy-cert.sh` 的顺序固定是：

```
比对指纹 → 有变化才继续 → 校验(链序/私钥匹配/未过期/SAN 含域名) → 备份旧证书 → try-restart
       → 起不来或用例失败 → 自动回滚上一版证书再重启
```

校验不通过时**不重启**：运行中的服务继续用内存里的旧证书，只是 `verify.sh` 会报警。

### 4.3 自动生效单元（装完就在跑）

| 单元 | 作用 |
|---|---|
| `sstpd-cert.path` | `PathModified`/`PathChanged` 盯住登记的两个文件，一有变化立刻触发 service |
| `sstpd-cert.timer` | 每小时兜底一次。certbot 的 `live/xxx/fullchain.pem` 是**软链**，续期时是把软链重新指向 `archive/xxxNN.pem`，inotify 盯的是旧 inode，收不到事件 → 靠这个兜底 |
| `sstpd-cert.service` | `ExecStart=/usr/local/bin/sstpd-deploy-cert maybe --yes`；oneshot，跑完就退 |

一次续期常常连写证书+私钥两个文件 → path 单元会被触发多次；脚本用 `flock` 把整进程串行化，
拿到锁后再读一次指纹，**保证一次续期只重启一次**（已实测：两个 reload 并发只生效一次）。

不要这个功能：`CERT_AUTO_RELOAD=0 bash install-sstpd.sh`；关掉：`systemctl disable --now sstpd-cert.path sstpd-cert.timer`。

### 4.4 接到 acme.sh / certbot

```bash
# acme.sh —— install-cert 直接写到登记路径，最省事
acme.sh --install-cert -d sstp.example.com \
  --key-file       /root/sstp/cert/privkey.key \
  --fullchain-file /root/sstp/cert/fullchain.pem \
  --restatedays 20 \
  --renew-hook "/usr/local/bin/sstpd-deploy-cert maybe"

# certbot —— 用 deploy-hook，让它把 live/ 里的文件拷到登记路径（不建软链）
cat > /etc/letsencrypt/renewal-hooks/deploy/sstp.sh <<'EOF'
#!/bin/sh
exec /usr/local/bin/sstpd-deploy-cert install --certbot
EOF
chmod 755 /etc/letsencrypt/renewal-hooks/deploy/sstp.sh
```

就算钩子忘了配、续期工具只会往自己目录里写，`sstpd-cert.timer` 每小时也会发现「磁盘指纹 != 已生效指纹」并生效一次。

### 4.5 手工换证书

```bash
/usr/local/bin/sstpd-deploy-cert install --cert /path/new-fullchain.pem --key /path/new-privkey.key
# 或者只是替换文件内容，等 path/timer 生效；想立刻生效：
/usr/local/bin/sstpd-deploy-cert reload [--force]
/usr/local/bin/sstpd-deploy-cert status      # 路径/剩余天数/已部署指纹/单元状态
/usr/local/bin/sstpd-deploy-cert check       # 只校验不重启（换证书前先跑它）
```

### 4.6 证书本身的几个硬性要求

1. **fullchain**：叶子在前、中间 CA 依次在后（`cat leaf.pem intermediate.pem > fullchain.pem`）。**不要**塞根证书（多余且容易让人误判）。
2. 私钥能 root 读；建议 600/640。路径在 `/root/...`（0700 属主目录）下没关系，sstpd 以 root 运行；将来若改用非 root 用户跑就要调整。
3. SAN 里必须有客户端要连的那个名字（`sstpd.example.com`），通配符 `*.example.com` 也算通过。
4. Let's Encrypt 有效期 90 天 → 续期周期 ≤ 30 天，并确认 `deploy-cert.sh` 能读到中间证书（它只按「相邻签发关系」判顺序，不要求含根）。
5. 自签兜底（脚本生成）是 3072bit RSA + `serverAuth` EKU + SAN；这时 RouterOS 侧必须 `verify-server-certificate=no`。

## 5. RouterOS 侧（站点B）

用 `routeros-sstp-client.rsc`（文件里参数集中开头 8 行，改完直接 Run/`/import`）。等价的交互命令：

```
/interface sstp-client
add name=sstp-deb connect-to=sstp.example.com port=443 user=ros1 password=强口令 domain="" \
    allow=mschap2 use-ssl=yes verify-server-certificate=no peer-certificate-required=no \
    add-default-route=no use-peer-dns=yes mtu=1400 mru=1400 disabled=no

/interface list member add list=LAN interface=sstp-deb        # ← 最容易漏的一步

/ip route add dst-address=172.16.2.0/24 gateway=sstp-deb
/ip route add dst-address=10.0.0.0/24   gateway=sstp-deb      # 站点A内网网段
```

要点/坑（都是 RouterOS 特有）：

* **`/interface list member add list=LAN interface=sstp-deb` 必须做。** RouterOS 默认配置里有 `chain=input action=drop in-interface-list=!LAN` 一类规则，隧道接口不在任何列表时，“not layered, but drop”会静默丢掉站点A发进来的包（现象：`/ping` 走隧道能通、但站点B 主动连站点A 的端口不通、WinBox 看不到 drop 计数是因为它是 fastpath 计数）。不想动列表就用显式 `accept` 规则替代（.rsc 里有注释版）。
* `add-default-route=no`：这里只是要**内网互通**，不要让站点B 的上网流量全进隧道。要全走隧道就改 `yes` 并在服务端开 `MASQ=1`（默认已开）。
* `use-peer-dns=yes` + 服务端 `ms-dns` → 站点B 拿到 223.5.5.5/8.8.8.8；想用站点A 内网 DNS 就把 `PPP_DNS` 改掉再重跑脚本。
* `mtu/mru=1400` 与服务端一致。RouterOS v7 部分版本参数名是 `max-mtu`；`/interface sstp-client print detail` 里核对。
* `allow=mschap2`：服务端 `require-mschap-v2`。老版本没这个参数就去掉（MikroTik 的 SSTP 客户端本来就用 MS-CHAPv2）。
* 多站点：每站点一个 `name=` + 一个账号 + 一个内网网段（**站点网段彼此不能重复**，否则路由会打架）。
* 状态确认：`/interface sstp-client print detail where name=sstp-deb`，`remote-address` 非空即隧道已建立；`/log print where topics~"sstp"` 看协商过程。

---

## 6. 两端内网互通（172.16.2.0/24 只是隧道段，业务网段互通要凑齐 4 处）

隧道起来后，`172.16.2.1 ↔ 172.16.2.2` 天然互通（点对点 /32，无需配置）。要让 `10.0.0.0/24`（站点A）和 `192.168.30.0/24`（站点B）互通，需要：

| # | 位置 | 内容 | 谁负责 |
|---|---|---|---|
| 1 | Debian 本机 | `192.168.30.0/24 via 172.16.2.2 dev ppp0` | **自动**：`/etc/sstpd/routes.map` 写 `ros1=192.168.30.0/24`，隧道建立时 `ip-up.d` 注入，断开时撤销 |
| 2 | RouterOS | `172.16.2.0/24 via sstp-deb` | 手工（.rsc 已含） |
| 3 | RouterOS | `10.0.0.0/24 via sstp-deb` | 手工（.rsc 已含） |
| 4 | 站点A 的路由器 | `192.168.30.0/24 → 下一跳 10.0.0.4` | 手工。**若 Debian 本身就是站点A 的网关**（eth0 上联内网做路由），则不需要这条 |

`/etc/sstpd/routes.map` 示例（多站点）：

```
ros1=192.168.30.0/24
ros2=192.168.40.0/24,192.168.41.0/24
# 只访问 VPN 内网 / 只经服务端上网的站点，这行留空或不写即可
```

改完 `routes.map` 不需要重跑脚本，也不需要重启服务：**让这条隧道断开重连一次**，`ip-up.d` 会重新注入路由并把网段加进 nft 的 `site_nets` 集合（内网互访免 SNAT）。

两种模式（脚本变量 `KEEP_SOURCE`）：

* `KEEP_SOURCE=1`（默认，推荐）：`site_nets` 里的目的地址不做 SNAT → 站点B 能看到真实源 IP（如 10.0.0.10），审计/白名单/限速都好做。代价就是上表的第 4 条回程路由必须有人配。
* `KEEP_SOURCE=0`：隧道来的包一律 SNAT 成 `172.16.2.1`（或站点A 出口地址）→ 站点A 不需要加任何静态路由就能被访问，但站点B 看到的是 NAT 地址，且**站点B → 站点A 主机 → 站点C** 这种中转会因为回程只到 NAT 地址而受限。

MSS 钳制（`tcp option maxseg size set rt mtu`）已放在 nft 的 `mss_clamp` 链里，避免站点A 的千兆内网 1500 报文撞进 1400 的隧道造成“ping 得通但 HTTPS/SSH 大页面卡死”。

---

## 7. 验证

```bash
sudo bash verify.sh          # 全量自检：服务/监听/证书有效期/账号/nft/路由/日志特征，PASS+WARN+FAIL 计数
systemctl status sstpd --no-pager
journalctl -u sstpd -f       # 拨入过程全在这
ip -br addr show | grep ppp  # 在线隧道
ip route show 192.168.30.0/24
nft list table inet sstpd
```

证书链路（换过证书之后必查）：

```bash
/usr/local/bin/sstpd-deploy-cert status     # 登记路径/剩余天数/磁盘指纹 vs 已生效指纹/单元状态
systemctl is-enabled sstpd-cert.path sstpd-cert.timer   # 两个都要 enabled
systemctl list-timers sstpd-cert.timer      # 兜底定时器的下一次触发时间（1 小时内）
cat /etc/sstpd/cert-path.env                # 确认登记的确实是你的路径
cat /var/lib/sstpd/cert-deployed.fpr        # 当前「已生效」证书的 SHA256 指纹
```

**客户端实际拿到的那张证书，才是真的**（在服务端本机、以及在外部能连 443 的机器上各测一次）：

```bash
echo | openssl s_client -connect 127.0.0.1:443 -servername sstp.example.com 2>/dev/null \
  | openssl x509 -noout -subject -dates -fingerprint -sha256
# 上一步的指纹应等于 cert-deployed.fpr；不等 = sstpd 还没用上新证书（看 sstpd-cert.service 日志）
journalctl -u sstpd-cert.service --no-pager | tail -30
```

手工逐项确认（跨站点互通的四步定位法）：

```bash
ping -c3 172.16.2.2                                   # 1) 隧道本身
ping -c3 192.168.30.50                                # 2) 从服务端打站点B 内网主机
tcpdump -eni ppp0 icmp                                # 3) 看包有没有进隧道
ip route get 192.168.30.50 from 10.0.0.10             # 4) 源地址/出接口是否符合预期
```

MTU 实测法（**必须从站点A 的一台主机跨隧道打到站点B 的内网主机**；在服务端上 `ping 172.16.2.2` 是本地投递，测不出隧道 MTU）：

```bash
SRC=10.0.0.10          # 站点A 本机地址（回程路由在的那台）
DST=192.168.30.50      # 站点B 内网主机
for s in 1372 1400 1450; do
    ping -M do -s $s -c1 -I $SRC $DST >/dev/null 2>&1 && echo "$s 通" || echo "$s 不通"
done
# 期望：1372(=1400 总长) 通；1400(=1428)/1450(=1478) 不通
```

---

## 8. 排障对照表

| 现象 / 日志签名 | 定位 | 处理 |
|---|---|---|
| 客户端一直 “connecting”，服务端**一行日志都没有** | TCP/443 不通 | §1 的 `nc -vz`；查上游 DNAT、云安全组、`ss -tlnp`、`nft list chain inet sstpd input` |
| 服务端日志 `SSTP control packet (CALL_CONNECT_REQUEST) received` 之后没有 `CALL_CONNECTED` | 客户端没发 CONNECT 请求 / 认证前失败 | 看客户端日志；RouterOS 检查 user/password 与 `allow=mschap2` |
| `Peer ros1 failed CHAP authentication` | 口令/用户名不对，或 `domain` 非空导致带上了域前缀 | 核对 `/etc/ppp/chap-secrets`；RouterOS `domain=""` |
| 日志出现 `ERROR: … Crypto Binding is invalid.` 紧接 `WARNING: … Abort (b'\x00\x00\x00\x07')`，隧道起不来 | 装了 `sstp-client` 带来的 `/usr/lib/pppd/*/sstp-pppd-plugin.so` → sstpd 自动启用 crypto binding，客户端 CMAC 算不到一起 | **服务端别装 sstp-client**；已装就 `mv /usr/lib/pppd/*/sstp-pppd-plugin.so{,.disabled} && systemctl restart sstpd`（脚本检测到会打印这条建议） |
| `pppd exited with code 2`，日志第一行有 `Bad option 'max-configs'` | ppp 2.5.2 不认 `max-configs` | 用 `lcp-max-configure` |
| 隧道 up、能 ping 对端 `/32`，但内网网段不通 | 上表 §6 的 4 条路由缺一条 | `ip route show <站点网段>`；RouterOS `/ip route print`；站点A 路由器 |
| 站点B 能连站点A 的 IP，但连端口就被丢 | RouterOS 隧道接口不在 `LAN` 接口列表里（`not layered, but drop`） | `/interface list member add list=LAN interface=<名>` |
| ping 通、TCP 小请求通、大页面/大文件卡死 | MTU/PMTU | 别调 `mtu 1500`；确认 nft `mss_clamp` 在（`nft list chain inet sstpd mss_clamp`） |
| 频繁断开重连（尤其 4G/多 NAT） | LCP 保活太灵敏或上游 NAT 超时太短 | `options.sstpd` 里 `lcp-echo-interval/failure`；RouterOS 侧 keepalive |
| 站点网段没进 `site_nets`（`verify.sh` WARN） | 改完 `routes.map` 后隧道没重连 | 重连一次，或手工 `nft add element inet sstpd site_nets { 192.168.30.0/24 }` |
| sstpd 起不来，`Address already in use` | 443 被 nginx/其他服务占 | `ss -tlnp 'sport = :443'`；改 `LISTEN_PORT=4443` 重跑脚本，客户端也带 `:4443` |
| 偶发重连时隧道建不起来，`systemctl restart sstpd` 就恢复 | sstpd 在旧会话被 SIGTERM 后偶发残留状态（实测 6 次快拨 1 次不刷新路由） | RouterOS 本身有重连间隔，影响小；也可以给 sstpd 加个 `Restart=always` 之外的定时 `try-restart`（可选） |
| 续期工具明明写了新证书，客户端仍拿旧证书 | ① `sstpd-cert.path` 没 enable；② 续期写的路径 ≠ 登记路径（certbot 默认只更新 `live/`，登记的是别处） | `sstpd-deploy-cert status` 对比磁盘/已生效指纹；`systemctl status sstpd-cert.path`；按 §4.4 配 deploy-hook/renew-hook |
| certbot 续期后 `sstpd-cert.path` 完全没触发 | certbot 的 `live/x/fullchain.pem` 是**软链**，续期是把软链指向新 `archive` 文件（新 inode），inotify 盯的是旧 inode | 预期行为：`sstpd-cert.timer` 每小时兜底；想即时就在 deploy-hook 里调 `sstpd-deploy-cert install --certbot`（拷文件而非建链） |
| `deploy-cert.sh` 只打 WARN、退出码 0、服务没动 | 磁盘内容和「已生效指纹」一致 —— 等于没换（幂等设计，避免反复重启） | 想强制生效：`sstpd-deploy-cert reload --force`；`--force` 会跳过指纹比对 |
| 私钥和证书不匹配（换了一半） | 旧证书+新私钥 → 只 WARN（因为磁盘指纹没变，服务仍用旧的那对）；新证书+错私钥 → 直接拒绝、不重启 | `sstpd-deploy-cert check` 单独校验；证书和私钥**一起**覆盖到登记路径 |

---

## 9. 加固

* 账号：`CLIENT_USERS="ros1:强口令"` 用 16 位以上随机口令（不给口令时脚本 `openssl rand` 自动生成并打印）。`/etc/ppp/chap-secrets` 0600。
* 只允许需要的认证方式：`options.sstpd` 已 `refuse-eap/pap/chap/mschap + require-mschap-v2`。
* 源地址白名单（可选）：nft `input` 链把 `tcp dport 443` 收紧成 `ip saddr { 站点B公网IP/32 } ct state new accept`。
* 防口令爆破：`fail2ban` + 正则匹配 `failed CHAP authentication`（`journalmatch=-u sstpd`），或云侧安全组限速。
* 想只让隧道能访问指定内网服务而不是整段：在 `filter forward` 里加 `iifname "ppp+" ip daddr <白名单段> accept`，并把策略从 `accept` 改 `drop`（脚本默认 `policy accept`，避免误伤你现有出网）。
* `log_level = 20`(INFO)。排障时临时改 10(DEBUG) 会打印 SSTP 帧细节，注意日志量。
* 非必需但推荐：给 Debian 装 `apticron`/`unattended-upgrades`，443 直接暴露在公网的服务是首要攻击面。

---

## 10. 性能与容量预期（沙箱实测，非估算）

实测环境：Debian 13 沙箱，**4 vCPU / 3.9 GB**，ppp 2.5.2，OpenSSL 3.5，TLS 1.3 / `TLS_AES_256_GCM_SHA384`，MTU 1400，`sstpc` 客户端与服务端**同机**（也就是这 4 个核还要分给客户端一份，下面的吞吐值是偏保守的下限）。

| 指标 | 实测值 |
|---|---|
| 内存 | sstpd 主进程 **30 MB** + 每会话一个 pppd **≈9.7 MB**（两条会话合计 ≈50 MB）。512 MB 的机器能开几十条隧道 |
| 单会话 TCP 上行 | **272 Mbit/s**，sstpd 进程 11.90s CPU / 12.2s 挂钟 ≈ **0.98 核**（已顶到单线程天花板） |
| 单会话 TCP 下行 | **112 Mbit/s**（同理会占约 1 核，方向性开销来自 SSTP 分帧+ACK 路径） |
| 单会话 4 并发流 | **265 Mbit/s** —— 和单流一样快，证明瓶颈是**那一个核**，不是带宽 |
| 两条会话并发 | 151 + 148 = **299 Mbit/s**，服务端 CPU 1.03 核；**每会话的服务端 pppd 子进程 CPU = 0.00s**（数据面在 `ppp_async` 内核态搬运），所以 1 核全花在 sstpd 自己身上 |
| UDP 100 Mbit/s | **0% 丢包**（sstpd 0.71 核），隧道内延迟增量 <3 ms |
| 空闲（会话保持 + keepalive） | 20s 内 **0.01s** CPU，常驻开销可以忽略 |
| 单条隧道的 CPU 成本 | 约 **0.35 核 / 100 Mbit/s**（持续满速时）。平均 10 Mbit/s 的话约 0.035 核，可以忽略 |

要点：
* **1~4 条隧道的内网互通/运维通道完全够**，别指望它当出口跑满带宽。
* 单进程 + 单核意味着大流量时 RTT 明显抬升；**sstpd 的上限 = 1 个核，与机器核数无关**。
* 想省 CPU：`sstpd.ini` 里加 `ciphers = ECDHE-RSA-AES128-GCM-SHA256`（AES-NI 硬件加速、握手开销小），并确认内核 `aesni_intel` 已加载（`dmesg | grep -i aes`）。
* 观测手段：`systemctl status sstpd`、`top -H -p $(pgrep -f 'bin/sstpd'|head -1)`、`nft list table inet sstpd`。
* 真需要 SSTP 大吞吐 → §15（accel-ppp，按会话吃多核）；真需要带宽 → **WireGuard**（RouterOS v7.13+ 原生支持），SSTP 只当“只能出 TCP/443”时的兜底。

---

## 11. 扩展场景

**A. 需要二层/广播/组播（Windows 网络邻居、打印机发现、AD 域控发现）**
SSTP/PPP 是三层隧道，拿不到广播域，这些一定不好使。要二层用 `OpenVPN tap` 或 `WireGuard + bridge`；RouterOS 有 `etherip`/`l2tp-server`(L2TP over IPsec) 可选。

**B. Linux 客户端（sstpc）**
`sstp-client` 在 Debian 13 里有包，装到**客户端**：

```bash
sstpc --user ros1 --password '强口令' --cert-warn --log-stderr sstp://sstp.example.com:443 -- nodefaultroute noauth
```
* `noauth` 必带：服务端不在 PPP 层反向认证自己，否则报 `peer refused to authenticate`（**RouterOS 不需要这个选项**）。
* 这台**服务端**别装 `sstp-client`（crypto binding，§8）。

**C. Windows 原生 SSTP（“VPN → SSTP + 自动检测”）**
Windows 强制 EAP-MSCHAPv2，需要 pppd 的 EAP 插件（`pppd-eap-mschapv2`，来自 accel-ppp / eap-plugin 项目），而 Debian 13 仓库没有现成包，需要编译或用 accel-ppp（也无包，得源码编）。**结论：Windows 客户端建议改用 RouterOS/Linux 拨入，或直接换 WireGuard。**（换 accel-ppp 也不解决：它的认证模块里同样没有 EAP，见 §15.4 第 9 条）

**D. IPv6 与 443 复用**
* sstpd 0.7.x 的 `create_server` 默认 `AF_INET` → **只监听 IPv4**。对端只有 IPv6 时，需要前置反代做 v6→v4（`--proxy-protocol` 可保留真实源地址）或干脆用 nginx `stream` 四层转发。
* 443 已被 nginx/其他站点占用：① 换 `LISTEN_PORT=4443`；② nginx `stream` 用 SNI 分流（`sstp.example.com:443` → sstpd，其他 → 站点），这时 sstpd 用 `--no-ssl`+前置 TLS 卸载，或保持 `pem_cert` 让 sstpd 自己解（SNI 分流不需要解 payload，只按 `ssl_preread_server_name` 转）。
* 隧道内目前没有 IPv6 IPCP 地址分配，需要 v6 内网互通请上 WireGuard。

**E. ACME 自动续期**：见 §4.4。sstpd 不响应 SIGHUP，所以「续期」必须是「校验通过后重启」；`--renew-hook/--deploy-hook` 调 `/usr/local/bin/sstpd-deploy-cert` 而不是裸 `systemctl restart sstpd`，才有校验和回滚。

**F. 多站点/Hub-and-Spoke**：站点A 为中心，站点B/C/D 各一个账号 + 各自不重叠网段，全写进 `routes.map`。跨站点（B↔C）流量经 Debian 转发，此时 `MASQ=1 + KEEP_SOURCE=1` 且 `site_nets` 会自动包含所有站点网段（实测 `192.168.40.0/24,192.168.41.0/24` 被 nft `auto-merge` 成 `192.168.40.0/23`），无需额外配置。

**G. 如果你说的 “ROS” 是 Robot Operating System（机器人）**
PPP 三层隧道不会转发组播，ROS 2 默认的 DDS multicast discovery 在隧道里会失效。解法（按推荐顺序）：
1. CycloneDDS：`<Peers>` 写对端单播地址 + `AllowMulticast false`；或
2. FastDDS 用 **Discovery Server** 模式（一个节点当 DS，其他 `DISCOVERY_SERVER_ID` 指过去）；
3. `smcroute`（Debian 13 有包）在两端做组播反射，把 `239.255.0.1:7400`（SOPC）等组流转成单播中继；
4. ROS 1 更简单：`ROS_MASTER_URI=http://10.0.0.4:11311/` + `ROS_IP/ROS_HOSTNAME` 固定为隧道/内网可达地址即可。

---

## 12. 我在本地 Debian 13 沙箱里实测过的内容（不是纸面方案）

沙箱环境：Debian 13 / ppp 2.5.2 / sstp-server 0.7.2（cp313 wheel 直装，无编译器）/ nftables 1.1.3；**用 network namespace 模拟站点B**（含自己的 LAN `192.168.30.10/24`），用 `sstpc` 当客户端。

实测结论（脚本已经按这些事实写死）：

1. 一键脚本 7 步全通过；服务、nft 表、venv、账号、路由钩子都生成正确。
2. 拨号链路：`LCP (MRU 1400) → MS-CHAPv2 → IPCP` 成功，`local 172.16.2.1 / remote 172.16.2.2`，两端各自动出 `/32` 路由；错误口令准确打出 `Peer ros1 failed CHAP authentication`。
3. **`ip-up.d` 注入路由生效**：`192.168.30.0/24 via 172.16.2.2 dev ppp0`；断开后自动撤销。
   * 关键事实：**pppd 2.5.2 只给 ip-up 脚本传 5 个参数**（`$6` 是空的！），认证用户名在环境变量 **`PEERNAME`** 里（另有 `IFNAME` / `PPP_LOCAL` / `PPP_REMOTE`）。钩子已按 `${PEERNAME:-$6}` 取值，兼容两个版本。
4. **免 SNAT 证明**：在站点B 侧 `tcpdump -ni ppp0 icmp` 抓到 `IP 10.10.60.10 > 192.168.30.10`，源地址确实是站点A 内网地址（没被改写成 172.16.2.1）。
5. 双向跨站点 ping 全通；PMTU 精确等于配置的 1400：`payload 1372(总1400) 通 / 1400(总1428) 不通 / 1473(总1501) 不通`。
6. `site_nets` 集合自动合并 + 由钩子动态增删；`nft -c` 语法自检通过。修正的两处 nft/ppp 语法坑：`tcp option maxseg size set rt mtu`（不是 `rt MSS`）、set 属性写 `auto-merge`（不是 `auto_merge`）。
7. **Crypto binding 实测（可复现）**：把 `sstp-pppd-plugin.so` 放回 `/usr/lib/pppd/2.5.2/` 并重跑安装脚本 → 脚本打印告警；拨号失败，服务端日志准确出现
   `ERROR: [<会话ID>/<对端IP:端口>] Crypto Binding is invalid.` + `WARNING: … Abort (b'\x00\x00\x00\x07').`，`ip route show 192.168.30.0/24` 为空；
   执行脚本建议的 `mv …/sstp-pppd-plugin.so{,.disabled} && systemctl restart sstpd` 后重拨即恢复（路由注入 + 跨站点 ping 全通）。插件缺席时 sstpd 只是一条非致命探测日志，隧道完整可用 → **服务端故意不装 `sstp-client`**。
8. 外部证书（leaf + 中间 CA 的 fullchain + key）路径实测通过，脚本打印 subject/issuer/SAN/链张数/到期/双指纹。
9. 6 次「SIGTERM 强杀后 1 秒内立刻重拨」压力性重连：**5 次正常，1 次隧道没注入路由**（需重启 sstpd 或再拨一次）。RouterOS 的重连间隔远大于 1s，实际影响很小，但已写进 §8。

**证书「路径手填 + 续期自动生效」这一轮也实测过**（同一沙箱，`TLS_CERT=/root/sstp/cert/fullchain.pem TLS_KEY=…/privkey.key CERT_HOST=…` 装完后逐项打用例）：

10. 覆盖登记路径里的证书文件 → `sstpd-cert.path` 秒级触发 → 校验通过 → `try-restart` → `openssl s_client -connect 127.0.0.1:443` 拿到的指纹已变成新证书。
11. **并发去重**：同时起两个 `deploy-cert reload`，用 `flock` 把整个进程串行化 + 拿锁后二次比对指纹 → **只重启一次**（另一个静默跳过，退出码 0）。
12. **负例 T1**（磁盘指纹未变 + 私钥故意改错）：只 WARN、退出码 0、服务不动、隧道不掉 —— 保证「没换证书」不会被误判成故障。
13. **负例 T3**（新证书 + 错私钥）：校验失败 → 拒绝部署、退出码 1、状态文件不变、`sstpd` 保持 active（继续用内存里的旧证书）。
14. **回滚 T4**（用假的 restart 命令模拟「换了证书后服务起不来」）：自动把 `/var/lib/sstpd/prev` 里的上一版证书写回、再次重启、服务恢复 active，退出码 1 并在日志/`status` 里留下原因。
15. 链序判定只要求「相邻两张 issuer==subject」，**不要求包含根证书**（缺根只 WARN）；单张自签也只 WARN，因为 RouterOS/Windows 会自己补交叉链。DN 比较按 OpenSSL 3 的输出做了空格归一，且空值一律算校验失败。
16. 最终 `verify.sh` 全量自检：**PASS=31 / WARN=0 / FAIL=0**（含 4 条路由、nft 集合、证书登记与自动生效链路）。

**没测到的（需要你在真机上确认）**：真实 RouterOS 设备与 sstpd 的握手细节（尤其 crypto binding 与 `allow=` 参数名，不同大版本有差异）、IPv6 客户端、以及你那条上游 DNAT 链路。

---

## 13. 还需要你确认的两件事

1. **“ROS” 到底是 MikroTik RouterOS 还是 Robot Operating System？** 本文按 RouterOS 展开；如果是机器人，看扩展 G（组播发现那一节会不一样）。
2. **两端各自的内网网段 + 站点B 的公网接入方式**：
   * 站点A（Debian 所在）网段是 `10.0.0.0/24` 吗？Debian 是这台内网的网关，还是挂在某个路由器后面？
   * 站点B 网段（.rsc 里 `siteA`/`routes.map` 要用）？
   * 域名解析到的公网 IP 上，**TCP/443 是否已经映射到 10.0.0.4:443**（还是走 4443/需要 SNI 分流）？

给我这三项，我就把 `install-sstpd.sh` 的默认值、`routes.map` 和 `.rsc` 一次性填成你的真实参数。

---

## 14. 仓库、许可与致谢

* 仓库（public）：<https://github.com/ixmu/sstpd-debian13-routeros>
  ```bash
  git clone https://github.com/ixmu/sstpd-debian13-routeros.git /root/sstp
  cd /root/sstp && git pull && bash install-sstpd.sh     # 幂等：重跑即升级配置
  ```
  重跑不会覆盖你的 `/etc/sstpd/routes.map`、`cert-path.env` 和你自己的证书文件。
* 许可：**MIT**（见 `LICENSE`）。
* 上游：服务端用的是 [sorz/sstp-server](https://github.com/sorz/sstp-server)（MIT，PyPI `sstp-server`），PPP/认证层用 Debian 自带 `ppp`。本仓库只包含安装/证书/自检/卸载脚本与文档，不含上游代码。
* 反馈：Issue / PR 欢迎，尤其是「真实 RouterOS 版本 + `allow=` 参数差异」和「非 x86_64 架构的 wheel 可用性」两类信息。

---

## 15. accel-ppp 方案对比（同机实测，回答“为什么不干脆用 accel-ppp”）

一句话结论：**accel-ppp 的优势是真的，但全部落在「规模」和「运维姿势」上；对「几条 RouterOS 隧道 + 443 出网 + 证书自动续期 + 机器不大」这个场景，sstpd 仍然是更省心的选择。** 下面所有数字都是把两套服务装进同一台 Debian 13 沙箱实测出来的（同一 TLS 套件、同一 MTU、同一 iperf3 用例），不是抄文档。

### 15.1 吞吐 / CPU / 内存

| 用例（同机对测，MTU 1400，TLS1.3-AES256-GCM） | sstpd 0.7.2 | accel-ppp 1.15.0 |
|---|---|---|
| 单会话 TCP C→S | **272 Mbit/s**（0.98 核） | 252 Mbit/s（0.85 核） |
| 单会话 TCP 4 并发流 | 265 Mbit/s（不涨） | 255 Mbit/s（**也不涨**：一条会话固定由一个 worker 线程处理） |
| 单会话 UDP 100 M | 100 Mbit/s / 0% 丢包（0.71 核） | 100 Mbit/s / 0% 丢包（0.45 核） |
| **两条会话并发 TCP** | 151 + 148 = **299 Mbit/s**（1.03 核，全压在那一个 Python 线程上） | 198 + 198 = **396 Mbit/s**（1.05 核，摊到 4 个 worker 线程，单会话各 198） |
| 空闲 20s（会话保持） | 0.01s CPU | 0.00s CPU |
| 常驻内存 | 主进程 30 MB + 每会话 pppd ≈9.7 MB（2 条 ≈50 MB） | 单进程 10.9 MB（2 条会话，含 4 线程池） |
| 服务端数据面进程 | sstpd（Python）+ 每会话 1 个 pppd（CPU≈0，内核 `ppp_async` 搬数据） | 只有 accel-pppd 自己（PPP/LCP/IPCP 全在进程内） |

能直接抄走的两个结论：
* **sstpd 天花板 = 1 个核，和机器核数无关**：两条会话合计只从 272 涨到 299 Mbit/s（+10%）。买更多 vCPU 不解决问题。
* **accel-ppp 按会话横向扩展**：两条会话合计 396 Mbit/s（比它自己单会话 +53%），而且**每 bit 的 CPU 成本还低约 23%**（0.0027 vs 0.0034 核/Mbit，C 直连 OpenSSL vs Python/gevent 多一层拷贝）。会话再多还能继续吃核。
* 注意：同机对测时客户端 `sstpc` 也吃掉一部分核，所以绝对值偏保守；但「单线程天花板 vs 按会话扩展」这个方向性结论不受影响。

### 15.2 换证书不断线（最实在的差异，已实测）

* **accel-ppp**：证书文件原地替换 → `accel-cmd reload`。实测现有会话 uptime 从 `00:05:40` **连续**走到 `00:05:43`（没重连、ping 0% 丢包），同时新建的 TLS 连接立刻拿到新 serial 的证书（`subject` 从 `CN=sstp.example.com` 变成 `O=Renewed Test, CN=sstp.example.com`）。原因：每个会话持有自己的 SSL 上下文，`reload` 只换 listener 的证书。
* **sstpd**：`grep -rn 'signal' /opt/sstpd/lib/python3.13/site-packages/sstpd/*.py` **结果为空** —— 它不处理任何信号，证书只在启动时读一次。所以「自动续期」只能是「校验通过后 `try-restart`」，全部隧道断一次（RouterOS 数秒内自己重连）。本仓库 `deploy-cert.sh` + `sstpd-cert.path/timer` 做的就是这件事：链序/私钥匹配/未过期/SAN 全过才重启，起不来自动回滚上一版。

### 15.3 accel-ppp 的其他真实优势（模块清单来自本机 `/usr/local/lib64/accel-ppp/`）

* **多协议同机**：`libpptp` / `libpppoe` / `libl2tp` / `libsstp` / `libipoe` 一套进程全包，443 之外还能顺手提供 PPPoE/L2TP 接入。
* **RADIUS 集中认证与计费**（`libradius`）、并发限制（`libconnlimit`）、**逐会话限速**（`libshaper`）。sstpd 完全没有 QoS 概念。
* **IPv6**：`libippool` / `libipv6pool` / `libipv6_dhcp` / `libipv6_nd`，支持 PD 前缀下发；sstpd 0.7.x 只发 IPv4 地址、只听 IPv4。
* **运维接口**（`accel-cmd`）：`show sessions` / `show stat`、**按接口名/用户名/IP 单点踢人**（`terminate ...`）、`reload`、`restart`、`shutdown soft`（排空式：先不接新会话，等老会话自然结束）。sstpd 只有 `systemctl restart`，或手工 `kill` 某个 pppd。
* **上游活跃度**：官方仓库 <https://github.com/accel-ppp/accel-ppp>（C 语言，最新 tag `1.15.0`，最近一次推送 2026-12-23）。

### 15.4 换过去要付的代价（这次全部亲手踩过，别当成“只是麻烦一点”）

1. **Debian 13 没有包**：`apt-cache search accel-ppp` 为空。要 `git clone` + `cmake -DCMAKE_BUILD_TYPE=Release` 自编（依赖 `build-essential cmake libssl-dev libpcre2-dev`，4 核约 20 秒）。从此**每次安全更新都是你自己 `git pull && 重编 && restart` 的事**，而 sstpd 只是一条 `pip install -U sstp-server`。
2. **`[sstp] accept=ssl` 漏写 → 静默走明文 HTTP**：客户端只看到 `HTTP/1.1 400`、TLS 握手直接 EOF，日志里不报错。
3. **`[client-ip-range]` 缺省 = 拒绝所有连接**，而且此刻**一条日志都不打**；写 `0.0.0.0/0` 会把 iprange 模块 disable 并告警 “may cause kernel soft lockup”。
4. **`[log] level` 缺省 0 = 全部丢弃**（连 error 都没有）：必须 `level=5`，或用 `log-file=` / `log-debug=` 才看得见逐会话协商轨迹。
5. **命名地址池语法是 `172.16.2.10-172.16.2.200,sstp`（逗号，不是空格）**。写错就落进 `<default>` 池，于是 `[sstp] ip-pool=sstp` 报 `ppp: no free IPv4 address`，会话永远卡在 `start`。
6. **`host-name=` 会同时校验 TLS SNI 和 HTTP `Host` 头**（大小写不敏感、去端口）：`sstpc` 拨 `sstp://host:4443` 会因 Host 不匹配被回 404 → `HTTP handshake with server failed`。RouterOS 会带正确 Host，但这是真实的互操作地雷。
7. **`cert-hash-proto=sha256` 必须显式写**，否则客户端送 SSTP hash binding 时 `hash = bitmask & 0` → `invalid Hash Protocol` 直接 abort。好消息：hash 值由 accel-ppp 自己从 pem 计算（`ssl_set_cert_hashes()`），不用手工填。
8. **PPPoSEQ 不在 Debian 主线内核**：`ppp-mode=auto` 在 Debian 内核上回落为 `SSL/TLS enabled, PROXY disabled, PPP mode ASYNC`（openpty + 用户态 HDLC 组帧）。要拿到 seqpacket 的效率，得编它自带的 `ppposeq.ko` 并挂 DKMS 跟内核升级重编 —— 又多一项自维护成本。
9. **没有 EAP 认证模块**（编出来的模块集里不存在 `libauth_eap*.so`）：Windows 原生 SSTP 强制 EAP-MSCHAPv2，换到 accel-ppp 一样接不进来（§11-C 的结论不变）。
10. **配置体系要重学**：`ip-up.d/ip-down.d` 靠 `pppd_compat` 模块兼容，但本仓库 `routes.map` 那套「按用户名注入站点回程路由」的逻辑得用 `[attr]` 或自建 ip-up.d 重写；另外它的地址分配模型和 pppd 相反（服务端接口 `local=网关 .1`、`peer=客户端地址`，且接口名由 `ifname=sstp%d` 决定、重命名发生在 IPCP 之后），排障时别按 pppd 的直觉找地址。

### 15.5 判定：什么时候值得换

出现下面任意一条，就把 accel-ppp 提上日程；否则维持本方案：

* 并发会话进入**几十上百条**，或隧道内需要**持续 >300 Mbit/s**；
* 需要 **RADIUS** 集中认证/计费，或**逐会话限速**；
* 需要**隧道内 IPv6 前缀下发**，或同一台机器还要同时提供 PPTP/PPPoE/L2TP；
* 运维上要求「改配置/换证书不踢会话」「只踢某一条会话」「排空式重启」。

反过来提醒一句：如果你已经需要 300 Mbit/s 以上的吞吐，先问自己为什么不用 **WireGuard**（RouterOS v7.13+ 原生，内核态，UDP/443 也能穿透）。SSTP 的全部价值只在于「对端只能出 TCP/443」这一条 —— 不值得为了带宽去养一套自编译、自维护 DKMS 的 C 服务。

**本仓库的选择：sstpd。** 它用一条 `pip install` 落地、由发行版的 pppd 承担 PPP/认证层（排障手段成熟）、证书路径手填因此和 acme.sh/certbot 天然对接、`deploy-cert.sh` 用「校验 + 回滚」把「必须重启才能换证」这个短板的风险降到最低。accel-ppp 更适合「多协议接入服务器」而不是「一两对站点的 SSTP 隧道」。
