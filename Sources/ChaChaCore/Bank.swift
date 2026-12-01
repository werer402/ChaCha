import Foundation

public typealias MinorUnits = Int64

public func byn(_ amount: MinorUnits) -> String {
    let magnitude = amount.magnitude
    let cents = String(magnitude % 100)
    return (amount < 0 ? "−" : "") + "\(magnitude / 100),\(cents.count == 1 ? "0" : "")\(cents) BYN"
}

public func parseAmount(_ value: String) throws -> MinorUnits {
    let raw = value.trimmingCharacters(in: .whitespacesAndNewlines)
    let pattern = #"^(?:[0-9]+|[0-9]{1,3}(?:[ \u00A0\u202F][0-9]{3})+)([.,][0-9]{1,2})?$"#
    guard raw.range(of: pattern, options: .regularExpression) != nil else { throw BankError.invalidAmount }
    let text = raw.filter { !$0.isWhitespace }.replacingOccurrences(of: ",", with: ".")
    let parts = text.split(separator: ".", omittingEmptySubsequences: false)
    guard let whole = Int64(parts[0]), whole <= 10_000_000 else { throw BankError.invalidAmount }

    var minor = whole * 100
    if parts.count == 2, let cents = Int64(parts[1]) {
        minor += cents * (parts[1].count == 1 ? 10 : 1)
    }
    guard (1...1_000_000_000).contains(minor) else { throw BankError.invalidAmount }
    return minor
}

public enum BankError: LocalizedError, Equatable {
    case invalidAmount, invalidAccount, invalidRecipient, invalidPurpose, invalidOrganization
    case insufficient(MinorUnits), blockedCard, staleDraft, wrongMethod, invalidApproval
    case wrongCode(remaining: Int), tooManyAttempts

    public var errorDescription: String? {
        switch self {
        case .invalidAmount: "Введите положительную сумму в BYN с точностью до двух знаков."
        case .invalidAccount: "Выберите счёт списания активной организации."
        case .invalidRecipient: "Выберите контрагента или бизнес-карту из справочника."
        case .invalidPurpose: "Укажите назначение от 1 до 180 символов."
        case .invalidOrganization: "Переключитесь на исходную организацию."
        case .insufficient(let available): "На счёте доступно \(byn(available)). Измените сумму или счёт списания."
        case .blockedCard: "Тестовая карта заблокирована."
        case .staleDraft: "Документ изменился. Откройте актуальную версию."
        case .wrongMethod: "Для документа выберите указанный банком способ подтверждения."
        case .invalidApproval: "Подтверждение устарело. Откройте форму заново."
        case .wrongCode(let remaining): "Неверный код. Осталось попыток: \(remaining)."
        case .tooManyAttempts: "Три неверные попытки. Запросите новый код."
        }
    }
}

public enum DocumentKind: String, CaseIterable, Identifiable {
    case payment = "Платёжное поручение"
    case cardTransfer = "Перевод на карту"
    case application = "Заявка"
    case statement = "Заявление"
    public var id: String { rawValue }
    public var method: ConfirmationMethod { self == .cardTransfer ? .sms : .signature }
}

public enum Status: String, CaseIterable, Identifiable {
    case draft = "Черновик"
    case accepted = "Принят банком"
    case executed = "Исполнен"
    case rejected = "Отклонён"
    public var id: String { rawValue }
}

public enum ConfirmationMethod: String {
    case sms = "SMS-код"
    case signature = "ЭЦП"
}

public enum Product: String, CaseIterable, Identifiable {
    case salary = "Зарплатный проект"
    case currency = "Валютный счёт"
    case deposit = "Депозит для бизнеса"
    case merchant = "Торговый эквайринг"
    case package = "Смена пакета услуг"

    public var id: String { rawValue }

    public var detail: String {
        switch self {
        case .salary: "Заявка на договор и статус её обработки."
        case .currency: "Счёт для расчётов в иностранной валюте."
        case .deposit: "Заявка на размещение свободных средств."
        case .merchant: "Заявка на подключение приёма платежей."
        case .package: "Заявка на изменение тарифа организации."
        }
    }
}

public struct Account: Identifiable, Equatable {
    public let id: String
    public var name: String
    public let last4: String
    public var available: MinorUnits
}

public struct Card: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let last4: String
    public var limit: MinorUnits
    public var blocked: Bool
}

public struct Counterparty: Identifiable, Equatable {
    public let id: String
    public let name: String
    public let unp: String
    public let sector: String
}

