// AppModel.swift
// 职责：全局 UI 状态与生命周期 —— 设备身份/PIN 持久化、权限、发现与接收模式、
//        同步启停、索引进度、速度统计、日志、后台任务与锁屏控制。

import Foundation
import SwiftUI
import UIKit
import Photos
import Darwin

struct LogEntry: Identifiable {
    let id: UUID
    let time: Date
    let message: String
    let isError: Bool
}

final class AppModel: ObservableObject {
    // MARK: 设置（持久化）
    @Published var localName: String = ""
    @Published var pin: String = ""
    @Published var receiveEnabled: Bool = false
    private(set) var deviceId: Data = Data()

    // MARK: 发现 / 接收
    @Published var peers: [DiscoveredPeer] = []
    @Published var receiveStatusText: String = "接收模式已关闭"
    @Published var listenerStatusText: String = ""
    @Published var receiverBusy: Bool = false

    // MARK: 同步状态
    @Published var syncPhase: SyncPhase = .idle
    @Published var syncDetail: String = "尚未开始同步"
    @Published var syncPeerName: String? = nil
    @Published var transferActive: Bool = false
    @Published var overallProgress: Double = 0
    @Published var filesText: String = ""
    @Published var bytesText: String = ""
    @Published var speedText: String = "—"
    @Published var currentFile: String = "—"
    @Published var receivedCount: Int = 0
    @Published var receivedBytes: Int64 = 0

    // MARK: 索引
    @Published var indexProgress: Double = 0
    @Published var indexText: String = "尚未建立索引"
    @Published var indexCurrentFile: String? = nil
    @Published var icloudStatusText: String? = nil

    // MARK: 基线索引完成状态（接收模式的硬性前置条件）
    @Published var baselineCompletedAt: TimeInterval? = nil
    @Published var baselineRequiredAlert: Bool = false

    var isBaselineCompleted: Bool {
        return baselineCompletedAt != nil
    }

    // MARK: 权限 / 错误
    @Published var photoAuthorization: PHAuthorizationStatus = .notDetermined
    @Published var permissionMessage: String? = nil
    @Published var startupError: String? = nil
    @Published var errorMessage: String? = nil
    @Published var selfTestPassed: Bool = true

    // MARK: 交互
    @Published var pendingPeer: DiscoveredPeer? = nil
    @Published var logs: [LogEntry] = []

    private let library = Library.shared
    private let discovery = Discovery()
    private var store: Store? = nil
    private var staging: Staging? = nil
    private var pipeline: IndexPipeline? = nil
    private var engine: SyncEngine? = nil
    private var receiver: Receiver? = nil

    private var didStart = false
    private var statsTimer: Timer? = nil
    private var statsRefreshInFlight = false
    private var listenerStarted = false
    private var engineActive = false
    private var receiverActive = false
    /// 索引仍有待处理项（或初始扫描未完成）。为 true 时保持屏幕常亮，
    /// 否则 iOS 自动锁屏 → App 进入 background → pipeline.stop()，索引就停了。
    private var indexingPending = false
    private var lastSampleDate = Date()
    private var lastSampleBytes: Int64 = 0
    private var lastDoneBytes: Int64 = 0
    private var lastCurrentSent: Int64 = 0
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var backgroundSuspendItem: DispatchWorkItem? = nil

    private let maxLogEntries = 200

    // MARK: - 初始化

