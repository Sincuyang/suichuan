# 随传

在 Android 手机、平板和 Windows 电脑之间传文字、照片、视频和大文件。无需注册或登录，同一 Wi-Fi 下配对后就能直传。收发内容集中在一个可搜索的收件箱，临时文件到期自动清理。

## 下载 v2.0.5

Windows 现在可以把一组文件拖进随传，核对收件设备后一次发送。已送达和已接收的文件都能复制，Windows 另存时还可以选择目标文件夹。

| 设备 | 下载 | 安装方式 |
| --- | --- | --- |
| Android 7.0 及以上，ARM64 | [下载 APK · 25.2 MiB](https://github.com/Sincuyang/suichuan/releases/download/v2.0.5/suichuan-2.0.5-arm64.apk) | 打开 APK 安装。更新时直接覆盖同签名旧版，请勿先卸载或清除应用数据 |
| Windows x64 | [下载 ZIP · 12.4 MiB](https://github.com/Sincuyang/suichuan/releases/download/v2.0.5/suichuan-2.0.5-x64.zip) | 完整解压到新目录，运行 `suichuan.exe`，保留同目录的 DLL 和 data 文件夹 |

[本版更新说明](https://github.com/Sincuyang/suichuan/releases/tag/v2.0.5) · [SHA-256 校验值](https://github.com/Sincuyang/suichuan/releases/download/v2.0.5/SHA256SUMS.txt) · [所有历史版本](https://github.com/Sincuyang/suichuan/releases)

建议两端一起升级。Android 安装包沿用 GitHub v2.0.3 的开发签名，仅供直接安装体验。如果系统提示签名冲突，请保留原应用和数据，先核对安装包来源。旧款 32 位 Android 设备可从 [v1.2.1](https://github.com/Sincuyang/suichuan/releases/tag/v1.2.1) 下载 ARMv7 版本，该版本不含新版收件箱和后台保护。

## 第一次发送

1. **配对。** 两台设备连上同一 Wi-Fi 并打开随传。点「配对设备」或「更多 → 配对与单独发送」，一端显示配对码，另一端输入 8 位配对码或用 Android 扫码。自动发现失败时，可在该页面手动输入对方显示的 `IP:端口`。
2. **选择收件设备。** 回到首页，点「关联设备」、在线数量或「更多 → 共享设备」，勾选要发往的设备。每台发送设备分别设置。临时配对的设备不会自动加入，收到的内容也不会继续转发。
3. **发送。** 输入文字或点加号添加文件，核对底部「发往」名单后点蓝色箭头。对方离线时，任务先保存在本机。双方重新上线且能连接时再投递，送达前请勿移动或修改原文件。

### Windows 拖放发送

从桌面或资源管理器选中一个或多个文件，拖到随传窗口。看到「松开以添加文件」时松开鼠标，文件就会出现在输入框上方。已有文字会保留，同一路径的文件只添加一次。拖错了可以点文件旁的叉号移除，原文件会保留。

**松开鼠标不会自动发送。** 核对底部「发往」名单后，点蓝色箭头发送。要发送整个文件夹，请使用「更多 → 配对与单独发送」中的文件夹功能，或先压缩再拖入。

<details>
<summary>查看共享收件箱示例</summary>

<img src="docs/inbox-preview.png" width="320" alt="共享收件箱示例，按类型筛选收发记录，底部选择投递设备并发送">

</details>

### 文件会保留多久？

新安装默认保留 3 天，升级保留已有设置。首页可更改保留时间。到期清理会移除未置顶的临时文件、新收件箱记录和待发任务。发送原件、另存副本和正在传输的项目会保留。各设备独立管理自己的文件。

### 如何复制或另存文件？

已送达的文件右侧有复制按钮，收到的文件右侧有下载按钮。点记录旁的「…」或长按记录，也可以选择「复制文件」或「另存到本机」。历史记录和备传池的操作菜单里也有这两项。

- **复制文件**后，Windows 上可在资源管理器中按 Ctrl+V 粘贴，Android 上可粘贴到支持文件的应用。请在移动原件或清理临时文件前完成粘贴。
- **另存到本机**时，Windows 会让你选择目标文件夹，Android 仍保存到「随传/已保存」。同名文件自动编号，取消选择不会保存。另存的副本不受临时文件清理影响。

### 熄屏或切到后台会中断吗？

- **正在收发文件**时，Android 会尝试启动前台服务并临时保持处理器运行。看到进度后可以切换应用或锁屏。需要在通知栏查看进度时，点「更多 → 允许显示传输通知」。通知不显示文件名。
- **想先锁屏再收件**时，在手机上打开「更多 → 后台接收 15 分钟」。只接收已配对设备的投递，点首页提示可提前结束。到时已开始的传输仍会继续。
- **省电策略。** 仅发文字或离线排队不会启动保护。所有任务结束或暂停约 2 秒后释放保护。连续约 2 分钟无进度时传输保护会超时，手动开启的接收时段单独计时。
- **中断恢复。** 短时断线会尝试从对方已确认的位置继续。若发送端进程退出，重新打开后，仍在有效期内且目标仍是共享成员的在发文件会重新排队，核对原文件大小和修改时间后可能从头重发。暂停、取消和单独发送的文件不会自动重发。

请勿从最近任务里划掉随传。系统深度休眠、厂商省电限制和长时间断网仍可能中断传输。本版已做模拟生命周期和本机网络测试，尚未完成 Android 真机熄屏验证。

## 选择传输方式

| 场景 | 使用方式 | 是否需要同时在线 |
| --- | --- | --- |
| 同一 Wi-Fi 或热点 | 默认使用局域网直连，不消耗 Cloudflare 额度 | 实际传输时需要 |
| 不同网络或校园网隔离 | [部署 Go 中转](relay/README.md)，两端在「更多 → 配对与单独发送 → 公网中转」填写同一个 `wss://` 地址 | 需要 |
| 想先上传、稍后取件 | [打开独立网页版](https://file-transfer.sincuyang-life-workshop.workers.dev)，上传需管理密钥，接收需传输码和密码 | 不需要 |

客户端不会自动把待发文件上传到 Cloudflare。网页版单独部署，有效期为 5 分钟至 7 天，单次上限 512 MiB。详见 [网页版说明与部署](cloudflare-transfer/README.md)。部分网络可能无法访问 `workers.dev`。

## 开发与验证

使用 Flutter、Android SDK 和 Visual Studio 的 C++ 桌面开发工具构建客户端。Go 中转和 Cloudflare 网页可独立部署。

```sh
flutter pub get
dart analyze lib test tool
flutter test
flutter build apk --release --target-platform android-arm64 --split-per-abi
dart run tool/verify_android_apk.dart build/app/outputs/flutter-apk/app-arm64-v8a-release.apk
flutter build windows --release
```

每个新构建目录都需要先运行 `flutter pub get`，生成 Android 原生插件注册文件。发布前检查最终 APK 的注册类、存储组件和各个插件的注册标记。模拟存储的 Flutter 测试无法验证这些文件是否已打包。

发布 Android 更新前，使用 Android SDK 的 `apksigner verify --print-certs` 核对安装包签名。GitHub v2.0.3 和 v2.0.5 的签名证书 SHA-256 指纹为 `8fe5873719632079b27345f3d3d0c2605231dd8d53263dd68717354ab4507c09`。下载文件本身的 SHA-256 请查看本版校验值。

局域网直连使用 X25519 配对和 AES-GCM 分块加密。新版两端对 1 MiB 及以上文件协商使用 1 MiB 分块，旧版、较小文件和自托管中转保留 256 KiB 分块。支持时，Windows 和 Android 会调用本机 AES-GCM 实现。

运行 `flutter test --no-pub tool/transfer_benchmark.dart -r expanded` 可测本地初始化和 8 MiB 加密回环。脚本预热后测量五次，每次核对接收文件的 SHA-256。结果仅用于本机版本间比较，实际速度取决于设备和网络。

- [局域网传输与备传池设计](docs/PHASE-1.md)
- [公网加密中转设计](docs/PHASE-2.md)
- [多设备与文件夹设计](docs/PHASE-3.md)
- [中转服务部署、测试和限制](relay/README.md)

自托管中转只转发在线设备之间的密文，同一中转上的设备名称互相可见。设备专属密钥目前保存在应用私有偏好存储中。正式上架前需配置独立发布签名，并将密钥迁移至平台凭据存储。
