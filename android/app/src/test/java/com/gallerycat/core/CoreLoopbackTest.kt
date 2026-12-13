package com.gallerycat.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.io.RandomAccessFile
import java.util.concurrent.ConcurrentHashMap

/**
 * 端到端回环测试：真的起一个 GcatServer，真的用 SyncClient 连上去传文件。
 * 覆盖：去重（含同内容不同文件名）、断点续传（预置半截 .part）、错误配对码。
 */
class CoreLoopbackTest {

    // ---------- 测试替身 ----------

    private class MemIndex : ContentIndex {
        val rows = ConcurrentHashMap<String, String>()
        override fun has(id: ByteArray): Boolean = rows.containsKey(id.toHex())
        override fun pathOf(id: ByteArray): String? = rows[id.toHex()]
        override fun bits(ids: List<ByteArray>): BooleanArray =
            BooleanArray(ids.size) { rows.containsKey(ids[it].toHex()) }

        override fun put(id: ByteArray, size: Long, path: String, captured: Long, origin: String) {
            rows[id.toHex()] = path
        }

        override fun count(): Int = rows.size
    }

    private class FilePartStore(private val dir: File) : PartStore {
        val beginOffsets = ConcurrentHashMap<String, Long>()
        private val handles = ConcurrentHashMap<String, RandomAccessFile>()

        override fun begin(id: ByteArray, size: Long, meta: IncomingMeta): Long {
            dir.mkdirs()
            val f = File(dir, id.toHex() + ".part")
            val raf = RandomAccessFile(f, "rw")
            handles[id.toHex()] = raf
            val offset = f.length()
            beginOffsets[id.toHex()] = offset
            return offset
        }

        override fun write(id: ByteArray, offset: Long, data: ByteArray, off: Int, len: Int) {
            val raf = handles[id.toHex()] ?: error("no handle")
            check(raf.length() == offset) { "偏移不符 ${raf.length()} != $offset" }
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
                throw HashMismatchException("内容指纹不匹配")
            }
            return f.absolutePath
        }

        override fun abort(id: ByteArray) {
            handles.remove(id.toHex())?.close()
            File(dir, id.toHex() + ".part").delete()
        }

