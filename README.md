# GalleryCAT

两台手机之间的照片同步工具，**按内容去重、可断点续传**。

- `android/`：Kotlin 原生 App，一个包同时承担「仓库端（接收）」和「发送端」
- `ios/`：SwiftUI 原生 App，双向能力与 Android 一致
- `docs/PROTOCOL.md`：两端共享的协议契约（唯一事实源）
- `docs/VECTORS.md`：跨端对齐的测试向量

## 它解决什么问题

iOS / Vivo 空间紧张、RedMi 有空间，而且**过去已经传过一部分，现在不知道传过哪些**。

本工具不依赖文件名、日期或记忆来判断重复，而是：

1. 每台设备把自己手上的全部媒体算一遍内容指纹，建成本地索引；
2. 发送前先问接收端「这些指纹你有吗」，只传没有的；
3. 接收端按指纹落盘，**同一指纹永远只存一份**。

因此「哪些传过」由接收端的真实内容决定，而不是任何人的记忆。

## 为什么不直接用单个 CRC32

30,000 个文件下，两个不同内容的单 CRC32 碰撞概率约 **19%**（生日界），一旦误判就是一张照片被永久跳过、事后无法追溯。

所以内容指纹取 **16 字节**：

```
crc32 (IEEE 802.3) | crc32c (Castagnoli) | size (u64)
```

两路独立多项式 + 文件长度，碰撞概率降到 3×10⁻¹¹ 量级，而计算仍是查表/硬件指令级，比 SHA-256 更快。细节见 `docs/PROTOCOL.md` §1.1。

## 断点续传怎么保证

- 接收端直接写 MediaStore 的 pending 条目，续传偏移取自**文件实际长度**，不信任内存里的计数；
- 每个文件是一个事务：写完 → 校验指纹 → 转正 → 写索引；
- 发送端不保存「已发送」状态，每次都靠对端 `QUERY` 回答决定发什么，因此任何中断后重跑都只会补缺，天然幂等。

## 快速开始

### Android

```bash
cd android
# 需要 JDK 17 + Android SDK 34
./gradlew :app:assembleDebug
# 产物：app/build/outputs/apk/debug/app-debug.apk
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

首次打开授予「照片/视频读取」权限。两台设备需连同一 Wi-Fi（或一台开热点）。

### iOS

```bash
cd ios
open GalleryCAT.xcodeproj     # 已生成好，可直接打开
# 若工程文件损坏或你想重新生成（二选一）：
python ../tools/gen_xcodeproj.py
# 或者用 XcodeGen：
brew install xcodegen && xcodegen generate
```

在 Xcode 里选择你的开发者 Team 后运行到真机。若使用免费 Apple ID，签名 7 天到期需重签。

> **没有 Mac？** 推送到 GitHub 后由 Actions 的 macOS 运行器自动编译出未签名 IPA，
> 再在 Windows 上用 Sideloadly 签名安装。见 [docs/INSTALL-IOS-WINDOWS.md](docs/INSTALL-IOS-WINDOWS.md)。

> `GalleryCAT.xcodeproj/project.pbxproj` 由 `tools/gen_xcodeproj.py` 生成（含结构自检），
> `project.yml` 是 XcodeGen 的等价兜底。iOS 代码未在 macOS 上编译验证过，首次构建可能需要修个别类型错误。

## 使用流程

1. **RedMi 端**（仓库端）：打开 App 即自动作为仓库端上线，记下 6 位配对码。
   > ⚠️ **必须先完成基线索引**。索引为空时，接收端会把本机已有的照片误判为「没有」，从而重复接收 —— 这正是要去掉的情况。App 会硬性拦截，不是提醒。
2. **iOS / Vivo 端**：打开 App，等「附近设备」出现 RedMi，点它，输入配对码，开始同步。
3. 首次同步前，建议在两端各点一次 **「建立 / 更新基线索引」**：
   - 这是唯一一次「贵」的操作（把本机全部照片算一遍指纹），可中断、可续跑；
   - 完成之后每次同步都只算新增/变化的文件，老照片秒过。
4. 传输过程中锁屏、切后台、断网都可以，重新连上会从断点继续。

> 照片在设备之间**只向下游流动**：接收端收下的内容不会再被当成「待发送」推给别人。
> 所以 RedMi 是终点而不是中转站；三台设备时，iOS 与 Vivo 各自直接对 RedMi 同步。

## 目录结构

```
android/app/src/main/java/com/gallerycat/
  core/          纯 JVM 协议实现（可单元测试，无 Android 依赖）
    Proto.kt       帧常量、字节读写、内容指纹
    Crypto.kt      PBKDF2 / HKDF / AES-GCM / CRC32+CRC32C
    FrameSession.kt 帧收发与加解密
    Handshake.kt   PIN 认证与密钥派生
    Server.kt      接收端
    SyncEngine.kt  发送端 + 重连
  data/          SQLite 索引、MediaStore 读写、基线扫描
  net/           mDNS 发现
  service/       前台服务（保活仓库端）
  ui/            Compose/View 界面
