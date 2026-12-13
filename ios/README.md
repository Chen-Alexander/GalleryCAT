# GalleryCAT iOS

双设备照片互传系统的 iOS 半边：SwiftUI + Network.framework + PhotoKit + SQLite，零第三方依赖，最低 iOS 16.0。

- **ACCEPTOR（接收端）**：监听 TCP `47321`，显示 6 位 PIN，用 PIN 认证后接收文件、按内容指纹去重、写回系统相册。
- **INITIATOR（发送端）**：通过 Bonjour（`_gcat._tcp`）发现设备，输入对方 PIN 后推送本机缺失于对方的内容；断点续传、不重传已完成项。
- **去重身份**：16 字节内容指纹 = CRC-32(IEEE) ‖ CRC-32C(Castagnoli) ‖ 文件长度（大端），见 `docs/PROTOCOL.md` §1.1。

## 1. 构建

### 环境

- macOS 13+，Xcode 15 或更高（iOS 16.0 SDK 及以上）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen) 2.35+：`brew install xcodegen`
- 一台 iPhone（iOS 16+）。模拟器可以编译，但相册与局域网发现行为不完整，建议真机。

### 生成并打开工程

```bash
cd ios
xcodegen generate
open GalleryCAT.xcodeproj
```

工程使用 `PROJECT` 的 `GALLERYCAT` target，Bundle ID 固定为 `com.gallerycat.ios`。

### 签名

1. Xcode → target `GalleryCAT` → Signing & Capabilities；
2. 勾选 **Automatically manage signing**，选择你的 Team；
3. 如果 `com.gallerycat.ios` 被占用，改成你自己的前缀（同时改 `project.yml` 里的 `PRODUCT_BUNDLE_IDENTIFIER`，再重新 `xcodegen generate`）；
4. 真机运行即可。App 需要的权限都会被系统弹窗请求，见下节。

### 关于 CommonCrypto

`PBKDF2` 走 `CCKeyDerivationPBKDF`。部分 Xcode SDK 没有 `CommonCrypto` 的 Swift modulemap，因此工程配置了桥接头
`GalleryCAT/Support/GalleryCAT-Bridging-Header.h`（`#import <CommonCrypto/CommonCrypto.h>`）；`CryptoBox.swift`
里同时保留了 `#if canImport(CommonCrypto)`，两种环境都能编译。

## 2. 使用

### 两台设备

1. 两台手机连接**同一个 Wi-Fi**（不要使用访客网络/开启 AP 隔离；也可以一台开热点、另一台连热点，但部分运营商热点会隔离客户端）。
2. **接收方**：打开 App → 打开「接收模式」→ 把屏幕上显示的 6 位 PIN 告诉对方。
3. **发送方**：打开 App → 在「发现的设备」里点对方的「同步」→ 输入 PIN → 开始。
4. 传输期间**保持本页在前台**：App 会关闭自动锁屏；切后台/锁屏会暂停，回到前台自动续传。

### 首次运行（基线索引）

第一次打开会请求照片读取权限，然后开始**基线索引**：遍历照片库，逐张下载原图（iCloud 照片会联网拉取，界面显示下载进度）
并以一次流式读取算出 `crc32 / crc32c / size` 指纹，写入 `content` 与 `outgoing` 表。

- 索引可随时中断，下次启动从 `content_id IS NULL` 的条目继续。
- 已索引且 `(size, mtime)` 未变化的照片不会重算。
- 「内容索引」卡片里的进度与「重新扫描照片库」按钮可手动触发增量扫描。

### 接收与去重

- **前置条件：必须先完成一次基线索引，接收模式才允许开启**。未完成时，「接收模式」开关会立即回弹，并弹出「需要先建立基线索引」提示；接收端底层（`Receiver.accept`）与监听启动也会再次检查该标志并拒绝启动。完成时间持久化在 `UserDefaults` 的 `gcat.baselineCompletedAt`。
- 接收端在 `PUT_BEGIN` 会先查 `content`：**已有该指纹且相册里确实存在** → 直接回 `PUT_ACK`，不会写第二份。
- 文件先落到 `Application Support/GalleryCAT/Parts/<指纹hex>.part`，`PUT_RESUME` 的偏移**只取 `.part` 的实际文件长度**，不信任数据库记账，因此杀进程/断网后仍能正确续传。
- `PUT_END` 后重算三要素（CRC-32、CRC-32C、size）全部一致才写相册；校验通过但空间 < 2 GiB 时保留 `.part` 并回错误码 4。
- 写回相册用 `PHPhotoLibrary.performChanges` + `PHAssetCreationRequest.addResource(with:fileURL:options:)`，保留原始文件名、UTI 与拍摄时间。

