import AVFoundation
import CryptoKit
import Foundation
import Network
#if canImport(SimBridgeShared)
import SimBridgeShared
#endif

public final class AudioBridgeClient {
    private static let dirC2S: UInt8 = 0x01
    private static let dirS2C: UInt8 = 0x02

    private let queue = DispatchQueue(label: "com.simbridge.ios.audio", qos: .userInteractive)
    private var connection: NWConnection?
    private var sessionKey: SymmetricKey?
    private var txCounter: UInt64 = 0
    private var lastRxCounter: UInt64 = 0
    private var rxBuffer = Data()

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var playbackFormat: AVAudioFormat?
    private var isRunning = false
    private var loggedFirstUplink = false
    private var loggedFirstDownlink = false

    public var onLog: ((String) -> Void)?

    public init() {}

    public func start(host: String, port: Int, sessionTokenBase64: String) {
        stop()
        guard let keyData = Data(base64Encoded: sessionTokenBase64),
              keyData.count == 32,
              let nwPort = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else {
            onLog?("Invalid audio session config.")
            return
        }

        queue.async {
            self.sessionKey = SymmetricKey(data: keyData)
            self.txCounter = 0
            self.lastRxCounter = 0
            self.rxBuffer.removeAll()
            self.loggedFirstUplink = false
            self.loggedFirstDownlink = false
            self.isRunning = true

            let tcpOpts = NWProtocolTCP.Options()
            tcpOpts.noDelay = true
            let params = NWParameters(tls: nil, tcp: tcpOpts)
            let conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: params)
            self.connection = conn

            conn.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    DispatchQueue.main.async { self.onLog?("Wi-Fi call audio connected (\(host):\(port))") }
                    self.startAudioEngine()
                    self.receiveLoop(conn)
                case .failed(let err):
                    DispatchQueue.main.async { self.onLog?("Audio connection failed: \(err.localizedDescription)") }
                    self.stop()
                default:
                    break
                }
            }
            conn.start(queue: self.queue)
        }
    }

    public func stop() {
        queue.async {
            self.isRunning = false
            self.connection?.cancel()
            self.connection = nil
            self.sessionKey = nil
            self.rxBuffer.removeAll()
            self.stopAudioEngine()
        }
    }

    private func startAudioEngine() {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let input = engine.inputNode

        try? input.setVoiceProcessingEnabled(true)

        guard let targetFmt = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16000,
            channels: 1,
            interleaved: true
        ) else { return }

        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: targetFmt)

        let hwFormat = input.inputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            DispatchQueue.main.async {
                self.onLog?("Audio input unavailable (hwRate=\(hwFormat.sampleRate)); check Microphone permission.")
            }
            return
        }
        let converter = AVAudioConverter(from: hwFormat, to: targetFmt)

        var pendingSamples: [Int16] = []
        input.installTap(onBus: 0, bufferSize: 1024, format: hwFormat) { [weak self] buffer, _ in
            guard let self, self.isRunning, let converter else { return }
            let ratio = targetFmt.sampleRate / max(1.0, hwFormat.sampleRate)
            let outCapacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 32)
            guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFmt, frameCapacity: outCapacity) else { return }

            var consumed = false
            var err: NSError?
            converter.convert(to: outBuf, error: &err) { _, outStatus in
                if consumed {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                consumed = true
                outStatus.pointee = .haveData
                return buffer
            }

            guard err == nil, let ptr = outBuf.int16ChannelData?[0] else { return }
            let count = Int(outBuf.frameLength)
            let slice = Array(UnsafeBufferPointer(start: ptr, count: count))
            self.queue.async {
                pendingSamples.append(contentsOf: slice)
                while pendingSamples.count >= 320 {
                    let frame = Array(pendingSamples.prefix(320))
                    pendingSamples.removeFirst(320)
                    self.sendUplinkSamples(frame)
                }
            }
        }

        do {
            try engine.start()
            player.play()
            self.engine = engine
            self.playerNode = player
            self.playbackFormat = targetFmt
            DispatchQueue.main.async {
                self.onLog?("Audio engine active (inRate=\(Int(hwFormat.sampleRate))Hz).")
            }
        } catch {
            DispatchQueue.main.async { self.onLog?("AVAudioEngine error: \(error.localizedDescription)") }
        }
    }

    private func stopAudioEngine() {
        engine?.inputNode.removeTap(onBus: 0)
        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        engine = nil
        playbackFormat = nil
    }

    private func sendUplinkSamples(_ samples: [Int16]) {
        guard isRunning, let conn = connection, let key = sessionKey else { return }
        let adpcm = ImaAdpcm.encode(samples)
        txCounter += 1
        let counter = txCounter

        guard let encrypted = encryptPacket(key: key, dir: Self.dirC2S, counter: counter, plain: adpcm) else {
            return
        }
        var framed = Data(capacity: 2 + encrypted.count)
        let lenBE = UInt16(clamping: encrypted.count).bigEndian
        withUnsafeBytes(of: lenBE) { framed.append(contentsOf: $0) }
        framed.append(encrypted)

        conn.send(content: framed, completion: .contentProcessed { _ in })
        if !loggedFirstUplink {
            loggedFirstUplink = true
            DispatchQueue.main.async { self.onLog?("Streaming mic audio to Android...") }
        }
    }

    private func receiveLoop(_ conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 2, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self, self.isRunning else { return }
            if let data, !data.isEmpty {
                self.rxBuffer.append(data)
                self.drainRxFrames()
            }
            if isComplete || error != nil {
                self.stop()
                return
            }
            self.receiveLoop(conn)
        }
    }

    private func drainRxFrames() {
        while rxBuffer.count >= 2 {
            let frameLen = Int((UInt16(rxBuffer[0]) << 8) | UInt16(rxBuffer[1]))
            guard frameLen >= 9 + 16, frameLen <= 8192 else {
                rxBuffer.removeAll()
                return
            }
            guard rxBuffer.count >= 2 + frameLen else { return }
            let packet = rxBuffer.subdata(in: 2..<(2 + frameLen))
            rxBuffer.removeSubrange(0..<(2 + frameLen))

            guard packet[0] == Self.dirS2C, let key = sessionKey else { continue }
            var counterBE: UInt64 = 0
            _ = withUnsafeMutableBytes(of: &counterBE) { packet.subdata(in: 1..<9).copyBytes(to: $0) }
            let counter = UInt64(bigEndian: counterBE)
            guard counter > lastRxCounter else { continue }

            guard let plain = decryptPacket(
                key: key,
                dir: Self.dirS2C,
                counter: counter,
                ctAndTag: packet.subdata(in: 9..<packet.count)
            ) else { continue }
            lastRxCounter = counter

            let samples = ImaAdpcm.decode(plain)
            if !loggedFirstDownlink {
                loggedFirstDownlink = true
                DispatchQueue.main.async { self.onLog?("Receiving call audio from Android...") }
            }
            playDownlinkSamples(samples)
        }
    }

    private func playDownlinkSamples(_ samples: [Int16]) {
        guard !samples.isEmpty,
              let fmt = playbackFormat,
              let player = playerNode,
              let buf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(samples.count)) else {
            return
        }
        buf.frameLength = AVAudioFrameCount(samples.count)
        if let dst = buf.int16ChannelData?[0] {
            samples.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    dst.update(from: base, count: samples.count)
                }
            }
            player.scheduleBuffer(buf, completionHandler: nil)
        }
    }

    private func encryptPacket(key: SymmetricKey, dir: UInt8, counter: UInt64, plain: Data) -> Data? {
        var be = counter.bigEndian
        let counterData = Data(bytes: &be, count: 8)
        var nonceData = Data([dir, 0, 0, 0])
        nonceData.append(counterData)
        var aad = Data([dir])
        aad.append(counterData)

        guard let nonce = try? AES.GCM.Nonce(data: nonceData),
              let sealed = try? AES.GCM.seal(plain, using: key, nonce: nonce, authenticating: aad) else {
            return nil
        }
        var out = Data([dir])
        out.append(counterData)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    private func decryptPacket(key: SymmetricKey, dir: UInt8, counter: UInt64, ctAndTag: Data) -> Data? {
        guard ctAndTag.count >= 16 else { return nil }
        var be = counter.bigEndian
        let counterData = Data(bytes: &be, count: 8)
        var nonceData = Data([dir, 0, 0, 0])
        nonceData.append(counterData)
        var aad = Data([dir])
        aad.append(counterData)

        let ct = ctAndTag.prefix(ctAndTag.count - 16)
        let tag = ctAndTag.suffix(16)
        guard let nonce = try? AES.GCM.Nonce(data: nonceData),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag),
              let plain = try? AES.GCM.open(box, using: key, authenticating: aad) else {
            return nil
        }
        return plain
    }
}
