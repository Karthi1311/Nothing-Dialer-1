package com.rkkvishva.nothing_dialer.adb

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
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
import java.net.InetSocketAddress
import java.net.NetworkInterface
import java.net.Socket
import java.nio.charset.StandardCharsets
import java.security.SecureRandom
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import javax.crypto.Mac
import javax.crypto.spec.SecretKeySpec

/**
 * Manages built-in Android 11+ Wireless Debugging (`adb pair` + `adb connect`) and launches
 * [AdbRecorderDaemon] as `uid=2000` (`com.android.shell`) so users can capture two-way
 * `VOICE_CALL` audio without installing an external Shizuku manager app.
 *
 * Includes:
 * - Instant zero-drain binder re-attach via authenticated abstract [LocalSocket] when the
 *   app process restarts or updates while the daemon is still alive (even with Wireless
 *   Debugging turned OFF).
 * - Stale mDNS port clearing, resolved-host dialing with loopback fallback, and a 2.5 min
 *   mDNS idle timeout to protect battery.
 * - Two-stage pairing (`pair` -> retry/backoff `connect`) so pairing isn't lost if `adbd`
 *   takes a moment to advertise the TLS connect port.
 * - Pre-flight Wi-Fi / Wireless Debugging checks and captured daemon log snippets for clear errors.
 */
object AdbRecorderBridge {
    private const val TAG = "AdbRecorderBridge"
    private const val PREFS_NAME = "nothing_dialer_adb_prefs"
    private const val PREF_ADB_PAIRED = "adb_recorder_paired_once"
    private const val PREF_REATTACH_SECRET = "adb_reattach_secret"
    private const val PREF_REATTACH_PORT = "adb_reattach_port"
    private const val LOOPBACK = "127.0.0.1"
    private const val MDNS_IDLE_TIMEOUT_MS = 150_000L
    private const val AUTO_RECONNECT_COOLDOWN_MS = 15_000L
    private const val REATTACH_COOLDOWN_MS = 2_000L
    private const val LOG_PATH = "/data/local/tmp/nd_adb_daemon.log"

