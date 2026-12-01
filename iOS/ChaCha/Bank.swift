import Foundation
import Observation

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

struct Entry: Identifiable, Codable {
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
    let value = input.filter { !$0.isWhitespace }.replacingOccurrences(of: ",", with: ".")
    guard value.range(of: #"^[0-9]{1,9}(\.[0-9]{1,2})?$"#, options: .regularExpression) != nil
    else { return nil }
    let parts = value.split(separator: ".")
    guard let whole = Int(parts[0]) else { return nil }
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

@Observable final class Bank {
    private struct Snapshot: Codable {
        var accounts: [Account]
        var entries: [Entry]
        var journal: [HistoryEvent] = []
        var messages: [HistoryEvent] = []
    }

    private let defaults: UserDefaults
    private let key = "ChaCha.iOS.bank.v1"
    private var snapshot: Snapshot
    var accounts: [Account] { snapshot.accounts }
    var entries: [Entry] { snapshot.entries }
    var journal: [HistoryEvent] { snapshot.journal }
    var messages: [HistoryEvent] { snapshot.messages }
    var selectedAccount = "DEMO-BYN-01"
    var activeAccount: Account { accounts.first(where: { $0.id == selectedAccount }) ?? accounts[0] }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key), let stored = try? JSONDecoder().decode(Snapshot.self, from: data) {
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
        guard !entries.contains(where: { $0.id == entry.id }) else { return }
        snapshot.entries.insert(entry, at: 0)
        record("Сохранён черновик · \(entry.title)")
    }

    enum PaymentError: LocalizedError {
        case unavailable, incomplete, insufficient, sameAccount
        var errorDescription: String? {
            switch self {
            case .unavailable: "Документ уже обработан."
            case .incomplete: "Проверьте реквизиты платежа."
            case .insufficient: "Недостаточно средств на счёте."
            case .sameAccount: "Выберите разные счета в одной валюте."
            }
        }
    }

    func confirm(_ entry: Entry) throws {
        let index = entries.firstIndex(where: { $0.id == entry.id })
        if let index, ![Status.draft, .pending].contains(entries[index].status) { throw PaymentError.unavailable }
        var result = entry
        if let index { result.favorite = entries[index].favorite }
        result.date = .now
        if let amount = entry.amount {
            guard amount > 0, let source = accounts.firstIndex(where: { $0.id == entry.account }),
                  let destination = entry.destination, !destination.isEmpty, entry.currency == accounts[source].currency,
                  !entry.purpose.isEmpty, !entry.incoming else { throw PaymentError.incomplete }
            guard accounts[source].balance >= amount else { throw PaymentError.insufficient }
            let target = accounts.firstIndex(where: { $0.id == destination })
            if let target, target == source || accounts[target].currency != accounts[source].currency {
                throw PaymentError.sameAccount
            }
            snapshot.accounts[source].balance -= amount
            result.status = .executed
            if let target {
                snapshot.accounts[target].balance += amount
                var receipt = result
                receipt.id = UUID()
                receipt.account = destination
                receipt.destination = entry.account
                receipt.incoming = true
                receipt.title = "Перевод со своего счёта"
                receipt.party = accounts[source].name
                snapshot.entries.append(receipt)
            }
        } else {
            result.status = .processing
        }
        if let index { snapshot.entries[index] = result } else { snapshot.entries.insert(result, at: 0) }
        record("Подтверждена отправка · \(result.title)")
    }

    func sendDemoMessage(_ message: String) {
        snapshot.messages.insert(HistoryEvent(action: message), at: 0)
        record("Сохранено сообщение")
    }

    private func record(_ action: String) {
        snapshot.journal.insert(HistoryEvent(action: action), at: 0)
        persist()
    }

    private func persist() {
        if let encoded = try? JSONEncoder().encode(snapshot) { defaults.set(encoded, forKey: key) }
    }
}