    init() {
        let defaults = UserDefaults.standard
        let storedName = defaults.string(forKey: "gcat.deviceName") ?? ""
        localName = storedName.isEmpty ? AppModel.defaultDeviceName() : storedName

        let storedPin = defaults.string(forKey: "gcat.pin") ?? ""
        if storedPin.count == 6 && storedPin.allSatisfy({ $0.isNumber }) {
            pin = storedPin
        } else {
            pin = AppModel.generatePin()
            defaults.set(pin, forKey: "gcat.pin")
        }

        let storedId = defaults.string(forKey: "gcat.deviceId") ?? ""
        if let idData = Proto.bytes(hex: storedId), idData.count == Proto.deviceIdLength {
            deviceId = idData
        } else {
            let newId = CryptoBox.randomBytes(Proto.deviceIdLength)
            deviceId = newId
            defaults.set(Proto.hex(newId), forKey: "gcat.deviceId")
        }

        receiveEnabled = defaults.bool(forKey: "gcat.receiveEnabled")
        let storedBaseline = defaults.double(forKey: "gcat.baselineCompletedAt")
        baselineCompletedAt = storedBaseline > 0 ? storedBaseline : nil
        photoAuthorization = library.authorizationStatus()

        do {
            let opened = try Store(path: AppModel.databasePath())
            let staging = try Staging()
            let pipeline = IndexPipeline(store: opened, library: library, staging: staging)
            let engine = SyncEngine(
                store: opened,
                library: library,
                staging: staging,
                pipeline: pipeline,
                discovery: discovery
            )
            let receiver = Receiver(store: opened, library: library)
            self.store = opened
            self.staging = staging
            self.pipeline = pipeline
            self.engine = engine
            self.receiver = receiver
            wireCallbacks(pipeline: pipeline, engine: engine, receiver: receiver)
        } catch {
            startupError = "初始化失败：\(error)"
        }

        discovery.onPeersChanged = { [weak self] peers in
            self?.onMain {
                self?.peers = peers
            }
        }
        discovery.onIncomingConnection = { [weak self] connection in
            guard let self = self,
                  self.receiveEnabled,
                  self.isBaselineCompleted,
                  let receiver = self.receiver else {
                connection.cancel()
                if let self = self, self.receiveEnabled && !self.isBaselineCompleted {
                    self.log("拒绝入站连接：尚未完成基线索引", isError: true)
                }
                return
            }
            receiver.accept(connection)
        }
        discovery.onListenerState = { [weak self] text in
            self?.onMain {
                self?.listenerStatusText = text
                if text.contains("失败") {
                    // 允许下次回前台/重新开启接收模式时再次尝试监听。
                    self?.listenerStarted = false
                }
                if text.contains("失败") || text.contains("等待") {
                    self?.permissionMessage = "本地网络可能被限制。请在 设置 → 隐私与安全性 → 本地网络 中允许 GalleryCAT。"
                }
            }
        }
        discovery.onLog = { [weak self] message in
            self?.log(message)
        }
    }

    deinit {
        statsTimer?.invalidate()
        engine?.stop(reason: "App 结束")
        pipeline?.stop()
        discovery.shutdown()
        store?.close()
    }

    private func wireCallbacks(pipeline: IndexPipeline, engine: SyncEngine, receiver: Receiver) {
        pipeline.onLog = { [weak self] message in
            self?.log(message)
        }
        pipeline.onProgress = { [weak self] progress in
            self?.handleIndexProgress(progress)
        }
        pipeline.onICloudProgress = { [weak self] filename, fraction in
            self?.onMain {
                self?.icloudStatusText = "从 iCloud 下载原图：\(filename)（\(Int(fraction * 100))%）"
            }
        }
        pipeline.onBaselineCompleted = { [weak self] completedAt in
            self?.onMain {
                self?.markBaselineCompleted(completedAt: completedAt)
            }
        }

        engine.onLog = { [weak self] message in
            self?.log(message)
        }
        engine.onStatus = { [weak self] status in
            self?.handleSyncStatus(status)
        }
        engine.onProgress = { [weak self] progress in
            self?.handleSyncProgress(progress)
        }
        engine.onActivity = { [weak self] active in
            guard let self = self else { return }
            self.onMain {
                self.engineActive = active
                self.updateActivity()
            }
        }

        receiver.onLog = { [weak self] message in
            self?.log(message)
        }
        receiver.onSessionState = { [weak self] text in
            self?.onMain {
                self?.receiveStatusText = text
            }
        }
        receiver.onReceiveProgress = { [weak self] progress in
            guard let self = self else { return }
            self.onMain {
                if let progress = progress {
                    self.receiverActive = true
                    self.currentFile = progress.filename
                    self.bytesText = "\(AppModel.formatBytes(progress.received)) / \(AppModel.formatBytes(progress.total))"
                    self.overallProgress = progress.total > 0 ? Double(progress.received) / Double(progress.total) : 0
                    self.syncDetail = "接收中：\(progress.peerName)"
                } else {
                    self.receiverActive = false
                }
                self.updateActivity()
            }
        }
        receiver.onReceivedFile = { [weak self] filename, size in
            guard let self = self else { return }
            self.onMain {
                self.receivedCount += 1
                self.receivedBytes += size
                self.log("已收到 \(filename)（\(AppModel.formatBytes(size))）")
            }
        }
    }

    // MARK: - 启动

