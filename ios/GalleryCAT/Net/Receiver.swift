// Receiver.swift
// 职责：ACCEPTOR 侧逻辑 —— PIN 认证后的 QUERY 应答、PUT_BEGIN/RESUME/DATA/END 状态机、
//        指纹校验、空间检查、写回系统相册与 content 索引，以及幂等与断点续传。
//        所有接收状态都只在内部串行队列上访问。

import Foundation
import Network

struct ReceiveProgress {
    let contentId: ContentId
    let filename: String
    let received: Int64
    let total: Int64
    let peerName: String
}

final class Receiver: SessionDelegate {
    var onLog: ((String) -> Void)?
    var onReceiveProgress: ((ReceiveProgress?) -> Void)?
    var onReceivedFile: ((String, Int64) -> Void)?
    var onSessionState: ((String) -> Void)?

    private let store: Store
    private let library: Library
    private let queue = DispatchQueue(label: "com.gallerycat.receiver")
    private let partsDirectory: URL

    private var session: Session?
    private var localId = Data()
    private var localName = ""
    private var pin = ""
    private var baselineCompleted = false
    private var peerIdHex = ""
    private var peerName = ""
    private var active: ActiveTransfer?

    /// 进行中的接收。偏移只信文件实际长度；offset 是内存中的快速副本。
    private final class ActiveTransfer {
        let contentId: ContentId
        let declaredSize: Int64
        let filename: String
        let mimeType: String
        let deviceName: String
        let capturedMs: Int64
        let partURL: URL
        var handle: FileHandle?
        var offset: Int64
        let startedAt: Int64
        var lastJournalUpdate: Int64

        init(
            contentId: ContentId,
            declaredSize: Int64,
            filename: String,
            mimeType: String,
            deviceName: String,
            capturedMs: Int64,
            partURL: URL,
            handle: FileHandle,
            offset: Int64
        ) {
            self.contentId = contentId
            self.declaredSize = declaredSize
            self.filename = filename
            self.mimeType = mimeType
            self.deviceName = deviceName
            self.capturedMs = capturedMs
            self.partURL = partURL
            self.handle = handle
            self.offset = offset
            self.startedAt = Proto.nowMs()
            self.lastJournalUpdate = 0
        }
    }

    init(store: Store, library: Library = Library.shared) {
        self.store = store
        self.library = library
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.partsDirectory = support.appendingPathComponent(Proto.partsDirectoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: self.partsDirectory, withIntermediateDirectories: true, attributes: nil)
    }

    // MARK: - 生命周期

    func configure(localId: Data, localName: String, pin: String, baselineCompleted: Bool) {
        queue.async {
            self.localId = localId
            self.localName = localName
            self.pin = pin
            self.baselineCompleted = baselineCompleted
        }
    }

    func accept(_ connection: NWConnection) {
        queue.async {
            guard self.baselineCompleted else {
                // 底层兜底：没有基线索引就不接收，否则 QUERY 会把已有照片误报为“没有”。
                connection.cancel()
                self.onLog?("拒绝接收连接：尚未完成基线索引")
                return
            }
            if self.session != nil {
                connection.cancel()
                self.onLog?("已有进行中的接收会话，拒绝新的连接")
                return
            }
            guard self.localId.count == Proto.deviceIdLength, !self.pin.isEmpty else {
                connection.cancel()
                self.onLog?("接收端尚未配置完成，拒绝连接")
                return
            }
            let session = Session(
                role: .acceptor,
                connection: connection,
                localId: self.localId,
                localName: self.localName,
                pin: self.pin,
                delegate: self
            )
            session.onLog = { [weak self] message in
                self?.onLog?(message)
            }
            self.session = session
            self.peerName = ""
            self.peerIdHex = ""
            self.onSessionState?("等待对端认证")
            session.start()
        }
    }

    func stop() {
        queue.async {
            self.session?.close(.cancelled)
            self.session = nil
            self.closeActive(keepFile: true)
            self.active = nil
            self.peerName = ""
            self.onReceiveProgress?(nil)
            self.onSessionState?("接收模式已关闭")
        }
    }

