package net.tinyrack.unum

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Bitmap
import android.net.Uri
import android.net.http.SslError
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Message
import android.view.View
import android.webkit.GeolocationPermissions
import android.webkit.PermissionRequest
import android.webkit.RenderProcessGoneDetail
import android.webkit.SslErrorHandler
import android.webkit.ValueCallback
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.FrameLayout
import androidx.webkit.WebMessageCompat
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.io.ByteArrayInputStream

internal class PodViewFactory(private val messenger: BinaryMessenger) :
    PlatformViewFactory(StandardMessageCodec.INSTANCE) {
    companion object {
        const val TYPE = "net.tinyrack.unum/capsule"
    }

    override fun create(context: Context, viewId: Int, args: Any?): PlatformView = PodView(
        context, MethodChannel(messenger, "$TYPE/$viewId"), (args as? Map<*, *>)?.get("html") as? String
    )
}

private const val ORIGIN = "https://capsule.invalid"
private const val BASE = "$ORIGIN/"
private val localFrames = setOf("about:srcdoc", "about:blank")
private val base64 = Regex("[A-Za-z0-9+/]++={0,2}")

private class PodView(
    context: Context,
    private val channel: MethodChannel,
    private var html: String?
) : PlatformView {
    private val container = FrameLayout(context)
    private val main = Handler(Looper.getMainLooper())
    private var browser: WebView? = null
    private var closed = false

    init {
        channel.setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "start" -> if (!closed && browser == null) start()
                    "reply" -> {
                        val data = call.arguments as? String
                        if (data == null || data.length % 4 != 0 || !base64.matches(data)) {
                            result.error("invalid_reply", "Expected base64", null)
                            return@setMethodCallHandler
                        }
                        browser?.evaluateJavascript("window.unumCapsuleReply('$data')", null)
                    }
                    "close" -> close()
                    else -> return@setMethodCallHandler result.notImplemented()
                }
                result.success(null)
            } catch (_: RuntimeException) {
                stop()
                result.error("capsule", "WebView unavailable", null)
            }
        }
    }

    override fun getView(): View = container

    @SuppressLint("SetJavaScriptEnabled")
    @Suppress("DEPRECATION")
    private fun start() {
        val shell = html
        html = null
        if (shell.isNullOrBlank() || !WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) {
            stop()
            return
        }
        val view = WebView(container.context)
        browser = view
        view.settings.apply {
            blockNetworkLoads = true
            blockNetworkImage = true
            cacheMode = WebSettings.LOAD_NO_CACHE
            mixedContentMode = WebSettings.MIXED_CONTENT_NEVER_ALLOW
            allowFileAccess = false
            allowContentAccess = false
            allowFileAccessFromFileURLs = false
            allowUniversalAccessFromFileURLs = false
            domStorageEnabled = false
            setGeolocationEnabled(false)
            javaScriptCanOpenWindowsAutomatically = false
            // Route target=_blank to onCreateWindow instead of the current view.
            setSupportMultipleWindows(true)
            javaScriptEnabled = true
        }
        if (Build.VERSION.SDK_INT >= 26) {
            view.importantForAutofill = View.IMPORTANT_FOR_AUTOFILL_NO_EXCLUDE_DESCENDANTS
        }
        view.setOnLongClickListener { true }
        view.setDownloadListener { _, _, _, _, _ -> stop() }
        view.webChromeClient = DenyChromeClient()
        view.webViewClient = Client(shell)
        // Never use addJavascriptInterface: the opaque srcdoc must not get a native binding.
        WebViewCompat.addWebMessageListener(view, "UnumCapsule", setOf(ORIGIN)) {
                sender, message, origin, isMainFrame, _ ->
            if (sender === browser && isMainFrame && origin.toString().removeSuffix("/") == ORIGIN &&
                message.type == WebMessageCompat.TYPE_STRING) {
                channel.invokeMethod("message", message.data)
            }
        }
        container.addView(view)
        view.loadUrl(BASE)
    }

    private inner class Client(private val document: String) : WebViewClient() {
        private val served = java.util.concurrent.atomic.AtomicBoolean(false)
        private var started = false

        override fun onPageStarted(view: WebView, url: String?, favicon: Bitmap?) {
            if (started || url != BASE) stop()
            started = true
        }

        override fun doUpdateVisitedHistory(view: WebView, url: String?, isReload: Boolean) {
            if (isReload || url != BASE) stop()
        }

        override fun shouldOverrideUrlLoading(view: WebView, request: WebResourceRequest): Boolean {
            if (!request.isForMainFrame && request.url.toString() in localFrames) return false
            stop()
            return true
        }

        @Deprecated("Legacy WebView callback")
        override fun shouldOverrideUrlLoading(view: WebView, url: String): Boolean {
            stop()
            return true
        }

        // Runs off the UI thread. Even the shell origin is not a fetchable resource.
        override fun shouldInterceptRequest(view: WebView, request: WebResourceRequest): WebResourceResponse? {
            if (request.isForMainFrame && request.method == "GET" && request.url.toString() == BASE &&
                served.compareAndSet(false, true)) {
                return WebResourceResponse("text/html", "UTF-8", 200, "OK",
                    mapOf("Cache-Control" to "no-store"), document.byteInputStream())
            }
            if (!request.isForMainFrame && request.url.toString() in localFrames) return null
            if (request.isForMainFrame) main.post { stop() }
            return WebResourceResponse(
                "text/plain", "UTF-8", 403, "Blocked", emptyMap(), ByteArrayInputStream(byteArrayOf())
            )
        }

        override fun onReceivedError(view: WebView, request: WebResourceRequest, error: WebResourceError) {
            stop()
        }

        override fun onReceivedHttpError(view: WebView, request: WebResourceRequest, response: WebResourceResponse) {
            if (request.isForMainFrame) stop()
        }

        override fun onReceivedSslError(view: WebView, handler: SslErrorHandler, error: SslError) {
            handler.cancel()
            stop()
        }

        override fun onRenderProcessGone(view: WebView, detail: RenderProcessGoneDetail): Boolean {
            stop()
            return true
        }
    }

    private fun stop() {
        if (closed) return
        close()
        channel.invokeMethod("stopped", null)
    }

    private fun close() {
        closed = true
        html = null
        val view = browser ?: return
        browser = null
        // Revoke callbacks immediately, but never destroy a WebView inside its own callback.
        container.removeView(view)
        main.post { view.destroy() }
    }

    override fun dispose() {
        channel.setMethodCallHandler(null)
        close()
    }
}

private class DenyChromeClient : WebChromeClient() {
    override fun onCreateWindow(view: WebView, dialog: Boolean, gesture: Boolean, result: Message) = false

    override fun onPermissionRequest(request: PermissionRequest) = request.deny()

    override fun onGeolocationPermissionsShowPrompt(origin: String, callback: GeolocationPermissions.Callback) {
        callback.invoke(origin, false, false)
    }

    override fun onShowFileChooser(
        view: WebView, callback: ValueCallback<Array<Uri>>, params: FileChooserParams
    ): Boolean {
        callback.onReceiveValue(null)
        return true
    }
}
