# accel-ppp SSTP 服务端 · Debian 13 手动部署

把 [accel-ppp](https://github.com/accel-ppp/accel-ppp) 装到一台 **Debian 13（trixie）** 机器上，
作为 SSTP VPN 服务端，供 **RouterOS（MikroTik）** 通过 TCP + TLS(SSL) 拨入，做站点间组网
（例如「国外端 ↔ 国内端」）。

本项目是**手动部署**方案：**端口 / SSL 证书 / 隧道网段 / 用户名 / 密码**这 5 项都显式写在
配置文件里；之后所有调整都是「改配置文件 + `systemctl`」。没有一键安装脚本、没有证书
自动续期、也没有 `sstpd-deploy-cert` 之类辅助脚本。证书配好后直接 `systemctl restart sstpd` 生效。

---

## 1. 本仓库内容（只保留必要文件）

| 仓库文件 | 部署到 | 权限 | 作用 |
|---|---|---|---|
| `accel-ppp.conf` | `/etc/accel-ppp.conf` | `640` | accel-ppp 原生配置：端口 / 证书 / 网段 / 日志 / CLI |
| `chap-secrets` | `/etc/ppp/chap-secrets` | `600` | 拨号账号（用户名 / 密码） |
| `sstpd.service` | `/etc/systemd/system/sstpd.service` | `644` | systemd 单元：启动 / 停止 / 重启 / 重载 |
| `README.md` | — | — | 本说明 |

> 仓库不包含证书文件（`.gitignore` 已排除 `*.pem` / `*.key`）。证书由你手动放到服务端。

---

## 2. 部署前确定 5 项配置

| # | 配置项 | 写在哪里 | 默认 / 示例 |
|---|---|---|---|
| 1 | 端口 | `accel-ppp.conf` 的 `[sstp] port` | `443`（被占用可改 `4443`） |
| 2 | SSL 证书 | `accel-ppp.conf` 的 `[sstp] ssl-pemfile` / `ssl-keyfile` | `/etc/ssl/sstp/fullchain.pem` + `privkey.key` |
| 3 | 隧道网段 | `accel-ppp.conf` 的 `[ip-pool]`（可选：`[client-ip-range]` 限制拨入源） | 服务端 `172.16.2.1`，客户端池 `172.16.2.10-200`；拨入源默认 `0.0.0.0/0` |
| 4 | 用户名 | `chap-secrets` 第 1 列 | `ros1` |
| 5 | 密码 | `chap-secrets` 第 3 列 | `ChangeMe123`（**务必改掉**） |

隧道网段必须选一段**和两端已有内网都不重叠**的私有网段。

---

## 3. 服务端部署步骤

以下命令都在 **Debian 13 远端机器（服务端）** 上执行。先把本仓库放到服务端，例如 `/root/sstp`。

### 3.1 编译安装 accel-ppp

```bash
sudo apt-get update
sudo apt-get install -y build-essential cmake pkg-config git libssl-dev libpcre2-dev

git clone --depth 1 https://github.com/accel-ppp/accel-ppp.git ~/accel-ppp
cd ~/accel-ppp
mkdir -p build && cd build
cmake -DCMAKE_INSTALL_PREFIX=/usr/local -DCMAKE_BUILD_TYPE=Release ..
make -j"$(nproc)"
sudo make install

/usr/local/sbin/accel-pppd --version   # 应显示 accel-ppp 1.15.0（或更新）
```

### 3.2 放置配置文件

```bash
cd /root/sstp
sudo install -D -m 640 accel-ppp.conf /etc/accel-ppp.conf
sudo install -D -m 600 chap-secrets   /etc/ppp/chap-secrets
sudo install -D -m 644 sstpd.service  /etc/systemd/system/sstpd.service
```

### 3.3 放置证书

把你的证书/私钥放到 `accel-ppp.conf` 里写的路径（下面按默认路径示例）：

```bash
sudo mkdir -p /etc/ssl/sstp
sudo install -m 644 fullchain.pem /etc/ssl/sstp/fullchain.pem   # 证书链（含中间证书）
sudo install -m 600 privkey.key   /etc/ssl/sstp/privkey.key      # 私钥
```

- `fullchain.pem` 顺序：**服务器证书在前**，中间 CA 依次在后。
- 自签证书也可用；RouterOS 端先保持 `verify-server-certificate=no`。
- 证书类型建议使用 **RSA-2048**；ECC/ECDSA 证书可能导致 RouterOS 的 SSTP 握手失败。
  检查证书类型：
  ```bash
  openssl x509 -in /etc/ssl/sstp/fullchain.pem -noout -text | grep -E 'Public Key Algorithm|Signature Algorithm'
  ```
  若看到 `ecdsa` / `id-ecPublicKey`，请换成 RSA 证书后再重启。
- **证书配好后直接 `systemctl restart sstpd` 生效**，本项目没有证书部署脚本，也没有自动续期。

### 3.4 修改配置

编辑 `/etc/accel-ppp.conf`，按第 2 节的表改：

```ini
[sstp]
port=443
ssl-pemfile=/etc/ssl/sstp/fullchain.pem
ssl-keyfile=/etc/ssl/sstp/privkey.key

[ip-pool]
gw-ip-address=172.16.2.1
172.16.2.10-172.16.2.200,sstp

[client-ip-range]
0.0.0.0/0
```

编辑 `/etc/ppp/chap-secrets`，改用户名/密码：

```
"ros1"  *  "ChangeMe123"  *
```

### 3.5 开启 IP 转发（必需）

```bash
echo 'net.ipv4.ip_forward=1' | sudo tee /etc/sysctl.d/99-sstpd.conf
sudo sysctl -p /etc/sysctl.d/99-sstpd.conf
```

### 3.6 可选：客户端借服务端出公网 + 放行端口

如果客户端要通过隧道访问公网，给隧道接口做 NAT：

```bash
sudo nft add table inet sstpd
sudo nft add chain inet sstpd postrouting '{ type nat hook postrouting priority srcnat; policy accept; }'
sudo nft add rule  inet sstpd postrouting iifname "sstp+" masquerade
```

如果服务端有防火墙，放行 SSTP 端口（示例 TCP/443）：

```bash
sudo nft add rule inet filter input tcp dport 443 accept
```

### 3.7 启动 / 管理

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now sstpd
systemctl status sstpd
```

常用命令：

```bash
systemctl start   sstpd    # 启动
systemctl stop    sstpd    # 停止
systemctl restart sstpd    # 重启（端口/证书等结构性变更用）
systemctl reload  sstpd    # 热重载配置（IP 池/账号等常规变更用）
```

`reload` 通过 accel-ppp 本机 CLI 通道执行（`accel-ppp.conf` 里已配置 `[cli] tcp=127.0.0.1:2001`）。

---

## 4. RouterOS 客户端

在 MikroTik 上创建 SSTP 客户端：

```
/interface sstp-client add \
  name=sstp-to-jp \
  connect-to=<服务端公网IP或域名> \
  port=8443 \
  user=ros1 \
  password=ChangeMe123 \
  profile=default-encryption \
  authentication=mschap1,mschap2 \
  tls-version=only-1.2 \
  ciphers=aes256-sha,aes256-gcm-sha384 \
  pfs=no \
  add-sni=no \
  verify-server-certificate=no \
  verify-server-address-from-certificate=no \
  disabled=no
```

> **重要**：RouterOS 的 `port` 才是 SSTP 端口；`proxy-port` 是 HTTP 代理端口，不是
> SSTP 端口。如果你改成了 `8443`，应设置 `port=8443`，**不要设置 `proxy-port=8443`**。

隧道网段与站点路由：

```
/ip route add dst-address=172.16.2.0/24 gateway=sstp-ros comment="sstp tunnel"
/ip route add dst-address=<服务端内网网段> gateway=sstp-ros comment="sstp to server-lan"
```

- 首次部署建议保持 `verify-server-certificate=no` 和 `verify-server-address-from-certificate=no`，
  先确认能拨通；之后再按需要开启证书校验。
- 如果要用正式证书并开启 `verify-server-certificate=yes`，证书 SAN 必须包含 RouterOS
  的 `connect-to` 域名。否则 TLS 握手会在证书校验阶段失败，日志表现为
  `sstp: read: Input/output error`。
- `authentication` 可选 `mschap1` / `mschap2` / `pap` / `chap`，需与服务端启用的认证模块匹配（默认均已启用）。
- 上面的 `ciphers=aes256-sha,aes256-gcm-sha384` + `pfs=no` 是已实测可用的 RouterOS
  组合，与本仓库的 `ssl-ciphers` 兼容。
- `add-sni=no` 对应服务端 `[sstp] host-name` 保持注释。如果服务端启用了 `host-name`
  做 SNI 校验，RouterOS 这里要改成 `add-sni=yes`。

### 4.1 可选：开启 RouterOS 的服务端证书校验

当前可拨通的配置里 `verify-server-certificate=no` 是关键项。之所以设置成 `yes` 会失败，
通常是因为 RouterOS 无法验证服务端证书链，而不是 accel-ppp 的 SSL 配置问题。

如果要开启证书校验，需要同时满足：

1. 服务端证书 SAN 必须包含 RouterOS 的 `connect-to` 域名：

   ```bash
   openssl x509 -in /etc/ssl/sstp/fullchain.pem -noout -ext subjectAltName
   ```

   输出里应包含 `DNS:sstp-jp.ixmu.eu.org` 或 `DNS:*.ixmu.eu.org`。

   > 证书路径必须和 `/etc/accel-ppp.conf` 中 `ssl-pemfile` 指向的文件一致。
   > 如果实际路径是 `/etc/ssl/dnsmgr/ixmu.eu.org.crt.pem`，就检查那个文件。

2. 把服务端证书链的 CA 导入 RouterOS，并设为 `trusted=yes`。

   RouterOS 默认不信任 LiteSSL 等非内置 CA，所以你的证书颁发机构是
   `LiteSSL RSA CA 2025` 时，必须把该 CA 证书导入 RouterOS。

   在 Debian 服务端提取服务端证书链里的 CA（跳过第一张叶子证书）：

   ```bash
   openssl s_client -connect 127.0.0.1:8443 -showcerts </dev/null 2>/dev/null \
     | awk '/BEGIN CERT/{n++} n>1{print}' > /tmp/litessl-ca-chain.pem
   ```

   把 `/tmp/litessl-ca-chain.pem` 上传到 RouterOS Files。如果里面包含多张 CA，
   建议在 RouterOS 中逐个导入；导入后把根 CA 设为 trusted：

   ```routeros
   /certificate import file-name=litessl-ca-chain.pem passphrase=""
   /certificate print
   /certificate set [find name~"LiteSSL"] trusted=yes
   ```

   如果是 Let's Encrypt，则导入 `ISRG Root X1`，命令同理：
   `/certificate set [find name~"ISRG"] trusted=yes`。

3. 在 SSTP 客户端开启校验：

   ```routeros
   /interface sstp-client set [find name=sstp-to-jp] \
       verify-server-certificate=yes \
       verify-server-address-from-certificate=yes
   ```

> 安全提示：`verify-server-certificate=no` 会关闭服务端证书校验，适合内网或临时测试；
> 公网长期使用建议按本节开启校验。开启后如果又出现
> `sstp: read: Input/output error`，先检查 RouterOS 的 CA 是否已导入并 trusted。

---

## 5. 站点回程路由（两端内网互通的必需项）

要让服务端访问 RouterOS 那一侧的内网（例如 `192.168.30.0/24`），服务端需要回程路由。

推荐先给账号固定隧道 IP（改 `chap-secrets` 第 4 列）：

```
"ros1"  *  "ChangeMe123"  172.16.2.10
```

然后在服务端加回程路由：

```bash
sudo ip route replace 192.168.30.0/24 via 172.16.2.10
```

> 手动 `ip route` 重启后不保留；需要持久化时，可把它加进你自己的网络管理方式
> （如 `/etc/network/interfaces` 的 `post-up`、NetworkManager 或一个开机服务）。
> 本仓库不再提供回程路由注入脚本，以保持最小文件集。

如果客户端只是「借服务端上网」，不需要回程路由，完成第 3.6 节的 NAT 即可。

---

## 6. 排错

看日志：

```bash
journalctl -u sstpd -f
tail -f /var/log/accel-ppp/accel-ppp.log /var/log/accel-ppp/error.log
```

看在线会话：

```bash
/usr/local/bin/accel-cmd -H 127.0.0.1 -p 2001 show sessions
```

常见问题：

| 现象 | 处理 |
|---|---|
| 端口被占用 | 改 `[sstp] port` 为 `4443` 等，`systemctl restart sstpd` |
| 证书路径/私钥错误 | 检查 `ssl-pemfile` / `ssl-keyfile` 路径与权限，改完 `restart` |
| 按 IP 拨号但 TLS 失败 | 保持 `[sstp] host-name` 注释（默认已注释） |
| RouterOS 自签证书/证书校验拨号失败 | 客户端 `verify-server-certificate=no`，并同时设 `verify-server-address-from-certificate=no` |
| RouterOS 拨号时把 `proxy-port` 当端口用 | `proxy-port` 是 HTTP 代理端口；改 SSTP 端口只改 `port`，`proxy-port` 保持 `0` 或清空 |
| 日志反复 `sstp: started` 后 `sstp: read: Input/output error` | TLS 握手失败，未进入 PPP：先确认 RouterOS 为 `tls-version=only-1.2`，关闭 `verify-server-certificate=no` / `verify-server-address-from-certificate=no`，并清空 `proxy-port`；再确认证书 SAN 包含 `connect-to` 域名。用 `openssl s_client -tls1_2 -cipher 'AES256-SHA:AES256-GCM-SHA384'` 测试服务端 TLS 1.2 套件 |
| 能拨上但站点不通 | 检查 `net.ipv4.ip_forward=1`、两端路由、服务端回程路由 |
| 改账号后想立即生效 | `systemctl reload sstpd`（或重新拨号；已建隧道不受影响） |

---

## 7. 说明与限制

- **协议**：SSTP = PPP over TLS over TCP；认证默认启用 MS-CHAPv1 / MS-CHAPv2 / CHAP-MD5 / PAP。
- **不支持 Windows 原生 SSTP**：Windows 客户端强制 EAP-MSCHAPv2，本配置未启用 EAP 模块。
- **无证书自动续期**：证书更新后手动覆盖文件，然后 `systemctl restart sstpd`。
- **无部署/卸载脚本**：部署就是「编译 + 复制 3 个文件 + 改配置 + 开转发」。
- 二进制安装到 `/usr/local`：`/usr/local/sbin/accel-pppd`、`/usr/local/bin/accel-cmd`。