public struct BankDocument: Identifiable, Equatable {
    public let id: String
    public let organizationID: String
    public let kind: DocumentKind
    public let accountID: String?
    public let targetID: String?
    public let recipient: String
    public var purpose: String
    public var amount: MinorUnits
    public var status: Status
    public var date: Date
    public var favorite = false
    public var priority = false
    public fileprivate(set) var version = 1
    fileprivate var acceptedAt: Date?
}

public struct Organization: Identifiable, Equatable {
    public let id: String
    public let name: String
    public var accounts: [Account]
    public var cards: [Card]
    public let parties: [Counterparty]
    public fileprivate(set) var documents: [BankDocument]
    public let package: String
    public let rent: MinorUnits
    public let rentDate: Date

    public var totalAvailable: MinorUnits { accounts.reduce(0) { $0 + $1.available } }
}

public struct AuditEntry: Identifiable, Equatable {
    public let id = UUID()
    public let organizationID: String
    public let date: Date
    public let event: String
    public let documentID: String
    public let method: ConfirmationMethod?
}

public struct Approval: Equatable {
    public let id: UUID
    public let documentID: String
    public let method: ConfirmationMethod
    public let demoCode: String?
    public let expires: Date
    fileprivate let organizationID: String
    fileprivate let version: Int
    fileprivate var attempts = 0
}

public enum Credentials {
    case sms(String)
    case demoSignature
}

public struct Bank {
    public private(set) var organizations: [Organization]
    public private(set) var activeID: String
    public private(set) var audit: [AuditEntry] = []
    private var previews: [String: BankDocument] = [:]
    private var approvals: [UUID: Approval] = [:]
    private var completed: [UUID: Approval] = [:]

    private var activeIndex: Int { organizations.firstIndex { $0.id == activeID }! }
    public var active: Organization { organizations[activeIndex] }

    public init(now: Date = Date(), calendar: Calendar = .current) {
        let start = calendar.startOfDay(for: now)
        let end = calendar.dateInterval(of: .month, for: now).map {
            calendar.date(byAdding: .day, value: -1, to: $0.end) ?? start
        } ?? start
        func day(_ offset: Int) -> Date { calendar.date(byAdding: .day, value: offset, to: start) ?? start }
        func payment(_ id: String, _ org: String, _ account: String, _ target: String, _ recipient: String,
                     _ purpose: String, _ amount: MinorUnits, _ date: Date, status: Status = .executed,
                     favorite: Bool = false) -> BankDocument {
            BankDocument(id: id, organizationID: org, kind: .payment, accountID: account, targetID: target,
                         recipient: recipient, purpose: purpose, amount: amount, status: status, date: date, favorite: favorite)
        }
        let vector = Organization(
            id: "vector", name: "ООО «Вектор»",
            accounts: [Account(id: "a1", name: "Основной счёт", last4: "8042", available: 265_000),
                       Account(id: "a2", name: "Резервный счёт", last4: "3170", available: 145_000)],
            cards: [Card(id: "c1", name: "Бизнес-карта", last4: "4242", limit: 90_000, blocked: false),
                    Card(id: "c2", name: "Карта команды", last4: "7210", limit: 50_000, blocked: false)],
            parties: [Counterparty(id: "p1", name: "ПакПром", unp: "DEMO-201", sector: "Упаковка"),
                      Counterparty(id: "p2", name: "ПакСервис", unp: "DEMO-202", sector: "Упаковка"),
                      Counterparty(id: "p3", name: "Офис Сервис", unp: "DEMO-203", sector: "Аренда")],
            documents: [
                payment("ПП-1042", "vector", "a1", "p1", "ПакПром", "Оплата упаковки", 48_000, day(-2), favorite: true),
                payment("ПП-1040", "vector", "a1", "p3", "Офис Сервис", "Аренда офиса", 92_000, day(-8)),
                payment("ПП-1035", "vector", "a1", "p1", "ПакПром", "Оплата упаковки", 31_000, day(-18)),
                payment("ПП-1030", "vector", "a1", "p2", "ПакСервис", "Доплата за упаковку", 11_500, day(-19), status: .rejected),
                BankDocument(id: "ЗА-1028", organizationID: "vector", kind: .statement, accountID: nil, targetID: nil,
                             recipient: "ChaCha Банк", purpose: "Подключение уведомлений", amount: 0, status: .draft, date: day(-1))
            ], package: "Старт", rent: 170_000, rentDate: end
        )
        let sokol = Organization(
            id: "sokol", name: "ИП Сокол",
            accounts: [Account(id: "b1", name: "Расчётный счёт", last4: "6193", available: 98_000)],
            cards: [Card(id: "d1", name: "Бизнес-карта ИП", last4: "8830", limit: 50_000, blocked: false)],
            parties: [Counterparty(id: "p4", name: "Мастер Снаб", unp: "DEMO-204", sector: "Материалы")],
            documents: [payment("ПП-1021", "sokol", "b1", "p4", "Мастер Снаб", "Оплата материалов", 16_700, day(-4))],
            package: "Старт", rent: 74_000, rentDate: end
        )
        organizations = [vector, sokol]
        activeID = vector.id
    }

