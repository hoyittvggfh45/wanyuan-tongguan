package com.hongmeng.fanqie

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class SystemNavigationBarInsetTrackerTest {
    @Test fun api30KeepsIgnoringVisibilityHeightWhileHiddenAndDropsWhenWindowChanges() {
        val tracker = SystemNavigationBarInsetTracker()

        // Normal portrait gesture navigation bar (72px).
        assertEquals(72, tracker.update(35, 72, 72, true, 1080, 2400))
        // Reader hides the navigation bar: visible drops to 0, ignoringVisibility stays 72.
        assertNull(tracker.update(35, 72, 0, false, 1080, 2400))
        assertEquals(72, tracker.currentBottomPx)

        // Switching to 3-button nav updates live (144px).
        assertEquals(144, tracker.update(35, 144, 144, true, 1080, 2400))
        assertEquals(144, tracker.currentBottomPx)

        // Landscape 3-button nav or top split-screen / PiP reports 0 bottom inset.
        assertEquals(0, tracker.update(35, 0, 0, true, 2400, 1080))
        assertEquals(0, tracker.currentBottomPx)
        // Duplicate 0 is deduplicated.
        assertNull(tracker.update(35, 0, 0, false, 2400, 1080))

        // Negative values from quirky platform builds clamp to 0.
        assertNull(tracker.update(35, -12, 0, false, 2400, 1080))
        assertEquals(0, tracker.currentBottomPx)
    }

    @Test fun legacyApiRetainsSameGeometryInsetWhileHiddenAndClearsOnGeometryChange() {
        val tracker = SystemNavigationBarInsetTracker()

        assertEquals(126, tracker.update(29, 126, 126, true, 1080, 2340))
        // OEM glitch on API 29: both stable and visible report 0 while hidden.
        assertNull(tracker.update(29, 0, 0, false, 1080, 2340))
        assertEquals(126, tracker.currentBottomPx)

        // Rotation / split-screen changes window geometry -> drops to 0 cleanly.
        assertEquals(0, tracker.update(29, 0, 0, false, 2340, 1080))
        assertEquals(0, tracker.currentBottomPx)

        // When bar is visible and genuinely 0 (e.g. hardware keys / no nav bar), clears cache.
        assertEquals(84, tracker.update(28, 84, 84, true, 1080, 2340))
        assertEquals(0, tracker.update(28, 0, 0, true, 1080, 2340))
        assertEquals(0, tracker.currentBottomPx)
        assertNull(tracker.update(28, 0, 0, false, 1080, 2340))
    }

    @Test fun resetClearsCurrentAndCachedState() {
        val tracker = SystemNavigationBarInsetTracker()
        assertEquals(96, tracker.update(29, 96, 96, true, 1080, 2400))
        tracker.reset()
        assertNull(tracker.currentBottomPx)
        assertEquals(0, tracker.update(29, 0, 0, false, 1080, 2400))
    }
}
