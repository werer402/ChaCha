import SwiftUI

enum PaymentKind: String, CaseIterable, Identifiable {
    case domestic, transfer, instant, erip, salary, card, domesticFX, abroad

    var id: String { rawValue }
    var title: String {
        switch self {
        case .domestic, .domesticFX: "Внутри РБ"
        case .transfer: "Между своими счетами"
        case .instant: "Мгновенный платёж"
        case .erip: "ЕРИП"
        case .salary: "Зарплата"
        case .card: "Перевод на карту"
        case .abroad: "За пределы РБ"
        }
    }

    var caption: String {
        switch self {
        case .domestic: "В белорусских рублях"
        case .domesticFX: "В иностранной валюте"
        case .transfer: "Между учебными счетами BYN"
        case .instant: "Платёж 24/7 в симуляции"
        case .erip: "Оплата по учебному идентификатору"
        case .salary: "Выплаты физическим лицам"
        case .card: "Для владельцев корпоративных карт"
        case .abroad: "В российских рублях"
        }
    }

    var currency: String {
        switch self {
        case .domesticFX: "USD"
        case .abroad: "RUB"
        default: "BYN"
        }
    }
}

struct Recipient: Identifiable {
    let name: String
    let id: String
    let unp: String?

    static let directory = [
        Recipient(name: "Маяк Демо", id: "DEMO-BYN-101", unp: "DEMO-101"),
        Recipient(name: "Линия Демо", id: "DEMO-BYN-102", unp: "DEMO-102")
    ]
}

struct PaymentsView: View {
    let bank: Bank
    @State private var foreign = false

    var body: some View {
        List {
            Section {
                Picker("Группа платежей", selection: $foreign) {
                    Text("Рублёвые").tag(false)
                    Text("Валютные").tag(true)
                }
                .pickerStyle(.segmented)
            }
            Section("Платежи") {
                ForEach(foreign ? [PaymentKind.domesticFX, .abroad] : [.domestic, .transfer, .instant, .erip]) { kind in
                    link(kind)
                }
            }
            Section("Другие операции") {
                link(.salary)
                if !foreign { link(.card) }
            }
        }
        .navigationTitle("Платежи")
    }

    private func link(_ kind: PaymentKind) -> some View {
        NavigationLink {
            PaymentForm(bank: bank, kind: kind)
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.title)
                Text(kind.caption).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

struct PaymentForm: View {
    let bank: Bank
    let kind: PaymentKind
    @State private var account = ""
    @State private var receiver = ""
    @State private var amount = ""
    @State private var purpose = ""
    @State private var review: Entry?

    private var sources: [Account] { bank.accounts.filter { $0.currency == kind.currency } }
    private var recipients: [Recipient] {
        switch kind {
        case .transfer: sources.filter { $0.id != account }.map { Recipient(name: $0.name, id: $0.id, unp: nil) }
        case .domestic, .instant: Recipient.directory
        case .erip: [Recipient(name: "Демо-госпошлина", id: "DEMO-ERIP", unp: nil)]
        case .salary, .card: [Recipient(name: "Получатель 01", id: "DEMO-RECIPIENT-01", unp: nil)]
        case .domesticFX: [Recipient(name: "Орбита Демо", id: "DEMO-USD-103", unp: nil)]
        case .abroad: [Recipient(name: "Спутник Демо", id: "DEMO-RUB-104", unp: nil)]
        }
    }

    private var validated: Bool {
        guard let value = cents(amount), value > 0 else { return false }
        return sources.contains(where: { $0.id == account }) &&
            recipients.contains(where: { $0.id == receiver }) &&
            !purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Form {
            Section("Реквизиты") {
                Picker("Счёт списания", selection: $account) {
                    ForEach(sources) { Text($0.name).tag($0.id) }
                }
                Picker("Получатель", selection: $receiver) {
                    ForEach(recipients) { Text($0.name).tag($0.id) }
                }
            }
            Section("Сумма и назначение") {
                TextField("Сумма в \(kind.currency)", text: $amount).keyboardType(.decimalPad)
                TextField("Назначение", text: $purpose, axis: .vertical)
            }
            Section {
                Button("Проверить платёж", action: prepare).disabled(!validated)
            } footer: {
                Text("Учебные реквизиты. Списание выполняется в симуляции.")
            }
        }
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if account.isEmpty {
                account = sources.first(where: { $0.id == bank.selectedAccount })?.id ?? sources.first?.id ?? ""
            }
            chooseRecipient()
        }
        .onChange(of: account) { _, _ in chooseRecipient() }
        .sheet(item: $review) { entry in
            NavigationStack {
                ReviewView(bank: bank, entry: entry, canSaveDraft: true, completed: { amount = ""; purpose = "" })
            }
        }
    }

    private func chooseRecipient() {
        if !recipients.contains(where: { $0.id == receiver }) { receiver = recipients.first?.id ?? "" }
    }

    private func prepare() {
        guard validated, let party = recipients.first(where: { $0.id == receiver }), let value = cents(amount) else { return }
        review = Entry(title: kind.title, party: party.name, purpose: purpose.trimmingCharacters(in: .whitespacesAndNewlines),
                       account: account, destination: party.id, amount: value, currency: kind.currency,
                       details: party.unp.map { ["УНП": $0] } ?? [:], confirmationMethod: kind == .card ? .sms : .signature)
    }
}

struct EntryFields: View {
    let entry: Entry

