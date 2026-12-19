# 没有 Mac 时：编译 iOS 并装到 iPhone

> 结论：**GitHub Actions 的 macOS 运行器负责编译，Windows 上的 Sideloadly 用你的 Apple ID 负责签名和安装。**
> 编译这一步已经跑通，产物是一个未签名 IPA；安装只需要一根数据线和一个 Apple ID。

## 1. 已经做好的部分

- 工作流：[`.github/workflows/ios-unsigned-ipa.yml`](../.github/workflows/ios-unsigned-ipa.yml)
- 最新一次成功构建：run `50497311897`（macOS 15 运行器，`xcodebuild` Release，`iphoneos`）
- 产物：`GalleryCAT-unsigned.ipa`（620 KB，arm64，bundle id `com.gallerycat.ios`，最低 iOS 16.0）
  - 包内没有 `_CodeSignature` 与 `embedded.mobileprovision` —— 确认是**未签名**包，需要本机签名后才能装。

### 如何再次构建

- 任何推送到 `ios/**` 的改动都会自动触发；也可以在 GitHub 仓库的 **Actions → ios-unsigned-ipa → Run workflow** 手动触发。
- 构建完成后，在该次 run 的页面底部 **Artifacts** 下载 `GalleryCAT-unsigned-ipa`。
- 失败时同一页面可下载 `xcodebuild-log` 看完整错误。

## 2. 安装到 iPhone（Windows + Sideloadly）

### 2.1 准备

1. 在这台 Windows 上安装苹果官方版 **iTunes 和 iCloud for Windows**（从 apple.com 下载，**不要用 Microsoft Store 版**，否则装不上 USB 驱动）。
2. 下载并安装 **Sideloadly**（sideloadly.io）。
3. 用数据线连接 iPhone，解锁手机，在手机上点「信任此电脑」。
4. 拿到 IPA：本仓库 `.toolchain` 之外的 `dist/GalleryCAT-unsigned.ipa`，或从 GitHub Actions 的 Artifacts 下载。

### 2.2 签名并安装

1. 打开 Sideloadly，把 IPA 拖进去。
2. 在 Apple ID 一栏填你的 Apple ID（免费账号即可）。
3. 点「Start」。Sideloadly 会要求 Apple ID 密码；如果账号开了双重认证，会要求输入 6 位验证码，或用「App 专用密码」（在 appleid.apple.com 生成）。
   - **密码只填在 Sideloadly 的窗口里**，不要发到聊天里。
4. 等待进度完成，提示完成后手机会出现 GalleryCAT 图标。

### 2.3 首次打开前还要做两件事

1. **信任开发者**：iPhone → 设置 → 通用 → VPN 与设备管理 → 开发者 App → 选择你的 Apple ID → 信任。
2. **开发者模式**（iOS 16 及以上）：设置 → 隐私与安全性 → 开发者模式 → 打开 → 重启手机。
3. 打开 GalleryCAT，按提示允许「照片」「本地网络」权限。

## 3. 免费 Apple ID 的限制

| 项 | 免费 Apple ID | 付费开发者账号（$99/年） |
|---|---|---|
| 签名有效期 | **7 天**，过期后闪退 | 约 1 年 |
| 数量 | 每台设备最多 3 个自签 App | 宽松 |
| 能力 | 不支持推送、iCloud 等特殊 entitlement（本项目不用） | 可用全部能力 |

7 天到期后：**重新用 Sideloadly 签名并安装同一个 IPA**（覆盖安装，数据通常保留）。
如果不想每周手动弄，可以用 **AltStore**：Windows 上装 AltServer，手机和电脑连同一 Wi-Fi，它会在到期前自动重签；或者 **SideStore**（装好一次后不依赖电脑）。

## 4. 其他选择

- **借一台 Mac**：打开 `ios/GalleryCAT.xcodeproj`，选 Team 后直接运行到手机（最简单，一次就好）。
- **租云 Mac**（MacinCloud 等）：按小时计费，可以远程操作 Xcode，但真机仍要能连上那台 Mac，不如本方案方便。
- **付费账号 + CI 签名**：把开发者证书、描述文件、设备 UDID 配好后，可以让工作流直接产出已签名 IPA 甚至 TestFlight 包。需要的话告诉我，我可以改工作流。

## 5. 注意事项

- 这是**第一次编译通过**，还没有在真机上运行过。运行时问题（例如 Live Photo 合成、相册权限弹窗）需要装到手机后验证；有问题把现象或日志发我。
- 之后每次改 iOS 代码，push 就会自动重新构建；到 Actions 页面下载新 IPA 再签一次即可。
- CI 只有公开仓库的 macOS 运行器免费；当前仓库是 public。如果改成 private，每分钟都算额度。
