import Foundation

struct RemoteFaultConfig: Codable, Equatable {
    var global500: Bool = false
    var clients500: Bool = false
    var balance500: Bool = false
    var counterparties500: Bool = false
    var documents500: Bool = false
    var sign500: Bool = false

    var anyEnabled: Bool {
        global500 || clients500 || balance500 || counterparties500 || documents500 || sign500
    }
}

struct RemoteOllamaStatus: Codable {
    var connected: Bool
    var url: String
    var configuredModel: String
    var activeModel: String?
    var ready: Bool
}

struct RemoteWhisperStatus: Codable {
    var fasterWhisperInstalled: Bool
    var model: String
    var device: String
    var voiceBridgeConnected: Bool
    var ready: Bool
}

struct RemoteLlmSummary: Codable {
    var configured: Bool
    var maskedKey: String
    var baseUrl: String
    var model: String
    var temperature: Double
}

struct BackendHealthResponse: Codable {
    var status: String
    var clientsLoaded: Int
    var accountsLoaded: Int
    var financeApiVersion: Int?
    var faults: RemoteFaultConfig
    var llm: RemoteLlmSummary?
    var ollama: RemoteOllamaStatus
    var whisper: RemoteWhisperStatus
}

struct RemoteApiCallTrace: Codable, Identifiable {
    var id: String { "\(step)-\(requestId)" }
    var step: Int
    var method: String
    var path: String
    var requestId: String
    var statusCode: Int
    var durationMs: Double
    var summary: String
}

struct RemoteExecutionTrace: Codable {
    var intent: String
    var engine: String
    var apiCalls: [RemoteApiCallTrace] = []
    var facts: [String] = []
    var assumptions: [String] = []
    var gaps: [String] = []
    var decisionReason: String = ""
}

struct RemoteAgentDraftCard: Codable {
    var documentId: Int
    var clientId: Int
    var customerAccount: String
    var counterpartyName: String
    var counterpartyUnp: String
    var counterpartyAccount: String
    var counterpartyBank: String
    var counterpartyBic: String
    var amount: String
    var currency: String
    var purpose: String
    var status: String
}

struct RemoteTemplateField: Codable {
    var label: String
    var value: String?
}

struct RemoteTemplateDraft: Codable, Identifiable {
    var id: String
    var title: String
    var fields: [RemoteTemplateField]
}

struct RemotePlanStep: Codable, Identifiable, Equatable {
    var id: String
    var title: String
    var detail: String? = nil
    var status: String = "done"
}

private struct RemoteAgentEvent: Decodable {
    let type: String
    let title: String?
    let steps: [RemotePlanStep]?
    let stepId: String?
    let label: String?
    let detail: String?
    let status: String?
    let response: RemoteAgentChatResponse?
}

struct RemoteAgentChatResponse: Codable {
    var sessionId: String
    var clientId: Int
    var reply: String
    var planTitle: String?
    var plan: [RemotePlanStep]?
    var steps: [String]
    var footnote: String?
    var draft: RemoteAgentDraftCard?
    var repeatPrompt: String?
    var templateDrafts: [RemoteTemplateDraft]?
    var charts: [FinanceChart]?
    var suggestions: [String]?
    var payroll: PayrollPreview?
    var trace: RemoteExecutionTrace
    var tag: String
    var tagStyle: String
}

struct RemoteSmsResponse: Codable {
    var documentId: Int
    var maskedPhone: String
    var demoSmsCode: String?
    var expiresInSec: Int
    var message: String
}

struct RemoteDocStatus: Codable {
    var id: Int
    var name: String
    var businessDescription: String?
    var iconName: String?
    var statusColor: String?
}

struct RemoteConfirmSmsResponse: Codable {
    var sessionId: String
    var documentId: Int
    var status: RemoteDocStatus
    var updatedBalance: String
    var accountNumber: String
    var reply: String
    var planTitle: String?
    var plan: [RemotePlanStep]?
    var steps: [String]
    var trace: RemoteExecutionTrace?
}

