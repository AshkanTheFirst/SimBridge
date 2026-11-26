package com.simbridge.app.audio

import android.util.Base64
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
 * Bridges encrypted Wi-Fi TCP audio frames from iOS to the local CallAudioShellDaemon (127.0.0.1:29771).
 */
class WiFiAudioServer(
    private val onStatusLog: (String) -> Unit
) {
    companion object {
        private const val DIR_C2S: Byte = 0x01
        private const val DIR_S2C: Byte = 0x02
    }

    private val active = AtomicBoolean(false)
    private var serverSocket: ServerSocket? = null
    private var iosSocket: Socket? = null
    private var daemonSocket: Socket? = null

    fun probeDaemon(): AudioDaemonStatus {
        return runCatching {
            Socket("127.0.0.1", CallAudioShellDaemon.PORT).use { sock ->
                sock.soTimeout = 2000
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
                if (respType.toInt() == 0x04) {
                    AudioDaemonStatus(true, String(buf, Charsets.UTF_8))
                } else {
                    AudioDaemonStatus(false, "پاسخ نامعتبر از سرویس صوتی")
                }
            }
        }.getOrElse {
            AudioDaemonStatus(false, "سرویس ADB صوتی فعال نیست")
        }
    }

    fun startSession(): AudioSessionInfo? {
        stopSession()
        val host = findLocalWifiIpv4() ?: return null
        val keyBytes = ByteArray(32).also { SecureRandom().nextBytes(it) }
        val keySpec = SecretKeySpec(keyBytes, "AES")

        val srv = runCatching { ServerSocket(0) }.getOrNull() ?: return null
        serverSocket = srv
        active.set(true)

        Thread {
            try {
                srv.soTimeout = 30000
                val client = srv.accept()
                client.tcpNoDelay = true
                iosSocket = client
                relayLoops(client, keySpec)
            } catch (t: Throwable) {
                if (active.get()) {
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
        runCatching { daemonSocket?.close() }
        runCatching { iosSocket?.close() }
        runCatching { serverSocket?.close() }
        daemonSocket = null
        iosSocket = null
        serverSocket = null
    }

    private fun relayLoops(iosSock: Socket, key: SecretKeySpec) {
        val dSock = Socket("127.0.0.1", CallAudioShellDaemon.PORT).apply { tcpNoDelay = true }
        daemonSocket = dSock

        val dOut = DataOutputStream(dSock.getOutputStream())
        val dIn = DataInputStream(dSock.getInputStream())
        val iOut = DataOutputStream(iosSock.getOutputStream())
        val iIn = DataInputStream(iosSock.getInputStream())

        // Start audio capture/playback inside shell daemon
        val startCmd = "START".toByteArray(Charsets.UTF_8)
        synchronized(dOut) {
            dOut.writeByte(0x01)
            dOut.writeInt(startCmd.size)
            dOut.write(startCmd)
            dOut.flush()
        }

        // Thread 1: Daemon downlink -> encrypt -> iOS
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

        // Thread 2 (current): iOS uplink -> decrypt -> Daemon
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
