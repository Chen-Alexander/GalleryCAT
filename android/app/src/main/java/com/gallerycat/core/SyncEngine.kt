package com.gallerycat.core

import java.io.IOException
import java.net.InetSocketAddress
import java.net.Socket
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit

/** 用户主动停止同步。与网络错误区分开，不能被重连逻辑吞掉。 */
class SyncCancelledException(message: String = "已停止") : RuntimeException(message)

/**
 * 发送端引擎。按窗口推进：算指纹 → 批量 QUERY → 只传对端缺的。
 * 去重判定完全交给接收端（QUERY 结果），本地只缓存指纹，
 * 因此对端数据丢失后会自动补传，不需要相信任何本地"已发送"状态。
 */
class SyncEngine(
    private val source: MediaSource,
    private val cache: IdCache,
    private val listener: ProgressListener,
    private val chunkSize: Int = Proto.CHUNK,
    private val window: Int = 24,
    private val hashThreads: Int = 2
) {
    data class Outcome(var sent: Int = 0, var skipped: Int = 0, var failed: Int = 0, var bytes: Long = 0)

    @Volatile
    var cancelled: Boolean = false

    fun run(session: FrameSession, selfName: String): Outcome {
        val outcome = Outcome()
        val items = source.list()
        val total = items.size
        val totalBytes = items.sumOf { it.size }
        var doneFiles = 0
        var doneBytes = 0L
        var lastStats = System.currentTimeMillis()
        val startedAt = System.currentTimeMillis()

        listener.onLog("发现本机媒体 $total 个，共 ${formatBytes(totalBytes)}")

        fun emit(state: String, current: String) {
            val elapsed = ((System.currentTimeMillis() - startedAt).coerceAtLeast(1)) / 1000.0
            listener.onProgress(
                SendProgress(
                    state = state,
                    doneFiles = doneFiles,
                    totalFiles = total,
                    doneBytes = doneBytes,
                    totalBytes = totalBytes,
                    currentName = current,
                    speedBps = if (elapsed > 0) (doneBytes / elapsed).toLong() else 0L,
                    skipped = outcome.skipped
                )
            )
        }

        emit("准备中", "")

        val executor = Executors.newFixedThreadPool(hashThreads.coerceAtLeast(1))
        val uploadedIds = HashSet<String>()
        try {
            for (win in items.chunked(window)) {
                if (cancelled) throw SyncCancelledException()
                val ids = arrayOfNulls<ByteArray>(win.size)

                // 1) 解析指纹：缓存命中直接用，未命中并行计算
                val todo = ArrayList<Int>()
                for (i in win.indices) {
                    val id = cache.get(win[i].key, win[i].size, win[i].mtime)
                    if (id != null) ids[i] = id else todo.add(i)
                }
                if (todo.isNotEmpty()) {
                    emit("计算指纹", win[todo.first()].name)
                    val futures = todo.map { i ->
                        executor.submit<ByteArray?> {
                            runCatching {
                                val id = computeId(win[i])
                                cache.put(win[i].key, win[i].size, win[i].mtime, id)
                                id
                            }.getOrNull()
                        }
                    }
                    for ((k, i) in todo.withIndex()) {
                        ids[i] = runCatching { futures[k].get(120, TimeUnit.SECONDS) }.getOrNull()
                        if (ids[i] == null) {
                            outcome.failed++
                            doneFiles++
                            listener.onLog("无法读取: ${win[i].name}")
                        }
                    }
                }

                // 2) 批量询问对端
                val ready = win.indices.filter { ids[it] != null }
                if (ready.isEmpty()) continue
                emit("查询对端", "")
                val req = ready.map { ids[it]!! }
                val present = query(session, req)

                // 3) 只传缺的
                for ((k, i) in ready.withIndex()) {
                    if (cancelled) throw SyncCancelledException()
                    val item = win[i]
                    val id = ids[i]!!
                    if (present.getOrElse(k) { false }) {
                        outcome.skipped++
                        doneBytes += item.size
                        doneFiles++
                    } else if (id.toHex() in uploadedIds) {
                        // 同一批里出现同内容的不同文件：本地去重，省一次往返
                        outcome.skipped++
                        doneBytes += item.size
                        doneFiles++
                    } else {
                        emit("传输中", item.name)
                        val ok = try {
                            upload(session, item, id, selfName)
                        } catch (e: SyncCancelledException) {
                            throw e
                        } catch (e: Exception) {
                            // 取消时 socket 会被强制关闭，这里会抛 IOException；
                            // 不能把它当成"传输失败"，否则用户看到的是失败而不是已停止。
                            if (cancelled) throw SyncCancelledException()
                            listener.onLog("传输失败 ${item.name}: ${e.message}")
                            false
                        }
                        if (ok) {
                            uploadedIds.add(id.toHex())
                            outcome.sent++
                            outcome.bytes += item.size
                            doneBytes += item.size
                        } else {
                            outcome.failed++
                        }
                        doneFiles++
                    }

                    val now = System.currentTimeMillis()
                    if (now - lastStats > 2000) {
                        sendStats(session, doneFiles, total, doneBytes, totalBytes, item.name)
                        lastStats = now
                    }
                    emit("传输中", item.name)
                }
                val now = System.currentTimeMillis()
                if (now - lastStats > 2000 && win.isNotEmpty()) {
                    sendStats(session, doneFiles, total, doneBytes, totalBytes, win.last().name)
                    lastStats = now
                }
            }
        } finally {
            executor.shutdownNow()
        }

        emit("已完成", "")
        listener.onLog(
            "本轮: 新传 ${outcome.sent}，已存在跳过 ${outcome.skipped}，失败 ${outcome.failed}"
        )
        return outcome
    }

    private fun computeId(item: MediaItem): ByteArray {
        val hasher = ContentHasher()
        source.open(item).use { reader ->
            val buf = ByteArray(chunkSize)
            while (true) {
                val n = reader.read(buf, 0, buf.size)
                if (n <= 0) break
                hasher.update(buf, 0, n)
            }
        }
        if (hasher.bytesRead() != item.size) {
            throw IOException("读取长度不符: ${hasher.bytesRead()} != ${item.size}")
        }
        return hasher.finish()
    }

    private fun query(session: FrameSession, ids: List<ByteArray>): BooleanArray {
        val w = BodyWriter().u32(ids.size.toLong())
        for (id in ids) w.raw(id)
        session.send(Proto.F_QUERY, w.bytes())

        val f = session.recv()
        if (f.type == Proto.F_PING) {
            session.send(Proto.F_PONG, ByteArray(0))
            return query(session, ids)
        }
        if (f.type != Proto.F_QUERY_RESULT) throw ProtocolException("期望 QUERY_RESULT，收到 0x${f.type.toString(16)}")
        val r = BodyReader(f.body)
        val n = r.u32().toInt()
        if (n != ids.size) throw ProtocolException("QUERY_RESULT 数量不符: $n != ${ids.size}")
        val bits = r.raw((n + 7) / 8)
        return BooleanArray(n) { i -> ((bits[i / 8].toInt() ushr (i % 8)) and 1) == 1 }
    }

    private fun upload(session: FrameSession, item: MediaItem, id: ByteArray, selfName: String): Boolean {
        if (cancelled) throw SyncCancelledException()
        session.send(
            Proto.F_PUT_BEGIN,
            BodyWriter()
                .raw(id)
                .u64(item.size)
                .str(item.mime)
                .str(item.name)
                .i64(item.captured)
                .str(selfName)
                .bytes()
        )

        while (true) {
            val f = session.recv()
            when (f.type) {
                Proto.F_PUT_ACK -> return true
                Proto.F_PUT_RESUME -> {
                    val offset = BodyReader(f.body).u64()
                    if (offset > item.size) throw ProtocolException("对端偏移超过文件长度: $offset > ${item.size}")
                    streamData(session, item, offset)
                    session.send(Proto.F_PUT_END, BodyWriter().raw(id).bytes())
                }
                Proto.F_PUT_FAIL -> {
                    val r = BodyReader(f.body)
                    val code = r.u16()
                    val msg = runCatching { r.str() }.getOrDefault("")
                    listener.onLog("对端拒绝($code): $msg")
                    return false
                }
                Proto.F_PING -> session.send(Proto.F_PONG, ByteArray(0))
                Proto.F_PONG -> { /* 忽略 */ }
                else -> throw ProtocolException("传输中收到意外帧 0x${f.type.toString(16)}")
            }
        }
    }

    private fun streamData(session: FrameSession, item: MediaItem, offset: Long) {
        source.open(item).use { reader ->
            reader.seek(offset)
            var sent = offset
            val buf = ByteArray(chunkSize)
            while (true) {
                if (cancelled) throw SyncCancelledException()
                val n = reader.read(buf, 0, buf.size)
                if (n <= 0) break
                session.send(
                    Proto.F_DATA,
                    BodyWriter(n + 12)
                        .u64(sent)
                        .u32(n.toLong())
                        .raw(buf, 0, n)
                        .bytes()
                )
                sent += n
            }
            if (sent != item.size) {
                throw IOException("读取长度不符: $sent != ${item.size}")
            }
        }
    }

    private fun sendStats(
        session: FrameSession,
        done: Int,
        total: Int,
        doneBytes: Long,
        totalBytes: Long,
        current: String
    ) {
        runCatching {
            session.send(
                Proto.F_STATS,
                BodyWriter()
                    .u32(done.toLong())
                    .u32(total.toLong())
                    .u64(doneBytes)
                    .u64(totalBytes)
                    .str(current.take(200))
                    .bytes()
            )
        }
    }
}

