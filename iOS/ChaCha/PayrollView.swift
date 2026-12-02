import SwiftUI

struct PayrollView: View {
    @Bindable var bank: Bank
    @Environment(\.dismiss) private var dismiss
    @AppStorage("ChaCha.iOS.payrollSession.v1") private var sessionId = UUID().uuidString
    @State private var offset = 0
    @State private var account: String?
    @State private var preview: PayrollPreview?
    @State private var approval: Approval?
    @State private var showApproval = false
    @State private var loadedQuery: Query?
    @State private var loadingDraft = false
    @State private var error: String?

    private struct Approval {
        let items: PayrollPreview
        let clientId: Int
        let sessionId: String
    }

    private struct Query: Equatable {
        let client: Int
        let period: String
        let account: String?
        let endpoint: String
        let revision: Int
    }

    private var period: Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Minsk") ?? .current
        return calendar.date(byAdding: .month, value: offset, to: .now) ?? .now
    }

    private var query: Query {
        let date = DateFormatter()
        date.calendar = Calendar(identifier: .gregorian)
        date.locale = Locale(identifier: "en_US_POSIX")
        date.timeZone = TimeZone(identifier: "Europe/Minsk")
        date.dateFormat = "yyyy-MM"
        return Query(client: bank.selectedClientId, period: date.string(from: period) + "-01",
                     account: account, endpoint: bank.api.baseURLString, revision: bank.financeRevision)
    }

    var body: some View {
        List {
            Section {
                FinanceHero(title: "Зарплатный проект", subtitle: bank.activeClient.shortTitle, icon: "person.2.fill") {
                    Text("Ведомость, начисления и взносы").font(.footnote.weight(.medium))
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            }

            Section {
                Picker("Организация", selection: $bank.selectedClientId) {
                    ForEach(bank.clients) { profile in Text(profile.shortTitle).tag(profile.id) }
                }
                Picker("Расчётный месяц", selection: $offset) {
                    Text("Текущий").tag(0)
                    Text("Прошлый").tag(-1)
                    Text("Следующий").tag(1)
                }
                Picker("Счёт списания", selection: $account) {
                    Text("Основной").tag(nil as String?)
                    ForEach(bank.accounts.filter { $0.currency == "BYN" }) { option in
                        Text("\(option.name) · …\(option.id.suffix(4))").tag(Optional(option.id))
                    }
                }
            }

            if loadedQuery == query, let preview {
                Section {
                    if let id = preview.paidDocumentId {
                        Label("Ведомость №\(id) принята банком", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(Theme.chartPrimary)
                    } else if offset > 0 {
                        Text("Отправка станет доступна в расчётном месяце.").foregroundStyle(.secondary)
                    } else if (Decimal(string: preview.available) ?? 0) < (Decimal(string: preview.net) ?? 0) {
                        Label("Для выплаты не хватает средств на выбранном счёте.", systemImage: "exclamationmark.triangle")
                    } else {
                        Button {
                            Task { await prepare(query) }
                        } label: {
                            Label(loadingDraft ? "Готовлю ведомость…" : "Выплатить всем сотрудникам", systemImage: "paperplane.fill")
                                .font(.subheadline.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                        }
                        .disabled(loadingDraft)
                    }
                }
                PayrollDetails(data: preview)
            } else if loadedQuery != query {
                Section { ProgressView("Получаю ведомость…") }
            }
            if let error, loadedQuery == query {
                Section {
                    Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.secondary)
                    Button("Обновить ведомость") { Task { await load(query) } }
                }
            }
        }
        .navigationTitle("Зарплата")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Закрыть") { dismiss() }
            }
        }
        .navigationDestination(isPresented: $showApproval) {
            if let approval {
                PayrollApprovalView(bank: bank, data: approval.items, clientId: approval.clientId, sessionId: approval.sessionId) { _ in
                    Task { await load(query) }
                }
            }
        }
        .onChange(of: bank.selectedClientId) { _, _ in account = nil }
        .task(id: query) { await load(query) }
        .refreshable { await load(query) }
    }

    @MainActor private func load(_ request: Query) async {
        do {
            let result = try await bank.api.payroll(clientId: request.client, period: request.period, account: request.account)
            guard !Task.isCancelled, request == query else { return }
            preview = result
            error = nil
            loadedQuery = request
        } catch {
            guard !Task.isCancelled, request == query else { return }
            preview = nil
            self.error = error.localizedDescription
            loadedQuery = request
        }
    }

    @MainActor private func prepare(_ request: Query) async {
        guard !loadingDraft else { return }
        loadingDraft = true
        defer { loadingDraft = false }
        let scopedSession = "\(sessionId):\(request.client):\(request.account ?? bank.accounts.first?.id ?? "")"
        do {
            let result = try await bank.api.payroll(clientId: request.client, period: request.period,
                                                    account: request.account, sessionId: scopedSession)
            guard request == query else { return }
            preview = result
            error = nil
            if result.documentId != nil {
                approval = Approval(items: result, clientId: request.client, sessionId: scopedSession)
                showApproval = true
                bank.isBackendConnected = true
                await bank.refreshActiveClientFromBackend()
            }
        } catch {
            guard request == query else { return }
            self.error = error.localizedDescription
        }
    }
}

struct PayrollDetails: View {
    let data: PayrollPreview

