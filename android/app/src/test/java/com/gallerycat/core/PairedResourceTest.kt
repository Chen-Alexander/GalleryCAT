package com.gallerycat.core

import org.junit.Assert.assertEquals
import org.junit.Test
import java.io.File
import java.io.RandomAccessFile
import java.net.Socket
import java.util.concurrent.ConcurrentHashMap

/**
 * 验证 v1.1 的「配对资源」尾部字段不会破坏接收端：
 * 老发送端不发这两个字段，新发送端（iOS）会发；两种都要能正常入库。
 */
class PairedResourceTest {

    private class MemIndex : ContentIndex {
        val rows = ConcurrentHashMap<String, String>()
        override fun has(id: ByteArray): Boolean = rows.containsKey(id.toHex())
        override fun pathOf(id: ByteArray): String? = rows[id.toHex()]
        override fun bits(ids: List<ByteArray>) = BooleanArray(ids.size) { rows.containsKey(ids[it].toHex()) }
        override fun put(id: ByteArray, size: Long, path: String, captured: Long, origin: String) {
            rows[id.toHex()] = path
        }
        override fun count(): Int = rows.size
    }

    private class FilePartStore(private val dir: File) : PartStore {
        private val handles = ConcurrentHashMap<String, RandomAccessFile>()
        override fun begin(id: ByteArray, size: Long, meta: IncomingMeta): Long {
            dir.mkdirs()
            val f = File(dir, id.toHex() + ".part")
            handles[id.toHex()] = RandomAccessFile(f, "rw")
            return f.length()
        }
        override fun write(id: ByteArray, offset: Long, data: ByteArray, off: Int, len: Int) {
            val raf = handles[id.toHex()] ?: error("no handle")
            raf.seek(offset)
            raf.write(data, off, len)
        }
        override fun finish(id: ByteArray): String {
            val hex = id.toHex()
            val raf = handles.remove(hex) ?: error("no handle")
            val f = File(dir, "$hex.part")
            raf.close()
            val hasher = ContentHasher()
            f.inputStream().use { input ->
                val buf = ByteArray(64 * 1024)
                while (true) {
                    val n = input.read(buf)
                    if (n <= 0) break
                    hasher.update(buf, 0, n)
                }
            }
            if (!hasher.finish().contentEquals(id)) {
                f.delete()
                throw HashMismatchException("指纹不匹配")
            }
            return f.absolutePath
        }
        override fun abort(id: ByteArray) {
            handles.remove(id.toHex())?.close()
            File(dir, id.toHex() + ".part").delete()
        }
        override fun freeBytes(): Long = 10L * 1024 * 1024 * 1024
    }

    @Test
    fun `receives paired resources with the v1_1 tail fields`() {
        val work = File("build/testdata/pair").apply { deleteRecursively(); mkdirs() }
        val index = MemIndex()
        val parts = FilePartStore(File(work, "parts"))
        val server = GcatServer(
            identity = PeerIdentity(Crypto.randomBytes(16), "receiver"),
            pinProvider = { "654321" },
            index = index,
            sink = parts,
            logger = Logger {},
            port = 0
        )
        val port = server.start()
        try {
            val socket = Socket("127.0.0.1", port)
            socket.soTimeout = 30_000
            val session = FrameSession(socket.getInputStream(), socket.getOutputStream())
            Handshake.client(session, Crypto.randomBytes(16), "ios-tester", "654321")

            val photo = ByteArray(90_000) { (it * 13 + 5).toByte() }
            val video = ByteArray(140_000) { (it * 29 + 11).toByte() }
            val group = "A1B2C3D4-0000-0000-0000-000000000000/L0/001"

            sendFile(session, photo, "IMG_0001.HEIC", "image/heic", Proto.PAIR_MAIN, group)
            sendFile(session, video, "IMG_0001.MOV", "video/quicktime", Proto.PAIR_COMPANION, group)

            assertEquals("两个资源都要入库", 2, index.count())
            assertEquals(2, File(work, "parts").listFiles()!!.size)
            socket.close()
        } finally {
            server.stop()
        }
    }

    @Test
    fun `old senders without the tail fields still work`() {
        val work = File("build/testdata/pair-legacy").apply { deleteRecursively(); mkdirs() }
        val index = MemIndex()
        val server = GcatServer(
            identity = PeerIdentity(Crypto.randomBytes(16), "receiver"),
            pinProvider = { "111111" },
            index = index,
            sink = FilePartStore(File(work, "parts")),
            logger = Logger {},
            port = 0
        )
        val port = server.start()
        try {
            val socket = Socket("127.0.0.1", port)
            socket.soTimeout = 30_000
            val session = FrameSession(socket.getInputStream(), socket.getOutputStream())
            Handshake.client(session, Crypto.randomBytes(16), "android-tester", "111111")

            val bytes = ByteArray(50_000) { (it * 7 + 3).toByte() }
            sendFile(session, bytes, "PIC_0001.jpg", "image/jpeg", role = -1, group = null)

            assertEquals(1, index.count())
            socket.close()
        } finally {
            server.stop()
        }
    }

    /** role < 0 表示模拟老发送端：不带尾部字段。 */
    private fun sendFile(
        session: FrameSession,
        bytes: ByteArray,
        name: String,
        mime: String,
        role: Int,
        group: String?
    ) {
        val id = ContentId.of(Crc.crc32(bytes), Crc.crc32c(bytes), bytes.size.toLong())
        val writer = BodyWriter(160)
            .raw(id)
            .u64(bytes.size.toLong())
            .str(mime)
            .str(name)
            .i64(0L)
            .str("tester")
        if (role >= 0) {
            writer.u16(role)
            writer.str(group ?: "")
        }
        session.send(Proto.F_PUT_BEGIN, writer.bytes())

        val resume = session.recv()
        assertEquals(Proto.F_PUT_RESUME, resume.type)
        var offset = BodyReader(resume.body).u64()
        val remaining = (bytes.size - offset).toInt()
        if (remaining > 0) {
            session.send(
                Proto.F_DATA,
                BodyWriter(remaining + 12)
                    .u64(offset)
                    .u32(remaining.toLong())
                    .raw(bytes, offset.toInt(), remaining)
                    .bytes()
            )
        }
        session.send(Proto.F_PUT_END, BodyWriter().raw(id).bytes())
        val ack = session.recv()
        assertEquals(Proto.F_PUT_ACK, ack.type)
    }
}
