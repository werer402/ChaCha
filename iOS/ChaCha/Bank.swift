import Foundation
import Observation

enum Status: String, CaseIterable, Codable, Identifiable {
    case executed = "Исполненные"
    case pending = "На подпись"
    case signed = "Принят банком"
    case processing = "В обработке"
    case rejected = "Отказанные"
    case draft = "Черновики"
    case cancelled = "Отменённые"

    var id: String { rawValue }
    var caption: String {
        switch self {
        case .executed: "Исполнен"
        case .pending: "Готов к подписанию"
        case .signed: "Принят банком"
        case .rejected: "Отклонён"
        case .draft: "Черновик"
        case .processing: "В обработке"
        case .cancelled: "Отменён"
        }
    }
}

enum Direction: String, CaseIterable, Identifiable {
    case all = "Все", income = "Поступления", outgoing = "Списания"
    var id: String { rawValue }
}

struct Account: Identifiable, Codable {
    let id: String
    let clientId: Int
    let name: String
    let currency: String
    var balance: Int
}

struct BankClientProfile: Identifiable, Codable {
    let id: Int
    let name: String
    let unp: String
    let opfShort: String
    let chiefName: String
    let chiefPhone: String
    let accounts: [String]

    var shortTitle: String {
        if name.hasPrefix("Индивидуальный предприниматель ") {
            let fio = name.replacingOccurrences(of: "Индивидуальный предприниматель ", with: "")
            let parts = fio.split(separator: " ")
            if parts.count >= 3 {
                return "ИП \(parts[0]) \(parts[1].prefix(1)).\(parts[2].prefix(1))."
            }
            return "ИП \(fio)"
        }
        return name
    }

    var juryScenarioHint: String {
        switch id {
        case 2000000020: return "Основной ИП · 2 счёта · 6 платежей"
        case 2000000021: return "ИП · 1 счёт (36 750 BYN) · 4 платежа"
        case 2000000022: return "Кассовый разрыв · баланс 18 BYN"
        case 2000000023: return "Пустая история · 0 операций"
        case 2000000024: return "Edge-кейс · нет открытых счетов"
        case 2000000030: return "ЮЛ · 4 счёта · 8 платежей"
        case 2000000031: return "ЮЛ · 3 счёта · 6 платежей"
        case 2000000032: return "ЮЛ · низкий остаток (205 BYN)"
        case 2000000033: return "ЮЛ · 1 счёт · 0 операций"
        case 2000000034: return "ЮЛ · нет открытых счетов"
        default: return opfShort
        }
    }
}

struct CounterpartyRecord: Identifiable, Codable {
    var id: String { "\(counterpartyId)-\(account)" }
    let counterpartyId: String
    let name: String
    let unp: String
    let account: String
    let bank: String
    let bic: String
}

struct Entry: Identifiable, Codable {
    var id = UUID()
    var backendDocumentId: Int? = nil
    var documentType: String? = nil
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
    return currency.isEmpty ? formatted : "\(formatted) \(currency)"
}

struct HistoryEvent: Identifiable, Codable {
    var id = UUID()
    var date = Date()
    var action: String
}

// MARK: - Bundled SeedData.json Decoder

private struct BundledSeedRoot: Decodable {
    struct RawClient: Decodable {
        struct OpfType: Decodable {
            let nameShort: String
        }
        struct Contacts: Decodable {
            let chiefName: String
            let chiefPhone: String
        }
        let id: Int
        let name: String
        let unp: String
        let type: OpfType
        let contacts: Contacts
        let accounts: [String]
    }

    struct RawAccount: Decodable {
        struct Curr: Decodable { let alphaCode: String }
        let accountNumber: String
        let clientId: Int
        let name: String
        let currency: Curr
        let balance: String
    }

    struct RawCounterparty: Decodable {
        let counterparty_id: String
        let name: String
        let unp: String
        let account: String
        let bank: String
        let bic: String
    }

    struct RawDocument: Decodable {
        struct Attr: Decodable {
            let enumName: String
            let value: String?
        }
        struct Stat: Decodable {
            let id: Int
            let name: String
        }
        let id: Int
        let docType: String
        let attributes: [Attr]
        let status: Stat
        let isFavorite: Bool
    }

