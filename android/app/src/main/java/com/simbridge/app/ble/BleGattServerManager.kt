package com.simbridge.app.ble

import android.annotation.SuppressLint
import android.bluetooth.BluetoothAdapter
import android.bluetooth.BluetoothDevice
import android.bluetooth.BluetoothGatt
import android.bluetooth.BluetoothGattCharacteristic
import android.bluetooth.BluetoothGattDescriptor
import android.bluetooth.BluetoothGattServer
import android.bluetooth.BluetoothGattServerCallback
import android.bluetooth.BluetoothGattService
import android.bluetooth.BluetoothManager
import android.bluetooth.BluetoothProfile
import android.bluetooth.le.AdvertiseCallback
import android.bluetooth.le.AdvertiseData
import android.bluetooth.le.AdvertiseSettings
import android.bluetooth.le.BluetoothLeAdvertiser
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelUuid
import android.util.Log
import com.simbridge.app.crypto.CryptoSession
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.util.UUID
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

@SuppressLint("MissingPermission")
class BleGattServerManager(
    private val context: Context,
    private val pskProvider: () -> ByteArray,
    private val onConnectionStateChanged: (connected: Boolean, encrypted: Boolean, deviceAddress: String?, mtu: Int) -> Unit,
    private val onEncryptedCommand: (JSONObject) -> Unit
) {
    companion object {
        private const val TAG = "SimBridgeBLE"
        val SERVICE_UUID: UUID = UUID.fromString("A17E1100-5A4D-4B8F-9C21-102030405001")
        val RX_CHAR_UUID: UUID = UUID.fromString("A17E1101-5A4D-4B8F-9C21-102030405001")
        val TX_CHAR_UUID: UUID = UUID.fromString("A17E1102-5A4D-4B8F-9C21-102030405001")
        val CCCD_UUID: UUID = UUID.fromString("00002902-0000-1000-8000-00805f9b34fb")
    }

    private val bluetoothManager = context.getSystemService(Context.BLUETOOTH_SERVICE) as BluetoothManager
    private val adapter: BluetoothAdapter? = bluetoothManager.adapter
    private var advertiser: BluetoothLeAdvertiser? = null
    private var gattServer: BluetoothGattServer? = null
    private var txCharacteristic: BluetoothGattCharacteristic? = null

    private var connectedDevice: BluetoothDevice? = null
    private var notificationsEnabled = false
    private var negotiatedMtu = 23
    private var session: CryptoSession? = null
    private val reassembler = ChunkReassembler()
    private val msgIdGen = AtomicInteger(1)

    private val txQueue = ConcurrentLinkedQueue<ByteArray>()
    private val txInFlight = AtomicBoolean(false)
    private val txLock = Any()
    @Volatile
    private var lastTxStartMs: Long = 0L
    private val mainHandler = Handler(Looper.getMainLooper())
    private val txWatchdogRunnable = Runnable {
        if (txInFlight.compareAndSet(true, false)) {
            Log.w(TAG, "Scheduled TX watchdog recovered stalled frame")
            drainTxQueue()
        }
    }
    private var preparedWriteBuf = ByteArrayOutputStream()
    private var advertiseRunning = false

    val isConnected: Boolean get() = connectedDevice != null
    val isEncrypted: Boolean get() = session?.isReady == true

    private val advertiseCallback = object : AdvertiseCallback() {
        override fun onStartSuccess(settingsInEffect: AdvertiseSettings?) {
            Log.i(TAG, "BLE Advertising started")
        }

        override fun onStartFailure(errorCode: Int) {
            Log.e(TAG, "BLE Advertising failed: $errorCode")
        }
    }

    private val gattCallback = object : BluetoothGattServerCallback() {
        override fun onConnectionStateChange(device: BluetoothDevice, status: Int, newState: Int) {
            if (newState == BluetoothProfile.STATE_CONNECTED) {
                Log.i(TAG, "Connected: ${device.address}")
                connectedDevice = device
                notificationsEnabled = false
                negotiatedMtu = 23
                session = CryptoSession(pskProvider())
                reassembler.reset()
                txQueue.clear()
                txInFlight.set(false)
                onConnectionStateChanged(true, false, device.address, negotiatedMtu)
            } else if (newState == BluetoothProfile.STATE_DISCONNECTED) {
                Log.i(TAG, "Disconnected: ${device.address}")
                mainHandler.removeCallbacks(txWatchdogRunnable)
                if (connectedDevice?.address == device.address) {
                    connectedDevice = null
                    notificationsEnabled = false
                    session = null
                    reassembler.reset()
                    preparedWriteBuf.reset()
                    txQueue.clear()
                    txInFlight.set(false)
                    onConnectionStateChanged(false, false, null, 23)
                }
                mainHandler.post { restartAdvertising() }
            }
        }

        override fun onMtuChanged(device: BluetoothDevice, mtu: Int) {
            Log.i(TAG, "MTU changed to $mtu")
            negotiatedMtu = mtu
            onConnectionStateChanged(connectedDevice != null, isEncrypted, connectedDevice?.address, mtu)
        }

        override fun onDescriptorWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            descriptor: BluetoothGattDescriptor,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?
        ) {
            if (descriptor.uuid == CCCD_UUID) {
                notificationsEnabled = value?.contentEquals(BluetoothGattDescriptor.ENABLE_NOTIFICATION_VALUE) == true
                Log.i(TAG, "CCCD notificationsEnabled=$notificationsEnabled")
                if (responseNeeded) {
                    gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, value)
                }
            } else if (responseNeeded) {
                gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_FAILURE, 0, null)
            }
        }

        override fun onCharacteristicWriteRequest(
            device: BluetoothDevice,
            requestId: Int,
            characteristic: BluetoothGattCharacteristic,
            preparedWrite: Boolean,
            responseNeeded: Boolean,
            offset: Int,
            value: ByteArray?
        ) {
            if (responseNeeded) {
                gattServer?.sendResponse(
                    device,
                    requestId,
                    BluetoothGatt.GATT_SUCCESS,
                    if (preparedWrite) offset else 0,
                    if (preparedWrite) value else null
                )
            }
            if (characteristic.uuid != RX_CHAR_UUID || value == null) return

            if (preparedWrite) {
                if (offset == 0) preparedWriteBuf.reset()
                preparedWriteBuf.write(value)
                return
            }

            Log.i(TAG, "RX write len=${value.size}")
            val assembled = reassembler.feed(value) ?: return
            handleEnvelope(assembled)
        }

        override fun onExecuteWrite(device: BluetoothDevice, requestId: Int, execute: Boolean) {
            gattServer?.sendResponse(device, requestId, BluetoothGatt.GATT_SUCCESS, 0, null)
            if (execute) {
                val bytes = preparedWriteBuf.toByteArray()
                preparedWriteBuf.reset()
                if (bytes.isNotEmpty()) {
                    val assembled = reassembler.feed(bytes) ?: return
                    handleEnvelope(assembled)
                }
            } else {
                preparedWriteBuf.reset()
            }
        }

        override fun onNotificationSent(device: BluetoothDevice, status: Int) {
            mainHandler.removeCallbacks(txWatchdogRunnable)
            txInFlight.set(false)
            drainTxQueue()
        }
    }

    fun start(): Boolean {
        val btAdapter = adapter ?: return false
        if (!btAdapter.isEnabled) return false

        stop()

        gattServer = bluetoothManager.openGattServer(context, gattCallback)?.also { server ->
            val service = BluetoothGattService(SERVICE_UUID, BluetoothGattService.SERVICE_TYPE_PRIMARY)

            val rxChar = BluetoothGattCharacteristic(
                RX_CHAR_UUID,
                BluetoothGattCharacteristic.PROPERTY_WRITE or BluetoothGattCharacteristic.PROPERTY_WRITE_NO_RESPONSE,
                BluetoothGattCharacteristic.PERMISSION_WRITE
            )

            val txChar = BluetoothGattCharacteristic(
                TX_CHAR_UUID,
                BluetoothGattCharacteristic.PROPERTY_NOTIFY,
                BluetoothGattCharacteristic.PERMISSION_READ
            )
            val cccd = BluetoothGattDescriptor(
                CCCD_UUID,
                BluetoothGattDescriptor.PERMISSION_READ or BluetoothGattDescriptor.PERMISSION_WRITE
            )
            txChar.addDescriptor(cccd)
            txCharacteristic = txChar

            service.addCharacteristic(rxChar)
            service.addCharacteristic(txChar)
            server.addService(service)
        } ?: return false

        advertiser = btAdapter.bluetoothLeAdvertiser
        restartAdvertising()
        return true
    }

    private fun restartAdvertising() {
        val btAdapter = adapter ?: return
        if (!btAdapter.isEnabled || gattServer == null) return
        val adv = advertiser ?: btAdapter.bluetoothLeAdvertiser?.also { advertiser = it } ?: return
        runCatching { adv.stopAdvertising(advertiseCallback) }

        val settings = AdvertiseSettings.Builder()
            .setAdvertiseMode(AdvertiseSettings.ADVERTISE_MODE_BALANCED)
            .setConnectable(true)
            .setTimeout(0)
            .setTxPowerLevel(AdvertiseSettings.ADVERTISE_TX_POWER_MEDIUM)
            .build()

        val data = AdvertiseData.Builder()
            .setIncludeDeviceName(false)
            .addServiceUuid(ParcelUuid(SERVICE_UUID))
            .build()

        val scanResp = AdvertiseData.Builder()
            .setIncludeDeviceName(true)
            .build()

        runCatching {
            adv.startAdvertising(settings, data, scanResp, advertiseCallback)
            advertiseRunning = true
        }.onFailure {
            Log.e(TAG, "restartAdvertising failed", it)
        }
    }

    fun stop() {
        mainHandler.removeCallbacks(txWatchdogRunnable)
        advertiseRunning = false
        runCatching { advertiser?.stopAdvertising(advertiseCallback) }
        runCatching { gattServer?.close() }
        advertiser = null
        gattServer = null
        txCharacteristic = null
        connectedDevice = null
        notificationsEnabled = false
        session = null
        preparedWriteBuf.reset()
        txQueue.clear()
        txInFlight.set(false)
    }

    fun sendEncryptedJson(json: JSONObject): Boolean {
        synchronized(txLock) {
            val s = session ?: return false
            if (!s.isReady || connectedDevice == null || !notificationsEnabled) return false
            val encrypted = s.encrypt(json.toString().toByteArray(Charsets.UTF_8)) ?: return false
            enqueuePayloadLocked(encrypted)
            return true
        }
    }

    private fun handleEnvelope(packet: ByteArray) {
        if (packet.isEmpty()) return
        val s = session ?: return

        when (packet[0]) {
            CryptoSession.TYPE_CLIENT_HELLO -> {
                val serverHello = s.processClientHello(packet)
                if (serverHello == null) {
                    Log.w(TAG, "CLIENT_HELLO verification failed")
                    return
                }
                Log.i(TAG, "CLIENT_HELLO verified; sending SERVER_HELLO")
                synchronized(txLock) {
                    enqueuePayloadLocked(serverHello)
                }
                onConnectionStateChanged(true, true, connectedDevice?.address, negotiatedMtu)
            }
            CryptoSession.TYPE_ENCRYPTED_DATA -> {
                val plain = s.decrypt(packet) ?: run {
                    Log.w(TAG, "Decrypt failed or replay detected")
                    return
                }
                runCatching {
                    val json = JSONObject(String(plain, Charsets.UTF_8))
                    Log.i(TAG, "Received cmd: ${json.optString("type")}")
                    onEncryptedCommand(json)
                }.onFailure {
                    Log.e(TAG, "Invalid JSON payload", it)
                }
            }
        }
    }

    private fun enqueuePayloadLocked(payload: ByteArray) {
        val maxFramePayload = (negotiatedMtu - 7).coerceAtLeast(16)
        val msgId = msgIdGen.getAndIncrement() and 0xFFFF
        val frames = ChunkFramer.chunk(msgId, payload, maxFramePayload)
        txQueue.addAll(frames)
        drainTxQueue()
    }

    private fun drainTxQueue() {
        val device = connectedDevice ?: return
        val server = gattServer ?: return
        val txChar = txCharacteristic ?: return
        if (!notificationsEnabled) return

        // Watchdog: recover if a BLE stack callback is lost on Huawei EMUI
        if (txInFlight.get() && System.currentTimeMillis() - lastTxStartMs > 450L) {
            Log.w(TAG, "TX watchdog reset stale txInFlight")
            txInFlight.set(false)
        }
        if (!txInFlight.compareAndSet(false, true)) return

        val next = txQueue.poll()
        if (next == null) {
            mainHandler.removeCallbacks(txWatchdogRunnable)
            txInFlight.set(false)
            return
        }
        lastTxStartMs = System.currentTimeMillis()

        val ok = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            server.notifyCharacteristicChanged(device, txChar, false, next) == BluetoothStatusCodesCompat.SUCCESS
        } else {
            @Suppress("DEPRECATION")
            txChar.value = next
            @Suppress("DEPRECATION")
            server.notifyCharacteristicChanged(device, txChar, false)
        }

        if (!ok) {
            Log.w(TAG, "notifyCharacteristicChanged failed")
            mainHandler.removeCallbacks(txWatchdogRunnable)
            txInFlight.set(false)
        } else {
            mainHandler.removeCallbacks(txWatchdogRunnable)
            mainHandler.postDelayed(txWatchdogRunnable, 450L)
        }
    }

    private object BluetoothStatusCodesCompat {
        const val SUCCESS = 0
    }
}
