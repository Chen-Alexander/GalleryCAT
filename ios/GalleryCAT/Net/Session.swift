// Session.swift
// 职责：单次 TCP 连接的帧收发与加密状态机 —— 握手（HELLO/CHALLENGE/AUTH/AUTH_OK|FAIL）、
//        AUTH_OK 之后的 AES-256-GCM 帧加解密、心跳、超时与关闭。
//        所有协议状态只在内部串行队列上访问；对外回调也在该队列上执行。

import Foundation
import Network

// MARK: - 角色与错误

enum SessionRole {
    case initiator
    case acceptor
}

enum SessionError: Error, CustomStringConvertible {
    case connectTimeout
    case handshakeTimeout
    case idleTimeout
    case closed
    case closedByPeer
    case protocolError(String)
    case ioError(String)
    case authFailed(code: UInt16, message: String)
    case crypto(String)
    case cancelled

    var description: String {
        switch self {
        case .connectTimeout:
            return "连接超时"
        case .handshakeTimeout:
            return "握手超时"
        case .idleTimeout:
            return "连接空闲超时"
        case .closed:
            return "连接已关闭"
        case .closedByPeer:
            return "对端已断开"
        case .protocolError(let message):
            return "协议错误：\(message)"
        case .ioError(let message):
            return "网络错误：\(message)"
        case .authFailed(let code, let message):
            return "认证失败（\(code)）：\(message)"
        case .crypto(let message):
            return "加密错误：\(message)"
        case .cancelled:
            return "已取消"
        }
    }

    var isAuthFailure: Bool {
        if case .authFailed = self { return true }
        return false
    }
}

protocol SessionDelegate: AnyObject {
    func sessionDidBecomeReady(_ session: Session, peerId: Data, peerName: String)
    func session(_ session: Session, didReceiveFrame type: FrameType, body: Data)
    func session(_ session: Session, didClose error: SessionError?)
}

// MARK: - 防爆破

/// 同一 deviceId 连续 5 次 AUTH 失败后拒绝 60 秒（内存态，App 重启清零）。
final class AuthGuard {
    static let shared = AuthGuard()

    private struct Entry {
        var failures: Int
        var blockedUntil: Date?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let failureLimit = 5
    private let blockDuration: TimeInterval = 60

    func isBlocked(_ deviceIdHex: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let entry = entries[deviceIdHex], let blockedUntil = entry.blockedUntil else {
            return false
        }
        if blockedUntil > Date() {
            return true
        }
        entries[deviceIdHex] = Entry(failures: 0, blockedUntil: nil)
        return false
    }

    /// 返回 true 表示这次失败触发了封禁。
    @discardableResult
    func recordFailure(_ deviceIdHex: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        var entry = entries[deviceIdHex] ?? Entry(failures: 0, blockedUntil: nil)
        entry.failures += 1
        var justBlocked = false
        if entry.failures >= failureLimit {
            entry.failures = 0
            entry.blockedUntil = Date().addingTimeInterval(blockDuration)
            justBlocked = true
        }
        entries[deviceIdHex] = entry
        return justBlocked
    }

    func recordSuccess(_ deviceIdHex: String) {
        lock.lock()
        defer { lock.unlock() }
        entries[deviceIdHex] = Entry(failures: 0, blockedUntil: nil)
    }
}

// MARK: - Session

final class Session {
    let role: SessionRole

    /// 在 start() 之前赋值；日志回调可能在内部队列触发。
    var onLog: ((String) -> Void)?

    private enum State: Equatable {
        case idle
        case connecting
        case waitingHello
        case waitingChallenge
        case waitingAuth
        case waitingAuthOK
        case ready
        case closed
    }

    private let connection: NWConnection
    private let localId: Data
    private let localName: String
    private let pin: String
    private let queue: DispatchQueue
    private weak var delegate: SessionDelegate?

    private var state: State = .idle
    private var sendCipher: FrameCipher?
    private var receiveCipher: FrameCipher?
    private var recvBuffer = Data()

    private var lastInbound = Date()
    private var lastOutbound = Date()
    private var pingsWithoutResponse = 0
    private var heartbeatTimer: DispatchSourceTimer?
    private var timeoutWorkItem: DispatchWorkItem?