    private val mainHandler = Handler(Looper.getMainLooper())
    private val executor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "AdbRecorderBridge").apply { isDaemon = true }
    }
    private val random = SecureRandom()

    private var pairingMdns: AdbMdns? = null
    private var connectMdns: AdbMdns? = null
    private var mdnsAppContext: Context? = null

    private val mdnsIdleRunnable = Runnable {
        Log.d(TAG, "Stopping idle mDNS discovery after timeout")
        val ctx = mdnsAppContext
        if (ctx != null && AdbPairingNotifier.isSessionActive) {
            AdbPairingNotifier.cancel(ctx)
        } else {
            stopMdnsDiscovery(force = true)
        }
    }

    @Volatile
    var discoveredPairingPort: Int? = null
        private set

    @Volatile
    var discoveredPairingHost: String? = null
        private set

    @Volatile
    var discoveredConnectPort: Int? = null
        private set

    @Volatile
    var discoveredConnectHost: String? = null
        private set

    @Volatile
    var statusStage: String = "idle"
        private set

    @Volatile
    var lastError: String? = null
        private set

    @Volatile
    var lastDaemonLog: String? = null
        private set

    private val autoReconnectInFlight = AtomicBoolean(false)

    @Volatile
    private var lastAutoReconnectAttemptElapsedMs: Long = 0L

    @Volatile
    private var lastReattachAttemptElapsedMs: Long = 0L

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

    @Synchronized
    fun getOrCreateReattachSecret(context: Context): String {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        var secret = prefs.getString(PREF_REATTACH_SECRET, null)
        if (secret.isNullOrBlank() || secret.length < 32) {
            val bytes = ByteArray(32)
            random.nextBytes(bytes)
            secret = bytes.joinToString("") { "%02x".format(it) }
            prefs.edit().putString(PREF_REATTACH_SECRET, secret).apply()
        }
        return secret
    }

    fun saveReattachPort(context: Context, port: Int) {
        if (port !in 1..65535) return
        context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putInt(PREF_REATTACH_PORT, port)
            .apply()
    }

    private fun getReattachPort(context: Context): Int {
        return context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .getInt(PREF_REATTACH_PORT, -1)
    }

    private fun hasReattachCredentials(context: Context): Boolean {
        val prefs = context.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        return !prefs.getString(PREF_REATTACH_SECRET, null).isNullOrBlank() &&
            prefs.getInt(PREF_REATTACH_PORT, -1) in 1..65535
    }

    private fun hmacSha256Hex(secret: String, data: String): String {
        val mac = Mac.getInstance("HmacSHA256")
        mac.init(SecretKeySpec(secret.toByteArray(StandardCharsets.UTF_8), "HmacSHA256"))
        return mac.doFinal(data.toByteArray(StandardCharsets.UTF_8))
            .joinToString("") { "%02x".format(it) }
    }

    @Suppress("DEPRECATION")
    fun isWifiConnected(context: Context): Boolean {
        return try {
            val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
                ?: return true
            val activeCaps = cm.activeNetwork?.let { cm.getNetworkCapabilities(it) }
            if (activeCaps?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true) {
                return true
            }
            // Check all networks so Wi-Fi without internet / hotspot still counts
            // when mobile data holds activeNetwork.
            for (network in cm.allNetworks) {
                val caps = cm.getNetworkCapabilities(network) ?: continue
                if (caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI)) {
                    return true
                }
            }
            false
        } catch (_: Throwable) {
            true
        }
    }

    /**
     * Matches Shizuku's `AdbMdns` check: accepts loopback or any address belonging
     * to a local network interface so mDNS never dials another LAN device.
     */
    private fun isLocalHostAddress(addr: InetAddress?): Boolean {
        if (addr == null) return false
        if (addr.isLoopbackAddress) return true
        return try {
            val interfaces = NetworkInterface.getNetworkInterfaces() ?: return false
            for (iface in interfaces) {
                val addrs = iface.inetAddresses
                while (addrs.hasMoreElements()) {
                    if (addrs.nextElement().address.contentEquals(addr.address)) {
                        return true
                    }
                }
            }
            false
        } catch (_: Throwable) {
            false
        }
    }

    private fun isTcpPortOpen(host: String, port: Int, timeoutMs: Int = 500): Boolean {
        return try {
            Socket().use { socket ->
                socket.connect(InetSocketAddress(host, port), timeoutMs)
                true
            }
        } catch (_: Throwable) {
            false
        }
    }

    fun isWirelessDebuggingEnabled(context: Context): Boolean? {
        return try {
            when (Settings.Global.getInt(context.contentResolver, "adb_wifi_enabled", -1)) {
                1 -> true
                0 -> false
                else -> null
            }
        } catch (_: Throwable) {
            null
        }
    }

    private fun normalizeDiscoveredHost(addr: InetAddress?): String? {
        val raw = addr?.hostAddress?.trim().orEmpty()
        if (raw.isEmpty() || raw == "0.0.0.0" || raw == "::" || raw == "0:0:0:0:0:0:0:0") {
            return null
        }
        return raw
    }

    fun startMdnsDiscovery(context: Context) {
        if (!isSupported()) return
        val appCtx = context.applicationContext
        mdnsAppContext = appCtx
        scheduleMdnsIdleTimeout()

        if (pairingMdns == null) {
            try {
                pairingMdns = AdbMdns(
                    appCtx,
                    AdbMdns.SERVICE_TYPE_TLS_PAIRING,
                ) { addr: InetAddress?, port: Int ->
                    if (port > 0 && (addr == null || isLocalHostAddress(addr))) {
                        val host = normalizeDiscoveredHost(addr)
                        val changed = discoveredPairingPort != port || discoveredPairingHost != host
                        discoveredPairingPort = port
                        discoveredPairingHost = host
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
                ) { addr: InetAddress?, port: Int ->
                    if (port > 0 && (addr == null || isLocalHostAddress(addr))) {
                        discoveredConnectPort = port
                        discoveredConnectHost = normalizeDiscoveredHost(addr)
                    }
                }.also { it.start() }
            } catch (t: Throwable) {
                Log.w(TAG, "Connect mDNS start failed: ${t.message}")
            }
        }
    }

    private fun restartConnectMdns(appCtx: Context) {
        discoveredConnectPort = null
        discoveredConnectHost = null
        try {
            connectMdns?.stop()
        } catch (_: Throwable) {}
        connectMdns = null
        if (!isSupported()) return
        mdnsAppContext = appCtx
        scheduleMdnsIdleTimeout()
        try {
            connectMdns = AdbMdns(
                appCtx,
                AdbMdns.SERVICE_TYPE_TLS_CONNECT,
            ) { addr: InetAddress?, port: Int ->
                if (port > 0 && (addr == null || isLocalHostAddress(addr))) {
                    discoveredConnectPort = port
                    discoveredConnectHost = normalizeDiscoveredHost(addr)
                }
            }.also { it.start() }
        } catch (t: Throwable) {
            Log.w(TAG, "Connect mDNS restart failed: ${t.message}")
        }
    }

    private fun scheduleMdnsIdleTimeout() {
        mainHandler.removeCallbacks(mdnsIdleRunnable)
        mainHandler.postDelayed(mdnsIdleRunnable, MDNS_IDLE_TIMEOUT_MS)
    }

    fun stopMdnsDiscovery(force: Boolean = false) {
        if (!force && AdbPairingNotifier.isSessionActive) {
            return
        }
        mainHandler.removeCallbacks(mdnsIdleRunnable)
        try {
            pairingMdns?.stop()
        } catch (_: Throwable) {}
        pairingMdns = null
        try {
            connectMdns?.stop()
        } catch (_: Throwable) {}
        connectMdns = null
        discoveredPairingPort = null
        discoveredPairingHost = null
        discoveredConnectPort = null
        discoveredConnectHost = null
    }

    fun getStatusMap(context: Context): Map<String, Any?> {
        val ready = isReady()
        if (ready && statusStage != "active") {
            statusStage = "active"
            lastError = null
        }
        return mapOf(
            "adbSupported" to isSupported(),
            "adbReady" to ready,
            "adbPairedBefore" to isPairedPreviously(context),
            "adbPairingPort" to discoveredPairingPort,
            "adbConnectPort" to discoveredConnectPort,
            "adbWifiConnected" to isWifiConnected(context),
            "adbWirelessEnabled" to isWirelessDebuggingEnabled(context),
            "adbStatusStage" to (if (ready) "active" else statusStage),
            "adbLastError" to lastError,
            "adbLastDaemonLog" to lastDaemonLog,
        )
    }

    fun buildDiagnosticsText(context: Context): String {
        return buildString {
            appendLine("Android SDK: ${Build.VERSION.SDK_INT} (${Build.MODEL})")
            appendLine("Stage: $statusStage")
            appendLine("Ready: ${isReady()}")
            appendLine("Paired before: ${isPairedPreviously(context)}")
            appendLine("Wi-Fi connected: ${isWifiConnected(context)}")
            appendLine("adb_wifi_enabled: ${isWirelessDebuggingEnabled(context) ?: "unknown"}")
            appendLine("Pairing port: ${discoveredPairingPort ?: "none"} (${discoveredPairingHost ?: "-"})")
            appendLine("Connect port: ${discoveredConnectPort ?: "none"} (${discoveredConnectHost ?: "-"})")
            lastError?.takeIf { it.isNotBlank() }?.let { appendLine("Last error: $it") }
            lastDaemonLog?.takeIf { it.isNotBlank() }?.let { appendLine("Daemon log:\n$it") }
        }.trim()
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

    private fun tryReattachExistingDaemon(appCtx: Context): Boolean {
        if (isReady()) return true
        val port = getReattachPort(appCtx)
        if (port !in 1..65535) return false
        val secret = getOrCreateReattachSecret(appCtx)
        val nonceBytes = ByteArray(16)
        random.nextBytes(nonceBytes)
        val nonce = nonceBytes.joinToString("") { "%02x".format(it) }
        val hmacHex = hmacSha256Hex(secret, nonce)
        val latch = LocalAdbBridgeProvider.prepareRegistration(nonce)
        return try {
            Socket().use { socket ->
                socket.connect(InetSocketAddress(LOOPBACK, port), 500)
                socket.soTimeout = 1_500
                socket.getOutputStream().write("$nonce $hmacHex\n".toByteArray(StandardCharsets.UTF_8))
                socket.getOutputStream().flush()
                val resp = BufferedReader(
                    InputStreamReader(socket.getInputStream(), StandardCharsets.UTF_8),
                ).readLine()?.trim()
                if (resp != "OK") {
                    Log.d(TAG, "Re-attach rejected by daemon on port $port: $resp")
                    return false
                }
            }
            val svc = LocalAdbBridgeProvider.waitForService(latch, 2_000L)
            if (svc != null) {
                statusStage = "active"
                lastError = null
                Log.i(TAG, "Re-attached to running UID-2000 daemon via loopback port $port")
                true
            } else {
                false
            }
        } catch (t: Throwable) {
            Log.d(TAG, "Re-attach unavailable on port $port: ${t.message}")
            false
        } finally {
            LocalAdbBridgeProvider.clearPendingToken(nonce)
        }
    }

    fun pairAndStart(
        context: Context,
        pairingPort: Int,
        pairingCode: String,
        connectPortOverride: Int? = null,
        onPairedWaitingConnect: (() -> Unit)? = null,
        callback: (Boolean, String?) -> Unit,
    ) {
        if (!isSupported()) {
            val msg = context.getString(R.string.adb_recorder_android11_required)
            lastError = msg
            postResult(callback, false, msg)
            return
        }
        val cleanCode = pairingCode.filter { it.isDigit() }
        if (pairingPort !in 1..65535 || cleanCode.length < 4) {
            val msg = context.getString(R.string.adb_recorder_invalid_pairing_input)
            lastError = msg
            postResult(callback, false, msg)
            return
        }

        val appCtx = context.applicationContext
        executor.execute {
            statusStage = "pairing"
            lastError = null
            lastDaemonLog = null
            try {
                if (tryReattachExistingDaemon(appCtx)) {
                    postResult(callback, true, null)
                    return@execute
                }
                // Match Shizuku: do not block pairing solely on cm.activeNetwork Wi-Fi state;
                // attempt local/discovered hosts directly and only report Wi-Fi off if pairing fails.
                val mgr = AdbConnectionManagerImpl.getInstance(appCtx)
                val usedCachedPort = discoveredPairingPort == pairingPort
                val pairHosts = buildCandidateHosts(
                    if (usedCachedPort) discoveredPairingHost else null,
                )
                var paired = false
                var lastPairError: Throwable? = null
                for (host in pairHosts) {
                    try {
                        if (mgr.pair(host, pairingPort, cleanCode)) {
                            paired = true
                            break
                        }
                    } catch (t: Throwable) {
                        lastPairError = t
                        Log.w(TAG, "Pair attempt failed on $host:$pairingPort: ${t.message}")
                    }
                }
                if (!paired) {
                    if (usedCachedPort) {
                        discoveredPairingPort = null
                        discoveredPairingHost = null
                    }
                    val msg = lastPairError?.message?.takeIf { it.isNotBlank() }
                        ?: appCtx.getString(R.string.adb_recorder_pair_failed)
                    statusStage = "pair_failed"
                    lastError = msg
                    postResult(callback, false, msg)
                    return@execute
                }

                setPairedOnce(appCtx, true)
                statusStage = "paired_connecting"
                Log.i(TAG, "ADB pairing succeeded on port $pairingPort")
                if (onPairedWaitingConnect != null) {
                    mainHandler.post { onPairedWaitingConnect() }
                }

                val startErr = connectAndLaunchDaemon(
                    appCtx = appCtx,
                    mgr = mgr,
                    connectPortOverride = connectPortOverride,
                    justPaired = true,
                )
                if (startErr == null) {
                    statusStage = "active"
                    lastError = null
                    postResult(callback, true, null)
                } else {
                    lastError = startErr
                    postResult(callback, false, startErr)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "pairAndStart failed", t)
                val msg = t.message ?: appCtx.getString(R.string.adb_recorder_pair_failed)
                statusStage = "error"
                lastError = msg
                postResult(callback, false, msg)
            }
        }
    }

    fun startDaemon(
        context: Context,
        connectPortOverride: Int? = null,
        callback: (Boolean, String?) -> Unit,
    ) {
        if (!isSupported()) {
            val msg = context.getString(R.string.adb_recorder_android11_required)
            lastError = msg
            postResult(callback, false, msg)
            return
        }
        if (isReady()) {
            statusStage = "active"
            lastError = null
            postResult(callback, true, null)
            return
        }
        val appCtx = context.applicationContext
        executor.execute {
            statusStage = "reattaching"
            lastError = null
            lastDaemonLog = null
            try {
                if (tryReattachExistingDaemon(appCtx)) {
                    postResult(callback, true, null)
                    return@execute
                }
                val mgr = AdbConnectionManagerImpl.getInstance(appCtx)
                val startErr = connectAndLaunchDaemon(
                    appCtx = appCtx,
                    mgr = mgr,
                    connectPortOverride = connectPortOverride,
                    justPaired = false,
                )
                if (startErr == null) {
                    statusStage = "active"
                    lastError = null
                    postResult(callback, true, null)
                } else {
                    lastError = startErr
                    postResult(callback, false, startErr)
                }
            } catch (t: Throwable) {
                Log.w(TAG, "startDaemon failed", t)
                val msg = t.message ?: appCtx.getString(R.string.adb_recorder_connect_failed)
                statusStage = "error"
                lastError = msg
                postResult(callback, false, msg)
            }
        }
    }

    fun stopDaemon(callback: (() -> Unit)? = null) {
        executor.execute {
            LocalAdbBridgeProvider.stopDaemon()
            statusStage = "idle"
            if (callback != null) {
                mainHandler.post { callback() }
            }
        }
    }

    /**
     * Re-attaches instantly to an already-running [AdbRecorderDaemon] via abstract Unix socket
     * (even with Wireless Debugging OFF), and falls back to Wireless Debugging auto-connect
     * only when previously paired, Wi-Fi is connected, and Wireless Debugging is not known OFF.
     */
    fun autoReconnectIfPaired(context: Context) {
        if (!isSupported() || isReady()) return
        val appCtx = context.applicationContext
        val canReattach = hasReattachCredentials(appCtx)
        val paired = isPairedPreviously(appCtx)
        if (!canReattach && !paired) return

        val now = SystemClock.elapsedRealtime()
        val allowReattach = canReattach && (now - lastReattachAttemptElapsedMs >= REATTACH_COOLDOWN_MS)
        val allowTcpConnect = paired &&
            (now - lastAutoReconnectAttemptElapsedMs >= AUTO_RECONNECT_COOLDOWN_MS) &&
            isWirelessDebuggingEnabled(appCtx) == true
        if (!allowReattach && !allowTcpConnect) return
        if (!autoReconnectInFlight.compareAndSet(false, true)) return

        if (allowReattach) lastReattachAttemptElapsedMs = now
        executor.execute {
            try {
                if (isReady()) return@execute
                if (allowReattach && tryReattachExistingDaemon(appCtx)) {
                    return@execute
                }
                if (allowTcpConnect) {
                    lastAutoReconnectAttemptElapsedMs = SystemClock.elapsedRealtime()
                    val mgr = AdbConnectionManagerImpl.getInstance(appCtx)
                    val err = connectAndLaunchDaemon(
                        appCtx = appCtx,
                        mgr = mgr,
                        connectPortOverride = null,
                        justPaired = false,
                    )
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

    private fun buildCandidateHosts(discoveredHost: String?): List<String> =
        // Prefer loopback first (matches Shizuku's AdbClient("127.0.0.1", port)),
        // then fall back to the mDNS-resolved local interface address.
        listOfNotNull(LOOPBACK, discoveredHost?.takeIf { it.isNotBlank() }).distinct()

    private fun connectAndLaunchDaemon(
        appCtx: Context,
        mgr: AdbConnectionManagerImpl,
        connectPortOverride: Int?,
        justPaired: Boolean,
    ): String? {
        if (isReady()) return null

        val wirelessEnabled = isWirelessDebuggingEnabled(appCtx)
        val hasExplicitOrCachedPort =
            connectPortOverride?.takeIf { it in 1..65535 } != null ||
                discoveredConnectPort?.takeIf { it in 1..65535 } != null
        // Match Shizuku: don't pre-block on active Wi-Fi transport; only abort early
        // if Wireless Debugging is explicitly OFF and no port is available to probe.
        if (wirelessEnabled == false && !hasExplicitOrCachedPort) {
            statusStage = "wireless_off"
            return appCtx.getString(R.string.adb_recorder_wireless_debugging_off)
        }

        statusStage = if (justPaired) "paired_connecting" else "connecting"
        val maxAttempts = if (justPaired) 3 else 2
        var connected = false
        var pairingRequired = false
        var explicitPort = connectPortOverride?.takeIf { it in 1..65535 }

        for (attempt in 0 until maxAttempts) {
            val cachedPort = if (explicitPort == null && attempt == 0) {
                discoveredConnectPort?.takeIf { it in 1..65535 }
            } else {
                null
            }
            val targetPort = explicitPort ?: cachedPort
            val targetHost = if (cachedPort != null) discoveredConnectHost else null

            try {
                connected = if (targetPort != null) {
                    connectViaHosts(mgr, targetHost, targetPort)
                } else {
                    if (attempt > 0) {
                        restartConnectMdns(appCtx)
                    }
                    mgr.connectTls(appCtx, if (justPaired) 7_000L else 6_000L)
                }
            } catch (e: AdbPairingRequiredException) {
                pairingRequired = true
                break
            } catch (t: Throwable) {
                Log.w(TAG, "ADB connect attempt ${attempt + 1}/$maxAttempts failed: ${t.message}")
                connected = false
            }

            if (connected && mgr.isConnected) {
                break
            }

            if (cachedPort != null) {
                Log.d(TAG, "Cached connect port $cachedPort failed; clearing and falling back to mDNS")
                discoveredConnectPort = null
                discoveredConnectHost = null
            }
            // Only keep manual override for the first attempt; if it fails, allow fallback scan.
            if (attempt == 0 && explicitPort != null) {
                explicitPort = null
            }

            if (attempt < maxAttempts - 1) {
                try {
                    Thread.sleep(if (justPaired) 1_500L else 800L)
                } catch (_: InterruptedException) {
                    break
                }
            }
        }

        if (pairingRequired) {
            setPairedOnce(appCtx, false)
            statusStage = "pairing_required"
            return appCtx.getString(R.string.adb_recorder_pairing_required)
        }

        if (!connected || !mgr.isConnected) {
            return if (isWirelessDebuggingEnabled(appCtx) == false) {
                statusStage = "wireless_off"
                appCtx.getString(R.string.adb_recorder_wireless_debugging_off)
            } else if (!isWifiConnected(appCtx)) {
                statusStage = "wifi_off"
                appCtx.getString(R.string.adb_recorder_wifi_required)
            } else {
                statusStage = "connect_failed"
                appCtx.getString(
                    if (justPaired) {
                        R.string.adb_recorder_paired_connect_failed
                    } else {
                        R.string.adb_recorder_connect_failed
                    },
                )
            }
        }

        statusStage = "starting_daemon"
        val tokenBytes = ByteArray(16)
        random.nextBytes(tokenBytes)
        val token = tokenBytes.joinToString("") { "%02x".format(it) }
        val latch = LocalAdbBridgeProvider.prepareRegistration(token)

        val apkPath = appCtx.applicationInfo.sourceDir
        val pkgName = appCtx.packageName
        val daemonClass = AdbRecorderDaemon::class.java.name
        val shellCmd = "pkill -f '[c]om\\.rkkvishva\\.nothing_dialer\\.adb\\.AdbRecorderDaemon' >/dev/null 2>&1 || true\n" +
            "rm -f $LOG_PATH\n" +
            "CLASSPATH=${shellQuote(apkPath)} nohup setsid /system/bin/app_process / $daemonClass ${shellQuote(pkgName)} ${shellQuote(token)} </dev/null >$LOG_PATH 2>&1 &\n" +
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
                        while (System.currentTimeMillis() - start < 3_000L) {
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
                val daemonLog = readRemoteLogSnippet(mgr, LOG_PATH)
                lastDaemonLog = daemonLog
                if (!daemonLog.isNullOrBlank()) {
                    Log.w(TAG, "AdbRecorderDaemon bind timed out; remote log: $daemonLog")
                }
            }
        } catch (t: Throwable) {
            LocalAdbBridgeProvider.clearPendingToken(token)
            statusStage = "daemon_error"
            return t.message ?: appCtx.getString(R.string.adb_recorder_connect_failed)
        } finally {
            LocalAdbBridgeProvider.clearPendingToken(token)
            try {
                mgr.disconnect()
            } catch (_: Exception) {}
        }

        if (svc == null) {
            statusStage = "daemon_timeout"
            val snippet = lastDaemonLog?.trim()?.replace(Regex("""\s+"""), " ")?.take(180)
            return if (!snippet.isNullOrEmpty()) {
                appCtx.getString(R.string.adb_recorder_daemon_bind_timeout_with_log, snippet)
            } else {
                appCtx.getString(R.string.adb_recorder_daemon_bind_timeout)
            }
        }
        setPairedOnce(appCtx, true)
        statusStage = "active"
        lastError = null
        return null
    }

    private fun connectViaHosts(
        mgr: AdbConnectionManagerImpl,
        discoveredHost: String?,
        port: Int,
    ): Boolean {
        for (host in buildCandidateHosts(discoveredHost)) {
            if (!isTcpPortOpen(host, port)) {
                continue
            }
            try {
                if (mgr.connect(host, port) && mgr.isConnected) {
                    return true
                }
            } catch (e: AdbPairingRequiredException) {
                throw e
            } catch (t: Throwable) {
                Log.d(TAG, "connect($host:$port) failed: ${t.message}")
            }
        }
        return false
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
