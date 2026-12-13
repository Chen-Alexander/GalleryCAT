# 真机测试报告（Android ⇄ Android）

测试时间：2026-12-13 15:0x – 15:4x
设备：RedMi `24069RA21C`（Android 16 / API 36，5779 张现有照片）、Vivo `V2272A`（Android 13 / API 33，3626 张现有照片）
构建：debug APK（含仅 Debug 生效的 adb 测试通道）

## 0. 测试方法

两台手机**不在同一网段**（RedMi `192.168.50.177/24`，Vivo `192.168.1.10/24`），mDNS 互不可见。为验证协议本身，用 adb 隧道打通链路：

```
Vivo 设备 127.0.0.1:47323 --adb reverse--> 宿主机 47323 --adb forward--> RedMi 47321
```

项目里新增了仅 `BuildConfig.DEBUG` 生效的 `DebugReceiver`，可经 `adb shell am broadcast` 触发建索引 / 开接收 / 同步 / 注入测试图。测试图由 `app/src/debug/assets/testimg/*.jpg` 提供，**两台设备生成的文件字节完全相同**，用来验证跨设备去重。

## 1. 结果总览

| # | 场景 | 预期 | 实际 | 结论 |
|---|---|---|---|---|
| 1 | Vivo → RedMi 首次同步（3 张测试图，其中 2 张 RedMi 已有） | 新增 1、跳过 2 | 新增 1、跳过 2 | ✅ |
| 2 | 同一批再同步一次（幂等） | 新增 0、跳过 3 | 新增 0、跳过 3，仓库仍 1 个文件 | ✅ |
| 3 | 120 MB 大文件中途双端杀进程后续传 | 从断点继续且内容不坏 | 从 **58,720,256** 字节（46%）继续，SHA-256 与源文件一致 | ✅ |
| 4 | 错误配对码 | 拒绝，不落盘 | `AUTH_FAIL{2}`，仓库文件数不变 | ✅ |
| 5 | 反向 RedMi → Vivo | 新增 1、跳过 2 | 新增 1（redmi_c.jpg）、跳过 2 | ✅ |
| 6 | 传输后新增一张照片再同步（"源源不断"） | 只传新增 | 新增 1、跳过 4 | ✅ |
| 7 | 索引存在但文件被删 | 应重新传 | 删除后重新同步，重新落盘 | ✅ |
| 8 | 全部已传文件 SHA-256 对比 | 逐字节一致 | 4/4 一致 | ✅ |

## 2. 发现的问题

### P1 · 基线索引太慢（13 项/秒）

- RedMi：6921 项 / 约 9 分钟；Vivo：7986 项 / 约 9 分钟。
- 按此速率，3 万张照片要 **40 分钟**，远超预期。
- 根因：每条记录一次独立事务（rollback journal，每次 fsync），三线程在 SQLite 上串行排队。
- 已改：`DbHelper` 启用 **WAL**（`setWriteAheadLoggingEnabled(true)`），已重新编译并跑通冒烟同步。
- 待办：把索引写入按批事务提交（每 50–100 条一个事务），预计还能再快 5–10 倍。

### P1 · 跨网段时"完全发现不到"，且没有任何诊断

- 两台手机都显示"正在搜索…"，用户无从判断是权限、防火墙还是网段问题。
- 真实场景很常见：路由器 2.4G/5G 分属不同网段、AP 隔离、访客网络。
- 已改（仅 iOS）：提示语明确要求"同一网段"，并说明双频/AP 隔离。Android 端仍只写"同一 Wi-Fi"，待补。

### P2 · 部分厂商会阻止后台拉起进程

- Vivo（OriginOS）上，即使在前台服务运行中，`am broadcast` 也无法拉起被杀掉的进程；必须先手动打开一次 App。
- 这意味着：如果接收端在 Vivo 上，被系统清理后无法自愈，需要用户回前台。
- 缓解：仓库端已用前台服务 + 常驻通知；建议在 Vivo 上把 App 加入"自启动/后台白名单"。

### P3 · UI 细节

- 空闲时"停止同步"按钮仍可点击。
- 无任务时进度条残留一个指示点。

### P3 · 排查手段缺失（已修）

- 原实现只把日志写进 UI，`logcat` 里什么都没有，真机排障几乎不可能。
- 已改：`AppState.log()` 同时输出 `Log.i("GalleryCat", ...)`。

## 3. 对 iOS 端的对应修改

测试过程中确认的协议行为（去重、续传、幂等、反向）与 iOS 实现一致，但测试暴露了**同类设计风险**，据此修了 iOS 三处：

1. **基线完成条件会死锁**（严重）
   原条件：`totalFiles == indexedFiles`。只要有一个 iCloud 原图下载失败，或新照片持续到达，这个等式可能永远不成立 → **接收模式被永久锁死**。
   已改为：`hasCompletedScan() && unindexedCount() == 0`（失败条目已离开 pending 队列，不再阻塞）。

2. **`.part` 文件写相册可能被 Photos 拒绝**
   接收端手里是 `<id>.part`（无扩展名）。改为先硬链接成 `import_<uuid>.<ext>`（跨卷退化为复制），再 `addResource`，完成后删除。

3. **同网段提示**
   原提示只写"同一个 Wi-Fi"，改为明确"同一网段"，并说明 2.4G/5G 分网段与 AP 隔离。

另：iOS 的索引流水线是**串行**的（每批 6 条、单线程），叠加 iCloud 下载，性能风险比 Android 更大。未改动，列入后续优化。