        override fun freeBytes(): Long = 10L * 1024 * 1024 * 1024
    }

    private class DirSource(private val files: List<File>) : MediaSource {
        override fun list(): List<MediaItem> = files.map {
            MediaItem(
                key = it.absolutePath,
                size = it.length(),
                name = it.name,
                mime = "image/jpeg",
                captured = 0L,
                mtime = it.lastModified()
            )
        }

        override fun open(item: MediaItem): ItemReader {
            val raf = RandomAccessFile(File(item.key), "r")
            return object : ItemReader {
                override fun seek(offset: Long) = raf.seek(offset)
                override fun read(buf: ByteArray, off: Int, len: Int): Int = raf.read(buf, off, len)
                override fun close() = raf.close()
            }
        }
    }

    private class SilentProgress : ProgressListener {
        val logs = ArrayList<String>()
        override fun onProgress(p: SendProgress) {}
        override fun onLog(line: String) {
            logs.add(line)
        }
    }

    private class MapCache : IdCache {
        private val map = HashMap<String, ByteArray>()
        override fun get(key: String, size: Long, mtime: Long): ByteArray? = map["$key|$size|$mtime"]
        override fun put(key: String, size: Long, mtime: Long, id: ByteArray) {
            map["$key|$size|$mtime"] = id
        }
    }

    // ---------- 用例 ----------

    @Test
    fun `transfers once and never duplicates`() {
        val work = File("build/testdata/basic").apply { deleteRecursively(); mkdirs() }
        val srcDir = File(work, "src").apply { mkdirs() }
        val a = File(srcDir, "a.jpg").apply { writeBytes(bytes(300_000, 1)) }
        val b = File(srcDir, "b.jpg").apply { writeBytes(bytes(120_000, 2)) }
        // 同内容不同文件名：必须只落一份
        val dup = File(srcDir, "a-copy.jpg").apply { writeBytes(a.readBytes()) }

        val index = MemIndex()
        val parts = FilePartStore(File(work, "parts"))
        val server = GcatServer(
            identity = PeerIdentity(randomId(), "receiver"),
            pinProvider = { "123456" },
            index = index,
            sink = parts,
            logger = Logger {},
            port = 0
        )
        val port = server.start()
        try {
            val engine = SyncEngine(DirSource(listOf(a, b, dup)), MapCache(), SilentProgress(), window = 8)
            val first = SyncClient(PeerIdentity(randomId(), "sender"), engine, Logger {})
                .syncTo("127.0.0.1", port, "123456")

            assertEquals("应上传 2 个唯一内容", 2, first.sent)
            assertEquals("重复内容应被跳过", 1, first.skipped)
            assertEquals(2, index.count())
            assertEquals(2, File(work, "parts").listFiles()!!.size)

            // 第二次同步：全部跳过，不产生新文件
            val engine2 = SyncEngine(DirSource(listOf(a, b, dup)), MapCache(), SilentProgress(), window = 8)
            val second = SyncClient(PeerIdentity(randomId(), "sender"), engine2, Logger {})
                .syncTo("127.0.0.1", port, "123456")
            assertEquals(0, second.sent)
            assertEquals(3, second.skipped)
            assertEquals(2, File(work, "parts").listFiles()!!.size)
        } finally {
            server.stop()
        }
    }

    @Test
    fun `resumes from existing partial file`() {
        val work = File("build/testdata/resume").apply { deleteRecursively(); mkdirs() }
        val srcDir = File(work, "src").apply { mkdirs() }
        val payload = bytes(500_000, 9)
        val f = File(srcDir, "big.jpg").apply { writeBytes(payload) }

        val id = ContentId.of(Crc.crc32(payload), Crc.crc32c(payload), payload.size.toLong())
        val partDir = File(work, "parts").apply { mkdirs() }
        File(partDir, id.toHex() + ".part").writeBytes(payload.copyOfRange(0, 200_000))

        val index = MemIndex()
        val parts = FilePartStore(partDir)
        val server = GcatServer(
            identity = PeerIdentity(randomId(), "receiver"),
            pinProvider = { "654321" },
            index = index,
            sink = parts,
            logger = Logger {},
            port = 0
        )
        val port = server.start()
        try {
            val engine = SyncEngine(DirSource(listOf(f)), MapCache(), SilentProgress())
            val outcome = SyncClient(PeerIdentity(randomId(), "sender"), engine, Logger {})
                .syncTo("127.0.0.1", port, "654321")

            assertEquals(1, outcome.sent)
            assertEquals("应从已有 200000 字节处继续", 200_000L, parts.beginOffsets[id.toHex()])
            assertEquals(1, index.count())
        } finally {
            server.stop()
        }
    }

    @Test
    fun `wrong pin is rejected`() {
        val work = File("build/testdata/auth").apply { deleteRecursively(); mkdirs() }
        val index = MemIndex()
        val server = GcatServer(
            identity = PeerIdentity(randomId(), "receiver"),
            pinProvider = { "111111" },
            index = index,
            sink = FilePartStore(File(work, "parts")),
            logger = Logger {},
            port = 0
        )
        val port = server.start()
        try {
            val engine = SyncEngine(DirSource(emptyList()), MapCache(), SilentProgress())
            var failed = false
            try {
                SyncClient(PeerIdentity(randomId(), "sender"), engine, Logger {}, maxAttempts = 1)
                    .syncTo("127.0.0.1", port, "222222")
            } catch (e: AuthException) {
                failed = true
            }
            assertTrue("错误配对码必须被拒绝", failed)
        } finally {
            server.stop()
        }
    }

    // ---------- 工具 ----------

    private fun randomId(): ByteArray = Crypto.randomBytes(16)

    private fun bytes(n: Int, seed: Int): ByteArray = ByteArray(n) { ((it * 37 + seed * 131) and 0xFF).toByte() }
}