    public mutating func select(_ id: String) throws {
        guard organizations.contains(where: { $0.id == id }) else { throw BankError.invalidOrganization }
        if activeID != id {
            cancelApprovals()
            activeID = id
        }
    }

    public func document(_ id: String) -> BankDocument? {
        active.documents.first { $0.id == id } ?? previews[id].flatMap { $0.organizationID == activeID ? $0 : nil }
    }

    public mutating func prepare(_ kind: DocumentKind, accountID: String, targetID: String,
                                 amount: MinorUnits, purpose: String, now: Date = Date()) throws -> BankDocument {
        let recipient: String
        let actualPurpose: String
        if kind == .cardTransfer {
            guard let card = active.cards.first(where: { $0.id == targetID }) else { throw BankError.invalidRecipient }
            recipient = "\(card.name) •• \(card.last4)"
            actualPurpose = "Пополнение бизнес-карты"
        } else {
            guard kind == .payment, let party = active.parties.first(where: { $0.id == targetID }) else {
                throw BankError.invalidRecipient
            }
            recipient = party.name
            actualPurpose = try cleanPurpose(purpose)
        }
        let doc = BankDocument(id: Self.identifier("ПП"), organizationID: activeID, kind: kind, accountID: accountID,
                               targetID: targetID, recipient: recipient, purpose: actualPurpose,
                               amount: amount, status: .draft, date: now)
        _ = try debitAccount(for: doc)
        previews[doc.id] = doc
        return doc
    }

    public mutating func prepare(_ product: Product, now: Date = Date()) -> BankDocument {
        let doc = BankDocument(id: Self.identifier("ЗА"), organizationID: activeID, kind: .application, accountID: nil,
                               targetID: nil, recipient: "ChaCha Банк", purpose: product.rawValue,
                               amount: 0, status: .draft, date: now)
        previews[doc.id] = doc
        return doc
    }

    public mutating func save(_ original: BankDocument, amount: MinorUnits? = nil, purpose: String? = nil,
                              now: Date = Date()) throws -> BankDocument {
        var doc = try current(original)
        if let amount, doc.amount > 0 { doc.amount = amount }
        if let purpose { doc.purpose = try cleanPurpose(purpose) }
        if doc.amount > 0 { _ = try debitAccount(for: doc) }
        doc.version += 1
        cancelApprovals(for: doc.id)
        persist(doc)
        record("Сохранён черновик", doc.id, now)
        return doc
    }

    public mutating func challenge(for original: BankDocument, method: ConfirmationMethod, now: Date = Date()) throws -> Approval {
        let doc = try current(original)
        guard doc.kind.method == method else { throw BankError.wrongMethod }
        if doc.amount > 0 { _ = try debitAccount(for: doc) }
        approvals = approvals.filter { $0.value.expires > now && $0.value.documentID != doc.id }
        let code = method == .sms ? String(format: "%06d", Int.random(in: 0..<1_000_000)) : nil
        let approval = Approval(id: UUID(), documentID: doc.id, method: method, demoCode: code,
                                expires: now.addingTimeInterval(120), organizationID: activeID, version: doc.version)
        approvals[approval.id] = approval
        return approval
    }

    public mutating func cancel(_ approval: Approval) {
        approvals.removeValue(forKey: approval.id)
    }

