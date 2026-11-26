import SwiftUI

struct MessagesView: View {
    @EnvironmentObject private var coordinator: BridgeCoordinator
    @Binding var prefillRecipient: String?

    @State private var searchText = ""
    @State private var showCompose = false
    @State private var composeAddress = ""
    @State private var copiedOtpId: String?

    private var filteredThreads: [SmsThread] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return coordinator.groupedThreads }
        return coordinator.groupedThreads.filter { thread in
            thread.displayName.lowercased().contains(query) ||
            thread.address.lowercased().contains(query) ||
            (thread.latestMessage?.body.lowercased().contains(query) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if filteredThreads.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "message")
                            .font(.largeTitle)
                            .foregroundStyle(.secondary)
                        Text("پیامکی همگام‌سازی نشده است")
                            .foregroundStyle(.secondary)
                        if coordinator.connectionState.isEncrypted {
                            Button("همگام‌سازی") {
                                coordinator.syncAll()
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                } else {
                    List {
                        if let otpMsg = coordinator.latestOtpMessage, let otp = otpMsg.extractedOtp {
                            Section {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("کد تایید از \(otpMsg.displayName)")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text(otp)
                                            .font(.title2.bold().monospacedDigit())
                                    }
                                    Spacer()
                                    Button {
                                        UIPasteboard.general.string = otp
                                        copiedOtpId = otpMsg.id
                                    } label: {
                                        Label(copiedOtpId == otpMsg.id ? "کپی شد" : "کپی کد", systemImage: "doc.on.doc")
                                    }
                                    .buttonStyle(.borderedProminent)
                                }
                                .padding(.vertical, 4)
                            }
                        }

                        ForEach(filteredThreads) { thread in
                            NavigationLink {
                                ConversationDetailView(thread: thread)
                            } label: {
                                let threadUnread = coordinator.unreadCount(for: thread)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        if threadUnread > 0 {
                                            Circle()
                                                .fill(Color.accentColor)
                                                .frame(width: 8, height: 8)
                                        }
                                        Text(thread.displayName)
                                            .font(threadUnread > 0 ? .headline.bold() : .headline)
                                        Spacer()
                                        if threadUnread > 0 {
                                            Text("\(threadUnread)")
                                                .font(.caption2.bold())
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.accentColor)
                                                .foregroundStyle(.white)
                                                .clipShape(Capsule())
                                        }
                                        if let date = thread.latestMessage?.date {
                                            Text(date, style: .time)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(thread.latestMessage?.body ?? "")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                                .padding(.vertical, 2)
                            }
                        }
                    }
                    .searchable(text: $searchText, prompt: "جستجو در پیامک‌ها")
                }
            }
            .navigationTitle("پیامک‌ها")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        composeAddress = prefillRecipient ?? ""
                        showCompose = true
                    } label: {
                        Image(systemName: "square.and.pencil")
                    }
                }
            }
            .onChange(of: prefillRecipient) { newValue in
                if let value = newValue, !value.isEmpty {
                    composeAddress = value
                    prefillRecipient = nil
                    showCompose = true
                }
            }
            .sheet(isPresented: $showCompose) {
                ComposeSmsSheet(initialAddress: composeAddress)
            }
        }
    }
}

struct ConversationDetailView: View {
    @EnvironmentObject private var coordinator: BridgeCoordinator
    let thread: SmsThread

    @State private var draft = ""
    @State private var selectedSlot = 0

    private var liveMessages: [SmsMessageItem] {
        coordinator.groupedThreads.first(where: { $0.id == thread.id })?.messages ?? thread.messages
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(liveMessages) { msg in
                            messageBubble(msg)
                                .id(msg.id)
                        }
                    }
                    .padding()
                }
                .onChange(of: liveMessages.count) { _ in
                    if let last = liveMessages.last {
                        withAnimation {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }

            Divider()

            VStack(spacing: 8) {
                if let sims = coordinator.bridgeStatus?.sims, sims.count > 1 {
                    Picker("سیم‌کارت", selection: $selectedSlot) {
                        ForEach(sims) { sim in
                            Text("SIM \(sim.slot + 1): \(sim.carrier)").tag(sim.slot)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                HStack(spacing: 8) {
                    TextField("متن پیامک...", text: $draft, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)

                    Button {
                        let text = draft
                        draft = ""
                        coordinator.sendSms(to: thread.address, body: text, simSlot: selectedSlot)
                    } label: {
                        Image(systemName: "paperplane.fill")
                            .padding(10)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !coordinator.connectionState.isEncrypted)
                }
            }
            .padding()
            .background(.ultraThinMaterial)
        }
        .navigationTitle(thread.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            coordinator.markThreadRead(thread)
            if let sims = coordinator.bridgeStatus?.sims,
               !sims.isEmpty,
               !sims.contains(where: { $0.slot == selectedSlot }) {
                selectedSlot = sims[0].slot
            }
        }
    }

    private func messageBubble(_ msg: SmsMessageItem) -> some View {
        HStack {
            if msg.isOutgoing { Spacer(minLength: 48) }
            VStack(alignment: .leading, spacing: 4) {
                Text(msg.body)
                    .font(.body)
                HStack(spacing: 6) {
                    Text("SIM \(msg.simSlot + 1)")
                    Text(msg.date, style: .time)
                    if let otp = msg.extractedOtp {
                        Button("کپی \(otp)") {
                            UIPasteboard.general.string = otp
                        }
                        .font(.caption2.bold())
                    }
                }
                .font(.caption2)
                .foregroundStyle(msg.isOutgoing ? Color.white.opacity(0.8) : Color.secondary)
            }
            .padding(10)
            .background(msg.isOutgoing ? Color.accentColor : Color.secondary.opacity(0.15))
            .foregroundStyle(msg.isOutgoing ? .white : .primary)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            if !msg.isOutgoing { Spacer(minLength: 48) }
        }
    }
}

struct ComposeSmsSheet: View {
    @EnvironmentObject private var coordinator: BridgeCoordinator
    @Environment(\.dismiss) private var dismiss

    @State var address: String
    @State private var bodyText = ""
    @State private var simSlot = 0

    init(initialAddress: String) {
        _address = State(initialValue: initialAddress)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("گیرنده") {
                    TextField("شماره تلفن (مثلاً 0912...)", text: $address)
                        .keyboardType(.phonePad)
                }
                if let sims = coordinator.bridgeStatus?.sims, !sims.isEmpty {
                    Section("سیم‌کارت") {
                        Picker("انتخاب سیم‌کارت", selection: $simSlot) {
                            ForEach(sims) { sim in
                                Text(sim.displayTitle).tag(sim.slot)
                            }
                        }
                    }
                }
                Section("متن پیامک") {
                    TextEditor(text: $bodyText)
                        .frame(minHeight: 120)
                }
            }
            .navigationTitle("پیامک جدید")
            .onAppear {
                if let sims = coordinator.bridgeStatus?.sims,
                   !sims.isEmpty,
                   !sims.contains(where: { $0.slot == simSlot }) {
                    simSlot = sims[0].slot
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("بستن") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("ارسال") {
                        coordinator.sendSms(to: address, body: bodyText, simSlot: simSlot)
                        dismiss()
                    }
                    .disabled(
                        address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        !coordinator.connectionState.isEncrypted
                    )
                }
            }
        }
    }
}
