package com.gallerycat

import android.content.Context
import android.content.SharedPreferences
import android.os.Build
import com.gallerycat.core.AuthException
import com.gallerycat.core.Crypto
import com.gallerycat.core.GcatServer
import com.gallerycat.core.Logger
import com.gallerycat.core.PeerIdentity
import com.gallerycat.core.ReceiveProgress
import com.gallerycat.core.ProgressListener
import com.gallerycat.core.SendProgress
import com.gallerycat.core.SyncCancelledException
import com.gallerycat.core.SyncClient
import com.gallerycat.core.SyncEngine
import com.gallerycat.core.toHex
import com.gallerycat.data.AndroidIndex
import com.gallerycat.data.BaselineScanner
import com.gallerycat.data.MediaStoreSink
import com.gallerycat.data.MediaStoreSource
import com.gallerycat.net.LanDiscovery
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * 全局状态与编排：身份、PIN、索引、仓库端、发现、同步任务。
 * 单例，随进程存活；前台服务负责保活。
 */
object AppState {

    private lateinit var appContext: Context
    private lateinit var prefs: SharedPreferences

    val logs = MutableStateFlow<List<String>>(emptyList())
    val peers = MutableStateFlow<List<LanDiscovery.Peer>>(emptyList())
    val progress = MutableStateFlow<SendProgress?>(null)
    /** 本机作为仓库端（接收方）时的实时进度；空闲时为 null。 */
    val receiveProgress = MutableStateFlow<ReceiveProgress?>(null)
    val receiving = MutableStateFlow(false)
    val syncing = MutableStateFlow(false)
    val baselineText = MutableStateFlow<String?>(null)
    val baselineCompleted = MutableStateFlow(false)
    val pin = MutableStateFlow("000000")
    val indexedCount = MutableStateFlow(0)
    val deviceName = MutableStateFlow("")

    lateinit var identity: PeerIdentity
        private set
    lateinit var index: AndroidIndex
        private set
    lateinit var sink: MediaStoreSink
        private set
    lateinit var discovery: LanDiscovery
        private set

    private var server: GcatServer? = null
    private var syncJob: Job? = null
    private var baselineJob: Job? = null
    private var multicastLock: android.net.wifi.WifiManager.MulticastLock? = null

    @Volatile
    private var activeEngine: SyncEngine? = null

    @Volatile
    private var activeClient: SyncClient? = null

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    /** 仅测试用：发送端只发 Pictures/GalleryCATTest 下的图，避免动用户真实相册。 */
    @Volatile
    var debugTestOnly: Boolean = false

    /** 用户本次会话主动关掉了接收模式，onResume 不应再自动打开。 */
    @Volatile
    var userDisabledReceiving: Boolean = false

    @Synchronized
    fun init(context: Context) {
        if (::appContext.isInitialized) return
        appContext = context.applicationContext
        prefs = appContext.getSharedPreferences("gcat", Context.MODE_PRIVATE)

        val idHex = prefs.getString("device_id", null) ?: Crypto.randomBytes(16).toHex().also {
            prefs.edit().putString("device_id", it).apply()
        }
        val name = prefs.getString("device_name", null) ?: buildDeviceName()
        val savedPin = prefs.getString("pin", null) ?: randomPin().also {
            prefs.edit().putString("pin", it).apply()
        }

        identity = PeerIdentity(
            id = com.gallerycat.core.hexToBytes(idHex),
            name = name
        )
        pin.value = savedPin
        deviceName.value = name
        index = AndroidIndex(appContext)
        sink = MediaStoreSink(appContext, index)
        discovery = LanDiscovery(appContext, idHex) { log(it) }
        discovery.onPeersChanged = { peers.value = it }
        indexedCount.value = index.rawCount()
        // 老版本升级上来时索引里已有内容，视为基线已完成
        baselineCompleted.value = prefs.getBoolean("baseline_done", false) || index.rawCount() > 0
        log("本机: $name")
    }