    // MARK: - SessionDelegate（回调在 Session 队列，转到本队列保序）

    func sessionDidBecomeReady(_ session: Session, peerId: Data, peerName: String) {
        queue.async {
            guard self.session === session else { return }
            self.peerIdHex = Proto.hex(peerId)
            self.peerName = peerName
            self.onSessionState?("已连接 \(peerName)，等待数据")
            self.onLog?("已与 \(peerName) 建立加密会话（接收端）")
        }
    }

    func session(_ session: Session, didReceiveFrame type: FrameType, body: Data) {
        queue.async {
            guard self.session === session else { return }
            self.handleFrame(type: type, body: body)
        }
    }

    func session(_ session: Session, didClose error: SessionError?) {
        queue.async {
            guard self.session === session else { return }
            self.closeActive(keepFile: true)
            self.active = nil
            self.session = nil
            self.onReceiveProgress?(nil)
            self.peerName = ""
            if let error = error {
                self.onLog?("接收会话结束：\(error)")
                self.onSessionState?("连接已断开：\(error)")
            } else {
                self.onLog?("接收会话正常结束")
                self.onSessionState?("等待连接")
            }
        }
    }

    // MARK: - 帧分发

    private func handleFrame(type: FrameType, body: Data) {
        do {
            switch type {
            case .query:
                try handleQuery(body: body)
            case .putBegin:
                try handlePutBegin(body: body)
            case .data:
                try handleData(body: body)
            case .putEnd:
                try handlePutEnd(body: body)
            case .stats:
                // 仅用于发送端 UI，接收端忽略。
                break
            default:
                onLog?("接收端忽略帧：\(type.debugName)")
            }
        } catch {
            onLog?("处理 \(type.debugName) 失败：\(error)")
            switch type {
            case .query:
                session?.close(.protocolError("QUERY 解析失败"))
            case .putBegin, .data, .putEnd:
                closeActive(keepFile: true)
                active = nil
                sendPutFail(code: .protocolError, message: "\(error)")
            default:
                break
            }
        }
    }

    // MARK: - QUERY

    private func handleQuery(body: Data) throws {
        var reader = ByteReader(body)
        let rawCount = try reader.u32()
        let count = Int(rawCount)
        guard count >= 1, count <= Proto.maxQueryCount else {
            throw ProtoError.protocolViolation("QUERY 数量越界：\(count)")
        }
        var ids: [ContentId] = []
        ids.reserveCapacity(count)
        for _ in 0..<count {
            let raw = try reader.bytes(Proto.contentIdLength)
            guard let id = ContentId(raw: raw) else {
                throw ProtoError.protocolViolation("内容指纹长度错误")
            }
            ids.append(id)
        }

        let records = try store.contentRecords(ids: ids)

        var mediaIdentifiers: [String] = []
        for id in ids {
            if let record = records[id], let mediaId = record.mediaId, !mediaId.isEmpty {
                mediaIdentifiers.append(mediaId)
            }
        }
        let existingAssets = library.existingLocalIdentifiers(mediaIdentifiers)

        var bits = Data(repeating: 0, count: (count + 7) / 8)
        for (index, id) in ids.enumerated() {
            guard let record = records[id] else { continue }
            var present = true
            if let mediaId = record.mediaId, !mediaId.isEmpty {
                present = existingAssets.contains(mediaId)
                if !present {
                    // 索引里的照片已被用户删除，清理过期记录。
                    try? store.deleteContent(id: id)
                }
            } else if let path = record.path, !path.isEmpty {
                present = FileManager.default.fileExists(atPath: path)
                if !present {
                    try? store.deleteContent(id: id)
                }
            }
            if present {
                bits[index / 8] = bits[index / 8] | UInt8(1 << (index % 8))
            }
        }

        let writer = ByteWriter(capacity: 8 + bits.count)
        writer.u32(UInt32(count))
        writer.raw(bits)
        onLog?("QUERY \(count) 项，命中 \(bits.reduce(0) { $0 + Int($1.nonzeroBitCount) }) 项")
        session?.send(.queryResult, body: writer.data)
    }

    // MARK: - PUT_BEGIN

