package app.skiff

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageInstaller
import android.content.pm.PackageManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.widget.Toast
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import androidx.core.content.IntentCompat
import okhttp3.Request
import org.json.JSONObject
import java.io.File
import java.io.IOException
import kotlin.concurrent.thread

/** A newer Skiff on the server that this build came from. */
class Release(val build: Long, val version: String, val url: String, val sha256: String, private val sig: String) {
    constructor(json: JSONObject) : this(json.getLong("build"), json.getString("version"), json.getString("url"), json.getString("sha256"), json.getString("sig"))

    /** Only whoever holds the release key can sign this, which the server doesn't. */
    fun isSigned(key: String) = Crypto.isSigned(key, "skiff2|release|android|$build|$sha256", sig)
}

/** Looks for a newer Skiff once a day, or when asked. Nothing installs without a tap here and Android's own question. */
class Updates(private val context: Context, private val onNote: (String) -> Unit) {
    var ready by mutableStateOf<Release?>(null); private set
    var percent by mutableStateOf<Int?>(null); private set

    private val saved = context.getSharedPreferences("updates", Context.MODE_PRIVATE)
    private val main = Handler(Looper.getMainLooper())
    private val server = Membership.web(BuildConfig.SERVER)

    /** [isAsked] also tells the user when there is none. */
    fun check(isAsked: Boolean = false, isUrgent: Boolean = isAsked) {
        if (BuildConfig.RELEASE_KEY.isEmpty() || server.isEmpty()) return
        show(saved.getString("found", null))
        if (!isUrgent && System.currentTimeMillis() - saved.getLong("checkedAt", 0) in 0..DAY) return
        Http.call("GET", "$server/releases.json") { status, answer ->
            if (status != 200 && status != 404) { if (isAsked) onNote(answer.optString("error")); return@call }
            val found = answer.optJSONObject("android")?.toString()
            saved.edit().putLong("checkedAt", System.currentTimeMillis()).putString("found", found).apply()
            show(found)
            if (isAsked && ready == null) Toast.makeText(context, "Skiff is up to date. You have the newest version.", Toast.LENGTH_LONG).show()
        }
    }

    private fun show(found: String?) {
        ready = runCatching { found?.let { Release(JSONObject(it)) } }.getOrNull()?.takeIf { it.build > BuildConfig.VERSION_CODE && it.isSigned(BuildConfig.RELEASE_KEY) }
    }

    fun install() {
        val release = ready ?: return
        if (percent != null) return
        percent = 0
        listen()
        thread(name = "update") {
            val file = File(context.cacheDir, "update.apk")
            var problem = "The update couldn't be downloaded. Try again later."
            try {
                download(release, file)
                verify(release, file)
                problem = "Skiff wasn't updated. Try again later."
                hand(file)
            } catch (e: Exception) {
                Log.e("Skiff", "Could not update", e)
                main.post { onNote((e as? Problem)?.message ?: problem) }
            } finally {
                file.delete()
                main.post { percent = null }
            }
        }
    }

    private fun download(release: Release, file: File) = Http.client.newCall(Request.Builder().url(server + release.url).build()).execute().use { response ->
        if (!response.isSuccessful) throw IOException("Status ${response.code}")
        val body = response.body!!
        val size = body.contentLength()
        file.outputStream().use { out ->
            val piece = ByteArray(65536)
            var done = 0L
            while (true) {
                val count = body.byteStream().read(piece)
                if (count < 0) break
                out.write(piece, 0, count)
                done += count
                if (size > 0) main.post { percent = (done * 100 / size).toInt() }
            }
        }
    }

    @Suppress("DEPRECATION") // without the old flag, some Android 13 devices don't read who signed a file
    private fun verify(release: Release, file: File) {
        fun signers(info: android.content.pm.PackageInfo?) = info?.signingInfo?.apkContentsSigners?.map { it.toCharsString() }?.toSet()
        val packages = context.packageManager
        val new = packages.getPackageArchiveInfo(file.path, PackageManager.GET_SIGNING_CERTIFICATES or PackageManager.GET_SIGNATURES)
        val now = packages.getPackageInfo(context.packageName, PackageManager.GET_SIGNING_CERTIFICATES)
        val isRight = Crypto.hash(file.readBytes()) == release.sha256 && new?.packageName == context.packageName && new.longVersionCode == release.build &&
            signers(new) == signers(now)
        if (!isRight) throw Problem("Skiff couldn't confirm that this update is safe, so it wasn't installed. Try again later.")
    }

    private fun hand(file: File) {
        val installer = context.packageManager.packageInstaller
        val id = installer.createSession(PackageInstaller.SessionParams(PackageInstaller.SessionParams.MODE_FULL_INSTALL))
        installer.openSession(id).use { session ->
            session.openWrite("skiff", 0, file.length()).use { out -> file.inputStream().use { it.copyTo(out) }; session.fsync(out) }
            val answer = Intent(ANSWER).setPackage(context.packageName)
            session.commit(PendingIntent.getBroadcast(context, id, answer, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE).intentSender)
        }
    }

    private var isListening = false

    /** Not exported, because it starts whatever screen the system hands it. */
    private fun listen() {
        if (isListening) return
        isListening = true
        ContextCompat.registerReceiver(context, object : BroadcastReceiver() {
            override fun onReceive(context: Context, answer: Intent) {
                when (answer.getIntExtra(PackageInstaller.EXTRA_STATUS, PackageInstaller.STATUS_FAILURE)) {
                    PackageInstaller.STATUS_PENDING_USER_ACTION ->
                        IntentCompat.getParcelableExtra(answer, Intent.EXTRA_INTENT, Intent::class.java)?.let { context.startActivity(it.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
                    PackageInstaller.STATUS_SUCCESS, PackageInstaller.STATUS_FAILURE_ABORTED -> {}
                    else -> {
                        Log.e("Skiff", "Not installed: ${answer.getStringExtra(PackageInstaller.EXTRA_STATUS_MESSAGE)}")
                        onNote("Android didn't install the update. Check that this ${context.here} has enough free space, then try again.")
                    }
                }
            }
        }, IntentFilter(ANSWER), ContextCompat.RECEIVER_NOT_EXPORTED)
    }

    private companion object { const val DAY = 86_400_000L; const val ANSWER = "app.skiff.INSTALLED" }
}
