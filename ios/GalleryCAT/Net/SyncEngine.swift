// SyncEngine.swift
// 职责：发送端编排 —— 建连/握手/同步/断线指数退避重连、前后台暂停与恢复、
//        把 Sender 的进度与状态汇总成 UI 可用的状态，并驱动索引流水线。

import Foundation

enum SyncPhase: String, Equatable {
    case idle
    case connecting
    case syncing
    case waitingRetry
    case paused
    case completed
    case failed
}

struct SyncStatus {
    let phase: SyncPhase
    let peerName: String?
    let detail: String
    let retryInSeconds: Int?
}

final class SyncEngine: SessionDelegate {
    var onStatus: ((SyncStatus) -> Void)?
    var onProgress: ((SyncProgress?) -> Void)?
    var onLog: ((String) -> Void)?
    /// true = 正在传输（AppModel 据此禁用锁屏与开启后台任务）。
    var onActivity: ((Bool) -> Void)?

    private let store: Store
    private let library: Library
    private let staging: Staging
    private let pipeline: IndexPipeline
    private let discovery: Discovery
    private let queue = DispatchQueue(label: "com.gallerycat.sync")

    private var localId = Data()
    private var localName = ""
    private var target: DiscoveredPeer?
    private var pin = ""
    private var session: Session?
    private var sender: Sender?

    private var phase: SyncPhase = .idle
    private var detail = ""
    private var wantRunning = false
    private var suspended = false
    private var pausedByBackground = false
    private var completedFlag = false
    private var reconnectAttempt = 0
    private var reconnectItem: DispatchWorkItem?
    private var activityActive = false

    private let backoffDelays: [Double] = [1, 2, 4, 8, 16, 30]

    init(store: Store, library: Library, staging: Staging, pipeline: IndexPipeline, discovery: Discovery) {
        self.store = store
        self.library = library
        self.staging = staging
        self.pipeline = pipeline
        self.discovery = discovery
    }

    // MARK: - 配置与控制

    func configure(localId: Data, localName: String) {
        queue.async {
            self.localId = localId
            self.localName = localName
        }
    }

    func start(peer: DiscoveredPeer, pin: String) {
        queue.async {
            self.target = peer
            self.pin = pin
            self.wantRunning = true
            self.suspended = false
            self.pausedByBackground = false
            self.completedFlag = false
            self.reconnectAttempt = 0
            self.cancelReconnect()
            self.sender?.stop()
            self.sender = nil
            self.session?.close(.cancelled)
            self.session = nil
            self.pipeline.start()
            self.pipeline.requestRescan()
            self.beginAttempt()
        }
    }

    func stop(reason: String?) {
        queue.async {
            self.wantRunning = false
            self.suspended = false
            self.pausedByBackground = false
            self.completedFlag = false
            self.cancelReconnect()
            self.sender?.stop()
            self.sender = nil
            self.session?.close(.cancelled)
            self.session = nil
            self.phase = .idle
            self.detail = reason ?? "已停止同步"
            self.publishActivity(false)
            self.publishStatus()
        }
    }

    /// 进入后台：给系统一点时间优雅收尾后主动断开（不清理 .part / 发送状态）。
    func suspendForBackground() {
        queue.async {
            guard self.wantRunning else {
                self.publishActivity(false)
                return
            }
            self.suspended = true
            self.pausedByBackground = true
            self.wantRunning = false
            self.cancelReconnect()
            self.sender?.stop()
            self.sender = nil
            self.session?.close(.cancelled)
            self.session = nil
            self.phase = .paused
            self.detail = "App 已进入后台，传输暂停；回到前台会自动续传"
            self.publishActivity(false)
            self.publishStatus()
        }
    }

    /// 回到前台：仅当上次是因为进入后台而暂停时自动重连。
    func resumeAfterForeground() {
        queue.async {
            guard let peer = self.target else { return }
            if self.phase == .completed || self.phase == .failed { return }
            if self.pausedByBackground {
                self.pausedByBackground = false
                self.suspended = false
                self.wantRunning = true
                self.reconnectAttempt = 0
                self.completedFlag = false
                self.onLog?("回到前台，重新连接 \(peer.name) 续传")
                self.beginAttempt()
                return
            }
            // 系统可能在后台回收了会话而没有回调：仍在运行但对象已空时补一次建连。
            if self.wantRunning && self.session == nil && self.sender == nil {
                self.reconnectAttempt = 0
                self.beginAttempt()
            }
        }
    }

    func cancel() {
        stop(reason: "已手动停止")
    }

    // MARK: - 建连

    private func beginAttempt() {
        guard wantRunning, !suspended, let peer = target else { return }
        if session != nil || sender != nil { return }
        guard localId.count == Proto.deviceIdLength, !pin.isEmpty else {
            fail("设备身份或 PIN 未就绪")
            return
        }

        phase = .connecting
        detail = "正在连接 \(peer.name)…"
        onLog?("发起连接：endpoint=\(peer.endpoint)")
        publishStatus()
        publishActivity(true)

        let connection = discovery.makeConnection(to: peer)
        let session = Session(
            role: .initiator,
            connection: connection,
            localId: localId,
            localName: localName,
            pin: pin,
            delegate: self
        )
        session.onLog = { [weak self] message in
            self?.onLog?(message)
        }
        self.session = session
        session.start()
    }