    // 握手材料
    private var salt = Data()
    private var serverNonce = Data()
    private var serverId = Data()
    private var serverName = ""
    private var clientNonce = Data()
    private var peerId = Data()
    private var peerName = ""
    private var trafficKeys: TrafficKeys?

    init(
        role: SessionRole,
        connection: NWConnection,
        localId: Data,
        localName: String,
        pin: String,
        delegate: SessionDelegate?
    ) {
        self.role = role
        self.connection = connection
        self.localId = localId
        self.localName = localName
        self.pin = pin
        self.delegate = delegate
        self.queue = DispatchQueue(label: "com.gallerycat.session.\(UUID().uuidString.prefix(8))")
    }

    // MARK: - 对外接口

    func start() {
        queue.async {
            self.startOnQueue()
        }
    }

    /// 线程安全；body 必须在调用前已编码好（调用后不再修改）。
    func send(_ type: FrameType, body: Data, completion: ((Error?) -> Void)? = nil) {
        queue.async {
            self.sendOnQueue(type, body: body, completion: completion)
        }
    }

    func close(_ error: SessionError? = nil) {
        queue.async {
            self.closeOnQueue(error)
        }
    }

    // MARK: - 启动

    private func startOnQueue() {
        guard state == .idle else { return }
        state = .connecting
        lastInbound = Date()
        lastOutbound = Date()
        connection.stateUpdateHandler = { [weak self] connectionState in
            guard let self = self else { return }
            self.handleConnectionState(connectionState)
        }
        connection.start(queue: queue)
        scheduleConnectTimeout()
    }

    private func handleConnectionState(_ connectionState: NWConnection.State) {
        switch connectionState {
        case .preparing:
            onLog?("连接状态：准备中（正在解析/建立 TCP 连接）")
        case .ready:
            cancelTimeout()
            beginHandshake()
        case .waiting(let error):
            onLog?("连接等待中：\(error.localizedDescription)")
        case .failed(let error):
            onLog?("连接失败：\(error.localizedDescription)")
            closeOnQueue(.ioError(error.localizedDescription))
        case .cancelled:
            onLog?("连接已取消")
            closeOnQueue(.closed)
        default:
            break
        }
    }

    private func beginHandshake() {
        cancelTimeout()
        scheduleHandshakeTimeout()
        startReceiveLoop()
        switch role {
        case .initiator:
            state = .waitingChallenge
            sendHello()
        case .acceptor:
            state = .waitingHello
        }
    }

    private func sendHello() {
        guard localId.count == Proto.deviceIdLength else {
            closeOnQueue(.protocolError("本机设备 ID 长度错误"))
            return
        }
        let writer = ByteWriter(capacity: 64)
        writer.u16(Proto.version)
        writer.raw(localId)
        do {
            try writer.string(localName)
        } catch {
            closeOnQueue(.protocolError("HELLO 名称过长"))
            return
        }
        onLog?("发送 HELLO（协议 v\(Proto.version)）")
        sendOnQueue(.hello, body: writer.data, completion: nil)
    }

    // MARK: - 发送

    private func sendOnQueue(_ type: FrameType, body: Data, completion: ((Error?) -> Void)?) {
        if state == .closed {
            completion?(SessionError.closed)
            return
        }

        var payload = body
        if !type.isPlaintext {
            guard let cipher = sendCipher else {
                closeOnQueue(.protocolError("加密尚未建立，不能发送 \(type.debugName)"))
                completion?(SessionError.protocolError("加密尚未建立"))
                return
            }
            do {
                payload = try cipher.encrypt(type: type.rawValue, plaintext: body)
            } catch {
                closeOnQueue(.crypto("\(error)"))
                completion?(error)
                return
            }
        }

        guard payload.count <= Proto.maxCipherBodyLength else {
            closeOnQueue(.protocolError("帧体过大：\(payload.count) 字节"))
            completion?(SessionError.protocolError("帧体过大"))
            return
        }

        let frame = Proto.encodeFrame(type: type, body: payload)
        lastOutbound = Date()
        connection.send(content: frame, completion: .contentProcessed { [weak self] error in
            guard let self = self else {
                completion?(error)
                return
            }
            if let error = error {
                self.queue.async {
                    self.closeOnQueue(.ioError(error.localizedDescription))
                }
            }
            // contentProcessed 回调运行在本 Session 的队列上。
            completion?(error)
        })
    }

