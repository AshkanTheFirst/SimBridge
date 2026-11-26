package com.simbridge.app.audio

import android.annotation.SuppressLint
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import java.io.DataInputStream
import java.io.DataOutputStream
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Privileged call audio helper launched via `app_process` under `adb shell` (UID 2000).
 * Listens strictly on 127.0.0.1:29771 and bridges call downlink/uplink audio frames
 * with SimBridgeService using IMA-ADPCM 16 kHz frames.
 */
object CallAudioShellDaemon {
    const val PORT = 29771
    private const val SAMPLE_RATE = 16000
    private const val FRAME_SAMPLES = 320 // 20 ms at 16 kHz

    private const val MSG_CMD: Byte = 0x01
    private const val MSG_AUDIO_DOWNLINK: Byte = 0x02
    private const val MSG_AUDIO_UPLINK: Byte = 0x03
    private const val MSG_PROBE_RESULT: Byte = 0x04

    private val streaming = AtomicBoolean(false)
    private var audioRecord: AudioRecord? = null
    private var audioTrack: AudioTrack? = null

    @JvmStatic
    fun main(args: Array<String>) {
        println("SimBridge CallAudioShellDaemon starting on 127.0.0.1:$PORT")
        val server = ServerSocket(PORT, 4, InetAddress.getByName("127.0.0.1"))
        while (true) {
            runCatching {
                val client = server.accept()
                client.tcpNoDelay = true
                handleClient(client)
            }.onFailure {
                it.printStackTrace()
            }
        }
    }

    private fun handleClient(socket: Socket) {
        val input = DataInputStream(socket.getInputStream())
        val output = DataOutputStream(socket.getOutputStream())
        try {
            while (true) {
                val type = input.readByte()
                val len = input.readInt()
                if (len < 0 || len > 65536) break
                val payload = ByteArray(len)
                input.readFully(payload)

                when (type) {
                    MSG_CMD -> {
                        val cmd = String(payload, Charsets.UTF_8)
                        when (cmd) {
                            "PROBE" -> {
                                val result = probeCapabilities()
                                synchronized(output) {
                                    output.writeByte(MSG_PROBE_RESULT.toInt())
                                    val bytes = result.toByteArray(Charsets.UTF_8)
                                    output.writeInt(bytes.size)
                                    output.write(bytes)
                                    output.flush()
                                }
                            }
                            "START" -> startAudioPump(output)
                            "STOP" -> stopAudioPump()
                        }
                    }
                    MSG_AUDIO_UPLINK -> {
                        val pcm = ImaAdpcm.decode(payload)
                        if (pcm.isNotEmpty()) {
                            audioTrack?.write(pcm, 0, pcm.size)
                        }
                    }
                }
            }
        } catch (_: Throwable) {
        } finally {
            stopAudioPump()
            runCatching { socket.close() }
        }
    }

    @SuppressLint("MissingPermission")
    private fun createBestAudioRecord(): Pair<AudioRecord?, String> {
        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT
        ).coerceAtLeast(FRAME_SAMPLES * 4)

        val candidates = listOf(
            MediaRecorder.AudioSource.VOICE_CALL to "VOICE_CALL",
            MediaRecorder.AudioSource.VOICE_DOWNLINK to "VOICE_DOWNLINK",
            MediaRecorder.AudioSource.VOICE_COMMUNICATION to "VOICE_COMMUNICATION"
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

    private fun createUplinkTrack(): Pair<AudioTrack?, String> {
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
            track to "VOICE_COMM"
        } else {
            runCatching { track?.release() }
            null to "NONE"
        }
    }

    private fun probeCapabilities(): String {
        val (rec, recLabel) = createBestAudioRecord()
        runCatching { rec?.release() }
        val (trk, trkLabel) = createUplinkTrack()
        runCatching { trk?.release() }
        return "$recLabel|$trkLabel"
    }

    private fun startAudioPump(output: DataOutputStream) {
        if (!streaming.compareAndSet(false, true)) return

        val (rec, _) = createBestAudioRecord()
        val (trk, _) = createUplinkTrack()
        audioRecord = rec
        audioTrack = trk

        runCatching { trk?.play() }
        if (rec == null) return

        runCatching { rec.startRecording() }
        Thread {
            val buf = ShortArray(FRAME_SAMPLES)
            try {
                while (streaming.get()) {
                    val read = rec.read(buf, 0, buf.size)
                    if (read > 0) {
                        val adpcm = ImaAdpcm.encode(buf, read)
                        synchronized(output) {
                            output.writeByte(MSG_AUDIO_DOWNLINK.toInt())
                            output.writeInt(adpcm.size)
                            output.write(adpcm)
                            output.flush()
                        }
                    }
                }
            } catch (_: Throwable) {
            } finally {
                stopAudioPump()
            }
        }.start()
    }

    private fun stopAudioPump() {
        if (!streaming.compareAndSet(true, false)) return
        runCatching { audioRecord?.stop() }
        runCatching { audioRecord?.release() }
        runCatching { audioTrack?.stop() }
        runCatching { audioTrack?.release() }
        audioRecord = null
        audioTrack = null
    }
}
