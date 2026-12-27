package com.rkkvishva.nothing_dialer.adb

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.Binder
import android.os.Bundle
import android.os.IBinder
import android.os.Process
import android.util.Log
import com.rkkvishva.nothing_dialer.shizuku.ICallAudioCaptureService
import java.security.MessageDigest
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Receives an [ICallAudioCaptureService] binder directly from our detached `uid=2000`
 * (`com.android.shell`) [AdbRecorderDaemon] process started over Wireless Debugging.
 *
 * Security: verifies BOTH `Binder.getCallingUid() == SHELL_UID || 0` AND a per-launch
 * one-time CSPRNG token before accepting or replacing the live binder.
 */
class LocalAdbBridgeProvider : ContentProvider() {

    companion object {
        private const val TAG = "LocalAdbBridgeProvider"
        const val METHOD_REGISTER_BINDER = "registerBinder"
        const val EXTRA_BINDER = "binder"
        const val EXTRA_REATTACH_SECRET = "reattachSecret"
        const val EXTRA_REATTACH_PORT = "reattachPort"

        private val lock = Any()

        @Volatile
        private var expectedToken: String? = null

        @Volatile
        private var liveService: ICallAudioCaptureService? = null

        @Volatile
        private var liveBinder: IBinder? = null

        private var pendingLatch: CountDownLatch? = null

        private val deathRecipient = IBinder.DeathRecipient {
            Log.w(TAG, "UID-2000 ADB capture daemon died")
            synchronized(lock) {
                liveService = null
                liveBinder = null
            }
        }

        fun prepareRegistration(token: String): CountDownLatch {
            synchronized(lock) {
                expectedToken = token
                val latch = CountDownLatch(1)
                pendingLatch = latch
                return latch
            }
        }

        fun clearPendingToken(token: String) {
            synchronized(lock) {
                if (expectedToken == token) {
                    expectedToken = null
                    pendingLatch = null
                }
            }
        }

        fun getService(): ICallAudioCaptureService? {
            val svc = liveService ?: return null
            val alive = try {
                svc.asBinder().pingBinder()
            } catch (_: Throwable) {
                false
            }
            if (!alive) {
                synchronized(lock) {
                    if (liveService === svc) {
                        liveService = null
                        liveBinder = null
                    }
                }
                return null
            }
            return svc
        }

        fun stopDaemon() {
            val svc = synchronized(lock) {
                val current = liveService
                try {
                    liveBinder?.unlinkToDeath(deathRecipient, 0)
                } catch (_: Throwable) {}
                liveService = null
                liveBinder = null
                expectedToken = null
                current
            }
            if (svc != null) {
                try {
                    svc.destroy()
                } catch (_: Throwable) {}
            }
        }

        fun waitForService(latch: CountDownLatch, timeoutMs: Long): ICallAudioCaptureService? {
            return try {
                latch.await(timeoutMs, TimeUnit.MILLISECONDS)
                getService()
            } catch (_: InterruptedException) {
                null
            }
        }
    }

    override fun onCreate(): Boolean = true

    override fun call(method: String, arg: String?, extras: Bundle?): Bundle? {
        if (method != METHOD_REGISTER_BINDER) return null

        val callingUid = Binder.getCallingUid()
        if (callingUid != Process.SHELL_UID && callingUid != 0) {
            Log.w(TAG, "Rejected unauthorized caller uid=$callingUid")
            throw SecurityException("Unauthorized UID $callingUid")
        }

        val binder = extras?.getBinder(EXTRA_BINDER) ?: return null
        val iface = ICallAudioCaptureService.Stub.asInterface(binder) ?: return null

        val oldServiceToReplace: ICallAudioCaptureService?
        synchronized(lock) {
            val token = expectedToken
            val tokenMatches = !token.isNullOrEmpty() &&
                arg != null &&
                MessageDigest.isEqual(
                    arg.toByteArray(Charsets.UTF_8),
                    token.toByteArray(Charsets.UTF_8),
                )
            if (!tokenMatches) {
                Log.w(TAG, "Rejected registration with invalid or expired token")
                throw SecurityException("Invalid registration token")
            }
            expectedToken = null

            oldServiceToReplace = liveService?.takeIf { it.asBinder() !== binder }
            try {
                liveBinder?.unlinkToDeath(deathRecipient, 0)
            } catch (_: Throwable) {}
            try {
                binder.linkToDeath(deathRecipient, 0)
            } catch (t: Throwable) {
                Log.w(TAG, "linkToDeath failed: ${t.message}")
            }
            liveBinder = binder
            liveService = iface
            pendingLatch?.countDown()
            pendingLatch = null
        }

        if (oldServiceToReplace != null) {
            try {
                oldServiceToReplace.destroy()
            } catch (_: Throwable) {}
        }

        Log.i(TAG, "Registered UID-$callingUid capture daemon cleanly")
        val appCtx = context?.applicationContext
        val reply = Bundle().apply { putBoolean("ok", true) }
        if (appCtx != null) {
            val incomingPort = extras?.getInt(EXTRA_REATTACH_PORT, -1) ?: -1
            if (incomingPort in 1..65535) {
                AdbRecorderBridge.saveReattachPort(appCtx, incomingPort)
            }
            val secret = AdbRecorderBridge.getOrCreateReattachSecret(appCtx)
            reply.putString(EXTRA_REATTACH_SECRET, secret)
        }
        return reply
    }

    override fun query(
        uri: Uri,
        projection: Array<out String>?,
        selection: String?,
        selectionArgs: Array<out String>?,
        sortOrder: String?,
    ): Cursor? = null

    override fun getType(uri: Uri): String? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?): Int = 0
    override fun update(
        uri: Uri,
        values: ContentValues?,
        selection: String?,
        selectionArgs: Array<out String>?,
    ): Int = 0
}
