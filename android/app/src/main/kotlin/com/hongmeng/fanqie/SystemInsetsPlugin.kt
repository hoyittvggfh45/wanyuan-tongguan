package com.hongmeng.fanqie

import android.app.Activity
import android.os.Build
import android.view.View
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Exposes `WindowInsetsCompat.getInsetsIgnoringVisibility(navigationBars()).bottom`
 * (in physical pixels) to Flutter so non-immersive routes keep a stable bottom
 * navigation-bar floor while immersive routes temporarily hide the bar.
 */
class SystemInsetsPlugin :
    FlutterPlugin,
    ActivityAware,
    MethodChannel.MethodCallHandler {
    private var channel: MethodChannel? = null
    private var activity: Activity? = null
    private var observedDecorView: View? = null
    private val tracker = SystemNavigationBarInsetTracker()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel =
            MethodChannel(binding.binaryMessenger, CHANNEL).also {
                it.setMethodCallHandler(this)
            }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        detachListener(resetTracker = true)
        channel?.setMethodCallHandler(null)
        channel = null
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        attachToActivity(binding.activity)
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) {
        attachToActivity(binding.activity)
    }

    override fun onDetachedFromActivityForConfigChanges() {
        // Keep last value across configuration change until the recreated window
        // dispatches fresh insets.
        detachListener(resetTracker = false)
    }

    override fun onDetachedFromActivity() {
        detachListener(resetTracker = true)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            METHOD_GET_NAV_BAR_BOTTOM_PX -> {
                if (tracker.currentBottomPx == null) {
                    val decor = observedDecorView ?: activity?.window?.decorView
                    if (decor != null) {
                        ViewCompat.getRootWindowInsets(decor)?.let { handleInsets(decor, it) }
                    }
                }
                result.success(tracker.currentBottomPx)
            }

            else -> result.notImplemented()
        }
    }

    private fun attachToActivity(nextActivity: Activity) {
        detachListener(resetTracker = false)
        activity = nextActivity
        val decor = nextActivity.window?.decorView ?: return
        observedDecorView = decor
        ViewCompat.setOnApplyWindowInsetsListener(decor) { view, insets ->
            handleInsets(view, insets)
            // Forward unchanged so FlutterView and system bars keep exact behavior.
            ViewCompat.onApplyWindowInsets(view, insets)
        }
        val initial = ViewCompat.getRootWindowInsets(decor)
        if (initial != null) {
            handleInsets(decor, initial)
        } else {
            ViewCompat.requestApplyInsets(decor)
        }
    }

    private fun detachListener(resetTracker: Boolean) {
        observedDecorView?.let { ViewCompat.setOnApplyWindowInsetsListener(it, null) }
        observedDecorView = null
        activity = null
        if (resetTracker) {
            tracker.reset()
        }
    }

    private fun handleInsets(view: View, insets: WindowInsetsCompat) {
        // Never include Type.ime() in getInsetsIgnoringVisibility (throws on API 30+).
        val ignoringVisibility =
            insets.getInsetsIgnoringVisibility(WindowInsetsCompat.Type.navigationBars()).bottom
        val visible = insets.getInsets(WindowInsetsCompat.Type.navigationBars()).bottom
        val navBarVisible = insets.isVisible(WindowInsetsCompat.Type.navigationBars())
        val next =
            tracker.update(
                sdkInt = Build.VERSION.SDK_INT,
                ignoringVisibilityBottomPx = ignoringVisibility,
                visibleBottomPx = visible,
                navBarVisible = navBarVisible,
                windowWidthPx = view.width,
                windowHeightPx = view.height,
            )
        if (next != null) {
            channel?.invokeMethod(EVENT_NAV_BAR_BOTTOM_PX_CHANGED, next)
        }
    }

    companion object {
        private const val CHANNEL = "fqapp/system_insets"
        private const val METHOD_GET_NAV_BAR_BOTTOM_PX = "getNavigationBarBottomPx"
        private const val EVENT_NAV_BAR_BOTTOM_PX_CHANGED = "navigationBarBottomPxChanged"
    }
}
