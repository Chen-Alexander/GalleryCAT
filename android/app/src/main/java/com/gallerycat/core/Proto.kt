package com.gallerycat.core

import java.io.ByteArrayOutputStream

/**
 * 协议常量与二进制读写工具。对应 docs/PROTOCOL.md 的字节布局。
 * 本文件不依赖任何 Android API，方便在 JVM 上跑单元测试。
 */
object Proto {
    const val VERSION = 1
    const val PORT = 47321
    const val MAX_FRAME = 1 shl 20
    const val CHUNK = 256 * 1024
    const val QUERY_BATCH = 512
    const val ID_BYTES = 16
    const val SERVICE_TYPE = "_gcat._tcp"

    // 派生用的固定标签，两端必须逐字一致
    const val LABEL_AUTH = "gcat-auth-v1"
    const val LABEL_C2S = "gcat-c2s-v1"
    const val LABEL_S2C = "gcat-s2c-v1"
    const val PBKDF2_ROUNDS = 200_000
    const val PIN_LEN = 6

    // 帧类型
    const val F_HELLO = 0x01
    const val F_CHALLENGE = 0x02
    const val F_AUTH = 0x03
    const val F_AUTH_OK = 0x04
    const val F_AUTH_FAIL = 0x05
    const val F_QUERY = 0x10
    const val F_QUERY_RESULT = 0x11
    const val F_PUT_BEGIN = 0x12
    const val F_PUT_RESUME = 0x13
    const val F_DATA = 0x14
    const val F_PUT_END = 0x15
    const val F_PUT_ACK = 0x16
    const val F_PUT_FAIL = 0x17
    const val F_PING = 0x20
    const val F_PONG = 0x21
    const val F_STATS = 0x30
    const val F_BYE = 0x7F

    // 错误码
    const val E_VER = 1
    const val E_AUTH = 2
    const val E_HASH = 3
    const val E_SPACE = 4
    const val E_IO = 5
    const val E_PERM = 6
    const val E_BUSY = 7
    const val E_PROTO = 8

    // 配对资源（v1.1 追加字段，见 PROTOCOL §7.1）
    const val PAIR_NONE = 0
    const val PAIR_MAIN = 1
    const val PAIR_COMPANION = 2
}

class ProtocolException(message: String) : RuntimeException(message)

class AuthException(message: String) : RuntimeException(message)

/** 出站字节序列写入器。所有多字节整数为大端。 */
class BodyWriter(capacity: Int = 64) {
    private val out = ByteArrayOutputStream(capacity)

    fun u8(v: Int) = apply { out.write(v and 0xFF) }

    fun u16(v: Int) = apply {
        out.write((v ushr 8) and 0xFF)
        out.write(v and 0xFF)
    }

    fun u32(v: Long) = apply {
        out.write(((v ushr 24) and 0xFF).toInt())
        out.write(((v ushr 16) and 0xFF).toInt())
        out.write(((v ushr 8) and 0xFF).toInt())
        out.write((v and 0xFF).toInt())
    }

    fun u64(v: Long) = apply {
        for (i in 7 downTo 0) out.write(((v ushr (i * 8)) and 0xFF).toInt())
    }

    fun i64(v: Long) = u64(v)

    fun raw(b: ByteArray) = apply { out.write(b, 0, b.size) }

    fun raw(b: ByteArray, off: Int, len: Int) = apply { out.write(b, off, len) }

    fun str(s: String) = apply {
        val bytes = s.toByteArray(Charsets.UTF_8)
        require(bytes.size <= 4096) { "字符串过长" }
        u16(bytes.size)
        out.write(bytes, 0, bytes.size)
    }

    fun bytes(): ByteArray = out.toByteArray()
}

/** 入站字节序列读取器，越界即抛协议异常。 */
class BodyReader(private val b: ByteArray) {
    var pos: Int = 0
        private set

    fun remaining(): Int = b.size - pos

    private fun need(n: Int) {
        if (n < 0 || pos + n > b.size) throw ProtocolException("帧体越界: 需要 $n 字节, 剩余 ${b.size - pos}")
    }

    fun u8(): Int {
        need(1)
        return b[pos++].toInt() and 0xFF
    }

    fun u16(): Int {
        need(2)
        val v = ((b[pos].toInt() and 0xFF) shl 8) or (b[pos + 1].toInt() and 0xFF)
        pos += 2
        return v
    }

