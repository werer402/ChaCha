#if os(macOS)
import AppKit
@preconcurrency import AVFoundation
import ChaChaCore
import SwiftUI

@main
struct ChaChaApplication: App {
    @State private var preferences = Preferences()

    init() {
        if CommandLine.arguments.contains("--self-test") {
            precondition(Bank().active.accounts.count == 2)
            print("ChaCha native · bank ready")
            exit(EXIT_SUCCESS)
        }
    }

    var body: some Scene {
        WindowGroup("ChaCha — Бизнес-банк", id: "bank") {
            Workspace(preferences: preferences)
                .frame(minWidth: 950, minHeight: 630)
                .tint(Theme.accent)
        }
        .defaultSize(width: 1270, height: 800)

        Settings {
            PreferencesView(prefs: preferences)
                .tint(Theme.accent)
        }
    }
}

enum Section: String, CaseIterable, Identifiable {
    case home, documents, cards, accounts, parties, services, tax, search, help
    var id: String { rawValue }

    var title: String {
        switch self {
        case .home: "Обзор"
        case .documents: "Документы"
        case .cards: "Карты"
        case .accounts: "Счета"
        case .parties: "Контрагенты"
        case .services: "Сервисы"
        case .tax: "Налоги"
        case .search: "Поиск"
        case .help: "Помощь"
        }
    }
    var symbol: String {
        switch self {
        case .home: "square.grid.2x2"
        case .documents: "doc.on.doc"
        case .cards: "creditcard"
        case .accounts: "building.columns"
        case .parties: "person.2"
        case .services: "square.stack"
        case .tax: "tray"
        case .search: "magnifyingglass"
        case .help: "questionmark.circle"
        }
    }
}

enum Theme {
    static let accent = Color(red: 0.39, green: 0.23, blue: 0.81)
    static let soft = accent.opacity(0.13)
    static let line = Color.secondary.opacity(0.2)
    static let panel = Color(nsColor: .controlBackgroundColor)
    static let page = Color(nsColor: .windowBackgroundColor)
}

@MainActor @Observable
final class Preferences {
    private let defaults = UserDefaults.standard
    var ollamaURL = "http://127.0.0.1:11434" { didSet { defaults.set(ollamaURL, forKey: "ollama_url") } }
    var model = "qwen3:8b" { didSet { defaults.set(model, forKey: "ollama_model") } }
    var modelTimeout = 90.0 { didSet { defaults.set(modelTimeout, forKey: "ollama_timeout") } }
    var voiceURL = "http://127.0.0.1:8765" { didSet { defaults.set(voiceURL, forKey: "voice_url") } }
    var voiceTimeout = 120.0 { didSet { defaults.set(voiceTimeout, forKey: "voice_timeout") } }
    var strictModel = false { didSet { defaults.set(strictModel, forKey: "strict_model") } }
    var publicSearch = false { didSet { defaults.set(publicSearch, forKey: "public_search") } }
    var taxURL = "" { didSet { defaults.set(taxURL, forKey: "tax_portal_url") } }

    init() {
        ollamaURL = defaults.string(forKey: "ollama_url") ?? ollamaURL
        model = defaults.string(forKey: "ollama_model") ?? model
        modelTimeout = defaults.object(forKey: "ollama_timeout") as? Double ?? modelTimeout
        voiceURL = defaults.string(forKey: "voice_url") ?? voiceURL
        voiceTimeout = defaults.object(forKey: "voice_timeout") as? Double ?? voiceTimeout
        strictModel = defaults.bool(forKey: "strict_model")
        publicSearch = defaults.bool(forKey: "public_search")
        taxURL = defaults.string(forKey: "tax_portal_url") ?? taxURL
    }

    var local: LocalSettings {
        LocalSettings(ollamaURL: ollamaURL, model: model, modelTimeout: modelTimeout,
                      voiceURL: voiceURL, voiceTimeout: voiceTimeout, strictModel: strictModel,
                      publicSearch: publicSearch, taxURL: taxURL)
    }
}

