// Proto.swift
// 职责：定义 GalleryCAT 协议 v1 的帧类型、错误码、公共常量，以及大端字节读写工具。
//        本文件是协议字面量（帧号、长度、上限、标签字符串）在 iOS 端的唯一事实源。

import Foundation

// MARK: - 帧类型（PROTOCOL.md §4）

enum FrameType: UInt8 {
    case hello       = 0x01
    case challenge   = 0x02
    case auth        = 0x03
    case authOK      = 0x04
    case authFail    = 0x05
    case query       = 0x10
    case queryResult = 0x11
    case putBegin    = 0x12
    case putResume   = 0x13
    case data        = 0x14
    case putEnd      = 0x15
    case putACK      = 0x16
    case putFail     = 0x17
    case ping        = 0x20
    case pong        = 0x21
    case stats       = 0x30
    case bye         = 0x7F

    /// 握手阶段的帧（以及 BYE）明文传输；其余帧在 AUTH_OK 之后加密。
    var isPlaintext: Bool {
        switch self {
        case .hello, .challenge, .auth, .authOK, .authFail, .bye:
            return true
        default:
            return false
        }
    }

    var debugName: String {
        switch self {
        case .hello: return "HELLO"
        case .challenge: return "CHALLENGE"
        case .auth: return "AUTH"
        case .authOK: return "AUTH_OK"
        case .authFail: return "AUTH_FAIL"
        case .query: return "QUERY"
        case .queryResult: return "QUERY_RESULT"
        case .putBegin: return "PUT_BEGIN"
        case .putResume: return "PUT_RESUME"
        case .data: return "DATA"
        case .putEnd: return "PUT_END"
        case .putACK: return "PUT_ACK"
        case .putFail: return "PUT_FAIL"
        case .ping: return "PING"
        case .pong: return "PONG"
        case .stats: return "STATS"
        case .bye: return "BYE"
        }
    }
}

// MARK: - 错误码（PROTOCOL.md §7.4）

enum FailCode: UInt16 {
    case versionUnsupported = 1
    case authFailed         = 2
    case contentMismatch    = 3
    case noSpace            = 4
    case ioError            = 5
    case permissionDenied   = 6
    case busy               = 7
    case protocolError      = 8

    var defaultMessage: String {
        switch self {
        case .versionUnsupported: return "协议版本不支持"
        case .authFailed: return "认证失败"
        case .contentMismatch: return "内容指纹不匹配"
        case .noSpace: return "接收端存储空间不足"
        case .ioError: return "读写错误"
        case .permissionDenied: return "权限不足"
        case .busy: return "接收端忙"
        case .protocolError: return "协议错误"
        }
    }
}

// MARK: - 配对资源角色（PROTOCOL.md §7.1 尾部字段）

/// `PUT_BEGIN` 尾部追加的配对角色（v1.1，可选字段）。
/// 同一个 Live Photo 的照片与配对视频共享同一个 `pairGroup`，接收端据此把两条配对起来；
/// 不认识这两个字段的老版本读到 `devName` 就停下，尾部字节按帧长丢弃。
enum PairRole: UInt16 {
    case none      = 0
    case main      = 1
    case companion = 2

    /// 未知取值一律当普通文件，避免将来新增角色时老代码误判。
    static func parse(_ raw: UInt16) -> PairRole {
        return PairRole(rawValue: raw) ?? PairRole.none
    }

    var isPaired: Bool {
        return self != PairRole.none
    }
}

/// `PUT_BEGIN` 尾部的配对信息（role + group）。
struct PutPairTrailer {
    let role: PairRole
    let group: String

    static let none = PutPairTrailer(role: PairRole.none, group: "")
}

// MARK: - 解析错误

enum ProtoError: Error, CustomStringConvertible {
    case truncated
    case bodyTooLarge(Int)
    case stringTooLong(Int)
    case invalidUTF8
    case invalidHex
    case protocolViolation(String)

    var description: String {
        switch self {
        case .truncated:
            return "帧数据不完整"
        case .bodyTooLarge(let size):
            return "帧体积超出上限：\(size)"
        case .stringTooLong(let size):
            return "字符串超出上限：\(size)"
        case .invalidUTF8:
            return "字符串不是合法 UTF-8"
        case .invalidHex:
            return "十六进制字符串非法"
        case .protocolViolation(let message):
            return "协议错误：\(message)"
        }
    }
}

