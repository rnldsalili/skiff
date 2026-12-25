package app.skiff

import android.Manifest
import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.compose.ui.graphics.toArgb

/**
 * Keeps the connection for a few minutes after the user left Skiff, and only while a notification says so.
 * Main thread only.
 */
object Stay {
    enum class End { Tapped, TimeUp, Refused }

    /** In minutes. */
    val CHOICES = listOf(0, 5, 15)
    private const val USUAL = 5
    private const val CHANNEL = "connected"

    internal class Visit(val mac: String, val until: Long, val onEnd: (End) -> Unit)
    internal var visit: Visit? = null
    internal var service: StayService? = null

    private fun saved(context: Context) = context.getSharedPreferences("stay", Context.MODE_PRIVATE)
    private fun notifications(context: Context) = context.getSystemService(NotificationManager::class.java)

    fun minutes(context: Context) = saved(context).getInt("minutes", USUAL).takeIf { it in CHOICES } ?: USUAL
    fun setMinutes(context: Context, minutes: Int) = saved(context).edit().putInt("minutes", minutes).apply()

    /** Without the notification, nobody would see that the Mac is still open to this phone. */
    fun isVisible(context: Context) = notifications(context).run {
        areNotificationsEnabled() && getNotificationChannel(CHANNEL)?.importance != NotificationManager.IMPORTANCE_NONE
    }

    fun mustAsk(context: Context) = Build.VERSION.SDK_INT >= 33 && context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED

    /** Whether to tell the user that this needs their permission. True only once. */
    fun isNews(context: Context): Boolean {
        if (saved(context).contains("told") || minutes(context) == 0 || isVisible(context)) return false
        saved(context).edit().putBoolean("told", true).apply()
        return true
    }

    /** False if Android or the user doesn't allow it. A refusal can also come later, through [onEnd]. */
    fun start(activity: Activity, mac: String, minutes: Int, onEnd: (End) -> Unit): Boolean {
        if (minutes <= 0 || !isVisible(activity)) return false
        val new = Visit(mac, SystemClock.elapsedRealtime() + minutes * 60_000L, onEnd)
        visit = new
        return try {
            activity.startForegroundService(Intent(activity, StayService::class.java))
            Handler(Looper.getMainLooper()).postDelayed({ if (visit === new && service == null) end(End.Refused) }, 5_000)
            true
        } catch (e: IllegalStateException) {
            Log.w("Skiff", "Android refused to keep the connection", e)
            visit = null
            false
        }
    }

    /** A service that is still starting has to show its notification first, or Android ends the app. It then stops itself. */
    fun stop() {
        visit = null
        service?.close()
    }

    internal fun end(why: End) {
        val visit = visit ?: return
        stop()
        visit.onEnd(why)
    }

    internal fun notification(context: Context, visit: Visit?): Notification {
        notifications(context).createNotificationChannel(NotificationChannel(CHANNEL, "While a Mac stays connected", NotificationManager.IMPORTANCE_LOW))
        val disconnect = PendingIntent.getService(context, 0, Intent(context, StayService::class.java).setAction(DISCONNECT), PendingIntent.FLAG_IMMUTABLE)
        val open = PendingIntent.getActivity(context, 0, Intent(context, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        fun about(mac: String) = Notification.Builder(context, CHANNEL).setSmallIcon(R.drawable.laptop).setColor(HULL.toArgb()).setCategory(Notification.CATEGORY_SERVICE)
            .setContentTitle("Still connected to $mac").setContentText("Skiff disconnects when the time is up.").setOngoing(true).setContentIntent(open)
            .setDeleteIntent(disconnect) // since Android 14, the user can swipe it away
            .addAction(Notification.Action.Builder(null, "Disconnect", disconnect).build())
            .apply { if (visit != null) setWhen(System.currentTimeMillis() + visit.until - SystemClock.elapsedRealtime()).setShowWhen(true).setUsesChronometer(true).setChronometerCountDown(true) }
            .apply { if (Build.VERSION.SDK_INT >= 31) setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE) }
        return about(visit?.mac ?: "your Mac").setVisibility(Notification.VISIBILITY_PRIVATE).setPublicVersion(about("your Mac").build()).build()
    }

    internal const val DISCONNECT = "app.skiff.DISCONNECT"
}

class StayService : Service() {
    private val main = Handler(Looper.getMainLooper())
    private val awake by lazy { getSystemService(PowerManager::class.java).newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "skiff:connected").apply { setReferenceCounted(false) } }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, id: Int): Int {
        if (intent?.action == Stay.DISCONNECT) {
            Stay.end(Stay.End.Tapped)
            if (Stay.service == null) stopSelf()
            return START_NOT_STICKY
        }
        Stay.service = this
        try { startForeground(1, Stay.notification(this, Stay.visit), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE) } catch (e: RuntimeException) {
            Log.w("Skiff", "Android refused to keep the connection", e)
            Stay.end(Stay.End.Refused)
        }
        val visit = Stay.visit
        if (visit == null) { close(); return START_NOT_STICKY }
        // A sleeping processor would let the connection die and stop the clock that ends it.
        awake.acquire(visit.until - SystemClock.elapsedRealtime() + 5_000)
        main.removeCallbacksAndMessages(null)
        check()
        return START_NOT_STICKY
    }

    private fun check() {
        val left = (Stay.visit ?: return close()).until - SystemClock.elapsedRealtime()
        if (left <= 0) Stay.end(Stay.End.TimeUp)
        else if (!Stay.isVisible(this)) Stay.end(Stay.End.Refused)
        else main.postDelayed(::check, minOf(left, 10_000))
    }

    fun close() {
        main.removeCallbacksAndMessages(null)
        if (awake.isHeld) awake.release()
        if (Stay.service === this) Stay.service = null
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    /** Swiping Skiff out of the list of recent apps means that the user is done. */
    override fun onTaskRemoved(intent: Intent?) = Stay.end(Stay.End.Tapped)

    override fun onDestroy() {
        super.onDestroy()
        if (Stay.service === this) { Stay.service = null; Stay.end(Stay.End.Refused) }
        if (awake.isHeld) awake.release()
    }
}
