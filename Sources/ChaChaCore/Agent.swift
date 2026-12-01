import Foundation

public struct Intent: Decodable, Sendable {
    public enum Operation: String, CaseIterable, Decodable, Sendable {
        case balance, history, latest, `repeat`, card, payment, forecast, stats, lookup, web, navigate, help, unknown
    }

    public let op: Operation
    public let target: String
    public let account: String
    public let amount: String
    public let purpose: String

    public init(op: Operation, target: String = "", account: String = "", amount: String = "", purpose: String = "") {
        self.op = op
        self.target = target
        self.account = account
        self.amount = amount
        self.purpose = purpose
    }
}

public struct AgentReply {
    public let text: String
    public var documentID: String? = nil
    public var route: String? = nil
    public var publicQuery: String? = nil
    public var clarify = false

    public init(_ text: String, documentID: String? = nil, route: String? = nil, publicQuery: String? = nil, clarify: Bool = false) {
        self.text = text
        self.documentID = documentID
        self.route = route
        self.publicQuery = publicQuery
        self.clarify = clarify
    }
}

public enum Agent {
    private static let docPattern = #"(?i)(ПП|ЗА)-[0-9A-F]{4,8}"#
    private static let amountPattern = #"(?<![\d.,])[+-]?\d+(?:[.,]\d+)?\s*(?:byn|руб(?:лей|ля)?|белорусских рублей)"#

    public static func ruleIntent(_ text: String, org: Organization) -> Intent {
        let query = text.lowercased()
        func has(_ terms: String...) -> Bool { terms.contains { query.contains($0) } }
        if has("в интернете", "найди в сети", "веб-поиск") {
            let target = ["поищи в интернете", "найди в интернете", "найди в сети", "в интернете", "веб-поиск"]
                .reduce(query) { $0.replacingOccurrences(of: $1, with: "") }
                .trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            return Intent(op: .web, target: target)
        }
        if has("открой", "покажи раздел", "где") {
            let sections = [("документ", "documents"), ("карт", "cards"), ("счета", "accounts"),
                            ("контрагент", "parties"), ("сервис", "services"), ("зарплат", "services"),
                            ("пакет", "services"), ("налог", "tax"), ("bitax", "tax")]
            if let route = sections.first(where: { query.contains($0.0) })?.1 {
                return Intent(op: .navigate, target: route)
            }
        }
        let party = org.parties.first { query.contains($0.name.lowercased()) || query.contains($0.unp.lowercased()) }?.name ?? ""
        if has("повтори", "повторить") { return Intent(op: .repeat, target: party) }
        if has("хватит", "прогноз", "до конца месяца") { return Intent(op: .forecast) }
        if has("статус", "платёж прош", "платеж прош", "исполнен") || hasMatch(docPattern, query) {
            return Intent(op: .latest, target: party)
        }
        if has("статистик", "сколько заплатили", "сколько потратили", "аналити", "расходы") {
            return Intent(op: .stats)
        }
        if has("баланс", "остат", "сколько денег", "сколько доступно") { return Intent(op: .balance) }
        let toCard = has("переведи", "перевести", "пополни", "пополнить") && has("карт")
        if toCard || has("оплати", "оплатить", "подготовь платёж", "подготовь платеж", "переведи поставщ") {
            let account = org.accounts.first { account in
                let stem = account.name.lowercased().split(separator: " ").first.map(String.init) ?? ""
                return query.contains(account.last4) || query.contains(account.name.lowercased()) ||
                    (stem.count > 6 && query.contains(String(stem.dropLast(2))))
            }?.name ?? ""
            let card = org.cards.first { query.contains($0.last4) || query.contains($0.name.lowercased()) }?.last4 ?? ""
            let ignoredNumbers = org.accounts.map(\.last4) + org.cards.map(\.last4)
            let chunks = query.components(separatedBy: " — уточнение: ")
            let amount = chunks.reversed().compactMap { part -> String? in
                if let range = part.range(of: amountPattern, options: .regularExpression) {
                    let matched = String(part[range])
                    if let number = matched.range(of: #"[+-]?\d+(?:[.,]\d+)?"#, options: .regularExpression) {
                        return String(matched[number])
                    }
                }
                let candidates = part.split { !$0.isNumber && !".,+-".contains($0) }.map(String.init)
                return candidates.first { $0.first?.isNumber == true && !ignoredNumbers.contains($0) }
            }.first ?? ""
            let purpose = chunks.first?.components(separatedBy: " за ").dropFirst().joined(separator: " за ") ?? ""
            return Intent(op: toCard ? .card : .payment, target: toCard ? card : party, account: account,
                          amount: amount, purpose: purpose.isEmpty ? "" : "Оплата \(purpose)")
        }
        if has("платёж", "платеж", "транзакц", "операци", "выписк") { return Intent(op: .history, target: party) }
        if has("контрагент", "поставщик", "проверь компанию") { return Intent(op: .lookup, target: party) }
        if has("помощь", "что уме", "привет") { return Intent(op: .help) }
        return Intent(op: .unknown)
    }

