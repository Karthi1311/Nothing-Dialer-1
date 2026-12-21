package com.rkkvishva.nothing_dialer.adb

import android.content.Context
import android.net.LocalServerSocket
import android.os.Binder
import android.os.Build
import android.os.Bundle
import android.os.IBinder
import android.os.Looper
import android.os.Process
import android.util.Log
import androidx.annotation.Keep
import com.rkkvishva.nothing_dialer.shizuku.ShizukuCallRecorderService
import java.io.BufferedReader
import java.io.InputStreamReader
import java.nio.charset.StandardCharsets
import java.security.MessageDigest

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
    private const val SHELL_PKG = "com.android.shell"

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
        val callerCtx = service.resolveCaptureContext()

        val authority = "$targetPackage.adb_bridge"
        val extras = Bundle().apply {
            putBinder(LocalAdbBridgeProvider.EXTRA_BINDER, service.asBinder())
        }

        val reply = try {
            callProviderExternal(
                callerCtx = callerCtx,
                authority = authority,
                method = LocalAdbBridgeProvider.METHOD_REGISTER_BINDER,
                arg = token,
                extras = extras,
            )
        } catch (t: Throwable) {
            val root = (t as? java.lang.reflect.InvocationTargetException)?.targetException ?: t
            val msg = "Failed registering binder with $targetPackage: ${root.message}"
            Log.e(TAG, msg, root)
            System.err.println(msg)
            null
        }

        if (reply?.getBoolean("ok") != true) {
            val msg = "Registration rejected or failed for $targetPackage"
            Log.e(TAG, msg)
            System.err.println(msg)
            return
        }

        val socketName = reply.getString(LocalAdbBridgeProvider.EXTRA_SOCKET_NAME)
        val reattachSecret = reply.getString(LocalAdbBridgeProvider.EXTRA_REATTACH_SECRET)
        val appUid = reply.getInt(LocalAdbBridgeProvider.EXTRA_APP_UID, -1)
        if (!socketName.isNullOrBlank() && !reattachSecret.isNullOrBlank() && appUid > 0) {
            startReattachServer(
                callerCtx = callerCtx,
                authority = authority,
                service = service,
                socketName = socketName,
                reattachSecret = reattachSecret,
                appUid = appUid,
            )
        }

        Log.i(TAG, "Daemon active (uid=${Process.myUid()}) for $targetPackage")
        System.err.println("Daemon active uid=${Process.myUid()}")
        Looper.loop()
    }

    /**
     * Sleeps on an abstract Unix domain socket (0% idle CPU / no wakelock) so that if
     * Android kills or updates the Dialer app process while this `uid=2000` daemon is
     * still alive, the app can re-attach instantaneously with Wireless Debugging OFF.
     *
     * Security: verifies BOTH `peerCredentials.uid == appUid` AND constant-time secret
     * match before re-pushing the binder using the caller's fresh one-time nonce.
     */
    private fun startReattachServer(
        callerCtx: Context?,
        authority: String,
        service: ShizukuCallRecorderService,
        socketName: String,
        reattachSecret: String,
        appUid: Int,
    ) {
        val expectedBytes = reattachSecret.toByteArray(StandardCharsets.UTF_8)
        Thread({
            var server: LocalServerSocket? = null
            for (attempt in 0 until 6) {
                try {
                    server = LocalServerSocket(socketName)
                    break
                } catch (t: Throwable) {
                    if (attempt == 5) {
                        Log.w(TAG, "Could not bind re-attach socket: ${t.message}")
                        return@Thread
                    }
                    try {
                        Thread.sleep(250L)
                    } catch (_: InterruptedException) {
                        return@Thread
                    }
                }
            }
            val bound = server ?: return@Thread
            Log.i(TAG, "Re-attach socket listening for uid=$appUid")
            try {
                while (true) {
                    val client = bound.accept()
                    try {
                        client.soTimeout = 2_000
                        val peerUid = client.peerCredentials?.uid ?: -1
                        if (peerUid != appUid) {
                            Log.w(TAG, "Rejected re-attach socket peer uid=$peerUid")
                            try {
                                client.outputStream.write("ERR\n".toByteArray(StandardCharsets.UTF_8))
                                client.outputStream.flush()
                            } catch (_: Throwable) {}
                            continue
                        }
                        val line = BufferedReader(
                            InputStreamReader(client.inputStream, StandardCharsets.UTF_8),
                        ).readLine()?.trim().orEmpty()
                        val parts = line.split(' ', limit = 2)
                        val nonce = parts.getOrNull(0).orEmpty()
                        val providedSecret = parts.getOrNull(1).orEmpty()
                        val secretMatch = providedSecret.isNotEmpty() && MessageDigest.isEqual(
                            expectedBytes,
                            providedSecret.toByteArray(StandardCharsets.UTF_8),
                        )
                        if (nonce.length < 16 || !secretMatch) {
                            Log.w(TAG, "Rejected re-attach handshake (invalid secret/nonce)")
                            try {
                                client.outputStream.write("ERR\n".toByteArray(StandardCharsets.UTF_8))
                                client.outputStream.flush()
                            } catch (_: Throwable) {}
                            continue
                        }

                        val extras = Bundle().apply {
                            putBinder(LocalAdbBridgeProvider.EXTRA_BINDER, service.asBinder())
                        }
                        val reReply = callProviderExternal(
                            callerCtx = callerCtx,
                            authority = authority,
                            method = LocalAdbBridgeProvider.METHOD_REGISTER_BINDER,
                            arg = nonce,
                            extras = extras,
                        )
                        val ok = reReply?.getBoolean("ok") == true
                        client.outputStream.write(
                            (if (ok) "OK\n" else "ERR\n").toByteArray(StandardCharsets.UTF_8),
                        )
                        client.outputStream.flush()
                        if (ok) {
                            Log.i(TAG, "Re-attached live capture binder to app uid=$appUid")
                        }
                    } catch (t: Throwable) {
                        Log.w(TAG, "Re-attach client error: ${t.message}")
                    } finally {
                        try {
                            client.close()
                        } catch (_: Throwable) {}
                    }
                }
            } catch (t: Throwable) {
                Log.w(TAG, "Re-attach socket loop ended: ${t.message}")
            } finally {
                try {
                    bound.close()
                } catch (_: Throwable) {}
            }
        }, "nd-adb-reattach").apply {
            isDaemon = true
            start()
        }
    }

    /**
     * Standalone `app_process` binaries are not registered as `ProcessRecord` entries in
     * `ActivityManagerService`, so `ContentResolver.call()` fails with "Unable to find app for
     * caller". Using `IActivityManager.getContentProviderExternal` (same mechanism as AOSP
     * `/system/bin/content`) binds and calls [LocalAdbBridgeProvider] cleanly from `uid=2000`.
     */
    private fun callProviderExternal(
        callerCtx: Context?,
        authority: String,
        method: String,
        arg: String,
        extras: Bundle,
    ): Bundle? {
        val am = try {
            Class.forName("android.app.ActivityManager")
                .getMethod("getService")
                .invoke(null)
        } catch (_: Throwable) {
            Class.forName("android.app.ActivityManagerNative")
                .getMethod("getDefault")
                .invoke(null)
        } ?: error("ActivityManager service unavailable")

        val externalToken = Binder()
        val getExt4 = am.javaClass.methods.firstOrNull { m ->
            m.name == "getContentProviderExternal" &&
                m.parameterTypes.size == 4 &&
                m.parameterTypes[0] == String::class.java &&
                m.parameterTypes[1] == Int::class.javaPrimitiveType
        }
        val holder = if (getExt4 != null) {
            getExt4.invoke(am, authority, 0, externalToken, "*nd_adb_daemon*")
        } else {
            val getExt3 = am.javaClass.methods.first { m ->
                m.name == "getContentProviderExternal" && m.parameterTypes.size == 3
            }
            getExt3.invoke(am, authority, 0, externalToken)
        } ?: error("getContentProviderExternal returned null for $authority")

        try {
            val provider = holder.javaClass.getField("provider").get(holder)
                ?: error("ContentProviderHolder.provider is null for $authority")

            val iContentProviderClass = Class.forName("android.content.IContentProvider")
            val callMethods = iContentProviderClass.methods.filter { it.name == "call" }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val attrMethod = callMethods.firstOrNull { m ->
                    m.parameterTypes.size == 5 &&
                        m.parameterTypes[0].name == "android.content.AttributionSource"
                }
                if (attrMethod != null && callerCtx != null) {
                    return attrMethod.invoke(
                        provider,
                        callerCtx.attributionSource,
                        authority,
                        method,
                        arg,
                        extras,
                    ) as? Bundle
                }
            }

            val call6 = callMethods.firstOrNull { m ->
                m.parameterTypes.size == 6 &&
                    m.parameterTypes[0] == String::class.java &&
                    m.parameterTypes[5] == Bundle::class.java
            }
            if (call6 != null) {
                return call6.invoke(provider, SHELL_PKG, null, authority, method, arg, extras) as? Bundle
            }

            val call5 = callMethods.firstOrNull { m ->
                m.parameterTypes.size == 5 &&
                    m.parameterTypes[0] == String::class.java &&
                    m.parameterTypes[4] == Bundle::class.java
            }
            if (call5 != null) {
                return call5.invoke(provider, SHELL_PKG, authority, method, arg, extras) as? Bundle
            }

            val call4 = callMethods.firstOrNull { m ->
                m.parameterTypes.size == 4 &&
                    m.parameterTypes[0] == String::class.java &&
                    m.parameterTypes[3] == Bundle::class.java
            }
            if (call4 != null) {
                return call4.invoke(provider, SHELL_PKG, method, arg, extras) as? Bundle
            }

            error("No compatible IContentProvider.call overload found")
        } finally {
            try {
                am.javaClass.getMethod(
                    "removeContentProviderExternal",
                    String::class.java,
                    IBinder::class.java,
                ).invoke(am, authority, externalToken)
            } catch (_: Throwable) {}
        }
    }
}
