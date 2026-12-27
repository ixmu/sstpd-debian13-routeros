# 证书自动续期接法（sstpd 不响应 SIGHUP，只能重启，所以「校验通过才重启」）

证书/私钥路径由你手工指定并登记在 `/etc/sstpd/cert-path.env`，续期工具直接往这两个固定路径写就行。

## acme.sh（最省事：install-cert 直接写到登记路径）

```bash
acme.sh --install-cert -d sstp.example.com \
  --key-file       /root/sstp/cert/privkey.key \
  --fullchain-file /root/sstp/cert/fullchain.pem \
  --restatedays 20 \
  --renew-hook "/usr/local/bin/sstpd-deploy-cert maybe"
```
`--renew-hook` 只在真的续出新手串时执行；`maybe` 内部还会比指纹，重复触发不会反复重启。

## certbot

```bash
# /etc/letsencrypt/renewal-hooks/deploy/sstp.sh （必须可执行）
#!/bin/sh
exec /usr/local/bin/sstpd-deploy-cert install --certbot
```
`--certbot` 会读 `RENEWED_LINEAGE`，把 `fullchain.pem`/`privkey.pem` 拷到登记路径（不建软链）。
`certbot renew --deploy-hook "/usr/local/bin/sstpd-deploy-cert install --certbot"` 等价。

## 什么都不配

`sstpd-cert.path`（文件一改就生效）+ `sstpd-cert.timer`（每小时兜底，处理 certbot 那种
把软链重新指向新文件、inotify 收不到的情况）会自己完成：校验 → 生效 → 失败回滚。
手工触发：

```bash
/usr/local/bin/sstpd-deploy-cert status     # 看路径/剩余天数/是否已生效
/usr/local/bin/sstpd-deploy-cert check      # 只校验不重启（续期前可以先跑这个）
/usr/local/bin/sstpd-deploy-cert reload [--force]
systemctl start sstpd-cert.service          # 立刻手动触发一次
```

## 生效验证

```bash
echo | openssl s_client -connect 127.0.0.1:443 -servername sstp.example.com 2>/dev/null \
  | openssl x509 -noout -dates -fingerprint -sha256
```
注意：SSTP 不是 HTTP，别用 `curl http://.../` 做健康检查；判活看 `ss -tlnp 'sport = :443'` 加 `journalctl -u sstpd`。
