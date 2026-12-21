package com.rkkvishva.nothing_dialer.adb

import android.app.RemoteInput
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import com.rkkvishva.nothing_dialer.R

/**
 * Handles inline pairing-code replies and cancel actions from [AdbPairingNotifier].
 */
class AdbPairingReceiver : BroadcastReceiver() {
    companion object {
        const val ACTION_SUBMIT_PAIRING = "com.nothing.dialer.ACTION_ADB_PAIR_SUBMIT"
        const val ACTION_CANCEL_PAIRING = "com.nothing.dialer.ACTION_ADB_PAIR_CANCEL"

        internal fun parsePairingInput(rawInput: String?, discoveredPort: Int?): Pair<Int, String>? {
            val trimmed = rawInput?.trim().orEmpty()
            if (trimmed.isEmpty()) return null

            // Accept formats like:
            //   "526603" (uses mDNS-discovered port)
            //   "40801:526603" or "40801 526603"
            //   "192.168.1.25:40801 526603"
            val explicitMatch = Regex("""(?:^|\D)(\d{4,5})[:\s]+(\d{4,8})\s*$""").find(trimmed)
            if (explicitMatch != null) {
                val port = explicitMatch.groupValues[1].toIntOrNull()
                val code = explicitMatch.groupValues[2]
                if (port != null && port in 1..65535 && code.length >= 4) {
                    return port to code
                }
            }

            val digitsOnly = trimmed.filter { it.isDigit() }
            if (digitsOnly.length in 4..8 && discoveredPort != null && discoveredPort in 1..65535) {
                return discoveredPort to digitsOnly
            }
            return null
        }
    }

    override fun onReceive(context: Context?, intent: Intent?) {
        val ctx = context?.applicationContext ?: return
        when (intent?.action) {
            ACTION_CANCEL_PAIRING -> {
                AdbPairingNotifier.cancel(ctx)
            }
            ACTION_SUBMIT_PAIRING -> {
                val results = RemoteInput.getResultsFromIntent(intent) ?: return
                val rawInput = results.getCharSequence(AdbPairingNotifier.KEY_PAIRING_INPUT)?.toString()
                val parsed = parsePairingInput(rawInput, AdbRecorderBridge.discoveredPairingPort)
                if (parsed == null) {
                    val msg = if (AdbRecorderBridge.discoveredPairingPort == null) {
                        ctx.getString(R.string.adb_notif_missing_port_retry)
                    } else {
                        ctx.getString(R.string.adb_recorder_invalid_pairing_input)
                    }
                    AdbPairingNotifier.showPrompt(ctx, errorText = msg)
                    return
                }

                val (pairingPort, pairingCode) = parsed
                val pendingResult = goAsync()
                AdbPairingNotifier.showPairingInProgress(ctx, pairingPort)
                AdbRecorderBridge.pairAndStart(
                    context = ctx,
                    pairingPort = pairingPort,
                    pairingCode = pairingCode,
                    onPairedWaitingConnect = {
                        AdbPairingNotifier.showPairedConnecting(ctx)
                    },
                ) { ok, err ->
                    try {
                        if (ok) {
                            AdbPairingNotifier.showSuccess(ctx)
                        } else {
                            val retryText = if (AdbRecorderBridge.statusStage == "connect_failed") {
                                ctx.getString(R.string.adb_notif_paired_retry_desc)
                            } else {
                                err ?: ctx.getString(R.string.adb_recorder_pair_failed)
                            }
                            AdbPairingNotifier.showPrompt(ctx, errorText = retryText)
                        }
                    } finally {
                        pendingResult.finish()
                    }
                }
            }
        }
    }
}
