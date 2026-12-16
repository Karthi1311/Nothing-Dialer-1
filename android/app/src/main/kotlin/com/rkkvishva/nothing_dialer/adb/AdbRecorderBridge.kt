package com.rkkvishva.nothing_dialer.adb

import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import com.rkkvishva.nothing_dialer.R
import com.rkkvishva.nothing_dialer.shizuku.ICallAudioCaptureService
import io.github.muntashirakon.adb.AdbPairingRequiredException
import io.github.muntashirakon.adb.android.AdbMdns
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.InetAddress
import java.security.SecureRandom
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Manages built-in Android 11+ Wireless Debugging (`adb pair` + `adb connect`) and launches
 * [AdbRecorderDaemon] as `uid=2000` (`com.android.shell`) so users can capture two-way
 * `VOICE_CALL` audio without installing an external Shizuku manager app.
 */
object AdbRecorderBridge {
    private const val TAG = "AdbRecorderBridge"
    private const val PREFS_NAME = "nothing_dialer_adb_prefs"
    private const val PREF_ADB_PAIRED = "adb_recorder_paired_once"
    private const val LOOPBACK = "127.0.0.1"

    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "AdbRecorderBridge").apply { isDaemon = true }
    }
    private val random = SecureRandom()

    private var pairingMdns: AdbMdns? = null
    private var connectMdns: AdbMdns? = null

    @Volatile
    var discoveredPairingPort: Int? = null
        private set

    @Volatile
    var discoveredConnectPort: Int? = null
        private set

    private val autoReconnectInFlight = AtomicBoolean(false)

    @Volatile
    private var lastAutoReconnectAttemptElapsedMs: Long = 0L

    private const val AUTO_RECONNECT_COOLDOWN_MS = 15_000L

    fun isSupported(): Boolean = Build.VERSION.SDK_INT >= Build.VERSION_CODES.R

    fun isReady(): Boolean = LocalAdbBridgeProvider.getService() != null

    fun getService(): ICallAudioCaptureService? = LocalAdbBridgeProvider.getService()

    private fun setPairedOnce(context: Context, paired: Boolean) {
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(PREF_ADB_PAIRED, paired)
            .apply()
    }

    fun isPairedPreviously(context: Context): Boolean =
        context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getBoolean(PREF_ADB_PAIRED, false)

    fun startMdnsDiscovery(context: Context) {
        if (!isSupported()) return
        val appCtx = context.applicationContext
        if (pairingMdns == null) {
            try {
                pairingMdns = AdbMdns(
                    appCtx,
                    AdbMdns.SERVICE_TYPE_TLS_PAIRING,
                ) { _: InetAddress?, port: Int ->
                    if (port > 0) {
                        val changed = discoveredPairingPort != port
                        discoveredPairingPort = port
                        if (changed) {
                            mainHandler.post { AdbPairingNotifier.refreshIfActive(appCtx) }
                        }
                    }
                }.also { it.start() }
            } catch (t: Throwable) {
                Log.w(TAG, "Pairing mDNS start failed: ${t.message}")
            }
        }
        if (connectMdns == null) {
            try {
                connectMdns = AdbMdns(
                    appCtx,
                    AdbMdns.SERVICE_TYPE_TLS_CONNECT,
                ) { _: InetAddress?, port: Int ->
                    if (port > 0) {
                        discoveredConnectPort = port
                    }
                }.also { it.start() }
            } catch (t: Throwable) {
                Log.w(TAG, "Connect mDNS start failed: ${t.message}")
            }
        }
    }

    fun stopMdnsDiscovery() {
        try {
            pairingMdns?.stop()
        } catch (_: Throwable) {}
        pairingMdns = null
        try {
            connectMdns?.stop()
        } catch (_: Throwable) {}
        connectMdns = null
    }

    fun getStatusMap(context: Context): Map<String, Any?> {
        val ready = isReady()
        return mapOf(
            "adbSupported" to isSupported(),
            "adbReady" to ready,
            "adbPairedBefore" to isPairedPreviously(context),
            "adbPairingPort" to discoveredPairingPort,
            "adbConnectPort" to discoveredConnectPort,
        )
    }

    fun wirelessDebuggingIntent(context: Context): Intent {
        val candidates = listOf(
            Intent("android.settings.WIRELESS_DEBUGGING_SETTINGS"),
            Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS),
            Intent(Settings.ACTION_SETTINGS),
        )
        val pm = context.packageManager
        for (intent in candidates) {
            intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            try {
                if (pm.resolveActivity(intent, 0) != null) {
                    return intent
                }
            } catch (_: Exception) {}
        }
        return Intent(Settings.ACTION_SETTINGS).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
    }

    fun openWirelessDebuggingSettings(context: Context): Boolean {
        val candidates = listOf(
            Intent("android.settings.WIRELESS_DEBUGGING_SETTINGS"),
            Intent(Settings.ACTION_APPLICATION_DEVELOPMENT_SETTINGS),
            Intent(Settings.ACTION_SETTINGS),
        )
        for (intent in candidates) {
            try {
                intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                context.startActivity(intent)
                return true
            } catch (_: Exception) {}
        }
        return false
    }

    fun pairAndStart(
        context: Context,
        pairingPort: Int,
        pairingCode: String,
        connectPortOverride: Int? = null,
        callback: (Boolean, String?) -> Unit,
    ) {
        if (!isSupported()) {
            postResult(callback, false, context.getString(R.string.adb_recorder_android11_required))
            return
        }
        val cleanCode = pairingCode.filter { it.isDigit() }
        if (pairingPort !in 1..65535 || cleanCode.length < 4) {
            postResult(callback, false, context.getString(R.string.adb_recorder_invalid_pairing_input))
            return
        }

        val appCtx = context.applicationContext
        executor.execute {
            try {
                val mgr = AdbConnectionManagerImpl.getInstance(appCtx)
                val paired = mgr.pair(LOOPBACK, pairingPort, cleanCode)
                if (!paired) {
                    postResult(callback, false, appCtx.getString(R.string.adb_recorder_pair_failed))
                    return@execute
                }
                setPairedOnce(appCtx, true)
                Log.i(TAG, "ADB pairing succeeded on port $pairingPort")

                val startErr = connectAndLaunchDaemon(appCtx, mgr, connectPortOverride)
                if (startErr == null) {
                    postResult(callback, true, null)
                } else {
                    postResult(callback, false, startErr)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "pairAndStart failed", t)
                postResult(callback, false, t.message ?: appCtx.getString(R.string.adb_recorder_pair_failed))
            }
        }
    }

    fun startDaemon(
        context: Context,
        connectPortOverride: Int? = null,
        callback: (Boolean, String?) -> Unit,
    ) {
        if (!isSupported()) {
            postResult(callback, false, context.getString(R.string.adb_recorder_android11_required))
            return
        }
        if (isReady()) {
            postResult(callback, true, null)
            return
        }
        val appCtx = context.applicationContext
        executor.execute {
            try {
                val mgr = AdbConnectionManagerImpl.getInstance(appCtx)
                val startErr = connectAndLaunchDaemon(appCtx, mgr, connectPortOverride)
                if (startErr == null) {
                    postResult(callback, true, null)
                } else {
                    postResult(callback, false, startErr)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "startDaemon failed", t)
                postResult(callback, false, t.message ?: appCtx.getString(R.string.adb_recorder_connect_failed))
            }
        }
    }

    fun stopDaemon(callback: (() -> Unit)? = null) {
        executor.execute {
            LocalAdbBridgeProvider.stopDaemon()
            if (callback != null) {
                mainHandler.post { callback() }
            }
        }
    }

    /**
     * Silently re-launches [AdbRecorderDaemon] after an app process restart if
     * the device was previously paired and Wireless Debugging is currently reachable.
     */
    fun autoReconnectIfPaired(context: Context) {
        if (!isSupported() || isReady()) return
        val appCtx = context.applicationContext
        if (!isPairedPreviously(appCtx)) return
        val now = SystemClock.elapsedRealtime()
        if (now - lastAutoReconnectAttemptElapsedMs < AUTO_RECONNECT_COOLDOWN_MS) return
        if (!autoReconnectInFlight.compareAndSet(false, true)) return
        lastAutoReconnectAttemptElapsedMs = now

        executor.execute {
            try {
                if (!isReady()) {
                    val mgr = AdbConnectionManagerImpl.getInstance(appCtx)
                    val err = connectAndLaunchDaemon(appCtx, mgr, null)
                    if (err != null) {
                        Log.d(TAG, "Auto-reconnect skipped/unavailable: $err")
                    } else {
                        Log.i(TAG, "Auto-reconnected UID-2000 ADB capture daemon")
                    }
                }
            } catch (t: Throwable) {
                Log.d(TAG, "Auto-reconnect failed: ${t.message}")
            } finally {
                autoReconnectInFlight.set(false)
            }
        }
    }

    private fun connectAndLaunchDaemon(
        appCtx: Context,
        mgr: AdbConnectionManagerImpl,
        connectPortOverride: Int?,
    ): String? {
        if (isReady()) return null

        val targetPort = connectPortOverride?.takeIf { it in 1..65535 }
            ?: discoveredConnectPort?.takeIf { it in 1..65535 }

        val connected = try {
            if (targetPort != null) {
                mgr.connect(LOOPBACK, targetPort)
            } else {
                mgr.connectTls(appCtx, 5_000L)
            }
        } catch (e: AdbPairingRequiredException) {
            setPairedOnce(appCtx, false)
            return appCtx.getString(R.string.adb_recorder_pairing_required)
        } catch (t: Throwable) {
            Log.w(TAG, "ADB connect failed: ${t.message}", t)
            false
        }

        if (!connected || !mgr.isConnected) {
            return appCtx.getString(R.string.adb_recorder_connect_failed)
        }

        val tokenBytes = ByteArray(16)
        random.nextBytes(tokenBytes)
        val token = tokenBytes.joinToString("") { "%02x".format(it) }
        val latch = LocalAdbBridgeProvider.prepareRegistration(token)

        val apkPath = appCtx.applicationInfo.sourceDir
        val pkgName = appCtx.packageName
        val daemonClass = AdbRecorderDaemon::class.java.name
        val logPath = "/data/local/tmp/nd_adb_daemon.log"
        val shellCmd = "pkill -f '[c]om\\.rkkvishva\\.nothing_dialer\\.adb\\.AdbRecorderDaemon' >/dev/null 2>&1 || true\n" +
            "rm -f $logPath\n" +
            "CLASSPATH=${shellQuote(apkPath)} nohup setsid /system/bin/app_process / $daemonClass ${shellQuote(pkgName)} ${shellQuote(token)} </dev/null >$logPath 2>&1 &\n" +
            "echo __ND_DAEMON_SPAWNED__\n" +
            "exit\n"

        var svc: ICallAudioCaptureService? = null
        try {
            mgr.openStream("shell:").use { stream ->
                val out = stream.openOutputStream()
                out.write(shellCmd.toByteArray(Charsets.UTF_8))
                out.flush()
                try {
                    BufferedReader(InputStreamReader(stream.openInputStream())).use { reader ->
                        val start = System.currentTimeMillis()
                        while (System.currentTimeMillis() - start < 3000L) {
                            val line = reader.readLine() ?: break
                            if (line.contains("__ND_DAEMON_SPAWNED__")) break
                        }
                    }
                } catch (_: Exception) {}
            }

            // Wait while ADB connection stays alive so adbd doesn't SIGHUP the
            // newly-forked app_process before setsid() and binder registration finish.
            svc = LocalAdbBridgeProvider.waitForService(latch, 8_000L)
            if (svc == null) {
                val daemonLog = readRemoteLogSnippet(mgr, logPath)
                if (!daemonLog.isNullOrBlank()) {
                    Log.w(TAG, "AdbRecorderDaemon bind timed out; remote log: $daemonLog")
                }
            }
        } catch (t: Throwable) {
            LocalAdbBridgeProvider.clearPendingToken(token)
            return t.message ?: appCtx.getString(R.string.adb_recorder_connect_failed)
        } finally {
            LocalAdbBridgeProvider.clearPendingToken(token)
            try {
                mgr.disconnect()
            } catch (_: Exception) {}
        }

        if (svc == null) {
            return appCtx.getString(R.string.adb_recorder_daemon_bind_timeout)
        }
        setPairedOnce(appCtx, true)
        return null
    }

    private fun readRemoteLogSnippet(mgr: AdbConnectionManagerImpl, logPath: String): String? {
        return try {
            mgr.openStream("shell:cat $logPath 2>/dev/null || true").use { stream ->
                BufferedReader(InputStreamReader(stream.openInputStream())).use { reader ->
                    reader.readText().trim().take(400)
                }
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun shellQuote(value: String): String = "'" + value.replace("'", "'\\''") + "'"

    private fun postResult(
        callback: (Boolean, String?) -> Unit,
        ok: Boolean,
        error: String?,
    ) {
        mainHandler.post { callback(ok, error) }
    }
}
