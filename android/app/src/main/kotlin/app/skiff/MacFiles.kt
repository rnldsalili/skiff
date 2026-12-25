package app.skiff

import android.app.Activity
import android.content.ContentResolver
import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.os.Environment
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import androidx.activity.ComponentActivity
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.FileProvider
import androidx.core.net.toUri
import androidx.lifecycle.Lifecycle
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.io.OutputStream
import java.util.UUID
import kotlin.concurrent.thread

data class MacItem(val name: String, val path: String, val kind: String, val size: Long, val at: Long, val isInCloud: Boolean) {
    val isFolder get() = kind == "folder" || kind == "package" || kind == "terminal"
    val isFile get() = kind == "file"
}

/** [path] is null for the list of places to start from. */
data class MacFolder(val path: String?, val up: String?, val items: List<MacItem>, val next: Long?)

/** The Mac's folders, and files on their way here. Main thread only. */
class MacFiles(private val context: Activity, private val mac: Device, private val link: () -> Link, private val say: (String) -> Unit) : FileGetter.Listener {
    var isAvailable by mutableStateOf(false); private set
    var isOpen by mutableStateOf(false); private set
    var folder by mutableStateOf<MacFolder?>(null); private set
    /** Why there is nothing to see. */
    var problem by mutableStateOf<String?>(null); private set
    var isLoading by mutableStateOf(false); private set
    var isSlow by mutableStateOf(false); private set
    var chosen by mutableStateOf(emptySet<MacItem>()); private set
    var showsHidden by mutableStateOf(false); private set
    var transfer by mutableStateOf<Transfer?>(null); private set
    var isInCloud by mutableStateOf(false); private set
    private var request = 0 // counts down, because files count up
    private var asked by mutableStateOf<String?>(null)
    private val getter = FileGetter({ bytes, isBinary -> link().send(CHANNEL, bytes, isBinary) }, this)

    init {
        thread(name = "tidy") { tidy(context.applicationContext) }
        unfinished?.takeIf { it.first == mac.id }?.let { unfinished = null; getter.get(it.second) }
    }

    fun connected() {
        isAvailable = true
        link().open(CHANNEL, getter::take) { getter.connected(); if (isOpen && (isLoading || folder == null)) look(asked) }
    }

    fun lost() { isAvailable = false; getter.lost() }

    fun close(isDone: Boolean) {
        val left = getter.close(isDone)
        if (left.isNotEmpty()) unfinished = mac.id to left
    }

    fun show() { isOpen = true; if (folder == null) look(null) else look(folder?.path) }
    fun hide() { isOpen = false; chosen = emptySet() }

    fun look(path: String?) {
        if (path != folder?.path) { folder = null; chosen = emptySet() }
        asked = path
        problem = null
        ask(path, 0)
    }

    fun back() { if (asked == null) hide() else look(folder?.takeIf { it.path == asked }?.up) }

    fun more() { folder?.next?.let { if (!isLoading) ask(folder?.path, it) } }

    private fun ask(path: String?, from: Long) {
        isLoading = true
        isSlow = false
        getter.ask(JSONObject().put("k", "list").put("id", --request).putOpt("path", path).put("from", from).put("all", showsHidden))
    }

    fun toggleHidden() { showsHidden = !showsHidden; look(asked) }
    fun toggle(item: MacItem) { chosen = if (item in chosen) chosen - item else chosen + item }

    override fun onFolder(answer: JSONObject) = context.runOnUiThread {
        if (answer.optInt("id") != request) return@runOnUiThread
        when (answer.optString("k")) {
            "slow" -> isSlow = true
            "failed" -> { isLoading = false; problem = answer.optString("why") }
            "list" -> {
                isLoading = false
                val path = answer.optString("path").ifEmpty { null }
                val new = answer.optJSONArray("items").objects().map { it.item(path) }
                val old = folder?.takeIf { it.path == path && it.next != null && it.next < answer.optLong("from") }?.items.orEmpty()
                folder = MacFolder(path, answer.optString("up").ifEmpty { null }, old + new, answer.optLong("from").takeIf { answer.optBoolean("more") })
                asked = path
            }
        }
    }

    fun get(isToOpen: Boolean) {
        val files = chosen.sortedBy { folder?.items?.indexOf(it) }
        chosen = emptySet()
        val context = context.applicationContext
        getter.get(files.map { item -> Incoming(item.path, item.name, isToOpen) { size -> if (isToOpen) OpenPlace(context, item.name, size) else DownloadsPlace(context, item.name, size) } })
    }

    fun cancel() = getter.cancel()

    override fun onProgress(file: Incoming, number: Int, count: Int, isInCloud: Boolean) = context.runOnUiThread {
        this.isInCloud = isInCloud
        transfer = Transfer(shownName(file.name), number, count, file.percent)
    }

    override fun onArrived(file: Incoming, address: String) { if (file.isToOpen) context.runOnUiThread { late = address.toUri() to file.name; opened = true; openLate() } }

