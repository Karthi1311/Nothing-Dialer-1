package com.rkkvishva.nothing_dialer.adb

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.RemoteInput
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import androidx.core.content.ContextCompat
import com.rkkvishva.nothing_dialer.MainActivity
import com.rkkvishva.nothing_dialer.R

/**
 * Shizuku-style interactive notification for Android 11+ Wireless Debugging pairing.
 * Lets the user stay inside System Settings -> Wireless debugging, tap Reply on the
 * notification once mDNS finds the pairing port, and enter the 6-digit pairing code.
 */
object AdbPairingNotifier {
    const val CHANNEL_ID = "adb_wireless_pairing"
    const val NOTIF_ID = 94010
    const val KEY_PAIRING_INPUT = "adb_pairing_code_input"

    @Volatile
    var isSessionActive: Boolean = false
        private set

    fun hasNotificationPermission(context: Context): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
        return ContextCompat.checkSelfPermission(
            context,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
    }

    fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val existing = nm.getNotificationChannel(CHANNEL_ID)
        if (existing != null) return
        val ch = NotificationChannel(
            CHANNEL_ID,
            context.getString(R.string.adb_notif_channel_name),
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = context.getString(R.string.adb_notif_channel_desc)
            setShowBadge(false)
        }
        nm.createNotificationChannel(ch)
    }

    fun startSession(context: Context): Boolean {
        val app = context.applicationContext
        if (!AdbRecorderBridge.isSupported() || !hasNotificationPermission(app)) {
            return false
        }
        isSessionActive = true
        AdbRecorderBridge.startMdnsDiscovery(app)
        showPrompt(app)
        return true
    }

    fun refreshIfActive(context: Context) {
        if (!isSessionActive) return
        val app = context.applicationContext
        if (AdbRecorderBridge.isReady()) {
            showSuccess(app)
            return
        }
        showPrompt(app)
    }

    fun showPrompt(context: Context, errorText: String? = null) {
        val app = context.applicationContext
        if (!hasNotificationPermission(app)) return
        ensureChannel(app)

        val detectedPort = AdbRecorderBridge.discoveredPairingPort
        val title = if (detectedPort != null) {
            app.getString(R.string.adb_notif_title_port_found, detectedPort)
        } else {
            app.getString(R.string.adb_notif_title_waiting_port)
        }
        val body = errorText?.takeIf { it.isNotBlank() }
            ?: if (detectedPort != null) {
                app.getString(R.string.adb_notif_body_enter_code)
            } else {
                app.getString(R.string.adb_notif_body_open_pair_screen)
            }

        val remoteInput = RemoteInput.Builder(KEY_PAIRING_INPUT)
            .setLabel(
                if (detectedPort != null) {
                    app.getString(R.string.adb_notif_input_code_hint)
                } else {
                    app.getString(R.string.adb_notif_input_port_or_code_hint)
                },
            )
            .build()

        val replyIntent = Intent(app, AdbPairingReceiver::class.java).apply {
            action = AdbPairingReceiver.ACTION_SUBMIT_PAIRING
        }
        val replyFlags = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_MUTABLE
        } else {
            PendingIntent.FLAG_UPDATE_CURRENT
        }
        val replyPending = PendingIntent.getBroadcast(app, 410, replyIntent, replyFlags)
        val replyAction = Notification.Action.Builder(
            android.R.drawable.ic_menu_send,
            app.getString(R.string.adb_notif_action_enter_code),
            replyPending,
        )
            .addRemoteInput(remoteInput)
            .build()

        val settingsIntent = AdbRecorderBridge.wirelessDebuggingIntent(app)
        val settingsPending = PendingIntent.getActivity(
            app,
            411,
            settingsIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val settingsAction = Notification.Action.Builder(
            android.R.drawable.ic_menu_preferences,
            app.getString(R.string.adb_notif_action_open_settings),
            settingsPending,
        ).build()

        val cancelIntent = Intent(app, AdbPairingReceiver::class.java).apply {
            action = AdbPairingReceiver.ACTION_CANCEL_PAIRING
        }
        val cancelPending = PendingIntent.getBroadcast(
            app,
            412,
            cancelIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val cancelAction = Notification.Action.Builder(
            android.R.drawable.ic_menu_close_clear_cancel,
            app.getString(android.R.string.cancel),
            cancelPending,
        ).build()

        val builder = newBuilder(app)
            .setSmallIcon(R.drawable.ic_phone_in_talk)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setContentIntent(settingsPending)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setAutoCancel(false)
            .addAction(replyAction)
            .addAction(settingsAction)
            .addAction(cancelAction)

        post(app, builder.build())
    }

    fun showPairingInProgress(context: Context, pairingPort: Int) {
        val app = context.applicationContext
        if (!hasNotificationPermission(app)) return
        ensureChannel(app)
        val builder = newBuilder(app)
            .setSmallIcon(R.drawable.ic_phone_in_talk)
            .setContentTitle(app.getString(R.string.adb_notif_pairing_in_progress, pairingPort))
            .setContentText(app.getString(R.string.adb_notif_pairing_connecting_desc))
            .setProgress(0, 0, true)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
        post(app, builder.build())
    }

    fun showPairedConnecting(context: Context) {
        val app = context.applicationContext
        if (!hasNotificationPermission(app)) return
        ensureChannel(app)
        val builder = newBuilder(app)
            .setSmallIcon(R.drawable.ic_phone_in_talk)
            .setContentTitle(app.getString(R.string.adb_notif_pairing_connecting_title))
            .setContentText(app.getString(R.string.adb_notif_pairing_connecting_desc))
            .setProgress(0, 0, true)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
        post(app, builder.build())
    }

    fun showSuccess(context: Context) {
        val app = context.applicationContext
        isSessionActive = false
        AdbRecorderBridge.stopMdnsDiscovery(force = true)
        if (!hasNotificationPermission(app)) return
        ensureChannel(app)

        val openAppPending = PendingIntent.getActivity(
            app,
            413,
            Intent(app, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                    Intent.FLAG_ACTIVITY_CLEAR_TOP or
                    Intent.FLAG_ACTIVITY_SINGLE_TOP
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val body = app.getString(R.string.adb_notif_pair_success_body)
        val builder = newBuilder(app)
            .setSmallIcon(R.drawable.ic_phone_in_talk)
            .setContentTitle(app.getString(R.string.adb_notif_pair_success_title))
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setContentIntent(openAppPending)
            .setOngoing(false)
            .setAutoCancel(true)
        post(app, builder.build())
    }

    fun cancel(context: Context) {
        isSessionActive = false
        AdbRecorderBridge.stopMdnsDiscovery(force = true)
        val nm = context.applicationContext.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.cancel(NOTIF_ID)
    }

    fun cancelPromptIfActive(context: Context) {
        if (!isSessionActive) return
        cancel(context)
    }

    private fun newBuilder(app: Context): Notification.Builder {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(app, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(app)
        }
    }

    private fun post(app: Context, notification: Notification) {
        val nm = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        nm.notify(NOTIF_ID, notification)
    }
}
