package com.simbridge.app.telephony

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.telephony.TelephonyManager
import com.simbridge.app.service.SimBridgeService

class PhoneStateReceiver : BroadcastReceiver() {

    companion object {
        private var lastState = TelephonyManager.CALL_STATE_IDLE
        private var activeNumber: String? = null
    }

    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != TelephonyManager.ACTION_PHONE_STATE_CHANGED) return
        val stateStr = intent.getStringExtra(TelephonyManager.EXTRA_STATE) ?: return
        @Suppress("DEPRECATION")
        val incomingNumber = intent.getStringExtra(TelephonyManager.EXTRA_INCOMING_NUMBER)
        if (!incomingNumber.isNullOrBlank()) {
            activeNumber = incomingNumber
        }

        val newState = when (stateStr) {
            TelephonyManager.EXTRA_STATE_RINGING -> TelephonyManager.CALL_STATE_RINGING
            TelephonyManager.EXTRA_STATE_OFFHOOK -> TelephonyManager.CALL_STATE_OFFHOOK
            else -> TelephonyManager.CALL_STATE_IDLE
        }

        if (newState == lastState) {
            if (newState == TelephonyManager.CALL_STATE_RINGING &&
                !incomingNumber.isNullOrBlank() &&
                incomingNumber != activeNumber
            ) {
                activeNumber = incomingNumber
                SimBridgeService.notifyCallEvent(context, "ringing", incomingNumber)
            }
            return
        }

        val mappedEvent = when {
            newState == TelephonyManager.CALL_STATE_RINGING -> "ringing"
            newState == TelephonyManager.CALL_STATE_OFFHOOK -> "offhook"
            lastState == TelephonyManager.CALL_STATE_RINGING && newState == TelephonyManager.CALL_STATE_IDLE -> "missed"
            else -> "idle"
        }

        val numberToSend = activeNumber ?: "Unknown"
        if (newState == TelephonyManager.CALL_STATE_IDLE) {
            activeNumber = null
        }
        lastState = newState

        SimBridgeService.notifyCallEvent(context, mappedEvent, numberToSend)
    }
}
