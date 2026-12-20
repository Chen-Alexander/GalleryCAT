// Hasher.swift
// 职责：内容指纹（ContentId）的定义与流式计算 —— CRC-32 IEEE + CRC-32C Castagnoli + 文件长度。
//        一次读取同时算出三要素，作为全协议唯一的去重身份（PROTOCOL.md §1.1）。

import Foundation

// MARK: - 错误

enum FingerprintError: Error, CustomStringConvertible {
    case openFailed(String, String)
    case readFailed(String, String)

    var description: String {
        switch self {
        case .openFailed(let path, let message):
            return "无法打开文件 \(path)：\(message)"
        case .readFailed(let path, let message):
            return "读取文件失败 \(path)：\(message)"
        }
    }
}

// MARK: - CRC 表与流式更新

/// 反射式 CRC-32 的通用实现：初值 0xFFFFFFFF，结果异或 0xFFFFFFFF。
/// 只使用位移与异或，不存在算术溢出问题（使用 UInt32 而非 Int32）。
enum CRCEngine {
    static func makeTable(_ polynomial: UInt32) -> [UInt32] {
        var table = [UInt32](repeating: 0, count: 256)
        var index = 0
        while index < 256 {
            var crc = UInt32(index)
            var bit = 0
            while bit < 8 {
                if (crc & 1) == 1 {
                    crc = (crc >> 1) ^ polynomial
                } else {
                    crc = crc >> 1
                }
                bit += 1
            }
            table[index] = crc
            index += 1
        }
        return table
    }

    /// slicing-by-8：8 张 256 项表拼成一个扁平数组，共 2048 项。
    static func makeTables(_ polynomial: UInt32) -> [UInt32] {
        let t0 = makeTable(polynomial)
        var tables = [UInt32](repeating: 0, count: 8 * 256)
        for i in 0..<256 { tables[i] = t0[i] }
        for k in 1..<8 {
            let base = k * 256
            let prev = (k - 1) * 256
            for i in 0..<256 {
                let value = tables[prev + i]
                tables[base + i] = (value >> 8) ^ tables[Int(value & 0xFF)]
            }
        }
        return tables
    }

    /// 逐字节：crc = (crc >> 8) ^ table[(crc ^ byte) & 0xFF]
    static func update(_ crc: UInt32, data: Data, table: [UInt32]) -> UInt32 {
        if data.isEmpty { return crc }
        var value = crc
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            table.withUnsafeBufferPointer { (tableBuffer: UnsafeBufferPointer<UInt32>) in
                guard let base = tableBuffer.baseAddress else { return }
                var index = 0
                let count = raw.count
                while index < count {
                    let byte = raw[index]
                    value = (value >> 8) ^ base[Int((value ^ UInt32(byte)) & 0xFF)]
                    index += 1
                }
            }
        }
        return value
    }

    /// slicing-by-8：每轮处理 8 字节，数学上与逐字节版本完全等价。
    /// 已用 zlib.crc32（随机长度 0..512KB+3）和 CRC-32C("123456789")=0xE3069283 核对。
    static func updateSliced(_ crc: UInt32, data: Data, tables: [UInt32]) -> UInt32 {
        if data.isEmpty { return crc }
        var value = crc
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            tables.withUnsafeBufferPointer { (tb: UnsafeBufferPointer<UInt32>) in
                guard let base = tb.baseAddress else { return }
                let count = raw.count
                var i = 0
                let limit = count - 8
                while i <= limit {
                    // 小端读取前 4 字节（反射 CRC 算法）
                    let b0 = UInt32(raw[i])
                    let b1 = UInt32(raw[i + 1])
                    let b2 = UInt32(raw[i + 2])
                    let b3 = UInt32(raw[i + 3])
                    value ^= b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)
                    let lo = Int(value & 0xFF)
                    let m1 = Int((value >> 8) & 0xFF)
                    let m2 = Int((value >> 16) & 0xFF)
                    let m3 = Int((value >> 24) & 0xFF)
                    value = base[7 * 256 + lo] ^ base[6 * 256 + m1] ^ base[5 * 256 + m2] ^ base[4 * 256 + m3]
                        ^ base[3 * 256 + Int(raw[i + 4])] ^ base[2 * 256 + Int(raw[i + 5])]
                        ^ base[1 * 256 + Int(raw[i + 6])] ^ base[Int(raw[i + 7])]
                    i += 8
                }
                while i < count {
                    let byte = raw[i]
                    value = (value >> 8) ^ base[Int((value ^ UInt32(byte)) & 0xFF)]
                    i += 1
                }
            }
        }
        return value
    }
}

