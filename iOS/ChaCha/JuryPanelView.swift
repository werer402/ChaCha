import SwiftUI

struct JuryPanelView: View {
    @Bindable var bank: Bank
    @State private var llmApiKey: String = ""
    @State private var llmBaseURL: String = "https://xerosharc.site/v1"
    @State private var llmModel: String = "claude-sonnet-4-6"
    @State private var showKeyPlain = false
    @State private var testingLlm = false
    @State private var llmTestResult: String? = nil
    @State private var llmTestOk = false

    @State private var serverURL: String = ""
    @State private var checkingServer = false
    @State private var expandedAuditIds: Set<Int> = []

    var body: some View {
        List {
            llmConfigSection
            serverSection
            clientPickerSection
            faultInjectionSection
            auditLogSection
        }
        .navigationTitle("Пульт жюри и Настройки")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            llmApiKey = bank.api.llmApiKey
            llmBaseURL = bank.api.llmBaseURL
            llmModel = bank.api.llmModel
            serverURL = bank.api.baseURLString
            Task { await bank.syncBackendHealthAndData() }
        }
    }

    private var llmConfigSection: some View {
        Section {
            HStack(spacing: 8) {
                Group {
                    if showKeyPlain {
                        TextField("Вставьте API-ключ", text: $llmApiKey)
                    } else {
                        SecureField("Вставьте API-ключ", text: $llmApiKey)
                    }
                }
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())

                Button {
                    showKeyPlain.toggle()
                } label: {
                    Image(systemName: showKeyPlain ? "eye.slash" : "eye")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            TextField("https://xerosharc.site/v1", text: $llmBaseURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())

            TextField("claude-sonnet-4-6", text: $llmModel)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.footnote.monospaced())

            Button {
                saveAndVerifyLlm()
            } label: {
                HStack {
                    Label("Сохранить ключ и проверить модель", systemImage: "sparkles")
                        .fontWeight(.semibold)
                    if testingLlm {
                        Spacer()
                        ProgressView()
                    }
                }
            }
            .disabled(testingLlm)

            if let llmTestResult {
                Text(llmTestResult)
                    .font(.caption)
                    .foregroundStyle(llmTestOk ? Color.green : Color.red)
            }
        } header: {
            Text("API нейросети (OpenAI / Claude)")
        } footer: {
            Text("Ключ сохраняется локально на iPhone (и передаётся на FastAPI-сервер, если он подключён). С этим ключом claude-sonnet-4-6 работает сразу даже без запущенного ноутбука!")
        }
    }

    private func saveAndVerifyLlm() {
        bank.api.llmApiKey = llmApiKey
        bank.api.llmBaseURL = llmBaseURL
        bank.api.llmModel = llmModel
        llmTestResult = nil
        testingLlm = true

        Task {
            if bank.isBackendConnected {
                _ = try? await bank.api.pushLlmConfigToBackend()
            }
            do {
                let answer = try await bank.api.directLlmCompletion(
                    messages: [
                        ["role": "system", "content": "Отвечай кратко на русском."],
                        ["role": "user", "content": "Напиши: Готов к работе"],
                    ],
                    temperature: 0.1,
                    timeout: 18.0
                )
                await MainActor.run {
                    llmTestOk = true
                    llmTestResult = "✓ \(bank.api.llmModel) подключена: «\(answer.prefix(80))»"
                    testingLlm = false
                }
                await bank.syncBackendHealthAndData()
            } catch {
                await MainActor.run {
                    llmTestOk = false
                    llmTestResult = "Ошибка подключения: \(error.localizedDescription)"
                    testingLlm = false
                }
            }
        }
    }

    private var serverSection: some View {
        Section {
            HStack(spacing: 10) {
                Circle()
                    .fill(bank.isBackendConnected ? Color.green : (bank.api.hasDirectLlmKey ? Color.blue : Color.orange))
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bank.isBackendConnected ? bank.backendStatusText : (bank.api.hasDirectLlmKey ? "Прямой режим iPhone → \(bank.api.llmModel)" : bank.backendStatusText))
                        .font(.subheadline.weight(.semibold))
                    Text("\(bank.ollamaStatusText) · Голос: \(bank.whisperReady ? "Whisper" : "iOS Speech")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            TextField("http://192.168.1.10:8000", text: $serverURL)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.subheadline.monospaced())

            Button {
                bank.api.baseURLString = serverURL
                checkingServer = true
                Task {
                    await bank.syncBackendHealthAndData()
                    if bank.isBackendConnected && bank.api.hasDirectLlmKey {
                        _ = try? await bank.api.pushLlmConfigToBackend()
                    }
                    checkingServer = false
                }
            } label: {
                HStack {
                    Label("Подключить FastAPI сервер ноутбука", systemImage: "antenna.radiowaves.left.and.right")
                    if checkingServer {
                        Spacer()
                        ProgressView()
                    }
                }
            }
        } header: {
            Text("Сервер ноутбука (опционально по Wi-Fi)")
        }
    }

    private var clientPickerSection: some View {
        Section("Синтетические клиенты из папки «Хакатон» (10)") {
            ForEach(bank.clients) { client in
                Button {
                    bank.selectedClientId = client.id
                } label: {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: bank.selectedClientId == client.id ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(bank.selectedClientId == client.id ? Theme.accent : .secondary)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(client.shortTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("ID \(client.id) · УНП \(client.unp) · \(client.juryScenarioHint)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var faultInjectionSection: some View {
        Section {
            Toggle("Глобальная ошибка API 500", isOn: faultBinding(\.global500))
            Toggle("Ошибка 500 на /documents (история)", isOn: faultBinding(\.documents500))
            Toggle("Ошибка 500 на /balance (остатки)", isOn: faultBinding(\.balance500))
            Toggle("Ошибка 500 на /sign (подписание)", isOn: faultBinding(\.sign500))

            Button(role: .destructive) {
                bank.resetAllToSeed()
            } label: {
                Label("Сбросить счета, документы и сбои к началу демо", systemImage: "arrow.counterclockwise")
            }
        } header: {
            Text("Проверка устойчивости к сбоям (16 баллов)")
        } footer: {
            Text("Включите ошибку 500 и попросите агента найти платёж — агент объяснит сбой без стектрейса и ответит на вопрос «Почему ты так решил?».")
        }
    }

    private var auditLogSection: some View {
        Section {
            HStack {
                Text("Записей в журнале: \(bank.displayedAuditLogs.count)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Обновить") {
                    Task { await bank.syncBackendHealthAndData() }
                }
                .font(.caption.weight(.semibold))
            }

            if bank.displayedAuditLogs.isEmpty {
                Text("Событий пока нет — выполните любой запрос в чате ИИ-агента.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(bank.displayedAuditLogs.prefix(50)) { event in
                    auditRow(event)
                }
            }
        } header: {
            Text("Структурированный аудит-лог (8 баллов)")
        }
    }

    private func auditRow(_ event: RemoteAuditEntry) -> some View {
        let expanded = expandedAuditIds.contains(event.id)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(event.eventType)
                    .font(.caption2.monospaced().weight(.bold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(badgeColor(for: event).opacity(0.14), in: Capsule())
                    .foregroundStyle(badgeColor(for: event))

                if let code = event.statusCode {
                    Text("HTTP \(code)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .foregroundStyle(code >= 400 ? .red : .secondary)
                }

                Spacer()

                if let ms = event.durationMs {
                    Text(String(format: "%.1f мс", ms))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Text(event.summary)
                .font(.footnote.weight(.medium))

            if let reqId = event.requestId {
                Text("X-Request-ID: \(reqId)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let idem = event.idempotencyKey {
                Text("X-Idempotency-Key: \(idem)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if expanded {
                Text(event.prettyDetailsJSON)
                    .font(.caption2.monospaced())
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if expanded { expandedAuditIds.remove(event.id) }
            else { expandedAuditIds.insert(event.id) }
        }
    }

    private func badgeColor(for event: RemoteAuditEntry) -> Color {
        if (event.statusCode ?? 200) >= 400 || event.eventType.contains("ERROR") || event.eventType.contains("REJECT") {
            return .red
        }
        if event.eventType == "DOCUMENT_SIGNED" || event.eventType == "USER_CONFIRMED" {
            return .green
        }
        if event.eventType == "SMS_SENT" || event.eventType == "DRAFT_CREATED" {
            return Theme.accent
        }
        return Theme.navy
    }

    private func faultBinding(_ keyPath: WritableKeyPath<RemoteFaultConfig, Bool>) -> Binding<Bool> {
        Binding(
            get: { bank.faults[keyPath: keyPath] },
            set: { newValue in
                var copy = bank.faults
                copy[keyPath: keyPath] = newValue
                Task { await bank.applyFaults(copy) }
            }
        )
    }
}