    fun u32(): Long {
        need(4)
        var v = 0L
        for (i in 0 until 4) v = (v shl 8) or (b[pos + i].toLong() and 0xFF)
        pos += 4
        return v
    }

    fun u64(): Long {
        need(8)
        var v = 0L
        for (i in 0 until 8) v = (v shl 8) or (b[pos + i].toLong() and 0xFF)
        pos += 8
        return v
    }

    fun i64(): Long = u64()

    fun raw(n: Int): ByteArray {
        need(n)
        val r = b.copyOfRange(pos, pos + n)
        pos += n
        return r
    }

    fun str(): String {
        val n = u16()
        val s = String(b, pos, n, Charsets.UTF_8)
        pos += n
        return s
    }

    fun expectEnd() {
        if (pos != b.size) throw ProtocolException("帧体多余字节: ${b.size - pos}")
    }
}

data class Frame(val type: Int, val body: ByteArray)

/**
 * 内容指纹：16 字节 = crc32(IEEE) + crc32c(Castagnoli) + size。
 * 见 docs/PROTOCOL.md §1.1。两路 CRC 与长度共同构成唯一身份，
 * 单靠一路 CRC32 在 3 万张规模有约 1/5 的碰撞概率，会悄悄丢照片。
 */
object ContentId {
    const val BYTES = 16

    fun of(crc32: Int, crc32c: Int, size: Long): ByteArray {
        val b = ByteArray(BYTES)
        putInt(b, 0, crc32)
        putInt(b, 4, crc32c)
        putLong(b, 8, size)
        return b
    }

    fun crc32(id: ByteArray): Int {
        require(id.size == BYTES) { "id 长度必须为 $BYTES" }
        return getInt(id, 0)
    }

    fun crc32c(id: ByteArray): Int {
        require(id.size == BYTES) { "id 长度必须为 $BYTES" }
        return getInt(id, 4)
    }

    fun size(id: ByteArray): Long {
        require(id.size == BYTES) { "id 长度必须为 $BYTES" }
        return getLong(id, 8)
    }

    fun matches(id: ByteArray, crc32: Int, crc32c: Int, size: Long): Boolean =
        id.size == BYTES && crc32(id) == crc32 && crc32c(id) == crc32c && this.size(id) == size

    private fun putInt(b: ByteArray, at: Int, v: Int) {
        b[at] = (v ushr 24).toByte()
        b[at + 1] = (v ushr 16).toByte()
        b[at + 2] = (v ushr 8).toByte()
        b[at + 3] = v.toByte()
    }

    private fun putLong(b: ByteArray, at: Int, v: Long) {
        for (i in 0 until 8) b[at + i] = (v ushr ((7 - i) * 8)).toByte()
    }

    private fun getInt(b: ByteArray, at: Int): Int =
        ((b[at].toInt() and 0xFF) shl 24) or
            ((b[at + 1].toInt() and 0xFF) shl 16) or
            ((b[at + 2].toInt() and 0xFF) shl 8) or
            (b[at + 3].toInt() and 0xFF)

    private fun getLong(b: ByteArray, at: Int): Long {
        var v = 0L
        for (i in 0 until 8) v = (v shl 8) or (b[at + i].toLong() and 0xFF)
        return v
    }
}

data class PeerInfo(val id: ByteArray, val name: String) {
    override fun equals(other: Any?): Boolean {
        if (this === other) return true
        if (other !is PeerInfo) return false
        return id.contentEquals(other.id) && name == other.name
    }

    override fun hashCode(): Int = 31 * id.contentHashCode() + name.hashCode()
}

fun ByteArray.toHex(): String {
    val sb = StringBuilder(size * 2)
    for (x in this) {
        val v = x.toInt() and 0xFF
        sb.append("0123456789abcdef"[v ushr 4])
        sb.append("0123456789abcdef"[v and 0x0F])
    }
    return sb.toString()
}

fun hexToBytes(s: String): ByteArray {
    require(s.length % 2 == 0) { "hex 长度必须为偶数" }
    val out = ByteArray(s.length / 2)
    for (i in out.indices) {
        out[i] = ((Character.digit(s[i * 2], 16) shl 4) or Character.digit(s[i * 2 + 1], 16)).toByte()
    }
    return out
}