// MARK: - 协议常量

enum Proto {
    static let version: UInt16 = 1
    static let port: UInt16 = 47321
    static let serviceType: String = "_gcat._tcp"
    static let serviceDomain: String = "local."

    /// 单帧 body 上限 1 MiB；加密后最多多出 16 字节 GCM tag。
    static let maxBodyLength: Int = 1024 * 1024
    static let maxCipherBodyLength: Int = maxBodyLength + 16
    /// DATA 分块 256 KiB。
    static let dataChunkSize: Int = 256 * 1024
    /// QUERY 单批上限 512。
    static let maxQueryCount: Int = 512
    /// 内容指纹固定 16 字节（PROTOCOL.md §1.1），hex 表示为 32 字符。
    static let contentIdLength: Int = 16
    static let contentIdHexLength: Int = 32
    /// 设备 ID 固定 16 字节（HELLO / CHALLENGE / TXT 记录）。
    static let deviceIdLength: Int = 16
    /// 字符串长度上限（字节）。
    static let maxStringBytes: Int = 4096

    static let connectTimeout: TimeInterval = 10
    static let handshakeTimeout: TimeInterval = 15
    static let idleTimeout: TimeInterval = 60
    static let dataStallTimeout: TimeInterval = 30
    static let heartbeatInterval: TimeInterval = 30
    static let maxPingMisses: Int = 2

    /// PUT_END 校验通过后，要求剩余空间不少于 2 GiB。
    static let freeSpaceReserve: Int64 = 2 * 1024 * 1024 * 1024
    /// `.part` 目录名（相对 Application Support）。
    static let partsDirectoryName: String = "GalleryCAT/Parts"
    static let stagingDirectoryName: String = "GalleryCAT/Staging"
    /// 配对资源（Live Photo 的照片 / 配对视频）在合成前的暂存目录（相对 Application Support）。
    static let pairsDirectoryName: String = "GalleryCAT/Pairs"

    static let partSuffix: String = ".part"

    static func nowMs() -> Int64 {
        return Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
    }

    static func hex(_ data: Data) -> String {
        if data.isEmpty { return "" }
        var out = String()
        out.reserveCapacity(data.count * 2)
        for byte in data {
            out.append(Proto.hexDigits[Int((byte >> 4) & 0x0F)])
            out.append(Proto.hexDigits[Int(byte & 0x0F)])
        }
        return out
    }

    static func bytes(hex: String) -> Data? {
        let scalars = Array(hex.utf8)
        guard scalars.count % 2 == 0 else { return nil }
        var data = Data()
        data.reserveCapacity(scalars.count / 2)
        var index = 0
        while index < scalars.count {
            guard let high = Proto.hexValue(scalars[index]),
                  let low = Proto.hexValue(scalars[index + 1]) else {
                return nil
            }
            data.append(UInt8((high << 4) | low))
            index += 2
        }
        return data
    }

    /// 帧头：u32 len（不含 type）+ u8 type，共 5 字节。
    static let headerLength: Int = 5

    static func encodeFrame(type: FrameType, body: Data) -> Data {
        var out = Data()
        out.reserveCapacity(Proto.headerLength + body.count)
        let length = UInt32(body.count)
        out.append(UInt8((length >> 24) & 0xFF))
        out.append(UInt8((length >> 16) & 0xFF))
        out.append(UInt8((length >> 8) & 0xFF))
        out.append(UInt8(length & 0xFF))
        out.append(type.rawValue)
        out.append(body)
        return out
    }

    struct FrameHeader {
        let bodyLength: Int
        let typeByte: UInt8
    }

    /// 从接收缓冲区头部窥视帧头；不足 5 字节返回 nil。
    static func peekHeader(_ buffer: Data) -> FrameHeader? {
        guard buffer.count >= Proto.headerLength else { return nil }
        let base = buffer.startIndex
        let len = (Int(buffer[base]) << 24)
            | (Int(buffer[base + 1]) << 16)
            | (Int(buffer[base + 2]) << 8)
            | Int(buffer[base + 3])
        let type = buffer[base + 4]
        return FrameHeader(bodyLength: len, typeByte: type)
    }

