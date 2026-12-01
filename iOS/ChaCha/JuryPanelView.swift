import SwiftUI

struct JuryPanelView: View {
    @Bindable var bank: Bank
    @State private var serverURL: String = ""
    @State private var checkingServer = false
    @State private var expandedAuditIds: Set<Int> = []

    var body: some View {
        List {
            serverSection
            clientPickerSection
            faultInjectionSection
            auditLogSection
        }
        .navigationTitle("Пульт жюри и Аудит")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            serverURL = bank.api.baseURLString
            Task { await bank.syncBackendHealthAndData() }
        }
    }

    private var serverSection: some View {
        Section {
            HStack(spacing: 10) {
                Circle()
                    .fill(bank.isBackendConnected ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
                VStack(alignment: .leading, spacing: 2) {
                    Text(bank.backendStatusText)
                        .font(.subheadline.weight(.semibold))
                    Text("\(bank.ollamaStatusText) · Whisper: \(bank.whisperReady ? "готов" : "резерв iOS Speech")")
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
                    checkingServer = false
                }
            } label: {
                HStack {
                    Label("Сохранить и проверить связь", systemImage: "antenna.radiowaves.left.and.right")
                    if checkingServer {
                        Spacer()
                        ProgressView()
                    }
                }
            }
        } header: {
            Text("Сервер ноутбука (RTX 5060 / FastAPI)")
        } footer: {
            Text("Впишите IP ноутбука с запущенным run_server.py. Если ноутбук не подключён — все 10 клиентов, SMS-коды и аудит работают автономно на iPhone.")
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