struct RemoteAuditEntry: Codable, Identifiable {
    var id: Int
    var timestamp: String
    var sessionId: String?
    var clientId: Int?
    var requestId: String?
    var idempotencyKey: String?
    var eventType: String
    var method: String?
    var endpoint: String?
    var statusCode: Int?
    var durationMs: Double?
    var summary: String
    var details: [String: AnyCodableValue] = [:]

    var prettyDetailsJSON: String {
        guard !details.isEmpty,
              let data = try? JSONEncoder.pretty.encode(details),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }
}

enum AnyCodableValue: Codable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case object([String: AnyCodableValue])
    case array([AnyCodableValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let v = try? container.decode(Bool.self) {
            self = .bool(v)
        } else if let v = try? container.decode(Int.self) {
            self = .int(v)
        } else if let v = try? container.decode(Double.self) {
            self = .double(v)
        } else if let v = try? container.decode(String.self) {
            self = .string(v)
        } else if let v = try? container.decode([String: AnyCodableValue].self) {
            self = .object(v)
        } else if let v = try? container.decode([AnyCodableValue].self) {
            self = .array(v)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let v): try container.encode(v)
        case .int(let v): try container.encode(v)
        case .double(let v): try container.encode(v)
        case .bool(let v): try container.encode(v)
        case .object(let v): try container.encode(v)
        case .array(let v): try container.encode(v)
        case .null: try container.encodeNil()
        }
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }
}

enum BackendError: LocalizedError {
    case invalidURL
    case financeUnavailable
    case invalidFinanceResponse
    case serverError(Int, String)

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Некорректный адрес сервера."
        case .financeUnavailable:
            return "На сервере ноутбука нет этого раздела. Обновите main в папке, из которой запущен ChaCha, и перезапустите сервер."
        case .invalidFinanceResponse:
            return "Сервер ответил в неожиданном формате. Проверьте, что в настройках указан адрес FastAPI с портом 8000."
        case .serverError(_, let msg):
            return msg
        }
    }
}

final class BackendClient {
    static let serverURLKey = "ChaCha.iOS.serverURL.v1"
    static let llmApiKeyKey = "ChaCha.iOS.llmApiKey.localQwen.v2"
    static let llmBaseURLKey = "ChaCha.iOS.llmBaseURL.localQwen.v2"
    static let llmModelKey = "ChaCha.iOS.llmModel.localQwen.v2"

    var baseURLString: String {
        get {
            let stored = UserDefaults.standard.string(forKey: Self.serverURLKey) ?? "http://127.0.0.1:8000"
            return stored.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        set {
            UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.serverURLKey)
        }
    }