    var body: some View {
        if !entry.party.isEmpty { LabeledContent(entry.incoming ? "Отправитель" : "Получатель", value: entry.party) }
        if let amount = entry.amount, let currency = entry.currency { LabeledContent("Сумма", value: money(amount, currency)) }
        if let account = entry.account { LabeledContent("Счёт", value: account) }
        if let destination = entry.destination { LabeledContent("Счёт контрагента", value: destination) }
        if !entry.purpose.isEmpty { LabeledContent("Назначение", value: entry.purpose) }
        ForEach(entry.details.keys.sorted(), id: \.self) { key in
            LabeledContent(key, value: entry.details[key, default: ""])
        }
    }
}

struct DocumentView: View {
    let bank: Bank
    let id: Entry.ID
    @State private var review: Entry?

    var body: some View {
        Group {
            if let entry = bank.entries.first(where: { $0.id == id }) {
                List {
                    Section {
                        LabeledContent("Статус", value: entry.status.caption)
                        LabeledContent("Дата", value: entry.date.formatted(date: .numeric, time: .omitted))
                        EntryFields(entry: entry)
                    }
                    Section {
                        Button(entry.favorite ? "Убрать из избранного" : "В избранное", systemImage: entry.favorite ? "star.slash" : "star") {
                            bank.toggleFavorite(id)
                        }
                        if [.draft, .pending].contains(entry.status) {
                            Button("Проверить и отправить") { review = entry }
                        }
                    }
                }
                .navigationTitle(entry.title)
                .navigationBarTitleDisplayMode(.inline)
            } else {
                ContentUnavailableView("Документ не найден", systemImage: "doc")
            }
        }
        .sheet(item: $review) { entry in
            NavigationStack { ReviewView(bank: bank, entry: entry, canSaveDraft: false) }
        }
    }
}

struct ReviewView: View {
    @Environment(\.dismiss) private var dismiss
    let bank: Bank
    let entry: Entry
    let canSaveDraft: Bool
    var completed: () -> Void = {}
    @State private var error: String?
    @State private var result: Status?
    @State private var approval: Bank.Approval?
    @State private var code = ""

    var body: some View {
        Form {
            Section("Проверьте данные") { EntryFields(entry: entry) }
            if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("confirmation-error") }
            if let result {
                Section {
                    Label(result.caption + " в симуляции", systemImage: "checkmark.circle")
                    Button("Готово") { dismiss() }
                }
            } else if let approval {
                Section(approval.method == .sms ? "SMS-код" : "Тестовая ЭЦП") {
                    if let demoCode = approval.code {
                        Text("Код симулятора: \(demoCode). Действует две минуты.")
                        SecureField("Введите шесть цифр", text: $code)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                    } else {
                        Text("Проверьте данные и подпишите документ тестовой ЭЦП.")
                    }
                    Button(approval.method == .sms ? "Подтвердить по SMS" : "Подписать тестовой ЭЦП") {
                        submit(approval)
                    }
                    .disabled(approval.method == .sms && code.trimmingCharacters(in: .whitespacesAndNewlines).count != 6)
                    Button("Вернуться к проверке") {
                        bank.cancel(approval)
                        self.approval = nil
                        error = nil
                    }
                }
            } else {
                Section {
                    Button(entry.method == .sms ? "Запросить SMS-код" : "Перейти к подписанию") {
                        error = nil
                        code = ""
                        do { approval = try bank.beginConfirmation(for: entry) }
                        catch { self.error = error.localizedDescription }
                    }
                    if canSaveDraft {
                        Button("Сохранить черновик") {
                            bank.saveDraft(entry)
                            completed()
                            dismiss()
                        }
                    }
                } footer: {
                    Text("Операция выполняется только в учебном режиме.")
                }
            }
        }
        .navigationTitle(entry.amount == nil ? "Проверка заявки" : "Проверка платежа")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if result == nil { ToolbarItem(placement: .cancellationAction) { Button("Отменить") { dismiss() } } }
        }
        .onDisappear {
            if let approval { bank.cancel(approval) }
        }
    }

    private func submit(_ approval: Bank.Approval) {
        error = nil
        let proof: Bank.Credentials = approval.method == .sms
            ? .sms(code.trimmingCharacters(in: .whitespacesAndNewlines)) : .demoSignature
        do {
            result = try bank.confirm(approval, with: proof)
            self.approval = nil
            completed()
        } catch {
            self.error = error.localizedDescription
            if let paymentError = error as? Bank.PaymentError,
               [.invalidApproval, .attemptsExhausted, .unavailable].contains(paymentError) {
                bank.cancel(approval)
                self.approval = nil
                code = ""
            }
        }
    }
}