## 3. 权限

App 会请求：

| 权限 | 用途 | Info.plist key |
|---|---|---|
| 照片读取（readWrite / limited） | 枚举媒体、计算指纹、下载原图 | `NSPhotoLibraryUsageDescription` |
| 添加到相册 | 接收端保存对方传来的照片/视频 | `NSPhotoLibraryAddUsageDescription` |
| 本地网络 | Bonjour 发现 + TCP 传输 | `NSLocalNetworkUsageDescription` + `NSBonjourServices: _gcat._tcp` |

被拒绝时首页会显示引导卡片，按钮直接跳到系统设置。若「本地网络」被拒，发现/监听会失败，界面会提示去
`设置 → 隐私与安全性 → 本地网络` 重新允许。

## 4. 数据存放

| 内容 | 位置 |
|---|---|
| SQLite 索引库 | `Application Support/GalleryCAT/gallerycat.sqlite3`（WAL 模式） |
| 接收中间态 | `Application Support/GalleryCAT/Parts/<content-id>.part` |
| 发送暂存原图 | `Caches/GalleryCAT/Staging/<sha256(assetId)>.bin`（超过 4 GiB 自动清理，可随时重新下载） |

`outgoing` 表记录每个本机资产的发送状态：`pending → hashed → present | need_upload → uploading → done | failed`。
进程重启后 `failed/uploading` 在下一轮同步时重置为 `need_upload`，`done/present` 不会重发。

## 5. 目录结构

```
ios/
├─ project.yml                         XcodeGen 配置
├─ README.md
└─ GalleryCAT/
   ├─ Info.plist
   ├─ GalleryCATApp.swift              App 入口
   ├─ Core/
   │  ├─ Proto.swift                   帧类型/错误码/大端读写/命名净化
   │  ├─ CryptoBox.swift               PBKDF2 / HKDF / HMAC / AES-256-GCM
   │  ├─ Hasher.swift                  16 字节内容指纹（CRC-32 + CRC-32C + size）
   │  ├─ Store.swift                   SQLite：content / outgoing / transfer_journal / settings
   │  └─ Library.swift                 PhotoKit：枚举、下载原图、写回相册
   ├─ Net/
   │  ├─ Discovery.swift               NWBrowser / NWListener / Bonjour
   │  ├─ Session.swift                 握手 + 加密帧 + 心跳 + 超时
   │  ├─ Receiver.swift                ACCEPTOR 状态机
   │  ├─ Sender.swift                  索引流水线 + INITIATOR 上传队列
   │  └─ SyncEngine.swift              发送编排 / 退避重连 / 前后台暂停恢复
   ├─ UI/
   │  ├─ AppModel.swift                全局 ObservableObject
   │  ├─ ContentView.swift             主界面
   │  └─ Components.swift              复用组件
   ├─ Support/GalleryCAT-Bridging-Header.h
   └─ Assets.xcassets                  AppIcon / AccentColor
```

## 6. 自检

启动日志里会打印内容指纹自检（标准向量 `"123456789"`）：

- `CRC-32 = 0xCBF43926`
- `CRC-32C = 0xE3069283`

若显示「内容指纹自检失败」，说明 CRC 表/实现有问题，请不要使用传输功能。
另外如果有协议测试向量文件（`docs/VECTORS.md`），可用它对齐两端帧编解码、HKDF 与 `QUERY_RESULT` 位序。

## 7. 已知限制

- 一次连接只有一个方向；双向互传需要各发起一次。
- `outgoing` 的 `present/done` 是**全局**状态，不是按对端区分（v1 设计定位是两机配对场景）；换第三台设备同步时，已标记 present 的内容不会重发。
- iOS 端没有真实文件系统路径，`PUT_ACK.path` 固定为空字符串；内容以 `PHAsset.localIdentifier` 记录在 `content.media_id`。
- 传输只在 App 前台进行；后台只保留约 20 秒的优雅收尾窗口（`beginBackgroundTask`）。
- 接收端同一时刻只接受一个连接，多余连接会被直接关闭（协议未定义拒绝帧）。
- 认证失败锁定窗口（5 次 / 60 秒）只存在内存，App 重启后清零。
