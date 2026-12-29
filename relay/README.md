# 随传公网中转服务

该服务为中转服务，只转发加密控制消息和文件密文，不保存文字、文件名、文件内容或传输记录。设备注册时提交的随机凭据只以 SHA-256 摘要保存在 `/data/devices.json`。

## 协议职责

- 两端设备通过 `wss://` 主动连接，适用于校园网客户端隔离、蜂窝网络和不同局域网。
- 服务器按设备 ID 转发加密请求、加密确认和二进制文件分块。
- 在线状态包含设备 ID、名称、平台和短时配对公钥；不包含已配对设备密钥。
- 服务器不承担离线暂存。任一端断开时，客户端会重连并通过已确认分块位置恢复当前传输。

## 使用 Docker Compose 部署

准备一台公网服务器，将域名的 `A`/`AAAA` 记录指向服务器，并开放 TCP `80`、TCP `443`。Caddy 会自动申请和续期 HTTPS 证书。

```bash
cd relay
printf 'DOMAIN=relay.example.com\n' > .env
docker compose up -d --build
curl https://relay.example.com/healthz
```

在随传中选择「更多 → 配对与单独发送 → 公网中转」，填写服务地址。

```text
wss://relay.example.com
```

客户端会自动使用 `wss://relay.example.com/ws`。正式公网不允许明文 `ws://`。

## 本机或临时测试

```powershell
$env:GOPROXY = 'https://goproxy.cn,direct'
go run ./cmd/relay -listen 127.0.0.1:8080 -data ./data/devices.json
```

本机调试时 App 可填写 `ws://127.0.0.1:8080`；Android 模拟器访问宿主机填写 `ws://10.0.2.2:8080`。

如果只是临时验证手机使用移动网络连接电脑上的中转，可用 Cloudflare Quick Tunnel 等 TLS 隧道把本机 `8080` 暴露为临时 `https://` 地址，再在 App 中使用对应的 `wss://` 地址。临时地址每次可能变化，不适合长期使用。

## 环境变量

| 变量 | 说明 | 默认值 |
|---|---|---|
| `DOMAIN` | 已解析到服务器的公网域名 | 必填 |
| `GOPROXY` | Go 模块代理，国内服务器可设为 `https://goproxy.cn,direct` | 无 |

## 验证

```bash
go test ./...
go vet ./...
```

测试覆盖设备凭据防冒充、在线广播、加密控制消息转发、二进制分块转发和错误凭据拒绝。

## 安全边界

- 这是单租户个人中转。当前在线设备列表对同一服务上的所有在线设备可见，不建议把同一域名提供给互不信任的人群。
- 首版未实现账号体系、管理后台、限流和离线对象存储。
- 正式运营前应增加账号或邀请码隔离、按设备限速、审计与监控。
