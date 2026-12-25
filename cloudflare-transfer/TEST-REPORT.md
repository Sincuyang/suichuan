# Cloudflare 外网传输验收记录

日期：2026-12-25

Worker：`file-transfer`

地址：`https://file-transfer.sincuyang-life-workshop.workers.dev`

最终部署版本：`313d053f-d594-4d75-99e8-28c87222c7a0`

## 独立资源核对

- D1：`file-transfer-db` / `35c9e5c9-a442-4c39-a311-8c5f4ac76e90`
- KV：`file-transfer-files` / `af9f6702717f444a813f33672ec3c921`
- Worker Secret：`FILE_TRANSFER_ADMIN_TOKEN`，只记录名称，不记录值。
- Life Workshop 的 Worker、D1、KV 与密钥未被代码或部署命令修改。

## 本地自动化

`node --test test/crypto.test.mjs`：3 项通过。

- 增量 SHA-256 与 Node `crypto` 在空数据、边界长度和 200003 字节随机数据上结果一致。
- PBKDF2 + AES-GCM 加密清单可正确解密，错误密码失败且密文不含明文文件名。
- 分片密文带认证，修改文件 ID、序号或大小后解密失败。

`node --test test/worker.integration.test.mjs`：4 项通过。

- Worker 状态、错误管理密钥 401、正确管理密钥、随机 12 位传输码。
- 普通中文文档、多文件和 27 MiB+123 字节文件；27 MiB 文件拆成 3 个密文片，所有分片小于 20 MiB，解密后 SHA-256 与原文一致。
- 错误传输码、错误密码、一次性下载销毁、销毁后 410、取消任务与分片清理。
- 通过本地 D1 将任务置为过期，立即返回 410 并删除分片。

## 手机尺寸浏览器测试

`node test/browser.e2e.mjs`，Edge 无头浏览器，视口 `390×844`，`acceptDownloads: true`。

本地 Wrangler 与部署后的远程 Worker 均通过，输出：

```json
{"ok":true,"viewport":"390x844","filesVerified":4,"largeFileBytes":28311873,"consoleErrors":0,"pageErrors":0}
```

实际验证内容：

- 发送普通中文文本文档，页面完成 PBKDF2 和 AES-GCM 本地加密后上传。
- 接收页先只允许输入传输码；验证后显示密码框，密码错误有明确提示且不显示文件清单。
- 刷新页面后传输码和已找到的加密任务状态恢复，密码不会恢复或持久化。
- 正确密码解锁后显示文件名，下载、解密并逐字节比较内容一致。
- 一次性传输完整下载后，页面显示云端已销毁，再访问返回 410。
- 选择 3 个文件，其中包括 `27 MiB + 321 B` 文件；浏览器上传、接收、下载后 3 个文件顺序正确、内容逐字节一致。
- 浏览器控制台错误 0，页面未捕获异常 0。

远程测试产生的可下载测试任务已经调用管理接口取消，KV 列表核对为 `[]`，Worker `/v1/status` 显示 `activeTransfers: 0`。

## 当前网络限制

- 不使用代理直接访问 `file-transfer.sincuyang-life-workshop.workers.dev` 时连接超时；同机直接访问已有 `life-workshop-sync...workers.dev` 也超时，确认是当前网络对 `workers.dev` 的访问问题，不是新 Worker 故障。
- Windows 已配置系统代理 `127.0.0.1:7897`。Edge 使用系统代理的远程部署验收通过；命令行访问需使用该代理。
- 因此本报告确认“部署后的真实 Worker 经当前系统代理可完整传输”，但不宣称“当前网络直连 `workers.dev` 已通过”。
- 要给手机流量、校园网及未配置代理的用户使用，必须为 `file-transfer` Worker 绑定处于 Cloudflare 的自定义域名。绑定域名后无需修改 Worker、D1、KV 或前端代码。
