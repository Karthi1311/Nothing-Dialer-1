package com.rkkvishva.nothing_dialer.adb

import android.content.Context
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
import java.net.InetAddress
import java.net.ServerSocket
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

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

        val reattachServer = try {
            ServerSocket(0, 4, InetAddress.getByName("127.0.0.1"))
        } catch (t: Throwable) {
            Log.w(TAG, "Could not bind loopback re-attach socket: ${t.message}")
            null
        }

        val authority = "$targetPackage.adb_bridge"
        val extras = Bundle().apply {
            putBinder(LocalAdbBridgeProvider.EXTRA_BINDER, service.asBinder())
            if (reattachServer != null) {
                putInt(LocalAdbBridgeProvider.EXTRA_REATTACH_PORT, reattachServer.localPort)
            }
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
            try {
                reattachServer?.close()
            } catch (_: Throwable) {}
            val msg = "Registration rejected or failed for $targetPackage"
            Log.e(TAG, msg)
            System.err.println(msg)
            return
        }

        val reattachSecret = reply.getString(LocalAdbBridgeProvider.EXTRA_REATTACH_SECRET)
        if (reattachServer != null && !reattachSecret.isNullOrBlank()) {
            startReattachServer(
                callerCtx = callerCtx,
                authority = authority,
                service = service,
                server = reattachServer,
                reattachSecret = reattachSecret,
            )
        } else {
            try {
                reattachServer?.close()
            } catch (_: Throwable) {}
        }

        Log.i(TAG, "Daemon active (uid=${Process.myUid()}) for $targetPackage")
        System.err.println("Daemon active uid=${Process.myUid()}")
        Looper.loop()
    }

    /**
     * Sleeps on a loopback-only TCP socket (`127.0.0.1:<ephemeral>`, 0% idle CPU / no wakelock).
     * Unlike abstract Unix sockets (blocked by Android SELinux between `untrusted_app` and `shell`),
     * loopback TCP is allowed cleanly.
     *
     * Security: client proves possession of the 256-bit secret using HMAC-SHA256 over a fresh
     * nonce (the secret is never sent over TCP). Even after auth, the binder is NEVER sent over
     * TCP — the daemon pushes it over Android Binder to `LocalAdbBridgeProvider`, which enforces
     * `callingUid == SHELL_UID || 0` and the exact one-time nonce.
     */
    private fun startReattachServer(
        callerCtx: Context?,
        authority: String,
        service: ShizukuCallRecorderService,
        server: ServerSocket,
        reattachSecret: String,
    ) {
        val secretKey = SecretKeySpec(reattachSecret.toByteArray(StandardCharsets.UTF_8), "HmacSHA256")
        Thread({
            Log.i(TAG, "Re-attach loopback socket listening on 127.0.0.1:${server.localPort}")
            try {
                while (true) {
                    val client = server.accept()
                    try {
                        client.soTimeout = 2_000
                        val line = BufferedReader(
                            InputStreamReader(client.getInputStream(), StandardCharsets.UTF_8),
                        ).readLine()?.trim().orEmpty()
                        val parts = line.split(' ', limit = 2)
                        val nonce = parts.getOrNull(0).orEmpty()
                        val providedHmacHex = parts.getOrNull(1).orEmpty().lowercase()
                        val expectedHmacHex = hmacSha256Hex(secretKey, nonce)
                        val hmacOk = nonce.length >= 16 &&
                            providedHmacHex.length == expectedHmacHex.length &&
                            MessageDigest.isEqual(
                                expectedHmacHex.toByteArray(StandardCharsets.UTF_8),
                                providedHmacHex.toByteArray(StandardCharsets.UTF_8),
                            )
                        if (!hmacOk) {
                            Log.w(TAG, "Rejected re-attach handshake (invalid HMAC/nonce)")
                            try {
                                client.getOutputStream().write("ERR\n".toByteArray(StandardCharsets.UTF_8))
                                client.getOutputStream().flush()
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
                        client.getOutputStream().write(
                            (if (ok) "OK\n" else "ERR\n").toByteArray(StandardCharsets.UTF_8),
                        )
                        client.getOutputStream().flush()
                        if (ok) {
                            Log.i(TAG, "Re-attached live capture binder via loopback auth")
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
                    server.close()
                } catch (_: Throwable) {}
            }
        }, "nd-adb-reattach").apply {
            isDaemon = true
            start()
        }
    }

    private fun hmacSha256Hex(key: SecretKeySpec, data: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(key)
        return mac.doFinal(data.toByteArray(StandardCharsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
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
