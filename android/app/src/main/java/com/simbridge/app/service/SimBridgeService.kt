package com.simbridge.app.service

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.provider.CallLog
import android.provider.Telephony
import android.telephony.PhoneStateListener
import android.telephony.TelephonyManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.simbridge.app.audio.WiFiAudioServer
import com.simbridge.app.ble.BleGattServerManager
import com.simbridge.app.crypto.PairingStore
import com.simbridge.app.telephony.TelephonyHelper
import com.simbridge.app.ui.MainActivity
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

data class BridgeUiState(
    val isRunning: Boolean = false,
    val isConnected: Boolean = false,
    val isEncrypted: Boolean = false,
    val peerAddress: String? = null,
    val mtu: Int = 23,
    val pairingUri: String = "",
    val lastEvent: String = "آماده راه‌اندازی"
)

class SimBridgeService : Service() {

    companion object {
        private const val CHANNEL_ID = "simbridge_fg_channel"
        private const val NOTIF_ID = 1001

        private const val ACTION_START = "com.simbridge.START"
        private const val ACTION_STOP = "com.simbridge.STOP"
        private const val ACTION_INCOMING_SMS = "com.simbridge.INCOMING_SMS"
        private const val ACTION_CALL_EVENT = "com.simbridge.CALL_EVENT"
        private const val ACTION_REGENERATE_PAIRING = "com.simbridge.REGENERATE_PAIRING"

        private val _state = MutableStateFlow(BridgeUiState())
        val state: StateFlow<BridgeUiState> = _state.asStateFlow()

        fun start(context: Context) {
            val i = Intent(context, SimBridgeService::class.java).setAction(ACTION_START)
            ContextCompat.startForegroundService(context, i)
        }

        fun stop(context: Context) {
            val i = Intent(context, SimBridgeService::class.java).setAction(ACTION_STOP)
            context.startService(i)
        }

        fun regeneratePairing(context: Context) {
            val i = Intent(context, SimBridgeService::class.java).setAction(ACTION_REGENERATE_PAIRING)
            ContextCompat.startForegroundService(context, i)
        }

        fun notifyIncomingSms(
            context: Context,
            address: String,
            body: String,
            timestamp: Long,
            simSlot: Int
        ) {
            val i = Intent(context, SimBridgeService::class.java).apply {
                action = ACTION_INCOMING_SMS
                putExtra("address", address)
                putExtra("body", body)
                putExtra("timestamp", timestamp)
                putExtra("simSlot", simSlot)
            }
            ContextCompat.startForegroundService(context, i)
        }

        fun notifyCallEvent(context: Context, event: String, number: String) {
            val i = Intent(context, SimBridgeService::class.java).apply {
                action = ACTION_CALL_EVENT
                putExtra("event", event)
                putExtra("number", number)
            }
            ContextCompat.startForegroundService(context, i)
        }
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private lateinit var pairingStore: PairingStore
    private lateinit var telephony: TelephonyHelper
    private lateinit var bleServer: BleGattServerManager
    private lateinit var audioServer: WiFiAudioServer
    private var telephonyManager: TelephonyManager? = null
    @Suppress("DEPRECATION")
    private val phoneStateListeners = mutableListOf<Pair<TelephonyManager, PhoneStateListener>>()
    private var registeredListenerKey: String = ""
    private var lastCallStateSent: String? = null
    private var lastCallNumberSent: String? = null
    private var lastCallSentAtMs: Long = 0L
    private var pendingCallEventJson: JSONObject? = null
    private var pendingCallEventAtMs: Long = 0L

    private var smsObserver: ContentObserver? = null
    private var callLogObserver: ContentObserver? = null
    private var smsSyncJob: Job? = null
    private var callSyncJob: Job? = null
    @Volatile
    private var fullSyncRunning: Boolean = false
    private val audioStartLock = Any()
    @Volatile
    private var audioStartingOrActive: Boolean = false

    override fun onCreate() {
        super.onCreate()
        createNotificationChannel()
        pairingStore = PairingStore(applicationContext)
        telephony = TelephonyHelper(applicationContext)
        audioServer = WiFiAudioServer(applicationContext) { msg ->
            _state.value = _state.value.copy(lastEvent = msg)
        }
        registerLiveCallListener()
        registerContentObservers()
        bleServer = BleGattServerManager(
            context = applicationContext,
            pskProvider = { pairingStore.getOrCreateIdentity().second },
            onConnectionStateChanged = { connected, encrypted, addr, mtu ->
                _state.value = _state.value.copy(
                    isConnected = connected,
                    isEncrypted = encrypted,
                    peerAddress = addr,
                    mtu = mtu,
                    lastEvent = when {
                        encrypted -> "متصل و رمزنگاری‌شده (MTU=$mtu)"
                        connected -> "در حال احراز هویت..."
                        else -> "در انتظار اتصال آیفون..."
                    }
                )
                updateNotification()
                if (encrypted) {
                    scope.launch {
                        delay(150)
                        bleServer.sendEncryptedJson(telephony.buildStatusJson())
                        flushPendingOrLiveCallState()
                    }
                }
            },
            onEncryptedCommand = { cmd ->
                scope.launch { handleCommand(cmd) }
            }
        )
        _state.value = _state.value.copy(pairingUri = pairingStore.buildPairingUri())
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        startForeground(NOTIF_ID, buildNotification())
        registerLiveCallListener()
        registerContentObservers()
        ensureBleRunning()

        when (intent?.action) {
            ACTION_STOP -> {
                bleServer.stop()
                _state.value = _state.value.copy(
                    isRunning = false,
                    isConnected = false,
                    isEncrypted = false,
                    lastEvent = "سرویس متوقف شد"
                )
                stopForeground(STOP_FOREGROUND_REMOVE)
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_REGENERATE_PAIRING -> {
                pairingStore.regenerateIdentity()
                bleServer.stop()
                ensureBleRunning()
                _state.value = _state.value.copy(
                    pairingUri = pairingStore.buildPairingUri(),
                    isConnected = false,
                    isEncrypted = false,
                    lastEvent = "کلید جفت‌سازی جدید ساخته شد"
                )
                updateNotification()
            }
            ACTION_INCOMING_SMS -> {
                val addr = intent.getStringExtra("address").orEmpty()
                val body = intent.getStringExtra("body").orEmpty()
                val ts = intent.getLongExtra("timestamp", System.currentTimeMillis())
                val slot = intent.getIntExtra("simSlot", 0)
                val name = telephony.resolveContactName(addr)
                val json = JSONObject()
                    .put("type", "sms_received")
                    .put("id", UUID.randomUUID().toString())
                    .put("address", addr)
                    .put("body", body)
                    .put("timestamp", ts)
                    .put("isOutgoing", false)
                    .put("simSlot", slot)
                    .put("contactName", name ?: JSONObject.NULL)
                bleServer.sendEncryptedJson(json)
                _state.value = _state.value.copy(lastEvent = "پیامک جدید از ${name ?: addr}")
            }
            ACTION_CALL_EVENT -> {
                val ev = intent.getStringExtra("event").orEmpty()
                val num = intent.getStringExtra("number").orEmpty()
                emitCallEventDeduped(ev, num)
            }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        unregisterLiveCallListener()
        unregisterContentObservers()
        audioServer.stopSession()
        bleServer.stop()
        scope.cancel()
        super.onDestroy()
    }

    private fun flushPendingOrLiveCallState() {
        val now = System.currentTimeMillis()
        val pending = pendingCallEventJson
        if (pending != null && now - pendingCallEventAtMs < 30_000L) {
            if (bleServer.sendEncryptedJson(pending)) {
                pendingCallEventJson = null
            }
            return
        }
        val activeState = telephony.readCurrentCallState() ?: return
        val fallbackNum = lastCallNumberSent?.takeIf { now - lastCallSentAtMs < 60_000L } ?: "Unknown"
        val name = if (fallbackNum != "Unknown") telephony.resolveContactName(fallbackNum) else null
        bleServer.sendEncryptedJson(
            JSONObject()
                .put("type", "call_event")
                .put("state", activeState)
                .put("number", fallbackNum)
                .put("name", name ?: JSONObject.NULL)
                .put("simSlot", 0)
                .put("timestamp", now)
        )
    }

    @Synchronized
    private fun emitCallEventDeduped(ev: String, num: String) {
        val cleanNum = num.ifBlank { "Unknown" }
        val now = System.currentTimeMillis()
        val isDuplicate = ev == lastCallStateSent &&
            (cleanNum == lastCallNumberSent || (cleanNum == "Unknown" && lastCallNumberSent != "Unknown")) &&
            (now - lastCallSentAtMs) < 3000L
        if (isDuplicate) return

        lastCallStateSent = ev
        lastCallNumberSent = cleanNum
        lastCallSentAtMs = now

        val name = if (cleanNum != "Unknown") telephony.resolveContactName(cleanNum) else null
        val json = JSONObject()
            .put("type", "call_event")
            .put("state", ev)
            .put("number", cleanNum)
            .put("name", name ?: JSONObject.NULL)
            .put("simSlot", 0)
            .put("timestamp", now)
        val delivered = bleServer.sendEncryptedJson(json)
        if (delivered) {
            pendingCallEventJson = null
        } else {
            pendingCallEventJson = json
            pendingCallEventAtMs = now
        }
        Log.i("SimBridgeCall", "emitCallEvent state=$ev num=$cleanNum delivered=$delivered")
        _state.value = _state.value.copy(lastEvent = "وضعیت تماس ($ev): ${name ?: cleanNum}")

        if (ev == "offhook") {
            val shouldStart = synchronized(audioStartLock) {
                if (audioStartingOrActive || audioServer.isSessionActive()) {
                    false
                } else {
                    audioStartingOrActive = true
                    true
                }
            }
            if (shouldStart) {
                scope.launch {
                    try {
                        val probe = audioServer.probeDaemon()
                        if (probe.daemonRunning) {
                            val info = audioServer.startSession()
                            if (info != null) {
                                bleServer.sendEncryptedJson(
                                    JSONObject()
                                        .put("type", "audio_ready")
                                        .put("host", info.host)
                                        .put("port", info.port)
                                        .put("sampleRate", 16000)
                                        .put("codec", "ima_adpcm")
                                        .put("sessionToken", info.tokenBase64)
                                )
                            } else {
                                audioStartingOrActive = false
                            }
                        } else {
                            audioStartingOrActive = false
                        }
                    } catch (_: Throwable) {
                        audioStartingOrActive = false
                    }
                }
            }
        } else if (ev == "idle" || ev == "missed") {
            synchronized(audioStartLock) {
                audioStartingOrActive = false
            }
            audioServer.stopSession()
            bleServer.sendEncryptedJson(JSONObject().put("type", "audio_stopped"))
            scheduleIncrementalCallLogSync(900L)
        }
    }

    @Suppress("DEPRECATION")
    private fun registerLiveCallListener() {
        if (ContextCompat.checkSelfPermission(this, Manifest.permission.READ_PHONE_STATE) != PackageManager.PERMISSION_GRANTED) {
            Log.w("SimBridgeCall", "READ_PHONE_STATE missing; deferring PhoneStateListener")
            return
        }
        runCatching {
            val tm = getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager ?: return
            telephonyManager = tm
            val sims = telephony.getActiveSims()
            val key = sims.joinToString(",") { "${it.subId}" }.ifEmpty { "default" }
            if (phoneStateListeners.isNotEmpty() && key == registeredListenerKey) return

            unregisterLiveCallListener()
            registeredListenerKey = key

            val targets = if (sims.isEmpty()) {
                listOf(tm)
            } else {
                listOf(tm) + sims.mapNotNull { sim -> runCatching { tm.createForSubscriptionId(sim.subId) }.getOrNull() }
            }

            targets.forEach { targetTm ->
                var prevState = TelephonyManager.CALL_STATE_IDLE
                var prevNumber: String? = null
                val listener = object : PhoneStateListener() {
                    override fun onCallStateChanged(state: Int, phoneNumber: String?) {
                        if (!phoneNumber.isNullOrBlank()) {
                            prevNumber = phoneNumber
                        }
                        val mapped = when {
                            state == TelephonyManager.CALL_STATE_RINGING -> "ringing"
                            state == TelephonyManager.CALL_STATE_OFFHOOK -> "offhook"
                            prevState == TelephonyManager.CALL_STATE_RINGING && state == TelephonyManager.CALL_STATE_IDLE -> "missed"
                            state == TelephonyManager.CALL_STATE_IDLE && prevState != TelephonyManager.CALL_STATE_IDLE -> "idle"
                            else -> null
                        }
                        val numToUse = prevNumber ?: phoneNumber ?: "Unknown"
                        if (state == TelephonyManager.CALL_STATE_IDLE) {
                            prevNumber = null
                        }
                        prevState = state
                        if (mapped != null) {
                            emitCallEventDeduped(mapped, numToUse)
                        }
                    }
                }
                targetTm.listen(listener, PhoneStateListener.LISTEN_CALL_STATE)
                phoneStateListeners.add(targetTm to listener)
            }
            Log.i("SimBridgeCall", "Registered ${phoneStateListeners.size} PhoneStateListener(s) [$key]")
        }.onFailure {
            Log.e("SimBridgeCall", "registerLiveCallListener error", it)
        }
    }

    @Suppress("DEPRECATION")
    private fun unregisterLiveCallListener() {
        phoneStateListeners.forEach { (tm, listener) ->
            runCatching { tm.listen(listener, PhoneStateListener.LISTEN_NONE) }
        }
        phoneStateListeners.clear()
        registeredListenerKey = ""
    }

    private fun registerContentObservers() {
        val mainHandler = Handler(Looper.getMainLooper())
        if (smsObserver == null &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.READ_SMS) == PackageManager.PERMISSION_GRANTED
        ) {
            val observer = object : ContentObserver(mainHandler) {
                override fun onChange(selfChange: Boolean) {
                    scheduleIncrementalSmsSync(500L)
                }
            }
            runCatching {
                contentResolver.registerContentObserver(Telephony.Sms.CONTENT_URI, true, observer)
                smsObserver = observer
            }
        }
        if (callLogObserver == null &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.READ_CALL_LOG) == PackageManager.PERMISSION_GRANTED
        ) {
            val observer = object : ContentObserver(mainHandler) {
                override fun onChange(selfChange: Boolean) {
                    scheduleIncrementalCallLogSync(800L)
                }
            }
            runCatching {
                contentResolver.registerContentObserver(CallLog.Calls.CONTENT_URI, true, observer)
                callLogObserver = observer
            }
        }
    }

    private fun unregisterContentObservers() {
        smsSyncJob?.cancel()
        callSyncJob?.cancel()
        smsObserver?.let { runCatching { contentResolver.unregisterContentObserver(it) } }
        callLogObserver?.let { runCatching { contentResolver.unregisterContentObserver(it) } }
        smsObserver = null
        callLogObserver = null
    }

    private fun scheduleIncrementalSmsSync(delayMs: Long) {
        smsSyncJob?.cancel()
        smsSyncJob = scope.launch {
            delay(delayMs)
            if (!bleServer.isEncrypted || fullSyncRunning) return@launch
            sendBatched("sms_history", telephony.readRecentSms(12), 15)
        }
    }

    private fun scheduleIncrementalCallLogSync(delayMs: Long) {
        callSyncJob?.cancel()
        callSyncJob = scope.launch {
            delay(delayMs)
            if (!bleServer.isEncrypted || fullSyncRunning) return@launch
            sendBatched("call_log_sync", telephony.readCallLogs(12), 15)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    private fun ensureBleRunning() {
        if (!_state.value.isRunning) {
            val started = bleServer.start()
            _state.value = _state.value.copy(
                isRunning = started,
                pairingUri = pairingStore.buildPairingUri(),
                lastEvent = if (started) "در انتظار اتصال آیفون..." else "بلوتوث خاموش است یا مجوز ندارد"
            )
            updateNotification()
        }
    }

    private suspend fun handleCommand(cmd: JSONObject) {
        when (cmd.optString("type")) {
            "ping" -> {
                bleServer.sendEncryptedJson(telephony.buildStatusJson())
            }
            "sync_all" -> {
                fullSyncRunning = true
                try {
                    val smsLimit = cmd.optInt("smsLimit", 80)
                    val callLimit = cmd.optInt("callLimit", 50)
                    val includeContacts = cmd.optBoolean("includeContacts", true)
                    _state.value = _state.value.copy(lastEvent = "در حال همگام‌سازی پیامک، تماس و مخاطبین...")
                    updateNotification()
                    bleServer.sendEncryptedJson(telephony.buildStatusJson())
                    sendBatched("sms_history", telephony.readRecentSms(smsLimit), 25)
                    sendBatched("call_log_sync", telephony.readCallLogs(callLimit), 25)
                    if (includeContacts) {
                        sendBatched("contacts_sync", telephony.readContacts(500), 45)
                    }
                    _state.value = _state.value.copy(lastEvent = "همگام‌سازی کامل با آیفون انجام شد")
                    updateNotification()
                } finally {
                    fullSyncRunning = false
                }
            }
            "send_sms" -> {
                val reqId = cmd.optString("reqId")
                val addr = cmd.optString("address")
                val body = cmd.optString("body")
                val slot = cmd.optInt("simSlot", 0)
                val res = telephony.sendSmsSuspend(addr, body, slot)
                val ack = JSONObject()
                    .put("type", "sms_sent_ack")
                    .put("reqId", reqId)
                    .put("ok", res.isSuccess)
                    .put("error", res.exceptionOrNull()?.localizedMessage ?: JSONObject.NULL)
                bleServer.sendEncryptedJson(ack)
                _state.value = _state.value.copy(
                    lastEvent = if (res.isSuccess) "پیامک به $addr ارسال شد" else (res.exceptionOrNull()?.localizedMessage ?: "خطا در ارسال پیامک")
                )
                if (res.isSuccess) {
                    scheduleIncrementalSmsSync(800L)
                }
            }
            "make_call" -> {
                val number = cmd.optString("number")
                val slot = cmd.optInt("simSlot", 0)
                val res = telephony.makeCall(number, slot)
                val ack = JSONObject()
                    .put("type", "call_ack")
                    .put("ok", res.isSuccess)
                    .put("error", res.exceptionOrNull()?.localizedMessage ?: JSONObject.NULL)
                bleServer.sendEncryptedJson(ack)
                _state.value = _state.value.copy(
                    lastEvent = if (res.isSuccess) "در حال شماره‌گیری $number از آیفون..." else (res.exceptionOrNull()?.localizedMessage ?: "خطا در شماره‌گیری")
                )
            }
            "reject_call" -> {
                val ok = telephony.rejectIncomingCall()
                _state.value = _state.value.copy(
                    lastEvent = if (ok) "تماس از روی آیفون قطع/رد شد" else "رد تماس پشتیبانی نشد"
                )
            }
            "answer_call" -> {
                val ok = telephony.acceptIncomingCall()
                _state.value = _state.value.copy(
                    lastEvent = if (ok) "تماس از روی آیفون پاسخ داده شد" else "پاسخ تماس پشتیبانی نشد"
                )
            }
            "probe_audio" -> {
                val st = audioServer.probeDaemon()
                bleServer.sendEncryptedJson(
                    JSONObject()
                        .put("type", "audio_capabilities")
                        .put("daemonRunning", st.daemonRunning)
                        .put("twoWaySupported", st.daemonRunning)
                        .put("listenOnlySupported", st.daemonRunning)
                        .put("detail", st.detail)
                )
            }
        }
    }

    private suspend fun sendBatched(type: String, items: List<JSONObject>, batchSize: Int) {
        if (items.isEmpty()) {
            bleServer.sendEncryptedJson(
                JSONObject().put("type", type).put("items", JSONArray()).put("done", true)
            )
            return
        }
        val chunks = items.chunked(batchSize)
        chunks.forEachIndexed { idx, batch ->
            val arr = JSONArray()
            batch.forEach { arr.put(it) }
            bleServer.sendEncryptedJson(
                JSONObject()
                    .put("type", type)
                    .put("items", arr)
                    .put("done", idx == chunks.lastIndex)
            )
            delay(15)
        }
    }

    private fun createNotificationChannel() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            val channel = NotificationChannel(
                CHANNEL_ID,
                "SimBridge Service",
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                description = "ارتباط بلوتوث رمزنگاری‌شده با آیفون"
            }
            getSystemService(NotificationManager::class.java).createNotificationChannel(channel)
        }
    }

    private fun updateNotification() {
        getSystemService(NotificationManager::class.java).notify(NOTIF_ID, buildNotification())
    }

    private fun buildNotification(): Notification {
        val openIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val stopIntent = PendingIntent.getService(
            this,
            1,
            Intent(this, SimBridgeService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val s = _state.value
        val title = when {
            s.isEncrypted -> "SimBridge متصل به آیفون (E2EE)"
            s.isConnected -> "SimBridge در حال احراز هویت..."
            s.isRunning -> "SimBridge آماده اتصال بلوتوث"
            else -> "SimBridge متوقف"
        }
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_sys_data_bluetooth)
            .setContentTitle(title)
            .setContentText(s.lastEvent)
            .setContentIntent(openIntent)
            .setOngoing(true)
            .addAction(0, "توقف", stopIntent)
            .build()
    }
}
