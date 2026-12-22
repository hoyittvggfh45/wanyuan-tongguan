package com.hongmeng.fanqie

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DisplayRefreshRateTest {
    private fun mode(
        id: Int,
        refreshRate: Double,
        width: Int = 1220,
        height: Int = 2712,
    ) = DisplayRefreshRate.Mode(id, width, height, refreshRate)

    @Test fun picksHighestRefreshRateAtCurrentResolution() {
        val modes = listOf(
            mode(1, 60.0),
            mode(2, 90.0),
            mode(3, 120.0),
            mode(4, 144.0),
        )
        assertEquals(4, DisplayRefreshRate.selectMode(modes, currentModeId = 1))
    }

    @Test fun ignoresHigherRefreshRateModesOfOtherResolutions() {
        val modes = listOf(
            mode(1, 60.0),
            mode(2, 144.0, width = 1080, height = 2400),
            mode(3, 120.0, width = 1440, height = 3200),
        )
        assertNull(DisplayRefreshRate.selectMode(modes, currentModeId = 1))
    }

    @Test fun returnsNullWhenCurrentModeIsAlreadyFastest() {
        val modes = listOf(
            mode(1, 60.0),
            mode(2, 120.0),
        )
        assertNull(DisplayRefreshRate.selectMode(modes, currentModeId = 2))
    }

    @Test fun returnsNullForEmptyOrUnknownModeList() {
        assertNull(DisplayRefreshRate.selectMode(emptyList(), currentModeId = 1))
        val modes = listOf(mode(1, 60.0), mode(2, 120.0))
        assertNull(DisplayRefreshRate.selectMode(modes, currentModeId = 99))
    }

    @Test fun ignoresMalformedRefreshRates() {
        val negativeCurrent = listOf(
            mode(1, -1.0),
            mode(2, 120.0),
        )
        assertNull(DisplayRefreshRate.selectMode(negativeCurrent, currentModeId = 1))

        val malformedCandidates = listOf(
            mode(1, 60.0),
            mode(2, -120.0),
            mode(3, Double.NaN),
            mode(4, Double.POSITIVE_INFINITY),
        )
        assertNull(DisplayRefreshRate.selectMode(malformedCandidates, currentModeId = 1))
    }

    @Test fun tieBreakPrefersHighestModeIdDeterministically() {
        val modes = listOf(
            mode(1, 60.0),
            mode(2, 120.0),
            mode(3, 120.0),
            mode(4, 120.0),
        )
        assertEquals(4, DisplayRefreshRate.selectMode(modes, currentModeId = 1))
        assertEquals(4, DisplayRefreshRate.selectMode(modes.reversed(), currentModeId = 1))
    }
}
