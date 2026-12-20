// Sender.swift
// 职责：INITIATOR 侧逻辑 —— 本地媒体索引/指纹流水线（Staging + IndexPipeline）
//        与逐文件上传状态机（Sender：QUERY → PUT_BEGIN → DATA → PUT_END → PUT_ACK）。
//        索引与上传在不同队列并行，发送状态全部持久化到 outgoing 表。

import Foundation

// MARK: - 发送进度

struct SyncProgress {
    let peerName: String
    let phase: String
    let doneFiles: Int
    let totalFiles: Int
    let doneBytes: Int64
    let totalBytes: Int64
    let currentFilename: String?
    let currentBytesSent: Int64
    let currentBytesTotal: Int64
}

// MARK: - 暂存目录

/// 原图下载到 Caches/GalleryCAT/Staging/<sha256(assetId)>.bin。
/// 命名只用于本地暂存，不参与去重；删除后可按 assetId 重新下载。
final class Staging {
    let root: URL
    private let lock = NSLock()
    private var protectedPaths: Set<String> = []

    init() throws {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        root = caches.appendingPathComponent(Proto.stagingDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: nil)
    }

    func url(forAssetId assetId: String) -> URL {
        let name = CryptoBox.sha256Hex(assetId)
        return root.appendingPathComponent(name + ".bin")
    }

    func protect(_ url: URL) {
        lock.lock()
        protectedPaths.insert(url.path)
        lock.unlock()
    }

    func unprotect(_ url: URL) {
        lock.lock()
        protectedPaths.remove(url.path)
        lock.unlock()
    }

    /// 超过预算时按修改时间从旧到新删除（跳过正在上传的文件）。
    func prune(maxBytes: Int64) {
        let fileManager = FileManager.default
        guard let urls = try? fileManager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        lock.lock()
        let protectedNow = protectedPaths
        lock.unlock()

        var entries: [(url: URL, size: Int64, date: Date)] = []
        var total: Int64 = 0
        for url in urls {
            guard url.pathExtension == "bin" else { continue }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.contentModificationDate ?? Date.distantPast
            total += size
            entries.append((url, size, date))
        }
        if total <= maxBytes { return }

        entries.sort { $0.date < $1.date }
        for entry in entries {
            if total <= maxBytes { break }
            if protectedNow.contains(entry.url.path) { continue }
            // 5 分钟内新写入的文件不删，避免和正在开始的发送竞争。
            if Date().timeIntervalSince(entry.date) < 300 { continue }
            if (try? fileManager.removeItem(at: entry.url)) != nil {
                total -= entry.size
            }
        }
    }
}

// MARK: - 索引 / 指纹流水线

/// 并发 worker 各自写一个槽位、由串行队列读取的线程安全结果盒。
private final class IndexResultBox<T> {
    private let lock = NSLock()
    private var items: [T?]

    init(count: Int) {
        items = Array(repeating: nil, count: count)
    }

    func set(_ index: Int, _ value: T?) {
        lock.lock()
        items[index] = value
        lock.unlock()
    }

    func get(_ index: Int) -> T? {
        lock.lock()
        defer { lock.unlock() }
        return items[index]
    }
}

final class IndexPipeline {
    struct Progress {
        let totalAssets: Int
        let indexedAssets: Int
        let pendingAssets: Int
        let currentName: String?
        let downloading: Bool
        let downloadProgress: Double
    }

    var onProgress: ((Progress) -> Void)?
    var onLog: ((String) -> Void)?
    var onICloudProgress: ((String, Double) -> Void)?
    /// 基线索引首次完成（扫描完成且所有资产都有指纹）时回调一次。
    var onBaselineCompleted: ((TimeInterval) -> Void)?

    private let store: Store
    private let library: Library
    private let staging: Staging
    private let queue = DispatchQueue(label: "com.gallerycat.pipeline", qos: .userInitiated)
    private let lock = NSLock()
    private let progressLock = NSLock()
    /// 保护 worker 线程提交结果时会改动的共享状态（attemptCounts / bytesSincePrune / 日志计数）
    private let commitLock = NSLock()

    private var running = false
    private var loopActive = false
    private var needsScan = true
    private var scanCount = 0
    private var baselineReported = false
    private var attemptCounts: [String: Int] = [:]
    private var lastDownloadReport = Date.distantPast
    private let stagingBudget: Int64 = 4 * 1024 * 1024 * 1024
    private var bytesSincePrune: Int64 = 0
    private var didInitialPrune = false
    // 仅用于日志诊断：本机阶段每 200 项汇总一次成功/仅云端数量
    private var localOkSinceLog = 0
    private var localCloudSinceLog = 0
    private var cloudPhaseAnnounced = false

    init(store: Store, library: Library, staging: Staging) {
        self.store = store
        self.library = library
        self.staging = staging
    }

    // MARK: 控制

    func start() {
        lock.lock()
        running = true
        let shouldSpawn = !loopActive
        if shouldSpawn {
            loopActive = true
        }
        lock.unlock()
        if shouldSpawn {
            queue.async {
                self.runLoop()
            }
        }
    }

    func stop() {
        lock.lock()
        running = false
        lock.unlock()
    }

    func requestRescan() {
        lock.lock()
        needsScan = true
        running = true
        let shouldSpawn = !loopActive
        if shouldSpawn {
            loopActive = true
        }
        lock.unlock()
        if shouldSpawn {
            queue.async {
                self.runLoop()
            }
        }
    }

    func isActive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    func hasPendingWork() -> Bool {
        // 首次扫描尚未完成时，发送端必须等一等，否则会在空库上误判"同步完成"。
        if !hasCompletedScan() { return true }
        return ((try? store.unindexedCount()) ?? 0) > 0
    }