    // MARK: 命名净化（PROTOCOL.md §9.1）

    /// 设备名净化：去掉 / \ : * ? " < > | 与控制字符，截断 24 字符，空则 device。
    static func sanitizeDeviceName(_ raw: String) -> String {
        let forbidden: Set<Character> = ["/", "\\", ":", "*", "?", "\"", "<", ">", "|"]
        var filtered = String()
        for character in raw {
            if forbidden.contains(character) { continue }
            if let scalar = character.unicodeScalars.first, scalar.value < 0x20 { continue }
            filtered.append(character)
            if filtered.count >= 24 { break }
        }
        let trimmed = filtered.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "device" : trimmed
    }

    /// 文件名净化：仅去掉路径分隔符、控制字符与首尾空白，保留可读的原始名称。
    static func sanitizeFileName(_ raw: String) -> String {
        var filtered = String()
        for character in raw {
            if character == "/" || character == "\\" { continue }
            if let scalar = character.unicodeScalars.first, scalar.value < 0x20 { continue }
            filtered.append(character)
            if filtered.count >= 180 { break }
        }
        let trimmed = filtered.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "file" : trimmed
    }

    /// 若文件名没有扩展名，则按 MIME 补一个，方便系统相册识别。
    static func ensuringExtension(_ filename: String, mime: String) -> String {
        let name = Proto.sanitizeFileName(filename)
        if let dot = name.lastIndex(of: "."), dot < name.index(before: name.endIndex) {
            let ext = name[name.index(after: dot)...]
            if ext.count >= 1 && ext.count <= 8 {
                return name
            }
        }
        return name + "." + Proto.fileExtension(forMime: mime)
    }

    static func fileExtension(forMime mime: String) -> String {
        let normalized = mime.lowercased().trimmingCharacters(in: .whitespaces)
        switch normalized {
        case "image/jpeg", "image/jpg": return "jpg"
        case "image/heic", "image/heic-sequence": return "heic"
        case "image/heif", "image/heif-sequence": return "heif"
        case "image/png": return "png"
        case "image/webp": return "webp"
        case "image/gif": return "gif"
        case "image/tiff": return "tiff"
        case "image/bmp": return "bmp"
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "video/3gpp": return "3gp"
        case "video/webm": return "webm"
        case "video/x-matroska": return "mkv"
        default: return "bin"
        }
    }

    static func isVideoMime(_ mime: String) -> Bool {
        return mime.lowercased().hasPrefix("video/")
    }

    private static let hexDigits: [Character] = Array("0123456789abcdef")

    private static func hexValue(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39: return UInt8(byte - 0x30)
        case 0x61...0x66: return UInt8(byte - 0x61 + 10)
        case 0x41...0x46: return UInt8(byte - 0x41 + 10)
        default: return nil
        }
    }
}

// MARK: - PUT_BEGIN 配对尾部字段（PROTOCOL.md §7.1，v1.1 可选）

extension Proto {
    /// 追加 `PUT_BEGIN` 的配对尾部字段。
    /// 发送端**总是**写（普通文件写 role=0 + 空串），让帧格式保持唯一；
    /// 组标识为空或超长时降级为普通文件，绝不因为配对信息破坏帧本身。
    static func appendPairTrailer(_ writer: ByteWriter, role: PairRole, group: String) {
        var effectiveRole = role
        let groupBytes = Data(group.utf8)
        if effectiveRole == PairRole.none || group.isEmpty || groupBytes.count > Proto.maxStringBytes {
            effectiveRole = PairRole.none
        }
        let payload = effectiveRole == PairRole.none ? Data() : groupBytes
        writer.u16(effectiveRole.rawValue)
        writer.u16(UInt16(payload.count))
        writer.raw(payload)
    }

