package com.gallerycat.core

import java.io.IOException
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.net.SocketTimeoutException

/**
 * 接收端（仓库端）。监听 TCP，握手后处理 QUERY / PUT_* / PING / BYE。
 * 一个连接同一时刻只处理一个文件，重复 PUT_BEGIN 是幂等的。
 */
class GcatServer(
    private val identity: PeerIdentity,
    private val pinProvider: () -> String,
    private val index: ContentIndex,
    private val sink: PartStore,
    private val logger: Logger = Logger {},
    private val port: Int = Proto.PORT,
    /** 接收进度回调（后台线程调用），只赋值给 StateFlow，不要在这里直接碰 UI。 */
    private val onReceiveProgress: ((ReceiveProgress) -> Unit)? = null
) {
    @Volatile
    private var running = false
    @Volatile
    private var serverSocket: ServerSocket? = null
    private var acceptThread: Thread? = null
    private val guard = AttemptGuard()

    @Volatile
    var boundPort: Int = 0
        private set

    @Volatile
    var activeConnections: Int = 0
        private set

    @Volatile
    private var activeSocket: Socket? = null

    /** 最近一次连接是否仍在进行（用于接收端「停止」）。 */
    fun hasActiveSession(): Boolean = activeSocket?.isClosed == false || activeConnections > 0

    /** 用户点「停止」时，接收端也要能立刻断开当前连接，否则对端会继续发。 */
    fun abortActiveSession() {
        runCatching { activeSocket?.close() }
    }

    @Synchronized
    fun start(): Int {
        if (running) return boundPort
        val ss = ServerSocket()
        ss.reuseAddress = true
        ss.bind(InetSocketAddress(port))
        serverSocket = ss
        boundPort = ss.localPort
        running = true
        acceptThread = Thread({ acceptLoop(ss) }, "gcat-accept").apply {
            isDaemon = true
            start()
        }
        logger.log("仓库端已启动，端口 $boundPort")
        return boundPort
    }

    @Synchronized
    fun stop() {
        running = false
        runCatching { serverSocket?.close() }
        serverSocket = null
        logger.log("仓库端已停止")
    }

    private fun acceptLoop(ss: ServerSocket) {
        while (running) {
            val socket = try {
                ss.accept()
            } catch (e: IOException) {
                if (running) logger.log("accept 异常: ${e.message}")
                break
            }
            Thread({ handleConnection(socket) }, "gcat-conn").apply {
                isDaemon = true
                start()
            }
        }
    }

    private fun handleConnection(socket: Socket) {
        activeConnections++
        activeSocket = socket
        var peerName = "?"
        // 接收进度（只在本连接线程内维护，通过回调发给 UI）
        var doneFiles = 0
        var doneBytes = 0L
        var skipped = 0
        var currentName = ""
        var currentOffset = 0L
        var currentSize = 0L
        var sessionStartNs = System.nanoTime()
        var lastEmitNs = 0L
        fun emit(active: Boolean, force: Boolean) {
            val callback = onReceiveProgress ?: return
            val now = System.nanoTime()
            if (!force && now - lastEmitNs < 200_000_000L) return
            lastEmitNs = now
            val elapsedSec = ((now - sessionStartNs) / 1_000_000_000.0).coerceAtLeast(0.001)
            callback(
                ReceiveProgress(
                    active = active,
                    peerName = peerName,
                    doneFiles = doneFiles,
                    doneBytes = doneBytes,
                    currentName = currentName,
                    currentOffset = currentOffset,
                    currentSize = currentSize,
                    skipped = skipped,
                    speedBps = ((doneBytes + currentOffset) / elapsedSec).toLong()
                )
            )
        }
        try {
            socket.tcpNoDelay = true
            socket.soTimeout = 60_000
            val session = FrameSession(socket.getInputStream(), socket.getOutputStream())
            val hs = Handshake.server(session, identity.id, identity.name, pinProvider(), guard)
            peerName = hs.peer.name
            logger.log("已认证: $peerName")
            sessionStartNs = System.nanoTime()
            emit(true, true)

            var curId: ByteArray? = null
            var curSize = 0L
            var curMeta: IncomingMeta? = null
            var expected = 0L

            while (true) {
                val f = try {
                    session.recv()
                } catch (e: SocketTimeoutException) {
                    logger.log("对端 $peerName 超时断开")
                    break
                }
                when (f.type) {
                    Proto.F_QUERY -> {
                        val r = BodyReader(f.body)
                        val n = r.u32().toInt()
                        if (n <= 0 || n > Proto.QUERY_BATCH) throw ProtocolException("QUERY 数量非法: $n")
                        val ids = ArrayList<ByteArray>(n)
                        repeat(n) { ids.add(r.raw(Proto.ID_BYTES)) }
                        val bits = index.bits(ids)
                        val arr = ByteArray((n + 7) / 8)
                        for (i in 0 until n) {
                            if (bits[i]) arr[i / 8] = (arr[i / 8].toInt() or (1 shl (i % 8))).toByte()
                        }
                        session.send(
                            Proto.F_QUERY_RESULT,
                            BodyWriter().u32(n.toLong()).raw(arr).bytes()
                        )
                    }

                    Proto.F_PUT_BEGIN -> {
                        val r = BodyReader(f.body)
                        val id = r.raw(Proto.ID_BYTES)
                        val size = r.u64()
                        val mime = r.str()
                        val name = r.str()
                        val captured = r.i64()
                        val device = r.str()
                        // v1.1 可选尾部字段：老发送端没有，读不到就按普通文件处理
                        val pairRole = if (r.remaining() >= 2) r.u16() else Proto.PAIR_NONE
                        val pairGroup = if (r.remaining() >= 2) r.str() else ""
                        if (pairRole != Proto.PAIR_NONE) {
                            logger.log(
                                "配对资源 role=$pairRole group=${pairGroup.take(64)}（Android 端按独立文件入库）"
                            )
                        }

                        if (ContentId.size(id) != size) {
                            session.send(
                                Proto.F_PUT_FAIL,
                                BodyWriter().u16(Proto.E_PROTO).str("指纹中的长度与声明不符").bytes()
                            )
                            curId = null
                            continue
                        }

                        val existing = index.pathOf(id)
                        if (existing != null && index.has(id)) {
                            logger.log("重复内容，跳过: ${name.take(40)}")
                            session.send(
                                Proto.F_PUT_ACK,
                                BodyWriter().u8(1).str(existing).bytes()
                            )
                            curId = null
                            skipped += 1
                            emit(true, true)
                            continue
                        }
                        val meta = IncomingMeta(name, mime, captured, device)
                        val offset = try {
                            sink.begin(id, size, meta)
                        } catch (e: SpaceException) {
                            session.send(
                                Proto.F_PUT_FAIL,
                                BodyWriter().u16(Proto.E_SPACE).str("空间不足").bytes()
                            )
                            curId = null
                            continue
                        }
                        curId = id
                        curSize = size
                        curMeta = meta
                        expected = offset
                        logger.log("接收 ${name.take(40)} ($size B)，从 $offset 继续")
                        currentName = name.take(80)
                        currentOffset = offset
                        currentSize = size
                        session.send(Proto.F_PUT_RESUME, BodyWriter().u64(offset).bytes())
                        emit(true, true)
                    }

                    Proto.F_DATA -> {
                        val id = curId ?: throw ProtocolException("未 PUT_BEGIN 就收到 DATA")
                        val r = BodyReader(f.body)
                        val seq = r.u64()
                        val len = r.u32().toInt()
                        if (seq != expected) {
                            logger.log("偏移不连续: 期望 $expected 实际 $seq")
                            sink.abort(id)
                            curId = null
                            session.send(
                                Proto.F_PUT_FAIL,
                                BodyWriter().u16(Proto.E_PROTO).str("偏移不连续，请重传").bytes()
                            )
                            continue
                        }
                        val data = r.raw(len)
                        sink.write(id, expected, data, 0, len)
                        expected += len
                        if (expected > curSize) throw ProtocolException("接收字节超过声明长度")
                        currentOffset = expected
                        emit(true, false)
                    }

                    Proto.F_PUT_END -> {
                        val id = curId ?: throw ProtocolException("未 PUT_BEGIN 就收到 PUT_END")
                        val r = BodyReader(f.body)
                        val echo = r.raw(Proto.ID_BYTES)
                        if (!echo.contentEquals(id)) {
                            sink.abort(id)
                            curId = null
                            session.send(
                                Proto.F_PUT_FAIL,
                                BodyWriter().u16(Proto.E_PROTO).str("PUT_END 指纹不一致").bytes()
                            )
                            continue
                        }
                        if (expected != curSize) {
                            sink.abort(id)
                            curId = null
                            session.send(
                                Proto.F_PUT_FAIL,
                                BodyWriter().u16(Proto.E_PROTO).str("长度不足: $expected/$curSize").bytes()
                            )
                            continue
                        }
                        try {
                            val path = sink.finish(id)
                            index.put(id, curSize, path, curMeta?.captured ?: 0L, peerName)
                            session.send(Proto.F_PUT_ACK, BodyWriter().u8(1).str(path).bytes())
                            logger.log("已入库: $path")
                            doneFiles += 1
                            doneBytes += curSize
                            currentOffset = curSize
                            emit(true, true)
                        } catch (e: HashMismatchException) {
                            sink.abort(id)
                            session.send(
                                Proto.F_PUT_FAIL,
                                BodyWriter().u16(Proto.E_HASH).str("内容指纹校验失败").bytes()
                            )
                            logger.log("指纹校验失败，已丢弃: ${curMeta?.name}")
                        } catch (e: SpaceException) {
                            session.send(
                                Proto.F_PUT_FAIL,
                                BodyWriter().u16(Proto.E_SPACE).str("空间不足").bytes()
                            )
                        } finally {
                            curId = null
                            curMeta = null
                        }
                    }

                    Proto.F_PING -> session.send(Proto.F_PONG, ByteArray(0))
                    Proto.F_STATS -> { /* 仅用于 UI，忽略 */ }
                    Proto.F_BYE -> {
                        logger.log("对端 $peerName 结束会话")
                        break
                    }
                    else -> { /* 未知帧类型按协议跳过 */ }
                }
            }
            runCatching { socket.close() }
        } catch (e: Exception) {
            logger.log("连接异常($peerName): ${e.message}")
            runCatching { socket.close() }
        } finally {
            if (activeSocket === socket) activeSocket = null
            activeConnections--
            emit(false, true)
        }
    }
}
