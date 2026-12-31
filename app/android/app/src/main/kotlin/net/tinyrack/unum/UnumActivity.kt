package net.tinyrack.unum

import android.content.ContentResolver
import android.content.Intent
import android.os.Build
import android.os.Bundle
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsAnimation
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlin.concurrent.thread

open class UnumActivity : FlutterActivity() {
    private class Download(val bytes: ByteArray, val result: MethodChannel.Result, val code: Int) {
        var writing = false
    }

    private var connectTls: ConnectTlsChannel? = null
    private var downloadChannel: MethodChannel? = null
    private var pending: Download? = null
    private var nextCode = 0x5500

    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        connectTls = ConnectTlsChannel(engine.dartExecutor.binaryMessenger, this)
        NativePush.launch(this, intent)
        downloadChannel = MethodChannel(engine.dartExecutor.binaryMessenger, "net.tinyrack.unum/download").apply {
            setMethodCallHandler(::handleDownload)
        }
        engine.platformViewsController.registry.registerViewFactory(
            PodViewFactory.TYPE, PodViewFactory(engine.dartExecutor.binaryMessenger)
        )
    }

    override fun cleanUpFlutterEngine(engine: FlutterEngine) {
        NativePush.detach(this)
        connectTls?.detach()
        connectTls = null
        downloadChannel?.setMethodCallHandler(null)
        downloadChannel = null
        val request = pending
        pending = null
        request?.result?.error("detached", "Activity detached during download", null)
        super.cleanUpFlutterEngine(engine)
    }

    internal fun brokerTokenChanged() = runOnUiThread { connectTls?.brokerTokenChanged() }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        if (NativePush.launch(this, intent)) connectTls?.pushTapAvailable()
    }

    override fun onResume() {
        super.onResume()
        NativePush.foreground(this, true)
    }

    override fun onPause() {
        NativePush.foreground(this, false)
        super.onPause()
    }

    override fun onRequestPermissionsResult(code: Int, permissions: Array<out String>, grants: IntArray) {
        if (!NativePush.permission(this, code)) super.onRequestPermissionsResult(code, permissions, grants)
    }

    private fun safeName(name: String): String {
        val leaf = name.substringAfterLast('/').substringAfterLast('\\')
            .replace(Regex("""[\p{Cc}\p{Cf}:*?"<>|]"""), "_")
            .trim { it.isWhitespace() || it == '.' }
        if (leaf.isEmpty()) return "download"
        if (leaf.toByteArray().size <= 240) return leaf
        val suffix = leaf.substringAfterLast('.', "").takeIf { it.length in 1..16 }
        return leaf.take(60).dropLastWhile { it.isHighSurrogate() } + (suffix?.let { ".$it" } ?: "")
    }

    @Suppress("DEPRECATION")
    private fun handleDownload(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "save") return result.notImplemented()
        if (pending != null) return result.error("busy", "Download already in progress", null)
        if (isFinishing || isDestroyed) return result.error("detached", "Activity unavailable", null)
        val args = call.arguments as? Map<*, *>
        val name = args?.get("name") as? String
        val mime = args?.get("mime") as? String
        val bytes = args?.get("bytes") as? ByteArray
        if (name == null || mime == null || bytes == null) {
            return result.error("invalid_arguments", "Expected name, mime and bytes", null)
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = mime.substringBefore(';').trim().ifBlank { "application/octet-stream" }
            putExtra(Intent.EXTRA_TITLE, safeName(name))
        }
        val code = nextCode
        nextCode = if (code == 0x55ff) 0x5500 else code + 1
        pending = Download(bytes, result, code)
        try {
            startActivityForResult(intent, code)
        } catch (e: Exception) {
            pending = null
            result.error("picker_failed", e.javaClass.simpleName, null)
        }
    }

    @Suppress("DEPRECATION")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        val request = pending
        if (request == null || request.code != requestCode) {
            return super.onActivityResult(requestCode, resultCode, data)
        }
        if (request.writing) return
        if (resultCode == RESULT_CANCELED) {
            pending = null
            return request.result.success(false)
        }
        val uri = data?.data
        if (resultCode != RESULT_OK || uri == null || uri.scheme != ContentResolver.SCHEME_CONTENT ||
            uri.authority.isNullOrBlank()) {
            pending = null
            return request.result.error("invalid_destination", "Expected a content URI", null)
        }
        request.writing = true
        val resolver = applicationContext.contentResolver
        thread(name = "unum-download") {
            val failure = try {
                checkNotNull(resolver.openOutputStream(uri, "wt")).use { it.write(request.bytes) }
                null
            } catch (e: Exception) {
                e.javaClass.simpleName
            }
            runOnUiThread {
                // Engine cleanup may already have completed this call.
                if (pending !== request) return@runOnUiThread
                pending = null
                if (failure == null) request.result.success(true)
                else request.result.error("write_failed", failure, null)
            }
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        // Never associate an old picker result with a new engine's bytes.
        outState.putInt("unum.download.nextCode", nextCode)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        nextCode = savedInstanceState?.getInt("unum.download.nextCode", nextCode) ?: nextCode
        super.onCreate(savedInstanceState)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            // Observe the parent: FlutterView owns its own IME animation callback.
            val content = findViewById<View>(android.R.id.content)
            content.setWindowInsetsAnimationCallback(object : WindowInsetsAnimation.Callback(
                WindowInsetsAnimation.Callback.DISPATCH_MODE_CONTINUE_ON_SUBTREE
            ) {
                override fun onProgress(insets: WindowInsets, running: MutableList<WindowInsetsAnimation>) = insets

                override fun onEnd(animation: WindowInsetsAnimation) {
                    if (animation.typeMask and WindowInsets.Type.ime() == 0) return
                    // Flutter can replay a cached end inset after an interrupted animation.
                    // Wait for its onEnd and recheck in case the keyboard has reopened.
                    content.post {
                        if (content.rootWindowInsets?.isVisible(WindowInsets.Type.ime()) == false) {
                            content.requestApplyInsets()
                        }
                    }
                }
            })
        }
    }
}
