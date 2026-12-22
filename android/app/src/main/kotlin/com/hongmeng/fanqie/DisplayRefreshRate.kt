package com.hongmeng.fanqie

/**
 * Picks the highest-refresh-rate display mode at the current resolution.
 *
 * Pure data + pure selector so the policy is unit-testable without
 * android.view.Display. Only per-window display mode preferences are chosen;
 * global display settings and resolution are never touched.
 */
internal object DisplayRefreshRate {
    internal data class Mode(
        val id: Int,
        val width: Int,
        val height: Int,
        val refreshRate: Double,
    )

    /**
     * Returns the id of the fastest mode whose resolution matches the current
     * mode's resolution, or null when the current mode is already the fastest
     * at that resolution, the list is empty/unknown, or no strictly higher
     * refresh rate exists. Ties break on the highest mode id so the choice is
     * deterministic regardless of the order reported by the system.
     */
    internal fun selectMode(modes: List<Mode>, currentModeId: Int): Int? {
        val current = modes.firstOrNull { it.id == currentModeId } ?: return null
        if (!isUsableRate(current.refreshRate)) return null
        var best: Mode? = null
        for (mode in modes) {
            if (mode.width != current.width || mode.height != current.height) continue
            if (!isUsableRate(mode.refreshRate)) continue
            if (mode.refreshRate <= current.refreshRate) continue
            val candidate = best
            if (candidate == null ||
                mode.refreshRate > candidate.refreshRate ||
                (mode.refreshRate == candidate.refreshRate && mode.id > candidate.id)
            ) {
                best = mode
            }
        }
        return best?.id
    }

    private fun isUsableRate(refreshRate: Double): Boolean =
        refreshRate.isFinite() && refreshRate > 0.0
}