    func hasCompletedScan() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return scanCount > 0
    }

    // MARK: 主循环

    private var isRunningFlag: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    private func consumeScanRequest() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if needsScan {
            needsScan = false
            return true
        }
        return false
    }

    private func runLoop() {
        while true {
            lock.lock()
            let keepRunning = running
            if !keepRunning {
                loopActive = false
                lock.unlock()
                break
            }
            lock.unlock()

            var didWork = false
            if !didInitialPrune {
                didInitialPrune = true
                staging.prune(maxBytes: stagingBudget)
                try? store.retryFailedIndexing()
            }
            if consumeScanRequest() {
                do {
                    try scanLibrary()
                    didWork = true
                } catch {
                    onLog?("刷新媒体列表失败：\(error)")
                }
            }
            if isRunningFlag {
                do {
                    if try processBatch() {
                        didWork = true
                    }
                } catch {
                    onLog?("索引流水线异常：\(error)")
                }
            }
            checkBaselineCompletion()
            if !didWork {
                Thread.sleep(forTimeInterval: 1.2)
            }
        }
        publishProgress(currentName: nil, downloading: false, fraction: 0)
    }

    /// 基线索引完成 = 本进程完成过一次全库扫描，且**待索引队列已清空**。
    /// 注意不能用 `totalFiles == indexedFiles`：iCloud 下载失败的条目会永久留在库里，
    /// 且新照片持续到达时 total 会一直增长，那个条件可能永远不成立，导致接收模式被永久锁死。
    private func checkBaselineCompletion() {
        guard !baselineReported, hasCompletedScan() else { return }
        let pending = (try? store.unindexedCount()) ?? 1
        guard pending == 0 else { return }
        baselineReported = true
        let indexed = (try? store.stats())?.indexedFiles ?? 0
        onLog?("基线索引完成（已索引 \(indexed) 项，待索引 0）")
        onBaselineCompleted?(Date().timeIntervalSince1970)
    }

    private func scanLibrary() throws {
        let status = library.authorizationStatus()
        guard status == .authorized || status == .limited else {
            throw LibraryError.permissionDenied
        }
        let assets = library.fetchAllMetadata()
        var seeds: [AssetSeed] = []
        seeds.reserveCapacity(assets.count)
        var pairedVideoSeeds = 0
        for asset in assets {
            // Live Photo 会产出两条：主图（role=1）与配对视频（role=2，合成主键）。
            if Library.decodeAssetKey(asset.assetId).isPairedVideo {
                pairedVideoSeeds += 1
            }
            seeds.append(AssetSeed(assetId: asset.assetId, size: asset.size, mtime: asset.mtimeSeconds))
        }
        try store.upsertAssets(seeds)
        lock.lock()
        scanCount += 1
        lock.unlock()
        onLog?("媒体列表已刷新：共 \(seeds.count) 项" + (pairedVideoSeeds > 0 ? "（含 \(pairedVideoSeeds) 个 Live Photo 配对视频）" : ""))
        publishProgress(currentName: nil, downloading: false, fraction: 0)
    }

    private enum IndexOutcome {
        case ok(filename: String, metadata: AssetMetadata?, stagedURL: URL, contentId: ContentId)
        case stageFailed(filename: String, message: String)
        case hashFailed(filename: String, message: String)
        /// 仅存在于 iCloud（由 PHAssetResource 本地可用标记直接判定，无需尝试读取）
        case needsCloud
    }

    private func processBatch() throws -> Bool {
        // 本机优先：先把本机已有的原图（不联网）索引完并交给发送端；
        // 只有本地待处理队列清空后，才回头下载仅存在于 iCloud 的原图。
        let localRecords = try store.localPendingRecords(limit: 8)
        if !localRecords.isEmpty {
            try processRecords(localRecords, allowNetwork: false)
            return true
        }
        let cloudRecords = try store.cloudPendingRecords(limit: 64)
        if cloudRecords.isEmpty { return false }
        if !cloudPhaseAnnounced {
            cloudPhaseAnnounced = true
            onLog?("本机可读的照片已处理完毕，开始处理仅存于 iCloud 的原图")
        }
        try processRecords(cloudRecords, allowNetwork: true)
        return true
    }

    private func processRecords(_ records: [OutgoingRecord], allowNetwork: Bool) throws {
        // 并发处理 + 每张完成立即提交：
        // 旧实现等整批 group.wait 后才统一写 DB——同批里只要有一张慢视频（iCloud 下到 99% 卡住），
        // 其余已完成的结果也不落库、不显示，界面“已索引”就长时间不动。
        // 现在每张在自己的线程里算完指纹就立即提交（commitLock 串行化共享状态与 DB 写入）。
        // 流式调度：用信号量把并发限制住；谁先完成谁先提交，并立刻补位处理下一条，
        // 不再出现"等最慢的一张才能开始下一批"。
        let maxInFlight = allowNetwork ? 16 : 8
        let gate = DispatchSemaphore(value: maxInFlight)
        let group = DispatchGroup()
        let workerQoS: DispatchQoS.QoSClass = allowNetwork ? .utility : .userInitiated
        for record in records {
            gate.wait()
            group.enter()
            DispatchQueue.global(qos: workerQoS).async {
                defer {
                    gate.signal()
                    group.leave()
                }
                let metadata = self.library.metadata(forAssetId: record.assetId)
                let filename = metadata?.filename ?? record.assetId
                // 本地阶段：先看 PhotoKit 的本地可用标记，明确是“仅云端”的直接跳过，
                // 不去碰网络、也不等待超时。
                if !allowNetwork, Library.isLocallyAvailable(assetId: record.assetId) == false {
                    self.commitOutcome(.needsCloud, record: record, allowNetwork: allowNetwork)
                    return
                }
                let stagedURL = self.staging.url(forAssetId: record.assetId)
                do {
                    _ = try self.library.stage(assetId: record.assetId, to: stagedURL, onProgress: { [weak self] fraction in
                        self?.reportDownload(filename: filename, fraction: fraction)
                    }, allowNetwork: allowNetwork, timeout: allowNetwork ? 1800 : 15)
                } catch {
                    self.commitOutcome(.stageFailed(filename: filename, message: "\(error)"), record: record, allowNetwork: allowNetwork)
                    return
                }
                do {
                    let contentId = try ContentFingerprint.computeFile(at: stagedURL)
                    self.commitOutcome(.ok(filename: filename, metadata: metadata, stagedURL: stagedURL, contentId: contentId), record: record, allowNetwork: allowNetwork)
                } catch {
                    self.commitOutcome(.hashFailed(filename: filename, message: "\(error)"), record: record, allowNetwork: allowNetwork)
                }
            }
        }
        group.wait()
    }

    /// 一张媒体处理完后立即落库并汇报进度（可能来自任意 worker 线程，用 commitLock 串行化）。
    private func commitOutcome(_ outcome: IndexOutcome, record: OutgoingRecord, allowNetwork: Bool) {
        commitLock.lock()
        defer { commitLock.unlock() }
        switch outcome {
        case .needsCloud:
            localCloudSinceLog += 1
            try? store.markNeedsCloud(assetId: record.assetId)
        case .stageFailed(let filename, let message):
            if !allowNetwork {
                // 纯本地读取失败 = 该资源只在 iCloud（或暂时读不到）：先打标记，
                // 等本机已有的全部处理完，再在联网阶段重新处理。
                localCloudSinceLog += 1
                try? store.markNeedsCloud(assetId: record.assetId)
            } else {
                let attempts = (attemptCounts[record.assetId] ?? 0) + 1
                attemptCounts[record.assetId] = attempts
                onLog?("读取原图失败（\(filename)）：\(message)")
                if attempts >= 3 {
                    attemptCounts.removeValue(forKey: record.assetId)
                    try? store.setState(assetId: record.assetId, state: .failed, failCount: attempts)
                }
            }
        case .hashFailed(let filename, let message):
            let attempts = (attemptCounts[record.assetId] ?? 0) + 1
            attemptCounts[record.assetId] = attempts
            onLog?("计算指纹失败（\(filename)）：\(message)")
            if attempts >= 3 {
                attemptCounts.removeValue(forKey: record.assetId)
                try? store.setState(assetId: record.assetId, state: .failed, failCount: attempts)
            }
        case .ok(let filename, let metadata, let stagedURL, let contentId):
            attemptCounts.removeValue(forKey: record.assetId)
            let actualSize = contentId.sizeInt64 ?? record.size
            do {
                try store.setContentId(assetId: record.assetId, contentId: contentId, stagedPath: stagedURL.path, state: .hashed)
                try store.updateOutgoingSize(assetId: record.assetId, size: actualSize)
                // content 表的 media_id 必须是真实 PHAsset 的 localIdentifier：
                // 配对视频用的是合成主键（<id>#pairedVideo），不能直接落库，否则 QUERY 的
                // “本机是否仍持有”检查永远找不到这个资产，会把内容索引误删、导致重复接收。
                let assetKey = Library.decodeAssetKey(record.assetId)
                try store.insertContent(
                    id: contentId,
                    size: actualSize,
                    mediaId: assetKey.localIdentifier,
                    path: nil,
                    captured: metadata?.capturedMs ?? 0,
                    origin: "local"
                )
                bytesSincePrune += actualSize
                if bytesSincePrune >= 512 * 1024 * 1024 {
                    bytesSincePrune = 0
                    staging.prune(maxBytes: stagingBudget)
                }
                publishProgress(currentName: filename, downloading: false, fraction: 1)
                if !allowNetwork { localOkSinceLog += 1 }
            } catch {
                onLog?("写入索引失败（\(filename)）：\(error)")
            }
        }
        if !allowNetwork, localOkSinceLog + localCloudSinceLog >= 200 {
            onLog?("本机照片索引进度：最近 \(localOkSinceLog + localCloudSinceLog) 项中成功 \(localOkSinceLog) 张，仅存于 iCloud \(localCloudSinceLog) 张")
            localOkSinceLog = 0
            localCloudSinceLog = 0
        }
    }

    private func publishProgress(currentName: String?, downloading: Bool, fraction: Double) {
        guard let stats = try? store.stats() else { return }
        let progress = Progress(
            totalAssets: stats.totalFiles,
            indexedAssets: stats.indexedFiles,
            pendingAssets: stats.pendingFiles,
            currentName: currentName,
            downloading: downloading,
            downloadProgress: fraction
        )
        onProgress?(progress)
    }

    private func reportDownload(filename: String, fraction: Double) {
        progressLock.lock()
        let now = Date()
        if now.timeIntervalSince(lastDownloadReport) < 0.2 {
            progressLock.unlock()
            return
        }
        lastDownloadReport = now
        progressLock.unlock()
        onICloudProgress?(filename, fraction)
    }
}