    private func handlePutBegin(body: Data) throws {
        var reader = ByteReader(body)
        let rawId = try reader.bytes(Proto.contentIdLength)
        guard let contentId = ContentId(raw: rawId) else {
            throw ProtoError.protocolViolation("PUT_BEGIN 指纹长度错误")
        }
        let declaredRaw = try reader.u64()
        guard declaredRaw <= UInt64(Int64.max) else {
            throw ProtoError.protocolViolation("PUT_BEGIN 声明长度过大")
        }
        let declaredSize = Int64(declaredRaw)
        let mimeType = try reader.string()
        let filename = try reader.string()
        let capturedMs = try reader.i64()
        let deviceName = try reader.string()

        // 上一条未完成的传输：保留 .part，只关闭句柄。
        closeActive(keepFile: true)
        active = nil

        // §7.1 步骤 1：幂等
        let existingRecord = try store.contentRecord(id: contentId)
        if let record = existingRecord, isContentAvailable(record) {
            // 上一次可能已写相册但没来得及删除 .part / journal，这里顺手清理。
            let stalePart = partsDirectory.appendingPathComponent(contentId.hex + Proto.partSuffix)
            try? FileManager.default.removeItem(at: stalePart)
            try? store.deleteJournal(id: contentId)
            onLog?("内容已完整持有，直接回 PUT_ACK（幂等）")
            sendPutAck()
            return
        } else if existingRecord != nil {
            // 记录在但文件已不在，清掉过期索引后重新接收。
            try? store.deleteContent(id: contentId)
        }

        let fileManager = FileManager.default
        try fileManager.createDirectory(at: partsDirectory, withIntermediateDirectories: true, attributes: nil)
        let partURL = partsDirectory.appendingPathComponent(contentId.hex + Proto.partSuffix)

        if !fileManager.fileExists(atPath: partURL.path) {
            guard fileManager.createFile(atPath: partURL.path, contents: nil, attributes: nil) else {
                sendPutFail(code: .ioError, message: "无法创建 .part 文件")
                return
            }
        }

        // 唯一可信的偏移来源：.part 文件实际长度（§7.5）。
        var offset = fileLength(at: partURL)
        if offset > declaredSize {
            // 对端换了文件或本地残留异常：宁可重传。
            try? fileManager.removeItem(at: partURL)
            guard fileManager.createFile(atPath: partURL.path, contents: nil, attributes: nil) else {
                sendPutFail(code: .ioError, message: "无法重建 .part 文件")
                return
            }
            offset = 0
        }

        guard let handle = try? FileHandle(forWritingTo: partURL) else {
            sendPutFail(code: .ioError, message: "无法打开 .part 文件")
            return
        }
        do {
            _ = try handle.seekToEnd()
        } catch {
            try? handle.close()
            sendPutFail(code: .ioError, message: "无法定位 .part 末尾")
            return
        }

        let transfer = ActiveTransfer(
            contentId: contentId,
            declaredSize: declaredSize,
            filename: filename,
            mimeType: mimeType,
            deviceName: deviceName,
            capturedMs: capturedMs,
            partURL: partURL,
            handle: handle,
            offset: offset
        )
        active = transfer

        let now = Proto.nowMs()
        try store.upsertJournal(JournalRecord(
            contentId: contentId,
            device: peerName,
            name: filename,
            size: declaredSize,
            received: offset,
            startedAt: now,
            updatedAt: now
        ))

        onReceiveProgress?(ReceiveProgress(
            contentId: contentId,
            filename: filename,
            received: offset,
            total: declaredSize,
            peerName: peerName
        ))
        onLog?("开始接收 \(filename)，大小 \(declaredSize)，从偏移 \(offset) 继续")

        let writer = ByteWriter(capacity: 8)
        writer.u64(UInt64(offset))
        session?.send(.putResume, body: writer.data)
    }

    // MARK: - DATA

