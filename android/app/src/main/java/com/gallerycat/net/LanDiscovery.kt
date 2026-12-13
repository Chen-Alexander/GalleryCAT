package com.gallerycat.net

import android.content.Context
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import com.gallerycat.core.Proto

/**
 * 局域网发现：mDNS 广播 + 浏览，服务类型 _gcat._tcp。
 * NsdManager 同一时刻只允许一个 resolve，这里用队列串行化。
 */
class LanDiscovery(
    context: Context,
    private val selfId: String,
    private val log: (String) -> Unit
) {
    data class Peer(val id: String, val name: String, val host: String, val port: Int)

    var onPeersChanged: ((List<Peer>) -> Unit)? = null

    private val nsd = context.getSystemService(Context.NSD_SERVICE) as NsdManager
    private var registration: NsdManager.RegistrationListener? = null
    private var discovery: NsdManager.DiscoveryListener? = null

    private val peers = LinkedHashMap<String, Peer>()
    private val serviceToPeer = HashMap<String, String>()
    private val lock = Any()
    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false

    fun advertise(port: Int, deviceName: String) {
        stopAdvertise()
        val info = NsdServiceInfo().apply {
            serviceName = "gcat-" + selfId.take(6)
            serviceType = Proto.SERVICE_TYPE
            setPort(port)
            setAttribute("id", selfId)
            setAttribute("name", deviceName)
            setAttribute("v", "1")
        }
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(si: NsdServiceInfo) {
                log("已广播: ${si.serviceName}")
            }

            override fun onRegistrationFailed(si: NsdServiceInfo, err: Int) {
                log("广播失败: $err")
            }

            override fun onServiceUnregistered(si: NsdServiceInfo) {}

            override fun onUnregistrationFailed(si: NsdServiceInfo, err: Int) {}
        }
        registration = listener
        runCatching { nsd.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener) }
            .onFailure { log("注册服务异常: ${it.message}") }
    }

    fun stopAdvertise() {
        val r = registration ?: return
        registration = null
        runCatching { nsd.unregisterService(r) }
    }

    fun startBrowse() {
        if (discovery != null) return
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(serviceType: String) {
                log("开始搜索附近设备")
            }

            override fun onServiceFound(info: NsdServiceInfo) {
                if (info.serviceType.contains("_gcat")) enqueueResolve(info)
            }

            override fun onServiceLost(info: NsdServiceInfo) {
                synchronized(lock) {
                    serviceToPeer.remove(info.serviceName)?.let { peers.remove(it) }
                }
                notifyPeers()
            }

            override fun onDiscoveryStopped(serviceType: String) {}

            override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
                log("搜索启动失败: $errorCode")
            }

            override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {}
        }
        discovery = listener
        runCatching { nsd.discoverServices(Proto.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener) }
            .onFailure { log("搜索异常: ${it.message}") }
    }

    fun stopBrowse() {
        val d = discovery ?: return
        discovery = null
        runCatching { nsd.stopServiceDiscovery(d) }
        synchronized(lock) {
            peers.clear()
            serviceToPeer.clear()
            resolveQueue.clear()
        }
        notifyPeers()
    }

    private fun enqueueResolve(info: NsdServiceInfo) {
        synchronized(lock) { resolveQueue.addLast(info) }
        pump()
    }

    private fun pump() {
        val next: NsdServiceInfo
        synchronized(lock) {
            if (resolving) return
            next = resolveQueue.removeFirstOrNull() ?: return
            resolving = true
        }
        val listener = object : NsdManager.ResolveListener {
            override fun onResolveFailed(serviceInfo: NsdServiceInfo, errorCode: Int) {
                synchronized(lock) { resolving = false }
                pump()
            }

            override fun onServiceResolved(serviceInfo: NsdServiceInfo) {
                synchronized(lock) { resolving = false }
                runCatching { handleResolved(serviceInfo) }
                    .onFailure { log("解析失败: ${it.message}") }
                pump()
            }
        }
        runCatching { nsd.resolveService(next, listener) }.onFailure {
            synchronized(lock) { resolving = false }
            log("resolve 异常: ${it.message}")
        }
    }

    private fun handleResolved(info: NsdServiceInfo) {
        val host = info.host?.hostAddress ?: return
        val port = info.port
        if (port <= 0) return
        val attrs = info.attributes ?: emptyMap()
        val id = attrs["id"]?.let { String(it, Charsets.UTF_8) } ?: return
        if (id == selfId) return
        val name = attrs["name"]?.let { String(it, Charsets.UTF_8) } ?: info.serviceName
        synchronized(lock) {
            peers[id] = Peer(id, name, host, port)
            serviceToPeer[info.serviceName] = id
        }
        notifyPeers()
    }

    private fun notifyPeers() {
        val list = synchronized(lock) { peers.values.toList() }
        onPeersChanged?.invoke(list)
    }

    fun currentPeers(): List<Peer> = synchronized(lock) { peers.values.toList() }
}
