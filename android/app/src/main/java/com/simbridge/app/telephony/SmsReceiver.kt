package com.simbridge.app.telephony

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.provider.Telephony
import com.simbridge.app.service.SimBridgeService

class SmsReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != Telephony.Sms.Intents.SMS_RECEIVED_ACTION) return
        val messages = Telephony.Sms.Intents.getMessagesFromIntent(intent)
        if (messages.isNullOrEmpty()) return

        val grouped = LinkedHashMap<String, StringBuilder>()
        var timestamp = System.currentTimeMillis()
        for (msg in messages) {
            val addr = msg.displayOriginatingAddress ?: msg.originatingAddress ?: continue
            timestamp = msg.timestampMillis
            grouped.getOrPut(addr) { StringBuilder() }.append(msg.displayMessageBody ?: msg.messageBody ?: "")
        }

        val slot = intent.getIntExtra("slot", intent.getIntExtra("simId", 0))
        grouped.forEach { (address, bodyBuilder) ->
            SimBridgeService.notifyIncomingSms(
                context = context,
                address = address,
                body = bodyBuilder.toString(),
                timestamp = timestamp,
                simSlot = slot
            )
        }
    }
}