    func start() {
        onMain {
            guard !self.didStart else { return }
            self.didStart = true
            self.log("GalleryCAT 启动，协议 v\(Proto.version)，端口 \(Proto.port)")
            self.log("本机网络接口：\(AppModel.localIPv4Addresses())")

            let selfTest = ContentFingerprint.selfTest()
            self.selfTestPassed = selfTest.passed
            self.log(selfTest.summary)
            if !selfTest.passed {
                self.errorMessage = "内容指纹自检未通过，传输结果可能不可靠，请勿使用。"
            }

            self.engine?.configure(localId: self.deviceId, localName: self.localName)
            self.discovery.startBrowsing()
            self.refreshPhotoAuthorization()
            if self.receiveEnabled {
                if self.isBaselineCompleted {
                    self.startListening()
                } else {
                    self.receiveEnabled = false
                    UserDefaults.standard.set(false, forKey: "gcat.receiveEnabled")
                    self.receiveStatusText = "需要先完成基线索引"
                    self.log("未完成基线索引：已关闭接收模式", isError: true)
                }
            } else {
                self.receiveStatusText = "接收模式已关闭"
            }
            self.startStatsTimer()
            self.refreshStats()
        }
    }

    // MARK: - 接收模式

    func setReceiveEnabled(_ enabled: Bool) {
        onMain {
            if enabled && !self.isBaselineCompleted {
                // 硬性前置条件：没有基线索引就不能接收，否则会把对端已有的照片重复落库。
                self.receiveEnabled = false
                UserDefaults.standard.set(false, forKey: "gcat.receiveEnabled")
                self.receiveStatusText = "需要先完成基线索引"
                self.baselineRequiredAlert = true
                self.log("拒绝开启接收模式：尚未完成基线索引", isError: true)
                return
            }
            self.receiveEnabled = enabled
            UserDefaults.standard.set(enabled, forKey: "gcat.receiveEnabled")
            if enabled {
                self.refreshPhotoAuthorization()
                self.startListening()
                self.log("已开启接收模式，PIN：\(self.pin)")
            } else {
                self.receiver?.stop()
                self.discovery.stopListener()
                self.listenerStarted = false
                self.receiveStatusText = "接收模式已关闭"
                self.log("已关闭接收模式")
            }
        }
    }

    private func startListening() {
        guard isBaselineCompleted else {
            listenerStarted = false
            receiveStatusText = "需要先完成基线索引才能接收"
            log("拒绝启动接收监听：基线索引未完成", isError: true)
            return
        }
        guard let receiver = receiver else { return }
        receiver.configure(localId: deviceId, localName: localName, pin: pin, baselineCompleted: true)
        if !listenerStarted {
            discovery.startListener(localId: deviceId, name: localName)
            listenerStarted = true
        }
        receiveStatusText = "等待附近的设备连接（端口 \(Proto.port)）"
    }

    func regeneratePin() {
        onMain {
            let newPin = AppModel.generatePin()
            self.pin = newPin
            UserDefaults.standard.set(newPin, forKey: "gcat.pin")
            self.receiver?.configure(
                localId: self.deviceId,
                localName: self.localName,
                pin: newPin,
                baselineCompleted: self.isBaselineCompleted
            )
            self.log("已重新生成 PIN")
        }
    }

    // MARK: - 基线索引完成标志

    /// 由 IndexPipeline 在“扫描完成且所有资产都有指纹”时回调；只记录第一次完成时间。
    func markBaselineCompleted(completedAt: TimeInterval) {
        onMain {
            guard self.baselineCompletedAt == nil else { return }
            let timestamp = completedAt > 0 ? completedAt : Date().timeIntervalSince1970
            self.baselineCompletedAt = timestamp
            UserDefaults.standard.set(timestamp, forKey: "gcat.baselineCompletedAt")
            self.log("基线索引完成，已允许开启接收模式")
        }
    }

    /// Alert 的「立即建立」按钮：申请权限并开始基线索引。
    func startBaselineIndex() {
        onMain {
            self.baselineRequiredAlert = false
            if self.photoAuthorization == .notDetermined {
                self.refreshPhotoAuthorization()
            }
            self.rescanLibrary()
        }
    }

    // MARK: - 发起同步

    func promptSync(peer: DiscoveredPeer) {
        onMain {
            guard self.syncPhase != .connecting && self.syncPhase != .syncing && self.syncPhase != .waitingRetry else {
                self.errorMessage = "已有同步任务在进行中，请先停止。"
                return
            }
            self.refreshPhotoAuthorization()
            self.pendingPeer = peer
        }
    }