    /** 「厂商 + 型号」，例如 `Xiaomi 24069RA21C`、`Vivo V2272A`，用于设备列表展示。 */
    private fun buildDeviceName(): String {
        val vendor = Build.MANUFACTURER.orEmpty().trim()
            .ifBlank { Build.BRAND.orEmpty().trim() }
            .replaceFirstChar { if (it.isLowerCase()) it.titlecase(Locale.US) else it.toString() }
        val model = Build.MODEL.orEmpty().trim()
        return listOf(vendor, model)
            .filter { it.isNotEmpty() }
            .joinToString(" ")
            .ifBlank { "Android" }
    }

    fun log(msg: String) {
        android.util.Log.i("GalleryCat", msg)
        val ts = SimpleDateFormat("HH:mm:ss", Locale.US).format(Date())
        val line = "[$ts] $msg"
        val cur = logs.value
        val next = if (cur.size >= 300) cur.drop(1) + line else cur + line
        logs.value = next
    }

    /** 供 adb 测试读取当前状态。 */
    fun logStatus() {
        log(
            "STATUS indexed=${indexedCount.value} baseline=${baselineCompleted.value} " +
                "receiving=${receiving.value} syncing=${syncing.value} " +
                "peers=${peers.value.size} progress=${progress.value?.let { "${it.doneFiles}/${it.totalFiles}" } ?: "-"}"
        )
    }

    /** 供 adb 测试读取已发现的对端。 */
    fun logPeers() {
        val list = peers.value
        if (list.isEmpty()) {
            log("PEER none")
            return
        }
        for (p in list) log("PEER ${p.name} ${p.host}:${p.port}")
    }

    fun regeneratePin(): String {
        val p = randomPin()
        prefs.edit().putString("pin", p).apply()
        pin.value = p
        log("配对码已重置: $p")
        return p
    }

    fun startReceiving(): Boolean {
        if (receiving.value) return true
        // 硬性前置条件：没做完基线索引就开接收，QUERY 会把本机已有照片误报为"没有"，
        // 结果是重复落库 —— 这正是用户最不能接受的情况。
        if (!baselineCompleted.value) {
            log("拒绝开启接收：请先完成基线索引，否则会重复接收本机已有照片")
            return false
        }
        return try {
            sink.cleanupStale()
            receiveProgress.value = null
            val s = GcatServer(
                identity = identity,
                pinProvider = { pin.value },
                index = index,
                sink = sink,
                logger = Logger { log(it) },
                onReceiveProgress = { p ->
                    val previous = receiveProgress.value
                    receiveProgress.value = p
                    if (previous == null || previous.doneFiles != p.doneFiles) {
                        // 入库计数随接收实时刷新（UI 的“已索引内容”）
                        indexedCount.value = index.rawCount()
                    }
                }
            )
            s.start()
            server = s
            discovery.advertise(s.boundPort, identity.name)
            receiving.value = true
            log("接收模式已开启，配对码 ${pin.value}")
            true
        } catch (e: Exception) {
            log("开启接收失败: ${e.message}")
            runCatching { server?.stop() }
            server = null
            false
        }
    }

    fun stopReceiving() {
        runCatching { server?.stop() }
        server = null
        discovery.stopAdvertise()
        receiving.value = false
        receiveProgress.value = null
        log("接收模式已关闭")
    }

    fun startBrowsing() {
        acquireMulticastLock()
        discovery.startBrowse()
        peers.value = discovery.currentPeers()
    }

    fun stopBrowsing() {
        discovery.stopBrowse()
        releaseMulticastLock()
        peers.value = emptyList()
    }

    /**
     * Android 上 mDNS 收包依赖组播；部分 ROM（尤其省电模式下）会过滤组播，
     * 导致 NsdManager 一直发现不到对方。浏览期间持有 MulticastLock 可避免这个问题。
     */
    private fun acquireMulticastLock() {
        if (multicastLock != null) return
        runCatching {
            val wm = appContext.getSystemService(Context.WIFI_SERVICE) as android.net.wifi.WifiManager
            multicastLock = wm.createMulticastLock("gcat-mdns").apply {
                setReferenceCounted(false)
                acquire()
            }
            log("已持有组播锁，开始监听广播包")
        }
    }

