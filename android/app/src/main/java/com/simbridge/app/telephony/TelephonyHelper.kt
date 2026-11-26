package com.simbridge.app.telephony

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.provider.CallLog
import android.provider.ContactsContract
import android.provider.Telephony
import android.telecom.PhoneAccountHandle
import android.telecom.TelecomManager
import android.telephony.SmsManager
import android.telephony.SubscriptionManager
import android.telephony.TelephonyManager
import android.util.Log
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID
import java.util.concurrent.atomic.AtomicInteger

data class SimSlotInfo(val slot: Int, val subId: Int, val carrier: String, val number: String)

@SuppressLint("MissingPermission")
class TelephonyHelper(private val context: Context) {

    fun getBatteryInfo(): Pair<Int, Boolean> {
        val intent = context.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val level = intent?.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) ?: -1
        val scale = intent?.getIntExtra(BatteryManager.EXTRA_SCALE, 100) ?: 100
        val pct = if (level >= 0 && scale > 0) (level * 100) / scale else -1
        val status = intent?.getIntExtra(BatteryManager.EXTRA_STATUS, -1) ?: -1
        val charging = status == BatteryManager.BATTERY_STATUS_CHARGING ||
            status == BatteryManager.BATTERY_STATUS_FULL
        return pct to charging
    }

    fun getActiveSims(): List<SimSlotInfo> {
        val sm = context.getSystemService(Context.TELEPHONY_SUBSCRIPTION_SERVICE) as? SubscriptionManager
            ?: return emptyList()
        return runCatching {
            val list = sm.activeSubscriptionInfoList.orEmpty()
            list.map { info ->
                @Suppress("DEPRECATION")
                val num = info.number.orEmpty()
                SimSlotInfo(
                    slot = info.simSlotIndex,
                    subId = info.subscriptionId,
                    carrier = info.carrierName?.toString().orEmpty(),
                    number = num
                )
            }
        }.getOrDefault(emptyList())
    }

    fun buildStatusJson(): JSONObject {
        val (battery, charging) = getBatteryInfo()
        val simsArray = JSONArray()
        getActiveSims().forEach { sim ->
            simsArray.put(
                JSONObject()
                    .put("slot", sim.slot)
                    .put("carrier", sim.carrier)
                    .put("number", sim.number)
            )
        }
        return JSONObject()
            .put("type", "status")
            .put("deviceName", "${Build.MANUFACTURER} ${Build.MODEL}".trim())
            .put("battery", battery)
            .put("charging", charging)
            .put("sims", simsArray)
    }

    fun buildContactSuffixMap(): Map<String, String> {
        val map = HashMap<String, String>()
        val uri = ContactsContract.CommonDataKinds.Phone.CONTENT_URI
        val projection = arrayOf(
            ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
            ContactsContract.CommonDataKinds.Phone.NUMBER
        )
        runCatching {
            context.contentResolver.query(uri, projection, null, null, null)?.use { cursor ->
                val nameIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME)
                val numIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.NUMBER)
                while (cursor.moveToNext()) {
                    val name = cursor.getString(nameIdx)?.takeIf { it.isNotBlank() } ?: continue
                    val num = cursor.getString(numIdx).orEmpty()
                    val key = normalizeSuffix(num)
                    if (key.length >= 7) {
                        map.putIfAbsent(key, name)
                    }
                }
            }
        }
        return map
    }

    fun resolveContactName(phoneNumber: String): String? {
        val normalized = normalizeSuffix(phoneNumber)
        if (normalized.length < 7) return null
        return buildContactSuffixMap()[normalized]
    }

    fun readRecentSms(limit: Int = 80): List<JSONObject> {
        val results = mutableListOf<JSONObject>()
        val simsBySubId = getActiveSims().associateBy { it.subId }
        val contactMap = buildContactSuffixMap()
        val projection = arrayOf(
            Telephony.Sms._ID,
            Telephony.Sms.ADDRESS,
            Telephony.Sms.BODY,
            Telephony.Sms.DATE,
            Telephony.Sms.TYPE,
            Telephony.Sms.SUBSCRIPTION_ID
        )
        runCatching {
            context.contentResolver.query(
                Telephony.Sms.CONTENT_URI,
                projection,
                null,
                null,
                "${Telephony.Sms.DATE} DESC"
            )?.use { cursor ->
                val idIdx = cursor.getColumnIndex(Telephony.Sms._ID)
                val addrIdx = cursor.getColumnIndex(Telephony.Sms.ADDRESS)
                val bodyIdx = cursor.getColumnIndex(Telephony.Sms.BODY)
                val dateIdx = cursor.getColumnIndex(Telephony.Sms.DATE)
                val typeIdx = cursor.getColumnIndex(Telephony.Sms.TYPE)
                val subIdx = cursor.getColumnIndex(Telephony.Sms.SUBSCRIPTION_ID)

                while (cursor.moveToNext() && results.size < limit) {
                    val smsType = cursor.getInt(typeIdx)
                    if (smsType != Telephony.Sms.MESSAGE_TYPE_INBOX && smsType != Telephony.Sms.MESSAGE_TYPE_SENT) {
                        continue
                    }
                    val address = cursor.getString(addrIdx).orEmpty()
                    val subId = if (subIdx >= 0) cursor.getInt(subIdx) else -1
                    val slot = simsBySubId[subId]?.slot ?: 0
                    val contactName = contactMap[normalizeSuffix(address)]
                    results.add(
                        JSONObject()
                            .put("id", cursor.getString(idIdx).orEmpty())
                            .put("address", address)
                            .put("body", cursor.getString(bodyIdx).orEmpty())
                            .put("timestamp", cursor.getLong(dateIdx))
                            .put("isOutgoing", smsType == Telephony.Sms.MESSAGE_TYPE_SENT)
                            .put("simSlot", slot)
                            .put("contactName", contactName ?: JSONObject.NULL)
                    )
                }
            }
        }
        return results
    }

    fun readContacts(limit: Int = 500): List<JSONObject> {
        val grouped = LinkedHashMap<String, Pair<String, MutableSet<String>>>()
        val projection = arrayOf(
            ContactsContract.CommonDataKinds.Phone.CONTACT_ID,
            ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME,
            ContactsContract.CommonDataKinds.Phone.NUMBER
        )
        runCatching {
            context.contentResolver.query(
                ContactsContract.CommonDataKinds.Phone.CONTENT_URI,
                projection,
                null,
                null,
                "${ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME} ASC"
            )?.use { cursor ->
                val idIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.CONTACT_ID)
                val nameIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.DISPLAY_NAME)
                val numIdx = cursor.getColumnIndex(ContactsContract.CommonDataKinds.Phone.NUMBER)
                while (cursor.moveToNext() && grouped.size < limit) {
                    val cid = cursor.getString(idIdx).orEmpty()
                    val name = cursor.getString(nameIdx).orEmpty()
                    val num = cursor.getString(numIdx).orEmpty().trim()
                    if (num.isBlank()) continue
                    val entry = grouped.getOrPut(cid) { name to linkedSetOf() }
                    entry.second.add(num)
                }
            }
        }
        return grouped.entries.map { (cid, pair) ->
            JSONObject()
                .put("id", cid)
                .put("name", pair.first)
                .put("phones", JSONArray(pair.second.toList()))
        }
    }

    fun readCallLogs(limit: Int = 50): List<JSONObject> {
        val results = mutableListOf<JSONObject>()
        val contactMap = buildContactSuffixMap()
        val projection = arrayOf(
            CallLog.Calls._ID,
            CallLog.Calls.NUMBER,
            CallLog.Calls.CACHED_NAME,
            CallLog.Calls.TYPE,
            CallLog.Calls.DATE,
            CallLog.Calls.DURATION
        )
        runCatching {
            context.contentResolver.query(
                CallLog.Calls.CONTENT_URI,
                projection,
                null,
                null,
                "${CallLog.Calls.DATE} DESC"
            )?.use { cursor ->
                val idIdx = cursor.getColumnIndex(CallLog.Calls._ID)
                val numIdx = cursor.getColumnIndex(CallLog.Calls.NUMBER)
                val nameIdx = cursor.getColumnIndex(CallLog.Calls.CACHED_NAME)
                val typeIdx = cursor.getColumnIndex(CallLog.Calls.TYPE)
                val dateIdx = cursor.getColumnIndex(CallLog.Calls.DATE)
                val durIdx = cursor.getColumnIndex(CallLog.Calls.DURATION)
                while (cursor.moveToNext() && results.size < limit) {
                    val num = cursor.getString(numIdx).orEmpty()
                    val cachedName = cursor.getString(nameIdx)?.takeIf { it.isNotBlank() }
                        ?: contactMap[normalizeSuffix(num)]
                    val typeStr = when (cursor.getInt(typeIdx)) {
                        CallLog.Calls.INCOMING_TYPE -> "incoming"
                        CallLog.Calls.OUTGOING_TYPE -> "outgoing"
                        CallLog.Calls.MISSED_TYPE -> "missed"
                        CallLog.Calls.REJECTED_TYPE -> "rejected"
                        else -> "other"
                    }
                    results.add(
                        JSONObject()
                            .put("id", cursor.getString(idIdx).orEmpty())
                            .put("number", num)
                            .put("name", cachedName ?: JSONObject.NULL)
                            .put("callType", typeStr)
                            .put("timestamp", cursor.getLong(dateIdx))
                            .put("duration", cursor.getLong(durIdx))
                            .put("simSlot", 0)
                    )
                }
            }
        }
        return results
    }

    suspend fun sendSmsSuspend(address: String, body: String, simSlot: Int): Result<Unit> {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.SEND_SMS) != PackageManager.PERMISSION_GRANTED) {
            return Result.failure(IllegalStateException("مجوز SEND_SMS روی اندروید داده نشده است"))
        }
        val cleanAddress = normalizeDialNumber(address)
        if (cleanAddress.isBlank() || body.isBlank()) {
            return Result.failure(IllegalArgumentException("شماره یا متن پیامک نامعتبر است"))
        }

        val activeSims = getActiveSims()
        val chosenSubId = (activeSims.firstOrNull { it.slot == simSlot } ?: activeSims.firstOrNull())?.subId
        val validSubId = chosenSubId?.takeIf { it != SubscriptionManager.INVALID_SUBSCRIPTION_ID }
        val smsManager = getSmsManager(validSubId)
        val parts = smsManager.divideMessage(body)
        if (parts.isNullOrEmpty()) {
            return Result.failure(IllegalStateException("متن پیامک قابل بخش‌بندی نیست"))
        }

        val token = UUID.randomUUID().toString()
        val action = "com.simbridge.app.SMS_SENT.$token"
        val remaining = AtomicInteger(parts.size)
        val firstError = AtomicInteger(Activity.RESULT_OK)
        val done = CompletableDeferred<Result<Unit>>()

        val receiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context?, intent: Intent?) {
                val code = resultCode
                if (code != Activity.RESULT_OK) {
                    firstError.compareAndSet(Activity.RESULT_OK, code)
                }
                if (remaining.decrementAndGet() <= 0 && !done.isCompleted) {
                    val errCode = firstError.get()
                    if (errCode == Activity.RESULT_OK) {
                        done.complete(Result.success(Unit))
                    } else {
                        done.complete(Result.failure(IllegalStateException(describeSmsError(errCode))))
                    }
                }
            }
        }

        val filter = IntentFilter(action)
        ContextCompat.registerReceiver(context, receiver, filter, ContextCompat.RECEIVER_EXPORTED)

        return try {
            val sendRes = runCatching {
                val sentIntents = ArrayList<PendingIntent>(parts.size)
                for (idx in parts.indices) {
                    val sentIntent = PendingIntent.getBroadcast(
                        context,
                        (token.hashCode() and 0x7FFFFF) + idx,
                        Intent(action),
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                    )
                    sentIntents.add(sentIntent)
                }
                Log.i("SimBridgeSMS", "Sending SMS to $cleanAddress subId=$validSubId parts=${parts.size}")
                if (parts.size > 1) {
                    smsManager.sendMultipartTextMessage(cleanAddress, null, parts, sentIntents, null)
                } else {
                    smsManager.sendTextMessage(cleanAddress, null, body, sentIntents[0], null)
                }
            }
            if (sendRes.isFailure) {
                return Result.failure(sendRes.exceptionOrNull() ?: IllegalStateException("خطا در ارسال پیامک"))
            }
            withTimeoutOrNull(15_000L) { done.await() }
                ?: Result.failure(IllegalStateException("پاسخی از مودم اندروید برای ارسال پیامک دریافت نشد"))
        } finally {
            runCatching { context.unregisterReceiver(receiver) }
        }
    }

    fun makeCall(number: String, simSlot: Int): Result<Unit> {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.CALL_PHONE) != PackageManager.PERMISSION_GRANTED) {
            return Result.failure(IllegalStateException("مجوز CALL_PHONE روی اندروید داده نشده است"))
        }
        val cleanNumber = normalizeDialNumber(number)
        if (cleanNumber.isBlank()) {
            return Result.failure(IllegalArgumentException("شماره تلفن نامعتبر است"))
        }

        return runCatching {
            val uri = Uri.fromParts("tel", cleanNumber, null)
            val telecom = context.getSystemService(Context.TELECOM_SERVICE) as? TelecomManager
            val extras = Bundle()
            if (telecom != null) {
                val handle = findPhoneAccountForSlot(telecom, simSlot)
                if (handle != null) {
                    extras.putParcelable(TelecomManager.EXTRA_PHONE_ACCOUNT_HANDLE, handle)
                }
                telecom.placeCall(uri, extras)
                Log.i("SimBridgeCall", "TelecomManager.placeCall invoked for $cleanNumber slot=$simSlot handle=${handle?.id}")
            } else {
                val intent = Intent(Intent.ACTION_CALL, uri).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
                context.startActivity(intent)
            }
            Unit
        }.recoverCatching { err ->
            Log.w("SimBridgeCall", "placeCall failed, trying ACTION_CALL fallback: ${err.message}")
            val intent = Intent(Intent.ACTION_CALL, Uri.fromParts("tel", cleanNumber, null)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(intent)
        }
    }

    fun readCurrentCallState(): String? {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.READ_PHONE_STATE) != PackageManager.PERMISSION_GRANTED) {
            return null
        }
        val tm = context.getSystemService(Context.TELEPHONY_SERVICE) as? TelephonyManager ?: return null
        val sims = getActiveSims()
        val states = mutableListOf(tm.callState)
        for (sim in sims) {
            runCatching { states += tm.createForSubscriptionId(sim.subId).callState }
        }
        return when {
            states.any { it == TelephonyManager.CALL_STATE_RINGING } -> "ringing"
            states.any { it == TelephonyManager.CALL_STATE_OFFHOOK } -> "offhook"
            else -> null
        }
    }

    private fun findPhoneAccountForSlot(telecom: TelecomManager, simSlot: Int): PhoneAccountHandle? {
        val accounts = runCatching { telecom.callCapablePhoneAccounts }.getOrDefault(emptyList())
        if (accounts.isEmpty()) return null
        val targetSubId = getActiveSims().firstOrNull { it.slot == simSlot }?.subId
        if (targetSubId != null) {
            accounts.firstOrNull { it.id.contains(targetSubId.toString()) }?.let { return it }
        }
        return accounts.getOrNull(simSlot) ?: accounts.firstOrNull()
    }

    private fun describeSmsError(code: Int): String = when (code) {
        SmsManager.RESULT_ERROR_GENERIC_FAILURE -> "ارسال پیامک توسط سیستم یا اپراتور رد شد (GENERIC_FAILURE)"
        SmsManager.RESULT_ERROR_RADIO_OFF -> "آنتن یا رادیو موبایل خاموش است"
        SmsManager.RESULT_ERROR_NULL_PDU -> "خطای فرمت پیامک (NULL_PDU)"
        SmsManager.RESULT_ERROR_NO_SERVICE -> "سرویس شبکه موبایل در دسترس نیست"
        SmsManager.RESULT_ERROR_LIMIT_EXCEEDED -> "محدودیت ارسال پیامک در اندروید فعال شده است"
        else -> "خطای ارسال پیامک (کد $code)"
    }

    fun normalizeDialNumber(input: String): String {
        val sb = StringBuilder(input.length)
        for (ch in input) {
            when (ch) {
                '۰', '٠' -> sb.append('0')
                '۱', '١' -> sb.append('1')
                '۲', '٢' -> sb.append('2')
                '۳', '٣' -> sb.append('3')
                '۴', '٤' -> sb.append('4')
                '۵', '٥' -> sb.append('5')
                '۶', '٦' -> sb.append('6')
                '۷', '٧' -> sb.append('7')
                '۸', '٨' -> sb.append('8')
                '۹', '٩' -> sb.append('9')
                in '0'..'9', '+', '*', '#' -> sb.append(ch)
            }
        }
        return sb.toString()
    }

    fun rejectIncomingCall(): Boolean {
        val tm = context.getSystemService(Context.TELECOM_SERVICE) as? TelecomManager ?: return false
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            @Suppress("DEPRECATION")
            runCatching { tm.endCall() }.getOrDefault(false)
        } else {
            false
        }
    }

    fun acceptIncomingCall(): Boolean {
        val tm = context.getSystemService(Context.TELECOM_SERVICE) as? TelecomManager ?: return false
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            @Suppress("DEPRECATION")
            runCatching {
                tm.acceptRingingCall()
                true
            }.getOrDefault(false)
        } else {
            false
        }
    }

    private fun getSmsManager(subId: Int?): SmsManager {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val base = context.getSystemService(SmsManager::class.java)
            if (subId != null) base.createForSubscriptionId(subId) else base
        } else {
            @Suppress("DEPRECATION")
            if (subId != null) SmsManager.getSmsManagerForSubscriptionId(subId) else SmsManager.getDefault()
        }
    }

    private fun normalizeSuffix(phone: String): String {
        val digits = normalizeDialNumber(phone).filter { it.isDigit() }
        return if (digits.length > 10) digits.takeLast(10) else digits
    }
}
