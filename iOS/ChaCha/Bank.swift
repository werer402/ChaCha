import Foundation
#if os(iOS)
import Observation
#endif

enum Status: String, CaseIterable, Codable, Identifiable {
    case executed = "Исполненные", pending = "На подпись", signed = "Подписанные"
    case processing = "В обработке", rejected = "Отказанные", draft = "Черновики"

    var id: String { rawValue }
    var caption: String {
        switch self {
        case .executed: "Исполнен"
        case .signed: "Подписан"
        case .rejected: "Отказан"
        case .draft: "Черновик"
        default: rawValue
        }
    }
}

enum Direction: String, CaseIterable, Identifiable {
    case all = "Все", income = "Поступления", outgoing = "Списания"
    var id: String { rawValue }
}

struct Account: Identifiable, Codable {
    let id: String
    let name: String
    let currency: String
    var balance: Int
}

enum ConfirmationMethod: String, Codable {
    case sms, signature
}

struct Entry: Identifiable, Codable, Equatable {
    var id = UUID()
    var date = Date()
    var status: Status = .draft
    var title: String
    var party: String = ""
    var purpose: String = ""
    var account: String? = nil
    var destination: String? = nil
    var amount: Int? = nil
    var currency: String? = nil
    var incoming = false
    var favorite = false
    var details: [String: String] = [:]
    var confirmationMethod: ConfirmationMethod? = nil

    var method: ConfirmationMethod {
        confirmationMethod ?? (title == "Перевод на карту" ? .sms : .signature)
    }
}

enum Period: String, CaseIterable, Identifiable {
    case all = "За всё время", today = "Сегодня", week = "Неделя", month = "Месяц"
    case threeMonths = "Три месяца", custom = "Выбрать период"
    var id: String { rawValue }
}

struct Filters {
    var period: Period = .all
    var from = Date()
    var to = Date()
    var minimum = ""
    var maximum = ""
    var party = ""
    var unp = ""
    var number = ""
    var purpose = ""

    func includes(_ entry: Entry, now: Date = .now) -> Bool {
        let calendar = Calendar.current
        let date = calendar.startOfDay(for: entry.date)
        let end = calendar.startOfDay(for: now)
        let start = switch period {
        case .all: Date.distantPast
        case .today: end
        case .week: calendar.date(byAdding: .day, value: -6, to: end) ?? end
        case .month: calendar.date(byAdding: .month, value: -1, to: end) ?? end
        case .threeMonths: calendar.date(byAdding: .month, value: -3, to: end) ?? end
        case .custom: calendar.startOfDay(for: from)
        }
        let limit = period == .custom ? calendar.startOfDay(for: to) : end
        if period != .all && !(date >= start && date <= limit) { return false }
        if let lower = cents(minimum), (entry.amount ?? -1) < lower { return false }
        if let upper = cents(maximum), (entry.amount ?? Int.max) > upper { return false }
        return [(party, entry.party), (unp, entry.details["УНП"] ?? ""),
                (number, entry.destination ?? ""), (purpose, entry.purpose)].allSatisfy {
            let query = $0.0.trimmingCharacters(in: .whitespacesAndNewlines)
            return query.isEmpty || $0.1.localizedCaseInsensitiveContains(query)
        }
    }

    var error: String? {
        if period == .custom && Calendar.current.startOfDay(for: from) > Calendar.current.startOfDay(for: to) {
            return "Проверьте даты периода."
        }
        if [minimum, maximum].contains(where: { !$0.isEmpty && cents($0) == nil }) {
            return "Укажите суммы с точностью до двух знаков."
        }
        if let lower = cents(minimum), let upper = cents(maximum), lower > upper {
            return "Начальная сумма больше конечной."
        }
        return nil
    }
}

func cents(_ input: String) -> Int? {
    let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
    let pattern = #"^(?:[0-9]+|[0-9]{1,3}(?:[ \u00A0\u202F][0-9]{3})+)([.,][0-9]{1,2})?$"#
    guard raw.range(of: pattern, options: .regularExpression) != nil else { return nil }
    let value = raw.filter { !$0.isWhitespace }.replacingOccurrences(of: ",", with: ".")
    let parts = value.split(separator: ".")
    guard parts[0].count <= 9, let whole = Int(parts[0]) else { return nil }
    let fraction = parts.count == 2 ? parts[1] : ""
    return whole * 100 + (Int(fraction) ?? 0) * (fraction.count == 1 ? 10 : 1)
}

func money(_ amount: Int, _ currency: String) -> String {
    let value = Decimal(amount) / 100
    let formatted = value.formatted(.number.precision(.fractionLength(2)).locale(Locale(identifier: "ru_RU")))
    return "\(formatted) \(currency)"
}

struct HistoryEvent: Identifiable, Codable {
    var id = UUID()
    var date = Date()
    var action: String
}

#if os(iOS)
@Observable
#endif
final class Bank {
    private struct Snapshot: Codable {
        var accounts: [Account]
        var entries: [Entry]
        var journal: [HistoryEvent] = []
        var messages: [HistoryEvent] = []
    }

