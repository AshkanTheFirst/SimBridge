package com.simbridge.app.audio

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.util.Base64
import android.util.Log
import androidx.core.content.ContextCompat
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.Inet4Address
import java.net.NetworkInterface
import java.net.ServerSocket
import java.net.Socket
import java.nio.ByteBuffer
import java.security.SecureRandom
import java.util.concurrent.atomic.AtomicBoolean
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

data class AudioSessionInfo(
    val host: String,
    val port: Int,
    val tokenBase64: String
)

data class AudioDaemonStatus(
    val daemonRunning: Boolean,
    val detail: String
)

/**
 * Bridges encrypted Wi-Fi TCP audio frames from iOS to either CallAudioShellDaemon (if capable)
 * or an in-app speakerphone AudioRecord/AudioTrack bridge using RECORD_AUDIO permission.
 */
class WiFiAudioServer(
    private val context: Context,
    private val onStatusLog: (String) -> Unit
) {
    companion object {
        private const val TAG = "SimBridgeAudio"
        private const val SAMPLE_RATE = 16000
        private const val FRAME_SAMPLES = 320
        private const val DIR_C2S: Byte = 0x01
        private const val DIR_S2C: Byte = 0x02
    }

    private val active = AtomicBoolean(false)
    private var serverSocket: ServerSocket? = null
    private var iosSocket: Socket? = null
    private var daemonSocket: Socket? = null
    private var inAppRecord: AudioRecord? = null
    private var inAppTrack: AudioTrack? = null
    private var savedSpeakerphone: Boolean? = null
    private var savedVoiceVolume: Int? = null

    fun isSessionActive(): Boolean = active.get()

    fun probeDaemon(): AudioDaemonStatus {
        val daemonProbe = probeShellDaemonOnly()
        if (daemonProbe != null && !daemonProbe.startsWith("NONE|")) {
            return AudioDaemonStatus(true, "ADB: $daemonProbe")
        }
        val inAppLabel = probeInAppAudioLabel()
        if (inAppLabel != null) {
            return AudioDaemonStatus(true, "داخلی ($inAppLabel | اسپیکرفون)")
        }
        if (daemonProbe != null) {
            return AudioDaemonStatus(false, "سرویس صوتی آماده نیست ($daemonProbe)")
        }
        return AudioDaemonStatus(false, "مجوز میکروفون (RECORD_AUDIO) داده نشده است")
    }

    private fun probeShellDaemonOnly(): String? {
        return runCatching {
            Socket("127.0.0.1", CallAudioShellDaemon.PORT).use { sock ->
                sock.soTimeout = 1500
                val out = DataOutputStream(sock.getOutputStream())
                val inp = DataInputStream(sock.getInputStream())
                val cmd = "PROBE".toByteArray(Charsets.UTF_8)
                out.writeByte(0x01)
                out.writeInt(cmd.size)
                out.write(cmd)
                out.flush()

                val respType = inp.readByte()
                val respLen = inp.readInt()
                val buf = ByteArray(respLen.coerceIn(0, 4096))
                inp.readFully(buf)
                if (respType.toInt() == 0x04) String(buf, Charsets.UTF_8) else null
            }
        }.getOrNull()
    }

    private fun probeInAppAudioLabel(): String? {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            return null
        }
        val (rec, label) = createBestInAppAudioRecord()
        runCatching { rec?.release() }
        return if (rec != null) label else null
    }

    fun startSession(): AudioSessionInfo? {
        stopSession()
        val host = findLocalWifiIpv4() ?: return null
        val keyBytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
        val keySpec = SecretKeySpec(keyBytes, "AES")

        val srv = runCatching { ServerSocket(0) }.getOrNull() ?: return null
        serverSocket = srv
        active.set(true)

        val daemonProbe = probeShellDaemonOnly()
        val useShellDaemon = daemonProbe != null && !daemonProbe.startsWith("NONE|")
        Log.i(TAG, "Starting WiFi audio session host=$host port=${srv.localPort} useShellDaemon=$useShellDaemon")

        Thread {
            try {
                srv.soTimeout = 30000
                val client = srv.accept()
                client.tcpNoDelay = true
                iosSocket = client
                if (useShellDaemon) {
                    relayViaShellDaemon(client, keySpec)
                } else {
                    relayInAppSpeakerphone(client, keySpec)
                }
            } catch (t: Throwable) {
                if (active.get()) {
                    Log.w(TAG, "Audio relay error: ${t.localizedMessage}")
                    onStatusLog("خطا در نشست صوتی وای‌فای: ${t.localizedMessage}")
                }
            } finally {
                stopSession()
            }
        }.start()

        return AudioSessionInfo(
            host = host,
            port = srv.localPort,
            tokenBase64 = Base64.encodeToString(keyBytes, Base64.NO_WRAP)
        )
    }

    fun stopSession() {
        active.set(false)
        runCatching { inAppRecord?.stop() }
        runCatching { inAppRecord?.release() }
        runCatching { inAppTrack?.stop() }
        runCatching { inAppTrack?.release() }
        inAppRecord = null
        inAppTrack = null

        val am = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        savedSpeakerphone?.let { prev ->
            runCatching {
                @Suppress("DEPRECATION")
                am?.isSpeakerphoneOn = prev
            }
            savedSpeakerphone = null
        }
        savedVoiceVolume?.let { prevVol ->
            runCatching {
                am?.setStreamVolume(AudioManager.STREAM_VOICE_CALL, prevVol, 0)
            }
            savedVoiceVolume = null
        }

        runCatching { daemonSocket?.close() }
        runCatching { iosSocket?.close() }
        runCatching { serverSocket?.close() }
        daemonSocket = null
        iosSocket = null
        serverSocket = null
    }

    private fun relayInAppSpeakerphone(iosSock: Socket, key: SecretKeySpec) {
        val am = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
        if (am != null) {
            if (savedSpeakerphone == null) {
                @Suppress("DEPRECATION")
                savedSpeakerphone = am.isSpeakerphoneOn
            }
            if (savedVoiceVolume == null) {
                savedVoiceVolume = am.getStreamVolume(AudioManager.STREAM_VOICE_CALL)
                val maxVol = am.getStreamMaxVolume(AudioManager.STREAM_VOICE_CALL)
                runCatching { am.setStreamVolume(AudioManager.STREAM_VOICE_CALL, maxVol, 0) }
            }
            @Suppress("DEPRECATION")
            am.isSpeakerphoneOn = true
        }

        val (rec, recLabel) = createBestInAppAudioRecord()
        val trk = createInAppAudioTrack()
        inAppRecord = rec
        inAppTrack = trk
        Log.i(TAG, "In-app speakerphone audio started: rec=$recLabel trk=${trk != null}")

        // Telecom dialer UI may reset speakerphone slightly after offhook starts; keep enforcing speaker route
        val speakerKeeper = Thread {
            while (active.get()) {
                runCatching {
                    @Suppress("DEPRECATION")
                    if (am != null && !am.isSpeakerphoneOn) {
                        am.isSpeakerphoneOn = true
                        Log.i(TAG, "Re-enforced speakerphone=true")
                    }
                }
                runCatching { Thread.sleep(500) }
            }
        }.also { it.start() }

        val iOut = DataOutputStream(iosSock.getOutputStream())
        val iIn = DataInputStream(iosSock.getInputStream())

        runCatching { trk?.play() }

        var downlinkPackets = 0L
        var uplinkPackets = 0L

        val downlinkThread = if (rec != null) {
            Thread {
                val buf = ShortArray(FRAME_SAMPLES)
                var txCounter = 0L
                try {
                    rec.startRecording()
                    while (active.get()) {
                        val read = rec.read(buf, 0, buf.size)
                        if (read > 0) {
                            val slice = if (read == buf.size) buf else buf.copyOf(read)
                            val adpcm = ImaAdpcm.encode(slice, slice.size)
                            txCounter += 1L
                            val enc = gcmEncrypt(key, DIR_S2C, txCounter, adpcm)
                            synchronized(iOut) {
                                iOut.writeShort(enc.size)
                                iOut.write(enc)
                                iOut.flush()
                            }
                            downlinkPackets += 1L
                        }
                    }
                } catch (_: Throwable) {
                }
            }.also { it.start() }
        } else {
            null
        }

        try {
            var lastRxCounter = 0L
            while (active.get()) {
                val frameLen = iIn.readUnsignedShort()
                if (frameLen < 9 + 16 || frameLen > 8192) break
                val frame = ByteArray(frameLen)
                iIn.readFully(frame)
                if (frame[0] != DIR_C2S) continue

                val counter = ByteBuffer.wrap(frame, 1, 8).long
                if (counter <= lastRxCounter) continue
                val plain = gcmDecrypt(key, DIR_C2S, counter, frame.copyOfRange(9, frame.size)) ?: continue
                lastRxCounter = counter

                val pcm = ImaAdpcm.decode(plain)
                if (pcm.isNotEmpty()) {
                    trk?.write(pcm, 0, pcm.size)
                    uplinkPackets += 1L
                }
            }
        } finally {
            Log.i(TAG, "Audio relay ended: rec=$recLabel downlinkPkts=$downlinkPackets uplinkPkts=$uplinkPackets")
            downlinkThread?.interrupt()
            speakerKeeper.interrupt()
        }
    }

    @SuppressLint("MissingPermission")
    private fun createBestInAppAudioRecord(): Pair<AudioRecord?, String> {
        if (ContextCompat.checkSelfPermission(context, Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            return null to "NO_PERM"
        }
        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        ).coerceAtLeast(FRAME_SAMPLES * 4)

        // During GSM MODE_IN_CALL on Huawei EMUI, MIC/VOICE_RECOGNITION avoid VoIP DSP conflict
        val candidates = listOf(
            MediaRecorder.AudioSource.VOICE_CALL to "VOICE_CALL",
            MediaRecorder.AudioSource.VOICE_RECOGNITION to "VOICE_REC",
            MediaRecorder.AudioSource.MIC to "MIC",
            MediaRecorder.AudioSource.VOICE_COMMUNICATION to "VOICE_COMM"
        )
        for ((src, label) in candidates) {
            val rec = runCatching {
                AudioRecord(
                    src,
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    minBuf
                )
            }.getOrNull()
            if (rec != null && rec.state == AudioRecord.STATE_INITIALIZED) {
                return rec to label
            }
            runCatching { rec?.release() }
        }
        return null to "NONE"
    }

    private fun createInAppAudioTrack(): AudioTrack? {
        val minBuf = AudioTrack.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_OUT_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        ).coerceAtLeast(FRAME_SAMPLES * 4)

        val track = runCatching {
            AudioTrack.Builder()
                .setAudioAttributes(
                    AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                        .build()
                )
                .setAudioFormat(
                    AudioFormat.Builder()
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setSampleRate(SAMPLE_RATE)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                        .build()
                )
                .setBufferSizeInBytes(minBuf)
                .setTransferMode(AudioTrack.MODE_STREAM)
                .build()
        }.getOrNull()

        return if (track != null && track.state == AudioTrack.STATE_INITIALIZED) {
            track
        } else {
            runCatching { track?.release() }
            null
        }
    }

    private fun relayViaShellDaemon(iosSock: Socket, key: SecretKeySpec) {
        val dSock = Socket("127.0.0.1", CallAudioShellDaemon.PORT).apply { tcpNoDelay = true }
        daemonSocket = dSock

        val dOut = DataOutputStream(dSock.getOutputStream())
        val dIn = DataInputStream(dSock.getInputStream())
        val iOut = DataOutputStream(iosSock.getOutputStream())
        val iIn = DataInputStream(iosSock.getInputStream())

        val startCmd = "START".toByteArray(Charsets.UTF_8)
        synchronized(dOut) {
            dOut.writeByte(0x01)
            dOut.writeInt(startCmd.size)
            dOut.write(startCmd)
            dOut.flush()
        }

        val downlinkThread = Thread {
            var txCounter = 0L
            try {
                while (active.get()) {
                    val msgType = dIn.readByte()
                    val len = dIn.readInt()
                    if (len <= 0 || len > 8192) break
                    val payload = ByteArray(len)
                    dIn.readFully(payload)
                    if (msgType.toInt() == 0x02) {
                        txCounter += 1L
                        val enc = gcmEncrypt(key, DIR_S2C, txCounter, payload)
                        synchronized(iOut) {
                            iOut.writeShort(enc.size)
                            iOut.write(enc)
                            iOut.flush()
                        }
                    }
                }
            } catch (_: Throwable) {
            }
        }
        downlinkThread.start()

        var lastRxCounter = 0L
        while (active.get()) {
            val frameLen = iIn.readUnsignedShort()
            if (frameLen < 9 + 16 || frameLen > 8192) break
            val frame = ByteArray(frameLen)
            iIn.readFully(frame)
            if (frame[0] != DIR_C2S) continue

            val counter = ByteBuffer.wrap(frame, 1, 8).long
            if (counter <= lastRxCounter) continue
            val plain = gcmDecrypt(key, DIR_C2S, counter, frame.copyOfRange(9, frame.size)) ?: continue
            lastRxCounter = counter

            synchronized(dOut) {
                dOut.writeByte(0x03)
                dOut.writeInt(plain.size)
                dOut.write(plain)
                dOut.flush()
            }
        }
    }

    private fun gcmEncrypt(key: SecretKeySpec, dir: Byte, counter: Long, plain: ByteArray): ByteArray {
        val nonce = ByteBuffer.allocate(12).put(dir).put(0).put(0).put(0).putLong(counter).array()
        val aad = ByteBuffer.allocate(9).put(dir).putLong(counter).array()
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(128, nonce))
        cipher.updateAAD(aad)
        val ct = cipher.doFinal(plain)
        return ByteBuffer.allocate(9 + ct.size).put(dir).putLong(counter).put(ct).array()
    }

    private fun gcmDecrypt(key: SecretKeySpec, dir: Byte, counter: Long, ct: ByteArray): ByteArray? {
        val nonce = ByteBuffer.allocate(12).put(dir).put(0).put(0).put(0).putLong(counter).array()
        val aad = ByteBuffer.allocate(9).put(dir).putLong(counter).array()
        return runCatching {
            val cipher = Cipher.getInstance("AES/GCM/NoPadding")
            cipher.init(Cipher.DECRYPT_MODE, key, GCMParameterSpec(128, nonce))
            cipher.updateAAD(aad)
            cipher.doFinal(ct)
        }.getOrNull()
    }

    fun findLocalWifiIpv4(): String? {
        val preferred = mutableListOf<String>()
        val fallback = mutableListOf<String>()
        runCatching {
            val ifaces = NetworkInterface.getNetworkInterfaces() ?: return null
            while (ifaces.hasMoreElements()) {
                val iface = ifaces.nextElement()
                if (!iface.isUp || iface.isLoopback) continue
                val addrs = iface.inetAddresses
                while (addrs.hasMoreElements()) {
                    val addr = addrs.nextElement()
                    if (addr is Inet4Address && addr.isSiteLocalAddress) {
                        val ip = addr.hostAddress ?: continue
                        val name = iface.name.lowercase()
                        if (name.startsWith("wlan") || name.startsWith("ap") || name.startsWith("swlan")) {
                            preferred.add(ip)
                        } else {
                            fallback.add(ip)
                        }
                    }
                }
            }
        }
        return preferred.firstOrNull() ?: fallback.firstOrNull()
    }
}
