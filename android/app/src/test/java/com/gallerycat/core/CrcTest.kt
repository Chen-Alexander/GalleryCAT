package com.gallerycat.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class CrcTest {

    @Test
    fun `crc32 matches the standard check vector`() {
        // 标准测试向量 "123456789" -> 0xCBF43926
        assertEquals(0xCBF43926.toInt(), Crc.crc32("123456789".toByteArray(Charsets.UTF_8)))
    }

    @Test
    fun `crc32c matches the standard check vector`() {
        // 标准测试向量 "123456789" -> 0xE3069283
        assertEquals(0xE3069283.toInt(), Crc.crc32c("123456789".toByteArray(Charsets.UTF_8)))
    }

    @Test
    fun `streaming crc equals one shot crc`() {
        val data = ByteArray(100_000) { (it * 31 + 7).toByte() }
        var ieee = -1
        var cast = -1
        var pos = 0
        val step = 4096
        while (pos < data.size) {
            val n = minOf(step, data.size - pos)
            ieee = Crc.updateIeee(ieee, data, pos, n)
            cast = Crc.updateCastagnoli(cast, data, pos, n)
            pos += n
        }
        assertEquals(Crc.crc32(data), ieee.inv())
        assertEquals(Crc.crc32c(data), cast.inv())
    }

    @Test
    fun `content id round trips and detects any field change`() {
        val id = ContentId.of(0x11223344, 0x55667788.toInt(), 123456789L)
        assertEquals(16, id.size)
        assertEquals(0x11223344, ContentId.crc32(id))
        assertEquals(0x55667788.toInt(), ContentId.crc32c(id))
        assertEquals(123456789L, ContentId.size(id))

        assertTrue(ContentId.matches(id, 0x11223344, 0x55667788.toInt(), 123456789L))
        assertFalse(ContentId.matches(id, 0x11223345, 0x55667788.toInt(), 123456789L))
        assertFalse(ContentId.matches(id, 0x11223344, 0x55667789.toInt(), 123456789L))
        assertFalse(ContentId.matches(id, 0x11223344, 0x55667788.toInt(), 123456790L))

        // 已知字节布局（大端）
        assertArrayEquals(
            byteArrayOf(
                0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88.toByte(),
                0, 0, 0, 0, 0x07, 0x5B, 0xCD.toByte(), 0x15
            ),
            id
        )
    }

    @Test
    fun `hasher produces same id as one shot computation`() {
        val data = "hello gallerycat".toByteArray(Charsets.UTF_8)
        val hasher = ContentHasher()
        hasher.update(data, 0, data.size)
        val streamed = hasher.finish()
        val direct = ContentId.of(Crc.crc32(data), Crc.crc32c(data), data.size.toLong())
        assertArrayEquals(direct, streamed)
    }
}