    let clients: [RawClient]
    let accounts: [RawAccount]
    let counterpartiesByClient: [String: [RawCounterparty]]
    let documentsByClient: [String: [RawDocument]]
}

@Observable final class Bank {
    private struct Snapshot: Codable {
        var selectedClientId: Int = 2000000020
        var clients: [BankClientProfile]
        var allAccounts: [Account]
        var entriesByClient: [Int: [Entry]]
        var counterpartiesByClient: [Int: [CounterpartyRecord]]
        var journal: [HistoryEvent] = []
        var messages: [HistoryEvent] = []
        var localAudit: [RemoteAuditEntry] = []
    }

    let api = BackendClient()
    private let defaults: UserDefaults
    private let key = "ChaCha.iOS.hackathonBank.v2"
    private var snapshot: Snapshot

    var isBackendConnected = false
    var financeRevision = 0
    var backendStatusText = "Локальный контур (офлайн-база Хакатона)"
    var ollamaStatusText = "Резервный NLU-контур"
    var whisperReady = false
    var faults = RemoteFaultConfig()
    var remoteAuditLogs: [RemoteAuditEntry] = []

    var clients: [BankClientProfile] { snapshot.clients }

    var selectedClientId: Int {
        get { snapshot.selectedClientId }
        set {
            guard snapshot.selectedClientId != newValue else { return }
            snapshot.selectedClientId = newValue
            let cAccs = accounts
            selectedAccount = cAccs.first?.id ?? ""
            persist()
            Task { await refreshActiveClientFromBackend() }
        }
    }

    var activeClient: BankClientProfile {
        clients.first(where: { $0.id == selectedClientId }) ?? clients[0]
    }

    var accounts: [Account] {
        snapshot.allAccounts.filter { $0.clientId == selectedClientId }
    }

    var entries: [Entry] {
        snapshot.entriesByClient[selectedClientId] ?? []
    }

    var counterparties: [CounterpartyRecord] {
        snapshot.counterpartiesByClient[selectedClientId] ?? []
    }

    var journal: [HistoryEvent] { snapshot.journal }
    var messages: [HistoryEvent] { snapshot.messages }
    var selectedAccount = ""

    var activeAccount: Account? {
        let list = accounts
        guard !list.isEmpty else { return nil }
        return list.first(where: { $0.id == selectedAccount }) ?? list[0]
    }