// MARK: - 上传器

final class Sender {
    enum Outcome {
        case completed
        case pausedNoSpace
        case authFailed
        case permissionDenied
        case unsupportedVersion
        case disconnected(String)
        case failed(String)
        case cancelled
    }

    var onProgress: ((SyncProgress) -> Void)?
    var onOutcome: ((Outcome) -> Void)?
    var onLog: ((String) -> Void)?

    private enum Phase: Equatable {
        case idle
        case querying
        case awaitingResume
        case streaming
        case awaitingAck
        case finishing
        case done
    }

    private final class UploadContext {
        let record: OutgoingRecord
        let contentId: ContentId
        let stagedURL: URL
        let filename: String
        let mimeType: String
        let capturedMs: Int64
        let declaredSize: Int64
        var handle: FileHandle?
        var nextOffset: Int64 = 0
        var inflight = 0
        var endSent = false

        init(
            record: OutgoingRecord,
            contentId: ContentId,
            stagedURL: URL,
            filename: String,
            mimeType: String,
            capturedMs: Int64,
            declaredSize: Int64
        ) {
            self.record = record
            self.contentId = contentId
            self.stagedURL = stagedURL
            self.filename = filename
            self.mimeType = mimeType
            self.capturedMs = capturedMs
            self.declaredSize = declaredSize
        }
    }