struct PreferencesView: View {
    @Bindable var prefs: Preferences

    var body: some View {
        Form {
            SwiftUI.Section("Ollama") {
                TextField("HTTP-адрес", text: $prefs.ollamaURL)
                TextField("Тег модели", text: $prefs.model)
                TextField("Тайм-аут, секунд", value: $prefs.modelTimeout, format: .number)
                Toggle("Показывать ошибки модели вместо резервного сценария", isOn: $prefs.strictModel)
                if (try? LocalModels.endpoint(prefs.ollamaURL, path: "/api/chat")) == nil {
                    Text("Укажите loopback URL с портом.").foregroundStyle(.red)
                }
            }
            SwiftUI.Section("Whisper") {
                TextField("HTTP-адрес", text: $prefs.voiceURL)
                TextField("Тайм-аут, секунд", value: $prefs.voiceTimeout, format: .number)
            }
            SwiftUI.Section("Внешние сервисы") {
                Toggle("Разрешить публичный поиск по Википедии", isOn: $prefs.publicSearch)
                TextField("HTTPS-адрес BiTax", text: $prefs.taxURL)
            }
        }
        .formStyle(.grouped)
        .padding()
        .frame(width: 570, height: 475)
    }
}

enum Modal: Identifiable {
    case transfer(DocumentKind, target: String?), document(String), report(Counterparty), account(Account), card(Card)

    var id: String {
        switch self {
        case .transfer(let type, _): "form-\(type.rawValue)"
        case .document(let id): "doc-\(id)"
        case .report(let item): "party-\(item.id)"
        case .account(let item): "account-\(item.id)"
        case .card(let item): "card-\(item.id)"
        }
    }
}

struct ChatEntry: Identifiable {
    let id = UUID()
    let text: String
    var user = false
    var reply: AgentReply?
}

@MainActor @Observable
final class WorkspaceModel {
    var bank = Bank()
    var section: Section? = .home
    var modal: Modal?
    var prompt = ""
    var searchText = ""
    var chat: [ChatEntry] = [ChatEntry(text: "Помогу найти платёж, проверить остаток или подготовить перевод. Можно написать или продиктовать запрос.")]
    var mode = "Локальный помощник"
    var voiceNote = ""
    var busy = false
    var recording = false
    var transcribing = false
    var micOpening = false
    var error: String?
    private var context = ""
    private var chatTask: Task<Void, Never>?
    private var microphone: AVAudioRecorder?
    private var voiceTimer: Task<Void, Never>?
    private var session = UUID()

    var org: Organization { bank.active }

    func chooseOrganization(_ id: String) {
        guard id != bank.activeID else { return }
        perform {
            try bank.select(id)
            bank.refresh()
            session = UUID()
            chatTask?.cancel()
            chatTask = nil
            busy = false
            if let microphone {
                microphone.stop()
                try? FileManager.default.removeItem(at: microphone.url)
                self.microphone = nil
            }
            voiceTimer?.cancel()
            recording = false
            transcribing = false
            micOpening = false
            voiceNote = ""
            modal = nil
            context = ""
            prompt = ""
            searchText = ""
            chat = [ChatEntry(text: "Вы работаете от имени \(org.name).")]
        }
    }

    func open(_ route: String) {
        if let page = Section(rawValue: route) { section = page }
    }

    func perform(_ action: () throws -> Void) {
        do { try action() } catch { self.error = error.localizedDescription }
    }