    var llmApiKey: String {
        get { (UserDefaults.standard.string(forKey: Self.llmApiKeyKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.llmApiKeyKey) }
    }

    var llmBaseURL: String {
        get {
            let v = (UserDefaults.standard.string(forKey: Self.llmBaseURLKey) ?? "http://127.0.0.1:8081/v1").trimmingCharacters(in: .whitespacesAndNewlines)
            return v.isEmpty ? "http://127.0.0.1:8081/v1" : (v.hasSuffix("/") ? String(v.dropLast()) : v)
        }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.llmBaseURLKey) }
    }

    var llmModel: String {
        get {
            let v = (UserDefaults.standard.string(forKey: Self.llmModelKey) ?? "qwen3").trimmingCharacters(in: .whitespacesAndNewlines)
            return v.isEmpty ? "qwen3" : v
        }
        set { UserDefaults.standard.set(newValue.trimmingCharacters(in: .whitespacesAndNewlines), forKey: Self.llmModelKey) }
    }

    var hasDirectLlmKey: Bool { false }

    private func makeURL(_ path: String) throws -> URL {
        let address = baseURLString.contains("://") ? baseURLString : "http://" + baseURLString
        guard var base = URLComponents(string: address),
              ["http", "https"].contains(base.scheme?.lowercased() ?? ""),
              let host = base.host, !host.isEmpty else { throw BackendError.invalidURL }
        var prefix = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        for suffix in ["api/health", "docs", "openapi.json"] {
            if prefix == suffix {
                prefix = ""
                break
            }
            if prefix.hasSuffix("/" + suffix) {
                prefix.removeLast(suffix.count + 1)
                break
            }
        }
        guard let route = URLComponents(string: path) else { throw BackendError.invalidURL }
        base.path = (prefix.isEmpty ? "" : "/" + prefix) + route.path
        base.percentEncodedQuery = route.percentEncodedQuery
        base.fragment = nil
        guard let url = base.url else { throw BackendError.invalidURL }
        return url
    }

    private func bankHeaders(sessionId: String? = nil, idempotent: Bool = false) -> [String: String] {
        var h = [
            "Authorization": "Bearer chacha-ios-client",
            "X-Request-ID": UUID().uuidString,
            "Content-Type": "application/json",
        ]
        if let sessionId { h["X-Session-ID"] = sessionId }
        if idempotent { h["X-Idempotency-Key"] = UUID().uuidString }
        return h
    }

    private func extractErrorMessage(_ data: Data, statusCode: Int) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let detail = obj["detail"] as? String { return detail }
            if let message = obj["message"] as? String { return message }
            if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String { return msg }
        }
        return "Ошибка сервера (HTTP \(statusCode))"
    }

    func checkHealth() async throws -> BackendHealthResponse {
        var req = URLRequest(url: try makeURL("/api/health"))
        req.timeoutInterval = 6.0
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw BackendError.serverError((resp as? HTTPURLResponse)?.statusCode ?? 500, "Сервер недоступен")
        }
        return try JSONDecoder().decode(BackendHealthResponse.self, from: data)
    }

    func sendChat(
        sessionId: String,
        clientId: Int,
        message: String,
        preferredAccount: String?,
        onPlan: @MainActor (String, [RemotePlanStep]) -> Void,
        onStep: @MainActor (RemotePlanStep) -> Void
    ) async throws -> RemoteAgentChatResponse {
        var req = URLRequest(url: try makeURL("/api/agent/chat/stream"))
        req.httpMethod = "POST"
        req.timeoutInterval = 90.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any?] = [
            "sessionId": sessionId,
            "clientId": clientId,
            "message": message,
            "preferredAccount": preferredAccount,
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload.compactMapValues { $0 })
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        guard let http = resp as? HTTPURLResponse else { throw BackendError.invalidURL }
        guard http.statusCode == 200 else {
            throw BackendError.serverError(http.statusCode, "Сервер не принял запрос агента")
        }
        let decoder = JSONDecoder()
        for try await line in bytes.lines where !line.isEmpty {
            let event = try decoder.decode(RemoteAgentEvent.self, from: Data(line.utf8))
            if event.type == "plan", let steps = event.steps {
                await onPlan(event.title ?? "План выполнения", steps)
            }
            if event.type == "step", let label = event.label {
                let step = RemotePlanStep(
                    id: event.stepId ?? UUID().uuidString,
                    title: label,
                    detail: event.detail,
                    status: event.status ?? "running"
                )
                await onStep(step)
            }
            if event.type == "result", let response = event.response { return response }
            if event.type == "error" {
                throw BackendError.serverError(500, event.label ?? "Ошибка сценария")
            }
        }
        throw BackendError.serverError(502, "Соединение прервалось до результата")
    }

    func financeOverview(clientId: Int, days: Int, account: String?) async throws -> FinanceOverview {
        try await fetchFinance("/api/agent/analysis", items: [
            URLQueryItem(name: "clientId", value: String(clientId)),
            URLQueryItem(name: "days", value: String(days)),
            URLQueryItem(name: "account", value: account),
        ])
    }

    func payroll(clientId: Int, period: String, account: String?, sessionId: String? = nil) async throws -> PayrollPreview {
        try await fetchFinance("/api/agent/payroll", items: [
            URLQueryItem(name: "clientId", value: String(clientId)),
            URLQueryItem(name: "period", value: period),
            URLQueryItem(name: "account", value: account),
            URLQueryItem(name: "sessionId", value: sessionId),
        ], method: sessionId == nil ? "GET" : "POST")
    }

    private func fetchFinance<T: Decodable>(_ path: String, items: [URLQueryItem], method: String = "GET") async throws -> T {
        guard var components = URLComponents(url: try makeURL(path), resolvingAgainstBaseURL: false) else {
            throw BackendError.invalidURL
        }
        components.queryItems = items.filter { $0.value != nil }
        guard let url = components.url else { throw BackendError.invalidURL }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let error as URLError where error.code != .cancelled {
            let message = error.code == .timedOut
                ? "Сервер не успел ответить. Обновите раздел."
                : "Не удалось связаться с сервером по адресу \(baseURLString). Проверьте Wi-Fi и доступ к локальной сети."
            throw BackendError.serverError(0, message)
        }
        guard let http = response as? HTTPURLResponse else { throw BackendError.invalidFinanceResponse }
        if http.statusCode == 404,
           let body = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           body["detail"] == "Not Found" {
            throw BackendError.financeUnavailable
        }
        guard http.statusCode == 200 else {
            throw BackendError.serverError(http.statusCode, extractErrorMessage(data, statusCode: http.statusCode))
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw BackendError.invalidFinanceResponse
        }
    }

    func requestSms(sessionId: String, clientId: Int, documentId: Int) async throws -> RemoteSmsResponse {
        var req = URLRequest(url: try makeURL("/api/agent/request-sms"))
        req.httpMethod = "POST"
        req.timeoutInterval = 8.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "sessionId": sessionId,
            "clientId": clientId,
            "documentId": documentId,
        ])
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw BackendError.invalidURL }
        if http.statusCode != 200 {
            throw BackendError.serverError(http.statusCode, extractErrorMessage(data, statusCode: http.statusCode))
        }
        return try JSONDecoder().decode(RemoteSmsResponse.self, from: data)
    }

    func confirmSms(
        sessionId: String,
        clientId: Int,
        documentId: Int,
        smsCode: String
    ) async throws -> RemoteConfirmSmsResponse {
        var req = URLRequest(url: try makeURL("/api/agent/confirm-sms"))
        req.httpMethod = "POST"
        req.timeoutInterval = 10.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "sessionId": sessionId,
            "clientId": clientId,
            "documentId": documentId,
            "smsCode": smsCode,
        ])
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw BackendError.invalidURL }
        if http.statusCode != 200 {
            throw BackendError.serverError(http.statusCode, extractErrorMessage(data, statusCode: http.statusCode))
        }
        return try JSONDecoder().decode(RemoteConfirmSmsResponse.self, from: data)
    }

    func cancelDraft(sessionId: String, clientId: Int, documentId: Int) async throws {
        var req = URLRequest(url: try makeURL("/api/agent/cancel"))
        req.httpMethod = "POST"
        req.timeoutInterval = 6.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "sessionId": sessionId,
            "clientId": clientId,
            "documentId": documentId,
        ])
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw BackendError.invalidURL }
        guard http.statusCode == 200 else {
            throw BackendError.serverError(http.statusCode, extractErrorMessage(data, statusCode: http.statusCode))
        }
    }

    func fetchBalance(iban: String) async throws -> String {
        var req = URLRequest(url: try makeURL("/api/v1/accounts/\(iban)/balance"))
        req.timeoutInterval = 5.0
        for (k, v) in bankHeaders() { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let bal = obj["balance"] as? String else {
            throw BackendError.serverError(500, "Не удалось получить баланс")
        }
        return bal
    }

    func fetchDocumentsData(clientId: Int) async throws -> Data {
        var req = URLRequest(url: try makeURL("/api/v1/clients/\(clientId)/documents?limit=100"))
        req.timeoutInterval = 6.0
        for (k, v) in bankHeaders() { req.setValue(v, forHTTPHeaderField: k) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw BackendError.serverError((resp as? HTTPURLResponse)?.statusCode ?? 500, "Ошибка загрузки документов")
        }
        return data
    }

    func fetchAuditLogs(clientId: Int? = nil, limit: Int = 80) async throws -> [RemoteAuditEntry] {
        var query = "?limit=\(limit)"
        if let clientId { query += "&clientId=\(clientId)" }
        var req = URLRequest(url: try makeURL("/api/audit/logs" + query))
        req.timeoutInterval = 5.0
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw BackendError.serverError(500, "Не удалось загрузить аудит-лог")
        }
        return try JSONDecoder().decode([RemoteAuditEntry].self, from: data)
    }

    func updateFaults(_ config: RemoteFaultConfig) async throws -> RemoteFaultConfig {
        var req = URLRequest(url: try makeURL("/api/demo/faults"))
        req.httpMethod = "POST"
        req.timeoutInterval = 5.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(config)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw BackendError.serverError(500, "Не удалось обновить Fault Injection")
        }
        return try JSONDecoder().decode(RemoteFaultConfig.self, from: data)
    }

    func resetDemo(clearAudit: Bool = false) async throws {
        var req = URLRequest(url: try makeURL("/api/demo/reset?clearAudit=\(clearAudit)"))
        req.httpMethod = "POST"
        req.timeoutInterval = 6.0
        _ = try await URLSession.shared.data(for: req)
    }

    func transcribeAudio(fileURL: URL) async throws -> String {
        let audioData = try Data(contentsOf: fileURL)
        let boundary = "Boundary-\(UUID().uuidString)"
        var req = URLRequest(url: try makeURL("/api/agent/transcribe"))
        req.httpMethod = "POST"
        req.timeoutInterval = 25.0
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"voice.m4a\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: audio/mp4\r\n\r\n".data(using: .utf8)!)
        body.append(audioData)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)
        req.httpBody = body

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else { throw BackendError.invalidURL }
        if http.statusCode != 200 {
            throw BackendError.serverError(http.statusCode, extractErrorMessage(data, statusCode: http.statusCode))
        }
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (obj?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    func pushLlmConfigToBackend() async throws -> RemoteLlmSummary {
        var req = URLRequest(url: try makeURL("/api/demo/llm-config"))
        req.httpMethod = "POST"
        req.timeoutInterval = 8.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "apiKey": llmApiKey,
            "baseUrl": llmBaseURL,
            "model": llmModel,
            "temperature": 0.2,
            "persistToEnv": true,
        ])
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw BackendError.serverError(500, "Сервер ноутбука недоступен")
        }
        return try JSONDecoder().decode(RemoteLlmSummary.self, from: data)
    }

    func verifyBackendModel() async throws -> String {
        var request = URLRequest(url: try makeURL("/api/demo/llm-config/test"))
        request.httpMethod = "POST"
        request.timeoutInterval = 35
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw BackendError.invalidURL }
        guard http.statusCode == 200 else {
            throw BackendError.serverError(http.statusCode, extractErrorMessage(data, statusCode: http.statusCode))
        }
        let result = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return result?["sampleReply"] as? String ?? "Подключено"
    }

    func directLlmCompletion(messages: [[String: String]], temperature: Double = 0.2, timeout: TimeInterval = 35.0) async throws -> String {
        throw BackendError.serverError(503, "Модель работает через сервер ноутбука. Проверьте подключение к FastAPI.")
    }
}