    private let store: Store
    private let library: Library
    private let staging: Staging
    private let pipeline: IndexPipeline
    private let localName: String
    private let queue = DispatchQueue(label: "com.gallerycat.sender")

    private weak var session: Session?
    private var peerName = ""
    private var running = false
    private var phase: Phase = .idle
    private var pendingQuery: [OutgoingRecord] = []
    private var current: UploadContext?
    private var statsTimer: DispatchSourceTimer?
    private var watchdog: DispatchWorkItem?
    private var emptyPolls = 0
    // 发送预取：后台并行暂存接下来的待发送原图，和当前上传/校验重叠，避免串行等 iCloud。
    // 并发窗口是自适应的（AIMD）：按实测吞吐增减，失败/退避时收缩；
    // 低电量/热节流时限制上限；字节预算按当前可用存储动态计算。
    private var prefetching: Set<String> = []
    private var prefetched: Set<String> = []
    private var prefetchSizes: [String: Int64] = [:]
    private var prefetchWindow = 12
    private let prefetchWindowMin = 4
    private let prefetchWindowMax = 32
    private let prefetchHardByteCap: Int64 = 2_500_000_000
    private var prefetchEpochStartNs: UInt64 = 0
    private var prefetchEpochBytes: Int64 = 0
    private var prefetchEpochFailures = 0
    private var prefetchLastSpeedMBps = 0.0

    init(store: Store, library: Library, staging: Staging, pipeline: IndexPipeline, localName: String) {
        self.store = store
        self.library = library
        self.staging = staging
        self.pipeline = pipeline
        self.localName = localName
    }

    // MARK: 生命周期

    func start(session: Session, peerName: String) {
        queue.async {
            guard !self.running else { return }
            self.session = session
            self.peerName = peerName
            self.running = true
            self.phase = .idle
            // 每次同步从较小窗口重新探测，按实测吞吐逐步调整
            self.prefetchWindow = 12
            self.prefetchEpochStartNs = 0
            self.prefetchEpochBytes = 0
            self.prefetchEpochFailures = 0
            self.prefetchLastSpeedMBps = 0
            do {
                try self.store.resetFailedAndInterrupted()
            } catch {
                self.onLog?("重置发送状态失败：\(error)")
            }
            self.startStatsTimer()
            self.onLog?("开始同步到 \(peerName)")
            self.pumpQuery()
        }
    }

    func stop() {
        queue.async {
            self.shutdown(reason: nil)
        }
    }

    func sessionClosed() {
        queue.async {
            self.shutdown(reason: nil)
        }
    }

    private func shutdown(reason: String?) {
        if !running && phase == .done { return }
        running = false
        statsTimer?.cancel()
        statsTimer = nil
        cancelWatchdog()
        if let context = current {
            closeContext(context)
            current = nil
        }
        // 预取好的暂存文件仍留着（重连后可复用），但解除保护，由 staging.prune 按预算回收。
        for id in prefetched {
            staging.unprotect(staging.url(forAssetId: id))
        }
        prefetched.removeAll()
        prefetchSizes.removeAll()
        phase = .done
        if let reason = reason {
            onLog?(reason)
        }
    }

    /// 后台预取接下来的待发送原图：
    /// 之前是串行的（下载 → 算指纹 → 发送 → 下一张），实测 iCloud 重新下载占了约 77% 时间。
    /// 现在发送当前文件的同时，最多并行暂存 N 张后续文件（校验指纹相同才标记就绪）。
    /// 当前还能用于预取的字节预算：取 min(硬上限 2.5GB, 可用空间 - 3GB 预留)。
    /// 存储紧张时自动降到 0，不再开新预取（正在发送/已就绪的文件不受影响）。
    private func availablePrefetchBytes() -> Int64 {
        let values = try? staging.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        guard let free = values?.volumeAvailableCapacityForImportantUsage else { return prefetchHardByteCap }
        let reserve: Int64 = 3_000_000_000
        let usable = free - reserve
        if usable <= 0 { return 0 }
        return min(prefetchHardByteCap, usable)
    }

    /// 低电量或热节流时限制预取上限（资源受限时优先保证正在发送的那一张）。
    private func effectivePrefetchCap() -> Int {
        let info = ProcessInfo.processInfo
        if info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical {
            return min(prefetchWindowMax, 8)
        }
        return prefetchWindowMax
    }