    func send(settings: LocalSettings) {
        let input = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty, !busy else { return }
        guard input.count <= 800 else { error = "Введите запрос до 800 символов."; return }
        let history = context
        let query = history.isEmpty ? input : "\(history) — уточнение: \(input)"
        let stamp = session
        prompt = ""
        context = ""
        busy = true
        chat.append(ChatEntry(text: input, user: true))

        chatTask = Task {
            defer { if stamp == session { busy = false } }
            let intent: Intent
            do {
                intent = try await LocalModels.understand(query, settings: settings)
                guard stamp == session, !Task.isCancelled else { return }
                mode = "Ollama · \(settings.model)"
            } catch {
                guard stamp == session, !Task.isCancelled else { return }
                if settings.strictModel {
                    chat.append(ChatEntry(text: error.localizedDescription))
                    return
                }
                intent = Agent.ruleIntent(query, org: org)
                mode = "Демо-режим"
            }
            do {
                let reply = try Agent.respond(intent, query: query, bank: &bank, permitsSearch: settings.publicSearch)
                if reply.clarify { context = String(query.suffix(800)) }
                chat.append(ChatEntry(text: reply.text, reply: reply))
            } catch { chat.append(ChatEntry(text: error.localizedDescription)) }
        }
    }

    func didConfirm(_ doc: BankDocument) {
        chat.append(ChatEntry(text: "Подтверждение принято. \(doc.id) — «\(doc.status.rawValue)»."))
    }

    func toggleRecording(settings: LocalSettings) {
        if recording {
            finishRecording(settings: settings)
            return
        }
        guard !micOpening, !transcribing else { return }
        micOpening = true
        let stamp = session
        Task {
            defer { if stamp == session { micOpening = false } }
            let allowed = await AVCaptureDevice.requestAccess(for: .audio)
            guard stamp == session else { return }
            guard allowed else {
                voiceNote = "Разрешите ChaCha доступ к микрофону в настройках macOS."
                return
            }
            var output: URL?
            do {
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("chacha-\(UUID()).m4a")
                output = url
                let recorder = try AVAudioRecorder(url: url, settings: [
                    AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16_000,
                    AVNumberOfChannelsKey: 1, AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
                ])
                guard recorder.record(forDuration: 20) else {
                    throw LocalModelError.invalidAudio
                }
                microphone = recorder
                recording = true
                voiceNote = "Запись до 20 секунд."
                voiceTimer = Task {
                    do { try await Task.sleep(for: .seconds(20)) } catch { return }
                    finishRecording(settings: settings)
                }
            } catch {
                if let output { try? FileManager.default.removeItem(at: output) }
                voiceNote = error.localizedDescription
            }
        }
    }

    private func finishRecording(settings: LocalSettings) {
        guard let microphone else { return }
        let stamp = session
        voiceTimer?.cancel()
        microphone.stop()
        let url = microphone.url
        self.microphone = nil
        recording = false
        transcribing = true
        voiceNote = "Распознаю локально…"
        Task {
            defer {
                if stamp == session { transcribing = false }
                try? FileManager.default.removeItem(at: url)
            }
            do {
                let data = try Data(contentsOf: url)
                let text = try await LocalModels.transcribe(data, settings: settings)
                guard stamp == session else { return }
                prompt = text
                voiceNote = "Проверьте текст перед отправкой."
            } catch {
                if stamp == session { voiceNote = error.localizedDescription }
            }
        }
    }
}

struct Workspace: View {
    let preferences: Preferences
    @State private var model = WorkspaceModel()