    func startSync(peer: DiscoveredPeer, enteredPin: String) {
        onMain {
            let trimmed = enteredPin.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count == 6, trimmed.allSatisfy({ $0.isNumber }) else {
                self.errorMessage = "请输入接收端显示的 6 位数字 PIN。"
                return
            }
            guard let engine = self.engine else {
                self.errorMessage = self.startupError ?? "索引库尚未准备好"
                return
            }
            if self.photoAuthorization == .denied || self.photoAuthorization == .restricted {
                self.errorMessage = "没有照片读取权限，无法计算内容指纹。请到系统设置中允许 GalleryCAT 访问照片。"
                return
            }
            self.pendingPeer = nil
            self.engineActive = true
            self.resetSpeedSample()
            self.syncPeerName = peer.name
            self.syncDetail = "准备同步到 \(peer.name)…"
            self.log("开始同步到 \(peer.name)")
            engine.configure(localId: self.deviceId, localName: self.localName)
            engine.start(peer: peer, pin: trimmed)
            self.updateActivity()
        }
    }

    func stopSync() {
        onMain {
            self.engine?.stop(reason: "已手动停止同步")
            self.engineActive = false
            self.syncPhase = .idle
            self.syncDetail = "已停止同步"
            self.updateActivity()
            self.log("已停止同步")
        }
    }

    func cancelPendingPeer() {
        onMain {
            self.pendingPeer = nil
        }
    }

    // MARK: - 索引

    func rescanLibrary() {
        onMain {
            guard let pipeline = self.pipeline else {
                self.errorMessage = self.startupError ?? "索引库尚未准备好"
                return
            }
            if self.photoAuthorization == .notDetermined {
                self.refreshPhotoAuthorization()
            }
            if self.photoAuthorization == .denied || self.photoAuthorization == .restricted {
                self.errorMessage = "没有照片权限。请到系统设置中允许 GalleryCAT 访问照片后重试。"
                return
            }
            self.log("开始扫描照片库并计算内容指纹")
            pipeline.requestRescan()
            pipeline.start()
        }
    }

    // MARK: - 权限

    func refreshPhotoAuthorization() {
        let status = library.authorizationStatus()
        photoAuthorization = status
        switch status {
        case .authorized, .limited:
            permissionMessage = nil
            pipeline?.start()
        case .denied, .restricted:
            permissionMessage = "照片权限被拒绝。请到 设置 → 隐私与安全性 → 照片 中允许 GalleryCAT 访问照片。"
        case .notDetermined:
            library.requestAuthorization { [weak self] newStatus in
                guard let self = self else { return }
                self.onMain {
                    self.photoAuthorization = newStatus
                    if newStatus == .authorized || newStatus == .limited {
                        self.permissionMessage = nil
                        self.pipeline?.start()
                        // 权限刚拿到，补一次真正的基线扫描。
                        self.pipeline?.requestRescan()
                        self.refreshStats()
                    } else if newStatus == .denied || newStatus == .restricted {
                        self.permissionMessage = "照片权限被拒绝。请到 设置 → 隐私与安全性 → 照片 中允许 GalleryCAT 访问照片。"
                    }
                }
            }
        @unknown default:
            break
        }
    }

    func openSystemSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    // MARK: - 前后台