    /** Android doesn't let an app that nobody sees open another one. */
    fun openLate() {
        val (address, name) = late?.takeIf { (context as ComponentActivity).lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED) } ?: return
        late = null
        open(address, name)
    }

    override fun onDone(arrived: Int, count: Int, last: String, problem: String?) = context.runOnUiThread {
        val wasToOpen = opened
        opened = false
        transfer = null
        when {
            problem != null -> say(if (count > 1) "$arrived of $count files arrived. $problem" else problem)
            wasToOpen -> {}
            count == 1 -> say("“${shownName(last)}” is in the Downloads folder on this ${context.here}.")
            else -> say("$count files are in the Downloads folder on this ${context.here}.")
        }
    }

    private var opened = false
    private var late: Pair<Uri, String>? = null

    private fun open(address: Uri, name: String) {
        val look = Intent(Intent.ACTION_VIEW).setDataAndType(address, typeOf(name)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        runCatching { context.startActivity(look) }.onFailure { say("No app on this ${context.here} opens this kind of file. You can still save it.") }
    }

    private companion object {
        const val CHANNEL = "browse"
        var unfinished: Pair<String, List<Incoming>>? = null

        fun JSONObject.item(folder: String?): MacItem {
            val name = optString("name")
            return MacItem(name, optString("path").ifEmpty { "${folder?.removeSuffix("/").orEmpty()}/$name" }, optString("kind"), optLong("size"), optLong("at"), optBoolean("cloud"))
        }

        /** What an earlier run of Skiff left behind. Another app may still show a file opened today. */
        fun tidy(context: Context) {
            if (isTidy) return
            isTidy = true
            openFolder(context).listFiles().orEmpty().filter { System.currentTimeMillis() - it.lastModified() > 86_400_000 }.forEach(File::delete)
            runCatching {
                val pending = Bundle().apply {
                    putString(ContentResolver.QUERY_ARG_SQL_SELECTION, "${MediaStore.MediaColumns.IS_PENDING} = 1 AND ${MediaStore.MediaColumns.OWNER_PACKAGE_NAME} = ? AND ${MediaStore.MediaColumns.DATE_ADDED} < ?")
                    putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, arrayOf(context.packageName, (System.currentTimeMillis() / 1000 - 600).toString()))
                    putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_INCLUDE)
                }
                context.contentResolver.delete(MediaStore.Downloads.EXTERNAL_CONTENT_URI, pending)
            }
        }

        var isTidy = false
    }
}

class OpenFiles : FileProvider()

private fun openFolder(context: Context) = File(context.cacheDir, "open")
private fun typeOf(name: String) = MimeTypeMap.getSingleton().getMimeTypeFromExtension(safeName(name).substringAfterLast('.', "").lowercase()) ?: "application/octet-stream"
private fun checkRoom(size: Long, free: Long) { if (size > free - 50_000_000) throw Problem("There isn't enough free space here.") }

/** Android itself keeps the name inside the Downloads folder and numbers it if there is one like it. */
private class DownloadsPlace(private val context: Context, name: String, size: Long) : Place {
    private val uri: Uri
    private var stream: OutputStream? = null

    init {
        checkRoom(size, context.getExternalFilesDir(null)?.usableSpace ?: Long.MAX_VALUE)
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, safeName(name))
            put(MediaStore.MediaColumns.MIME_TYPE, typeOf(name))
            put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        uri = context.contentResolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values) ?: throw IOException("No place in Downloads")
    }

    private fun open() = stream ?: (context.contentResolver.openOutputStream(uri, "wa") ?: throw IOException("Could not write")).also { stream = it }
    override fun add(bytes: ByteArray) = open().write(bytes)
    override fun pause() { stream?.close(); stream = null }

    override fun finish(): String {
        open() // or an empty file would never be there
        pause()
        if (context.contentResolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null) == 0) throw IOException("It is gone")
        return uri.toString()
    }

    override fun discard() {
        runCatching { pause() }
        context.contentResolver.delete(uri, null, null)
    }
}

private class OpenPlace(private val context: Context, private val name: String, size: Long) : Place {
    private val file: File
    private var stream: OutputStream? = null

    init {
        checkRoom(size, context.cacheDir.usableSpace)
        val ending = safeName(name).substringAfterLast('.', "").takeIf { it.matches(Regex("[A-Za-z0-9]{1,10}")) }?.let { ".$it" }.orEmpty()
        file = File(openFolder(context).apply { mkdirs() }, UUID.randomUUID().toString() + ending)
    }

    override fun add(bytes: ByteArray) = (stream ?: FileOutputStream(file, true).also { stream = it }).write(bytes)
    override fun pause() { stream?.close(); stream = null }
    override fun discard() { runCatching { pause() }; file.delete() }

    override fun finish(): String {
        pause()
        file.createNewFile()
        return FileProvider.getUriForFile(context, "${context.packageName}.files", file, safeName(name)).toString()
    }
}
