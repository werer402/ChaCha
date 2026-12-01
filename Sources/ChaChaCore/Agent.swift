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
    private static let numberPattern = #"[+−-]?[0-9]+(?:[ \u00A0\u202F]+[0-9]+)*(?:[.,][0-9]+)?"#
    private static let amountPattern = numberPattern + #"\s*(?:byn|руб(?:лей|ля)?|белорусских рублей)(?!\p{L})"#
    private static let clarification = " — уточнение: "

    public static func mergedQuery(_ input: String, pending: String, org: Organization) -> String {
        guard !pending.isEmpty else { return input }
        let direct = ruleIntent(input, org: org)
        guard direct.op == .unknown || direct.op == .lookup else { return input }
        return pending + clarification + input
    }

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
            let references = referenceTokens(query)
            let accounts = org.accounts.filter { account in
                let stem = account.name.lowercased().split(separator: " ").first.map(String.init) ?? ""
                return references.contains(account.last4) || query.contains(account.name.lowercased()) ||
                    (stem.count > 6 && query.contains(String(stem.dropLast(2))))
            }
            let numbered = org.cards.filter { references.contains($0.last4) }
            let cards = numbered.isEmpty ? org.cards.filter { cardNameMention($0, in: query) } : numbered
            let account = accounts.count == 1 ? accounts[0].name : (accounts.isEmpty ? "" : query)
            let card = cards.count == 1 ? cards[0].last4 : (cards.isEmpty ? "" : query)
            let ignoredNumbers = org.accounts.map(\.last4) + org.cards.map(\.last4)
            let chunks = query.components(separatedBy: clarification)
            let amount = chunks.reversed().compactMap { part -> String? in
                if let range = part.range(of: amountPattern, options: .regularExpression) {
                    return numberTokens(String(part[range])).first
                }
                let candidates = numberTokens(part).filter { !ignoredNumbers.contains($0) }
                return candidates.count == 1 ? candidates[0] : nil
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
            let latest = query.components(separatedBy: clarification).last ?? query
            guard !hasMatch(#"(^|\s)[−-]\s*\d"#, latest), let amount = try? parseAmount(intent.amount) else {
                return AgentReply("Укажите положительную сумму в BYN. Например, 150,50 BYN.", clarify: true)
            }
            let accounts = org.accounts.filter {
                equals($0.name, intent.account) || numberTokens(intent.account).contains($0.last4)
            }
            let account = intent.account.isEmpty ? org.accounts.first : (accounts.count == 1 ? accounts[0] : nil)
            guard let account else { return AgentReply("Уточните счёт списания.", route: "accounts", clarify: true) }
            let targetID: String
            if intent.op == .card {
                let targets = numberTokens(intent.target)
                let spoken = referenceTokens(query)
                let spokenCards = org.cards.filter { spoken.contains($0.last4) }
                let matches = org.cards.filter { card in
                    let named = spokenCards.isEmpty && cardNameMention(card, in: query)
                    return (equals(card.name, intent.target) && named) ||
                        (targets.contains(card.last4) && (spoken.contains(card.last4) || named))
                }
                let known = org.cards.map(\.last4) + org.accounts.map(\.last4)
                let hasUnknownReference = spoken.contains {
                    $0.filter(\.isNumber).count >= 4 && !known.contains($0) && (try? parseAmount($0)) != amount
                } || spokenCards.count > 1
                let card = !hasUnknownReference && matches.count == 1 ? matches[0]
                    : (!hasUnknownReference && org.cards.count == 1 && intent.target.isEmpty ? org.cards.first : nil)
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

    private static let numberRegex = try! NSRegularExpression(pattern: numberPattern)

    private static func referenceTokens(_ input: String) -> [String] {
        numberTokens(input.replacingOccurrences(of: amountPattern, with: " ", options: [.regularExpression, .caseInsensitive]))
    }

    private static func numberTokens(_ input: String) -> [String] {
        numberRegex.matches(in: input, range: NSRange(input.startIndex..., in: input)).compactMap {
            Range($0.range, in: input).map { String(input[$0]) }
        }
    }

    private static func cardNameMention(_ card: Card, in query: String) -> Bool {
        let stem = card.name.lowercased().replacingOccurrences(of: "карта", with: "карт")
        return query.lowercased().contains(stem)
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
