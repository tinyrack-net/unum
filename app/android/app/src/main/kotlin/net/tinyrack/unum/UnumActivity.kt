package net.tinyrack.unum

import android.os.Build
import android.os.Bundle
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsAnimation
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

open class UnumActivity : FlutterActivity() {
    override fun configureFlutterEngine(engine: FlutterEngine) {
        super.configureFlutterEngine(engine)
        engine.platformViewsController.registry.registerViewFactory(
            PodViewFactory.TYPE, PodViewFactory(engine.dartExecutor.binaryMessenger)
        )
    }

    override fun onCreate(savedInstanceState: Bundle?) {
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