    private func handleData(body: Data) throws {
        guard let transfer = active else {
            sendPutFail(code: .protocolError, message: "没有进行中的传输")
            return
        }

        var reader = ByteReader(body)
        let seq = try reader.u64()
        let rawLength = try reader.u32()
        let length = Int(rawLength)
        guard length >= 1, length <= Proto.dataChunkSize else {
            throw ProtoError.protocolViolation("DATA 长度越界：\(length)")
        }
        let bytes = try reader.bytes(length)

        guard Int64(bitPattern: seq) == transfer.offset else {
            // §7.2：偏移不连续 → PUT_FAIL{8} 并丢弃 .part。
            let expected = transfer.offset
            closeActive(keepFile: false)
            active = nil
            sendPutFail(code: .protocolError, message: "DATA 偏移不连续（期望 \(expected)，收到 \(seq)）")
            return
        }

        guard transfer.offset + Int64(length) <= transfer.declaredSize else {
            closeActive(keepFile: false)
            active = nil
            sendPutFail(code: .protocolError, message: "接收字节数超过声明长度")
            return
        }

        guard let handle = transfer.handle else {
            closeActive(keepFile: true)
            active = nil
            sendPutFail(code: .ioError, message: ".part 文件句柄已关闭")
            return
        }

        do {
            try handle.write(contentsOf: bytes)
        } catch {
            closeActive(keepFile: true)
            active = nil
            sendPutFail(code: .ioError, message: "写入 .part 失败：\(error.localizedDescription)")
            return
        }

        transfer.offset += Int64(length)
        let now = Proto.nowMs()
        if now - transfer.lastJournalUpdate > 1000 {
            transfer.lastJournalUpdate = now
            try? store.updateJournalProgress(id: transfer.contentId, received: transfer.offset)
            onReceiveProgress?(ReceiveProgress(
                contentId: transfer.contentId,
                filename: transfer.filename,
                received: transfer.offset,
                total: transfer.declaredSize,
                peerName: peerName
            ))
        }
    }

    // MARK: - PUT_END

