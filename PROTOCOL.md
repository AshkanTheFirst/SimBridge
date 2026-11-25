# SimBridge BLE E2EE Protocol (v1)

## 1. GATT Profile
- **Service UUID:** `A17E1100-5A4D-4B8F-9C21-102030405001`
- **RX Characteristic (iOS -> Android, Write / WriteWithoutResponse):** `A17E1101-5A4D-4B8F-9C21-102030405001`
- **TX Characteristic (Android -> iOS, Notify):** `A17E1102-5A4D-4B8F-9C21-102030405001` (CCCD: `00002902-0000-1000-8000-00805f9b34fb`)

## 2. QR Pairing URI
```
simbridge://pair?v=1&id=<8-hex-device-id>&name=<url-encoded>&psk=<base64url-no-pad-32-bytes>
```

## 3. BLE Chunk Framing
Every GATT write or notification is framed with a 4-byte header:
- Byte 0: `flags` (`0x01` = START, `0x02` = END; `0x03` = single-packet complete message)
- Bytes 1..2: `msgId` (`UInt16`, big-endian)
- Byte 3: `seq` (`UInt8`, `0..255`, wraps if >255)
- Bytes 4..N: chunk payload (up to `mtu - 7` bytes; minimum 16 bytes for MTU=23)

## 4. Handshake & Session Encryption
Once reassembled, the message starts with a 1-byte `packetType`:

1. `0x01` **CLIENT_HELLO** (iOS -> Android):
   - `clientPubKey` (65 bytes, X9.63 uncompressed P-256 `0x04 || X || Y`)
   - `clientNonce` (16 bytes random)
   - `hmac` (32 bytes `HMAC-SHA256(PSK, "SB-HELLO-C" || clientPubKey || clientNonce)`)
2. `0x02` **SERVER_HELLO** (Android -> iOS):
   - `serverPubKey` (65 bytes, X9.63 uncompressed P-256 `0x04 || X || Y`)
   - `serverNonce` (16 bytes random)
   - `hmac` (32 bytes `HMAC-SHA256(PSK, "SB-HELLO-S" || serverPubKey || serverNonce || clientNonce)`)
3. **Key Derivation (HKDF-SHA256):**
   - `ecdhShared = ECDH_P256(priv, peerPub)` (32 bytes)
   - `ikm = ecdhShared || PSK` (64 bytes)
   - `salt = clientNonce || serverNonce` (32 bytes)
   - `c2sKey = HKDF-SHA256(ikm, salt, "SB-C2S-V1", 32)`
   - `s2cKey = HKDF-SHA256(ikm, salt, "SB-S2C-V1", 32)`
4. `0x10` **ENCRYPTED_DATA**:
   - `[0x10][counter: 8B big-endian uint64][AES-256-GCM ciphertext + 16B tag]`
   - `nonce` (12 bytes) = `[dirByte (0x01=C2S, 0x02=S2C), 0x00, 0x00, 0x00] || counter(8B)`
   - `AAD` (9 bytes) = `[0x10] || counter(8B)`
   - Receiver enforces strict monotonic `counter > lastRxCounter`.

## 5. JSON Application Messages
### Android -> iOS
- `status`: `{ type, deviceName, battery, charging, sims: [{ slot, carrier, number }] }`
- `sms_received`: `{ type, id, address, body, timestamp, simSlot, contactName }`
- `sms_history`: `{ type, items: [...], done }`
- `contacts_sync`: `{ type, items: [{ id, name, phones }], done }`
- `call_log_sync`: `{ type, items: [{ id, number, name, callType, timestamp, duration, simSlot }], done }`
- `call_event`: `{ type, state: "ringing"|"offhook"|"idle"|"missed", number, name, simSlot, timestamp }`
- `sms_sent_ack`: `{ type, reqId, ok, error }`

### iOS -> Android
- `ping`: `{ type }`
- `sync_all`: `{ type, smsLimit, callLimit }`
- `send_sms`: `{ type, reqId, address, body, simSlot }`
- `reject_call`: `{ type }`
