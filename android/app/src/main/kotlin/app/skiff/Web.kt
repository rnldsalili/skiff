package app.skiff

import android.annotation.SuppressLint
import android.app.Activity
import android.graphics.Bitmap
import android.net.http.SslError
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.system.Os
import android.webkit.CookieManager
import android.webkit.RenderProcessGoneDetail
import android.webkit.SslErrorHandler
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebStorage
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.setValue
import androidx.core.content.edit
import androidx.core.net.toUri
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.net.InetSocketAddress

/** Websites that run on the Mac, shown here under their own address, "localhost". Main thread only. */
class Web(private val context: Activity, private val mac: Device, private val link: () -> Link, private val say: (String) -> Unit) {
    var isAvailable by mutableStateOf(false); private set
    var isOpen by mutableStateOf(false); private set
    /** Null until the Mac has answered. */
    var ports by mutableStateOf<List<MacPort>?>(null); private set
    var page by mutableStateOf<WebView?>(null); private set
    var address by mutableStateOf(""); private set
    var progress by mutableIntStateOf(100); private set
    var problem by mutableStateOf<String?>(null); private set
    /** Another port of the Mac that the page asks for. */
    var wanted by mutableStateOf<Int?>(null); private set
    private var refused = emptySet<Int>()
    private var failed: String? = null
    private val main = Handler(Looper.getMainLooper())
    private val tunnel = Tunnel({ link().send(CHANNEL, it) }, { link().waiting(CHANNEL) }, ::isOurs)

    fun connected() {
        isAvailable = true
        link().open(CHANNEL, { bytes, isBinary -> if (isBinary) tunnel.take(bytes) else heard(bytes) }) { tunnel.connected(); if (isOpen && page == null) look() }
    }

    fun lost() { isAvailable = false; tunnel.lost() }

    fun close() {
        hide()
        tunnel.close()
    }

    fun show() { isOpen = true; look() }

    fun hide() {
        isOpen = false
        leavePage()
    }

    private fun leavePage() {
        page?.let { old -> old.stopLoading(); main.postDelayed(old::destroy, 500) } // it is still on the screen now
        page = null
        problem = null
        wanted = null
        refused = emptySet()
    }

    fun back() { if (page?.canGoBack() == true) page?.goBack() else if (page != null) { leavePage(); look() } else hide() }

    fun look() { link().send(CHANNEL, JSONObject().put("k", "ports")) }

    private fun heard(bytes: ByteArray) {
        val answer = JSONObject(String(bytes))
        if (answer.optString("k") == "ports") context.runOnUiThread { ports = MacPort.list(answer) }
    }

    fun visit(address: WebAddress) {
        val port = try { tunnel.open(address.port) } catch (_: IOException) { return say("This ${context.here} has no free port for it. Close other apps, then try again.") }
        isOpen = true
        problem = null
        failed = null
        if (page == null) page = newPage()
        page?.loadUrl(address.url(port))
    }

    fun reload() { problem = null; failed = null; page?.reload() }

    fun allow(port: Int) {
        wanted = null
        val mine = try { tunnel.open(port) } catch (_: IOException) { 0 }
        if (mine == port) reload() else { refused += port; say("Another app on this ${context.here} uses port $port, so the page can't reach it on the Mac.") }
    }

    fun refuse(port: Int) { wanted = null; refused += port }

    /** The pages of two Macs have the same address, so one must not see what the other has stored. */
    private fun forgetOthers() {
        val saved = context.getSharedPreferences("web", 0)
        if (saved.getString("mac", null) == mac.id) return
        CookieManager.getInstance().removeAllCookies(null)
        WebStorage.getInstance().deleteAllData()
        saved.edit { putString("mac", mac.id) }
    }

    @SuppressLint("SetJavaScriptEnabled")
    private fun newPage() = WebView(context).apply {
        forgetOthers()
        clearCache(true)
        settings.javaScriptEnabled = true
        settings.domStorageEnabled = true
        settings.allowFileAccess = false
        settings.allowContentAccess = false
        settings.setGeolocationEnabled(false)
        settings.useWideViewPort = true
        settings.loadWithOverviewMode = true
        settings.builtInZoomControls = true
        settings.displayZoomControls = false
        webChromeClient = object : WebChromeClient() {
            override fun onProgressChanged(view: WebView, new: Int) { this@Web.progress = new }
        }
        setDownloadListener { _, _, _, _, _ -> say("Skiff can't save what websites offer for download. Get the file with Files on the Mac instead.") }
        webViewClient = Client()
    }

    private inner class Client : WebViewClient() {
        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest) = request.url.scheme != "http" && request.url.scheme != "https" // the rest would lead into other apps

        /** Comes on a thread of its own. */
        override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
            val port = request.url.run { WebAddress.localPort(scheme, host, port) } ?: return null
            if (!tunnel.isDoor(port)) context.runOnUiThread { if (view === page && port !in refused) wanted = port }
            return null
        }

        override fun onPageStarted(view: WebView, url: String, icon: Bitmap?) { if (url != failed) problem = null } // it may come after the error
        override fun doUpdateVisitedHistory(view: WebView, url: String, isReload: Boolean) { address = url }

        override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
            if (!request.isForMainFrame) return
            val url = request.url
            address = url.toString()
            failed = address
            problem = when {
                WebAddress.localPort(url.scheme, url.host, url.port) == null -> "This page couldn't be opened (${error.description})."
                !isAvailable -> "Not connected to ${mac.name}. Try again in a moment."
                else -> "Nothing answered there on ${mac.name}. Check that the website is running."
            }
        }

        /** Nobody can sign a certificate for "localhost", and this only leads to the Mac. */
        @SuppressLint("WebViewClientOnReceivedSslError")
        override fun onReceivedSslError(view: WebView, handler: SslErrorHandler, error: SslError) {
            val url = error.url.toUri()
            val port = WebAddress.localPort(url.scheme, url.host, url.port)
            if (port != null && tunnel.isDoor(port)) handler.proceed() else handler.cancel()
        }

        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            if (view === page) { leavePage(); say("The website stopped working and was closed.") } else view.destroy()
            return true
        }
    }

    private companion object {
        const val CHANNEL = "web"

        /** Any app on this device can connect to the tunnel, but only this process, where web views do their networking, has the other end of its own connections. */
        fun isOurs(client: Int, server: Int) = File("/proc/self/fd").list().orEmpty().any { number ->
            runCatching {
                Os.readlink("/proc/self/fd/$number").startsWith("socket:") && ParcelFileDescriptor.fromFd(number.toInt()).use {
                    val here = Os.getsockname(it.fileDescriptor) as? InetSocketAddress
                    val there = Os.getpeername(it.fileDescriptor) as? InetSocketAddress
                    here?.port == client && there?.port == server && here.address.isLoopbackAddress && there.address.isLoopbackAddress
                }
            }.getOrDefault(false)
        }
    }
}
