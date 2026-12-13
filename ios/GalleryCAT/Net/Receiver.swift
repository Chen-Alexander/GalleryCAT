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
    private let pairsDirectory: URL

    /// 配对资源只到了一条时，超过这个时间就把它按普通文件入库，避免永远悬空。
    private static let livePairExpiryMs: Int64 = 10 * 60 * 1000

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
        let pairRole: PairRole
        let pairGroup: String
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
            offset: Int64,
            pairRole: PairRole,
            pairGroup: String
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
            self.pairRole = pairRole
            self.pairGroup = pairGroup
            self.startedAt = Proto.nowMs()
            self.lastJournalUpdate = 0
        }
    }

    init(store: Store, library: Library = Library.shared) {
        self.store = store
        self.library = library
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.partsDirectory = support.appendingPathComponent(Proto.partsDirectoryName, isDirectory: true)
        self.pairsDirectory = support.appendingPathComponent(Proto.pairsDirectoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: self.partsDirectory, withIntermediateDirectories: true, attributes: nil)
        try? FileManager.default.createDirectory(at: self.pairsDirectory, withIntermediateDirectories: true, attributes: nil)
        // App 启动时先兜底清理上次遗留的配对暂存（只到一条且已超过 10 分钟）。
        queue.async { [weak self] in
            self?.expireStaleLivePairs()
        }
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
            // 新会话开始时顺手清一次悬空的配对暂存，避免上次中断留下永久占位。
            self.expireStaleLivePairs()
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
        // §7.1 v1.1 可选尾部：老发送端没有这两个字段，读不到就按普通文件处理。
        let pair = Proto.readPairTrailer(&reader)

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
            offset: offset,
            pairRole: pair.role,
            pairGroup: pair.group
        )
        active = transfer
        if pair.role.isPaired {
            onLog?("收到配对资源：\(pair.role == PairRole.companion ? "视频" : "照片")，组 \(pair.group)")
        }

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

        // §7.3 步骤 4：落盘。配对资源（role=1/2）先暂存、齐了再合成 Live Photo。
        if transfer.pairRole != PairRole.none {
            finishPairedTransfer(transfer, partURL: partURL, actualSize: actualSize)
            return
        }
        commitSingleFile(transfer, partURL: partURL, actualSize: actualSize)
    }

    /// role=0 的普通文件：直接写入系统相册并登记 content。
    private func commitSingleFile(_ transfer: ActiveTransfer, partURL: URL, actualSize: Int64) {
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
        if !mediaId.isEmpty {
            registerReceivedContent(assetId: mediaId, contentId: transfer.contentId, size: actualSize)
        }

        onReceivedFile?(filename, actualSize)
        onLog?("已保存 \(filename)（\(actualSize) 字节）到系统相册")
        sendPutAck()
    }

    /// 收到的内容标记为「本机已持有」，避免下一轮同步又发回给对端。
    private func registerReceivedContent(assetId: String, contentId: ContentId, size: Int64) {
        guard let metadata = library.metadata(forAssetId: assetId) else {
            onLog?("无法读取刚入库资源的元数据，暂不写入发送索引：\(assetId)")
            return
        }
        if (try? store.outgoingRecord(assetId: assetId)) != nil { return }
        do {
            try store.upsertAssets([AssetSeed(assetId: assetId, size: metadata.size, mtime: metadata.mtimeSeconds)])
            try store.setContentId(assetId: assetId, contentId: contentId, stagedPath: nil, state: .present)
            try store.updateOutgoingSize(assetId: assetId, size: size)
        } catch {
            onLog?("写入发送索引失败（内容已入库）：\(error)")
        }
    }

    // MARK: - 配对资源（Live Photo）

    /// role=1/2 的提交：先落到配对暂存目录并记入 live_pairs，两条齐了再合成 Live Photo。
    /// 任何一步失败都退化为「按普通文件入库」，绝不丢文件、也不阻断后续传输。
    private func finishPairedTransfer(_ transfer: ActiveTransfer, partURL: URL, actualSize: Int64) {
        guard !transfer.pairGroup.isEmpty else {
            // readPairTrailer 已经拦过，这里再保一层。
            commitSingleFile(transfer, partURL: partURL, actualSize: actualSize)
            return
        }

        guard let stagedURL = stagePairFile(
            partURL: partURL,
            groupId: transfer.pairGroup,
            role: transfer.pairRole,
            filename: transfer.filename,
            mimeType: transfer.mimeType
        ) else {
            onLog?("配对资源暂存失败，改为按普通文件入库：\(transfer.filename)")
            commitSingleFile(transfer, partURL: partURL, actualSize: actualSize)
            return
        }

        guard let record = recordPairComponent(groupId: transfer.pairGroup, role: transfer.pairRole, url: stagedURL) else {
            onLog?("配对暂存记录失败，改为按普通文件入库：\(transfer.filename)")
            commitSingleFile(transfer, partURL: stagedURL, actualSize: actualSize)
            return
        }

        try? store.deleteJournal(id: transfer.contentId)
        onReceiveProgress?(nil)

        // 每次收到配对资源都顺手清理一次超时未完成的记录（跳过当前组，让迟到的另一条仍能合成）。
        expireStaleLivePairs(excludingGroupId: transfer.pairGroup)

        guard let stillPath = record.stillPath, let videoPath = record.videoPath else {
            onLog?("已暂存配对资源（\(transfer.pairRole == PairRole.companion ? "视频" : "照片")），等待同组另一条")
            sendPutAck()
            return
        }

        let fileManager = FileManager.default
        let stillExists = fileManager.fileExists(atPath: stillPath)
        let videoExists = fileManager.fileExists(atPath: videoPath)
        guard stillExists && videoExists else {
            // 另一条的文件已经不在：只保留仍然存在的那一条，等超时兜底。
            try? store.updateLivePairPaths(
                groupId: record.groupId,
                stillPath: stillExists ? stillPath : nil,
                videoPath: videoExists ? videoPath : nil
            )
            onLog?("配对资源缺少另一条文件，已保留实际存在的那一条")
            sendPutAck()
            return
        }

        if composeLivePhoto(groupId: record.groupId, stillPath: stillPath, videoPath: videoPath, capturedMs: transfer.capturedMs) {
            sendPutAck()
            return
        }

        onLog?("Live Photo 合成失败，改为照片与视频分别入库")
        if savePairSeparately(groupId: record.groupId, stillPath: stillPath, videoPath: videoPath, capturedMs: transfer.capturedMs) {
            sendPutAck()
            return
        }
        // 两条文件都还在，等下次触发（新配对资源到达 / 重启 / 超时清扫）再试。
        sendPutFail(code: .ioError, message: "配对资源已收到但入库失败，稍后重试")
    }

    /// 把校验通过的 `.part` 移进配对暂存目录。
    /// 目录布局：`GalleryCAT/Pairs/<sha256(group)>/still|video/<原始文件名>`，
    /// 最后一层直接用原始文件名，合成时才能把它原样写进 Photos。
    private func stagePairFile(partURL: URL, groupId: String, role: PairRole, filename: String, mimeType: String) -> URL? {
        let fileManager = FileManager.default
        let directory = pairStagingDirectory(groupId: groupId, role: role)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: nil)
        } catch {
            onLog?("创建配对暂存目录失败：\(error)")
            return nil
        }
        // 同一角色只保留最新一份，避免重传在同一目录里堆积文件。
        if let existing = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
            for url in existing {
                try? fileManager.removeItem(at: url)
            }
        }

        var name = Proto.sanitizeFileName(filename)
        var ext = Proto.fileExtension(forMime: mimeType)
        if ext == "bin" {
            ext = role == PairRole.companion ? "mov" : "jpg"
        }
        let currentExt = (name as NSString).pathExtension
        if currentExt.isEmpty {
            name += "." + ext
        } else if currentExt.lowercased() == "bin" {
            name = (name as NSString).deletingPathExtension + "." + ext
        }

        let destination = directory.appendingPathComponent(name)
        do {
            try fileManager.moveItem(at: partURL, to: destination)
        } catch {
            do {
                try fileManager.copyItem(at: partURL, to: destination)
                try? fileManager.removeItem(at: partURL)
            } catch {
                onLog?("配对资源暂存失败：\(error)")
                return nil
            }
        }
        return destination
    }

    private func pairStagingDirectory(groupId: String, role: PairRole) -> URL {
        let groupHash = CryptoBox.sha256Hex(groupId)
        let roleName = role == PairRole.companion ? "video" : "still"
        return pairsDirectory
            .appendingPathComponent(groupHash, isDirectory: true)
            .appendingPathComponent(roleName, isDirectory: true)
    }

    private func recordPairComponent(groupId: String, role: PairRole, url: URL) -> LivePairRecord? {
        do {
            return try store.recordLivePairComponent(groupId: groupId, isVideo: role == PairRole.companion, path: url.path)
        } catch {
            onLog?("记录配对暂存状态失败：\(error)")
            return nil
        }
    }

    /// 合成 Live Photo，并把照片与视频两个内容指纹都索引到同一个 localIdentifier。
    /// - Returns: true 表示已成功入库（暂存文件与 live_pairs 行都已清理）。
    @discardableResult
    private func composeLivePhoto(groupId: String, stillPath: String, videoPath: String, capturedMs: Int64) -> Bool {
        let stillURL = URL(fileURLWithPath: stillPath)
        let videoURL = URL(fileURLWithPath: videoPath)
        let origin = peerIdHex.isEmpty ? "received" : peerIdHex

        // 崩溃恢复：上一次可能已经合成并写好了 content，只是没来得及清理暂存。
        // 这种情况直接清暂存，绝不重复创建第二个 Live Photo。
        let stillId = contentId(forFileAt: stillURL)
        let videoId = contentId(forFileAt: videoURL)
        if let stillId = stillId, let videoId = videoId,
           let stillRecord = try? store.contentRecord(id: stillId),
           let videoRecord = try? store.contentRecord(id: videoId),
           isContentAvailable(stillRecord), isContentAvailable(videoRecord) {
            onLog?("配对内容已完整持有，跳过重复合成")
            cleanupLivePair(groupId: groupId, stillPath: stillPath, videoPath: videoPath)
            return true
        }

        let mediaId: String
        do {
            mediaId = try library.saveLivePhoto(stillURL: stillURL, videoURL: videoURL, capturedMs: capturedMs)
        } catch {
            onLog?("合成 Live Photo 失败：\(error)")
            return false
        }

        let indexedMediaId: String? = mediaId.isEmpty ? nil : mediaId
        if indexedMediaId == nil {
            onLog?("Live Photo 已写入相册但拿不到 localIdentifier：内容指纹无法关联到相册资源")
        }
        let stillSize = fileLength(at: stillURL)
        let videoSize = fileLength(at: videoURL)
        insertPairedContent(id: stillId, fileURL: stillURL, mediaId: indexedMediaId, capturedMs: capturedMs, origin: origin)
        insertPairedContent(id: videoId, fileURL: videoURL, mediaId: indexedMediaId, capturedMs: capturedMs, origin: origin)

        if let mediaId = indexedMediaId, let stillId = stillId {
            registerReceivedContent(assetId: mediaId, contentId: stillId, size: stillSize)
        }
        if let mediaId = indexedMediaId, let videoId = videoId {
            // 配对视频用合成主键进入发送索引，与 scanLibrary 的枚举结果一致，不会再次发回给对端。
            registerReceivedContent(
                assetId: Library.pairedVideoAssetId(for: mediaId),
                contentId: videoId,
                size: videoSize
            )
        }

        onReceivedFile?(stillURL.lastPathComponent, stillSize)
        onReceivedFile?(videoURL.lastPathComponent, videoSize)
        onLog?("已合成 Live Photo（照片 + 配对视频），两个内容指纹都指向同一个相册资源")
        cleanupLivePair(groupId: groupId, stillPath: stillPath, videoPath: videoPath)
        return true
    }

    private func insertPairedContent(id: ContentId?, fileURL: URL, mediaId: String?, capturedMs: Int64, origin: String) {
        guard let id = id else {
            onLog?("配对资源指纹重算失败，本次不写 content 索引：\(fileURL.lastPathComponent)")
            return
        }
        let size = id.sizeInt64 ?? fileLength(at: fileURL)
        do {
            let inserted = try store.insertContent(
                id: id,
                size: size,
                mediaId: mediaId,
                path: nil,
                captured: capturedMs,
                origin: origin
            )
            if !inserted, let mediaId = mediaId {
                // 旧记录可能指向已被用户删除的资源：改指向刚合成的这个 Live Photo。
                try store.updateContentMediaId(id: id, mediaId: mediaId, path: nil)
            }
        } catch {
            onLog?("写入配对内容的 content 索引失败：\(error)")
        }
    }

    /// 合成失败时的兜底：照片与视频分别按普通资源入库（两个文件都不丢）。
    /// - Returns: true 表示两个文件都成功入库。
    @discardableResult
    private func savePairSeparately(groupId: String, stillPath: String, videoPath: String, capturedMs: Int64) -> Bool {
        let stillURL = URL(fileURLWithPath: stillPath)
        let videoURL = URL(fileURLWithPath: videoPath)
        let stillSaved = saveOrphanPairFile(
            fileURL: stillURL,
            mimeType: Library.mimeType(filename: stillURL.lastPathComponent, fallback: "image/jpeg"),
            capturedMs: capturedMs
        )
        let videoSaved = saveOrphanPairFile(
            fileURL: videoURL,
            mimeType: Library.mimeType(filename: videoURL.lastPathComponent, fallback: "video/quicktime"),
            capturedMs: capturedMs
        )

        if stillSaved && videoSaved {
            try? store.deleteLivePair(groupId: groupId)
            removePairGroupDirectory(groupId: groupId)
            onLog?("配对资源已分别作为照片与视频入库（合成失败兜底）")
            return true
        }

        // 只清掉已成功入库的那一列，失败的文件留着等下次重试。
        try? store.updateLivePairPaths(
            groupId: groupId,
            stillPath: stillSaved ? nil : stillPath,
            videoPath: videoSaved ? nil : videoPath
        )
        if stillSaved {
            try? FileManager.default.removeItem(at: stillURL)
        }
        if videoSaved {
            try? FileManager.default.removeItem(at: videoURL)
        }
        onLog?("配对资源兜底入库只成功了一部分（照片 \(stillSaved ? "成功" : "失败")，视频 \(videoSaved ? "成功" : "失败")）")
        return false
    }

    private func saveOrphanPairFile(fileURL: URL, mimeType: String, capturedMs: Int64) -> Bool {
        let filename = Proto.ensuringExtension(fileURL.lastPathComponent, mime: mimeType)
        let size = fileLength(at: fileURL)
        do {
            let mediaId = try library.saveToPhotoLibrary(
                fileURL: fileURL,
                filename: filename,
                mimeType: mimeType,
                capturedMs: capturedMs
            )
            if let contentId = contentId(forFileAt: fileURL) {
                let origin = peerIdHex.isEmpty ? "received" : peerIdHex
                do {
                    let inserted = try store.insertContent(
                        id: contentId,
                        size: contentId.sizeInt64 ?? size,
                        mediaId: mediaId.isEmpty ? nil : mediaId,
                        path: nil,
                        captured: capturedMs,
                        origin: origin
                    )
                    if !inserted, !mediaId.isEmpty {
                        try store.updateContentMediaId(id: contentId, mediaId: mediaId, path: nil)
                    }
                } catch {
                    onLog?("写入兜底内容的 content 索引失败：\(error)")
                }
                if !mediaId.isEmpty {
                    registerReceivedContent(assetId: mediaId, contentId: contentId, size: contentId.sizeInt64 ?? size)
                }
            }
            onReceivedFile?(filename, size)
            onLog?("已按普通文件入库：\(filename)")
            return true
        } catch {
            onLog?("兜底入库失败（\(filename)）：\(error)")
            return false
        }
    }

    private func contentId(forFileAt url: URL) -> ContentId? {
        do {
            return try ContentFingerprint.computeFile(at: url)
        } catch {
            onLog?("重算配对资源指纹失败（\(url.lastPathComponent)）：\(error)")
            return nil
        }
    }

    private func cleanupLivePair(groupId: String, stillPath: String?, videoPath: String?) {
        let fileManager = FileManager.default
        if let stillPath = stillPath {
            try? fileManager.removeItem(atPath: stillPath)
        }
        if let videoPath = videoPath {
            try? fileManager.removeItem(atPath: videoPath)
        }
        try? store.deleteLivePair(groupId: groupId)
        removePairGroupDirectory(groupId: groupId)
    }

    private func removePairGroupDirectory(groupId: String) {
        let directory = pairsDirectory.appendingPathComponent(CryptoBox.sha256Hex(groupId), isDirectory: true)
        try? FileManager.default.removeItem(at: directory)
    }

    /// 清理超过 10 分钟仍未完成的配对记录：
    /// - 只到一条 → 把已到的按普通文件入库并清行，避免永远悬空；
    /// - 两条都在 → 说明之前合成失败过，这里再试一次（先合成，不行再分别入库）；
    /// - 文件都不在了 → 直接清掉悬空记录。
    /// - Parameter excludingGroupId: 正在处理的组，不参与本次清扫（让迟到的另一条仍能合成）。
    private func expireStaleLivePairs(excludingGroupId: String? = nil) {
        let cutoff = Proto.nowMs() - Receiver.livePairExpiryMs
        let rows: [LivePairRecord]
        do {
            rows = try store.livePairRecords(createdAtBefore: cutoff)
        } catch {
            onLog?("读取配对暂存记录失败：\(error)")
            return
        }
        if rows.isEmpty { return }

        let fileManager = FileManager.default
        for row in rows {
            if let excluding = excludingGroupId, row.groupId == excluding { continue }
            let stillExists = row.stillPath.map { fileManager.fileExists(atPath: $0) } ?? false
            let videoExists = row.videoPath.map { fileManager.fileExists(atPath: $0) } ?? false

            if stillExists && videoExists, let stillPath = row.stillPath, let videoPath = row.videoPath {
                onLog?("重试超过 10 分钟仍未完成的 Live Photo 合成")
                if composeLivePhoto(groupId: row.groupId, stillPath: stillPath, videoPath: videoPath, capturedMs: 0) {
                    continue
                }
                _ = savePairSeparately(groupId: row.groupId, stillPath: stillPath, videoPath: videoPath, capturedMs: 0)
                continue
            }

            if !stillExists && !videoExists {
                try? store.deleteLivePair(groupId: row.groupId)
                removePairGroupDirectory(groupId: row.groupId)
                continue
            }

            let singlePath: String
            if stillExists {
                singlePath = row.stillPath ?? ""
            } else {
                singlePath = row.videoPath ?? ""
            }
            let singleURL = URL(fileURLWithPath: singlePath)
            let mime = stillExists
                ? Library.mimeType(filename: singleURL.lastPathComponent, fallback: "image/jpeg")
                : Library.mimeType(filename: singleURL.lastPathComponent, fallback: "video/quicktime")
            onLog?("配对资源超过 10 分钟只有一条，按普通文件入库：\(singleURL.lastPathComponent)")
            if saveOrphanPairFile(fileURL: singleURL, mimeType: mime, capturedMs: 0) {
                try? fileManager.removeItem(at: singleURL)
                try? store.deleteLivePair(groupId: row.groupId)
                removePairGroupDirectory(groupId: row.groupId)
            }
        }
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