    var body: some View {
        Section("За \(data.period) · \(data.employees.count) чел.") {
            LabeledContent("К выплате", value: financeMoney(data.net)).fontWeight(.semibold)
            LabeledContent("Начислено", value: financeMoney(data.gross))
            LabeledContent("На счёте", value: financeMoney(data.available))
            LabeledContent("По календарю", value: financeDay(data.paymentDate))
            VStack(alignment: .leading, spacing: 5) {
                Text(data.purpose)
                Text(data.account).font(.caption.monospaced()).foregroundStyle(.secondary)
            }
        }
        Section {
            LabeledContent("Подоходный налог", value: financeMoney(data.incomeTax))
            LabeledContent("Взносы сотрудников", value: financeMoney(data.employeeContribution))
            LabeledContent("Взносы работодателя", value: financeMoney(data.employerContribution))
            LabeledContent("Налоги и взносы", value: financeMoney(data.taxes)).fontWeight(.semibold)
            LabeledContent("Расход работодателя", value: financeMoney(data.employerCost))
            LabeledContent("По календарю", value: financeDay(data.taxDate))
        } header: {
            Text("Налоги и взносы")
        } footer: {
            let income = (data.rates["incomeTax"].flatMap(Double.init) ?? 0).formatted(.number.precision(.fractionLength(0...2)))
            let employee = (data.rates["employeeContribution"].flatMap(Double.init) ?? 0).formatted(.number.precision(.fractionLength(0...2)))
            let employer = (data.rates["employerContribution"].flatMap(Double.init) ?? 0).formatted(.number.precision(.fractionLength(0...2)))
            Text("Демо-ставки: подоходный \(income)%, сотрудник \(employee)%, работодатель \(employer)%. При отправке ведомости списываются выплаты сотрудникам. Налоги и взносы рассчитываются отдельно.")
        }
        Section("Сотрудники") {
            ForEach(data.employees) { employee in
                DisclosureGroup {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(employee.account).font(.caption.monospaced())
                        Text("\(employee.bank) · \(employee.bic)").font(.caption)
                        LabeledContent("Начислено", value: financeMoney(employee.gross))
                        LabeledContent("Подоходный", value: financeMoney(employee.incomeTax))
                        LabeledContent("Взнос сотрудника", value: financeMoney(employee.employeeContribution))
                        LabeledContent("Взнос работодателя", value: financeMoney(employee.employerContribution))
                        if let status = employee.status {
                            Label(status, systemImage: "checkmark.circle").foregroundStyle(Theme.chartPrimary)
                        }
                    }
                    .font(.subheadline)
                    .padding(.vertical, 4)
                } label: {
                    LabeledContent {
                        Text(financeMoney(employee.net)).font(.caption.weight(.semibold)).monospacedDigit()
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(employee.name).foregroundStyle(.primary)
                            Text(employee.role).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

struct PayrollApprovalView: View {
    let bank: Bank
    let data: PayrollPreview
    let clientId: Int
    let sessionId: String
    let onResolved: (Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var sms: RemoteSmsResponse?
    @State private var code = ""
    @State private var busy = false
    @State private var error: String?
    @State private var confirmation: String?
    @State private var cancelled = false

    var body: some View {
        List {
            if let confirmation {
                Section {
                    Label("Ведомость принята", systemImage: "checkmark.seal.fill").foregroundStyle(Theme.chartPrimary)
                    Text(confirmation).font(.subheadline)
                }
            }
            if let documentId = data.documentId, confirmation == nil, !cancelled {
                Section("Подтверждение ведомости №\(documentId)") {
                    if let sms {
                        Text("Получатель SMS · \(sms.maskedPhone)")
                        if let demo = sms.demoSmsCode {
                            LabeledContent("Код симулятора", value: demo).monospacedDigit()
                        }
                        TextField("Шестизначный код", text: $code)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                        Button("Подписать ведомость и отправить") {
                            Task { await confirm(documentId) }
                        }
                        .disabled(code.count != 6 || !code.utf8.allSatisfy { (48...57).contains($0) } || busy)
                    }
                    Button(sms == nil ? "Запросить SMS-код" : "Запросить новый код") {
                        Task { await requestCode(documentId) }
                    }
                    .disabled(busy)
                    Button("Отменить ведомость", role: .destructive) {
                        Task { await cancel(documentId) }
                    }
                    .disabled(busy)
                    if busy { ProgressView() }
                    if let error { Text(error).font(.subheadline).foregroundStyle(.red) }
                }
            }
            PayrollDetails(data: data)
        }
        .navigationTitle(data.documentId == nil ? "Расчёт зарплаты" : "Проверьте ведомость")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Готово") { dismiss() }.disabled(busy)
            }
        }
        .interactiveDismissDisabled(busy)
    }

    @MainActor private func requestCode(_ documentId: Int) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            sms = try await bank.api.requestSms(sessionId: sessionId, clientId: clientId, documentId: documentId)
            code = ""
        } catch {
            self.error = error.localizedDescription
        }
    }

    @MainActor private func confirm(_ documentId: Int) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            let result = try await bank.api.confirmSms(sessionId: sessionId, clientId: clientId,
                                                       documentId: documentId, smsCode: code)
            confirmation = result.reply
            code = ""
            sms = nil
            bank.isBackendConnected = true
            bank.financeRevision += 1
            onResolved(true)
            await bank.refreshActiveClientFromBackend()
        } catch {
            self.error = error.localizedDescription
        }
    }

    @MainActor private func cancel(_ documentId: Int) async {
        guard !busy else { return }
        busy = true
        error = nil
        defer { busy = false }
        do {
            try await bank.api.cancelDraft(sessionId: sessionId, clientId: clientId, documentId: documentId)
            cancelled = true
            onResolved(false)
            await bank.refreshActiveClientFromBackend()
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
