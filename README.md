# 随传

随传是面向 Android 手机、Android 平板和 Windows 电脑的加密文件投递工具。它既可以在同一 Wi-Fi 下高速直连，也可以通过自托管的公网加密中转，在校园网客户端隔离、蜂窝网络或不同网络之间发送文字、图片、视频和任意文件。

## 立即下载

- **vivo / Android 手机和平板（推荐）**：[下载 v1.2.1 arm64 APK](https://github.com/Sincuyang/suichuan/releases/download/v1.2.1/suichuan-android-arm64-v1.2.1.apk)
- **Windows 电脑**：[下载 v1.2.1 Windows x64 发布包](https://github.com/Sincuyang/suichuan/releases/download/v1.2.1/suichuan-windows-x64-v1.2.1.zip)
- **较旧的 32 位 Android 设备**：[下载 v1.2.1 armv7 APK](https://github.com/Sincuyang/suichuan/releases/download/v1.2.1/suichuan-android-armv7-v1.2.1.apk)
- [查看 v1.2.1 发布说明](https://github.com/Sincuyang/suichuan/releases/tag/v1.2.1)

> 校园网跨网络传输需要先部署本项目提供的公网中转服务。部署后，在 App 顶部点击“公网中转”，填写 `wss://你的中转域名`。没有配置中转地址时，App 仍使用局域网直连。

## Cloudflare 外网传输（无需同时在线）

项目新增了独立的浏览器页面，与局域网直连和 Go WebSocket 中转分开使用。发送方加密上传后可以关闭页面，接收方稍后通过传输码和密码下载：

[打开随传 Cloudflare 外网传输](https://file-transfer.sincuyang-life-workshop.workers.dev)

- Workers、D1、KV 均为独立资源，不复用 Life Workshop 的数据库、KV 或同步密钥。
- 密码只在本机参与 PBKDF2-SHA256，文件只以 AES-256-GCM 密文上传。
- 明文按 12 MiB 分片，密文单片低于 20 MiB，支持超过 25 MiB 的文件和多文件。
- 支持上传暂停、继续、取消、传输码复制、剩余有效期、一次性下载后销毁。
- 接收方先验证传输码，再输入密码解锁文件清单；下载、解密、SHA-256 校验完成后才保存并触发一次性销毁。
- 当前网络直接访问 `workers.dev` 会超时；本机系统代理下已通过部署后的真实 Worker 验收。正式分享前应给 Worker 绑定自定义域名。

实现、API、限制和部署测试说明见 [cloudflare-transfer/README.md](cloudflare-transfer/README.md)。

## 已实现

### 局域网直连

- UDP 广播与组播发现同一 Wi-Fi 下的 Windows、Android 手机和平板。
- 8 位短时配对码和二维码配对，X25519 临时密钥交换。
- 设备专属随机密钥、AES-256-GCM 消息加密和文件分块加密。
- 文字、图片、视频、普通文件发送；支持进度、暂停、继续、取消和断线续传。
- 默认设备、星标选择和 Android 系统分享自动发送。
- 自动发现被热点、VPN 或校园网广播策略拦截时，可手动输入另一台设备顶部显示的 `IP:端口` 建立直连。

### 公网加密中转

- 两端主动连接同一个 TLS/WSS 服务，不要求公网 IP、端口映射、UDP 或校园网允许设备互访。
- 局域网可用时优先直连；直连失败且中转在线时自动回退。
- 跨网络配对码和二维码配对，配对码参与 X25519/HKDF 密钥派生。
- 文字、控制请求、确认和文件分块全部端到端加密，中转服务只转发密文。
- 发送端断线或切换网络后自动重连，按接收端已确认的位置续传当前文件。
- App 顶部显示公网中转状态，可随时配置、更换或关闭中转地址。

### 备传池与记录

- 接收文件自动进入备传池，支持图片、视频、文件分类，关键词和日期查找。
- 支持置顶、1/7/30 天自动清理、批量移出和彻底删除。
- 传输记录支持按类型、时间、方向和关键词管理，复制文字、打开文件及存入备传池。

### 多设备与文件夹

- 可同时勾选多台在线设备，文字和文件按顺序逐台加密分发。
- 每次分发都生成独立的传输记录、进度和完成确认。
- 可将完整文件夹流式打包为 ZIP，保留根目录和内部目录结构。
- Android 使用系统文件夹授权读取，不申请广泛存储权限；不会跟随符号链接。
- 临时 ZIP 草稿在全部发送成功后自动清理，失败时保留以便重试。

详细设计：

- [第一阶段：局域网传输与备传池](docs/PHASE-1.md)
- [第二阶段：公网加密中转](docs/PHASE-2.md)
- [第三阶段：多设备与文件夹](docs/PHASE-3.md)
- [中转服务部署说明](relay/README.md)

## 部署公网中转

需要一台可公网访问的服务器和一个解析到该服务器的域名。安装 Docker 与 Docker Compose 后：

```bash
cd relay
printf 'DOMAIN=relay.example.com\n' > .env
docker compose up -d --build
curl https://relay.example.com/healthz
```

然后在 App 顶部点击“公网中转”，填写：

```text
wss://relay.example.com
```

完整说明、端口要求和安全边界见 [relay/README.md](relay/README.md)。也提供预编译服务端：

- `dist/relay/suichuan-relay-windows-amd64.exe`
- `dist/relay/suichuan-relay-linux-amd64`

Windows 可先本机运行验证：

```powershell
.\dist\relay\suichuan-relay-windows-amd64.exe -listen 127.0.0.1:8080 -data .\relay-devices.json
```

本机测试时 App 可填写 `ws://127.0.0.1:8080`。正式公网必须由 Caddy 或受信任的反向代理提供 TLS，App 会拒绝公网明文 `ws://` 地址。

## 手机使用

1. 两台设备打开随传。同一 Wi-Fi 下会自动出现在“附近设备”。
2. 使用中转时，两端都配置同一个公网中转地址；在线设备会出现在同一个列表。
3. 如果热点或校园网没有自动显示设备，点击“手动输入对方的 IP:端口”，填写另一台随传顶部显示的地址。
4. 接收端点击二维码按钮，显示配对码；发送端输入 8 位配对码，Android 也可直接扫码。
5. 点星标设置默认设备。开启“从系统分享时自动发送”后，在系统分享面板选择随传。
6. 接收到的文件自动进入备传池。

校园网仍需先在浏览器完成学校自己的认证，并允许访问所部署的 `wss://` 域名。中转无法绕过学校对目标域名的主动封锁。

## 开发与验证

工具安装位置：

- Flutter：`D:\Personalsoftwareinstall\flutter`
- Android SDK：`D:\Personalsoftwareinstall\android-sdk`
- Go：`D:\Personalsoftwareinstall\go`
- Gradle 缓存：`D:\Personalsoftwareinstall\gradle-cache`

```powershell
$env:ANDROID_HOME = 'D:\Personalsoftwareinstall\android-sdk'
$env:ANDROID_SDK_ROOT = $env:ANDROID_HOME
$env:JAVA_HOME = 'D:\devtools\jdk-21.0.2'
$env:GRADLE_USER_HOME = 'D:\Personalsoftwareinstall\gradle-cache'
$env:PUB_HOSTED_URL = 'https://pub.flutter-io.cn'
$env:FLUTTER_STORAGE_BASE_URL = 'https://storage.flutter-io.cn'

& 'D:\Personalsoftwareinstall\flutter\bin\flutter.bat' test --no-pub
& 'D:\Personalsoftwareinstall\flutter\bin\flutter.bat' analyze

$env:GOPATH = 'D:\Personalsoftwareinstall\go-data'
$env:GOPROXY = 'https://goproxy.cn,direct'
Set-Location relay
& 'D:\Personalsoftwareinstall\go\bin\go.exe' test ./...
& 'D:\Personalsoftwareinstall\go\bin\go.exe' vet ./...
```

Flutter 测试覆盖局域网配对、文字、700 KB 分块文件和暂停恢复；公网中转测试覆盖跨网络配对、文字、720 KB 文件、暂停、模拟发送端断线、自动重连和续传；文件夹测试验证中文目录、相对路径、二进制内容和流式打包进度。Go 测试覆盖设备凭据、在线广播、控制消息和二进制密文转发。

## 构建产物

- `dist/android/suichuan-android-arm64-v1.2.1.apk`
- `dist/android/suichuan-android-armv7-v1.2.1.apk`
- `dist/android/suichuan-android-x86_64-v1.2.1.apk`
- `dist/windows/suichuan/suichuan.exe`
- `dist/suichuan-windows-x64-v1.2.1.zip`
- `dist/relay/`：Windows 与 Linux 中转服务端
- `dist/SHA256SUMS.txt`：构建产物校验值

这些是内测开发签名包，不能直接提交应用商店。工作区路径含中文，Android AOT 与 Windows CMake 的发布构建在 `D:\Personalsoftwareinstall\build-workspaces\suichuan-windows` 的英文副本中完成，源码以当前工作区为准。

## 当前边界

- 公网中转必须由使用者或项目维护者部署；仓库不包含可长期免费使用的公共中转。
- 当前是单租户中转，同一中转上的在线设备名称互相可见；正式多人运营前需要账号或邀请码隔离、限流和监控。
- 只中转在线设备，不提供离线密文暂存。
- 应用彻底退出后不能后台接收；当前任务断线续传要求两端 App 仍在运行。
- 设备专属密钥目前保存在应用私有偏好存储中；正式上架前应迁移到 Android Keystore 和 Windows 凭据保护。
