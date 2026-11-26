import CoreBluetooth
import Foundation

public enum BleConnectionState: Equatable {
    case idle
    case bluetoothUnavailable(String)
    case scanning
    case connecting
    case authenticating
    case encrypted
    case error(String)

    public var isConnected: Bool {
        switch self {
        case .authenticating, .encrypted:
            return true
        default:
            return false
        }
    }

    public var isEncrypted: Bool {
        self == .encrypted
    }
}

public final class BleCentralManager: NSObject {
    public static let serviceUUID = CBUUID(string: "A17E1100-5A4D-4B8F-9C21-102030405001")
    public static let rxCharUUID = CBUUID(string: "A17E1101-5A4D-4B8F-9C21-102030405001")
    public static let txCharUUID = CBUUID(string: "A17E1102-5A4D-4B8F-9C21-102030405001")
    private static let restoreIdentifier = "com.simbridge.ios.central"

    private let bleQueue = DispatchQueue(label: "com.simbridge.ios.ble", qos: .userInitiated)
    private var centralManager: CBCentralManager!

    private var identity: PairingIdentity?
    private var shouldMaintainConnection = false

    private var activePeripheral: CBPeripheral?
    private var rxCharacteristic: CBCharacteristic?
    private var txCharacteristic: CBCharacteristic?

    private var cryptoSession: CryptoSession?
    private let reassembler = ChunkReassembler()
    private var msgIdCounter: UInt16 = 1

    private var txQueue: [Data] = []
    private var txInFlight = false
    private var lastTxStart: Date?
    private(set) var negotiatedChunkPayloadSize: Int = 16

    public var onStateChanged: ((BleConnectionState) -> Void)?
    public var onPeripheralDiscoveredUUID: ((UUID) -> Void)?
    public var onMessageReceived: ((IncomingBridgeMessage) -> Void)?
    public var onLog: ((String) -> Void)?

