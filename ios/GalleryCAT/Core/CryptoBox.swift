// CryptoBox.swift
// 职责：封装握手与帧加密所需的密码学原语 —— PBKDF2、HKDF、HMAC-SHA256、AES-256-GCM。
//        SHA-256 在此只用于认证与密钥派生，不再参与内容去重（内容身份见 Hasher.swift）。

import Foundation
import CryptoKit
import Security

#if canImport(CommonCrypto)
import CommonCrypto
#endif

enum CryptoError: Error, CustomStringConvertible {
    case invalidSalt
    case invalidLength(String, Int)
    case pbkdf2Failed(Int32)
    case keyDerivationFailed
    case counterOverflow
    case authenticateFailed
    case sealFailed(String)

    var description: String {
        switch self {
        case .invalidSalt:
            return "盐值不合法"
        case .invalidLength(let name, let length):
            return "\(name) 长度不合法：\(length)"
        case .pbkdf2Failed(let status):
            return "PBKDF2 失败，状态码 \(status)"
        case .keyDerivationFailed:
            return "密钥派生失败"
        case .counterOverflow:
            return "加密计数器溢出，必须重建连接"
        case .authenticateFailed:
            return "AES-GCM 认证失败"
        case .sealFailed(let message):
            return "AES-GCM 加密失败：\(message)"
        }
    }
}

struct TrafficKeys {
    let c2s: Data
    let s2c: Data
}

enum CryptoBox {
    static let keyLength: Int = 32
    static let pbkdf2Rounds: UInt32 = 200_000
    static let nonceLength: Int = 16
    static let gcmTagLength: Int = 16
    static let gcmNonceLength: Int = 12

    // MARK: PBKDF2-HMAC-SHA256

    /// base = PBKDF2-HMAC-SHA256(pin, salt, 200000, 32)
    static func baseKey(pin: String, salt: Data) throws -> Data {
        guard !pin.isEmpty else { throw CryptoError.invalidLength("pin", 0) }
        guard !salt.isEmpty else { throw CryptoError.invalidSalt }
        let password = Data(pin.utf8)
        var derived = Data(count: keyLength)
        let status: Int32 = derived.withUnsafeMutableBytes { (outBuffer: UnsafeMutableRawBufferPointer) -> Int32 in
            guard let outBase = outBuffer.bindMemory(to: UInt8.self).baseAddress else {
                return -1
            }
            return password.withUnsafeBytes { (passwordBuffer: UnsafeRawBufferPointer) -> Int32 in
                let passwordBase = passwordBuffer.baseAddress?.assumingMemoryBound(to: Int8.self)
                return salt.withUnsafeBytes { (saltBuffer: UnsafeRawBufferPointer) -> Int32 in
                    let saltBase = saltBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self)
                    return CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBase,
                        password.count,
                        saltBase,
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        pbkdf2Rounds,
                        outBase,
                        keyLength
                    )
                }
            }
        }
        guard status == 0 else {
            throw CryptoError.pbkdf2Failed(status)
        }
        return derived
    }

    // MARK: HMAC-SHA256

    static func hmacSHA256(key: Data, data: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key))
        return code.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Data in
            guard let base = buffer.baseAddress else { return Data() }
            return Data(bytes: base, count: buffer.count)
        }
    }

    /// proof = HMAC-SHA256(base, "gcat-auth-v1" || serverNonce || clientNonce || clientId)
    static func authProof(baseKey: Data, serverNonce: Data, clientNonce: Data, clientId: Data) -> Data {
        var message = Data("gcat-auth-v1".utf8)
        message.append(serverNonce)
        message.append(clientNonce)
        message.append(clientId)
        return hmacSHA256(key: baseKey, data: message)
    }

    // MARK: HKDF-SHA256

    static func hkdfSHA256(ikm: Data, salt: Data, info: Data, length: Int) throws -> Data {
        guard length > 0 && length <= 255 * 32 else {
            throw CryptoError.invalidLength("HKDF 输出", length)
        }
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: info,
            outputByteCount: length
        )
        return key.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Data in
            guard let base = buffer.baseAddress else { return Data() }
            return Data(bytes: base, count: buffer.count)
        }
    }

    /// k_c2s / k_s2c（PROTOCOL.md §3.2）
    static func deriveTrafficKeys(baseKey: Data, clientNonce: Data, serverNonce: Data, clientId: Data, serverId: Data) throws -> TrafficKeys {
        guard clientNonce.count == nonceLength else {
            throw CryptoError.invalidLength("clientNonce", clientNonce.count)
        }
        guard serverNonce.count == nonceLength else {
            throw CryptoError.invalidLength("serverNonce", serverNonce.count)
        }
        guard clientId.count == 16, serverId.count == 16 else {
            throw CryptoError.invalidLength("deviceId", clientId.count)
        }
        let salt = clientNonce + serverNonce
        let infoC2S = Data("gcat-c2s-v1".utf8) + clientId + serverId
        let infoS2C = Data("gcat-s2c-v1".utf8) + clientId + serverId
        let c2s = try hkdfSHA256(ikm: baseKey, salt: salt, info: infoC2S, length: keyLength)
        let s2c = try hkdfSHA256(ikm: baseKey, salt: salt, info: infoS2C, length: keyLength)
        return TrafficKeys(c2s: c2s, s2c: s2c)
    }

    // MARK: 摘要与比较

    static func sha256(_ data: Data) -> Data {
        let digest = SHA256.hash(data: data)
        return digest.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Data in
            guard let base = buffer.baseAddress else { return Data() }
            return Data(bytes: base, count: buffer.count)
        }
    }

    static func sha256Hex(_ text: String) -> String {
        return Proto.hex(sha256(Data(text.utf8)))
    }

    /// 常数时间比较，避免通过耗时侧信道猜测 proof。
    static func constantTimeEquals(_ lhs: Data, _ rhs: Data) -> Bool {
        var difference: Int = lhs.count ^ rhs.count
        let maxCount = max(lhs.count, rhs.count)
        var index = 0
        while index < maxCount {
            let left: UInt8 = index < lhs.count ? lhs[lhs.startIndex + index] : 0
            let right: UInt8 = index < rhs.count ? rhs[rhs.startIndex + index] : 0
            difference |= Int(left ^ right)
            index += 1
        }
        return difference == 0
    }

    // MARK: 随机数

    static func randomBytes(_ count: Int) -> Data {
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return SecRandomCopyBytes(kSecRandomDefault, count, base)
        }
        if status != 0 {
            // SecRandomCopyBytes 失败极罕见；退化为 UUID 拼接，保证不会返回全零。
            var fallback = Data()
            while fallback.count < count {
                var uuid = UUID().uuid
                let bytes = withUnsafeBytes(of: &uuid) { (buffer: UnsafeRawBufferPointer) -> Data in
                    guard let base = buffer.baseAddress else { return Data() }
                    return Data(bytes: base, count: buffer.count)
                }
                fallback.append(bytes)
            }
            return Data(fallback.prefix(count))
        }
        return data
    }
}