/**
 * 发起端：负责连接、握手、重试退避。断线后整体重跑 SyncEngine，
 * 由于指纹已缓存、对端按 QUERY 回答，重跑只会补传缺的部分（天然断点续传）。
 */
class SyncClient(
    private val identity: PeerIdentity,
    private val engine: SyncEngine,
    private val logger: Logger = Logger {},
    private val maxAttempts: Int = 6
) {
    @Volatile
    private var activeSocket: Socket? = null

    @Volatile
    private var aborted: Boolean = false

    /**
     * 用户点「停止同步」时调用。
     * 光给协程发 cancel 打断不了阻塞的 socket 读写，必须把连接关掉，
     * 让 read/write 抛异常退出，同时置位标志避免重连逻辑又把连接拉起来。
     */
    fun abort() {
        aborted = true
        runCatching { activeSocket?.close() }
    }

    fun syncTo(host: String, port: Int, pin: String): SyncEngine.Outcome {
        var attempt = 0
        var total = SyncEngine.Outcome()
        while (true) {
            if (aborted) throw SyncCancelledException()
            attempt++
            try {
                Socket().use { socket ->
                    activeSocket = socket
                    socket.tcpNoDelay = true
                    socket.soTimeout = 60_000
                    socket.connect(InetSocketAddress(host, port), 10_000)
                    val session = FrameSession(socket.getInputStream(), socket.getOutputStream())
                    val hs = Handshake.client(session, identity.id, identity.name, pin)
                    logger.log("已连接 ${hs.peer.name}")
                    val outcome = engine.run(session, identity.name)
                    total = SyncEngine.Outcome(
                        total.sent + outcome.sent,
                        total.skipped + outcome.skipped,
                        total.failed + outcome.failed,
                        total.bytes + outcome.bytes
                    )
                    runCatching { session.send(Proto.F_BYE, ByteArray(0)) }
                    return total
                }
            } catch (e: SyncCancelledException) {
                throw e
            } catch (e: AuthException) {
                throw e
            } catch (e: Exception) {
                if (aborted || engine.cancelled) throw SyncCancelledException()
                logger.log("连接失败(第 $attempt 次): ${e.message}")
                if (attempt >= maxAttempts) throw e
                val backoff = minOf(30_000L, 1000L shl minOf(attempt - 1, 5))
                try {
                    Thread.sleep(backoff)
                } catch (ie: InterruptedException) {
                    Thread.currentThread().interrupt()
                    if (aborted) throw SyncCancelledException()
                    return total
                }
            } finally {
                activeSocket = null
            }
        }
    }
}

fun formatBytes(b: Long): String {
    if (b < 1024) return "$b B"
    val kb = b / 1024.0
    if (kb < 1024) return String.format("%.1f KB", kb)
    val mb = kb / 1024.0
    if (mb < 1024) return String.format("%.1f MB", mb)
    val gb = mb / 1024.0
    return String.format("%.2f GB", gb)
}