    /// 根据刚完成的一次预取更新 AIMD 窗口。每约 2.5 秒评估一次：
    /// - 有失败：窗口减半（退避）；
    /// - 吞吐明显下降（< 上次 90%）：加并发反而更慢 → 收缩；
    /// - 吞吐上升：+2；持平：+1（缓慢试探上限）。
    /// 只在 Sender.queue 上调用。
    private func recordPrefetchSample(bytes: Int64, failed: Bool) {
        let now = DispatchTime.now().uptimeNanoseconds
        if prefetchEpochStartNs == 0 { prefetchEpochStartNs = now }
        prefetchEpochBytes += max(0, bytes)
        if failed { prefetchEpochFailures += 1 }
        let elapsed = Double(now &- prefetchEpochStartNs) / 1_000_000_000.0
        guard elapsed >= 2.5 else { return }
        let speedMBps = Double(prefetchEpochBytes) / elapsed / 1_000_000.0
        let previous = prefetchWindow
        if prefetchEpochFailures > 0 {
            prefetchWindow = max(prefetchWindowMin, prefetchWindow / 2)
        } else if prefetchLastSpeedMBps > 0.05 && speedMBps < prefetchLastSpeedMBps * 0.9 {
            prefetchWindow = max(prefetchWindowMin, prefetchWindow - max(2, prefetchWindow / 4))
        } else if prefetchLastSpeedMBps <= 0.05 || speedMBps > prefetchLastSpeedMBps * 1.03 {
            prefetchWindow = min(prefetchWindowMax, prefetchWindow + 2)
        } else {
            prefetchWindow = min(prefetchWindowMax, prefetchWindow + 1)
        }
        if prefetchWindow != previous {
            onLog?("预取并发自适应：\(previous) → \(prefetchWindow)（近期下载 \(String(format: "%.1f", speedMBps)) MB/s，失败 \(prefetchEpochFailures)）")
        }
        prefetchLastSpeedMBps = speedMBps
        prefetchEpochStartNs = now
        prefetchEpochBytes = 0
        prefetchEpochFailures = 0
    }