    public mutating func confirm(_ approval: Approval, with credentials: Credentials, now: Date = Date()) throws -> BankDocument {
        if completed[approval.id]?.organizationID == activeID, let doc = document(approval.documentID) {
            return doc
        }
        guard var stored = approvals[approval.id], stored.organizationID == activeID,
              stored.expires > now, var doc = document(stored.documentID),
              doc.status == .draft, doc.version == stored.version else { throw BankError.invalidApproval }

        switch (stored.method, credentials) {
        case (.signature, .demoSignature): break
        case (.sms, .sms(let code)) where code == stored.demoCode: break
        case (.sms, .sms):
            stored.attempts += 1
            if stored.attempts >= 3 {
                approvals.removeValue(forKey: stored.id)
                throw BankError.tooManyAttempts
            }
            approvals[stored.id] = stored
            throw BankError.wrongCode(remaining: 3 - stored.attempts)
        default: throw BankError.wrongMethod
        }

        if doc.amount > 0 {
            let index = try debitAccount(for: doc)
            organizations[activeIndex].accounts[index].available -= doc.amount
        }
        doc.status = .accepted
        doc.date = now
        doc.acceptedAt = now
        persist(doc)
        approvals.removeValue(forKey: stored.id)
        completed[stored.id] = stored
        record("Подтверждено", doc.id, now, method: stored.method)
        record("Принято симулятором", doc.id, now)
        return doc
    }

    public mutating func refresh(now: Date = Date()) {
        for index in organizations[activeIndex].documents.indices {
            let doc = organizations[activeIndex].documents[index]
            if doc.status == .accepted, let accepted = doc.acceptedAt, now.timeIntervalSince(accepted) >= 4 {
                organizations[activeIndex].documents[index].status = .executed
                record("Исполнено", doc.id, now)
            }
        }
    }

    public mutating func toggleFavorite(_ id: String) {
        if let index = organizations[activeIndex].documents.firstIndex(where: { $0.id == id }) {
            organizations[activeIndex].documents[index].favorite.toggle()
        }
    }

    public mutating func togglePriority(_ id: String) {
        if let index = organizations[activeIndex].documents.firstIndex(where: { $0.id == id }) {
            organizations[activeIndex].documents[index].priority.toggle()
        }
    }

    public mutating func renameAccount(_ id: String, name: String) throws {
        guard let index = active.accounts.firstIndex(where: { $0.id == id }) else { throw BankError.invalidAccount }
        let value = try cleanPurpose(name, limit: 40)
        organizations[activeIndex].accounts[index].name = value
    }

    public mutating func updateCard(_ id: String, limit: MinorUnits, blocked: Bool) throws {
        guard let index = active.cards.firstIndex(where: { $0.id == id }) else { throw BankError.invalidRecipient }
        guard (1...100_000_000).contains(limit) else { throw BankError.invalidAmount }
        organizations[activeIndex].cards[index].limit = limit
        organizations[activeIndex].cards[index].blocked = blocked
    }

    private func current(_ original: BankDocument) throws -> BankDocument {
        guard original.organizationID == activeID else { throw BankError.invalidOrganization }
        guard let doc = document(original.id), doc.version == original.version, doc.status == .draft else {
            throw BankError.staleDraft
        }
        return doc
    }

    private func debitAccount(for doc: BankDocument) throws -> Int {
        guard (1...1_000_000_000).contains(doc.amount) else { throw BankError.invalidAmount }
        guard let index = active.accounts.firstIndex(where: { $0.id == doc.accountID }) else { throw BankError.invalidAccount }
        if doc.kind == .cardTransfer {
            guard let card = active.cards.first(where: { $0.id == doc.targetID }) else { throw BankError.invalidRecipient }
            guard !card.blocked else { throw BankError.blockedCard }
        }
        let available = active.accounts[index].available
        guard available >= doc.amount else { throw BankError.insufficient(available) }
        return index
    }

    private func cleanPurpose(_ input: String, limit: Int = 180) throws -> String {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...limit).contains(value.count) else { throw BankError.invalidPurpose }
        return value
    }

    private mutating func cancelApprovals(for id: String? = nil) {
        approvals = approvals.filter { id != nil && $0.value.documentID != id }
    }

    private mutating func persist(_ doc: BankDocument) {
        previews.removeValue(forKey: doc.id)
        if let index = organizations[activeIndex].documents.firstIndex(where: { $0.id == doc.id }) {
            organizations[activeIndex].documents[index] = doc
        } else {
            organizations[activeIndex].documents.insert(doc, at: 0)
        }
    }

    private mutating func record(_ event: String, _ id: String, _ now: Date, method: ConfirmationMethod? = nil) {
        audit.append(AuditEntry(organizationID: activeID, date: now, event: event, documentID: id, method: method))
    }

    private static func identifier(_ prefix: String) -> String {
        "\(prefix)-\(UUID().uuidString.prefix(8))"
    }
}
