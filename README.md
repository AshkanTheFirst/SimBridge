# SimBridge — Android SIM to iPhone BLE Bridge

SimBridge bridges SMS, Contacts, Call Logs, and incoming call alerts from an Android phone to an iPhone over **end-to-end encrypted Bluetooth Low Energy (BLE)** with native iOS **CallKit** integration.

## Components

- `android/` — Kotlin + Jetpack Compose Android foreground service (`BleGattServerManager`, `TelephonyHelper`, QR pairing generator, Huawei EMUI background survival helpers).
- `ios/` — SwiftUI + CoreBluetooth + CallKit + CryptoKit iOS client (`XcodeGen` project in `ios/project.yml`).
- `PROTOCOL.md` — Wire protocol specification (GATT UUIDs, 4-byte chunk framing, P-256 ECDH + HKDF-SHA256 + AES-256-GCM, JSON schemas).
- `.github/workflows/ios-ci.yml` — GitHub Actions macOS CI that runs iOS unit tests and builds `SimBridge-unsigned.ipa`.

## Quick Start

- **iOS CI & Installation Guide (Windows & Mac):** See [`ios/SETUP.md`](ios/SETUP.md).
- **Protocol Specification:** See [`PROTOCOL.md`](PROTOCOL.md).