    func handleScenePhase(_ scenePhase: ScenePhase) {
        onMain {
            switch scenePhase {
            case .active:
                self.cancelBackgroundSuspend()
                self.endBackgroundTask()
                self.refreshPhotoAuthorization()
                if self.receiveEnabled {
                    self.startListening()
                }
                // 回前台时重建浏览器：权限变化或系统 mDNS 守护进程波动后，旧 NWBrowser 可能已失效。
                self.discovery.restartBrowsing()
                self.engine?.configure(localId: self.deviceId, localName: self.localName)
                self.engine?.resumeAfterForeground()
                if self.photoAuthorization == .authorized || self.photoAuthorization == .limited {
                    self.pipeline?.start()
                }
                self.refreshStats()
            case .background:
                if self.transferActive || self.receiverActive || self.indexingPending {
                    self.beginBackgroundTask()
                    self.scheduleBackgroundSuspend(after: 20)
                } else {
                    self.suspendForBackground()
                }
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }

    private func updateActivity() {
        // transferActive 仍只代表"正在传输/接收"（UI 的停止按钮、前台提示依赖它）。
        let transferring = engineActive || receiverActive
        if transferActive != transferring {
            transferActive = transferring
        }
        // 但索引未完成时同样要保持屏幕常亮，否则自动锁屏会让索引停下。
        UIApplication.shared.isIdleTimerDisabled = transferring || indexingPending
    }

    private func beginBackgroundTask() {
        guard backgroundTask == .invalid else { return }
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "GalleryCAT.transfer") { [weak self] in
            guard let self = self else { return }
            self.suspendForBackground()
            self.endBackgroundTask()
        }
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func scheduleBackgroundSuspend(after seconds: TimeInterval) {
        backgroundSuspendItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.suspendForBackground()
            self.endBackgroundTask()
        }
        backgroundSuspendItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func cancelBackgroundSuspend() {
        backgroundSuspendItem?.cancel()
        backgroundSuspendItem = nil
    }

    private func suspendForBackground() {
        engine?.suspendForBackground()
        receiver?.stop()
        pipeline?.stop()
        listenerStarted = false
        engineActive = false
        receiverActive = false
        indexingPending = false
        updateActivity()
    }

    // MARK: - 状态回调

    private func handleSyncStatus(_ status: SyncStatus) {
        onMain {
            self.syncPhase = status.phase
            self.syncDetail = status.detail
            if let peerName = status.peerName {
                self.syncPeerName = peerName
            }
            switch status.phase {
            case .completed:
                self.syncDetail = "同步完成"
                self.speedText = "—"
                self.log("同步完成")
            case .failed:
                self.errorMessage = status.detail
            case .paused:
                self.speedText = "—"
            case .waitingRetry:
                if let seconds = status.retryInSeconds {
                    self.syncDetail = "\(status.detail)，\(seconds) 秒后重连"
                }
            default:
                break
            }
            self.refreshStats()
        }
    }

    private func handleSyncProgress(_ progress: SyncProgress?) {
        onMain {
            guard let progress = progress else { return }
            self.syncPeerName = progress.peerName
            self.syncDetail = progress.phase
            if let filename = progress.currentFilename {
                self.currentFile = filename
            }
            self.updateSpeed(totalBytes: progress.doneBytes + progress.currentBytesSent)
        }
    }

    private func handleIndexProgress(_ progress: IndexPipeline.Progress) {
        onMain {
            self.indexCurrentFile = progress.currentName
            if progress.totalAssets > 0 {
                self.indexProgress = Double(progress.indexedAssets) / Double(progress.totalAssets)
                self.indexText = "已索引 \(progress.indexedAssets) / \(progress.totalAssets) 项"
            } else {
                self.indexProgress = 0
                self.indexText = "等待扫描照片库"
            }
            if progress.downloading {
                self.icloudStatusText = "正在读取原图：\(progress.currentName ?? "…")"
            } else if let name = progress.currentName {
                self.icloudStatusText = nil
                self.indexText = "已索引 \(progress.indexedAssets) / \(progress.totalAssets) 项（\(name)）"
            } else {
                self.icloudStatusText = nil
            }
        }
    }

    // MARK: - 统计

    private func startStatsTimer() {
        statsTimer?.invalidate()
        let timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshStats()
        }
        statsTimer = timer
    }

    private func refreshStats() {
        guard let store = store, !statsRefreshInFlight else { return }
        statsRefreshInFlight = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let stats = try? store.stats()
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.statsRefreshInFlight = false
                guard let stats = stats else { return }
                if stats.totalFiles > 0 {
                    if !self.receiverActive {
                        self.overallProgress = Double(stats.doneFiles) / Double(stats.totalFiles)
                        self.bytesText = "\(AppModel.formatBytes(stats.doneBytes)) / \(AppModel.formatBytes(stats.totalBytes))"
                    }
                    self.filesText = "\(stats.doneFiles) / \(stats.totalFiles) 个文件"
                } else {
                    self.filesText = "0 / 0 个文件"
                }
                if stats.totalFiles > 0 {
                    self.indexProgress = Double(stats.indexedFiles) / Double(stats.totalFiles)
                    self.indexText = "已索引 \(stats.indexedFiles) / \(stats.totalFiles) 项"
                }
                // 索引没做完就阻止自动锁屏：锁屏后 App 会被挂起，进度就停在那里。
                // 只在 App 处于前台且照片权限可用时才算"索引中"。
                if UIApplication.shared.applicationState == .active {
                    let authorized = self.photoAuthorization == .authorized || self.photoAuthorization == .limited
                    let pipelinePending = authorized && !(self.pipeline?.hasCompletedScan() ?? true)
                    let pending = authorized && (stats.pendingFiles > 0 || pipelinePending)
                    if self.indexingPending != pending {
                        self.indexingPending = pending
                        self.updateActivity()
                    }
                }
                if self.syncPhase != .syncing && self.syncPhase != .connecting && self.syncPhase != .waitingRetry {
                    self.updateSpeed(totalBytes: stats.doneBytes)
                }
            }
        }
    }

    private func resetSpeedSample() {
        lastSampleDate = Date()
        lastSampleBytes = 0
        lastDoneBytes = 0
        lastCurrentSent = 0
        speedText = "—"
    }

    private func updateSpeed(totalBytes: Int64) {
        let now = Date()
        let elapsed = now.timeIntervalSince(lastSampleDate)
        guard elapsed >= 0.8 else { return }
        let delta = totalBytes - lastSampleBytes
        let speed = Double(max(0, delta)) / elapsed
        lastSampleDate = now
        lastSampleBytes = totalBytes
        speedText = AppModel.formatSpeed(speed)
    }

    // MARK: - 日志

    func log(_ message: String, isError: Bool = false) {
        onMain {
            let entry = LogEntry(id: UUID(), time: Date(), message: message, isError: isError)
            self.logs.insert(entry, at: 0)
            if self.logs.count > self.maxLogEntries {
                self.logs.removeLast(self.logs.count - self.maxLogEntries)
            }
            AppModel.appendLogToFile(message, isError: isError)
        }
    }

    // 诊断用：日志同时追加到 Documents/gallerycat.log，可用 pymobiledevice3 apps pull 拉出来。
    private static let logFileQueue = DispatchQueue(label: "com.gallerycat.filelog")
    private static let logFileFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    private static func appendLogToFile(_ message: String, isError: Bool) {
        let line = "\(logFileFormatter.string(from: Date())) \(isError ? "[ERR] " : "")\(message)\n"
        logFileQueue.async {
            let fileManager = FileManager.default
            guard let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first,
                  let data = line.data(using: .utf8) else { return }
            let url = documents.appendingPathComponent("gallerycat.log")
            if let attrs = try? fileManager.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber, size.intValue > 2_000_000 {
                // 超过 2MB 就轮换，避免无限增长
                let old = documents.appendingPathComponent("gallerycat.log.old")
                try? fileManager.removeItem(at: old)
                try? fileManager.moveItem(at: url, to: old)
            }
            if !fileManager.fileExists(atPath: url.path) {
                fileManager.createFile(atPath: url.path, contents: nil)
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        }
    }

    func clearLogs() {
        onMain {
            self.logs.removeAll()
        }
    }

    // MARK: - 工具

    private func onMain(_ block: @escaping () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }

    static func generatePin() -> String {
        let value = Int.random(in: 0...999999)
        return String(format: "%06d", value)
    }

    /// 设备列表展示用：「厂商 + 型号」，例如 `Apple iPhone`，与 Android 端 `Xiaomi 24069RA21C` 对齐。
    static func defaultDeviceName() -> String {
        let model = UIDevice.current.model
        return model.isEmpty ? "Apple" : "Apple \(model)"
    }

    static func formatBytes(_ value: Int64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var size = Double(max(0, value))
        var index = 0
        while size >= 1024 && index < units.count - 1 {
            size /= 1024
            index += 1
        }
        if index == 0 {
            return "\(Int(size)) B"
        }
        return String(format: "%.1f %@", size, units[index])
    }

    static func formatSpeed(_ bytesPerSecond: Double) -> String {
        return AppModel.formatBytes(Int64(max(0, bytesPerSecond))) + "/s"
    }

    /// 诊断用：列出 en0 等接口的 IPv4 地址，写进日志判断是否与对端在同一网段。
    static func localIPv4Addresses() -> String {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return "getifaddrs 失败" }
        defer { freeifaddrs(first) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            let flags = Int32(current.pointee.ifa_flags)
            if (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0, let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let len = socklen_t(addr.pointee.sa_len)
                if getnameinfo(addr, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let name = String(cString: current.pointee.ifa_name)
                    result.append("\(name)=\(String(cString: host))")
                }
            }
            pointer = current.pointee.ifa_next
        }
        return result.isEmpty ? "（无 IPv4 接口）" : result.joined(separator: ", ")
    }

    static func databasePath() -> String {
        let fileManager = FileManager.default
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = support.appendingPathComponent("GalleryCAT", isDirectory: true)
        if !fileManager.fileExists(atPath: directory.path) {
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
        }
        return directory.appendingPathComponent("gallerycat.sqlite3").path
    }
}