// MARK: - 帧加解密

/// 单方向的 AES-256-GCM 状态机。每个方向一个实例，计数器从 0 开始且只在该方向的串行队列上访问。
final class FrameCipher {
    private let key: SymmetricKey
    private var counter: UInt64 = 0

    init(keyData: Data) {
        self.key = SymmetricKey(data: keyData)
    }

    var currentCounter: UInt64 {
        return counter
    }

    /// nonce = 0x00000000 || u64 counter（大端），共 12 字节。
    static func nonceData(counter: UInt64) -> Data {
        var data = Data(capacity: 12)
        data.append(UInt8(0))
        data.append(UInt8(0))
        data.append(UInt8(0))
        data.append(UInt8(0))
        var shift = 56
        while shift >= 0 {
            data.append(UInt8((counter >> UInt64(shift)) & 0xFF))
            shift -= 8
        }
        return data
    }

    /// 加密：AAD = 单字节帧类型；输出 ciphertext || tag。
    func encrypt(type: UInt8, plaintext: Data) throws -> Data {
        guard counter < UInt64.max else { throw CryptoError.counterOverflow }
        let nonceData = FrameCipher.nonceData(counter: counter)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let sealed: AES.GCM.SealedBox
        do {
            sealed = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: Data([type]))
        } catch {
            throw CryptoError.sealFailed(error.localizedDescription)
        }
        counter += 1
        var output = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
        output.append(sealed.ciphertext)
        output.append(sealed.tag)
        return output
    }

    /// 解密：输入 ciphertext || tag（tag 为最后 16 字节）。
    func decrypt(type: UInt8, ciphertext: Data) throws -> Data {
        guard counter < UInt64.max else { throw CryptoError.counterOverflow }
        guard ciphertext.count >= CryptoBox.gcmTagLength else {
            throw CryptoError.authenticateFailed
        }
        let nonceData = FrameCipher.nonceData(counter: counter)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let bodyLength = ciphertext.count - CryptoBox.gcmTagLength
        let start = ciphertext.startIndex
        let cipherBody = ciphertext.subdata(in: start..<(start + bodyLength))
        let tag = ciphertext.subdata(in: (start + bodyLength)..<(start + ciphertext.count))
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: cipherBody, tag: tag)
        let plain: Data
        do {
            plain = try AES.GCM.open(box, using: key, authenticating: Data([type]))
        } catch {
            throw CryptoError.authenticateFailed
        }
        counter += 1
        return plain
    }
}
