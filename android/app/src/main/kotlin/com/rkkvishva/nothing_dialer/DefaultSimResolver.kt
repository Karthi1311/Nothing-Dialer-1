package com.rkkvishva.nothing_dialer

import android.content.Context

/** Matches [lib/screens/sim_picker_sheet.dart] keys. */
object DefaultSimResolver {
    private const val KEY_MODE = "default_sim_mode"
    private const val KEY_INDEX = "default_sim_index"
    private const val MODE_FIXED = "fixed"

    /**
     * SIM index for placing a call from a context where the user cannot pick a SIM
     * (e.g. missed-call notification, callback reminder, or external `ACTION_CALL`).
     * Honors per-number saved SIM (`pref_sim_num_mode_<digits>`) before global default.
     */
    fun resolveSimIndexForOutgoing(context: Context, number: String? = null): Int {
        val explicit = resolveExplicitFixedSim(context, number)
        return explicit ?: 0
    }

    /**
     * Returns a fixed 0-based SIM index if the number (or global setting) specifies one,
     * or `null` when the user has not forced a fixed SIM.
     */
    fun resolveExplicitFixedSim(context: Context, number: String? = null): Int? {
        val numKey = CallNotesStore.normalizeNumberKey(number)
        if (numKey.isNotEmpty()) {
            val numMode = FlutterPrefs.getString(context, "pref_sim_num_mode_$numKey")
            if (numMode == MODE_FIXED) {
                val numIdx = FlutterPrefs.getInt(context, "pref_sim_num_$numKey")
                if (numIdx != null && numIdx >= 0) return numIdx
            } else if (numMode == "ask") {
                return null
            }
        }
        val mode = FlutterPrefs.getString(context, KEY_MODE) ?: "ask"
        if (mode != MODE_FIXED) return null
        val idx = FlutterPrefs.getInt(context, KEY_INDEX)
        return idx?.takeIf { it >= 0 }
    }
}
