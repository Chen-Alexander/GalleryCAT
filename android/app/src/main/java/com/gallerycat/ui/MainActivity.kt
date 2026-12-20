package com.gallerycat.ui

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.text.InputType
import android.view.ViewGroup
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.Toast
import androidx.activity.result.contract.ActivityResultContracts
import androidx.appcompat.app.AlertDialog
import androidx.appcompat.app.AppCompatActivity
import androidx.core.content.ContextCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import com.gallerycat.AppState
import com.gallerycat.core.formatBytes
import com.gallerycat.databinding.ActivityMainBinding
import com.gallerycat.net.LanDiscovery
import com.gallerycat.service.VaultService
import com.google.android.material.button.MaterialButton
import kotlinx.coroutines.launch

class MainActivity : AppCompatActivity() {

    private lateinit var b: ActivityMainBinding
    private var updatingSwitch = false

    private val permLauncher =
        registerForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
            val denied = result.filterValues { !it }.keys
            if (denied.isNotEmpty()) {
                AppState.log("权限未授予: ${denied.joinToString()}")
                Toast.makeText(this, "缺少权限，照片同步将无法工作", Toast.LENGTH_LONG).show()
            }
        }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        AppState.init(applicationContext)
        b = ActivityMainBinding.inflate(layoutInflater)
        setContentView(b.root)

        b.tvDevice.text = "本机：${AppState.deviceName.value}"
        b.tvPin.text = AppState.pin.value

        b.btnRegen.setOnClickListener {
            b.tvPin.text = AppState.regeneratePin()
        }

        b.swReceive.setOnCheckedChangeListener { view, checked ->
            // 程序化同步 UI 时不要触发副作用
            if (updatingSwitch) return@setOnCheckedChangeListener
            if (checked) {
                AppState.userDisabledReceiving = false
                // 硬性拦截：没有基线索引就接收，会把本机已有照片重复落库
                if (!AppState.baselineCompleted.value) {
                    setSwitchSilently(false)
                    showBaselineGate()
                    return@setOnCheckedChangeListener
                }
                ensureNotificationPermission()
                startVaultService()
            } else {
                AppState.userDisabledReceiving = true
                VaultService.stop(this)
                AppState.stopReceiving()
            }
        }

        b.btnCancel.setOnClickListener {
            AppState.cancelSync()
        }

        b.btnBaseline.setOnClickListener {
            if (b.tvBaseline.text.isNullOrEmpty()) {
                AppState.startBaseline()
            } else {
                AppState.stopBaseline()
            }
        }

        requestNeededPermissions()
        observeState()
    }

    override fun onStart() {
        super.onStart()
        AppState.startBrowsing()
    }

    override fun onResume() {
        super.onResume()
        // 打开应用即上线：基线完成后自动作为仓库端在线。
        // 否则两台设备都只打开 App 时谁都不广播，彼此永远发现不到。
        // 放在 onResume 而不是 onStart：前台服务在 Activity 真正可见后启动才不会被系统拦。
        if (AppState.baselineCompleted.value && !AppState.receiving.value && !AppState.userDisabledReceiving) {
            AppState.log("自动开启接收模式（基线已完成）")
            startVaultService()
        }
    }

    private fun startVaultService() {
        try {
            VaultService.start(this)
        } catch (e: Exception) {
            AppState.log("启动接收服务失败: ${e.message}")
        }
    }

    private fun setSwitchSilently(value: Boolean) {
        updatingSwitch = true
        b.swReceive.isChecked = value
        updatingSwitch = false
    }

    override fun onStop() {
        super.onStop()
        AppState.stopBrowsing()
    }

    private fun observeState() {
        lifecycleScope.launch {
            repeatOnLifecycle(Lifecycle.State.STARTED) {
                launch {
                    AppState.peers.collect { peers -> renderPeers(peers) }
                }
                launch {
                    AppState.progress.collect { renderProgress() }
                }
                launch {
                    AppState.receiveProgress.collect { renderProgress() }
                }
                launch {
                    AppState.syncing.collect { renderProgress() }
                }
                launch {
                    AppState.logs.collect { lines ->
                        b.tvLog.text = lines.joinToString("\n")
                    }
                }
                launch {
                    AppState.baselineText.collect { t ->
                        b.tvBaseline.text = t ?: ""
                        b.btnBaseline.text = if (t != null) "停止基线索引" else "建立 / 更新基线索引"
                    }
                }
                launch {
                    AppState.indexedCount.collect { n ->
                        val suffix = if (AppState.baselineCompleted.value) "基线已完成" else "基线未完成"
                        b.tvIndexed.text = "已索引内容：$n 条 · $suffix"
                    }
                }
                launch {
                    AppState.baselineCompleted.collect { done ->
                        val suffix = if (done) "基线已完成" else "基线未完成"
                        b.tvIndexed.text = "已索引内容：${AppState.indexedCount.value} 条 · $suffix"
                    }
                }
                launch {
                    AppState.receiving.collect { r ->
                        setSwitchSilently(r)
                        renderProgress()
                    }
                }
            }
        }
    }

    /** 进度面板统一渲染：优先显示本机发送，其次显示本机作为仓库端接收的实时进度。 */
    private fun renderProgress() {
        val p = AppState.progress.value
        if (AppState.syncing.value && p != null) {
            b.tvProgress.text = "${p.state} ${p.doneFiles}/${p.totalFiles}  ${formatBytes(p.doneBytes)} / ${formatBytes(p.totalBytes)}"
            if (p.totalBytes > 0) {
                b.pbProgress.isIndeterminate = false
                b.pbProgress.progress = ((p.doneBytes * 100) / p.totalBytes).toInt().coerceIn(0, 100)
            } else {
                b.pbProgress.isIndeterminate = true
            }
            b.tvSpeed.text = "${formatBytes(p.speedBps)}/s · 跳过 ${p.skipped} · ${p.currentName}"
            return
        }
        val r = AppState.receiveProgress.value
        if (r != null && r.active) {
            var title = "正在接收 ${r.peerName}：已入库 ${r.doneFiles} 个 · ${formatBytes(r.doneBytes)}"
            if (r.skipped > 0) title += " · 跳过重复 ${r.skipped}"
            b.tvProgress.text = title
            if (r.currentSize > 0) {
                b.pbProgress.isIndeterminate = false
                b.pbProgress.progress = ((r.currentOffset * 100) / r.currentSize).toInt().coerceIn(0, 100)
            } else {
                b.pbProgress.isIndeterminate = true
            }
            b.tvSpeed.text = "${formatBytes(r.speedBps)}/s · 当前 ${r.currentName} ${formatBytes(r.currentOffset)} / ${formatBytes(r.currentSize)}"
        } else if (r != null && (r.doneFiles > 0 || r.skipped > 0)) {
            b.tvProgress.text = "接收结束：新增 ${r.doneFiles} 个（${formatBytes(r.doneBytes)}）· 跳过重复 ${r.skipped}"
            b.pbProgress.isIndeterminate = false
            b.pbProgress.progress = 0
            b.tvSpeed.text = ""
        } else if (AppState.syncing.value) {
            b.tvProgress.text = "同步中…"
            b.pbProgress.isIndeterminate = true
            b.tvSpeed.text = ""
        } else {
            b.tvProgress.text = "空闲"
            b.pbProgress.isIndeterminate = false
            b.pbProgress.progress = 0
            b.tvSpeed.text = ""
        }
    }

    private fun renderPeers(peers: List<LanDiscovery.Peer>) {
        b.llPeers.removeAllViews()
        b.tvEmpty.visibility = if (peers.isEmpty()) android.view.View.VISIBLE else android.view.View.GONE
        for (peer in peers) {
            val btn = MaterialButton(this).apply {
                text = peer.name
                isAllCaps = false
                layoutParams = LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.MATCH_PARENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT
                ).apply { topMargin = 8 }
                setOnClickListener { askPinAndSync(peer) }
            }
            b.llPeers.addView(btn)
        }
    }

    private fun askPinAndSync(peer: LanDiscovery.Peer) {
        if (!hasMediaPermission()) {
            Toast.makeText(this, "请先授予读取照片权限", Toast.LENGTH_LONG).show()
            requestNeededPermissions()
            return
        }
        if (AppState.syncing.value) {
            Toast.makeText(this, "已有同步任务", Toast.LENGTH_SHORT).show()
            return
        }
        val input = EditText(this).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            hint = "对方设备上显示的 6 位配对码"
            setPadding(48, 32, 48, 32)
        }
        AlertDialog.Builder(this)
            .setTitle("连接到 ${peer.name}")
            .setView(input)
            .setPositiveButton("开始同步") { _, _ ->
                val pin = input.text.toString().trim()
                if (pin.length != 6) {
                    Toast.makeText(this, "配对码应为 6 位", Toast.LENGTH_SHORT).show()
                } else {
                    AppState.sync(peer, pin)
                }
            }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun showBaselineGate() {
        AlertDialog.Builder(this)
            .setTitle("需要先建立基线索引")
            .setMessage(
                "接收之前必须先扫描本机照片、建立内容索引。\n\n" +
                    "否则对端已有的照片会被重复接收 —— 这正是要去掉的情况。\n\n" +
                    "首次扫描需要几分钟，可中断、可续跑；之后的同步只算新增照片。"
            )
            .setPositiveButton("立即建立") { _, _ -> AppState.startBaseline() }
            .setNegativeButton("取消", null)
            .show()
    }

    private fun hasMediaPermission(): Boolean {
        val perm = if (Build.VERSION.SDK_INT >= 33) Manifest.permission.READ_MEDIA_IMAGES
        else Manifest.permission.READ_EXTERNAL_STORAGE
        return ContextCompat.checkSelfPermission(this, perm) == PackageManager.PERMISSION_GRANTED
    }

    private fun neededPermissions(): Array<String> {
        val list = ArrayList<String>()
        if (Build.VERSION.SDK_INT >= 33) {
            list.add(Manifest.permission.READ_MEDIA_IMAGES)
            list.add(Manifest.permission.READ_MEDIA_VIDEO)
            list.add(Manifest.permission.POST_NOTIFICATIONS)
            list.add(Manifest.permission.NEARBY_WIFI_DEVICES)
        } else {
            list.add(Manifest.permission.READ_EXTERNAL_STORAGE)
        }
        return list.toTypedArray()
    }

    private fun requestNeededPermissions() {
        val missing = neededPermissions().filter {
            ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isNotEmpty()) permLauncher.launch(missing.toTypedArray())
    }

    private fun ensureNotificationPermission() {
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            permLauncher.launch(arrayOf(Manifest.permission.POST_NOTIFICATIONS))
        }
    }
}
