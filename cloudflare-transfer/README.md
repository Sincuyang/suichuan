# 随传 Cloudflare 外网传输

这是随传项目中与局域网直连、Go WebSocket 中转相互独立的第三种传输模式。它使用 Cloudflare Workers + D1 + KV，实现发送方和接收方不在同一网络、且不需要同时在线时的加密文件中转。

生产地址：

```text
https://file-transfer.sincuyang-life-workshop.workers.dev
```

> 当前国内/校园网络可能无法直接访问 `workers.dev`，需要为 Worker 绑定自定义域名并解析到 Cloudflare。自定义域名不改变 Worker 或 D1/KV 数据。

## 独立资源

本项目只使用以下新资源，不读取或修改 Life Workshop：

| 类型 | 名称 | 标识 |
|---|---|---|
| Worker | `file-transfer` | 独立部署 |
| D1 | `file-transfer-db` | `35c9e5c9-a442-4c39-a311-8c5f4ac76e90` |
| KV | `file-transfer-files` | `af9f6702717f444a813f33672ec3c921` |

管理密钥是 Worker Secret `FILE_TRANSFER_ADMIN_TOKEN`。它不写入源码或 Git；当前电脑的本机值位于已忽略的 `cloudflare-transfer/.dev.vars`，发送页面需要填写同一密钥才能创建和上传任务。接收方不需要管理密钥。

## 为什么不是 25 MiB 单文件限制

浏览器先在本地把文件按 12 MiB 明文分片，每片独立使用 AES-GCM 加密并附加 16 字节认证标签，因此单个 KV 值最大约为 `12 MiB + 16 B`，低于 KV 的 25 MiB 上限。27 MiB、100 MiB 等文件会拆成多个密文分片，接收方下载全部分片后按清单顺序合并并解密。

当前上限：

- 单次最多 100 个文件、1024 个密文分片。
- 单次总原始/密文规模上限 512 MiB。
- 单个密文分片不超过 20 MiB。
- 有效期 5 分钟至 7 天。
- 免费账号仍受 Workers、KV 每日读写次数和约 1 GB 存储额度约束。

## 加密流程

1. 浏览器计算每个文件明文的增量 SHA-256。
2. 随机生成 16 字节 salt，用 PBKDF2-SHA256 250,000 次迭代从传输密码派生 AES-256 密钥。
3. 每个分片生成随机 96 位 IV，AES-GCM 认证附加数据绑定文件 ID、分片序号和明文大小。
4. 加密清单包含原文件名、MIME、大小、SHA-256、各分片 IV 和随机完成凭据。清单本身也使用 AES-GCM 加密。
5. 上传时每片密文包含 16 字节认证标签。Worker 只验证任务、数量、分片大小和状态，不持有传输密码。
6. 接收方输入传输码后先只获取密文清单；输入密码后在本机解锁文件名，再逐片下载、解密、合并并重新计算 SHA-256。校验失败不保存文件。
7. 一次性传输只有在本机完整解密并校验全部文件后，使用清单里的随机完成凭据通知 Worker。Worker 校验其 SHA-256 后立即把任务标记为销毁并删除 KV 分片。

传输密码不会发送给 Worker。D1 只保存密文清单、文件 ID/顺序/分片大小、状态、有效期和下载计数；KV 只保存 AES-GCM 密文。

## API

| 方法 | 路径 | 权限 | 作用 |
|---|---|---|---|
| `GET` | `/v1/status` | 公开 | Worker 状态、限制和在线时间 |
| `GET` | `/v1/admin/verify` | 管理密钥 | 发送页校验权限 |
| `POST` | `/v1/transfers` | 管理密钥 | 创建任务并生成 12 位高熵传输码 |
| `PUT` | `/v1/transfers/:code/files/:fileId/chunks/:index` | 管理密钥 | 上传指定大小的密文分片 |
| `POST` | `/v1/transfers/:code/complete` | 管理密钥 | 校验所有分片已上传并完成任务 |
| `GET` | `/v1/transfers/:code` | 公开 | 获取密文清单和分片信息 |
| `GET` | `/v1/transfers/:code/files/:fileId/chunks/:index` | 公开 | 下载密文分片 |
| `DELETE` | `/v1/transfers/:code` | 管理密钥 | 取消任务并尽力删除 KV 分片 |
| `POST` | `/v1/transfers/:code/downloaded` | 完成凭据 | 记录完整下载；一次性任务立即销毁 |
| `POST` | `/v1/admin/cleanup` | 管理密钥 | 手动执行一次过期元数据清理 |

传输码使用浏览器/Worker 密码学安全随机数生成，共 12 位，字符集移除 `0/O/1/I`，随机空间为 60 位。分片按 KV TTL 自动过期，接口按时间拒绝过期访问。每天 03:17 UTC 清理过期超过 24 小时的 D1 记录，每次最多 100 条。一次性下载确认和主动取消仍立即尝试删除已上传的分片。

## 本地开发与测试

```powershell
cd cloudflare-transfer
$env:WRANGLER_SEND_METRICS = 'false'
npx wrangler d1 execute file-transfer-db --local --file schema.sql
npx wrangler dev --local --ip 127.0.0.1 --port 8788
```

另开终端：

```powershell
cd cloudflare-transfer
$line = Get-Content .dev.vars | Where-Object { $_ -like 'FILE_TRANSFER_ADMIN_TOKEN=*' }
$env:FILE_TRANSFER_ADMIN_TOKEN = $line.Substring($line.IndexOf('=') + 1)
$env:TRANSFER_TEST_BASE_URL = 'http://127.0.0.1:8788'

node --test test/crypto.test.mjs test/quota.test.mjs
node test/idle-browser.mjs
node --test test/worker.integration.test.mjs
node test/browser.e2e.mjs
```

浏览器测试使用本机无头 Chrome 和 `playwright-core`，可通过 `CHROME_PATH` 指定 Chrome。空闲测试拦截全部网络请求，无需本地 Worker、密钥或真实云端额度。完整端到端测试的视口为 390×844。测试覆盖：

- 增量 SHA-256、PBKDF2、AES-GCM 和错误密码。
- 普通文档、多文件、27 MiB 文件拆成 3 个密文片并完整还原。
- 错误传输码、错误密码、一次性销毁、取消和过期。
- 刷新后传输码与解锁状态恢复（密码不会持久化）。
- 发送页面错误密码提示、正确解锁、多文件下载与 SHA-256 校验。
- 浏览器控制台和页面异常为 0。

## 部署

```powershell
cd cloudflare-transfer
$env:WRANGLER_SEND_METRICS = 'false'
npx wrangler d1 execute file-transfer-db --remote --file schema.sql
npx wrangler secret put FILE_TRANSFER_ADMIN_TOKEN
npx wrangler deploy
```

不要把 `.dev.vars`、管理密钥、传输密码或用户文件内容提交到 Git。

### 绑定自定义域名

当前网络直接访问 `workers.dev` 会被 DNS 污染或超时，但通过已配置的系统代理可以访问。要让手机流量、校园网和普通浏览器稳定访问，请在 Cloudflare 控制面的 `file-transfer` Worker 中添加 Custom Domain，例如 `transfer.example.com`。绑定后会得到：

```text
https://transfer.example.com
```

不需要修改 Worker 代码或数据库；前端和 API 使用同源相对地址。