    private func handlePutEnd(body: Data) throws {
        guard let transfer = active else {
            sendPutFail(code: .protocolError, message: "没有进行中的传输")
            return
        }

        var reader = ByteReader(body)
        let rawId = try reader.bytes(Proto.contentIdLength)
        guard let announced = ContentId(raw: rawId), announced == transfer.contentId else {
            closeActive(keepFile: false)
            active = nil
            try? store.deleteJournal(id: transfer.contentId)
            sendPutFail(code: .protocolError, message: "PUT_END 指纹与 PUT_BEGIN 不一致")
            return
        }

        active = nil
        try? transfer.handle?.close()
        transfer.handle = nil
        let partURL = transfer.partURL

        // §7.3 步骤 1：长度必须与声明一致。
        let actualSize = fileLength(at: partURL)
        guard actualSize == transfer.declaredSize else {
            try? FileManager.default.removeItem(at: partURL)
            try? store.deleteJournal(id: transfer.contentId)
            sendPutFail(code: .protocolError, message: "文件长度 \(actualSize) 与声明的 \(transfer.declaredSize) 不一致")
            return
        }

        // §7.3 步骤 2：流式重算 crc32 / crc32c / size。
        let actualId: ContentId
        do {
            actualId = try ContentFingerprint.computeFile(at: partURL)
        } catch {
            try? store.deleteJournal(id: transfer.contentId)
            sendPutFail(code: .ioError, message: "校验读取失败：\(error.localizedDescription)")
            return
        }
        guard actualId == transfer.contentId else {
            try? FileManager.default.removeItem(at: partURL)
            try? store.deleteJournal(id: transfer.contentId)
            onLog?("指纹校验失败：期望 \(transfer.contentId.hex)，实际 \(actualId.hex)")
            sendPutFail(code: .contentMismatch, message: "内容指纹不匹配")
            return
        }

        // §7.3 步骤 3：空间检查（保留 .part）。
        if availableBytes() < Proto.freeSpaceReserve {
            sendPutFail(code: .noSpace, message: "剩余空间不足 2 GiB，请清理后重试")
            return
        }

        // 提交前复检：幂等，避免并发/重放写第二份。
        if let record = try store.contentRecord(id: transfer.contentId), isContentAvailable(record) {
            try? FileManager.default.removeItem(at: partURL)
            try? store.deleteJournal(id: transfer.contentId)
            sendPutAck()
            return
        }

        // §7.3 步骤 4：落盘到系统相册。
        let filename = Proto.ensuringExtension(transfer.filename, mime: transfer.mimeType)
        let mediaId: String
        do {
            mediaId = try library.saveToPhotoLibrary(
                fileURL: partURL,
                filename: filename,
                mimeType: transfer.mimeType,
                capturedMs: transfer.capturedMs
            )
        } catch {
            // 保留 .part 供 PUT_RESUME 续传。
            onLog?("写入系统相册失败：\(error)")
            if let libraryError = error as? LibraryError {
                switch libraryError {
                case .permissionDenied:
                    sendPutFail(code: .permissionDenied, message: "接收端没有“添加到相册”权限")
                default:
                    sendPutFail(code: .ioError, message: "写入系统相册失败：\(libraryError.description)")
                }
            } else {
                sendPutFail(code: .ioError, message: "写入系统相册失败：\(error.localizedDescription)")
            }
            return
        }

        let origin = peerIdHex.isEmpty ? "received" : peerIdHex
        do {
            let inserted = try store.insertContent(
                id: transfer.contentId,
                size: actualSize,
                mediaId: mediaId.isEmpty ? nil : mediaId,
                path: nil,
                captured: transfer.capturedMs,
                origin: origin
            )
            if !inserted {
                onLog?("content 索引已存在（并发去重），未重复记录")
            }
        } catch {
            // 照片已经写入相册；索引失败不应让发送端重传（那会真的产生第二份）。
            onLog?("写入 content 索引失败（照片已保存，索引待下次扫描重建）：\(error)")
        }

        try? FileManager.default.removeItem(at: partURL)
        try? store.deleteJournal(id: transfer.contentId)
        onReceiveProgress?(nil)

        // 收到的照片也进入本机发送索引；对端显然已有该内容，标记 present 避免回传。
        if !mediaId.isEmpty, let metadata = library.metadata(forAssetId: mediaId) {
            if (try? store.outgoingRecord(assetId: mediaId)) == nil {
                try? store.upsertAssets([AssetSeed(assetId: mediaId, size: metadata.size, mtime: metadata.mtimeSeconds)])
                try? store.setContentId(
                    assetId: mediaId,
                    contentId: transfer.contentId,
                    stagedPath: nil,
                    state: .present
                )
                try? store.updateOutgoingSize(assetId: mediaId, size: actualSize)
            }
        }

        onReceivedFile?(filename, actualSize)
        onLog?("已保存 \(filename)（\(actualSize) 字节）到系统相册")
        sendPutAck()
    }

    // MARK: - 辅助

    private func sendPutAck() {
        let writer = ByteWriter(capacity: 3)
        writer.u8(1)
        try? writer.string("")
        session?.send(.putACK, body: writer.data)
    }

    private func sendPutFail(code: FailCode, message: String) {
        let writer = ByteWriter(capacity: 64)
        writer.u16(code.rawValue)
        do {
            try writer.string(message)
        } catch {
            try? writer.string(code.defaultMessage)
        }
        session?.send(.putFail, body: writer.data)
    }

    private func closeActive(keepFile: Bool) {
        guard let transfer = active else { return }
        try? transfer.handle?.close()
        transfer.handle = nil
        if !keepFile {
            try? FileManager.default.removeItem(at: transfer.partURL)
            try? store.deleteJournal(id: transfer.contentId)
        }
    }

    private func fileLength(at url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        if let number = attributes?[.size] as? NSNumber {
            return number.int64Value
        }
        return 0
    }

    private func availableBytes() -> Int64 {
        let values = try? partsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let capacity = values?.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        return Int64.max
    }

    private func isContentAvailable(_ record: ContentRecord) -> Bool {
        if let mediaId = record.mediaId, !mediaId.isEmpty {
            return !library.existingLocalIdentifiers([mediaId]).isEmpty
        }
        if let path = record.path, !path.isEmpty {
            return FileManager.default.fileExists(atPath: path)
        }
        // 没有可核实的句柄：保守地视为已持有，避免重复写入。
        return true
    }
}
