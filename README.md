# Debian 13 + RouterOS：SSTP 站点互联

在 Debian 13 上用 accel-ppp 提供 SSTP 服务，让 MikroTik RouterOS 通过 **TCP/443 + TLS** 拨入。本文配置 IPv4 隧道和可选的站点路由；不包含一键安装、证书签发或续期脚本。

| 文件 | 用途 |
| --- | --- |
| [`accel-ppp.conf`](accel-ppp.conf) | 服务端配置，部署到 `/etc/accel-ppp.conf` |
| [`chap-secrets.example`](chap-secrets.example) | 不含可用账号的模板，部署到 `/etc/ppp/chap-secrets` |
| [`sstpd.service`](sstpd.service) | systemd 单元；管理 CLI 默认关闭 |
| [`patches/sstp-fail-closed.patch`](patches/sstp-fail-closed.patch) | TLS 初始化或 SSTP 监听失败时退出，不回退到明文，也不留下空跑的服务进程 |

默认隧道网关 `172.16.2.1`，动态客户端池 `172.16.2.10–172.16.2.200`，配置文件中按 accel-ppp 格式写为 `172.16.2.10-200`。Debian 接口名为 `sstp%d`，认证只启用 **MS-CHAPv2**。隧道地址段应避开两端 LAN 和现有 VPN 网段。

> **从旧版升级：** 先备份现有配置，按本文重编译并安装带补丁的 accel-ppp，合并配置而不是直接覆盖。保留已有账号、证书路径和自定义端口，删除旧 `[cli]` 监听配置；更新 unit 后安排维护窗口重启。旧版曾提交过 `chap-secrets`，删除该文件不会清除 Git 历史；用过历史示例口令的站点应更换两端密码。

## 1. 编译服务端

在 Debian 13 上进入**本仓库根目录**执行下列命令。使用固定的上游提交，以便补丁和配置行为可复核。仅安装原版 accel-ppp 或只更新配置，不会修复 TLS 初始化失败时的明文回退。

```bash
sudo apt-get update
sudo apt-get install -y build-essential cmake git libssl-dev libpcre2-dev openssl

src="$(mktemp -d)"
git -C "$src" init
git -C "$src" fetch --depth=1 https://github.com/accel-ppp/accel-ppp.git ed9dd3a9c17cb300444f5038d3d2196a38f90c0f
git -C "$src" checkout --detach FETCH_HEAD
git -C "$src" apply "$PWD/patches/sstp-fail-closed.patch"
cmake -S "$src" -B "$src/build" -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr/local
cmake --build "$src/build" --parallel "$(nproc)"
sudo cmake --install "$src/build"
/usr/local/sbin/accel-pppd --version
```

服务使用内核自带的 PPP，不需要编译 `ppposeq`。确认宿主机支持 PPP，并能访问 `/dev/ppp`。Debian 标准内核通常可用 `sudo modprobe ppp_generic` 和 `sudo modprobe ppp_async` 加载模块；容器部署还需由宿主机提供 PPP 设备和网络权限。

## 2. 配置账号和证书

以下为**首次部署**命令；已有配置请备份后手动合并。账号安装命令不会覆盖已存在的账号文件。

```bash
sudo install -m 0640 accel-ppp.conf /etc/accel-ppp.conf
sudo install -m 0644 sstpd.service /etc/systemd/system/sstpd.service
if ! sudo test -e /etc/ppp/chap-secrets; then
  sudo install -D -m 0600 chap-secrets.example /etc/ppp/chap-secrets
fi
sudo chown root:root /etc/ppp/chap-secrets
sudo chmod 0600 /etc/ppp/chap-secrets
sudoedit /etc/ppp/chap-secrets
```

每台路由器使用独立账号和强随机密码，例如可用 `openssl rand -hex 24` 生成密码。下面的口令是占位符，请勿直接使用。第二列填 `*`，第四列填 `*` 从动态池分配，或填唯一的固定客户端 IPv4（例如 `172.16.2.201`，在默认动态池之外）。更换隧道网段时，同时更新 `[chap-secrets]` 与 `[ip-pool]` 的 `gw-ip-address`、固定地址和相关路由。

```text
"router1"  *  "替换为强随机密码"  172.16.2.201
```

准备 PEM 格式的 **RSA 服务端证书链**（叶证书在前，中间证书在后）及匹配的无口令私钥。TLS 1.2 示例使用 RSA 套件，不能用只有 ECDSA 公钥的证书代替。域名 `vpn.example.com` 要解析到服务端，且出现在证书的 SAN 中。

```bash
sudo install -d -m 0755 /etc/ssl/sstp
sudo install -m 0644 /path/to/fullchain.pem /etc/ssl/sstp/fullchain.pem
sudo install -m 0600 /path/to/privkey.key /etc/ssl/sstp/privkey.key
```

若使用其他路径，修改 `[sstp]` 的 `ssl-pemfile` 和 `ssl-keyfile`。不要提交真实账号文件或私钥。

## 3. 放行端口并启动

