package com.rkkvishva.nothing_dialer.adb

import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.os.Looper
import android.os.Process
import android.util.Log
import androidx.annotation.Keep
import com.rkkvishva.nothing_dialer.shizuku.ShizukuCallRecorderService

/**
 * Entry point launched under `uid=2000` (`com.android.shell`) via `/system/bin/app_process`
 * from our built-in Wireless Debugging starter.
 *
 * Wraps [ShizukuCallRecorderService] (`ICallAudioCaptureService.Stub`) and hands its binder
 * back to [LocalAdbBridgeProvider], then blocks on `Looper.loop()` so the service remains active
 * even after Wireless Debugging is toggled off (until device reboot or `destroy()`).
 */
@Keep
object AdbRecorderDaemon {
    private const val TAG = "AdbRecorderDaemon"

    @JvmStatic
    @Keep
    fun main(args: Array<String>) {
        if (args.size < 2) {
            Log.e(TAG, "Expected <packageName> <sessionToken>")
            return
        }
        val targetPackage = args[0]
        val token = args[1]

        @Suppress("DEPRECATION")
        if (Looper.getMainLooper() == null) {
            Looper.prepareMainLooper()
        }

        val service = ShizukuCallRecorderService()
        val sysCtx = obtainSystemContext()
        if (sysCtx == null) {
            val msg = "Unable to obtain system Context in uid=${Process.myUid()}"
            Log.e(TAG, msg)
            System.err.println(msg)
            return
        }

        val authorityUri = Uri.parse("content://$targetPackage.adb_bridge")
        val extras = Bundle().apply {
            putBinder(LocalAdbBridgeProvider.EXTRA_BINDER, service.asBinder())
        }

        val reply = try {
            sysCtx.contentResolver.call(
                authorityUri,
                LocalAdbBridgeProvider.METHOD_REGISTER_BINDER,
                token,
                extras,
            )
        } catch (t: Throwable) {
            val msg = "Failed registering binder with $targetPackage: ${t.message}"
            Log.e(TAG, msg, t)
            System.err.println(msg)
            null
        }

        if (reply?.getBoolean("ok") != true) {
            val msg = "Registration rejected or failed for $targetPackage"
            Log.e(TAG, msg)
            System.err.println(msg)
            return
        }

        Log.i(TAG, "Daemon active (uid=${Process.myUid()}) for $targetPackage")
        System.err.println("Daemon active uid=${Process.myUid()}")
        Looper.loop()
    }

    private fun obtainSystemContext(): Context? {
        return try {
            val atClass = Class.forName("android.app.ActivityThread")
            val currentAt = atClass.getDeclaredMethod("currentActivityThread").apply { isAccessible = true }
            var at = currentAt.invoke(null)
            if (at == null) {
                val sysMain = atClass.getDeclaredMethod("systemMain").apply { isAccessible = true }
                at = sysMain.invoke(null)
            }
            val getSysCtx = atClass.getDeclaredMethod("getSystemContext").apply { isAccessible = true }
            getSysCtx.invoke(at) as? Context
        } catch (t: Throwable) {
            Log.e(TAG, "obtainSystemContext failed: ${t.message}")
            null
        }
    }
}