/// CRC-32 IEEE 802.3（zlib / java.util.zip.CRC32 / PNG 使用同一多项式）。
enum CRC32IEEE {
    static let table: [UInt32] = CRCEngine.makeTables(0xEDB88320)

    static func begin() -> UInt32 { return 0xFFFFFFFF }

    static func update(_ crc: UInt32, data: Data) -> UInt32 {
        return CRCEngine.updateSliced(crc, data: data, tables: table)
    }

    static func finalize(_ crc: UInt32) -> UInt32 {
        return crc ^ 0xFFFFFFFF
    }

    static func compute(_ data: Data) -> UInt32 {
        return finalize(update(begin(), data: data))
    }
}

/// CRC-32C Castagnoli（iSCSI）。反射多项式 0x82F63B78。
enum CRC32Castagnoli {
    static let table: [UInt32] = CRCEngine.makeTables(0x82F63B78)

    static func begin() -> UInt32 { return 0xFFFFFFFF }

    static func update(_ crc: UInt32, data: Data) -> UInt32 {
        return CRCEngine.updateSliced(crc, data: data, tables: table)
    }

    static func finalize(_ crc: UInt32) -> UInt32 {
        return crc ^ 0xFFFFFFFF
    }

    static func compute(_ data: Data) -> UInt32 {
        return finalize(update(begin(), data: data))
    }
}

// MARK: - 内容指纹

/// 16 字节内容指纹，布局（大端）：
///   byte 0..3   CRC-32 IEEE
///   byte 4..7   CRC-32C Castagnoli
///   byte 8..15  文件字节数 u64
struct ContentId: Hashable, CustomStringConvertible {
    static let byteCount: Int = Proto.contentIdLength

    let raw: Data

    private init(unchecked raw: Data) {
        self.raw = raw
    }

    init?(raw: Data) {
        guard raw.count == ContentId.byteCount else { return nil }
        self.raw = raw
    }

    init?(hex: String) {
        guard hex.count == Proto.contentIdHexLength else { return nil }
        guard let data = Proto.bytes(hex: hex), data.count == ContentId.byteCount else { return nil }
        self.raw = data
    }

    static func make(crc32: UInt32, crc32c: UInt32, size: UInt64) -> ContentId {
        var data = Data(capacity: ContentId.byteCount)
        data.append(UInt8((crc32 >> 24) & 0xFF))
        data.append(UInt8((crc32 >> 16) & 0xFF))
        data.append(UInt8((crc32 >> 8) & 0xFF))
        data.append(UInt8(crc32 & 0xFF))
        data.append(UInt8((crc32c >> 24) & 0xFF))
        data.append(UInt8((crc32c >> 16) & 0xFF))
        data.append(UInt8((crc32c >> 8) & 0xFF))
        data.append(UInt8(crc32c & 0xFF))
        var shift = 56
        while shift >= 0 {
            data.append(UInt8((size >> UInt64(shift)) & 0xFF))
            shift -= 8
        }
        return ContentId(unchecked: data)
    }

    var hex: String {
        return Proto.hex(raw)
    }

    var description: String {
        return hex
    }

    private func byte(at index: Int) -> UInt8 {
        return raw[raw.startIndex + index]
    }

    var crc32Value: UInt32 {
        return (UInt32(byte(at: 0)) << 24)
            | (UInt32(byte(at: 1)) << 16)
            | (UInt32(byte(at: 2)) << 8)
            | UInt32(byte(at: 3))
    }

    var crc32cValue: UInt32 {
        return (UInt32(byte(at: 4)) << 24)
            | (UInt32(byte(at: 5)) << 16)
            | (UInt32(byte(at: 6)) << 8)
            | UInt32(byte(at: 7))
    }

