package com.rkkvishva.nothing_dialer

import android.content.Context
import org.json.JSONArray
import org.json.JSONObject

/**
 * Local ring-duration store for unanswered incoming and outgoing calls.
 *
 * Android's `CallLog.Calls.DURATION` stores talk time only (always `0` for missed
 * and unanswered calls), so [GlyphInCallService] records measured ring elapsed
 * time here and caps storage at [MAX_ENTRIES] newest entries.
 */
object CallRingDurationStore {
    private const val PREFS_NAME = "nothing_dialer_ring_durations"
    private const val KEY_ENTRIES = "entries_json"
    internal const val MAX_ENTRIES = 500
    internal const val MAX_DURATION_SEC = 600
    private const val DIRECTION_INCOMING = "incoming"
    private const val DIRECTION_OUTGOING = "outgoing"

    internal fun normalizeNumberKey(raw: String?): String {
        val digits = raw.orEmpty().filter { it.isDigit() }
        if (digits.isEmpty()) return ""
        return if (digits.length > 10) digits.takeLast(10) else digits
    }

    internal fun sanitizeDirection(raw: String?): String? =
        when (raw?.trim()?.lowercase()) {
            DIRECTION_INCOMING -> DIRECTION_INCOMING
            DIRECTION_OUTGOING -> DIRECTION_OUTGOING
            else -> null
        }

    @Synchronized
    private fun loadAllRaw(context: Context): JSONArray {
        val raw = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getString(KEY_ENTRIES, null)
            ?: return JSONArray()
        return try {
            JSONArray(raw)
        } catch (_: Throwable) {
            JSONArray()
        }
    }

    @Synchronized
    private fun saveAllRaw(context: Context, arr: JSONArray) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putString(KEY_ENTRIES, arr.toString())
            .commit()
    }

    @Synchronized
    fun record(
        context: Context,
        number: String,
        timestampMs: Long,
        durationSec: Int,
        direction: String,
    ): Boolean {
        val numKey = normalizeNumberKey(number)
        val cleanDir = sanitizeDirection(direction) ?: return false
        if (numKey.isEmpty() || timestampMs <= 0L) return false
        val clampedSec = durationSec.coerceIn(0, MAX_DURATION_SEC)

        val existing = loadAllRaw(context)
        val items = ArrayList<JSONObject>(minOf(existing.length() + 1, MAX_ENTRIES + 1))
        for (i in 0 until existing.length()) {
            val obj = existing.optJSONObject(i) ?: continue
            val existingNumKey = obj.optString("numKey")
            val existingTs = obj.optLong("timestampMs", 0L)
            val existingDir = sanitizeDirection(obj.optString("direction")) ?: continue
            if (existingNumKey.isEmpty() || existingTs <= 0L) continue
            if (existingNumKey == numKey && existingTs == timestampMs && existingDir == cleanDir) {
                continue
            }
            items.add(obj)
        }

        items.add(
            JSONObject().apply {
                put("numKey", numKey)
                put("timestampMs", timestampMs)
                put("durationSec", clampedSec)
                put("direction", cleanDir)
            },
        )

        items.sortByDescending { it.optLong("timestampMs", 0L) }
        val capped = JSONArray()
        for (i in 0 until minOf(items.size, MAX_ENTRIES)) {
            capped.put(items[i])
        }
        saveAllRaw(context, capped)
        return true
    }

    @Synchronized
    fun getAll(context: Context): List<Map<String, Any>> {
        val arr = loadAllRaw(context)
        val out = ArrayList<Map<String, Any>>(minOf(arr.length(), MAX_ENTRIES))
        for (i in 0 until arr.length()) {
            val obj = arr.optJSONObject(i) ?: continue
            val numKey = obj.optString("numKey")
            val ts = obj.optLong("timestampMs", 0L)
            val dir = sanitizeDirection(obj.optString("direction")) ?: continue
            val sec = obj.optInt("durationSec", -1)
            if (numKey.isEmpty() || ts <= 0L || sec < 0) continue
            out.add(
                mapOf(
                    "numKey" to numKey,
                    "timestampMs" to ts,
                    "durationSec" to sec.coerceIn(0, MAX_DURATION_SEC),
                    "direction" to dir,
                ),
            )
        }
        return out.sortedByDescending { (it["timestampMs"] as? Long) ?: 0L }
    }

    @Synchronized
    fun getForNumber(context: Context, number: String): List<Map<String, Any>> {
        val numKey = normalizeNumberKey(number)
        if (numKey.isEmpty()) return emptyList()
        return getAll(context).filter { it["numKey"] == numKey }
    }
}