ios/GalleryCAT/
  Core/          协议、加密、PhotoKit、SQLite
  Net/           发现、会话、接收、发送
  UI/            SwiftUI 界面
```

## 已验证

**单元 / 回环测试**：`cd android && ./gradlew :app:testDebugUnitTest`（14 个用例）

- CRC32 / CRC32C 标准向量
- 内容指纹编解码与大端布局
- PBKDF2 / HKDF / 首帧 AES-GCM 与独立实现（Python / JCE）逐字节一致
- 端到端回环：同内容不同文件名只落一份、二次同步零重传
- 预置 200000 字节半成品后，接收端从 200000 处续传
- 错误配对码被拒绝

**真机测试（RedMi + Vivo，详见 [docs/TEST-REPORT.md](docs/TEST-REPORT.md)）**

| 场景 | 结果 |
|---|---|
| Vivo → RedMi 首次同步（3 张，2 张已存在） | 新增 1、跳过 2 |
| 重复同步（幂等） | 新增 0、跳过 3 |
| 120 MB 文件中途双端杀进程 | 从 58,720,256 字节续传，SHA-256 一致 |
| 300 MB 传输中「停止」 | 4 秒内真正断开；已收 72,089,600 字节保留，再同步从该处续传并完成，SHA-256 一致 |
| 错误配对码 | 拒绝，不落盘 |
| 反向 RedMi → Vivo | 新增 1、跳过 2 |
| 传输后新增照片再同步 | 只传新增 |
| 同一 Wi-Fi 下 mDNS 自动发现 | 只打开 App 即互相发现（`192.168.50.177` / `192.168.50.101`），无需手动开关 |
| 全部文件 SHA-256 对比 | 4/4 一致 |

## 已知限制

- 传输需要两个 App 都在前台；iOS 无法长期后台跑网络传输（断点续传可弥补）。
- iPhone 若开了「优化 iPhone 存储空间」，需先从 iCloud 拉原图，速度受宽带限制。
- v1 只做「一个连接、一个方向」，双向互传 = 两次单向会话。
- 未做近似重复（转格式/压缩后的同一张图）识别，只做字节级去重。
- 设备名会出现在 RedMi 的目录名里，改名后目录名不会跟着变。
- 收到的照片不会再被转发（不做多跳中继），这是为了避免设备间来回弹照片。
- iOS 端代码未经真机编译验证；`.part` 写相册已改为先硬链接成带正确扩展名的临时文件（见 `ios/README.md`）。
- **基线索引约 13 项/秒**（7000 张约 9 分钟，3 万张约 40 分钟），已启用 WAL，批量事务待优化。
- 两台设备必须**同一网段**才能互相发现；跨网段/AP 隔离时只能看到"正在搜索…"。
- 动态照片：**iOS→iOS 会重建成真正的 Live Photo**（协议 v1.1 配对字段）；
  iOS→安卓、安卓→iOS 会退化为「照片 + 独立视频/静图」，不丢数据但对方相册不认成动态照片。
  安卓单文件动态照片（Motion Photo）因为字节不变，安卓之间原样保留。详见 [docs/MEDIA-COVERAGE.md](docs/MEDIA-COVERAGE.md)。

## 路线图

- [ ] 近似重复检测（感知哈希，只出报告不自动删）
- [ ] 后台自动增量同步（Android WorkManager / iOS BGTask）
- [ ] 传输限速与仅 Wi-Fi 开关