    var body: some View {
        @Bindable var current = model
        NavigationSplitView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "building.columns.fill")
                        .foregroundStyle(.white).padding(10)
                        .background(Theme.accent, in: RoundedRectangle(cornerRadius: 10))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("ChaCha").font(.title2.bold())
                        Text("Бизнес-банк").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding([.top, .horizontal], 14)
                List(selection: $current.section) {
                    ForEach(Section.allCases) { section in
                        Label(section.title, systemImage: section.symbol)
                            .tag(section)
                    }
                }
                SettingsLink { Label("Настройки", systemImage: "gearshape") }
                    .buttonStyle(.borderless)
                    .padding([.horizontal, .bottom], 14)
            }
            .navigationSplitViewColumnWidth(min: 160, ideal: 185, max: 220)
        } detail: {
            VStack(spacing: 0) {
                HStack {
                    Picker("Организация", selection: Binding(
                        get: { model.bank.activeID },
                        set: { id in model.chooseOrganization(id) }
                    )) {
                        ForEach(model.bank.organizations) { org in Text(org.name).tag(org.id) }
                    }
                    .fixedSize()
                    Spacer()
                    Label("Симулятор", systemImage: "circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 11)
                Divider()
                HSplitView {
                    BankPages(model: model, prefs: preferences)
                        .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
                    AssistantPanel(model: model, prefs: preferences)
                        .frame(minWidth: 290, idealWidth: 340, maxWidth: 430, maxHeight: .infinity)
                }
            }
            .background(Theme.page)
        }
        .sheet(item: $current.modal) { modal in
            BankSheet(model: model, item: modal)
        }
        .alert("ChaCha", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("Закрыть", role: .cancel) { model.error = nil }
        } message: { Text(model.error ?? "") }
    }
}

struct AssistantPanel: View {
    @Bindable var model: WorkspaceModel
    let prefs: Preferences

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "sparkles")
                    .foregroundStyle(.white).padding(9)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    Text("ChaCha AI").font(.headline)
                    Text(model.mode).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(14)
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(model.chat) { message in
                            VStack(alignment: .leading, spacing: 7) {
                                Text(message.text).textSelection(.enabled)
                                if let reply = message.reply {
                                    if let id = reply.documentID {
                                        Button("Открыть документ") { model.modal = .document(id) }
                                            .buttonStyle(.bordered)
                                    }
                                    if let route = reply.route, let section = Section(rawValue: route) {
                                        Button(section.title) {
                                            if let query = reply.publicQuery { model.searchText = query }
                                            model.open(route)
                                        }
                                        .buttonStyle(.bordered)
                                    }
                                }
                            }
                            .font(.callout)
                            .padding(11)
                            .background(message.user ? Theme.accent : Theme.soft, in: RoundedRectangle(cornerRadius: 11))
                            .foregroundStyle(message.user ? Color.white : Color.primary)
                            .frame(maxWidth: .infinity, alignment: message.user ? .trailing : .leading)
                            .id(message.id)
                        }
                        if model.busy { ProgressView().controlSize(.small).padding(4) }
                    }
                    .padding(13)
                }
                .onChange(of: model.chat.count) { _, _ in
                    if let id = model.chat.last?.id { withAnimation { reader.scrollTo(id, anchor: .bottom) } }
                }
            }

            Divider()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Button("Баланс") { model.prompt = "Покажи баланс" }
                    Button("Платёж") { model.prompt = "Найди последний платёж" }
                    Button("Прогноз") { model.prompt = "Хватит ли денег до конца месяца?" }
                }
                .controlSize(.small)
                TextField("Напишите или продиктуйте запрос", text: $model.prompt, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(2...4)
                    .accessibilityLabel("Запрос агенту")
                HStack {
                    Button { model.toggleRecording(settings: prefs.local) } label: {
                        Label(model.recording ? "Остановить" : "Микрофон", systemImage: model.recording ? "stop.circle" : "mic")
                    }
                    .disabled(model.micOpening || model.transcribing)
                    Spacer()
                    Button("Отправить") { model.send(settings: prefs.local) }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.busy || model.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !model.voiceNote.isEmpty { Text(model.voiceNote).font(.caption).foregroundStyle(.secondary) }
            }
            .padding(12)
        }
        .background(Theme.panel)
        .accessibilityLabel("AI-помощник")
    }
}
#else
import Foundation

@main
struct ChaChaApplication {
    static func main() {
        print("ChaCha SwiftUI requires macOS. ChaChaCore tests can run on Linux.")
    }
}
#endif
