import SwiftUI

struct CallsAndContactsView: View {
    @EnvironmentObject private var coordinator: BridgeCoordinator
    let onSendSmsToNumber: (String) -> Void

    @State private var segment = 0
    @State private var searchText = ""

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
                            Button("پیامک") {
                                onSendSmsToNumber(item.number)
                            }
                            .tint(.blue)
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
                            HStack {
                                Text(phone)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                Spacer()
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