    /// 读取 `PUT_BEGIN` 的配对尾部字段。
    /// 老发送端没有这个尾部（读完 devName 就到帧尾）→ 返回 `.none`，行为与旧版本完全一致；
    /// 任何截断或非法取值都退化为普通文件，不抛错，保证双向兼容。
    static func readPairTrailer(_ reader: inout ByteReader) -> PutPairTrailer {
        // role(u16) + groupLen(u16) 最少 4 字节；不足说明是老发送端或帧被截断。
        guard reader.remaining >= 4 else { return PutPairTrailer.none }
        let rawRole: UInt16
        let rawLength: UInt16
        do {
            rawRole = try reader.u16()
            rawLength = try reader.u16()
        } catch {
            return PutPairTrailer.none
        }
        let role = PairRole.parse(rawRole)
        guard role.isPaired else { return PutPairTrailer.none }
        let length = Int(rawLength)
        guard length > 0, length <= Proto.maxStringBytes, reader.remaining >= length else {
            return PutPairTrailer.none
        }
        let group: String
        do {
            let bytes = try reader.bytes(length)
            guard let text = String(data: bytes, encoding: .utf8), !text.isEmpty else {
                return PutPairTrailer.none
            }
            group = text
        } catch {
            return PutPairTrailer.none
        }
        return PutPairTrailer(role: role, group: group)
    }
}

// MARK: - 大端写

final class ByteWriter {
    private(set) var data: Data

    init(capacity: Int = 64) {
        data = Data()
        data.reserveCapacity(capacity)
    }

    func u8(_ value: UInt8) {
        data.append(value)
    }

    func u16(_ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    func u32(_ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    func u64(_ value: UInt64) {
        var shift = 56
        while shift >= 0 {
            data.append(UInt8((value >> UInt64(shift)) & 0xFF))
            shift -= 8
        }
    }

    func i64(_ value: Int64) {
        u64(UInt64(bitPattern: value))
    }

    func raw(_ value: Data) {
        data.append(value)
    }

    /// u16 长度 + UTF-8（长度上限 4096 字节）。
    func string(_ value: String) throws {
        let bytes = Data(value.utf8)
        guard bytes.count <= Proto.maxStringBytes else {
            throw ProtoError.stringTooLong(bytes.count)
        }
        u16(UInt16(bytes.count))
        data.append(bytes)
    }
}

// MARK: - 大端读

struct ByteReader {
    private let data: Data
    private(set) var offset: Int = 0

    init(_ data: Data) {
        self.data = data
    }

    var remaining: Int {
        return data.count - offset
    }

    var isAtEnd: Bool {
        return offset >= data.count
    }

    private func require(_ count: Int) throws {
        guard count >= 0, offset + count <= data.count else {
            throw ProtoError.truncated
        }
    }

    private func byte(at index: Int) -> UInt8 {
        return data[data.startIndex + index]
    }

    mutating func u8() throws -> UInt8 {
        try require(1)
        let value = byte(at: offset)
        offset += 1
        return value
    }

    mutating func u16() throws -> UInt16 {
        try require(2)
        let value = (UInt16(byte(at: offset)) << 8) | UInt16(byte(at: offset + 1))
        offset += 2
        return value
    }

    mutating func u32() throws -> UInt32 {
        try require(4)
        let value = (UInt32(byte(at: offset)) << 24)
            | (UInt32(byte(at: offset + 1)) << 16)
            | (UInt32(byte(at: offset + 2)) << 8)
            | UInt32(byte(at: offset + 3))
        offset += 4
        return value
    }

    mutating func u64() throws -> UInt64 {
        try require(8)
        var value: UInt64 = 0
        for index in 0..<8 {
            value = (value << 8) | UInt64(byte(at: offset + index))
        }
        offset += 8
        return value
    }

    mutating func i64() throws -> Int64 {
        return Int64(bitPattern: try u64())
    }

    mutating func bytes(_ count: Int) throws -> Data {
        try require(count)
        guard count > 0 else { return Data() }
        let start = data.startIndex + offset
        let slice = data.subdata(in: start..<(start + count))
        offset += count
        return slice
    }

    mutating func skip(_ count: Int) throws {
        try require(count)
        offset += count
    }

    mutating func string() throws -> String {
        let length = Int(try u16())
        guard length <= Proto.maxStringBytes else {
            throw ProtoError.stringTooLong(length)
        }
        let bytes = try self.bytes(length)
        guard let value = String(data: bytes, encoding: .utf8) else {
            throw ProtoError.invalidUTF8
        }
        return value
    }

    func requireEnd() throws {
        guard remaining == 0 else {
            throw ProtoError.protocolViolation("body 末尾有 \(remaining) 字节未解析")
        }
    }
}