    public static func respond(_ intent: Intent, query: String, bank: inout Bank, permitsSearch: Bool) throws -> AgentReply {
        bank.refresh()
        let org = bank.active
        let docs = org.documents.sorted { $0.date > $1.date }
        switch intent.op {
        case .balance:
            let lines = org.accounts.map { "\($0.name) •• \($0.last4) — \(byn($0.available))" }
            return AgentReply(lines.joined(separator: "\n") + "\nИсточник: баланс в банковском симуляторе.", route: "accounts")
        case .history, .latest, .repeat:
            let id = query.range(of: docPattern, options: .regularExpression).map { String(query[$0]).uppercased() }
            let party = findParty(intent.target, org: org)
            if id == nil, !intent.target.isEmpty, party == nil {
                return AgentReply("Уточните контрагента или номер документа.", clarify: true)
            }
            if intent.op == .repeat, id == nil, party == nil {
                return AgentReply("Какому контрагенту повторить платёж? Назовите получателя или номер поручения.", clarify: true)
            }
            guard let match = docs.first(where: {
                (id == nil ? $0.amount > 0 : $0.id == id) &&
                (party == nil || $0.targetID == party?.id) &&
                (intent.op != .repeat || ($0.status == .executed && $0.kind == .payment))
            }) else { return AgentReply("Подходящие документы не найдены.", route: "documents") }
            if intent.op == .repeat, let accountID = match.accountID, let targetID = match.targetID {
                let draft = try bank.prepare(.payment, accountID: accountID, targetID: targetID, amount: match.amount, purpose: match.purpose)
                return AgentReply("Черновик подготовлен по поручению \(match.id). Проверьте реквизиты и подпишите в банковской форме.", documentID: draft.id)
            }
            let amount = match.amount > 0 ? "\n\(byn(match.amount)) · " : "\n"
            return AgentReply("\(match.id) · \(shortDate(match.date)) · \(match.recipient)\(amount)\(match.purpose)\nСтатус: «\(match.status.rawValue)». Источник: документы симулятора.", documentID: match.id)
        case .card, .payment:
            let latest = query.components(separatedBy: " — уточнение: ").last ?? query
            guard !hasMatch(#"(^|\s)[−-]\s*\d"#, latest), let amount = try? parseAmount(intent.amount) else {
                return AgentReply("Укажите положительную сумму в BYN. Например, 150,50 BYN.", clarify: true)
            }
            let account = intent.account.isEmpty ? org.accounts.first : org.accounts.first {
                equals($0.name, intent.account) || intent.account.contains($0.last4)
            }
            guard let account else { return AgentReply("Уточните счёт списания.", route: "accounts", clarify: true) }
            let targetID: String
            if intent.op == .card {
                let card = org.cards.first { equals($0.name, intent.target) || intent.target.contains($0.last4) }
                    ?? (org.cards.count == 1 && intent.target.isEmpty ? org.cards.first : nil)
                guard let card else {
                    return AgentReply("Укажите бизнес-карту: " + org.cards.map { "\($0.name) •• \($0.last4)" }.joined(separator: ", "), clarify: true)
                }
                targetID = card.id
            } else {
                guard let party = findParty(intent.target, org: org), !intent.purpose.isEmpty else {
                    return AgentReply("Назовите контрагента и назначение. Например, «Оплати ПакПрому 150 BYN за упаковку».", clarify: true)
                }
                targetID = party.id
            }
            let draft = try bank.prepare(intent.op == .card ? .cardTransfer : .payment, accountID: account.id,
                                         targetID: targetID, amount: amount, purpose: intent.purpose)
            return AgentReply("Подготовил черновик на \(byn(amount)). Ожидаемый остаток по счёту «\(account.name)» — \(byn(account.available - amount)).", documentID: draft.id)
        case .forecast:
            let remaining = org.totalAvailable - org.rent
            let forecast = remaining >= 0 ? "Ожидаемый остаток — \(byn(remaining))." : "На известные списания не хватит \(byn(-remaining))."
            return AgentReply("Доступно \(byn(org.totalAvailable)). Известный расход: аренда \(byn(org.rent)) (\(shortDate(org.rentDate))). \(forecast)\nИсточники: балансы и демонстрационный график расходов. Другие операции в расчёт не вошли.")
        case .stats:
            let paid = docs.filter { $0.amount > 0 && $0.status == .executed }
            let amount = paid.reduce(0) { $0 + $1.amount }
            return AgentReply("В доступной истории \(paid.count) исполненных исходящих операций на \(byn(amount)). В документах можно уточнить период, тип и статус.", route: "documents")
        case .lookup:
            if let party = findParty(intent.target, org: org) {
                return AgentReply("\(party.name) · \(party.unp) · \(party.sector). Отчёт доступен по кнопке «Проверить». Источник: демосправочник.", route: "parties")
            }
            return AgentReply("В справочнике: \(org.parties.map(\.name).joined(separator: ", ")).", route: "parties")
        case .web:
            return permitsSearch
                ? AgentReply("Проверьте формулировку перед передачей публичного запроса во внешний поиск.", route: "search", publicQuery: intent.target)
                : AgentReply("Внешний поиск выключен. Его можно включить в настройках.", route: "search")
        case .navigate:
            let routes = ["documents", "cards", "accounts", "parties", "services", "tax", "help"]
            guard routes.contains(intent.target) else { return AgentReply("Уточните название раздела.") }
            return AgentReply("Раздел доступен по кнопке ниже.", route: intent.target)
        case .help, .unknown:
            return AgentReply("Могу найти платёж, показать баланс и прогноз или подготовить перевод. Попробуйте «Покажи баланс» либо «Хватит ли денег до конца месяца?».", route: "help")
        }
    }

    private static func findParty(_ target: String, org: Organization) -> Counterparty? {
        let value = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        if let match = org.parties.first(where: { equals($0.name, value) || equals($0.unp, value) }) { return match }
        let matches = org.parties.filter { $0.name.localizedCaseInsensitiveContains(value) }
        return matches.count == 1 ? matches.first : nil
    }

    private static func equals(_ left: String, _ right: String) -> Bool {
        left.caseInsensitiveCompare(right.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
    }

    private static func hasMatch(_ pattern: String, _ text: String) -> Bool {
        text.range(of: pattern, options: .regularExpression) != nil
    }
}

public func shortDate(_ date: Date) -> String {
    date.formatted(Date.FormatStyle(date: .numeric, time: .omitted).locale(Locale(identifier: "ru_BY")))
}
