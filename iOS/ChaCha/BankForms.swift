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
    let openPayroll: () -> Void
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
                Button(action: openPayroll) { Label("Зарплата всем сотрудникам", systemImage: "person.2") }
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
        case .transfer: return sources.filter { $0.id != account }.map { Recipient(name: "\($0.name) · \($0.id.suffix(4))", id: $0.id, unp: nil) }
        case .domestic, .instant:
            let real = bank.counterparties.map { Recipient(name: "\($0.name) · \($0.account.suffix(4))", id: $0.account, unp: $0.unp) }
            return real.isEmpty ? Recipient.directory : real
        case .erip: return [Recipient(name: "Демо-госпошлина", id: "BY02BPSB30121962750139330000", unp: nil)]
        case .salary, .card: return [Recipient(name: "Получатель 01", id: "BY02BPSB30121962750139330000", unp: nil)]
        case .domesticFX: return [Recipient(name: "Орбита Демо", id: "DEMO-USD-103", unp: nil)]
        case .abroad: return [Recipient(name: "Спутник Демо", id: "DEMO-RUB-104", unp: nil)]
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
                       details: party.unp.map { ["УНП": $0] } ?? [:])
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
                            if entry.documentType == "PAYROLL_REGISTRY" {
                                Text("Откройте этот черновик в чате или в разделе «Платежи → Зарплата всем сотрудникам».")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            } else {
                                Button("Проверить и отправить") { review = entry }
                            }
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

    var body: some View {
        Form {
            Section("Проверьте данные") { EntryFields(entry: entry) }
            if let error { Text(error).foregroundStyle(.red).accessibilityIdentifier("confirmation-error") }
            if let result {
                Section {
                    Label(result.caption + " в симуляции", systemImage: "checkmark.circle")
                    Button("Готово") { dismiss() }
                }
            } else {
                Section {
                    Button(entry.amount == nil ? "Подтвердить отправку" : "Подтвердить платёж") {
                        do {
                            try bank.confirm(entry)
                            result = entry.amount == nil ? .processing : .executed
                            completed()
                        } catch { self.error = error.localizedDescription }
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
    }
}

#Preview("Платежи") {
    NavigationStack {
        PaymentsView(bank: Bank(), openPayroll: {})
    }
    .tint(Theme.accent)
}
