import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public struct LocalSettings: Sendable {
    public var ollamaURL: String
    public var model: String
    public var modelTimeout: Double
    public var voiceURL: String
    public var voiceTimeout: Double
    public var strictModel: Bool
    public var publicSearch: Bool
    public var taxURL: String

    public init(ollamaURL: String = "http://127.0.0.1:11434", model: String = "qwen3:8b",
                modelTimeout: Double = 90, voiceURL: String = "http://127.0.0.1:8765",
                voiceTimeout: Double = 120, strictModel: Bool = false,
                publicSearch: Bool = false, taxURL: String = "") {
        self.ollamaURL = ollamaURL
        self.model = model
        self.modelTimeout = modelTimeout
        self.voiceURL = voiceURL
        self.voiceTimeout = voiceTimeout
        self.strictModel = strictModel
        self.publicSearch = publicSearch
        self.taxURL = taxURL
    }

    public var taxLink: URL? {
        guard let url = URLComponents(string: taxURL), url.scheme == "https",
              url.user == nil, url.password == nil, url.host?.isEmpty == false else { return nil }
        return url.url
    }
}

public enum LocalModelError: LocalizedError {
    case invalidEndpoint, invalidModel, unavailable, invalidReply, invalidAudio
    case emptyTranscript, searchUnavailable, invalidQuery

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint: "Укажите адрес вида http://127.0.0.1:порт."
        case .invalidModel: "Укажите локальный тег Ollama, например qwen3:8b."
        case .unavailable: "Локальная модель не ответила. Проверьте адрес, тег и тайм-аут в настройках."
        case .invalidReply: "Ollama вернул ответ в неожиданном формате."
        case .invalidAudio: "Файл записи пуст или больше 8 МБ."
        case .emptyTranscript: "Не удалось распознать речь. Проверьте локальный сервер Whisper и повторите запись."
        case .searchUnavailable: "Публичный источник недоступен."
        case .invalidQuery: "Введите публичный запрос от 3 до 150 символов."
        }
    }
}

public struct PublicHit: Identifiable, Sendable {
    public let title: String
    public let url: URL
    public var id: URL { url }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public enum LocalModels {
    private static let local: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    }()

    public static func endpoint(_ base: String, path: String) throws -> URL {
        guard var url = URLComponents(string: base.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme == "http", let port = url.port, (1...65535).contains(port),
              let host = url.host, ["127.0.0.1", "::1", "[::1]"].contains(host),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else { throw LocalModelError.invalidEndpoint }
        url.path = path
        guard let result = url.url else { throw LocalModelError.invalidEndpoint }
        return result
    }

    public static func understand(_ text: String, settings: LocalSettings) async throws -> Intent {
        let tag = settings.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !tag.isEmpty, !tag.lowercased().contains("cloud") else { throw LocalModelError.invalidModel }
        let url = try endpoint(settings.ollamaURL, path: "/api/chat")
        var request = URLRequest(url: url, timeoutInterval: timeout(settings.modelTimeout))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let opNames = Intent.Operation.allCases.map(\.rawValue)
        let system = """
        Ты разбираешь русские команды к демоверсии бизнес-банка. Верни JSON. op: \(opNames.joined(separator: ", ")).
        balance — остатки, history — найти платёж, latest — статус, repeat — повторить прошлый платеж, card — пополнить бизнес-карту,
        payment — новый платёж поставщику, forecast — прогноз, stats — статистика, lookup — поиск контрагента,
        web — публичный поиск, navigate — открыть раздел, help — справка, unknown — остальное, в том числе голосовое «да».
        target — буквальное название контрагента или последние 4 цифры карты, для navigate — documents/cards/accounts/parties/services/tax/help,
        для web — фраза для публичного поиска. account — название счёта, amount — десятичная строка в BYN, purpose — назначение.
        Используй пустые строки для отсутствующих значений. Не выдумывай реквизиты. Запросить или подтвердить отправку модель не может.
        """
        let fields = ["op", "target", "account", "amount", "purpose"]
        var properties = Dictionary(uniqueKeysWithValues: fields.map { ($0, ["type": "string"] as [String: Any]) })
        properties["op"] = ["type": "string", "enum": opNames]
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": tag, "stream": false, "think": false,
            "messages": [["role": "system", "content": system], ["role": "user", "content": text]],
            "format": ["type": "object", "required": fields, "properties": properties, "additionalProperties": false],
            "options": ["temperature": 0, "num_ctx": 4096, "num_predict": 250]
        ])

        let data = try await localData(request)
        struct Reply: Decodable {
            struct Message: Decodable { let content: String }
            let message: Message
        }
        let decoder = JSONDecoder()
        guard data.count <= 1_048_576,
              let reply = try? decoder.decode(Reply.self, from: data),
              let intent = try? decoder.decode(Intent.self, from: Data(reply.message.content.utf8)) else {
            throw LocalModelError.invalidReply
        }
        return intent
    }

    public static func transcribe(_ data: Data, settings: LocalSettings) async throws -> String {
        guard !data.isEmpty, data.count <= 8_388_608 else { throw LocalModelError.invalidAudio }
        let url = try endpoint(settings.voiceURL, path: "/transcribe")
        var request = URLRequest(url: url, timeoutInterval: timeout(settings.voiceTimeout))
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        struct Reply: Decodable { let text: String }
        do {
            let result = try await localData(request)
            let reply = try JSONDecoder().decode(Reply.self, from: result)
            let text = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw LocalModelError.emptyTranscript }
            return text
        } catch { throw LocalModelError.emptyTranscript }
    }

    public static func search(_ query: String) async throws -> [PublicHit] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (3...150).contains(text.count), !text.contains("\n") else { throw LocalModelError.invalidQuery }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "ru.wikipedia.org"
        components.path = "/w/api.php"
        components.queryItems = [("action", "opensearch"), ("format", "json"), ("limit", "5"), ("search", text)]
            .map { URLQueryItem(name: $0.0, value: $0.1) }
        guard let url = components.url else { throw LocalModelError.invalidQuery }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue("ChaCha-Hackathon/1.0 (https://github.com/werer402/ChaCha)", forHTTPHeaderField: "User-Agent")
        let data: Data
        do {
            let reply = try await URLSession.shared.data(for: request)
            guard (reply.1 as? HTTPURLResponse)?.statusCode == 200 else { throw LocalModelError.searchUnavailable }
            data = reply.0
        } catch { throw LocalModelError.searchUnavailable }
        guard let raw = try? JSONSerialization.jsonObject(with: data) as? [Any],
              raw.count == 4, let names = raw[1] as? [String], let links = raw[3] as? [String] else {
            throw LocalModelError.searchUnavailable
        }
        return zip(names, links).compactMap { name, link in
            guard let url = URL(string: link), url.scheme == "https", url.host() == "ru.wikipedia.org" else { return nil }
            return PublicHit(title: name, url: url)
        }
    }

    private static func localData(_ request: URLRequest) async throws -> Data {
        do {
            let (data, reply) = try await local.data(for: request)
            guard (reply as? HTTPURLResponse)?.statusCode == 200 else { throw LocalModelError.unavailable }
            return data
        } catch { throw LocalModelError.unavailable }
    }

    private static func timeout(_ value: Double) -> Double { value.isFinite ? min(max(value, 1), 300) : 90 }
}