## 4. 复现命令

```bash
# 建索引
adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd baseline
# 注入与另一台字节相同的测试图
adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd inject_asset --es name a
# 只发测试图
adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd testonly --ez on true
# 指定对端同步
adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd sync \
    --es host 127.0.0.1 --ei port 47323 --es pin 565798
# 状态
adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd status
```

Release 构建中该通道不生效（`BuildConfig.DEBUG` 判断）。

## 5. 同网段复测（mDNS 自动发现）

把两台设备接到同一个 Wi-Fi 后复测：

| 项 | 结果 |
|---|---|
| 网络 | RedMi `192.168.50.177/24`、Vivo `192.168.50.101/24`，互 ping 通 |
| 广播 | RedMi 日志 `已广播: gcat-bdecf5` |
| 发现 | Vivo 设备列表出现 `24069RA21C 192.168.50.177:47321`（真实 IP，非隧道） |
| 同步 | 通过发现的设备发起：RedMi 收到 1 个文件 |
| 二次同步 | 0 新增，仓库仍 1 个文件 |

说明：`NsdManager` 的 `resolveService` 在部分机型上会串行受限，实现里已用队列串行化；本次一次解析成功。

**本轮新发现的 UI 缺陷（已修）**：配对码在 Vivo（1080px 宽）上因 `letterSpacing=0.25` + 34sp 换行成两行，看起来像 7 位数。已改为 `maxLines=1` + `autoSizeTextType=uniform`（20–34sp），复测单行显示。

### 5.1 用户反馈：只打开 App 时互相发现不到（P1，已修）

**现象**：两台手机都打开 GalleryCAT、都完成基线索引，但"附近设备"一直是空的。

**根因**：应用只在「接收模式」开启时才启动 TCP 服务并广播 mDNS。两边都只打开 App 时，谁都没有广播，自然互相发现不到。这是设计缺陷，不是操作问题。

**修复**：
1. 基线完成后，**打开应用即自动作为仓库端上线**（`onResume` 自动启动前台服务 + 广播），无需手动开关。
2. 浏览期间持有 `WifiManager.MulticastLock`——部分 ROM 会过滤组播包，这是 mDNS 发现不到的另一个常见原因。
3. 开关保留为「本次会话临时关闭」；用户主动关掉后本次进程内不再自动打开。

**修复过程中顺带修掉的 bug**：程序化同步开关状态会触发 `OnCheckedChangeListener`，把"上次是否开启"的持久化偏好误写成 false，导致自动上线在下次启动时失效。因为该偏好本身带来了不必要的状态耦合，最终直接移除，改为"基线完成即在线"。

**复测**：杀掉两端进程 → 只打开两个 App → 不做任何操作 → 20 秒内两端端口均在监听，RedMi 看到 `V2272A 192.168.50.101:47321`，Vivo 界面显示 `24069RA21C 192.168.50.177:47321`；随后一次同步正常完成（接收 + 入库）。

**观察（已澄清）**：Vivo 上 `logcat -s GalleryCat` 读不到应用日志，但 `adb shell logcat -d --pid=<pid>` 可以正常抓到。这是 Vivo 的日志路由方式不同，不是应用问题；排查时按 pid 抓即可。

## 6. 用户反馈：无法停止同步（P0，已修）

**现象**：在 Vivo 上点「停止同步」多次，传输仍在继续。

**根因**：`cancelSync()` 只做了两件事——给协程发 `cancel()`、把 UI 状态清空。但传输是**阻塞式 socket I/O**，协程取消打断不了阻塞中的 `read/write`；传输线程继续跑，又通过 `listener.onProgress` 把进度写回 UI，所以看起来像完全没反应。

**修复**：
1. `SyncClient` 持有当前 socket，新增 `abort()`：置位 `aborted` 并**关闭连接**，让阻塞 I/O 立刻抛异常退出。
2. 重连逻辑识别"用户取消"，不再按网络错误重试（否则关掉连接后它自己又连回去）。
3. `SyncEngine` 在每个数据块写入前检查 `cancelled`，抛 `SyncCancelledException`，与网络失败区分开。
4. 接收端同样支持停止：`GcatServer.abortActiveSession()` 关闭当前连接（此前接收端的「停止」按钮完全无效）。
5. 取消后 UI 显示「正在停止… → 已停止」，不再被进度回调覆盖。

**顺带修的健壮性缺陷**：接收端 journal 指向的半成品 pending 条目被外部清理后，`PUT_RESUME` 会抛 `FileNotFoundException` 并断开连接，且永远卡住。现在检测到条目失效会丢弃旧 journal、重新开始。

**真机复测（300MB 文件，RedMi → Vivo）**：

| 步骤 | 结果 |
|---|---|
| 传输中执行停止 | 发送端 4 秒内打印「同步已停止」；接收端 `连接被对端关闭（已读 198517/262172）` |
| 停止时已收数据 | 保留为 72,089,600 字节的半成品，未提交 |
| 再次同步 | 接收端「从 72089600 继续」→ 完成入库 |
| 最终文件 SHA-256 | 与源文件一致 |

## 7. 未覆盖

- mDNS 自动发现（两台设备不同网段，无法验证；需要同一 Wi-Fi 才能测）。
- Vivo 作为接收端时被系统清理后的自愈。
- iOS 端任何真机行为（无 Mac）。
- 30,000 张量级的完整基线耗时（按当前速率外推为 40 分钟）。
