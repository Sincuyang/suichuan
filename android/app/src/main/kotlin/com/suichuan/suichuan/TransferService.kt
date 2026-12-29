package com.suichuan.suichuan

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock

/**
 * Keeps the process doing a user-initiated device transfer in the foreground.
 * The existing Flutter engine owns the sockets. Never restart a service with
 * no engine, and never renew a lock just because a device was discovered.
 * Calls from the platform channel and service callbacks run on the main thread.
 */
class TransferService : Service() {
    companion object {
        private const val CHANNEL = "device_transfers"
        private const val NOTIFICATION = 71
        private const val STALL_MS = 120_000L
        private const val WINDOW_MS = 900_000L

        private var current: TransferService? = null
        private var starting = false
        private var count = 0
        private var progress = 0
        private var transferUntil = 0L
        private var receiveUntil = 0L
        private val callbacks = mutableListOf<(Boolean) -> Unit>()

        fun update(context: Context, files: Int, percent: Int, listenMs: Long, reply: (Boolean) -> Unit) {
            val now = SystemClock.elapsedRealtime()
            count = files.coerceAtLeast(0)
            progress = percent.coerceIn(0, 100)
            transferUntil = if (count > 0) now + STALL_MS else 0L
            receiveUntil = if (listenMs > 0) now + listenMs.coerceAtMost(WINDOW_MS) else 0L
            val active = current
            if (active != null) {
                reply(active.refresh())
                return
            }
            if (count == 0 && receiveUntil == 0L) {
                reply(false)
                return
            }
            callbacks.add(reply)
            if (starting) return
            starting = true
            try {
                val intent = Intent(context, TransferService::class.java)
                val started = if (Build.VERSION.SDK_INT >= 26) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
                if (started == null) finishStart(false)
            } catch (_: RuntimeException) {
                // Android may refuse a new foreground service after Home/lock.
                finishStart(false)
            }
        }

        private fun finishStart(ok: Boolean) {
            starting = false
            val pending = callbacks.toList()
            callbacks.clear()
            pending.forEach { it(ok) }
        }

        fun endSession() {
            count = 0
            transferUntil = 0L
            receiveUntil = 0L
            current?.shutdown()
        }
    }

    private val handler = Handler(Looper.getMainLooper())
    private val expire = Runnable { refresh() }
    private var cpu: PowerManager.WakeLock? = null
    private var wifi: WifiManager.WifiLock? = null
    private var cpuUntil = 0L
    private var foreground = false
    private var lastLabel = ""

    override fun onBind(intent: Intent?) = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        current = this
        finishStart(refresh())
        return START_NOT_STICKY
    }

    private fun notice(files: Int): Notification {
        val manager = requireNotNull(getSystemService(NotificationManager::class.java))
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            if (!foreground) {
                manager.createNotificationChannel(
                    NotificationChannel(CHANNEL, "设备传输", NotificationManager.IMPORTANCE_LOW)
                )
            }
            Notification.Builder(this, CHANNEL)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
        }
        val open = Intent(this, MainActivity::class.java).apply {
            addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        }
        val action = PendingIntent.getActivity(this, 0, open,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        if (files > 0) builder.setProgress(100, progress, false)
        return builder.setSmallIcon(R.drawable.ic_transfer)
            .setContentTitle(if (files > 0) "随传 · 正在传输 $files 个文件" else "随传 · 等待已配对设备")
            .setContentText(if (files > 0) "已传输 $progress% · 点按查看" else "限时后台接收已开启 · 点按管理")
            .setContentIntent(action).setOnlyAlertOnce(true).setOngoing(true)
            .setCategory(Notification.CATEGORY_PROGRESS).setVisibility(Notification.VISIBILITY_PRIVATE)
            .build()
    }

    private fun refresh(): Boolean {
        val now = SystemClock.elapsedRealtime()
        val files = if (now < transferUntil) count else 0
        val remaining = maxOf(transferUntil, receiveUntil) - now
        handler.removeCallbacks(expire)
        try {
            // Even if a small file finished while the service was starting,
            // Android requires promotion before the service can stop.
            if (!foreground) {
                val notification = notice(files)
                if (Build.VERSION.SDK_INT >= 29) {
                    startForeground(NOTIFICATION, notification,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
                } else {
                    startForeground(NOTIFICATION, notification)
                }
                foreground = true
                lastLabel = "$files:$progress"
            }
            if (remaining <= 0L) {
                shutdown()
                return false
            }
            val label = "$files:$progress"
            if (label != lastLabel) {
                requireNotNull(getSystemService(NotificationManager::class.java)).notify(NOTIFICATION, notice(files))
                lastLabel = label
            }
            val lock = cpu ?: requireNotNull(getSystemService(PowerManager::class.java))
                .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "suichuan:deviceTransfer")
                .also { it.setReferenceCounted(false); cpu = it }
            val timeout = remaining + 3000L
            if (!lock.isHeld || cpuUntil < now + 45_000L || cpuUntil > now + timeout + 3000L) {
                lock.acquire(timeout)
                cpuUntil = now + timeout
            }
            wifiLock(files > 0)
            val tick = if (files > 0) minOf(remaining, transferUntil - now) else remaining
            handler.postDelayed(expire, tick.coerceAtLeast(1L))
            return true
        } catch (_: RuntimeException) {
            shutdown()
            return false
        }
    }

    @Suppress("DEPRECATION")
    private fun wifiLock(enabled: Boolean) {
        // API 34+ maps HIGH_PERF to screen-on low latency mode.
        if (Build.VERSION.SDK_INT >= 34) return
        try {
            if (enabled && wifi == null) {
                val manager = applicationContext.getSystemService(WifiManager::class.java) ?: return
                wifi = manager.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "suichuan:transfer")
                    .apply { setReferenceCounted(false); acquire() }
            } else if (!enabled) {
                wifi?.let { if (it.isHeld) it.release() }
                wifi = null
            }
        } catch (_: RuntimeException) {
            // Optional on devices without a usable Wi-Fi lock.
        }
    }

    private fun release() {
        handler.removeCallbacks(expire)
        wifiLock(false)
        cpu?.let { if (it.isHeld) it.release() }
        cpu = null
        if (foreground) stopForeground(STOP_FOREGROUND_REMOVE)
        foreground = false
    }

    private fun shutdown() {
        release()
        if (current === this) current = null
        stopSelf()
    }

    override fun onDestroy() {
        if (current === this) current = null
        release()
        super.onDestroy()
    }
}
