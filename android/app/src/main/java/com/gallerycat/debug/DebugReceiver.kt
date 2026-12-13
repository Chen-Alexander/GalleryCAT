package com.gallerycat.debug

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.util.Log
import com.gallerycat.AppState
import com.gallerycat.BuildConfig
import com.gallerycat.net.LanDiscovery

/**
 * 仅 Debug 构建可用的测试通道，供 adb 驱动自动化测试：
 *
 *   adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd status
 *   adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd baseline
 *   adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd receive_on
 *   adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd sync \
 *       --es host 192.168.1.5 --ei port 47321 --es pin 123456
 *   adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd inject \
 *       --ei count 3 --ei width 1080 --ei height 1440
 *   adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd duplicate
 *   adb shell am broadcast -n com.gallerycat/.debug.DebugReceiver --es cmd clear
 *
 * Release 构建里构建类型不匹配，整段逻辑不会生效。
 */
class DebugReceiver : BroadcastReceiver() {

    override fun onReceive(context: Context, intent: Intent) {
        if (!BuildConfig.DEBUG) return
        AppState.init(context.applicationContext)
        val cmd = intent.getStringExtra("cmd") ?: return
        Log.i(TAG, "cmd=$cmd")
        when (cmd) {
            "status" -> AppState.logStatus()
            "cancel" -> AppState.cancelSync()
            "peers" -> AppState.logPeers()
            "sync_first" -> {
                val pin = intent.getStringExtra("pin") ?: return
                val peer = AppState.peers.value.firstOrNull()
                if (peer == null) {
                    AppState.log("PEER none，未发现设备")
                } else {
                    AppState.log("使用已发现设备: ${peer.name} ${peer.host}:${peer.port}")
                    AppState.sync(peer, pin)
                }
            }
            "baseline" -> AppState.startBaseline()
            "receive_on" -> AppState.startReceiving()
            "receive_off" -> AppState.stopReceiving()
            "browse" -> AppState.startBrowsing()
            "sync" -> {
                val host = intent.getStringExtra("host") ?: return
                val pin = intent.getStringExtra("pin") ?: return
                val port = intent.getIntExtra("port", 47321)
                AppState.sync(LanDiscovery.Peer("debug", "debug-peer", host, port), pin)
            }
            "inject" -> {
                val count = intent.getIntExtra("count", 3)
                val width = intent.getIntExtra("width", 1080)
                val height = intent.getIntExtra("height", 1440)
                val uris = TestMedia.inject(context, count, width, height)
                AppState.log("测试图已注入 ${uris.size} 张（${width}x$height）")
            }
            "duplicate" -> {
                val uri = TestMedia.duplicateFirst(context)
                AppState.log("已造一份字节相同的副本: $uri")
            }
            "inject_asset" -> {
                val name = intent.getStringExtra("name") ?: "a"
                val pad = intent.getIntExtra("pad", 0)
                val label = intent.getStringExtra("label")
                val uri = TestMedia.injectAsset(context, name, pad, label)
                AppState.log("已注入资源 $name（填充 $pad 字节）: $uri")
            }
            "testonly" -> {
                AppState.debugTestOnly = intent.getBooleanExtra("on", true)
                AppState.log("测试限定模式: ${AppState.debugTestOnly}")
            }
            "clear" -> {
                TestMedia.clear(context)
                AppState.log("测试图已清空")
            }
            "count" -> AppState.log("测试图当前数量: ${TestMedia.count(context)}")
            else -> AppState.log("未知调试命令: $cmd")
        }
    }

    companion object {
        const val TAG = "GalleryCat"
    }
}
