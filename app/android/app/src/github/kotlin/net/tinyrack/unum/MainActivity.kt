package net.tinyrack.unum

import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        MethodChannel(engine.dartExecutor.binaryMessenger, "net.tinyrack.unum/updates")
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "github" -> result.success(true)
                        "authorize" -> {
                            val allowed = Build.VERSION.SDK_INT < 26 || packageManager.canRequestPackageInstalls()
                            if (!allowed) {
                                startActivity(Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:$packageName")))
                            }
                            result.success(allowed)
                        }
                        "install" -> {
                            installUpdate()
                            result.success(null)
                        }
                        else -> result.notImplemented()
                    }
                } catch (e: Exception) {
                    result.error("update", e.javaClass.simpleName, null)
                }
            }
    }

    @Suppress("DEPRECATION")
    private fun installUpdate() {
        val apk = File(cacheDir, "updates/update.apk")
        val candidate = requireNotNull(packageManager.getPackageArchiveInfo(apk.path, PackageManager.GET_SIGNATURES))
        val installed = packageManager.getPackageInfo(packageName, PackageManager.GET_SIGNATURES)
        require(candidate.packageName == packageName && candidate.versionCode > installed.versionCode)
        require(requireNotNull(candidate.signatures).isNotEmpty() && candidate.signatures.contentEquals(installed.signatures))
        val uri = FileProvider.getUriForFile(this, "$packageName.updates", apk)
        startActivity(Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        })
    }
}
