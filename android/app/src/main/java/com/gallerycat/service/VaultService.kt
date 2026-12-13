package com.gallerycat.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.gallerycat.AppState
import com.gallerycat.R
import com.gallerycat.ui.MainActivity

/**
 * 仓库端前台服务：保活进程，让 GcatServer 在后台持续监听。
 * 真正的逻辑在 AppState.startReceiving()。
 */
class VaultService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        createChannel()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopSelf()
            return START_NOT_STICKY
        }
        startForeground(NOTIF_ID, buildNotification())
        if (!AppState.startReceiving()) {
            // 基线索引未完成，不允许作为仓库端运行
            stopSelf()
            return START_NOT_STICKY
        }
        return START_STICKY
    }

    override fun onDestroy() {
        AppState.stopReceiving()
        super.onDestroy()
    }

    private fun buildNotification(): Notification {
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val stop = PendingIntent.getService(
            this, 1, Intent(this, VaultService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle("GalleryCAT 正在接收")
            .setContentText("配对码 ${AppState.pin.value} · 等待对端连接")
            .setSmallIcon(R.drawable.ic_launcher)
            .setOngoing(true)
            .setContentIntent(open)
            .addAction(0, "停止", stop)
            .build()
    }

    private fun createChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val ch = NotificationChannel(CHANNEL_ID, "接收服务", NotificationManager.IMPORTANCE_LOW)
            ch.description = "保持仓库端在线"
            getSystemService(NotificationManager::class.java).createNotificationChannel(ch)
        }
    }

    companion object {
        const val CHANNEL_ID = "gcat_vault"
        const val NOTIF_ID = 42
        const val ACTION_STOP = "com.gallerycat.STOP_VAULT"

        fun start(context: Context) {
            ContextCompat.startForegroundService(context, Intent(context, VaultService::class.java))
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, VaultService::class.java))
        }
    }
}
