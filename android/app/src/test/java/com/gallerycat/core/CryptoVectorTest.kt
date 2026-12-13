package com.gallerycat.core

import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Test

/**
 * 跨端对齐向量。iOS 端必须能用同一组输入得到同样的输出，
 * 否则握手会直接失败（AUTH_FAIL）或数据帧解密失败。
 * 期望值由独立实现的 Python / JCE 生成，见 docs/VECTORS.md。
 */
class CryptoVectorTest {

    private val pin = "123456"
    private val salt = ByteArray(16) { it.toByte() }                 // 00..0f
    private val serverNonce = ByteArray(16) { (0x10 + it).toByte() } // 10..1f
    private val clientNonce = ByteArray(16) { (0x20 + it).toByte() } // 20..2f
    private val clientId = ByteArray(16) { (0x30 + it).toByte() }    // 30..3f
    private val serverId = ByteArray(16) { (0x40 + it).toByte() }    // 40..4f

    @Test
    fun `pbkdf2 matches reference`() {
        val base = Crypto.pbkdf2(pin, salt)
        assertEquals(
            "56e0f12982d8214698f473a77b69d38525948dfc7fefe58a8594e0447a4f8eea",
            base.toHex()
        )
    }

    @Test
    fun `auth proof matches reference`() {
        val base = Crypto.pbkdf2(pin, salt)
        val proof = Crypto.hmac(
            base,
            Crypto.concat(
                Proto.LABEL_AUTH.toByteArray(Charsets.UTF_8),
                serverNonce,
                clientNonce,
                clientId
            )
        )
        assertEquals(
            "c590d088e29e5bf3ade0b420c6d0693bc0b3ce0635ad7521f0d7a7bd3d667086",
            proof.toHex()
        )
    }

    @Test
    fun `session keys match reference`() {
        val base = Crypto.pbkdf2(pin, salt)
        val sessionSalt = Crypto.concat(clientNonce, serverNonce)
        val c2s = Crypto.hkdf(
            base, sessionSalt,
            Crypto.concat(Proto.LABEL_C2S.toByteArray(Charsets.UTF_8), clientId, serverId), 32
        )
        val s2c = Crypto.hkdf(
            base, sessionSalt,
            Crypto.concat(Proto.LABEL_S2C.toByteArray(Charsets.UTF_8), clientId, serverId), 32
        )
        assertEquals(
            "c169916cb413f73c76dd62041f41863c51d789d962ec61f99178244919484127",
            c2s.toHex()
        )
        assertEquals(
            "023c10250457199a3ebfa63ff6c4f93102197770ca946e25b3a9c7c1f7c1a285",
            s2c.toHex()
        )
    }

    @Test
    fun `first encrypted frame matches reference`() {
        val key = hexToBytes("c169916cb413f73c76dd62041f41863c51d789d962ec61f99178244919484127")
        val aead = Aead(key)
        // 计数器从 0 开始，nonce = 4 个 0 字节 + 大端 u64 计数器
        val sealed = aead.seal(Proto.F_DATA, "hello".toByteArray(Charsets.UTF_8))
        assertEquals("1bc1fd7ea33a24bfd2ff0f9f3b698f3aa1ec2c4914", sealed.toHex())
    }

    @Test
    fun `data frame bytes are laid out as documented`() {
        val body = BodyWriter()
            .u64(0L)
            .u32(5L)
            .raw("hello".toByteArray(Charsets.UTF_8))
            .bytes()
        assertEquals("00000000000000000000000568656c6c6f", body.toHex())
        assertEquals(17, body.size)
    }

    @Test
    fun `query result bit order is lsb first`() {
        // 10 个 id，第 0、3、9 个存在 => 0x09, 0x02
        val present = BooleanArray(10)
        present[0] = true
        present[3] = true
        present[9] = true
        val arr = ByteArray(2)
        for (i in present.indices) {
            if (present[i]) arr[i / 8] = (arr[i / 8].toInt() or (1 shl (i % 8))).toByte()
        }
        assertArrayEquals(byteArrayOf(0x09, 0x02), arr)
    }
}
