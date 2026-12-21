package com.hongmeng.fanqie

/**
 * Tracks the authoritative bottom navigation-bar inset in physical pixels even
 * while immersive pages temporarily hide the navigation bar.
 *
 * On API 30+ [ignoringVisibilityBottomPx] comes from
 * `WindowInsetsCompat.getInsetsIgnoringVisibility(Type.navigationBars())`, which
 * stays non-zero while hidden and accurately drops to 0 in landscape 3-button
 * navigation, top split-screen, and PiP.
 *
 * On API 24-29 Android falls back to deprecated stable insets; a small number
 * of OEM builds transiently report 0 while the bar is hidden. For that range,
 * keep the last non-zero value for the same window geometry only while the
 * navigation bar is actually hidden.
 */
internal class SystemNavigationBarInsetTracker {
    var currentBottomPx: Int? = null
        private set

    private var cachedWidthPx = 0
    private var cachedHeightPx = 0
    private var cachedBottomPx = 0

    fun update(
        sdkInt: Int,
        ignoringVisibilityBottomPx: Int,
        visibleBottomPx: Int,
        navBarVisible: Boolean,
        windowWidthPx: Int,
        windowHeightPx: Int,
    ): Int? {
        val resolved =
            if (sdkInt >= API_30) {
                ignoringVisibilityBottomPx.coerceAtLeast(0)
            } else {
                resolveLegacy(
                    ignoringVisibilityBottomPx = ignoringVisibilityBottomPx,
                    visibleBottomPx = visibleBottomPx,
                    navBarVisible = navBarVisible,
                    windowWidthPx = windowWidthPx,
                    windowHeightPx = windowHeightPx,
                )
            }
        if (resolved == currentBottomPx) return null
        currentBottomPx = resolved
        return resolved
    }

    fun reset() {
        currentBottomPx = null
        cachedWidthPx = 0
        cachedHeightPx = 0
        cachedBottomPx = 0
    }

    private fun resolveLegacy(
        ignoringVisibilityBottomPx: Int,
        visibleBottomPx: Int,
        navBarVisible: Boolean,
        windowWidthPx: Int,
        windowHeightPx: Int,
    ): Int {
        val raw = maxOf(ignoringVisibilityBottomPx, visibleBottomPx).coerceAtLeast(0)
        val hasGeometry = windowWidthPx > 0 && windowHeightPx > 0
        if (raw > 0) {
            if (hasGeometry) {
                cachedWidthPx = windowWidthPx
                cachedHeightPx = windowHeightPx
                cachedBottomPx = raw
            }
            return raw
        }
        val sameGeometry =
            hasGeometry &&
                windowWidthPx == cachedWidthPx &&
                windowHeightPx == cachedHeightPx &&
                cachedBottomPx > 0
        if (!navBarVisible && sameGeometry) {
            return cachedBottomPx
        }
        cachedWidthPx = 0
        cachedHeightPx = 0
        cachedBottomPx = 0
        return 0
    }

    private companion object {
        const val API_30 = 30
    }
}