    // MARK: - 接收

    private func startReceiveLoop() {
        readMore()
    }

    private func readMore() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let error = error {
                self.closeOnQueue(.ioError(error.localizedDescription))
                return
            }
            if let data = data, !data.isEmpty {
                self.lastInbound = Date()
                self.recvBuffer.append(data)
                self.parseFrames()
            }
            if self.state == .closed {
                return
            }
            if isComplete {
                self.closeOnQueue(.closedByPeer)
                return
            }
            self.readMore()
        }
    }

    private func parseFrames() {
        var consumed = 0
        while true {
            let available = recvBuffer.count - consumed
            guard available >= Proto.headerLength else { break }
            let base = recvBuffer.startIndex + consumed
            let bodyLength = (Int(recvBuffer[base]) << 24)
                | (Int(recvBuffer[base + 1]) << 16)
                | (Int(recvBuffer[base + 2]) << 8)
                | Int(recvBuffer[base + 3])
            let typeByte = recvBuffer[base + 4]
            guard bodyLength <= Proto.maxCipherBodyLength else {
                closeOnQueue(.protocolError("帧长度非法：\(bodyLength)"))
                return
            }
            guard available >= Proto.headerLength + bodyLength else { break }
            let bodyStart = base + Proto.headerLength
            let body = recvBuffer.subdata(in: bodyStart..<(bodyStart + bodyLength))
            consumed += Proto.headerLength + bodyLength
            handleFrame(typeByte: typeByte, body: body)
            if state == .closed {
                return
            }
        }
        if consumed > 0 {
            recvBuffer.removeFirst(consumed)
        }
    }

    private func handleFrame(typeByte: UInt8, body: Data) {
        pingsWithoutResponse = 0
        lastInbound = Date()

        guard let type = FrameType(rawValue: typeByte) else {
            // §14：未知帧类型按 len 丢弃。已建立加密时必须解密，否则计数器会错位。
            if state == .ready {
                guard let cipher = receiveCipher else {
                    closeOnQueue(.protocolError("收到未知密文帧但没有接收密钥"))
                    return
                }
                do {
                    _ = try cipher.decrypt(type: typeByte, ciphertext: body)
                } catch {
                    closeOnQueue(.crypto("未知帧解密失败"))
                }
            }
            return
        }

        var plaintext = body
        if state == .ready && type != .bye {
            guard let cipher = receiveCipher else {
                closeOnQueue(.protocolError("收到密文但没有接收密钥"))
                return
            }
            do {
                plaintext = try cipher.decrypt(type: typeByte, ciphertext: body)
            } catch {
                closeOnQueue(.crypto("解密失败：\(type.debugName)"))
                return
            }
        }

        switch state {
        case .waitingHello:
            guard type == .hello else {
                closeOnQueue(.protocolError("期望 HELLO，收到 \(type.debugName)"))
                return
            }
            handleHello(plaintext)

        case .waitingChallenge:
            switch type {
            case .challenge:
                handleChallenge(plaintext)
            case .authFail:
                handleAuthFail(plaintext)
            default:
                closeOnQueue(.protocolError("期望 CHALLENGE，收到 \(type.debugName)"))
            }

        case .waitingAuth:
            guard type == .auth else {
                closeOnQueue(.protocolError("期望 AUTH，收到 \(type.debugName)"))
                return
            }
            handleAuth(plaintext)

        case .waitingAuthOK:
            switch type {
            case .authOK:
                handleAuthOK()
            case .authFail:
                handleAuthFail(plaintext)
            default:
                closeOnQueue(.protocolError("期望 AUTH_OK，收到 \(type.debugName)"))
            }

        case .ready:
            switch type {
            case .ping:
                sendOnQueue(.pong, body: Data(), completion: nil)
            case .pong:
                break
            case .bye:
                closeOnQueue(nil)
            case .hello, .challenge, .auth, .authOK, .authFail:
                closeOnQueue(.protocolError("握手完成后收到 \(type.debugName)"))
            default:
                delegate?.session(self, didReceiveFrame: type, body: plaintext)
            }

        case .idle, .connecting, .closed:
            break
        }
    }

    // MARK: - 握手处理

    private func handleHello(_ body: Data) {
        do {
            var reader = ByteReader(body)
            let version = try reader.u16()
            let identifier = try reader.bytes(Proto.deviceIdLength)
            let name = try reader.string()
            guard version == Proto.version else {
                let message = "仅支持协议版本 \(Proto.version)"
                sendAuthFail(code: .versionUnsupported, message: message) { [weak self] in
                    self?.closeAfterFlush(.authFailed(code: FailCode.versionUnsupported.rawValue, message: message))
                }
                return
            }
            guard identifier.count == Proto.deviceIdLength else {
                closeOnQueue(.protocolError("设备 ID 长度错误"))
                return
            }
            peerId = identifier
            peerName = name
            salt = CryptoBox.randomBytes(16)
            serverNonce = CryptoBox.randomBytes(16)
            guard localId.count == Proto.deviceIdLength else {
                closeOnQueue(.protocolError("本机设备 ID 长度错误"))
                return
            }

            let writer = ByteWriter(capacity: 96)
            writer.raw(salt)
            writer.raw(serverNonce)
            writer.raw(localId)
            try writer.string(localName)

            state = .waitingAuth
            onLog?("收到 HELLO：\(name)，已发送 CHALLENGE")
            sendOnQueue(.challenge, body: writer.data, completion: nil)
        } catch {
            closeOnQueue(.protocolError("HELLO 解析失败：\(error)"))
        }
    }

    private func handleChallenge(_ body: Data) {
        do {
            var reader = ByteReader(body)
            let challengeSalt = try reader.bytes(16)
            let challengeServerNonce = try reader.bytes(16)
            let challengeServerId = try reader.bytes(Proto.deviceIdLength)
            let challengeServerName = try reader.string()

            salt = challengeSalt
            serverNonce = challengeServerNonce
            serverId = challengeServerId
            serverName = challengeServerName
            clientNonce = CryptoBox.randomBytes(16)

            let base = try CryptoBox.baseKey(pin: pin, salt: challengeSalt)
            let proof = CryptoBox.authProof(
                baseKey: base,
                serverNonce: challengeServerNonce,
                clientNonce: clientNonce,
                clientId: localId
            )
            let keys = try CryptoBox.deriveTrafficKeys(
                baseKey: base,
                clientNonce: clientNonce,
                serverNonce: challengeServerNonce,
                clientId: localId,
                serverId: challengeServerId
            )
            trafficKeys = keys
            sendCipher = FrameCipher(keyData: keys.c2s)
            receiveCipher = FrameCipher(keyData: keys.s2c)

            let writer = ByteWriter(capacity: 64)
            writer.raw(clientNonce)
            writer.raw(proof)
            state = .waitingAuthOK
            onLog?("收到 CHALLENGE（\(challengeServerName)），已发送 AUTH")
            sendOnQueue(.auth, body: writer.data, completion: nil)
        } catch {
            closeOnQueue(.protocolError("CHALLENGE 处理失败：\(error)"))
        }
    }

    private func handleAuth(_ body: Data) {
        do {
            var reader = ByteReader(body)
            let incomingNonce = try reader.bytes(16)
            let incomingProof = try reader.bytes(32)

            let idHex = Proto.hex(peerId)
            if AuthGuard.shared.isBlocked(idHex) {
                let message = "尝试次数过多，请 60 秒后再试"
                sendAuthFail(code: .busy, message: message) { [weak self] in
                    self?.closeAfterFlush(.authFailed(code: FailCode.busy.rawValue, message: message))
                }
                return
            }

            let base = try CryptoBox.baseKey(pin: pin, salt: salt)
            let expected = CryptoBox.authProof(
                baseKey: base,
                serverNonce: serverNonce,
                clientNonce: incomingNonce,
                clientId: peerId
            )
            guard CryptoBox.constantTimeEquals(expected, incomingProof) else {
                let justBlocked = AuthGuard.shared.recordFailure(idHex)
                let message = justBlocked ? "PIN 错误次数过多，已临时锁定 60 秒" : "PIN 不正确"
                sendAuthFail(code: .authFailed, message: message) { [weak self] in
                    self?.closeAfterFlush(.authFailed(code: FailCode.authFailed.rawValue, message: message))
                }
                return
            }

            AuthGuard.shared.recordSuccess(idHex)
            clientNonce = incomingNonce
            let keys = try CryptoBox.deriveTrafficKeys(
                baseKey: base,
                clientNonce: incomingNonce,
                serverNonce: serverNonce,
                clientId: peerId,
                serverId: localId
            )
            trafficKeys = keys
            sendCipher = FrameCipher(keyData: keys.s2c)
            receiveCipher = FrameCipher(keyData: keys.c2s)

            cancelTimeout()
            state = .ready
            sendOnQueue(.authOK, body: Data(), completion: nil)
            startHeartbeat()
            onLog?("认证成功：\(peerName)")
            delegate?.sessionDidBecomeReady(self, peerId: peerId, peerName: peerName)
        } catch {
            let message = "认证过程异常"
            sendAuthFail(code: .authFailed, message: message) { [weak self] in
                self?.closeAfterFlush(.authFailed(code: FailCode.authFailed.rawValue, message: message))
            }
        }
    }

    private func handleAuthOK() {
        cancelTimeout()
        state = .ready
        peerId = serverId
        peerName = serverName
        startHeartbeat()
        onLog?("认证成功：\(serverName)")
        delegate?.sessionDidBecomeReady(self, peerId: peerId, peerName: peerName)
    }

    private func handleAuthFail(_ body: Data) {
        var code: UInt16 = FailCode.authFailed.rawValue
        var message = "认证失败"
        var reader = ByteReader(body)
        if let parsedCode = try? reader.u16() {
            code = parsedCode
        }
        if let parsedMessage = try? reader.string() {
            message = parsedMessage
        }
        closeOnQueue(.authFailed(code: code, message: message))
    }

    private func sendAuthFail(code: FailCode, message: String, completion: (() -> Void)?) {
        let writer = ByteWriter(capacity: 64)
        writer.u16(code.rawValue)
        do {
            try writer.string(message)
        } catch {
            // 消息超长时退化为默认文案。
            let fallback = ByteWriter(capacity: 32)
            fallback.u16(code.rawValue)
            try? fallback.string(code.defaultMessage)
            sendOnQueue(.authFail, body: fallback.data) { _ in completion?() }
            return
        }
        sendOnQueue(.authFail, body: writer.data) { _ in completion?() }
    }

    // MARK: - 心跳与超时

    private func startHeartbeat() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5.0, repeating: 5.0)
        timer.setEventHandler { [weak self] in
            self?.heartbeatTick()
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func heartbeatTick() {
        guard state == .ready else { return }
        let idleSeconds = Date().timeIntervalSince(lastOutbound)
        if idleSeconds >= Proto.heartbeatInterval {
            sendOnQueue(.ping, body: Data(), completion: nil)
            pingsWithoutResponse += 1
            if pingsWithoutResponse >= Proto.maxPingMisses {
                closeOnQueue(.idleTimeout)
                return
            }
        }
        if Date().timeIntervalSince(lastInbound) > Proto.idleTimeout * 2 {
            closeOnQueue(.idleTimeout)
        }
    }

    private func scheduleConnectTimeout() {
        cancelTimeout()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.state == .connecting {
                self.closeOnQueue(.connectTimeout)
            }
        }
        timeoutWorkItem = item
        queue.asyncAfter(deadline: .now() + Proto.connectTimeout, execute: item)
    }

    private func scheduleHandshakeTimeout() {
        cancelTimeout()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            if self.state != .ready && self.state != .closed {
                self.closeOnQueue(.handshakeTimeout)
            }
        }
        timeoutWorkItem = item
        queue.asyncAfter(deadline: .now() + Proto.handshakeTimeout, execute: item)
    }

    private func cancelTimeout() {
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
    }

    // MARK: - 关闭

    private func closeAfterFlush(_ error: SessionError?) {
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.closeOnQueue(error)
        }
    }

    private func closeOnQueue(_ error: SessionError?) {
        guard state != .closed else { return }
        if let error = error {
            onLog?("会话关闭：\(error)")
        }
        state = .closed
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        cancelTimeout()
        connection.stateUpdateHandler = nil
        connection.cancel()
        recvBuffer.removeAll()
        delegate?.session(self, didClose: error)
    }
}