    private func scheduleReconnect(error: SessionError?) {
        guard wantRunning, !suspended else { return }
        reconnectAttempt += 1
        let index = min(max(reconnectAttempt - 1, 0), backoffDelays.count - 1)
        let delay = backoffDelays[index]
        phase = .waitingRetry
        detail = error.map { "\($0)" } ?? "连接已断开"
        onLog?("连接未成功：\(detail)，\(Int(delay)) 秒后重试")
        publishActivity(false)
        publishStatus(retryIn: Int(delay))

        cancelReconnect()
        let item = DispatchWorkItem { [weak self] in
            self?.beginAttempt()
        }
        reconnectItem = item
        queue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelReconnect() {
        reconnectItem?.cancel()
        reconnectItem = nil
    }

    // MARK: - SessionDelegate（Session 队列回调 → 本队列）

    func sessionDidBecomeReady(_ session: Session, peerId: Data, peerName: String) {
        queue.async {
            guard self.session === session else { return }
            guard self.wantRunning else {
                session.close(.cancelled)
                self.session = nil
                return
            }
            self.phase = .syncing
            self.detail = "已连接 \(peerName)，正在同步"
            self.reconnectAttempt = 0
            self.publishActivity(true)
            self.publishStatus()
            self.pipeline.start()

            let sender = Sender(
                store: self.store,
                library: self.library,
                staging: self.staging,
                pipeline: self.pipeline,
                localName: self.localName
            )
            sender.onLog = { [weak self] message in
                self?.onLog?(message)
            }
            sender.onProgress = { [weak self] progress in
                self?.onProgress?(progress)
            }
            sender.onOutcome = { [weak self] outcome in
                guard let self = self else { return }
                self.queue.async {
                    self.handleOutcome(outcome)
                }
            }
            self.sender = sender
            sender.start(session: session, peerName: peerName)
        }
    }

    func session(_ session: Session, didReceiveFrame type: FrameType, body: Data) {
        queue.async {
            guard self.session === session else { return }
            self.sender?.handleFrame(type: type, body: body)
        }
    }

    func session(_ session: Session, didClose error: SessionError?) {
        queue.async {
            guard self.session === session else { return }
            self.session = nil
            self.sender?.sessionClosed()
            self.sender = nil

            if self.completedFlag {
                self.completedFlag = false
                self.wantRunning = false
                self.phase = .completed
                self.detail = "同步完成"
                self.publishActivity(false)
                self.publishStatus()
                return
            }
            guard self.wantRunning else {
                self.publishActivity(false)
                return
            }
            if let error = error, error.isAuthFailure {
                self.fail("认证失败：请确认输入的是接收端当前显示的 PIN")
                return
            }
            self.scheduleReconnect(error: error)
        }
    }

    // MARK: - 发送结果

    private func handleOutcome(_ outcome: Sender.Outcome) {
        switch outcome {
        case .completed:
            // 不依赖连接关闭的先后顺序：收到 completed 就直接进入完成态。
            completedFlag = true
            wantRunning = false
            pausedByBackground = false
            cancelReconnect()
            phase = .completed
            detail = "同步完成"
            sender?.stop()
            session?.close(.cancelled)
            publishActivity(false)
            publishStatus()

        case .pausedNoSpace:
            pause("接收端空间不足（需要至少 2 GiB 剩余空间），请清理后重新开始")

        case .authFailed:
            fail("PIN 认证失败，请重新输入对端的 PIN")

        case .permissionDenied:
            fail("对端没有“添加到相册”的权限，同步已中止")

        case .unsupportedVersion:
            fail("两端协议版本不一致，请更新到同一版本")

        case .disconnected(let message):
            sender = nil
            session?.close(.protocolError(message))

        case .failed(let message):
            fail("同步中止：\(message)")

        case .cancelled:
            break
        }
    }

    private func pause(_ message: String) {
        wantRunning = false
        pausedByBackground = false
        cancelReconnect()
        phase = .paused
        detail = message
        sender?.stop()
        sender = nil
        session?.close(.cancelled)
        session = nil
        publishActivity(false)
        publishStatus()
    }

    private func fail(_ message: String) {
        wantRunning = false
        pausedByBackground = false
        cancelReconnect()
        phase = .failed
        detail = message
        sender?.stop()
        sender = nil
        session?.close(.cancelled)
        session = nil
        publishActivity(false)
        publishStatus()
    }

    // MARK: - 状态发布

    private func publishStatus(retryIn: Int? = nil) {
        let status = SyncStatus(
            phase: phase,
            peerName: target?.name,
            detail: detail,
            retryInSeconds: retryIn
        )
        onStatus?(status)
    }

    private func publishActivity(_ active: Bool) {
        if activityActive == active { return }
        activityActive = active
        onActivity?(active)
    }
}
