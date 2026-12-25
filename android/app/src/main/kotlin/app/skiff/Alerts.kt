package app.skiff

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.util.Log
import androidx.compose.ui.graphics.toArgb
import androidx.core.net.toUri
import org.json.JSONObject
import org.unifiedpush.android.connector.FailedReason
import org.unifiedpush.android.connector.PushService
import org.unifiedpush.android.connector.UnifiedPush
import org.unifiedpush.android.connector.data.PushEndpoint
import org.unifiedpush.android.connector.data.PushMessage

/** Without a number, it's the only terminal of a Mac with an older Skiff. */
data class AlertPlace(val mac: String, val terminal: Int?)

/**
 * What Macs say about their terminals while nobody looks at them. It comes through Google or another push app, which can't read it.
 * Main thread only.
 */
object Alerts {
    interface Listener {
        fun onAddress(mac: String, address: PushEndpoint)
        fun onNoAddress(mac: String)
    }

    var listener: Listener? = null
    /** The terminal on the screen. */
    var watching: AlertPlace? = null

    private const val CHANNEL = "alerts"
    private const val TAP = "app.skiff.AlertTap"
    private fun saved(context: Context) = context.getSharedPreferences("alerts", Context.MODE_PRIVATE)
    private fun notifications(context: Context) = context.getSystemService(NotificationManager::class.java)

    fun areAllowed(context: Context) = notifications(context).areNotificationsEnabled()
    fun isOn(context: Context, mac: String) = saved(context).contains(mac)

    /** [key] says which Mac may send here. Asking again is harmless and brings a new address if the old one no longer works. */
    fun start(activity: Activity, mac: String, key: String) {
        saved(activity).edit().putBoolean(mac, true).apply()
        UnifiedPush.tryUseCurrentOrDefaultDistributor(activity) { isFound ->
            val isAsked = isFound && runCatching { UnifiedPush.register(activity, mac, vapid = key) }.onFailure { Log.e("Skiff", "Could not ask for alerts", it) }.isSuccess
            if (!isAsked) listener?.onNoAddress(mac)
        }
    }

    fun stop(context: Context, mac: String) {
        if (!isOn(context, mac)) return
        saved(context).edit().remove(mac).apply()
        notifications(context).run { activeNotifications.filter { it.tag == mac }.forEach { cancel(it.tag, it.id) } }
        UnifiedPush.unregister(context, mac)
    }

    fun keepOnly(context: Context, macs: Set<String>) = (saved(context).all.keys - macs).forEach { stop(context, it) }

    fun clear(context: Context, place: AlertPlace) = notifications(context).cancel(place.mac, place.terminal ?: 0)

    fun show(context: Context, mac: String, message: JSONObject) {
        val place = AlertPlace(mac, message.optInt("terminal").takeIf { it > 0 })
        if (!isOn(context, mac) || watching == place) return
        val manager = notifications(context)
        manager.createNotificationChannel(NotificationChannel(CHANNEL, "When a Mac's terminal needs you", NotificationManager.IMPORTANCE_HIGH))
        val tap = Intent().setClassName(context.packageName, TAP).setData("skiff:$mac/${place.terminal ?: ""}".toUri())
        fun notification() = Notification.Builder(context, CHANNEL).setSmallIcon(R.drawable.terminal).setColor(HULL.toArgb()).setAutoCancel(true)
            .setContentIntent(PendingIntent.getActivity(context, 0, tap, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT))
        val text = message.optString("text")
        val full = notification().setContentTitle(message.optString("title")).setContentText(text).setStyle(Notification.BigTextStyle().bigText(text)).setSubText(message.optString("mac"))
            .setVisibility(Notification.VISIBILITY_PRIVATE).setPublicVersion(notification().setContentTitle("News from your Mac's terminal").build())
        manager.notify(mac, place.terminal ?: 0, full.build())
    }

    /** Only the notification can start [TAP], so no other app can open a Mac's terminal this way. */
    fun tapped(intent: Intent): AlertPlace? {
        val (mac, terminal) = intent.data?.schemeSpecificPart?.split("/")?.takeIf { it.size == 2 } ?: return null
        return AlertPlace(mac, terminal.toIntOrNull()).takeIf { intent.component?.className == TAP && Code.isId(mac) }
    }
}

class AlertService : PushService() {
    override fun onNewEndpoint(endpoint: PushEndpoint, instance: String) { Alerts.listener?.onAddress(instance, endpoint) }
    override fun onRegistrationFailed(reason: FailedReason, instance: String) { Alerts.listener?.onNoAddress(instance) }
    override fun onUnregistered(instance: String) {}

    override fun onMessage(message: PushMessage, instance: String) {
        if (message.decrypted) runCatching { Alerts.show(this, instance, JSONObject(String(message.content))) }.onFailure { Log.e("Skiff", "Bad alert", it) }
    }
}
