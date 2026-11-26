import SwiftUI

struct DashboardView: View {
    @EnvironmentObject private var coordinator: BridgeCoordinator
    @State private var showScanner = false
    @State private var showManualUriAlert = false
    @State private var manualUri = ""

    var body: some View {
        NavigationStack {
            List {
                connectionSection
                if let status = coordinator.bridgeStatus {
                    androidStatusSection(status)
                }
                actionsSection
                logsSection
            }
            .navigationTitle("SimBridge")
            .sheet(isPresented: $showScanner) {
                QRScannerView { scanned in
                    showScanner = false
                    coordinator.pair(using: scanned)
                }
            }
            .alert("ورود دستی لینک جفت‌سازی", isPresented: $showManualUriAlert) {
                TextField("simbridge://pair?v=1&...", text: $manualUri)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("تایید") {
                    coordinator.pair(using: manualUri)
                    manualUri = ""
                }
                Button("لغو", role: .cancel) {
                    manualUri = ""
                }
            } message: {
                Text("عبارت simbridge://pair?... را از دستگاه اندروید وارد کنید.")
            }
        }
    }

    private var connectionSection: some View {
        Section("اتصال بلوتوث و امنیت") {
            HStack(spacing: 12) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 12, height: 12)
                VStack(alignment: .leading, spacing: 4) {
                    Text(statusTitle)
                        .font(.headline)
                    if let id = coordinator.identity {
                        Text("دستگاه جفت‌شده: \(id.deviceName) (\(id.deviceId))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("هنوز دستگاه اندرویدی جفت نشده است")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if coordinator.connectionState.isEncrypted {
                    Image(systemName: "lock.shield.fill")
                        .foregroundStyle(.green)
                }
            }
            .padding(.vertical, 4)

            if let err = coordinator.pairingError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if coordinator.identity == nil {
                Button {
                    showScanner = true
                } label: {
                    Label("اسکن کد QR از اندروید", systemImage: "qrcode.viewfinder")
                }
                Button {
                    showManualUriAlert = true
                } label: {
                    Label("ورود دستی لینک جفت‌سازی", systemImage: "link")
                }
            } else {
                HStack {
                    Button {
                        coordinator.reconnect()
                    } label: {
                        Label("اتصال مجدد", systemImage: "arrow.clockwise")
                    }
                    Spacer()
                    if coordinator.connectionState.isConnected {
                        Button("قطع اتصال", role: .destructive) {
                            coordinator.disconnect()
                        }
                    }
                }
            }
        }
    }

    private func androidStatusSection(_ status: BridgeStatus) -> some View {
        Section("وضعیت گوشی اندروید") {
            LabeledContent("دستگاه", value: status.deviceName)
            LabeledContent("باتری") {
                HStack(spacing: 4) {
                    Text(status.battery >= 0 ? "\(status.battery)%" : "نامشخص")
                    if status.charging {
                        Image(systemName: "bolt.fill")
                            .foregroundStyle(.yellow)
                    }
                }
            }
            ForEach(status.sims) { sim in
                LabeledContent("سیم‌کارت \(sim.slot + 1)") {
                    Text(sim.displayTitle)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var actionsSection: some View {
        Section("عملیات") {
            Button {
                coordinator.syncAll()
            } label: {
                HStack {
                    Label("همگام‌سازی پیامک، تماس و مخاطبین", systemImage: "arrow.triangle.2.circlepath")
                    Spacer()
                    if coordinator.isSyncing {
                        ProgressView()
                    }
                }
            }
            .disabled(!coordinator.connectionState.isEncrypted)

            Button {
                coordinator.sendPing()
            } label: {
                Label("به‌روزرسانی وضعیت (Ping)", systemImage: "waveform.path.ecg")
            }
            .disabled(!coordinator.connectionState.isEncrypted)

            Button {
                coordinator.triggerTestCallKit()
            } label: {
                Label("تست اعلان تماس CallKit", systemImage: "phone.badge.waveform")
            }

            Button {
                coordinator.toggleLiveActivity()
            } label: {
                Label(
                    coordinator.isLiveActivityActive ? "توقف Live Activity / Dynamic Island" : "فعال‌سازی Live Activity / Dynamic Island",
                    systemImage: "capsule.portrait.tophalf.filled"
                )
            }

            Button {
                coordinator.probeAndroidAudio()
            } label: {
                HStack {
                    Label("بررسی صدای تماس (فاز ۲)", systemImage: "waveform")
                    Spacer()
                    if let caps = coordinator.audioCapabilities {
                        Text(caps.daemonRunning ? "آماده" : "غیرفعال")
                            .font(.caption)
                            .foregroundStyle(caps.daemonRunning ? .green : .orange)
                    }
                }
            }
            .disabled(!coordinator.connectionState.isEncrypted)

            if coordinator.identity != nil {
                Button {
                    showScanner = true
                } label: {
                    Label("جفت‌سازی مجدد با QR جدید", systemImage: "qrcode.viewfinder")
                }
            }
        }
    }

    private var logsSection: some View {
        Section("گزارش رویدادها") {
            if coordinator.logs.isEmpty {
                Text("رویدادی ثبت نشده است.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(coordinator.logs.prefix(15), id: \.self) { log in
                    Text(log)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var statusColor: Color {
        switch coordinator.connectionState {
        case .encrypted: return .green
        case .connecting, .authenticating, .scanning: return .orange
        case .error, .bluetoothUnavailable: return .red
        case .idle: return .gray
        }
    }

    private var statusTitle: String {
        switch coordinator.connectionState {
        case .idle: return "آماده اتصال"
        case .bluetoothUnavailable(let msg): return msg
        case .scanning: return "در حال جستجوی اندروید..."
        case .connecting: return "در حال برقراری اتصال BLE..."
        case .authenticating: return "در حال احراز هویت رمزنگاری‌شده..."
        case .encrypted: return "متصل و رمزنگاری‌شده (E2EE)"
        case .error(let msg): return "خطا: \(msg)"
        }
    }
}