在云安全组和 Debian 主机防火墙放行入站 TCP/443；若能确定拨入端公网源地址，优先限制来源，也可收紧 `[client-ip-range]`。若 443 已被其他应用占用，修改 `[sstp] port`，并同步 RouterOS 和防火墙。`[connlimit]` 在认证前按来源 IPv4 限制新连接频率；多个站点共用同一个公网出口时会共享限额。它不是并发会话或账号密码重试限制。

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now sstpd
sudo systemctl status sstpd
sudo ss -ltnp '( sport = :443 )'
```

修改 `/etc/accel-ppp.conf` 或更新证书后，运行 `sudo systemctl restart sstpd`，**会中断现有会话**。默认没有管理 CLI，也不提供 `systemctl reload sstpd`。只编辑现有 `/etc/ppp/chap-secrets` 的内容无需重启，新拨号读取新内容；撤销账号不会主动踢掉已连接的设备。

## 4. RouterOS 客户端

RouterOS 必须信任服务端证书的签发链。若缺少 CA，从 CA 的可信渠道取得证书，核对指纹后通过 RouterOS 的 **System → Certificates** 导入所需 CA 并标记为可信；不要把服务端私钥上传至路由器。确认 RouterOS 系统时间准确，再设置客户端（将域名、端口及凭据换成实际值）：

```routeros
/interface sstp-client add \
  name=sstp-to-server \
  connect-to=vpn.example.com \
  port=443 \
  user=router1 \
  password="替换为强随机密码" \
  profile=default-encryption \
  authentication=mschap2 \
  tls-version=only-1.2 \
  ciphers=aes256-sha,aes256-gcm-sha384 \
  pfs=no \
  add-sni=yes \
  verify-server-certificate=yes \
  verify-server-address-from-certificate=yes \
  add-default-route=no \
  disabled=no
```

这里的 TLS 1.2 套件用于 RouterOS 兼容，不能提供前向保密（PFS）。排错时应优先修复证书信任、SAN、系统时间和套件配置，不要关闭服务端证书或地址校验。此示例只面向 RouterOS，不保证其他 SSTP 客户端兼容。

## 5. 按需配置转发与路由

只在 Debian 需要转发到其他网络时开启 IPv4 转发：

```bash
printf '%s\n' 'net.ipv4.ip_forward=1' | sudo tee /etc/sysctl.d/99-sstpd.conf
sudo sysctl -p /etc/sysctl.d/99-sstpd.conf
```

### 站点互联（通常不需要 NAT）

以 RouterOS LAN `192.168.30.0/24`、Debian 侧 LAN `192.168.40.0/24` 和 RouterOS 固定隧道地址 `172.16.2.201` 为例：

1. 在 RouterOS 上配置到 Debian 侧 LAN 的路由：

   ```routeros
   /ip route add dst-address=192.168.40.0/24 gateway=sstp-to-server comment="SSTP server LAN"
   ```

2. 等待 PPP 会话上线，在 Debian 上确认 `ip route get 172.16.2.201` 指向 `sstpN`，再配置回程路由：

   ```bash
   sudo ip route replace 192.168.30.0/24 via 172.16.2.201
   ```

   接口断开后这条路由可能消失。要自动恢复，应在匹配该站点的 PPP 上线事件中重装路由，不要在隧道尚未建立时只执行一次。

3. 在两端防火墙允许相应的转发。若 Debian 侧 LAN 使用其他默认网关，该网关也需要经 Debian 返回 `192.168.30.0/24` 的路由；不要为掩盖缺少回程路由而给站点互联加 NAT。

### 可选：客户端经 Debian 出公网

先在 RouterOS 配置所需的目标或策略路由，确保 SSTP 服务端的公网 IP 仍经原 WAN 可达。服务端 NAT 不会自动改变客户端选路。以下 nftables 示例只匹配默认动态隧道地址并通过 `eth0` 出口做 NAT，不包含固定地址 `.201` 和 RouterOS LAN `192.168.30.0/24`。若需要转发这些源地址，请显式加入所需地址，避免误匹配其他转发流量。

```nft
table ip sstpd {
  chain postrouting {
    type nat hook postrouting priority srcnat; policy accept;
    oifname "eth0" ip saddr 172.16.2.10-200 masquerade
  }
}
```

按实际出口接口修改，并将规则合并到系统实际加载的 nftables 配置。现有 forward 策略仍须放行对应的隧道→公网流量和已建立连接的回包。不要清空已有规则来套用示例。

## 6. 排错和验证

```bash
sudo journalctl -u sstpd -b
sudo tail -n 50 /var/log/accel-ppp/{emerg,error,accel-ppp}.log
ip -brief address
```

| 现象 | 优先检查 |
| --- | --- |
| 服务退出或无监听 | 端口是否被占用、证书/私钥能否加载、服务是否用了补丁后的二进制 |
| TCP 通但 TLS 失败 | RouterOS 时间与 CA 信任、SAN 与拨号域名、证书是否为 RSA，及两端 TLS 1.2 套件 |
| TLS 成功但 PPP 失败 | `/dev/ppp` 与内核模块、MS-CHAPv2、账号密码、固定地址或动态池配置 |
| 隧道已连接但 LAN 不通 | 两端地址是否重叠、PPP 上线后的回程路由、`ip_forward` 和 forward 规则 |

可从客户端所在网络的 Linux 主机验证 TLS（私有 CA 用 `-CAfile` 指定）：

```bash
openssl s_client -connect vpn.example.com:443 -servername vpn.example.com \
  -verify_hostname vpn.example.com -verify_return_error -tls1_2 \
  -cipher 'AES256-GCM-SHA384:AES256-SHA' -brief </dev/null
```

有 Python 3 时，也可用 `python3 tests/sstp_smoke.py /usr/local/sbin/accel-pppd` 验证回环端口冲突、证书缺失和正常 TLS 握手。测试只用临时配置及本机回环，不替代 RouterOS 实机拨号、PPP 分址和双向路由验收。
