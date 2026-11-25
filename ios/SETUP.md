# SimBridge iOS — Build, CI & iPhone Installation Guide

This guide explains how to build, test, and install **SimBridge iOS** onto an iPhone—both **from Windows (via GitHub Actions + Sideloadly/AltStore)** and **from macOS (via Xcode)**.

---

## 1. Architecture Summary

The iOS app is located in `ios/` and uses **XcodeGen** (`ios/project.yml`) to generate `SimBridge.xcodeproj`:

- **Core (`ios/SimBridge/Core/`)**:
  - `ChunkFramer.swift`: 4-byte BLE GATT frame chunking/reassembly (`[flags][msgId BE][seq]`), matching `PROTOCOL.md` and `ChunkFramer.kt`.
  - `CryptoSession.swift`: Apple `CryptoKit` client implementation of P-256 ECDH + PSK HMAC-SHA256 (`SB-HELLO-C` / `SB-HELLO-S`) + HKDF-SHA256 (`SB-C2S-V1` / `SB-S2C-V1`) + directional AES-256-GCM with monotonic replay protection.
  - `PairingModels.swift`: `simbridge://pair?...` URI parser and Keychain storage (`PairingKeychainStore`).
  - `BridgeMessages.swift`: Codable models for `status`, `sms_received`, `sms_history`, `contacts_sync`, `call_log_sync`, `call_event`, `sms_sent_ack`, and outgoing commands (`ping`, `sync_all`, `send_sms`, `reject_call`).
- **Services (`ios/SimBridge/Services/`)**:
  - `BleCentralManager.swift`: CoreBluetooth Central with background state restoration (`com.simbridge.ios.central`), MTU-safe chunked writes, and automatic reconnection.
  - `CallKitManager.swift`: Native iPhone CallKit integration (`CXProvider` / `CXCallController`) for incoming call screens and remote `reject_call` synchronization.
  - `NotificationService.swift`: Local notifications for incoming SMS and missed calls.
  - `BridgeCoordinator.swift`: App state coordinator connecting BLE, CallKit, Keychain, and SwiftUI.
- **UI (`ios/SimBridge/Views/`)**:
  - Persian RTL SwiftUI interface (`DashboardView`, `MessagesView`, `CallsAndContactsView`, `SettingsView`, `QRScannerView`).

---

## 2. Building on Windows Without a Mac (GitHub Actions CI)

Because iOS apps can only be compiled on macOS, this repo includes `.github/workflows/ios-ci.yml`.

### Step 1: Push to GitHub
Initialize git in `SimBridge/` (if not already a git repo) and push to a GitHub repository:

```bash
cd SimBridge
git init
git add .
git commit -m "Add SimBridge iOS SwiftUI CallKit BLE app and CI"
git branch -M main
git remote add origin https://github.com/<YOUR_USER>/<YOUR_REPO>.git
git push -u origin main
```

### Step 2: Run the CI Workflow
1. Open your repository on GitHub and go to the **Actions** tab.
2. Select **iOS CI (Build & Test)** (runs automatically on pushes touching `ios/`, or click **Run workflow** manually).
3. Wait for the `macos-15` runner to:
   - Generate `SimBridge.xcodeproj` via `xcodegen`
   - Run all `SimBridgeTests` unit tests on an iPhone Simulator
   - Compile `SimBridge.app` for iOS devices and package `SimBridge-unsigned.ipa`
4. Download the **`SimBridge-unsigned-ipa`** artifact from the completed workflow run and unzip `SimBridge-unsigned.ipa`.

---

## 3. Installing `.ipa` onto Your iPhone

### Option A: From Windows (Free Apple ID — Sideloadly or AltStore)
1. Enable **Developer Mode** on your iPhone:
   `Settings > Privacy & Security > Developer Mode` (reboot if prompted).
2. Connect your iPhone to Windows via USB cable (and trust the computer).
3. Open **Sideloadly** (or **AltStore**), drag `SimBridge-unsigned.ipa` into it, enter your Apple ID, and click **Start**.
4. On iPhone, trust your developer certificate:
   `Settings > General > VPN & Device Management > [Your Apple ID] > Trust`.
5. **Note on Free Accounts:** Apps signed with a free Apple ID expire after **7 days** and must be re-signed (AltStore can auto-refresh over Wi-Fi when AltServer is running on your PC).

### Option B: From macOS (Xcode)
```bash
brew install xcodegen
cd SimBridge/ios
xcodegen generate
open SimBridge.xcodeproj
```
1. Select the **SimBridge** target > **Signing & Capabilities** and choose your Apple Team.
2. Connect your iPhone, select it as the run destination, and press **Cmd+R**.

### Option C: Paid Apple Developer Account ($99/yr) + TestFlight
With a paid Apple Developer Program account:
- No 7-day expiration limit.
- You can extend `.github/workflows/ios-ci.yml` with an ExportOptions plist and App Store Connect API key secrets (`APPSTORE_ISSUER_ID`, `APPSTORE_KEY_ID`, `APPSTORE_PRIVATE_KEY`, `BUILD_CERTIFICATE_BASE64`, `PROVISIONING_PROFILE_BASE64`) to automatically archive, sign, and upload to **TestFlight**.

---

## 4. Pairing Android & iOS

1. Install and launch **SimBridge** (`android/`) on your Android device (grant SMS, Phone, Contacts, and Bluetooth permissions; disable battery optimization on Huawei EMUI).
2. Tap **شروع پل** on Android to start the BLE GATT server and display the pairing QR code.
3. Open **SimBridge** on your iPhone, tap **اسکن کد QR از اندروید**, and scan the QR code (or paste the `simbridge://pair?...` URI manually).
4. Once connected, the lock icon confirms end-to-end encryption (`AES-256-GCM`) and initial SMS/Contacts/Call Log sync begins automatically.

### CallKit Audio Note
BLE does not transport cellular voice audio. When Android reports an incoming call, iPhone displays the native **CallKit** screen:
- **Decline / End** in CallKit sends `reject_call` over encrypted BLE to end the call on Android.
- **Answer** marks the call active; conduct voice audio via Android speakerphone or a Bluetooth headset (HFP) paired to the Android phone.