    private fun releaseMulticastLock() {
        multicastLock?.let { lock ->
            runCatching { if (lock.isHeld) lock.release() }
        }
        multicastLock = null
    }

    fun sync(peer: LanDiscovery.Peer, pinCode: String) {
        if (syncing.value) {
            log("已有同步任务在进行")
            return
        }
        syncJob = scope.launch {
            syncing.value = true
            progress.value = SendProgress("准备中", 0, 0, 0, 0, "", 0, 0)
            try {
                log("开始同步到 ${peer.name} (${peer.host}:${peer.port})")
                val source = MediaStoreSource(appContext, testOnly = debugTestOnly)
                val listener = object : ProgressListener {
                    override fun onProgress(p: SendProgress) {
                        progress.value = p
                    }

                    override fun onLog(line: String) {
                        log(line)
                    }
                }
                val engine = SyncEngine(source, index, listener)
                val client = SyncClient(identity, engine, Logger { log(it) })
                activeEngine = engine
                activeClient = client
                val outcome = client.syncTo(peer.host, peer.port, pinCode)
                log("同步结束: 新增 ${outcome.sent}，已存在 ${outcome.skipped}，失败 ${outcome.failed}")
                indexedCount.value = index.rawCount()
            } catch (e: SyncCancelledException) {
                log("同步已停止（已传部分保留在对方设备，下次会从断点续传）")
            } catch (e: AuthException) {
                log("认证失败: ${e.message}（请在对方设备上核对配对码）")
            } catch (e: Exception) {
                log("同步失败: ${e.message}")
            } finally {
                activeEngine = null
                activeClient = null
                syncing.value = false
                progress.value = null
            }
        }
    }

    /**
     * 停止同步。注意：只在 UI 上把状态清掉是没用的 ——
     * 传输是阻塞式 socket I/O，协程取消打断不了它，必须关掉连接并置取消标志。
     */
    fun cancelSync() {
        val engine = activeEngine
        val client = activeClient
        val receiving = server?.hasActiveSession() == true
        if (engine == null && client == null && !receiving) {
            log("当前没有正在进行的同步")
            syncing.value = false
            progress.value = null
            return
        }
        engine?.cancelled = true
        client?.abort()
        server?.abortActiveSession()
        syncJob?.cancel()
        progress.value = SendProgress("正在停止…", 0, 0, 0, 0, "", 0, 0)
        log("已请求停止…")
    }

    fun startBaseline() {
        if (baselineJob?.isActive == true) return
        baselineJob = scope.launch {
            val scanner = BaselineScanner(appContext, index)
            baselineText.value = "准备扫描…"
            log("开始基线索引（首次会比较久，可随时关闭 App 后重跑）")
            try {
                val added = scanner.run { p ->
                    baselineText.value = "已处理 ${p.done}/${p.total} · 新增 ${p.newIndexed} · 已索引 ${p.alreadyIndexed}  ${p.current}"
                }
                indexedCount.value = index.rawCount()
                baselineCompleted.value = true
                prefs.edit().putBoolean("baseline_done", true).apply()
                baselineText.value = null
                log("基线索引完成，新增 $added 条")
            } catch (e: Exception) {
                baselineText.value = null
                log("基线索引失败: ${e.message}")
            }
        }
    }

    fun stopBaseline() {
        baselineJob?.cancel()
        baselineText.value = null
    }

    private fun randomPin(): String {
        val bytes = Crypto.randomBytes(4)
        val n = ((bytes[0].toInt() and 0xFF) shl 24) or ((bytes[1].toInt() and 0xFF) shl 16) or
            ((bytes[2].toInt() and 0xFF) shl 8) or (bytes[3].toInt() and 0xFF)
        return String.format(Locale.US, "%06d", (n ushr 1) % 1000000)
    }
}
