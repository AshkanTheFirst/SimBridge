import SwiftUI

struct CallsAndContactsView: View {
    @EnvironmentObject private var coordinator: BridgeCoordinator
    let onSendSmsToNumber: (String) -> Void

    @State private var segment = 0
    @State private var searchText = ""
    @State private var showDialer = false
    @State private var dialNumber = ""
    @State private var dialSimSlot = 0

    private var filteredContacts: [ContactItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return coordinator.contacts }
        return coordinator.contacts.filter { contact in
            contact.name.lowercased().contains(query) ||
            contact.phones.contains { $0.lowercased().contains(query) }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("بخش", selection: $segment) {
                    Text("گزارش تماس‌ها").tag(0)
                    Text("مخاطبین").tag(1)
                }
                .pickerStyle(.segmented)
                .padding()

                if segment == 0 {
                    callLogsList
                } else {
                    contactsList
                }
            }
            .navigationTitle(segment == 0 ? "گزارش تماس‌ها" : "مخاطبین")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        dialSimSlot = coordinator.bridgeStatus?.sims.first?.slot ?? 0
                        showDialer = true
                    } label: {
                        Label("شماره‌گیر", systemImage: "phone.badge.plus")
                    }
                }
            }
            .sheet(isPresented: $showDialer) {
                DialerSheet(initialNumber: dialNumber, initialSlot: dialSimSlot)
            }
        }
    }

    private var callLogsList: some View {
        Group {
            if coordinator.callLogs.isEmpty {
                ContentPlaceholder(icon: "phone.arrow.down.left", text: "گزارش تماسی همگام‌سازی نشده است")
            } else {
                List(coordinator.callLogs) { item in
                    HStack(spacing: 12) {
                        Image(systemName: iconName(for: item.callType))
                            .foregroundStyle(iconColor(for: item.callType))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.displayName)
                                .font(.headline)
                            Text(item.number)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 3) {
                            Text(item.date, style: .time)
                                .font(.caption)
                            Text("\(item.duration) ثانیه")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .swipeActions {
                        if !item.number.isEmpty {
                            Button("تماس") {
                                dialNumber = item.number
                                dialSimSlot = coordinator.bridgeStatus?.sims.first?.slot ?? 0
                                showDialer = true
                            }
                            .tint(.green)

                            Button("پیامک") {
                                onSendSmsToNumber(item.number)
                            }
                            .tint(.blue)
                        }
                    }
                    .onTapGesture {
                        if !item.number.isEmpty {
                            dialNumber = item.number
                            dialSimSlot = coordinator.bridgeStatus?.sims.first?.slot ?? 0
                            showDialer = true
                        }
                    }
                }
            }
        }
    }

    private var contactsList: some View {
        Group {
            if filteredContacts.isEmpty {
                ContentPlaceholder(icon: "person.2", text: "مخاطبی همگام‌سازی نشده است")
            } else {
                List(filteredContacts) { contact in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(contact.name)
                            .font(.headline)
                        ForEach(contact.phones, id: \.self) { phone in
                            HStack(spacing: 14) {
                                Text(phone)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button {
                                    dialNumber = phone
                                    dialSimSlot = coordinator.bridgeStatus?.sims.first?.slot ?? 0
                                    showDialer = true
                                } label: {
                                    Image(systemName: "phone.fill")
                                        .foregroundStyle(.green)
                                }
                                .buttonStyle(.borderless)
                                Button {
                                    onSendSmsToNumber(phone)
                                } label: {
                                    Image(systemName: "message")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
                .searchable(text: $searchText, prompt: "جستجوی مخاطب")
            }
        }
    }

    private func iconName(for callType: String) -> String {
        switch callType {
        case "incoming": return "phone.arrow.down.left"
        case "outgoing": return "phone.arrow.up.right"
        case "missed": return "phone.down.fill"
        case "rejected": return "xmark.circle.fill"
        default: return "phone"
        }
    }

    private func iconColor(for callType: String) -> Color {
        switch callType {
        case "missed", "rejected": return .red
        case "outgoing": return .blue
        default: return .green
        }
    }
}

private struct ContentPlaceholder: View {
    let icon: String
    let text: String

    var body: some View {
        VStack(spacing: 12) {
            Spacer()
            Image(systemName: icon)
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(text)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }
}

private struct DialerSheet: View {
    @EnvironmentObject private var coordinator: BridgeCoordinator
    @Environment(\.dismiss) private var dismiss

    @State private var number: String
    @State private var simSlot: Int

    init(initialNumber: String, initialSlot: Int) {
        _number = State(initialValue: initialNumber)
        _simSlot = State(initialValue: initialSlot)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("شماره تلفن") {
                    TextField("مثلاً 09123456789", text: $number)
                        .keyboardType(.phonePad)
                }
                if let sims = coordinator.bridgeStatus?.sims, !sims.isEmpty {
                    Section("انتخاب سیم‌کارت هواوی") {
                        Picker("سیم‌کارت", selection: $simSlot) {
                            ForEach(sims) { sim in
                                Text(sim.displayTitle).tag(sim.slot)
                            }
                        }
                    }
                }
                Section {
                    Button {
                        coordinator.makeCall(to: number, simSlot: simSlot)
                        dismiss()
                    } label: {
                        Label("برقراری تماس با خط هواوی", systemImage: "phone.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .disabled(
                        number.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        !coordinator.connectionState.isEncrypted
                    )
                }
            }
            .navigationTitle("تماس از طریق اندروید")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("بستن") { dismiss() }
                }
            }
        }
    }
}
