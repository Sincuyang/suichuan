# 随传

随传是一个局域网设备间投递工具。第一阶段覆盖 Android 手机、Android 平板和 Windows 电脑：同一 Wi-Fi 下自动发现设备，配对后加密发送文字、图片、视频和任意文件。

## 立即下载

- **vivo / Android 手机和平板（推荐）**：[下载 arm64 APK](https://github.com/Sincuyang/suichuan/releases/download/v1.0.0/suichuan-android-arm64-v1.0.0.apk)
- **Windows 电脑**：[下载 Windows x64 发布包](https://github.com/Sincuyang/suichuan/releases/download/v1.0.0/suichuan-windows-x64-v1.0.0.zip)
- **较旧的 32 位 Android 设备**：[下载 armv7 APK](https://github.com/Sincuyang/suichuan/releases/download/v1.0.0/suichuan-android-armv7-v1.0.0.apk)
- [查看 v1.0.0 发布说明](https://github.com/Sincuyang/suichuan/releases/tag/v1.0.0)

## 已实现

- UDP 广播与组播局域网发现，设备上线、离线和配对窗口实时更新。
- 8 位短时配对码和二维码配对，X25519 临时密钥交换。
- 设备专属随机密钥、AES-256-GCM 消息加密和文件分块加密。
- 文字、图片、视频、普通文件发送；文件支持进度、暂停、继续、取消和当前任务断线续传。
- 默认设备、星标选择和“从系统分享时自动发送”。
- Android 系统分享目标，可接收其他应用分享的文字、单文件和多文件。
- 备传池：接收文件自动暂存，支持图片/视频/文件分类、关键词、今天/最近 7 天/最近 30 天/自定义日期查找、置顶、1/7/30 天自动清理、批量移出或彻底删除。
- 传输记录：按方向、类型、时间和关键词管理，支持批量清理、复制文字、打开文件、把已发送文件复制到备传池。

完整设计见 [docs/PHASE-1.md](docs/PHASE-1.md)。

## 开发环境

- Flutter 3.50.4 / Dart 3.14.4
- Android SDK 36、Build Tools 36.0.0、JDK 17+
- Windows 10/11、Visual Studio 2022（仅构建 Windows 客户端需要）

本项目所在机器的工具安装位置：

- Flutter：`D:\Personalsoftwareinstall\flutter`
- Android SDK：`D:\Personalsoftwareinstall\android-sdk`
- Gradle 缓存：`D:\Personalsoftwareinstall\gradle-cache`

PowerShell 中配置环境：

```powershell
$env:ANDROID_HOME = 'D:\Personalsoftwareinstall\android-sdk'
$env:ANDROID_SDK_ROOT = $env:ANDROID_HOME
$env:JAVA_HOME = 'D:\devtools\jdk-21.0.2'
$env:GRADLE_USER_HOME = 'D:\Personalsoftwareinstall\gradle-cache'
$env:PUB_HOSTED_URL = 'https://pub.flutter-io.cn'
$env:FLUTTER_STORAGE_BASE_URL = 'https://storage.flutter-io.cn'
```

## 运行

```powershell
& 'D:\Personalsoftwareinstall\flutter\bin\flutter.bat' pub get
& 'D:\Personalsoftwareinstall\flutter\bin\flutter.bat' run -d windows
& 'D:\Personalsoftwareinstall\flutter\bin\flutter.bat' run -d android
```

Windows 上 Flutter 插件工程使用符号链接，需要先在“设置 → 系统 → 开发者选项”中打开“开发人员模式”。Android 构建不需要该设置。

当前工作区已经提供无需配置开发环境的构建产物：

- `dist/android/suichuan-android-arm64-v1.0.0.apk`：vivo 等现代 Android 手机、平板使用。
- `dist/android/suichuan-android-armv7-v1.0.0.apk`：较旧的 32 位 Android 设备。
- `dist/android/suichuan-android-x86_64-v1.0.0.apk`：x86_64 模拟器。
- `dist/windows/suichuan/suichuan.exe`：Windows 解压即用版本；整个 `suichuan` 目录需保持完整。
- `dist/suichuan-windows-x64-v1.0.0.zip`：Windows 发布包压缩版。
- `dist/SHA256SUMS.txt`：构建产物校验值。

这些是内测开发签名包，不能直接提交应用商店；正式发布前需要生成并妥善保管独立的发布签名。

本机工作区路径含中文。Android 发布包的 AOT 编译器无法读取该路径，Windows 的 CMake 也无法识别位于中文安装目录下的 MSVC，因此交付版从 `D:\Personalsoftwareinstall\build-workspaces\suichuan-windows` 的英文构建副本生成。源码改动仍以当前工作区为准；迁移工作区到纯英文路径可避免这一构建限制。

## 验证

```powershell
& 'D:\Personalsoftwareinstall\flutter\bin\flutter.bat' test --no-pub
& 'D:\Personalsoftwareinstall\flutter\bin\flutter.bat' analyze
```

集成测试会在本机启动两台独立服务，完成真实本机回环传输：配对、加密文字、700 KB 多分块文件和暂停/继续，并逐字节验证接收文件。

## 使用

1. 两端连接同一 Wi-Fi 并打开随传。
2. 接收端点击“附近设备”右上角的二维码按钮，显示配对码。
3. 发送端点选该设备，输入 8 位配对码；Android 也可以直接扫描二维码。
4. 点星标设置默认设备。开启“从系统分享时自动发送”后，在 vivo 系统分享面板选择随传即可投递。
5. 接收到的文件进入“备传池”，过期规则、置顶和批量清理都在该页完成。

## 第一阶段边界

- 不经过公网；双方不在同一局域网时无法传输。
- 应用彻底退出后不能继续接收，Android 前台服务常驻在下一小步实现。
- 当前任务支持断线续传；应用退出后的跨进程恢复尚未实现。
- 浏览器临时收件页、文件夹传输、多设备并发分发、剪贴板同步不在本阶段。
- 设备密钥当前保存在应用私有偏好存储中；发布版发布前应迁移到 Android Keystore / Windows 凭据保护。