    var size: UInt64 {
        var value: UInt64 = 0
        var index = 8
        while index < 16 {
            value = (value << 8) | UInt64(byte(at: index))
            index += 1
        }
        return value
    }

    /// 只有在 size 能安全放进 Int64 时才返回。
    var sizeInt64: Int64? {
        guard size <= UInt64(Int64.max) else { return nil }
        return Int64(size)
    }
}

// MARK: - 流式计算

/// 增量计算指纹：两路 CRC 与长度在同一次读取中累积。
final class FingerprintBuilder {
    private var crc32Running: UInt32 = CRC32IEEE.begin()
    private var crc32cRunning: UInt32 = CRC32Castagnoli.begin()
    private var byteCount: UInt64 = 0

    init() {}

    func reset() {
        crc32Running = CRC32IEEE.begin()
        crc32cRunning = CRC32Castagnoli.begin()
        byteCount = 0
    }

    func update(_ data: Data) {
        guard !data.isEmpty else { return }
        crc32Running = CRC32IEEE.update(crc32Running, data: data)
        crc32cRunning = CRC32Castagnoli.update(crc32cRunning, data: data)
        byteCount += UInt64(data.count)
    }

    var size: UInt64 {
        return byteCount
    }

    func finalize() -> ContentId {
        return ContentId.make(
            crc32: CRC32IEEE.finalize(crc32Running),
            crc32c: CRC32Castagnoli.finalize(crc32cRunning),
            size: byteCount
        )
    }
}

// MARK: - 文件级入口

struct FingerprintVerification {
    let expected: ContentId
    let actual: ContentId
    let byteCount: Int64

    var matches: Bool {
        return actual == expected && actual.size == expected.size
    }
}

enum ContentFingerprint {
    /// 单次读取同时完成 CRC-32、CRC-32C 与长度。
    static func compute(_ data: Data) -> ContentId {
        let builder = FingerprintBuilder()
        builder.update(data)
        return builder.finalize()
    }

    static func computeFile(at url: URL, onProgress: ((Int64) -> Void)? = nil) throws -> ContentId {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw FingerprintError.openFailed(url.path, error.localizedDescription)
        }
        defer {
            try? handle.close()
        }

        let builder = FingerprintBuilder()
        var totalRead: Int64 = 0
        let chunkSize = 512 * 1024
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: chunkSize)
            } catch {
                throw FingerprintError.readFailed(url.path, error.localizedDescription)
            }
            guard let data = chunk, !data.isEmpty else { break }
            builder.update(data)
            totalRead += Int64(data.count)
            onProgress?(totalRead)
        }
        return builder.finalize()
    }

    static func verifyFile(at url: URL, expecting expected: ContentId) throws -> FingerprintVerification {
        let actual = try computeFile(at: url, onProgress: nil)
        var byteCount: Int64 = 0
        if let size = actual.sizeInt64 {
            byteCount = size
        }
        return FingerprintVerification(expected: expected, actual: actual, byteCount: byteCount)
    }

    // MARK: 自检向量

    struct SelfTestResult {
        let crc32: UInt32
        let crc32c: UInt32
        let fingerprint: ContentId

        var passed: Bool {
            return crc32 == 0xCBF43926 && crc32c == 0xE3069283
        }

        var summary: String {
            let crcText = String(format: "0x%08X", crc32)
            let crcCText = String(format: "0x%08X", crc32c)
            return "CRC 自检：CRC-32(\"123456789\")=\(crcText)（期望 0xCBF43926），"
                + "CRC-32C(\"123456789\")=\(crcCText)（期望 0xE3069283），"
                + "结果=\(passed ? "通过" : "失败")"
        }
    }

    /// 标准测试向量："123456789"
    ///   CRC-32  = 0xCBF43926
    ///   CRC-32C = 0xE3069283
    static func selfTest() -> SelfTestResult {
        let id = compute(Data("123456789".utf8))
        return SelfTestResult(crc32: id.crc32Value, crc32c: id.crc32cValue, fingerprint: id)
    }
}