    public override init() {
        super.init()
        var options: [String: Any] = [
            CBCentralManagerOptionShowPowerAlertKey: true
        ]
        #if !targetEnvironment(simulator)
        if let modes = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String],
           modes.contains("bluetooth-central") {
            options[CBCentralManagerOptionRestoreIdentifierKey] = Self.restoreIdentifier
        }
        #endif
        self.centralManager = CBCentralManager(
            delegate: self,
            queue: bleQueue,
            options: options
        )
    }

    public func configure(identity: PairingIdentity?, autoConnect: Bool) {
        bleQueue.async {
            self.identity = identity
            self.shouldMaintainConnection = autoConnect && identity != nil
            if !self.shouldMaintainConnection {
                self.disconnectInternal(newState: .idle)
                return
            }
            if self.centralManager.state == .poweredOn {
                self.startConnectingOrScanning()
            } else {
                self.emitStateForCentral(self.centralManager.state)
            }
        }
    }

    public func reconnect() {
        bleQueue.async {
            guard self.identity != nil else {
                self.emitState(.idle)
                return
            }
            self.shouldMaintainConnection = true
            self.disconnectInternal(newState: .scanning)
            if self.centralManager.state == .poweredOn {
                self.startConnectingOrScanning()
            } else {
                self.emitStateForCentral(self.centralManager.state)
            }
        }
    }

    public func disconnect() {
        bleQueue.async {
            self.shouldMaintainConnection = false
            self.disconnectInternal(newState: .idle)
        }
    }

    public func sendEncryptedJson(_ payload: Data) {
        bleQueue.async {
            guard let session = self.cryptoSession, session.isReady else {
                self.emitLog("Cannot send command: encrypted session not ready.")
                return
            }
            do {
                let encrypted = try session.encrypt(payload)
                self.enqueueEnvelope(encrypted)
            } catch {
                self.emitLog("Encrypt failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Internal BLE Lifecycle

    private func startConnectingOrScanning() {
        guard centralManager.state == .poweredOn else {
            emitStateForCentral(centralManager.state)
            return
        }
        guard let identity else {
            emitState(.idle)
            return
        }

        if let active = activePeripheral, active.state == .connected {
            if cryptoSession?.isReady == true {
                emitState(.encrypted)
            } else {
                emitState(.authenticating)
            }
            return
        }

        // 1. Check already-connected peripherals exposing our service
        let connected = centralManager.retrieveConnectedPeripherals(withServices: [Self.serviceUUID])
        if let match = connected.first(where: {
            identity.peripheralUUIDString == nil || $0.identifier.uuidString == identity.peripheralUUIDString
        }) ?? connected.first {
            connect(to: match)
            return
        }

        // 2. Check previously paired peripheral UUID
        if let uuidStr = identity.peripheralUUIDString, let uuid = UUID(uuidString: uuidStr) {
            let known = centralManager.retrievePeripherals(withIdentifiers: [uuid])
            if let match = known.first {
                connect(to: match)
                return
            }
        }

        // 3. Scan for SimBridge GATT service
        emitState(.scanning)
        emitLog("Scanning for SimBridge BLE service...")
        centralManager.scanForPeripherals(
            withServices: [Self.serviceUUID],
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: false]
        )
    }

    private func connect(to peripheral: CBPeripheral) {
        centralManager.stopScan()
        activePeripheral = peripheral
        peripheral.delegate = self
        rxCharacteristic = nil
        txCharacteristic = nil
        reassembler.reset()
        txQueue.removeAll()
        txInFlight = false
        cryptoSession = nil
        emitState(.connecting)
        emitLog("Connecting to \(peripheral.name ?? peripheral.identifier.uuidString)...")
        centralManager.connect(peripheral, options: [
            CBConnectPeripheralOptionNotifyOnConnectionKey: true,
            CBConnectPeripheralOptionNotifyOnDisconnectionKey: true
        ])
    }

    private func disconnectInternal(newState: BleConnectionState) {
        centralManager.stopScan()
        if let peripheral = activePeripheral {
            centralManager.cancelPeripheralConnection(peripheral)
        }
        cleanupConnectionState()
        emitState(newState)
    }

    private func cleanupConnectionState() {
        activePeripheral = nil
        rxCharacteristic = nil
        txCharacteristic = nil
        cryptoSession = nil
        reassembler.reset()
        txQueue.removeAll()
        txInFlight = false
        lastTxStart = nil
    }

    private func initiateHandshake() {
        guard let identity else { return }
        do {
            let session = try CryptoSession(psk: identity.psk)
            let clientHello = try session.createClientHello()
            self.cryptoSession = session
            emitState(.authenticating)
            emitLog("Sending CLIENT_HELLO...")
            enqueueEnvelope(clientHello)
        } catch {
            emitState(.error("Handshake init failed: \(error.localizedDescription)"))
        }
    }

    private func enqueueEnvelope(_ payload: Data) {
        guard let peripheral = activePeripheral else { return }
        // Cap per-chunk GATT write to ATT_MTU - 3 (via withoutResponse max) so Android
        // never receives CoreBluetooth Prepare/Execute Writes (preparedWrite=true).
        let maxGattWrite = peripheral.maximumWriteValueLength(for: .withoutResponse)
        let safeWriteLimit = maxGattWrite >= 20 ? maxGattWrite : 20
        let chunkPayload = max(16, min(safeWriteLimit - ChunkFramer.headerSize, 180))
        negotiatedChunkPayloadSize = chunkPayload

        let msgId = msgIdCounter
        msgIdCounter &+= 1
        if msgIdCounter == 0 { msgIdCounter = 1 }

        let frames = ChunkFramer.chunk(msgId: msgId, payload: payload, maxPayloadPerFrame: chunkPayload)
        txQueue.append(contentsOf: frames)
        drainTxQueue()
    }

    private func drainTxQueue() {
        if txInFlight, let started = lastTxStart, Date().timeIntervalSince(started) > 3.0 {
            emitLog("BLE TX watchdog reset stale write state.")
            txInFlight = false
            lastTxStart = nil
        }
        guard !txInFlight,
              let peripheral = activePeripheral,
              peripheral.state == .connected,
              let rxChar = rxCharacteristic,
              !txQueue.isEmpty else {
            return
        }

        let frame = txQueue.removeFirst()
        if rxChar.properties.contains(.write) {
            txInFlight = true
            lastTxStart = Date()
            peripheral.writeValue(frame, for: rxChar, type: .withResponse)
        } else {
            peripheral.writeValue(frame, for: rxChar, type: .withoutResponse)
            drainTxQueue()
        }
    }

    private func handleReassembledPacket(_ packet: Data) {
        guard let firstByte = packet.first, let session = cryptoSession else { return }

        switch firstByte {
        case CryptoSession.typeServerHello:
            do {
                try session.processServerHello(packet)
                emitState(.encrypted)
                emitLog("Encrypted session established (AES-256-GCM).")
            } catch {
                shouldMaintainConnection = false
                disconnectInternal(newState: .error("Authentication failed: \(error.localizedDescription)"))
            }
        case CryptoSession.typeEncryptedData:
            do {
                let plain = try session.decrypt(packet)
                let message = try IncomingBridgeMessage.decode(from: plain)
                DispatchQueue.main.async {
                    self.onMessageReceived?(message)
                }
            } catch {
                emitLog("Failed to process encrypted packet: \(error.localizedDescription)")
            }
        default:
            emitLog("Unknown packet type: \(firstByte)")
        }
    }

    private func emitState(_ state: BleConnectionState) {
        DispatchQueue.main.async {
            self.onStateChanged?(state)
        }
    }

    private func emitLog(_ text: String) {
        DispatchQueue.main.async {
            self.onLog?(text)
        }
    }

    private func emitStateForCentral(_ state: CBManagerState) {
        switch state {
        case .poweredOn:
            break
        case .poweredOff:
            emitState(.bluetoothUnavailable("بلوتوث گوشی خاموش است"))
        case .unauthorized:
            emitState(.bluetoothUnavailable("مجوز بلوتوث داده نشده است"))
        case .unsupported:
            emitState(.bluetoothUnavailable("این دستگاه از BLE پشتیبانی نمی‌کند"))
        case .resetting, .unknown:
            emitState(.bluetoothUnavailable("در حال آماده‌سازی بلوتوث..."))
        @unknown default:
            emitState(.bluetoothUnavailable("وضعیت بلوتوث نامشخص است"))
        }
    }
}

// MARK: - CBCentralManagerDelegate

extension BleCentralManager: CBCentralManagerDelegate {
    public func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        guard let restoredPeripherals = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral],
              let peripheral = restoredPeripherals.first else {
            return
        }
        activePeripheral = peripheral
        peripheral.delegate = self
        if peripheral.state == .connected {
            emitState(.connecting)
            peripheral.discoverServices([Self.serviceUUID])
        }
    }

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn {
            if shouldMaintainConnection {
                startConnectingOrScanning()
            } else {
                emitState(.idle)
            }
        } else {
            cleanupConnectionState()
            emitStateForCentral(central.state)
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        guard shouldMaintainConnection else { return }
        if let expectedUUID = identity?.peripheralUUIDString,
           !expectedUUID.isEmpty,
           peripheral.identifier.uuidString != expectedUUID {
            return
        }
        connect(to: peripheral)
    }

    public func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        DispatchQueue.main.async {
            self.onPeripheralDiscoveredUUID?(peripheral.identifier)
        }
        emitLog("Connected. Discovering SimBridge GATT service...")
        peripheral.discoverServices([Self.serviceUUID])
    }

    public func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        emitLog("Failed to connect: \(error?.localizedDescription ?? "unknown")")
        cleanupConnectionState()
        if shouldMaintainConnection {
            bleQueue.asyncAfter(deadline: .now() + 2.0) {
                self.startConnectingOrScanning()
            }
        } else {
            emitState(.idle)
        }
    }

    public func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        emitLog("Disconnected: \(error?.localizedDescription ?? "clean disconnect")")
        cleanupConnectionState()
        if shouldMaintainConnection {
            emitState(.scanning)
            bleQueue.asyncAfter(deadline: .now() + 1.5) {
                self.startConnectingOrScanning()
            }
        } else {
            emitState(.idle)
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BleCentralManager: CBPeripheralDelegate {
    public func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error {
            emitState(.error("Service discovery failed: \(error.localizedDescription)"))
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            emitState(.error("SimBridge GATT service not found on device."))
            return
        }
        peripheral.discoverCharacteristics([Self.rxCharUUID, Self.txCharUUID], for: service)
    }

    public func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error {
            emitState(.error("Characteristic discovery failed: \(error.localizedDescription)"))
            return
        }
        for char in service.characteristics ?? [] {
            if char.uuid == Self.rxCharUUID {
                rxCharacteristic = char
            } else if char.uuid == Self.txCharUUID {
                txCharacteristic = char
            }
        }

        guard let txChar = txCharacteristic, rxCharacteristic != nil else {
            emitState(.error("Required RX/TX characteristics missing."))
            return
        }

        peripheral.setNotifyValue(true, for: txChar)
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            emitState(.error("Enable notify failed: \(error.localizedDescription)"))
            return
        }
        guard characteristic.uuid == Self.txCharUUID, characteristic.isNotifying else { return }
        initiateHandshake()
    }

    public func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        txInFlight = false
        if let error {
            emitLog("BLE write error: \(error.localizedDescription)")
        }
        drainTxQueue()
    }

    public func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let error {
            emitLog("BLE notify read error: \(error.localizedDescription)")
            return
        }
        guard characteristic.uuid == Self.txCharUUID, let value = characteristic.value else { return }
        if let packet = reassembler.feed(value) {
            handleReassembledPacket(packet)
        }
    }
}