    private func schedulePrefetch() {
        guard running, session != nil else { return }
        // 实际生效窗口 = min(当前自适应窗口, 资源上限)
        let effectiveWindow = min(prefetchWindow, effectivePrefetchCap())
        let free = effectiveWindow - prefetching.count - prefetched.count
        guard free > 0 else { return }
        let byteCap = availablePrefetchBytes()
        guard byteCap > 0 else { return }
        let currentId = current?.record.assetId
        var usedBytes = prefetchSizes.values.reduce(0, +)
        let rows: [OutgoingRecord]
        do {
            rows = try store.needUploadRecords(limit: max(32, prefetchWindowMax * 2))
        } catch {
            return
        }
        var started = 0
        for row in rows {
            if started >= free { break }
            let id = row.assetId
            if id == currentId || prefetched.contains(id) || prefetching.contains(id) { continue }
            guard let contentId = row.contentId else { continue }
            let rowSize = contentId.sizeInt64 ?? max(0, row.size)
            if usedBytes > 0 && usedBytes + rowSize > byteCap { break }
            let url = staging.url(forAssetId: id)
            if FileManager.default.fileExists(atPath: url.path) {
                staging.protect(url)
                prefetched.insert(id)
                prefetchSizes[id] = rowSize
                usedBytes += rowSize
                started += 1
                continue
            }
            prefetching.insert(id)
            prefetchSizes[id] = rowSize
            usedBytes += rowSize
            started += 1
            let filename = library.metadata(forAssetId: id)?.filename ?? id
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let self = self else { return }
                var failure: String? = nil
                var ready = false
                do {
                    _ = try self.library.stage(assetId: id, to: url, onProgress: nil)
                    let recomputed = try ContentFingerprint.computeFile(at: url)
                    if recomputed == contentId {
                        ready = true
                    } else {
                        try? FileManager.default.removeItem(at: url)
                        failure = "预取发现内容已变化：\(filename)"
                    }
                } catch {
                    try? FileManager.default.removeItem(at: url)
                    failure = "预取失败（稍后按原流程重试）：\(filename)：\(error)"
                }
                self.queue.async {
                    self.prefetching.remove(id)
                    if let failure = failure {
                        self.onLog?(failure)
                    }
                    self.recordPrefetchSample(bytes: ready ? rowSize : 0, failed: !ready)
                    if ready, self.running, self.current?.record.assetId != id {
                        self.prefetched.insert(id)
                        self.staging.protect(url)
                    } else {
                        self.prefetchSizes.removeValue(forKey: id)
                        if ready { try? FileManager.default.removeItem(at: url) }
                    }
                    self.schedulePrefetch()
                    // 如果发送在等这条预取，立即继续
                    if self.phase == .idle, self.current == nil { self.uploadNext() }
                }
            }
        }
    }

    // MARK: 帧入口（由 SyncEngine 转发）

    func handleFrame(type: FrameType, body: Data) {
        queue.async {
            switch type {
            case .queryResult:
                self.handleQueryResult(body: body)
            case .putResume:
                self.handlePutResume(body: body)
            case .putACK:
                self.handlePutAck(body: body)
            case .putFail:
                self.handlePutFail(body: body)
            default:
                self.onLog?("发送端忽略帧：\(type.debugName)")
            }
        }
    }

    // MARK: QUERY

    private func pumpQuery() {
        guard running, phase == .idle else { return }
        do {
            let rows = try store.queryCandidates(limit: Proto.maxQueryCount)
            if rows.isEmpty {
                if pipeline.hasPendingWork() && emptyPolls < 1800 {
                    emptyPolls += 1
                    reportProgress(phaseText: "等待索引完成…")
                    queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                        self?.pumpQuery()
                    }
                } else {
                    finishCompleted()
                }
                return
            }
            emptyPolls = 0
            let candidates = rows.filter { $0.contentId != nil }
            if candidates.isEmpty {
                finishCompleted()
                return
            }
            pendingQuery = candidates
            phase = .querying

            let writer = ByteWriter(capacity: 4 + Proto.contentIdLength * candidates.count)
            writer.u32(UInt32(candidates.count))
            for row in candidates {
                if let contentId = row.contentId {
                    writer.raw(contentId.raw)
                }
            }
            onLog?("查询对端：\(candidates.count) 项")
            reportProgress(phaseText: "查询对端已有内容…")
            session?.send(.query, body: writer.data)
        } catch {
            finish(.failed("准备 QUERY 失败：\(error)"))
        }
    }

    private func handleQueryResult(body: Data) {
        guard phase == .querying else {
            protocolFailure("收到意外的 QUERY_RESULT")
            return
        }
        do {
            var reader = ByteReader(body)
            let count = Int(try reader.u32())
            guard count == pendingQuery.count else {
                throw ProtoError.protocolViolation("QUERY_RESULT 数量 \(count) 与请求 \(pendingQuery.count) 不一致")
            }
            let bits = try reader.bytes((count + 7) / 8)
            for (index, row) in pendingQuery.enumerated() {
                let byteIndex = bits.startIndex + index / 8
                let bit = (bits[byteIndex] >> UInt8(index % 8)) & 1
                let state: OutgoingState = bit == 1 ? .present : .needUpload
                try store.setState(assetId: row.assetId, state: state)
            }
            pendingQuery = []
            phase = .idle
            schedulePrefetch()
            uploadNext()
        } catch {
            protocolFailure("QUERY_RESULT 解析失败：\(error)")
        }
    }

    // MARK: 上传

    private func uploadNext() {
        guard running, phase == .idle else { return }
        schedulePrefetch()
        do {
            guard let row = try store.nextNeedUpload() else {
                pumpQuery()
                return
            }
            // 队首正在预取：等它完成（完成回调会再次调用 uploadNext），绝不重复下载同一个文件。
            if prefetching.contains(row.assetId) { return }
            try beginUpload(row)
        } catch {
            finish(.failed("准备上传失败：\(error)"))
        }
    }

    private func beginUpload(_ row: OutgoingRecord) throws {
        guard running, current == nil else { return }
        prefetched.remove(row.assetId)
        prefetchSizes.removeValue(forKey: row.assetId)
        guard let session = session else {
            finish(.disconnected("连接已关闭"))
            return
        }
        guard let contentId = row.contentId, let declaredSize = contentId.sizeInt64 else {
            try? store.setState(assetId: row.assetId, state: .failed, failCount: row.failCount + 1)
            onLog?("内容指纹缺失或长度非法，跳过 \(row.assetId)")
            advance()
            return
        }
        guard let metadata = library.metadata(forAssetId: row.assetId) else {
            try? store.deleteOutgoing(assetId: row.assetId)
            onLog?("本地资源已不存在，移出发送队列：\(row.assetId)")
            advance()
            return
        }

        // 容器 UUID 可能在覆盖安装后变化：数据库里存的绝对 staged_path 可能属于旧容器，
        // 写进去会报 NSCocoaError 513（Operation not permitted）。始终按当前容器重新计算路径。
        let stagedURL = staging.url(forAssetId: row.assetId)
        if let path = row.stagedPath, path != stagedURL.path {
            try? store.setStagedPath(assetId: row.assetId, path: nil)
        }

        var restaged = false
        if !FileManager.default.fileExists(atPath: stagedURL.path) {
            onLog?("重新下载原图用于发送：\(metadata.filename)")
            do {
                _ = try library.stage(assetId: row.assetId, to: stagedURL, onProgress: nil)
                restaged = true
                try? store.setStagedPath(assetId: row.assetId, path: stagedURL.path)
            } catch {
                let fails = (try? store.bumpFailCount(assetId: row.assetId)) ?? (row.failCount + 1)
                try? store.setState(
                    assetId: row.assetId,
                    state: fails >= 3 ? .failed : .needUpload,
                    failCount: fails
                )
                onLog?("读取原图失败，稍后再试（\(metadata.filename)）：\(error)")
                advance()
                return
            }
        }

        let attributes = try? FileManager.default.attributesOfItem(atPath: stagedURL.path)
        let fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? declaredSize
        if restaged || fileSize != declaredSize {
            // 暂存文件是重新下载的，可能已被编辑：重算指纹，变了就重新进入查询队列。
            let recomputed = try ContentFingerprint.computeFile(at: stagedURL)
            if recomputed != contentId {
                try store.setContentId(
                    assetId: row.assetId,
                    contentId: recomputed,
                    stagedPath: stagedURL.path,
                    state: .needUpload
                )
                try store.updateOutgoingSize(assetId: row.assetId, size: recomputed.sizeInt64 ?? fileSize)
                onLog?("内容已变化，重新加入查询队列：\(metadata.filename)")
                advance()
                return
            }
        }

        let context = UploadContext(
            record: row,
            contentId: contentId,
            stagedURL: stagedURL,
            filename: metadata.filename,
            mimeType: metadata.mimeType,
            capturedMs: metadata.capturedMs,
            declaredSize: declaredSize
        )
        current = context
        phase = .awaitingResume
        staging.protect(stagedURL)
        try store.setState(assetId: row.assetId, state: .uploading)

        let writer = ByteWriter(capacity: 224)
        writer.raw(contentId.raw)
        writer.u64(UInt64(declaredSize))
        try writer.string(metadata.mimeType)
        // 协议要求传原始文件名；接收端落盘时再按 MIME 补扩展名。
        try writer.string(metadata.filename)
        writer.i64(metadata.capturedMs)
        try writer.string(localName)
        // §7.1 v1.1 可选尾部：普通文件写 role=0 + 空串，Live Photo 的两条共享同一个组标识。
        // 老接收端读完 devName 就停，尾部按帧长丢弃，不会报错。
        Proto.appendPairTrailer(writer, role: metadata.pairRole, group: metadata.pairGroup)

        reportProgress(phaseText: "发送 \(metadata.filename)")
        armWatchdog(seconds: 60, reason: "等待 PUT_RESUME 超时")
        session.send(.putBegin, body: writer.data)
        // 发送这张的同时把后续几张的下载/暂存并行跑起来
        schedulePrefetch()
    }

    private func handlePutResume(body: Data) {
        guard phase == .awaitingResume, let context = current else {
            protocolFailure("收到意外的 PUT_RESUME")
            return
        }
        do {
            var reader = ByteReader(body)
            let rawOffset = try reader.u64()
            guard rawOffset <= UInt64(context.declaredSize) else {
                protocolFailure("PUT_RESUME 偏移超出文件长度")
                return
            }
            let offset = Int64(rawOffset)
            context.nextOffset = offset
            context.inflight = 0
            context.endSent = false

            let handle: FileHandle
            do {
                handle = try FileHandle(forReadingFrom: context.stagedURL)
                try handle.seek(toOffset: rawOffset)
            } catch {
                failCurrentFile(message: "无法读取暂存文件：\(error.localizedDescription)")
                return
            }
            context.handle = handle
            phase = .streaming
            onLog?("从偏移 \(offset) 发送 \(context.filename)")
            if offset == context.declaredSize {
                sendPutEnd()
            } else {
                pumpData()
            }
        } catch {
            protocolFailure("PUT_RESUME 解析失败：\(error)")
        }
    }

    private func pumpData() {
        guard running, phase == .streaming, let context = current else { return }
        guard let handle = context.handle else {
            failCurrentFile(message: "文件句柄缺失")
            return
        }

        while context.inflight < 4 && context.nextOffset < context.declaredSize {
            let remaining = context.declaredSize - context.nextOffset
            let chunkLength = Int(min(Int64(Proto.dataChunkSize), remaining))
            if chunkLength <= 0 { break }

            let chunk: Data
            do {
                chunk = try handle.read(upToCount: chunkLength) ?? Data()
            } catch {
                failCurrentFile(message: "读取暂存文件失败：\(error.localizedDescription)")
                return
            }
            if chunk.isEmpty {
                failCurrentFile(message: "暂存文件提前结束")
                return
            }

            let sequence = UInt64(context.nextOffset)
            context.nextOffset += Int64(chunk.count)
            context.inflight += 1

            let writer = ByteWriter(capacity: 12 + chunk.count)
            writer.u64(sequence)
            writer.u32(UInt32(chunk.count))
            writer.raw(chunk)

            armWatchdog(seconds: Proto.dataStallTimeout, reason: "DATA 发送停顿超时")
            session?.send(.data, body: writer.data, completion: { [weak self] error in
                guard let self = self else { return }
                self.queue.async {
                    guard self.current === context else { return }
                    context.inflight -= 1
                    if let error = error {
                        self.protocolFailure("发送 DATA 失败：\(error.localizedDescription)")
                        return
                    }
                    if context.nextOffset >= context.declaredSize && context.inflight == 0 {
                        self.sendPutEnd()
                    } else {
                        self.pumpData()
                    }
                }
            })
        }
    }

    private func sendPutEnd() {
        guard phase == .streaming, let context = current, !context.endSent else { return }
        context.endSent = true
        phase = .awaitingAck
        try? context.handle?.close()
        context.handle = nil
        cancelWatchdog()

        let writer = ByteWriter(capacity: Proto.contentIdLength)
        writer.raw(context.contentId.raw)
        armWatchdog(seconds: 300, reason: "等待接收端校验超时")
        reportProgress(phaseText: "等待接收端校验…")
        session?.send(.putEnd, body: writer.data)
    }

    private func handlePutAck(body: Data) {
        guard let context = current else {
            protocolFailure("收到意外的 PUT_ACK")
            return
        }
        // 幂等路径下接收端会在 PUT_BEGIN 之后直接回 PUT_ACK（此时还没进 streaming）。
        guard phase == .awaitingResume || phase == .awaitingAck else {
            protocolFailure("PUT_ACK 出现在非法阶段")
            return
        }
        var reader = ByteReader(body)
        var remotePath = ""
        if let ok = try? reader.u8(), ok != 1 {
            onLog?("PUT_ACK 的 ok 字段不是 1")
        }
        if let path = try? reader.string() {
            remotePath = path
        }
        completeCurrentFile(context, remotePath: remotePath)
    }

    private func completeCurrentFile(_ context: UploadContext, remotePath: String) {
        cancelWatchdog()
        do {
            try store.setState(assetId: context.record.assetId, state: .done, failCount: 0)
            try store.setStagedPath(assetId: context.record.assetId, path: nil)
        } catch {
            onLog?("写入发送状态失败：\(error)")
        }
        closeContext(context)
        try? FileManager.default.removeItem(at: context.stagedURL)
        current = nil
        phase = .idle
        onLog?("已发送 \(context.filename)\(remotePath.isEmpty ? "" : " → \(remotePath)")")
        reportProgress(phaseText: "已完成 \(context.filename)")
        schedulePrefetch()
        uploadNext()
    }

    private func handlePutFail(body: Data) {
        guard let context = current else { return }
        var reader = ByteReader(body)
        let rawCode = (try? reader.u16()) ?? FailCode.protocolError.rawValue
        let message = (try? reader.string()) ?? ""
        let code = FailCode(rawValue: rawCode) ?? .protocolError
        cancelWatchdog()

        switch code {
        case .versionUnsupported:
            finish(.unsupportedVersion)

        case .authFailed:
            finish(.authFailed)

        case .permissionDenied:
            finish(.permissionDenied)

        case .noSpace:
            finish(.pausedNoSpace)

        case .contentMismatch:
            let fails = (try? store.bumpFailCount(assetId: context.record.assetId)) ?? 1
            if fails > 2 {
                markFailed(context)
                onLog?("内容指纹连续 \(fails) 次不匹配，已跳过：\(context.filename)")
                advance()
            } else {
                scheduleRetry(context, delay: 1.0, reason: "内容指纹不匹配（第 \(fails) 次）")
            }

        case .ioError:
            let fails = (try? store.bumpFailCount(assetId: context.record.assetId)) ?? 1
            if fails > 3 {
                markFailed(context)
                onLog?("接收端 IO 错误重试 \(fails) 次仍失败，已跳过：\(context.filename)")
                advance()
            } else {
                let delay = min(pow(2.0, Double(fails)), 30.0)
                scheduleRetry(context, delay: delay, reason: "接收端 IO 错误")
            }

        case .busy:
            scheduleRetry(context, delay: 5.0, reason: "接收端忙")

        case .protocolError:
            protocolFailure("接收端报告协议错误：\(message)")
        }
    }

    // MARK: 失败处理

    private func scheduleRetry(_ context: UploadContext, delay: TimeInterval, reason: String) {
        onLog?("\(reason)，\(Int(delay)) 秒后重试 \(context.filename)")
        closeContext(context)
        current = nil
        phase = .idle
        let assetId = context.record.assetId
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self = self, self.running else { return }
            self.retryUpload(assetId: assetId)
        }
    }

    private func retryUpload(assetId: String) {
        guard running, current == nil else { return }
        phase = .idle
        do {
            guard let row = try store.outgoingRecord(assetId: assetId) else {
                advance()
                return
            }
            try store.setState(assetId: assetId, state: .needUpload)
            try beginUpload(row)
        } catch {
            finish(.failed("重试失败：\(error)"))
        }
    }

    private func markFailed(_ context: UploadContext) {
        cancelWatchdog()
        try? store.setState(assetId: context.record.assetId, state: .failed)
        try? store.setStagedPath(assetId: context.record.assetId, path: nil)
        closeContext(context)
        try? FileManager.default.removeItem(at: context.stagedURL)
        current = nil
        phase = .idle
    }

    private func failCurrentFile(message: String) {
        guard let context = current else { return }
        onLog?("本地读取失败（\(context.filename)）：\(message)")
        markFailed(context)
        advance()
    }

    private func protocolFailure(_ message: String) {
        onLog?(message)
        finish(.disconnected(message))
    }

    private func advance() {
        queue.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self = self, self.running else { return }
            self.uploadNext()
        }
    }

    private func finish(_ outcome: Outcome) {
        running = false
        statsTimer?.cancel()
        statsTimer = nil
        cancelWatchdog()
        if let context = current {
            closeContext(context)
            current = nil
        }
        phase = .done
        onOutcome?(outcome)
    }

    private func finishCompleted() {
        guard running, phase != .finishing else { return }
        phase = .finishing
        cancelWatchdog()
        session?.send(.bye, body: Data())
        onLog?("本轮同步完成，发送 BYE")
        reportProgress(phaseText: "已完成")
        queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self = self else { return }
            self.finish(.completed)
        }
    }

    // MARK: 统计与进度

    private func startStatsTimer() {
        statsTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 2.0, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            self?.sendStats()
        }
        timer.resume()
        statsTimer = timer
    }

    private func sendStats() {
        guard running, phase != .finishing else { return }
        guard let stats = try? store.stats() else { return }
        let writer = ByteWriter(capacity: 128)
        writer.u32(UInt32(max(0, min(stats.doneFiles, Int(UInt32.max)))))
        writer.u32(UInt32(max(0, min(stats.totalFiles, Int(UInt32.max)))))
        writer.u64(UInt64(max(0, stats.doneBytes)))
        writer.u64(UInt64(max(0, stats.totalBytes)))
        let name = current?.filename ?? ""
        do {
            try writer.string(name)
        } catch {
            try? writer.string("")
        }
        session?.send(.stats, body: writer.data)
        reportProgress(phaseText: current == nil ? "等待下一批…" : "发送中")
    }

    private func reportProgress(phaseText: String) {
        guard let stats = try? store.stats() else { return }
        var currentName: String?
        var sent: Int64 = 0
        var total: Int64 = 0
        if let context = current {
            currentName = context.filename
            sent = context.nextOffset
            total = context.declaredSize
        }
        let progress = SyncProgress(
            peerName: peerName,
            phase: phaseText,
            doneFiles: stats.doneFiles,
            totalFiles: stats.totalFiles,
            doneBytes: stats.doneBytes,
            totalBytes: stats.totalBytes,
            currentFilename: currentName,
            currentBytesSent: sent,
            currentBytesTotal: total
        )
        onProgress?(progress)
    }

    // MARK: 看门狗

    private func armWatchdog(seconds: TimeInterval, reason: String) {
        cancelWatchdog()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.running else { return }
            self.protocolFailure(reason)
        }
        watchdog = item
        queue.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func cancelWatchdog() {
        watchdog?.cancel()
        watchdog = nil
    }

    private func closeContext(_ context: UploadContext) {
        try? context.handle?.close()
        context.handle = nil
        staging.unprotect(context.stagedURL)
    }
}
