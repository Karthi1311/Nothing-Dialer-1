package com.rkkvishva.nothing_dialer

import android.Manifest
import android.app.AlertDialog
import android.app.role.RoleManager
import android.content.ActivityNotFoundException
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.content.Context
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.CallLog
import android.speech.RecognizerIntent
import android.provider.Settings
import android.telecom.Call
import android.telecom.CallAudioState
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import android.telecom.VideoProfile
import android.util.Log
import android.widget.Toast
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import com.rkkvishva.nothing_dialer.adb.AdbRecorderBridge
import com.rkkvishva.nothing_dialer.shizuku.ShizukuRecorderBridge
import io.flutter.embedding.android.FlutterActivity
import java.util.Locale
import java.util.concurrent.Executors
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {

    override fun attachBaseContext(newBase: Context) {
        super.attachBaseContext(DialerLocale.wrap(newBase))
    }

    companion object {
        const val TAG = "NothingDialer"
        const val CHANNEL = "nothing_dialer/control"
        const val REQUEST_DEFAULT_DIALER = 1001
        const val REQUEST_CALL_PHONE = 1002
        const val REQUEST_PICK_RINGTONE = 1003
        const val REQUEST_VOICE_SEARCH = 1004
        const val REQUEST_VIDEO_CALL = 1005
        const val REQUEST_AUDIO_LIBRARY_PERMISSION = 1006
        const val REQUEST_DELETE_RECORDING = 1007
        const val REQUEST_WRITE_CALL_LOG_DELETE = 1008
        const val REQUEST_CLEAR_DELETED_RECORDINGS = 1009
        const val EXTRA_OPEN_TAB = "open_tab"

        var isAppInForeground = false

        @Volatile
        var pendingLaunchTab: String? = null

        private val ioExecutor = Executors.newFixedThreadPool(4)
        private val mainHandler = Handler(Looper.getMainLooper())
    }

    private fun runOnIo(
        result: MethodChannel.Result,
        errorCode: String,
        work: () -> Any?,
    ) {
        ioExecutor.execute {
            try {
                val value = work()
                mainHandler.post {
                    try {
                        result.success(value)
                    } catch (e: Exception) {
                        Log.w(TAG, "Ignored reply error ($errorCode): ${e.message}")
                    }
                }
            } catch (e: Exception) {
                Log.e(TAG, "$errorCode failed", e)
                mainHandler.post {
                    try {
                        result.error(errorCode, e.message, null)
                    } catch (replyErr: Exception) {
                        Log.w(TAG, "Ignored error reply ($errorCode): ${replyErr.message}")
                    }
                }
            }
        }
    }

    private fun <T> runAsyncResult(result: MethodChannel.Result, work: () -> T) {
        runOnIo(result, "IO_ERROR") { work() }
    }

    private var methodChannel: MethodChannel? = null
    private var pendingCallNumber: String? = null
    private var pendingSimIndex: Int? = null
    private var pendingCallIsVideo: Boolean = false
    private var pendingDialpadNumber: String? = null
    private var isDartReadyForDialpad = false
    private var ringtoneResult: MethodChannel.Result? = null
    /** Snapshot of phone-wide default before OEM ringtone picker (restore after). */
    private var defaultRingtoneBeforePick: android.net.Uri? = null
    private var voiceSearchResult: MethodChannel.Result? = null
    private var pendingAudioPermissionResult: MethodChannel.Result? = null
    private var pendingDeleteRecordingResult: MethodChannel.Result? = null
    private var pendingDeleteRecordingFileName: String? = null
    private var pendingClearDeletedRecordingsResult: MethodChannel.Result? = null
    private var pendingClearDeletedFileNames: List<String> = emptyList()
    private var pendingClearAlreadyDeletedCount: Int = 0
    private var pendingCallLogDeleteResult: MethodChannel.Result? = null
    private var pendingCallLogDeleteEntries: List<Map<String, Any?>> = emptyList()
    private var torchMethodChannel: MethodChannel? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Dialer chrome stays LTR even for RTL locales (Hebrew/Arabic).
        window.decorView.layoutDirection = android.view.View.LAYOUT_DIRECTION_LTR
        try {
            LauncherIconManager.ensureLauncherEntry(this)
        } catch (e: Exception) {
            Log.w(TAG, "Launcher alias repair failed: ${e.message}")
        }
        extractLaunchExtras(intent)
        handleDialpadIntent(intent)
        com.rkkvishva.nothing_dialer.adb.AdbRecorderBridge.autoReconnectIfPaired(this)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        extractLaunchExtras(intent)
        handleDialpadIntent(intent)
        com.rkkvishva.nothing_dialer.adb.AdbRecorderBridge.autoReconnectIfPaired(this)
    }

    private fun extractLaunchExtras(intent: Intent?) {
        val tab = intent?.getStringExtra(EXTRA_OPEN_TAB)
        if (!tab.isNullOrEmpty()) pendingLaunchTab = tab
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        // Cache the engine so GlyphInCallService can send commands to Dart.
        io.flutter.embedding.engine.FlutterEngineCache.getInstance()
            .put(GlyphInCallService.ENGINE_ID, flutterEngine)

        methodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger, CHANNEL
        )
        flushPendingDialpadRequest()

        torchMethodChannel = MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "nothing_dialer/torch",
        )
        torchMethodChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "torchStartInterval" -> {
                    val args = call.arguments as? Map<*, *>
                    val ms = (args?.get("intervalMs") as? Number)?.toInt() ?: 500
                    TorchController.startInterval(this, ms)
                    result.success(null)
                }
                "torchStop" -> {
                    TorchController.stop(this)
                    result.success(null)
                }
                "torchHasFlash" -> {
                    result.success(
                        packageManager.hasSystemFeature(PackageManager.FEATURE_CAMERA_FLASH)
                    )
                }
                else -> result.notImplemented()
            }
        }

        // ── Call Recording Channel ──
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "nothing_dialer/recording"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "startRecording" -> {
                    val number = call.argument<String>("number") ?: ""
                    val activeCall = GlyphInCallService.currentCall
                    val svc = GlyphInCallService.instance
                    if (activeCall != null && activeCall.state != Call.STATE_ACTIVE) {
                        svc?.setManualRecordArmed(activeCall, true)
                        result.success(false)
                    } else {
                        val ok = if (svc != null) {
                            svc.startRecordingForCall(activeCall, numberOverride = number)
                        } else {
                            CallRecorder.startRecording(this, number)
                        }
                        result.success(ok)
                    }
                }
                "stopRecording" -> {
                    val svc = GlyphInCallService.instance
                    if (svc != null) {
                        svc.stopActiveRecording(manual = true)
                        result.success(null)
                    } else {
                        val f = CallRecorder.stopRecording(this)
                        result.success(f)
                    }
                }
                "isRecording" -> {
                    result.success(CallRecorder.isRecording)
                }
                "getRecordings" -> {
                    val number = call.argument<String>("number")
                    val appCtx = applicationContext
                    runAsyncResult(result) {
                        CallRecorder.getRecordings(appCtx, number)
                    }
                }
                "getRecordedNumbers" -> {
                    val appCtx = applicationContext
                    runAsyncResult(result) {
                        CallRecorder.getRecordedNumbers(appCtx)
                    }
                }
                "hasAudioLibraryPermission" -> {
                    result.success(CallRecorder.hasAudioLibraryPermission(this))
                }
                "requestAudioLibraryPermission" -> {
                    if (CallRecorder.hasAudioLibraryPermission(this)) {
                        result.success(true)
                    } else {
                        pendingAudioPermissionResult?.success(false)
                        pendingAudioPermissionResult = result
                        val perm = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            Manifest.permission.READ_MEDIA_AUDIO
                        } else {
                            Manifest.permission.READ_EXTERNAL_STORAGE
                        }
                        ActivityCompat.requestPermissions(
                            this,
                            arrayOf(perm),
                            REQUEST_AUDIO_LIBRARY_PERMISSION,
                        )
                    }
                }
                "deleteRecording" -> {
                    val path = call.argument<String>("path") ?: ""
                    val appCtx = applicationContext
                    ioExecutor.execute {
                        val outcome = CallRecorder.deleteRecordingWithOutcome(appCtx, path)
                        mainHandler.post {
                            when (outcome) {
                                CallRecorder.DeleteRecordingResult.Deleted -> result.success(true)
                                CallRecorder.DeleteRecordingResult.Failed -> result.success(false)
                                is CallRecorder.DeleteRecordingResult.NeedsConfirmation -> {
                                    try {
                                        pendingDeleteRecordingResult?.success(false)
                                        pendingDeleteRecordingResult = result
                                        pendingDeleteRecordingFileName = outcome.fileName
                                        startIntentSenderForResult(
                                            outcome.intentSender,
                                            REQUEST_DELETE_RECORDING,
                                            null,
                                            0,
                                            0,
                                            0,
                                        )
                                    } catch (e: Exception) {
                                        Log.w(TAG, "Delete confirmation prompt failed: ${e.message}")
                                        pendingDeleteRecordingResult = null
                                        pendingDeleteRecordingFileName = null
                                        result.success(false)
                                    }
                                }
                            }
                        }
                    }
                }
                "deleteCallLogs" -> {
                    val rawEntries = call.argument<List<Map<String, Any?>>>("entries") ?: emptyList()
                    if (rawEntries.isEmpty()) {
                        result.success(mapOf("deletedCount" to 0, "archivedCount" to 0))
                    } else if (ContextCompat.checkSelfPermission(
                            this,
                            Manifest.permission.WRITE_CALL_LOG,
                        ) != PackageManager.PERMISSION_GRANTED
                    ) {
                        pendingCallLogDeleteResult?.success(mapOf("deletedCount" to 0, "archivedCount" to 0))
                        pendingCallLogDeleteResult = result
                        pendingCallLogDeleteEntries = rawEntries
                        ActivityCompat.requestPermissions(
                            this,
                            arrayOf(Manifest.permission.WRITE_CALL_LOG),
                            REQUEST_WRITE_CALL_LOG_DELETE,
                        )
                    } else {
                        performDeleteCallLogs(rawEntries, result)
                    }
                }
                "clearDeletedLogRecordings" -> {
                    val appCtx = applicationContext
                    ioExecutor.execute {
                        when (val outcome = CallRecorder.clearDeletedLogRecordingsWithOutcome(appCtx)) {
                            is CallRecorder.ClearDeletedRecordingsResult.Completed -> {
                                mainHandler.post {
                                    result.success(
                                        mapOf(
                                            "deletedCount" to outcome.deletedCount,
                                            "failedCount" to outcome.failedCount,
                                        ),
                                    )
                                }
                            }
                            is CallRecorder.ClearDeletedRecordingsResult.NeedsConfirmation -> {
                                mainHandler.post {
                                    try {
                                        pendingClearDeletedRecordingsResult?.success(
                                            mapOf("deletedCount" to 0, "failedCount" to 0),
                                        )
                                        pendingClearDeletedRecordingsResult = result
                                        pendingClearDeletedFileNames = outcome.pendingFileNames
                                        pendingClearAlreadyDeletedCount = outcome.alreadyDeletedCount
                                        startIntentSenderForResult(
                                            outcome.intentSender,
                                            REQUEST_CLEAR_DELETED_RECORDINGS,
                                            null,
                                            0,
                                            0,
                                            0,
                                        )
                                    } catch (e: Exception) {
                                        Log.w(TAG, "Batch delete confirmation prompt failed: ${e.message}")
                                        pendingClearDeletedRecordingsResult = null
                                        pendingClearDeletedFileNames = emptyList()
                                        pendingClearAlreadyDeletedCount = 0
                                        result.success(
                                            mapOf(
                                                "deletedCount" to outcome.alreadyDeletedCount,
                                                "failedCount" to outcome.pendingFileNames.size,
                                            ),
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
                "shareRecording" -> {
                    val path = call.argument<String>("path") ?: ""
                    val ok = CallRecorder.shareRecording(this, path)
                    result.success(ok)
                }
                "getRecordingEngineStatus" -> {
                    val status = ShizukuRecorderBridge.getStatusMap(this).toMutableMap()
                    status.putAll(AdbRecorderBridge.getStatusMap(this))
                    status["microphoneGranted"] = CallRecorder.hasRecordPermission(this)
                    status["audioPermissionGranted"] = CallRecorder.hasAudioLibraryPermission(this)
                    status["privilegedCaptureReady"] = AdbRecorderBridge.isReady() || ShizukuRecorderBridge.isReady()
                    result.success(status)
                }
                "requestShizukuPermission" -> {
                    ShizukuRecorderBridge.requestPermission { granted ->
                        result.success(granted)
                    }
                }
                "openShizukuApp" -> {
                    result.success(ShizukuRecorderBridge.openShizukuApp(this))
                }
                "startAdbDiscovery" -> {
                    AdbRecorderBridge.startMdnsDiscovery(this)
                    result.success(true)
                }
                "stopAdbDiscovery" -> {
                    val force = call.argument<Boolean>("force") ?: false
                    AdbRecorderBridge.stopMdnsDiscovery(force = force)
                    result.success(true)
                }
                "getAdbDiagnostics" -> {
                    result.success(AdbRecorderBridge.buildDiagnosticsText(this))
                }
                "openWirelessDebuggingSettings" -> {
                    result.success(AdbRecorderBridge.openWirelessDebuggingSettings(this))
                }
                "startAdbNotificationPairing" -> {
                    val notifStarted = com.rkkvishva.nothing_dialer.adb.AdbPairingNotifier.startSession(this)
                    val settingsOpened = AdbRecorderBridge.openWirelessDebuggingSettings(this)
                    result.success(
                        mapOf(
                            "notificationShown" to notifStarted,
                            "settingsOpened" to settingsOpened,
                        ),
                    )
                }
                "cancelAdbNotificationPairing" -> {
                    com.rkkvishva.nothing_dialer.adb.AdbPairingNotifier.cancelPromptIfActive(this)
                    result.success(true)
                }
                "pairAndStartAdbRecorder" -> {
                    val port = call.argument<Int>("pairingPort") ?: 0
                    val code = call.argument<String>("pairingCode") ?: ""
                    val connectPort = call.argument<Int>("connectPort")
                    AdbRecorderBridge.pairAndStart(this, port, code, connectPort) { ok, err ->
                        result.success(mapOf("ok" to ok, "error" to err))
                    }
                }
                "startAdbRecorder" -> {
                    val connectPort = call.argument<Int>("connectPort")
                    AdbRecorderBridge.startDaemon(this, connectPort) { ok, err ->
                        result.success(mapOf("ok" to ok, "error" to err))
                    }
                }
                "stopAdbRecorder" -> {
                    AdbRecorderBridge.stopDaemon {
                        result.success(true)
                    }
                }
                else -> result.notImplemented()
            }
        }

        // ── Native Audio Player Channel ──
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "nothing_dialer/player"
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "playAudio" -> {
                    val path = call.argument<String>("path") ?: ""
                    val speaker = call.argument<Boolean>("speaker") ?: true
                    val pos = call.argument<Int>("positionMs") ?: 0
                    val ok = NativeAudioPlayer.play(this, path, speaker, pos)
                    result.success(ok)
                }
                "pauseAudio" -> {
                    result.success(NativeAudioPlayer.pause())
                }
                "seekAudio" -> {
                    val pos = call.argument<Int>("positionMs") ?: 0
                    result.success(NativeAudioPlayer.seek(pos))
                }
                "stopAudio" -> {
                    val path = call.argument<String>("path")
                    result.success(NativeAudioPlayer.stop(path, this))
                }
                "setAudioRoute" -> {
                    val speaker = call.argument<Boolean>("speaker") ?: true
                    result.success(NativeAudioPlayer.setAudioRoute(this, speaker))
                }
                "getPlaybackState" -> {
                    result.success(NativeAudioPlayer.getPlaybackState())
                }
                "getAudioDuration" -> {
                    val path = call.argument<String>("path") ?: ""
                    result.success(NativeAudioPlayer.getAudioDuration(this, path))
                }
                else -> result.notImplemented()
            }
        }

        EventChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            "nothing_dialer/contacts",
        ).setStreamHandler(ContactsChangeStreamHandler(applicationContext))

        methodChannel!!.setMethodCallHandler { call, result ->
            when (call.method) {
                "isNothingDevice" -> {
                    val m = Build.MANUFACTURER.orEmpty()
                    val b = Build.BRAND.orEmpty()
                    val nothing = m.equals("nothing", ignoreCase = true) ||
                        b.equals("nothing", ignoreCase = true)
                    result.success(nothing)
                }
                "isDefaultDialer" -> {
                    val tm = getSystemService(TELECOM_SERVICE) as TelecomManager
                    result.success(tm.defaultDialerPackage == packageName)
                }
                "requestDefaultDialer" -> {
                    requestDefaultDialerRole()
                    result.success(null)
                }
                "canUseFullScreenIntent" -> {
                    result.success(FullScreenIntentHelper.canUse(this))
                }
                "openFullScreenIntentSettings" -> {
                    result.success(FullScreenIntentHelper.openPermissionSettings(this))
                }

                // ── SIM Management ──────────────────────────────────────
                "listDialerContacts" -> {
                    val args = call.arguments as? Map<*, *>
                    val includeMailSynced =
                        args?.get("includeMailSynced") as? Boolean ?: false
                    val appCtx = applicationContext
                    runOnIo(result, "CONTACTS") {
                        DialerContactsLoader.list(appCtx, includeMailSynced)
                    }
                }
                "getSimCards" -> {
                    val appCtx = applicationContext
                    runOnIo(result, "SIM_CARDS") {
                        getSimCards(appCtx)
                    }
                }
                "placeCallWithSim" -> {
                    val args = call.arguments as? Map<*, *>
                    val number = args?.get("number") as? String ?: ""
                    val simIndex = (args?.get("simIndex") as? Number)?.toInt() ?: 0
                    if (number.isNotEmpty()) {
                        placeCallWithSim(number, simIndex)
                        result.success(null)
                    } else {
                        result.error("INVALID_NUMBER", "Number is empty", null)
                    }
                }

                // Legacy — places call without SIM selection
                "placeCall" -> {
                    val number = call.arguments as? String ?: ""
                    if (number.isNotEmpty()) {
                        placeCall(number)
                        result.success(null)
                    } else {
                        result.error("INVALID_NUMBER", "Number is empty", null)
                    }
                }

                // ── Call Controls ────────────────────────────────────────
                "hangUp" -> {
                    GlyphInCallService.currentCall?.disconnect()
                    result.success(null)
                }
                "toggleMute" -> {
                    val service = GlyphInCallService.instance
                    if (service != null) {
                        val muted = !(service.callAudioState?.isMuted ?: false)
                        service.setMuted(muted)
                        result.success(muted)
                    } else {
                        result.success(false)
                    }
                }
                "setAudioRoute" -> {
                    val route = (call.arguments as? Number)?.toInt()
                        ?: CallAudioState.ROUTE_EARPIECE
                    GlyphInCallService.instance?.setAudioRoute(route)
                    result.success(null)
                }
                "getAudioState" -> {
                    val state = GlyphInCallService.instance?.callAudioState
                    result.success(mapOf(
                        "isMuted" to (state?.isMuted ?: false),
                        "route" to (state?.route ?: CallAudioState.ROUTE_EARPIECE),
                        "supportedRoutes" to (state?.supportedRouteMask
                            ?: CallAudioState.ROUTE_EARPIECE)
                    ))
                }
                "sendDtmf" -> {
                    val digit = (call.arguments as? String)?.firstOrNull()
                    if (digit != null) {
                        GlyphInCallService.currentCall?.playDtmfTone(digit)
                        GlyphInCallService.currentCall?.stopDtmfTone()
                    }
                    result.success(null)
                }
                "notifyFontConfigChanged" -> {
                    InCallActivity.notifyFontConfigChanged()
                    result.success(null)
                }
                "notifyAnswerMethodChanged" -> {
                    InCallActivity.notifyAnswerMethodChanged()
                    result.success(null)
                }
                "getCallState" -> {
                    val appCtx = applicationContext
                    runOnIo(result, "CALL_STATE") {
                        GlyphInCallService.buildFlutterCallState(appCtx)
                    }
                }
                "returnToCall" -> {
                    val intent = Intent(this@MainActivity, InCallActivity::class.java).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_REORDER_TO_FRONT)
                    }
                    startActivity(intent)
                    result.success(null)
                }
                "answerIncomingCall" -> {
                    GlyphInCallService.instance?.answerCall()
                    result.success(null)
                }
                "declineIncomingCall" -> {
                    GlyphInCallService.instance?.rejectCall()
                    result.success(null)
                }
                "clearMissedCalls" -> {
                    MissedCallNotifier.clearAll(this@MainActivity)
                    result.success(null)
                }
                "consumePendingOpenTab" -> {
                    val tab = pendingLaunchTab
                    pendingLaunchTab = null
                    result.success(tab)
                }
                "consumePendingDialpadRequest" -> {
                    isDartReadyForDialpad = true
                    val number = pendingDialpadNumber
                    pendingDialpadNumber = null
                    result.success(number)
                }

                "getLauncherIcon" -> {
                    try {
                        result.success(LauncherIconManager.getCurrentVariant(this@MainActivity))
                    } catch (e: Exception) {
                        result.error("LAUNCHER_ICON", e.message, null)
                    }
                }
                "setLauncherIcon" -> {
                    val args = call.arguments as? Map<*, *>
                    val id = args?.get("id") as? String
                    if (id.isNullOrEmpty()) {
                        result.error("INVALID_ARGS", "Missing id", null)
                    } else {
                        try {
                            val applied = LauncherIconManager.setVariant(this@MainActivity, id)
                            result.success(applied)
                        } catch (e: IllegalArgumentException) {
                            result.error("INVALID_VARIANT", e.message, null)
                        } catch (e: Exception) {
                            result.error("LAUNCHER_ICON", e.message, null)
                        }
                    }
                }
                "openSmsApp" -> {
                    val args = call.arguments as? Map<*, *>
                    val rawNumber = args?.get("number") as? String ?: (call.arguments as? String) ?: ""
                    val number = rawNumber.trim()
                    if (number.isNotEmpty() && number.length <= 64) {
                        val intent = Intent(Intent.ACTION_VIEW).apply {
                            data = android.net.Uri.fromParts("sms", number, null)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        try {
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            // Fallback to smsto:
                            try {
                                val fallbackIntent = Intent(Intent.ACTION_SENDTO).apply {
                                    data = android.net.Uri.fromParts("smsto", number, null)
                                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                                }
                                startActivity(fallbackIntent)
                                result.success(true)
                            } catch (e2: Exception) {
                                result.error("SMS_FAILED", "Could not open SMS app: ${e2.message}", null)
                            }
                        }
                    } else {
                        result.error("INVALID_NUMBER", "Number is empty", null)
                    }
                }
                "setContactPhoto" -> {
                    val args = call.arguments as? Map<*, *>
                    val contactId = args?.get("contactId") as? String
                    val bytes = args?.get("bytes") as? ByteArray
                    if (contactId.isNullOrBlank() || bytes == null || bytes.isEmpty()) {
                        result.error("INVALID_ARGS", "Missing contact ID or photo bytes", null)
                    } else {
                        val appCtx = applicationContext
                        runOnIo(result, "SET_PHOTO_FAILED") {
                            ContactPhotoHelper.saveContactPhoto(appCtx, contactId, bytes)
                        }
                    }
                }
                "getContactPhoto" -> {
                    val args = call.arguments as? Map<*, *>
                    val contactId = args?.get("contactId") as? String
                    val preferFullPhoto = args?.get("preferFullPhoto") as? Boolean ?: false
                    if (contactId.isNullOrBlank()) {
                        result.error("INVALID_ARGS", "Missing contact ID", null)
                    } else {
                        val appCtx = applicationContext
                        runOnIo(result, "GET_PHOTO_FAILED") {
                            ContactPhotoHelper.loadContactPhotoBytes(
                                appCtx,
                                contactId,
                                preferFullPhoto,
                            )
                        }
                    }
                }
                "listRingtones" -> {
                    val appCtx = applicationContext
                    runOnIo(result, "LIST_RINGTONES_FAILED") {
                        RingtoneHelper.listRingtones(appCtx)
                    }
                }
                "getContactRingtone" -> {
                    val args = call.arguments as? Map<*, *>
                    val contactId = args?.get("contactId") as? String
                        ?: call.arguments as? String
                    if (contactId.isNullOrBlank()) {
                        result.error("INVALID_ARGS", "Contact ID is null", null)
                    } else {
                        val appCtx = applicationContext
                        runOnIo(result, "GET_RINGTONE_FAILED") {
                            RingtoneHelper.getContactRingtone(appCtx, contactId)
                        }
                    }
                }
                "previewRingtone" -> {
                    val uri = (call.arguments as? Map<*, *>)?.get("uri") as? String
                        ?: call.arguments as? String
                    RingtoneHelper.preview(this, uri)
                    result.success(true)
                }
                "stopRingtonePreview" -> {
                    RingtoneHelper.stopPreview()
                    result.success(true)
                }
                "pickRingtone" -> {
                    // Legacy system picker path. Prefer listRingtones + setContactRingtone
                    // so OEM pickers cannot mutate the phone-wide default. Still snapshots
                    // and restores the default as a safety net.
                    ringtoneResult?.success(
                        mapOf("cancelled" to true, "selection" to null, "uri" to null),
                    )
                    ringtoneResult = result
                    defaultRingtoneBeforePick = RingtoneHelper.getActualDefaultUri(this)
                    val args = call.arguments as? Map<*, *>
                    val existingUri = (args?.get("existingUri") as? String)?.let {
                        android.net.Uri.parse(it)
                    } ?: RingtoneHelper.getActualDefaultUri(this)
                    val intent = Intent(android.media.RingtoneManager.ACTION_RINGTONE_PICKER).apply {
                        putExtra(android.media.RingtoneManager.EXTRA_RINGTONE_TITLE, getString(R.string.native_select_contact_ringtone))
                        putExtra(android.media.RingtoneManager.EXTRA_RINGTONE_SHOW_SILENT, true)
                        putExtra(android.media.RingtoneManager.EXTRA_RINGTONE_SHOW_DEFAULT, true)
                        putExtra(android.media.RingtoneManager.EXTRA_RINGTONE_TYPE, android.media.RingtoneManager.TYPE_RINGTONE)
                        putExtra(android.media.RingtoneManager.EXTRA_RINGTONE_EXISTING_URI, existingUri)
                        // Do not request the picker to write the default ringtone.
                        putExtra(android.media.RingtoneManager.EXTRA_RINGTONE_DEFAULT_URI, existingUri)
                    }
                    try {
                        startActivityForResult(intent, REQUEST_PICK_RINGTONE)
                    } catch (e: Exception) {
                        defaultRingtoneBeforePick = null
                        ringtoneResult?.error("PICK_RINGTONE_FAILED", e.message, null)
                        ringtoneResult = null
                    }
                }
                "addToExistingContact" -> {
                    val args = call.arguments as? Map<*, *>
                    val number = args?.get("number") as? String ?: ""
                    if (number.isNotEmpty()) {
                        val intent = Intent(Intent.ACTION_INSERT_OR_EDIT).apply {
                            type = android.provider.ContactsContract.Contacts.CONTENT_ITEM_TYPE
                            putExtra(android.provider.ContactsContract.Intents.Insert.PHONE, number)
                            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                        }
                        try {
                            startActivity(intent)
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("INTENT_FAILED", "Could not open contact picker", null)
                        }
                    } else {
                        result.error("INVALID_NUMBER", "Number is empty", null)
                    }
                }
                "canPlaceVideoCall" -> {
                    val args = call.arguments as? Map<*, *>
                    val simIndex = (args?.get("simIndex") as? Number)?.toInt()
                    val resolvedSim = simIndex ?: DefaultSimResolver.resolveSimIndexForOutgoing(this)
                    result.success(CallVideoController.isVideoCallingSupported(this, resolvedSim))
                }
                "placeVideoCall" -> {
                    val args = call.arguments as? Map<*, *>
                    val number = (args?.get("number") as? String ?: (call.arguments as? String) ?: "").trim()
                    val simIndex = (args?.get("simIndex") as? Number)?.toInt()
                    if (number.isNotEmpty()) {
                        placeVideoCall(number, simIndex, result)
                    } else {
                        result.error("INVALID_NUMBER", "Number is empty", null)
                    }
                }
                "blockNumber" -> {
                    val args = call.arguments as? Map<*, *>
                    val number = args?.get("number") as? String ?: (call.arguments as? String) ?: ""
                    if (number.isNotEmpty()) {
                        val appCtx = applicationContext
                        runOnIo(result, "BLOCK_FAILED") {
                            val values = android.content.ContentValues().apply {
                                put(android.provider.BlockedNumberContract.BlockedNumbers.COLUMN_ORIGINAL_NUMBER, number)
                            }
                            appCtx.contentResolver.insert(
                                android.provider.BlockedNumberContract.BlockedNumbers.CONTENT_URI,
                                values,
                            )
                            true
                        }
                    } else {
                        result.error("INVALID_NUMBER", "Number is empty", null)
                    }
                }
                "unblockNumber" -> {
                    val args = call.arguments as? Map<*, *>
                    val number = args?.get("number") as? String ?: (call.arguments as? String) ?: ""
                    if (number.isNotEmpty()) {
                        val appCtx = applicationContext
                        runOnIo(result, "UNBLOCK_FAILED") {
                            var deleted = 0
                            try {
                                deleted = android.provider.BlockedNumberContract.unblock(appCtx, number)
                            } catch (_: Exception) {
                                // Fallback to direct delete below.
                            }
                            if (deleted == 0) {
                                deleted = appCtx.contentResolver.delete(
                                    android.provider.BlockedNumberContract.BlockedNumbers.CONTENT_URI,
                                    "${android.provider.BlockedNumberContract.BlockedNumbers.COLUMN_ORIGINAL_NUMBER} = ?",
                                    arrayOf(number)
                                )
                            }
                            deleted > 0
                        }
                    } else {
                        result.error("INVALID_NUMBER", "Number is empty", null)
                    }
                }
                "getBlockedNumbers" -> {
                    val appCtx = applicationContext
                    runOnIo(result, "GET_BLOCKED_FAILED") {
                        val blockedNumbers = mutableListOf<String>()
                        appCtx.contentResolver.query(
                            android.provider.BlockedNumberContract.BlockedNumbers.CONTENT_URI,
                            arrayOf(android.provider.BlockedNumberContract.BlockedNumbers.COLUMN_ORIGINAL_NUMBER),
                            null,
                            null,
                            null
                        )?.use { cursor ->
                            val numberIndex = cursor.getColumnIndex(
                                android.provider.BlockedNumberContract.BlockedNumbers.COLUMN_ORIGINAL_NUMBER,
                            )
                            if (numberIndex != -1) {
                                while (cursor.moveToNext()) {
                                    val number = cursor.getString(numberIndex)
                                    if (number != null) {
                                        blockedNumbers.add(number)
                                    }
                                }
                            }
                        }
                        blockedNumbers
                    }
                }

                "openSoundSettings" -> {
                    try {
                        startActivity(Intent(Settings.ACTION_SOUND_SETTINGS))
                        result.success(true)
                    } catch (e: Exception) {
                        result.error("OPEN_FAILED", e.message, null)
                    }
                }
                "getRingtoneTitle" -> {
                    val uriString = (call.arguments as? Map<*, *>)?.get("uri") as? String
                        ?: call.arguments as? String
                    val appCtx = applicationContext
                    runOnIo(result, "GET_RINGTONE_TITLE_FAILED") {
                        RingtoneHelper.getRingtoneTitle(appCtx, uriString)
                    }
                }
                "setContactRingtone" -> {
                    val args = call.arguments as? Map<*, *>
                    val contactId = args?.get("contactId") as? String
                    // Explicit null clears to Default; missing key also clears.
                    val ringtoneUri = if (args?.containsKey("ringtoneUri") == true) {
                        args["ringtoneUri"] as? String
                    } else {
                        null
                    }
                    if (contactId != null) {
                        val appCtx = applicationContext
                        ioExecutor.execute {
                            try {
                                // Ensure we never accidentally write the phone-wide default.
                                val beforeDefault = RingtoneHelper.getActualDefaultUri(appCtx)
                                val ok = RingtoneHelper.setContactRingtone(appCtx, contactId, ringtoneUri)
                                val afterDefault = RingtoneHelper.getActualDefaultUri(appCtx)
                                if (beforeDefault != null && afterDefault != beforeDefault) {
                                    RingtoneHelper.restoreDefaultUri(appCtx, beforeDefault)
                                }
                                if (ok) {
                                    val updated = RingtoneHelper.getContactRingtone(appCtx, contactId)
                                    mainHandler.post { result.success(updated) }
                                } else {
                                    mainHandler.post {
                                        result.error(
                                            "SET_RINGTONE_FAILED",
                                            "Could not update contact ringtone",
                                            null,
                                        )
                                    }
                                }
                            } catch (e: Exception) {
                                mainHandler.post {
                                    result.error("SET_RINGTONE_FAILED", e.message, null)
                                }
                            }
                        }
                    } else {
                        result.error("INVALID_ARGS", "Contact ID is null", null)
                    }
                }
                "getContactSendToVoicemail" -> {
                    val contactId = (call.arguments as? Map<*, *>)?.get("contactId") as? String
                    if (contactId.isNullOrBlank()) {
                        result.success(false)
                    } else {
                        var sendToVm = false
                        try {
                            val uri = android.net.Uri.withAppendedPath(
                                android.provider.ContactsContract.Contacts.CONTENT_URI,
                                contactId
                            )
                            contentResolver.query(
                                uri,
                                arrayOf(android.provider.ContactsContract.Contacts.SEND_TO_VOICEMAIL),
                                null,
                                null,
                                null
                            )?.use { cursor ->
                                if (cursor.moveToFirst()) {
                                    val idx = cursor.getColumnIndex(
                                        android.provider.ContactsContract.Contacts.SEND_TO_VOICEMAIL
                                    )
                                    if (idx != -1) {
                                        sendToVm = cursor.getInt(idx) == 1
                                    }
                                }
                            }
                        } catch (_: Exception) {}
                        result.success(sendToVm)
                    }
                }
                "setContactSendToVoicemail" -> {
                    val args = call.arguments as? Map<*, *>
                    val contactId = args?.get("contactId") as? String
                    val enabled = args?.get("enabled") as? Boolean ?: false
                    if (contactId.isNullOrBlank()) {
                        result.error("INVALID_ARGS", "Contact ID is null", null)
                    } else {
                        try {
                            val intVal = if (enabled) 1 else 0
                            val values = android.content.ContentValues().apply {
                                put(android.provider.ContactsContract.Contacts.SEND_TO_VOICEMAIL, intVal)
                            }
                            val contactUri = android.net.Uri.withAppendedPath(
                                android.provider.ContactsContract.Contacts.CONTENT_URI,
                                contactId
                            )
                            contentResolver.update(contactUri, values, null, null)
                            contentResolver.update(
                                android.provider.ContactsContract.RawContacts.CONTENT_URI,
                                values,
                                "${android.provider.ContactsContract.RawContacts.CONTACT_ID} = ?",
                                arrayOf(contactId)
                            )
                            result.success(enabled)
                        } catch (e: Exception) {
                            result.error("SET_VOICEMAIL_FAILED", e.message, null)
                        }
                    }
                }
                "startVoiceSearch" -> {
                    voiceSearchResult?.success(null)
                    voiceSearchResult = result
                    val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
                        putExtra(
                            RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                            RecognizerIntent.LANGUAGE_MODEL_FREE_FORM
                        )
                        putExtra(
                            RecognizerIntent.EXTRA_LANGUAGE,
                            Locale.getDefault().toString()
                        )
                        putExtra(RecognizerIntent.EXTRA_PROMPT, getString(R.string.native_speak_to_search))
                        putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
                        // Do not set EXTRA_PREFER_OFFLINE: Google's default recognizer on some OEMs
                        // (e.g. Nothing) shows "Voice search isn't available" when offline packs
                        // are missing or incomplete, even if the system reports on-device support.
                    }
                    try {
                        startActivityForResult(intent, REQUEST_VOICE_SEARCH)
                    } catch (_: ActivityNotFoundException) {
                        // No speech recognizer on this device/profile.
                        voiceSearchResult?.error(
                            "NO_RECOGNIZER",
                            getString(R.string.native_no_speech_recognizer),
                            null
                        )
                        voiceSearchResult = null
                    } catch (e: Exception) {
                        Log.e(TAG, "startVoiceSearch error: ${e.message}")
                        voiceSearchResult?.error("VOICE_SEARCH_FAILED", e.message, null)
                        voiceSearchResult = null
                    }
                }
                "getCallLogSummary" -> {
                    val appCtx = applicationContext
                    runOnIo(result, "CALL_LOG_SUMMARY_FAILED") {
                        CallLogHelper.getSummary(appCtx)
                    }
                }
                "queryCallLogs" -> {
                    val number = (call.arguments as? Map<*, *>)?.get("number") as? String
                    val limit = ((call.arguments as? Map<*, *>)?.get("limit") as? Number)?.toInt()
                    val appCtx = applicationContext
                    runOnIo(result, "CALL_LOG_QUERY_FAILED") {
                        CallLogHelper.query(appCtx, numberFilter = number, limit = limit)
                    }
                }
                "getVoiceMailNumber" -> {
                    val simIndex = ((call.arguments as? Map<*, *>)?.get("simIndex") as? Number)?.toInt()
                    val appCtx = applicationContext
                    runOnIo(result, "VOICEMAIL_LOOKUP_FAILED") {
                        resolveVoiceMailNumber(appCtx, simIndex)
                    }
                }
                "getAllCallNotes" -> {
                    val appCtx = applicationContext
                    runOnIo(result, "CALL_NOTES_LOAD_ALL") {
                        CallNotesStore.getAllNotes(appCtx)
                    }
                }
                "getAllCallRingDurations" -> {
                    val appCtx = applicationContext
                    runOnIo(result, "RING_DURATIONS_LOAD_ALL") {
                        CallRingDurationStore.getAll(appCtx)
                    }
                }
                "getCallRingDurationsForNumber" -> {
                    val number = (call.argument<String>("number") ?: "").take(64)
                    val appCtx = applicationContext
                    runOnIo(result, "RING_DURATIONS_LOAD") {
                        CallRingDurationStore.getForNumber(appCtx, number)
                    }
                }
                "getCallNotesForNumber" -> {
                    val number = call.argument<String>("number") ?: ""
                    val appCtx = applicationContext
                    runOnIo(result, "CALL_NOTES_LOAD") {
                        CallNotesStore.getNotesForNumber(appCtx, number)
                    }
                }
                "saveCallNote" -> {
                    val number = call.argument<String>("number") ?: ""
                    val timestampMs = (call.argument<Number>("timestampMs"))?.toLong() ?: 0L
                    val callLogId = call.argument<String>("callLogId")
                    val text = call.argument<String>("text") ?: ""
                    val appCtx = applicationContext
                    runOnIo(result, "CALL_NOTES_SAVE") {
                        CallNotesStore.saveNote(appCtx, number, timestampMs, text, callLogId)
                    }
                }
                "deleteCallNote" -> {
                    val key = call.argument<String>("key") ?: ""
                    val appCtx = applicationContext
                    runOnIo(result, "CALL_NOTES_DELETE") {
                        CallNotesStore.deleteNote(appCtx, key)
                    }
                }
                "scheduleCallReminder" -> {
                    val number = call.argument<String>("number") ?: ""
                    val contactName = call.argument<String>("contactName")
                    val triggerAtMs = (call.argument<Number>("triggerAtMs"))?.toLong() ?: 0L
                    val note = call.argument<String>("note")
                    if (number.isBlank() || triggerAtMs <= System.currentTimeMillis()) {
                        result.success(null)
                    } else {
                        result.success(
                            CallReminderStore.schedule(
                                this@MainActivity,
                                number,
                                contactName,
                                triggerAtMs,
                                note,
                            ),
                        )
                    }
                }
                "cancelCallReminder" -> {
                    val id = call.argument<Int>("id") ?: 0
                    if (id > 0) CallReminderStore.cancel(this@MainActivity, id)
                    result.success(true)
                }
                "getCallRemindersForNumber" -> {
                    val number = call.argument<String>("number") ?: ""
                    result.success(CallReminderStore.getForNumber(this@MainActivity, number))
                }
                "getAllCallReminders" -> {
                    result.success(CallReminderStore.getAll(this@MainActivity))
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun resolveVoiceMailNumber(context: Context, simIndex: Int?): String? {
        try {
            val tm = context.getSystemService(TELECOM_SERVICE) as TelecomManager
            val accounts = tm.callCapablePhoneAccounts
            val idx = simIndex ?: DefaultSimResolver.resolveSimIndexForOutgoing(context)
            val handle = accounts.getOrNull(idx) ?: accounts.firstOrNull()
            if (handle != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                val vm = tm.getVoiceMailNumber(handle)
                if (!vm.isNullOrBlank()) return vm.trim()
            }
        } catch (_: SecurityException) {
        } catch (_: Exception) {
        }
        return try {
            val telephony = context.getSystemService(TELEPHONY_SERVICE) as? android.telephony.TelephonyManager
            telephony?.voiceMailNumber?.trim()?.takeIf { it.isNotEmpty() }
        } catch (_: SecurityException) {
            null
        } catch (_: Exception) {
            null
        }
    }

    // ── SIM Cards ─────────────────────────────────────────────────────────────

    private fun getSimCards(context: Context = this): List<Map<String, Any>> {
        val tm = context.getSystemService(TELECOM_SERVICE) as TelecomManager
        val accounts: List<PhoneAccountHandle> = try {
            tm.callCapablePhoneAccounts
        } catch (_: SecurityException) {
            return emptyList()
        }

        return accounts.mapIndexed { index, handle ->
            val label = try {
                tm.getPhoneAccount(handle)?.label?.toString() ?: "SIM ${index + 1}"
            } catch (_: Exception) { "SIM ${index + 1}" }

            mapOf(
                "index" to index,
                "label" to label,
                "slot" to (index + 1)
            )
        }
    }

    // ── Place Call / USSD (with SIM selection) ────────────────────────────────

    private fun placeCallWithSim(number: String, simIndex: Int) {
        dispatchDialNumber(number, simIndex)
    }

    // ── Legacy placeCall (no SIM selection) ────────────────────────────────────

    private fun placeCall(number: String) {
        dispatchDialNumber(number, null)
    }

    private fun dispatchDialNumber(rawNumber: String, simIndex: Int?) {
        val number = rawNumber.trim()
        if (number.isEmpty()) return

        if (ActivityCompat.checkSelfPermission(this, Manifest.permission.CALL_PHONE)
            != PackageManager.PERMISSION_GRANTED
        ) {
            pendingCallNumber = number
            pendingSimIndex = simIndex
            ActivityCompat.requestPermissions(
                this,
                arrayOf(Manifest.permission.CALL_PHONE),
                REQUEST_CALL_PHONE
            )
            return
        }

        if (UssdHelper.requiresExplicitConfirmation(number)) {
            AlertDialog.Builder(this)
                .setTitle(R.string.native_mmi_confirm_title)
                .setMessage(getString(R.string.native_mmi_confirm_message, number))
                .setPositiveButton(R.string.native_mmi_confirm_send) { _, _ ->
                    executeDialNumber(number, simIndex)
                }
                .setNegativeButton(android.R.string.cancel, null)
                .show()
            return
        }

        executeDialNumber(number, simIndex)
    }

    private fun executeDialNumber(number: String, simIndex: Int?) {
        val resolvedSim = simIndex ?: DefaultSimResolver.resolveSimIndexForOutgoing(this)
        when (UssdHelper.classify(number)) {
            UssdHelper.CodeKind.SECRET_CODE -> {
                val ok = UssdHelper.triggerSecretCode(this, number)
                if (!ok) {
                    Toast.makeText(
                        this,
                        getString(R.string.native_secret_code_failed),
                        Toast.LENGTH_SHORT,
                    ).show()
                }
                return
            }
            UssdHelper.CodeKind.IMEI -> {
                UssdHelper.showImeiInfo(this, resolvedSim)
                return
            }
            UssdHelper.CodeKind.SUPPLEMENTARY_MMI,
            UssdHelper.CodeKind.USSD -> {
                val ok = UssdHelper.runSystemMmi(this, number, resolvedSim)
                if (!ok) {
                    Toast.makeText(
                        this,
                        getString(R.string.native_call_failed, number),
                        Toast.LENGTH_SHORT,
                    ).show()
                }
                return
            }
            UssdHelper.CodeKind.NORMAL_CALL -> Unit
        }

        val uri = TelUris.fromNumber(number)
        val tm = getSystemService(TELECOM_SERVICE) as TelecomManager

        try {
            val accounts = tm.callCapablePhoneAccounts
            val extras = Bundle()
            val effectiveSimIndex = simIndex ?: DefaultSimResolver.resolveExplicitFixedSim(this, number)
            if (effectiveSimIndex != null && effectiveSimIndex in accounts.indices) {
                extras.putParcelable(
                    TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE,
                    accounts[effectiveSimIndex]
                )
            }
            Log.d(TAG, "Placing call with SIM $effectiveSimIndex")
            saveLastDialedNumber(number)
            tm.placeCall(uri, extras)
        } catch (e: SecurityException) {
            Log.e(TAG, "placeCall SecurityException: ${e.message}")
            Toast.makeText(this, getString(R.string.native_phone_permission_required), Toast.LENGTH_SHORT).show()
        } catch (e: Exception) {
            Log.e(TAG, "placeCall error: ${e.message}")
            Toast.makeText(this, getString(R.string.native_call_failed, e.message ?: ""), Toast.LENGTH_SHORT).show()
        }
    }

    // ── Place Video Call ───────────────────────────────────────────────────────

    private fun placeVideoCall(
        rawNumber: String,
        simIndex: Int? = null,
        channelResult: MethodChannel.Result? = null,
    ) {
        val number = rawNumber.trim()
        if (number.isEmpty()) {
            channelResult?.error("INVALID_NUMBER", "Number is empty", null)
            return
        }

        val missing = buildList {
            if (ContextCompat.checkSelfPermission(this@MainActivity, Manifest.permission.CALL_PHONE)
                != PackageManager.PERMISSION_GRANTED
            ) {
                add(Manifest.permission.CALL_PHONE)
            }
            if (ContextCompat.checkSelfPermission(this@MainActivity, Manifest.permission.CAMERA)
                != PackageManager.PERMISSION_GRANTED
            ) {
                add(Manifest.permission.CAMERA)
            }
        }
        if (missing.isNotEmpty()) {
            pendingCallNumber = number
            pendingSimIndex = simIndex
            pendingCallIsVideo = true
            ActivityCompat.requestPermissions(
                this,
                missing.toTypedArray(),
                REQUEST_VIDEO_CALL
            )
            channelResult?.success(true)
            return
        }

        val resolvedSim = simIndex ?: DefaultSimResolver.resolveSimIndexForOutgoing(this)
        if (!CallVideoController.isVideoCallingSupported(this, resolvedSim)) {
            val msg = getString(R.string.in_call_video_unavailable)
            if (channelResult != null) {
                channelResult.error("VIDEO_UNAVAILABLE", msg, null)
            } else {
                Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
            }
            return
        }

        val uri = TelUris.fromNumber(number)
        val tm = getSystemService(TELECOM_SERVICE) as TelecomManager

        try {
            val accounts = tm.callCapablePhoneAccounts
            val extras = Bundle().apply {
                putInt(
                    TelecomManager.EXTRA_START_CALL_WITH_VIDEO_STATE,
                    VideoProfile.STATE_BIDIRECTIONAL,
                )
                putBoolean(TelecomManager.EXTRA_START_CALL_WITH_SPEAKERPHONE, true)
                if (resolvedSim != null && resolvedSim in accounts.indices) {
                    putParcelable(
                        TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE,
                        accounts[resolvedSim],
                    )
                }
            }
            Log.d(TAG, "Placing video call (sim=$resolvedSim)")
            saveLastDialedNumber(number)
            tm.placeCall(uri, extras)
            channelResult?.success(true)
        } catch (e: SecurityException) {
            Log.e(TAG, "placeVideoCall SecurityException: ${e.message}")
            val msg = getString(R.string.native_phone_permission_required)
            if (channelResult != null) {
                channelResult.error("PERMISSION_DENIED", msg, null)
            } else {
                Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
            }
        } catch (e: Exception) {
            Log.e(TAG, "placeVideoCall error: ${e.message}")
            val msg = getString(R.string.native_call_failed, e.message ?: "")
            if (channelResult != null) {
                channelResult.error("CALL_FAILED", msg, null)
            } else {
                Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
            }
        }
    }


    // ── Permission callbacks ──────────────────────────────────────────────────

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        when (requestCode) {
            REQUEST_CALL_PHONE -> {
                if (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED) {
                    val number = pendingCallNumber
                    val simIdx = pendingSimIndex
                    if (number != null) {
                        if (simIdx != null) {
                            placeCallWithSim(number, simIdx)
                        } else {
                            placeCall(number)
                        }
                    }
                } else {
                    Toast.makeText(this, getString(R.string.native_call_permission_denied), Toast.LENGTH_SHORT).show()
                }
                pendingCallNumber = null
                pendingSimIndex = null
                pendingCallIsVideo = false
            }
            REQUEST_VIDEO_CALL -> {
                val number = pendingCallNumber
                val simIdx = pendingSimIndex
                val wasVideo = pendingCallIsVideo
                pendingCallNumber = null
                pendingSimIndex = null
                pendingCallIsVideo = false

                val callGranted = ContextCompat.checkSelfPermission(this, Manifest.permission.CALL_PHONE) ==
                    PackageManager.PERMISSION_GRANTED
                val cameraGranted = ContextCompat.checkSelfPermission(this, Manifest.permission.CAMERA) ==
                    PackageManager.PERMISSION_GRANTED
                if (wasVideo && number != null && callGranted && cameraGranted) {
                    placeVideoCall(number, simIdx, null)
                } else if (!callGranted) {
                    Toast.makeText(this, getString(R.string.native_call_permission_denied), Toast.LENGTH_SHORT).show()
                } else if (!cameraGranted) {
                    Toast.makeText(this, getString(R.string.in_call_camera_permission_required), Toast.LENGTH_SHORT).show()
                }
            }
            REQUEST_AUDIO_LIBRARY_PERMISSION -> {
                val granted = grantResults.isNotEmpty() &&
                    grantResults[0] == PackageManager.PERMISSION_GRANTED
                pendingAudioPermissionResult?.success(granted || CallRecorder.hasAudioLibraryPermission(this))
                pendingAudioPermissionResult = null
            }
            REQUEST_WRITE_CALL_LOG_DELETE -> {
                val res = pendingCallLogDeleteResult
                val entries = pendingCallLogDeleteEntries
                pendingCallLogDeleteResult = null
                pendingCallLogDeleteEntries = emptyList()
                val granted = grantResults.isNotEmpty() &&
                    grantResults[0] == PackageManager.PERMISSION_GRANTED
                if (res != null) {
                    if (granted) {
                        performDeleteCallLogs(entries, res)
                    } else {
                        res.success(mapOf("deletedCount" to 0, "archivedCount" to 0))
                    }
                }
            }
        }
    }

    private fun performDeleteCallLogs(
        entries: List<Map<String, Any?>>,
        result: MethodChannel.Result,
    ) {
        val appCtx = applicationContext
        ioExecutor.execute {
            val archivedCount = CallRecorder.archiveRecordingsForDeletedLogs(appCtx, entries)
            val requestedIds = entries
                .mapNotNull { it["id"]?.toString()?.trim()?.takeIf { s -> s.isNotEmpty() } }
                .distinct()
            val ids = CallLogHelper.expandVoicemailRetryIds(appCtx, requestedIds)
            var rawDeleted = 0
            if (ids.isNotEmpty()) {
                for (chunk in ids.chunked(100)) {
                    val placeholders = chunk.joinToString(",") { "?" }
                    try {
                        rawDeleted += appCtx.contentResolver.delete(
                            CallLog.Calls.CONTENT_URI,
                            "${CallLog.Calls._ID} IN ($placeholders)",
                            chunk.toTypedArray(),
                        )
                    } catch (e: Exception) {
                        Log.e(TAG, "Failed deleting call log chunk: ${e.message}", e)
                    }
                }
            }
            val deletedCount = if (ids.size > requestedIds.size) {
                minOf(rawDeleted, requestedIds.size)
            } else {
                rawDeleted
            }
            mainHandler.post {
                result.success(
                    mapOf(
                        "deletedCount" to deletedCount,
                        "archivedCount" to archivedCount,
                    ),
                )
            }
        }
    }

    // ── Default Dialer Role ───────────────────────────────────────────────────

    private fun requestDefaultDialerRole() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val roleManager = getSystemService(RoleManager::class.java)
            if (roleManager.isRoleAvailable(RoleManager.ROLE_DIALER) &&
                !roleManager.isRoleHeld(RoleManager.ROLE_DIALER)
            ) {
                val intent = roleManager.createRequestRoleIntent(RoleManager.ROLE_DIALER)
                startActivityForResult(intent, REQUEST_DEFAULT_DIALER)
            } else if (roleManager.isRoleHeld(RoleManager.ROLE_DIALER)) {
                Toast.makeText(this, getString(R.string.native_already_default_dialer), Toast.LENGTH_SHORT).show()
            }
        } else {
            val intent = Intent(TelecomManager.ACTION_CHANGE_DEFAULT_DIALER).apply {
                putExtra(
                    TelecomManager.EXTRA_CHANGE_DEFAULT_DIALER_PACKAGE_NAME,
                    packageName
                )
            }
            startActivityForResult(intent, REQUEST_DEFAULT_DIALER)
        }
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQUEST_PICK_RINGTONE) {
            // OEM pickers (e.g. Nothing OS) sometimes mutate the phone-wide default.
            RingtoneHelper.restoreDefaultUri(this, defaultRingtoneBeforePick)
            defaultRingtoneBeforePick = null

            if (resultCode == RESULT_OK && data != null) {
                @Suppress("DEPRECATION")
                val uri = data.getParcelableExtra<android.net.Uri>(
                    android.media.RingtoneManager.EXTRA_RINGTONE_PICKED_URI,
                )
                val selection = when {
                    uri == null -> "silent"
                    uri == android.provider.Settings.System.DEFAULT_RINGTONE_URI -> "default"
                    else -> "ringtone"
                }
                ringtoneResult?.success(
                    mapOf(
                        "cancelled" to false,
                        "selection" to selection,
                        "uri" to uri?.toString(),
                    ),
                )
            } else {
                ringtoneResult?.success(
                    mapOf(
                        "cancelled" to true,
                        "selection" to null,
                        "uri" to null,
                    ),
                )
            }
            ringtoneResult = null
        } else if (requestCode == REQUEST_VOICE_SEARCH) {
            if (resultCode == RESULT_OK && data != null) {
                val results = data.getStringArrayListExtra(RecognizerIntent.EXTRA_RESULTS)
                val text = results?.firstOrNull()
                voiceSearchResult?.success(text)
            } else {
                voiceSearchResult?.success(null)
            }
            voiceSearchResult = null
        } else if (requestCode == REQUEST_DELETE_RECORDING) {
            if (resultCode == RESULT_OK) {
                val fileName = pendingDeleteRecordingFileName
                if (!fileName.isNullOrEmpty()) {
                    ioExecutor.execute {
                        CallRecorder.removeDeletedLogMetadata(applicationContext, listOf(fileName))
                    }
                }
            }
            pendingDeleteRecordingFileName = null
            pendingDeleteRecordingResult?.success(resultCode == RESULT_OK)
            pendingDeleteRecordingResult = null
        } else if (requestCode == REQUEST_CLEAR_DELETED_RECORDINGS) {
            val res = pendingClearDeletedRecordingsResult
            val fileNames = pendingClearDeletedFileNames
            val alreadyDeleted = pendingClearAlreadyDeletedCount
            pendingClearDeletedRecordingsResult = null
            pendingClearDeletedFileNames = emptyList()
            pendingClearAlreadyDeletedCount = 0
            if (resultCode == RESULT_OK) {
                ioExecutor.execute {
                    CallRecorder.removeDeletedLogMetadata(applicationContext, fileNames)
                }
                res?.success(mapOf("deletedCount" to (alreadyDeleted + fileNames.size), "failedCount" to 0))
            } else {
                res?.success(mapOf("deletedCount" to alreadyDeleted, "failedCount" to fileNames.size))
            }
        }
    }

    override fun onResume() {
        super.onResume()
        val tm = getSystemService(TELECOM_SERVICE) as TelecomManager
        val isDefault = tm.defaultDialerPackage == packageName
        methodChannel?.invokeMethod("onDefaultDialerStatus", isDefault)
        isAppInForeground = true
    }
    
    override fun onPause() {
        RingtoneHelper.stopPreview()
        super.onPause()
        isAppInForeground = false
    }

    /**
     * The nothing_glyph_interface plugin's GlyphManager.unInit() calls
     * unbindService() on a service connection that may not be registered.
     * This is a bug in the plugin — we catch and ignore it so it doesn't
     * crash the entire app on activity destroy.
     */
    override fun onDestroy() {
        ringtoneResult?.success(
            mapOf("cancelled" to true, "selection" to null, "uri" to null),
        )
        ringtoneResult = null
        voiceSearchResult?.success(null)
        voiceSearchResult = null
        pendingAudioPermissionResult?.success(false)
        pendingAudioPermissionResult = null
        pendingDeleteRecordingResult?.success(false)
        pendingDeleteRecordingResult = null
        pendingDeleteRecordingFileName = null
        pendingClearDeletedRecordingsResult?.success(mapOf("deletedCount" to 0, "failedCount" to 0))
        pendingClearDeletedRecordingsResult = null
        pendingClearDeletedFileNames = emptyList()
        pendingCallLogDeleteResult?.success(mapOf("deletedCount" to 0, "archivedCount" to 0))
        pendingCallLogDeleteResult = null
        pendingCallLogDeleteEntries = emptyList()
        try {
            super.onDestroy()
        } catch (e: IllegalArgumentException) {
            Log.w(TAG, "Ignored GlyphManager unbind crash: ${e.message}")
        }
    }

    private fun extractTelNumber(data: android.net.Uri?): String {
        if (data == null || data.scheme != "tel") return ""
        val base = android.net.Uri.decode(data.schemeSpecificPart ?: "")
        val fragment = data.fragment?.let { "#${android.net.Uri.decode(it)}" } ?: ""
        return (base + fragment).trim()
    }

    private fun handleDialpadIntent(intent: Intent?) {
        // Assistant / Gemini App Actions: place normal voice calls directly,
        // but prefill the dialpad for USSD/MMI/secret codes so external intents
        // never auto-execute carrier or SIM-modifying sequences without confirmation.
        if (intent?.action == Intent.ACTION_CALL) {
            val number = extractTelNumber(intent.data)
            if (number.isNotEmpty()) {
                if (TelUris.isUssdOrMmi(number) || UssdHelper.isUssdOrMmiCode(number)) {
                    pendingDialpadNumber = number
                    flushPendingDialpadRequest()
                } else {
                    placeCall(number)
                }
            }
            return
        }

        val isAddCallRequest = intent?.getBooleanExtra("EXTRA_SHOW_DIALPAD", false) == true
        val data = intent?.data
        val isTelIntent = (intent?.action == Intent.ACTION_VIEW || intent?.action == Intent.ACTION_DIAL) &&
            data?.scheme == "tel"

        if (isAddCallRequest) {
            pendingDialpadNumber = ""
            flushPendingDialpadRequest()
            return
        }

        if (!isTelIntent) return
        pendingDialpadNumber = extractTelNumber(data)
        flushPendingDialpadRequest()
    }

    private fun flushPendingDialpadRequest() {
        val channel = methodChannel ?: return
        if (!isDartReadyForDialpad || pendingDialpadNumber == null) return
        val numberToOpen = pendingDialpadNumber
        pendingDialpadNumber = null
        channel.invokeMethod("openDialpad", numberToOpen)
    }

    private fun saveLastDialedNumber(number: String) {
        val cleaned = number.trim()
        if (cleaned.isEmpty()) return
        getSharedPreferences("FlutterSharedPreferences", MODE_PRIVATE)
            .edit()
            .putString("flutter.last_dialed_number", cleaned)
            .apply()
    }
}