    private let defaults: UserDefaults
    private let key = "ChaCha.iOS.bank.v1"
    private var snapshot: Snapshot
    private var approvals: [UUID: PendingApproval] = [:]
    var accounts: [Account] { snapshot.accounts }
    var entries: [Entry] { snapshot.entries }
    var journal: [HistoryEvent] { snapshot.journal }
    var messages: [HistoryEvent] { snapshot.messages }
    var selectedAccount = "DEMO-BYN-01"
    var activeAccount: Account { accounts.first(where: { $0.id == selectedAccount }) ?? accounts[0] }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key), let stored = try? JSONDecoder().decode(Snapshot.self, from: data), !stored.accounts.isEmpty {
            snapshot = stored
        } else {
            snapshot = Self.seed()
        }
    }

    private static func seed() -> Snapshot {
        let accounts = [
            Account(id: "DEMO-BYN-01", name: "Основной счёт", currency: "BYN", balance: 300000),
            Account(id: "DEMO-BYN-02", name: "Резерв", currency: "BYN", balance: 20000),
            Account(id: "DEMO-USD-03", name: "Счёт в долларах", currency: "USD", balance: 45000),
            Account(id: "DEMO-RUB-04", name: "Счёт в российских рублях", currency: "RUB", balance: 1200000),
        ]
        let past = Calendar.current.date(byAdding: .day, value: -2, to: .now) ?? .now
        return Snapshot(accounts: accounts, entries: [
            Entry(status: .pending, title: "Платёжное поручение", party: "Линия Демо",
                  purpose: "Расходные материалы", account: accounts[0].id, destination: "DEMO-BYN-102",
                  amount: 10000, currency: "BYN", details: ["УНП": "DEMO-102"]),
            Entry(status: .pending, title: "Справка об остатках", purpose: "В электронном виде"),
            Entry(date: past, status: .executed, title: "Платёжное поручение", party: "Маяк Демо",
                  purpose: "Оплата поставки", account: accounts[0].id, destination: "DEMO-BYN-101",
                  amount: 48000, currency: "BYN", details: ["УНП": "DEMO-101"]),
            Entry(date: past, status: .executed, title: "Поступление", party: "Парус Демо",
                  purpose: "Оплата услуг", account: accounts[0].id, destination: "DEMO-BYN-103",
                  amount: 180000, currency: "BYN", incoming: true, details: ["УНП": "DEMO-103"]),
        ])
    }

    func operations(account: String, direction: Direction = .all, filters: Filters = Filters()) -> [Entry] {
        entries.filter { entry in
            entry.account == account && entry.status == .executed && entry.amount != nil &&
            (direction == .all || entry.incoming == (direction == .income)) && filters.includes(entry)
        }.sorted { $0.date > $1.date }
    }

    func toggleFavorite(_ id: Entry.ID) {
        guard let index = snapshot.entries.firstIndex(where: { $0.id == id }) else { return }
        snapshot.entries[index].favorite.toggle()
        persist()
    }

    func addFavorites(_ ids: Set<Entry.ID>) {
        for index in snapshot.entries.indices where ids.contains(snapshot.entries[index].id) {
            snapshot.entries[index].favorite = true
        }
        persist()
    }

    func saveDraft(_ entry: Entry) {
        guard entry.status == .draft, !entries.contains(where: { $0.id == entry.id }) else { return }
        snapshot.entries.insert(entry, at: 0)
        record("Сохранён черновик · \(entry.title)")
    }

    struct Approval {
        let id: UUID
        let method: ConfirmationMethod
        let code: String?
        let expires: Date
    }

    enum Credentials {
        case sms(String), demoSignature
    }

    private struct PendingApproval {
        let approval: Approval
        let entry: Entry
        var attempts = 0
    }

    enum PaymentError: LocalizedError, Equatable {
        case unavailable, incomplete, insufficient, sameAccount, invalidApproval
        case wrongMethod, wrongCode(Int), attemptsExhausted

        var errorDescription: String? {
            switch self {
            case .unavailable: "Документ изменился или уже обработан."
            case .incomplete: "Проверьте реквизиты платежа."
            case .insufficient: "Недостаточно средств на счёте."
            case .sameAccount: "Выберите разные счета в одной валюте."
            case .invalidApproval: "Подтверждение устарело. Запросите новое."
            case .wrongMethod: "Выберите способ подтверждения, указанный для документа."
            case .wrongCode(let left): "Неверный код. Осталось попыток: \(left)."
            case .attemptsExhausted: "Три неверные попытки. Запросите новый SMS-код."
            }
        }
    }

    func beginConfirmation(for entry: Entry, now: Date = .now) throws -> Approval {
        _ = try reviewed(entry)
        _ = try paymentDetails(for: entry)
        approvals = approvals.filter { $0.value.approval.expires > now && $0.value.entry.id != entry.id }
        let code = entry.method == .sms ? String(format: "%06d", Int.random(in: 0..<1_000_000)) : nil
        let approval = Approval(id: UUID(), method: entry.method, code: code, expires: now.addingTimeInterval(120))
        approvals[approval.id] = PendingApproval(approval: approval, entry: entry)
        return approval
    }

    func cancel(_ approval: Approval) {
        approvals.removeValue(forKey: approval.id)
    }

    @discardableResult
    func confirm(_ approval: Approval, with credentials: Credentials, now: Date = .now) throws -> Status {
        guard var pending = approvals[approval.id] else { throw PaymentError.invalidApproval }
        guard pending.approval.expires > now else {
            cancel(approval)
            throw PaymentError.invalidApproval
        }
        switch (pending.approval.method, credentials) {
        case (.signature, .demoSignature): break
        case (.sms, .sms(let code)) where code == pending.approval.code: break
        case (.sms, .sms):
            pending.attempts += 1
            if pending.attempts >= 3 {
                cancel(approval)
                throw PaymentError.attemptsExhausted
            }
            approvals[approval.id] = pending
            throw PaymentError.wrongCode(3 - pending.attempts)
        default: throw PaymentError.wrongMethod
        }

        let entry = pending.entry
        let index = try reviewed(entry)
        let payment = try paymentDetails(for: entry)
        var result = entry
        if let index { result.favorite = entries[index].favorite }
        result.date = now
        if let payment {
            snapshot.accounts[payment.source].balance -= payment.amount
            result.status = .executed
            if let target = payment.target {
                snapshot.accounts[target].balance += payment.amount
                var receipt = result
                receipt.id = UUID()
                receipt.account = entry.destination
                receipt.destination = entry.account
                receipt.incoming = true
                receipt.title = "Перевод со своего счёта"
                receipt.party = accounts[payment.source].name
                snapshot.entries.append(receipt)
            }
        } else {
            result.status = .processing
        }
        if let index { snapshot.entries[index] = result } else { snapshot.entries.insert(result, at: 0) }
        cancel(approval)
        record("Подтверждена отправка · \(result.title) · \(entry.method == .sms ? "SMS" : "ЭЦП")", now: now)
        return result.status
    }

    private func reviewed(_ entry: Entry) throws -> Int? {
        guard [.draft, .pending].contains(entry.status) else { throw PaymentError.unavailable }
        guard let index = entries.firstIndex(where: { $0.id == entry.id }) else {
            guard entry.status == .draft else { throw PaymentError.unavailable }
            return nil
        }
        var actual = entries[index]
        actual.favorite = entry.favorite
        guard actual == entry else { throw PaymentError.unavailable }
        return index
    }

    private func paymentDetails(for entry: Entry) throws -> (amount: Int, source: Int, target: Int?)? {
        guard entry.amount != nil || entry.currency != nil || entry.destination != nil || entry.method == .sms else {
            return nil
        }
        guard let amount = entry.amount, amount > 0,
              let source = accounts.firstIndex(where: { $0.id == entry.account }),
              let destination = entry.destination, !destination.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              entry.currency == accounts[source].currency,
              !entry.purpose.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !entry.incoming else {
            throw PaymentError.incomplete
        }
        guard accounts[source].balance >= amount else { throw PaymentError.insufficient }
        let target = accounts.firstIndex(where: { $0.id == destination })
        if let target, target == source || accounts[target].currency != accounts[source].currency {
            throw PaymentError.sameAccount
        }
        return (amount, source, target)
    }

    func sendDemoMessage(_ message: String) {
        snapshot.messages.insert(HistoryEvent(action: message), at: 0)
        record("Сохранено сообщение")
    }

    private func record(_ action: String, now: Date = .now) {
        snapshot.journal.insert(HistoryEvent(date: now, action: action), at: 0)
        persist()
    }

    private func persist() {
        if let encoded = try? JSONEncoder().encode(snapshot) { defaults.set(encoded, forKey: key) }
    }
}

enum StatementCSV {
    static func render(_ entries: [Entry], calendar: Calendar = .current) -> String {
        let rows = entries.map { entry in
            let fields = calendar.dateComponents([.year, .month, .day], from: entry.date)
            let date = String(format: "%04d-%02d-%02d", fields.year ?? 0, fields.month ?? 0, fields.day ?? 0)
            let amount = entry.amount.map {
                let value = $0.magnitude
                let prefix = entry.incoming ? "" : "-"
                return "\(prefix)\(value / 100),\(String(format: "%02d", Int(value % 100)))"
            } ?? ""
            return [quoted(date), quoted(entry.party, asText: true), quoted(amount),
                    quoted(entry.currency ?? "", asText: true), quoted(entry.purpose, asText: true)].joined(separator: ";")
        }
        return (["Дата;Контрагент;Сумма;Валюта;Назначение"] + rows).joined(separator: "\n")
    }

    private static func quoted(_ field: String, asText: Bool = false) -> String {
        let start = field.trimmingCharacters(in: .whitespacesAndNewlines).first
        let guarded = asText && start.map { "=+-@".contains($0) } == true ? "'" + field : field
        return "\"" + guarded.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
