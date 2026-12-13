package com.gallerycat.core

import java.io.EOFException
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream

/**
 * 帧收发器：负责 5 字节帧头、MAGIC 校验、可选的 AES-GCM 加解密。
 * 握手完成后调用 [enableEncryption]，两端必须在同一逻辑时刻切换。
 */
class FrameSession(
    private val input: InputStream,
    private val output: OutputStream,
    private val maxFrame: Int = Proto.MAX_FRAME
) {
    private var tx: Aead? = null
    private var rx: Aead? = null

    @Volatile
    var closed: Boolean = false
        private set

    fun enableEncryption(c2sKey: ByteArray, s2cKey: ByteArray, isClient: Boolean) {
        tx = Aead(if (isClient) c2sKey else s2cKey)
        rx = Aead(if (isClient) s2cKey else c2sKey)
    }

    @Synchronized
    fun send(type: Int, body: ByteArray) {
        if (closed) throw IOException("连接已关闭")
        // BYE 按协议为明文，不参与加密（否则两端对最后一个帧的计数器理解不一致）
        val payload = if (type == Proto.F_BYE) body else (tx?.let { it.seal(type, body) } ?: body)
        if (payload.size > maxFrame) throw ProtocolException("帧过大: ${payload.size}")
        val header = ByteArray(5)
        header[0] = ((payload.size ushr 24) and 0xFF).toByte()
        header[1] = ((payload.size ushr 16) and 0xFF).toByte()
        header[2] = ((payload.size ushr 8) and 0xFF).toByte()
        header[3] = (payload.size and 0xFF).toByte()
        header[4] = type.toByte()
        output.write(header)
        output.write(payload)
        output.flush()
    }

    fun recv(): Frame {
        val header = readFully(5)
        val len = ((header[0].toInt() and 0xFF) shl 24) or
            ((header[1].toInt() and 0xFF) shl 16) or
            ((header[2].toInt() and 0xFF) shl 8) or
            (header[3].toInt() and 0xFF)
        if (len < 0 || len > maxFrame) throw ProtocolException("帧长度非法: $len")
        val payload = readFully(len)
        val type = header[4].toInt() and 0xFF
        // BYE 按协议为明文，不参与解密
        val plain = if (type == Proto.F_BYE) payload else (rx?.open(type, payload) ?: payload)
        return Frame(type, plain)
    }

    private fun readFully(n: Int): ByteArray {
        val buf = ByteArray(n)
        var read = 0
        while (read < n) {
            val r = input.read(buf, read, n - read)
            if (r < 0) throw EOFException("连接被对端关闭（已读 $read/$n）")
            read += r
        }
        return buf
    }

    fun closeQuietly(socketClose: () -> Unit) {
        closed = true
        runCatching { socketClose() }
    }
}