    var displayedAuditLogs: [RemoteAuditEntry] {
        isBackendConnected && !remoteAuditLogs.isEmpty ? remoteAuditLogs : snapshot.localAudit
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: key),
           let stored = try? JSONDecoder().decode(Snapshot.self, from: data),
           !stored.clients.isEmpty {
            snapshot = stored
        } else {
            snapshot = Self.loadBundledSeed()
        }
        selectedAccount = accounts.first?.id ?? ""
    }

    func resetAllToSeed() {
        snapshot = Self.loadBundledSeed()
        faults = RemoteFaultConfig()
        selectedAccount = accounts.first?.id ?? ""
        appendLocalAudit(eventType: "DEMO_RESET", summary: "Состояние всех 10 клиентов сброшено к эталонной базе Хакатона")
        persist()
        Task {
            try? await api.resetDemo(clearAudit: false)
            await syncBackendHealthAndData()
        }
    }

    @MainActor
    func syncBackendHealthAndData() async {
        do {
            let health = try await api.checkHealth()
            isBackendConnected = true
            faults = health.faults
            backendStatusText = "FastAPI подключён (\(health.clientsLoaded) клиентов)"
            if health.financeApiVersion ?? 0 > 0 {
                backendStatusText += " · Анализ и зарплата"
            }
            if let llm = health.llm, llm.configured {
                ollamaStatusText = "LLM: \(llm.model) (\(llm.maskedKey))"
            } else if health.ollama.ready, let active = health.ollama.activeModel {
                ollamaStatusText = "Ollama: \(active)"
            } else if api.hasDirectLlmKey {
                ollamaStatusText = "Прямой API: \(api.llmModel)"
            } else {
                ollamaStatusText = "Ключ LLM не задан → Guarded NLU"
            }
            whisperReady = health.whisper.ready
            financeRevision += 1
            await refreshActiveClientFromBackend()
        } catch {
            isBackendConnected = false
            backendStatusText = "Офлайн-контур на устройстве (сервер \(api.baseURLString) недоступен)"
        }
    }

    @MainActor
    func refreshActiveClientFromBackend() async {
        guard isBackendConnected else { return }
        let cid = selectedClientId
        let cAccs = snapshot.allAccounts.enumerated().filter { $0.element.clientId == cid }
        for (idx, acc) in cAccs {
            if let balStr = try? await api.fetchBalance(iban: acc.id), let c = cents(balStr) {
                snapshot.allAccounts[idx].balance = c
            }
        }
        if let docsData = try? await api.fetchDocumentsData(clientId: cid),
           let rawDocs = try? JSONDecoder().decode([BundledSeedRoot.RawDocument].self, from: docsData) {
            snapshot.entriesByClient[cid] = rawDocs.map(Self.convertRawDoc)
        }
        if let logs = try? await api.fetchAuditLogs(limit: 100) {
            remoteAuditLogs = logs
        }
        persist()
    }

    @MainActor
    func applyFaults(_ updated: RemoteFaultConfig) async {
        faults = updated
        appendLocalAudit(
            eventType: "DEMO_FAULTS_UPDATED",
            summary: updated.anyEnabled ? "Включена симуляция сбоя API 500" : "Симуляция сбоев API 500 отключена"
        )
        if isBackendConnected, let remote = try? await api.updateFaults(updated) {
            faults = remote
            if let logs = try? await api.fetchAuditLogs(limit: 100) {
                remoteAuditLogs = logs
            }
        }
    }

    func appendLocalAudit(
        eventType: String,
        summary: String,
        method: String? = nil,
        endpoint: String? = nil,
        statusCode: Int? = nil,
        requestId: String? = UUID().uuidString,
        idempotencyKey: String? = nil,
        sessionId: String? = nil,
        details: [String: AnyCodableValue] = [:]
    ) {
        let nextId = (snapshot.localAudit.first?.id ?? 0) + 1
        let item = RemoteAuditEntry(
            id: nextId,
            timestamp: ISO8601DateFormatter().string(from: .now),
            sessionId: sessionId,
            clientId: selectedClientId,
            requestId: requestId,
            idempotencyKey: idempotencyKey,
            eventType: eventType,
            method: method,
            endpoint: endpoint,
            statusCode: statusCode,
            durationMs: Double.random(in: 1.8...9.4),
            summary: summary,
            details: details
        )
        snapshot.localAudit.insert(item, at: 0)
        persist()
    }

    func operations(account: String, direction: Direction = .all, filters: Filters = Filters()) -> [Entry] {
        entries.filter { entry in
            entry.account == account && [.executed, .signed].contains(entry.status) && entry.amount != nil &&
            (direction == .all || entry.incoming == (direction == .income)) && filters.includes(entry)
        }.sorted { $0.date > $1.date }
    }

    func toggleFavorite(_ id: Entry.ID) {
        guard var list = snapshot.entriesByClient[selectedClientId],
              let index = list.firstIndex(where: { $0.id == id }) else { return }
        list[index].favorite.toggle()
        snapshot.entriesByClient[selectedClientId] = list
        persist()
    }

    func addFavorites(_ ids: Set<Entry.ID>) {
        guard var list = snapshot.entriesByClient[selectedClientId] else { return }
        for index in list.indices where ids.contains(list[index].id) {
            list[index].favorite = true
        }
        snapshot.entriesByClient[selectedClientId] = list
        persist()
    }

    func saveDraft(_ entry: Entry) {
        var list = snapshot.entriesByClient[selectedClientId] ?? []
        guard !list.contains(where: { $0.id == entry.id }) else { return }
        var saved = entry
        saved.status = .pending
        list.insert(saved, at: 0)
        snapshot.entriesByClient[selectedClientId] = list
        appendLocalAudit(
            eventType: "DRAFT_CREATED",
            summary: "Создан черновик платежа · \(entry.party.isEmpty ? entry.title : entry.party)",
            method: "POST",
            endpoint: "/api/v1/clients/\(selectedClientId)/documents",
            statusCode: 201,
            idempotencyKey: UUID().uuidString
        )
        record("Сохранён черновик · \(entry.title)")
    }

    enum PaymentError: LocalizedError {
        case unavailable, incomplete, insufficient, sameAccount, backend500
        var errorDescription: String? {
            switch self {
            case .unavailable: "Документ уже обработан."
            case .incomplete: "Проверьте реквизиты платежа."
            case .insufficient: "Недостаточно средств на счёте."
            case .sameAccount: "Выберите разные счета в одной валюте."
            case .backend500: "Сервис шлюза АБС вернул ошибку 500 (включён режим симуляции сбоя)."
            }
        }
    }

    func confirm(_ entry: Entry) throws {
        guard entry.documentType != "PAYROLL_REGISTRY" else { throw PaymentError.unavailable }
        if faults.global500 || faults.sign500 {
            appendLocalAudit(
                eventType: "API_ERROR",
                summary: "POST /sign → 500 (симуляция сбоя шлюза АБС)",
                method: "POST",
                endpoint: "/api/v1/clients/\(selectedClientId)/documents/sign",
                statusCode: 500
            )
            throw PaymentError.backend500
        }

        var list = snapshot.entriesByClient[selectedClientId] ?? []
        let index = list.firstIndex(where: { $0.id == entry.id })
        if let index, ![Status.draft, .pending].contains(list[index].status) { throw PaymentError.unavailable }
        var result = entry
        if let index { result.favorite = list[index].favorite }
        result.date = .now

        if let amount = entry.amount {
            guard amount > 0,
                  let source = snapshot.allAccounts.firstIndex(where: { $0.id == entry.account && $0.clientId == selectedClientId }),
                  let destination = entry.destination, !destination.isEmpty,
                  entry.currency == snapshot.allAccounts[source].currency,
                  !entry.purpose.isEmpty, !entry.incoming else { throw PaymentError.incomplete }

            guard snapshot.allAccounts[source].balance >= amount else { throw PaymentError.insufficient }
            let target = snapshot.allAccounts.firstIndex(where: { $0.id == destination && $0.clientId == selectedClientId })
            if let target, target == source || snapshot.allAccounts[target].currency != snapshot.allAccounts[source].currency {
                throw PaymentError.sameAccount
            }
            snapshot.allAccounts[source].balance -= amount
            result.status = .signed
            if let target {
                snapshot.allAccounts[target].balance += amount
                var receipt = result
                receipt.id = UUID()
                receipt.account = destination
                receipt.destination = entry.account
                receipt.incoming = true
                receipt.status = .executed
                receipt.title = "Перевод со своего счёта"
                receipt.party = snapshot.allAccounts[source].name
                list.append(receipt)
            }
        } else {
            result.status = .processing
        }

        if let index { list[index] = result } else { list.insert(result, at: 0) }
        snapshot.entriesByClient[selectedClientId] = list
        appendLocalAudit(
            eventType: "DOCUMENT_SIGNED",
            summary: "Подписан и принят банком · \(result.party.isEmpty ? result.title : result.party) (\(money(result.amount ?? 0, result.currency ?? "BYN")))",
            method: "POST",
            endpoint: "/api/v1/clients/\(selectedClientId)/documents/\(result.backendDocumentId ?? 20096001)/sign",
            statusCode: 200,
            idempotencyKey: UUID().uuidString
        )
        record("Подтверждена отправка · \(result.title)")
    }

    func sendDemoMessage(_ message: String) {
        snapshot.messages.insert(HistoryEvent(action: message), at: 0)
        record("Сохранено сообщение")
    }

    func logAgentAction(_ action: String) {
        record(action)
    }

    private func record(_ action: String) {
        snapshot.journal.insert(HistoryEvent(action: action), at: 0)
        persist()
    }

    private func persist() {
        if let encoded = try? JSONEncoder().encode(snapshot) { defaults.set(encoded, forKey: key) }
    }

    private static func convertRawDoc(_ raw: BundledSeedRoot.RawDocument) -> Entry {
        var map: [String: String] = [:]
        for a in raw.attributes {
            if let v = a.value { map[a.enumName] = v }
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM.yyyy"
        let docDate = map["COMMON_COLUMNS_DOC_DATE"].flatMap(formatter.date(from:)) ?? .now
        let amountCents = map["COMMON_COLUMNS_AMOUNT"].flatMap(cents) ?? 0
        let status: Status = switch raw.status.id {
        case 17041: .executed
        case 17020: .signed
        case 17010: .pending
        case 17001: .draft
        case 17060: .cancelled
        default: .executed
        }
        var details: [String: String] = [:]
        if let unp = map["COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER"] { details["УНП"] = unp }
        if let bic = map["COMMON_COLUMNS_CONTRAGENT_BANK_BIC"] { details["БИК банка"] = bic }
        if let bankName = map["CONTRAGENT_BANK_NAME"] { details["Банк получателя"] = bankName }
        if let docNum = map["COMMON_COLUMNS_DOC_NUMBER"] { details["Номер документа"] = docNum }
        if let ref = map["COMMON_COLUMNS_DOC_REFERENCE"] { details["Референс АБС"] = ref }

        return Entry(
            backendDocumentId: raw.id,
            documentType: raw.docType,
            date: docDate,
            status: status,
            title: "\(raw.docType == "PAYROLL_REGISTRY" ? "Зарплатная ведомость" : "Платёжное поручение") №\(map["COMMON_COLUMNS_DOC_NUMBER"] ?? "\(raw.id)")",
            party: map["COMMON_COLUMNS_CONTRAGENT"] ?? "",
            purpose: map["PAYMENT_PURPOSE"] ?? "",
            account: map["COMMON_COLUMNS_CUSTOMER_ACCOUNT"],
            destination: map["COMMON_COLUMNS_CONTRAGENT_ACCOUNT"],
            amount: amountCents,
            currency: "BYN",
            incoming: false,
            favorite: raw.isFavorite,
            details: details
        )
    }

    private static func loadBundledSeed() -> Snapshot {
        if let url = Bundle.main.url(forResource: "SeedData", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode(BundledSeedRoot.self, from: data) {
            let clients = decoded.clients.map {
                BankClientProfile(
                    id: $0.id,
                    name: $0.name,
                    unp: $0.unp,
                    opfShort: $0.type.nameShort,
                    chiefName: $0.contacts.chiefName,
                    chiefPhone: $0.contacts.chiefPhone,
                    accounts: $0.accounts
                )
            }
            let accounts = decoded.accounts.map {
                Account(
                    id: $0.accountNumber,
                    clientId: $0.clientId,
                    name: $0.name,
                    currency: $0.currency.alphaCode,
                    balance: cents($0.balance) ?? 0
                )
            }
            var entriesByClient: [Int: [Entry]] = [:]
            for (cidStr, rawDocs) in decoded.documentsByClient {
                if let cid = Int(cidStr) {
                    entriesByClient[cid] = rawDocs.map(convertRawDoc)
                }
            }
            var cpsByClient: [Int: [CounterpartyRecord]] = [:]
            for (cidStr, rawCps) in decoded.counterpartiesByClient {
                if let cid = Int(cidStr) {
                    cpsByClient[cid] = rawCps.map {
                        CounterpartyRecord(
                            counterpartyId: $0.counterparty_id,
                            name: $0.name,
                            unp: $0.unp,
                            account: $0.account,
                            bank: $0.bank,
                            bic: $0.bic
                        )
                    }
                }
            }
            return Snapshot(
                selectedClientId: 2000000020,
                clients: clients,
                allAccounts: accounts,
                entriesByClient: entriesByClient,
                counterpartiesByClient: cpsByClient
            )
        }

        // Minimal emergency fallback if SeedData.json not in bundle (e.g. unit test)
        let fallbackClient = BankClientProfile(
            id: 2000000020,
            name: "Индивидуальный предприниматель Васин Александр Сергеевич",
            unp: "791006979",
            opfShort: "ИП",
            chiefName: "Васин Анатолий Константинович",
            chiefPhone: "375331214152",
            accounts: ["BY02BPSB30121962750139330010"]
        )
        return Snapshot(
            selectedClientId: 2000000020,
            clients: [fallbackClient],
            allAccounts: [
                Account(id: "BY02BPSB30121962750139330010", clientId: 2000000020, name: "Основной счёт", currency: "BYN", balance: 2495000)
            ],
            entriesByClient: [2000000020: []],
            counterpartiesByClient: [2000000020: []]
        )
    }
}
