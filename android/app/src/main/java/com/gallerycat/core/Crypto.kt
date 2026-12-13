package com.gallerycat.core

import java.security.MessageDigest
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.Mac
import javax.crypto.SecretKeyFactory
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.PBEKeySpec
import javax.crypto.spec.SecretKeySpec

/**
 * 哈希 / HMAC / PBKDF2 / HKDF / AES-GCM 的薄封装。
 * 参数与 docs/PROTOCOL.md 第 3.2 节逐字节对齐，任何改动都必须同步 iOS 端。
 */
object Crypto {
    private val random = SecureRandom()

    fun randomBytes(n: Int): ByteArray = ByteArray(n).also { random.nextBytes(it) }

    fun sha256(data: ByteArray): ByteArray =
        MessageDigest.getInstance("SHA-256").digest(data)

    fun sha256(): MessageDigest = MessageDigest.getInstance("SHA-256")

    fun hmac(key: ByteArray, data: ByteArray): ByteArray {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(key, "HmacSHA256"))
        return mac.doFinal(data)
    }

    /** PBKDF2-HMAC-SHA256，PIN 按 UTF-8 编码。 */
    fun pbkdf2(pin: String, salt: ByteArray, rounds: Int = Proto.PBKDF2_ROUNDS, outLen: Int = 32): ByteArray {
        val spec = PBEKeySpec(pin.toCharArray(), salt, rounds, outLen * 8)
        try {
            return SecretKeyFactory.getInstance("PBKDF2WithHmacSHA256").generateSecret(spec).encoded
        } finally {
            spec.clearPassword()
        }
    }

    /** RFC 5869 HKDF-SHA256。 */
    fun hkdf(ikm: ByteArray, salt: ByteArray, info: ByteArray, len: Int): ByteArray {
        val prk = hmac(salt, ikm)
        val okm = ByteArray(len)
        var t = ByteArray(0)
        var pos = 0
        var counter = 1
        while (pos < len) {
            val mac = Mac.getInstance("HmacSHA256")
            mac.init(SecretKeySpec(prk, "HmacSHA256"))
            mac.update(t)
            mac.update(info)
            mac.update(counter.toByte())
            t = mac.doFinal()
            val n = minOf(t.size, len - pos)
            System.arraycopy(t, 0, okm, pos, n)
            pos += n
            counter++
        }
        return okm
    }

    fun concat(vararg parts: ByteArray): ByteArray {
        var total = 0
        for (p in parts) total += p.size
        val out = ByteArray(total)
        var pos = 0
        for (p in parts) {
            System.arraycopy(p, 0, out, pos, p.size)
            pos += p.size
        }
        return out
    }

    /** 常量时间比较，防止时序侧信道。 */
    fun safeEquals(a: ByteArray, b: ByteArray): Boolean = MessageDigest.isEqual(a, b)
}

/**
 * 双路 CRC32 流式计算（协议 §1.1）。
 * 一次读取同时累计 CRC-32(IEEE) 与 CRC-32C(Castagnoli)，只读一遍文件。
 * 单路 32 位在 3 万张规模碰撞概率约 19%，会静默漏传，所以必须双路 + 长度。
 */
object Crc {
    /** CRC-32 IEEE 802.3，反射多项式 0xEDB88320（与 zlib/PNG/java.util.zip.CRC32 一致）。 */
    private val T_IEEE: IntArray = IntArray(256) { i ->
        var c = i
        repeat(8) { c = if (c and 1 != 0) (c ushr 1) xor 0xEDB88320.toInt() else c ushr 1 }
        c
    }

    /** CRC-32C Castagnoli，反射多项式 0x82F63B78。 */
    private val T_CAST: IntArray = IntArray(256) { i ->
        var c = i
        repeat(8) { c = if (c and 1 != 0) (c ushr 1) xor 0x82F63B78.toInt() else c ushr 1 }
        c
    }

    fun updateIeee(raw: Int, buf: ByteArray, off: Int, len: Int): Int {
        var c = raw
        var i = off
        val end = off + len
        while (i < end) {
            c = (c ushr 8) xor T_IEEE[(c xor buf[i].toInt()) and 0xFF]
            i++
        }
        return c
    }

    fun updateCastagnoli(raw: Int, buf: ByteArray, off: Int, len: Int): Int {
        var c = raw
        var i = off
        val end = off + len
        while (i < end) {
            c = (c ushr 8) xor T_CAST[(c xor buf[i].toInt()) and 0xFF]
            i++
        }
        return c
    }

    /** 一次性计算，返回 IEEE 值（已做最终异或）。 */
    fun crc32(data: ByteArray): Int = updateIeee(-1, data, 0, data.size).inv()

    /** 一次性计算，返回 Castagnoli 值（已做最终异或）。 */
    fun crc32c(data: ByteArray): Int = updateCastagnoli(-1, data, 0, data.size).inv()
}

/**
 * 流式指纹累计器：读出多少字节就更新多少，最后 [finish] 得到 16 字节 id。
 * 续传场景下可先用已落盘的数据"预热"，再继续累加。
 */
class ContentHasher {
    private var ieee = -1
    private var cast = -1
    private var bytes = 0L

    fun update(buf: ByteArray, off: Int, len: Int) {
        ieee = Crc.updateIeee(ieee, buf, off, len)
        cast = Crc.updateCastagnoli(cast, buf, off, len)
        bytes += len
    }

    fun bytesRead(): Long = bytes

    fun finish(): ByteArray = ContentId.of(ieee.inv(), cast.inv(), bytes)
}

/**
 * 单向 AES-256-GCM 加解密器。
 * nonce = 4 个 0 字节 + 大端 u64 计数器；AAD = 帧类型单字节。
 * 每个方向一个实例，各自独立计数。
 */
class Aead(private val key: ByteArray) {
    private val encCipher: Cipher = Cipher.getInstance("AES/GCM/NoPadding")
    private val decCipher: Cipher = Cipher.getInstance("AES/GCM/NoPadding")
    private var encCounter = 0L
    private var decCounter = 0L

    private fun nonce(counter: Long): ByteArray {
        val n = ByteArray(12)
        for (i in 0 until 8) n[4 + i] = ((counter ushr ((7 - i) * 8)) and 0xFF).toByte()
        return n
    }

    @Synchronized
    fun seal(type: Int, plain: ByteArray): ByteArray {
        encCipher.init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce(encCounter)))
        encCounter++
        encCipher.updateAAD(byteArrayOf(type.toByte()))
        return encCipher.doFinal(plain)
    }

    @Synchronized
    fun open(type: Int, body: ByteArray): ByteArray {
        decCipher.init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(128, nonce(decCounter)))
        decCounter++
        decCipher.updateAAD(byteArrayOf(type.toByte()))
        return decCipher.doFinal(body)
    }

    fun reset() {
        encCounter = 0
        decCounter = 0
    }
}
