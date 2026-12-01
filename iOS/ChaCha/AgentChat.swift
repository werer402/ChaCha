import AVFoundation
import Foundation
import Observation
import Speech
import SwiftUI

enum ChatTagStyle: String, Codable {
    case success, info, warning, neutral

    var foreground: Color {
        switch self {
        case .success: Color(red: 0.08, green: 0.50, blue: 0.24)
        case .info: Color(red: 0.05, green: 0.42, blue: 0.68)
        case .warning: Theme.accent
        case .neutral: .secondary
        }
    }

    var background: Color {
        switch self {
        case .success: Color(red: 0.08, green: 0.50, blue: 0.24).opacity(0.12)
        case .info: Color(red: 0.05, green: 0.42, blue: 0.68).opacity(0.12)
        case .warning: Theme.accent.opacity(0.12)
        case .neutral: Color(.systemGray5)
        }
    }
}

enum ChatDraftStatus: String, Codable {
    case waiting, smsSent, confirmed, cancelled
}

struct ChatPaymentDraft: Codable {
    var entry: Entry
    var backendDocumentId: Int
    var counterpartyUnp: String = ""
    var counterpartyBic: String = "BPSBBY2X"
    var status: ChatDraftStatus = .waiting
    var maskedPhone: String = "+375 (33) ***-41-52"
    var localDemoOtp: String? = nil
    var usesServer: Bool? = nil
    var errorMessage: String? = nil
}

struct ChatMessage: Identifiable, Codable {
    enum Role: String, Codable { case user, agent }

    var id = UUID()
    var role: Role
    var text: String
    var date = Date()
    var steps: [String] = []
    var draft: ChatPaymentDraft? = nil
    var templates: [RemoteTemplateDraft]? = nil
    var footnote: String? = nil
    var showOpenHome = false
}

struct ChatThread: Identifiable, Codable {
    var id = UUID()
    var clientId: Int = 2000000020
    var title: String
    var updatedAt = Date()
    var tag: String
    var tagStyle: ChatTagStyle = .neutral
    var messages: [ChatMessage] = []
}

struct SmsBannerNotification: Identifiable, Equatable {
    let id = UUID()
    let messageId: UUID
    let documentId: Int
    let counterparty: String
    let amountText: String
    let maskedPhone: String
    let code: String
}

// MARK: - Voice Recorder (Whisper Backend + On-Device Speech Fallback)

@Observable final class VoiceInputController {
    var isRecording = false
    var isTranscribing = false
    var errorText: String? = nil

    private var recorder: AVAudioRecorder?
    private var recordingURL: URL?

    @MainActor
    func toggleRecording(bank: Bank, onRecognized: @escaping (String) -> Void) async {
        if isRecording {
            await stopAndTranscribe(bank: bank, onRecognized: onRecognized)
        } else {
            await startRecording()
        }
    }

    @MainActor
    private func startRecording() async {
        errorText = nil
        let session = AVAudioSession.sharedInstance()
        let allowed: Bool
        if #available(iOS 17.0, *) {
            allowed = await AVAudioApplication.requestRecordPermission()
        } else {
            allowed = await withCheckedContinuation { cont in
                session.requestRecordPermission { cont.resume(returning: $0) }
            }
        }
        guard allowed else {
            errorText = "Разрешите доступ к микрофону в Настройках iPhone."
            return
        }

        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetoothHFP])
            try session.setActive(true)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("chacha-voice-\(UUID().uuidString).m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ]
            let rec = try AVAudioRecorder(url: url, settings: settings)
            rec.record(forDuration: 20.0)
            recorder = rec
            recordingURL = url
            isRecording = true
        } catch {
            errorText = "Не удалось запустить запись микрофона."
        }
    }

    @MainActor
    private func stopAndTranscribe(bank: Bank, onRecognized: @escaping (String) -> Void) async {
        recorder?.stop()
        recorder = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)

        guard let url = recordingURL else { return }
        defer { try? FileManager.default.removeItem(at: url) }

        isTranscribing = true
        defer { isTranscribing = false }

        // 1. Try Whisper endpoint on FastAPI backend first
        if let text = try? await bank.api.transcribeAudio(fileURL: url), !text.isEmpty {
            bank.appendLocalAudit(
                eventType: "VOICE_TRANSCRIBED",
                summary: "Whisper распознал голосовой запрос: «\(text)»",
                method: "POST",
                endpoint: "/api/agent/transcribe",
                statusCode: 200
            )
            onRecognized(text)
            return
        }

        // 2. Fallback to Apple on-device Russian Speech recognizer
        let speechAuth = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
        guard speechAuth == .authorized,
              let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ru-RU")),
              recognizer.isAvailable else {
            errorText = "Сервер Whisper не подключён и системное распознавание речи не разрешено."
            return
        }

        let request = SFSpeechURLRecognitionRequest(url: url)
        do {
            let recognized = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<String, Error>) in
                var finished = false
                recognizer.recognitionTask(with: request) { result, err in
                    if finished { return }
                    if let err {
                        finished = true
                        cont.resume(throwing: err)
                    } else if let result, result.isFinal {
                        finished = true
                        cont.resume(returning: result.bestTranscription.formattedString)
                    }
                }
            }
            let cleaned = recognized.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                bank.appendLocalAudit(
                    eventType: "VOICE_TRANSCRIBED",
                    summary: "Распознан голосовой запрос: «\(cleaned)»"
                )
                onRecognized(cleaned)
            } else {
                errorText = "Речь не распознана — попробуйте сказать чуть громче."
            }
        } catch {
            errorText = "Не удалось распознать запись. Попробуйте ещё раз."
        }
    }
}

// MARK: - Agent Chat Store (Backend + Full Local Guarded Fallback)

enum AgentRunSheet: Identifiable {
    case payment(UUID), documents(UUID)

    var id: UUID {
        switch self {
        case .payment(let id), .documents(let id): id
        }
    }
}

@Observable final class AgentChatStore {
    private let defaults: UserDefaults
    private let storageKey = "ChaCha.iOS.agentChats.v2"

    var threads: [ChatThread] = []
    var activeThreadID: UUID? = nil
    var isSending = false
    var liveSteps: [String] = []
    var presentedRun: AgentRunSheet?
    var activeSmsBanner: SmsBannerNotification? = nil
    private var lastLocalExplanation: [Int: String] = [:]
    private var pendingSlotMode: [UUID: String] = [:]

    func threads(for clientId: Int) -> [ChatThread] {
        threads.filter { $0.clientId == clientId }
    }

    var activeThread: ChatThread? {
        guard let id = activeThreadID else { return nil }
        return threads.first(where: { $0.id == id })
    }

    var activeMessages: [ChatMessage] {
        activeThread?.messages ?? []
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: storageKey),
           let saved = try? JSONDecoder().decode([ChatThread].self, from: data) {
            threads = saved
        } else {
            threads = Self.seedThreads()
            persist()
        }
    }

    func startNewChat() {
        activeThreadID = nil
        activeSmsBanner = nil
    }

    func openThread(_ id: UUID) {
        activeThreadID = id
        activeSmsBanner = nil
    }

    func deleteThread(_ id: UUID) {
        threads.removeAll(where: { $0.id == id })
        if activeThreadID == id {
            activeThreadID = nil
        }
        persist()
    }

    @MainActor
    func send(_ rawText: String, bank: Bank) async {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending else { return }

        let cid = bank.selectedClientId
        let tIdx = ensureActiveThread(for: text, clientId: cid)
        let sessionUUID = threads[tIdx].id
        threads[tIdx].messages.append(ChatMessage(role: .user, text: text))
        threads[tIdx].updatedAt = .now
        persist()

        isSending = true
        liveSteps = []
        defer { isSending = false; liveSteps = [] }

        // Try live FastAPI backend first
        do {
            let remote = try await bank.api.sendChat(
                sessionId: sessionUUID.uuidString,
                clientId: cid,
                message: text,
                preferredAccount: bank.activeAccount?.id
            ) { [weak self] label in
                guard let self, self.activeThreadID == sessionUUID else { return }
                self.liveSteps.append(label)
            }
            bank.isBackendConnected = true
            let draftModel: ChatPaymentDraft? = remote.draft.map { d in
                let entry = Entry(
                    backendDocumentId: d.documentId,
                    status: .pending,
                    title: "Платёжное поручение №\(d.documentId)",
                    party: d.counterpartyName,
                    purpose: d.purpose,
                    account: d.customerAccount,
                    destination: d.counterpartyAccount,
                    amount: cents(d.amount) ?? 0,
                    currency: d.currency,
                    details: ["УНП": d.counterpartyUnp, "БИК банка": d.counterpartyBic, "Банк получателя": d.counterpartyBank]
                )
                return ChatPaymentDraft(
                    entry: entry,
                    backendDocumentId: d.documentId,
                    counterpartyUnp: d.counterpartyUnp,
                    counterpartyBic: d.counterpartyBic,
                    status: d.status == "sms_sent" ? .smsSent : .waiting,
                    usesServer: true
                )
            }
            let style = ChatTagStyle(rawValue: remote.tagStyle) ?? .neutral
            if let curIdx = threads.firstIndex(where: { $0.id == sessionUUID }) {
                let message = ChatMessage(
                    role: .agent,
                    text: cleanMarkdown(remote.reply),
                    steps: remote.steps,
                    draft: draftModel,
                    templates: remote.templateDrafts,
                    footnote: remote.footnote
                )
                if let draftModel, let previous = threads[curIdx].messages.firstIndex(where: { $0.draft?.backendDocumentId == draftModel.backendDocumentId }) {
                    if draftModel.status == .waiting {
                        threads[curIdx].messages[previous].draft = draftModel
                    }
                    if activeThreadID == sessionUUID {
                        presentedRun = .payment(threads[curIdx].messages[previous].id)
                    }
                } else {
                    threads[curIdx].messages.append(message)
                    if activeThreadID == sessionUUID {
                        if draftModel != nil { presentedRun = .payment(message.id) }
                        if !(message.templates ?? []).isEmpty { presentedRun = .documents(message.id) }
                    }
                }
                threads[curIdx].tag = remote.tag
                threads[curIdx].tagStyle = style
                threads[curIdx].updatedAt = .now
                promoteThread(at: curIdx)
            }
            await bank.refreshActiveClientFromBackend()
            persist()
            return
        } catch {
            // Seamless fallback when laptop server is offline
            bank.isBackendConnected = false
        }

        let lower = text.lowercased()
        if lower.range(of: "(перевед|перевес|оплат|заплат|подготовь.*плат|сделай.*плат|повтори.*плат|заполн|подстав.*шаблон)", options: .regularExpression) != nil,
           !lower.contains("налог"),
           let curIdx = threads.firstIndex(where: { $0.id == sessionUUID }) {
            threads[curIdx].messages.append(ChatMessage(role: .agent, text: "Сервер сценариев недоступен. Проверьте адрес сервера и состояние платежа или документов перед повтором."))
            persist()
            return
        }

        // Priority 2: Direct iPhone -> xerosharc.site/v1 (claude-sonnet-4-6) ReAct Agent when API key is configured!
        if !lower.contains("налог"), bank.api.hasDirectLlmKey,
           let directTuple = await directClaudeReactTurn(text: text, sessionId: sessionUUID, bank: bank),
           let curIdx = threads.firstIndex(where: { $0.id == sessionUUID }) {
            let (replyMsg, tag, style) = directTuple
            threads[curIdx].messages.append(replyMsg)
            threads[curIdx].tag = tag
            threads[curIdx].tagStyle = style
            threads[curIdx].updatedAt = .now
            promoteThread(at: curIdx)
            persist()
            return
        }

        if let curIdx = threads.firstIndex(where: { $0.id == sessionUUID }) {
            let (reply, tag, style) = localGuardedReply(to: text, sessionId: sessionUUID, bank: bank)
            threads[curIdx].messages.append(reply)
            if let tag { threads[curIdx].tag = tag }
            if let style { threads[curIdx].tagStyle = style }
            threads[curIdx].updatedAt = .now
            promoteThread(at: curIdx)
            persist()
        }
    }

    @MainActor
    func requestSmsForDraft(messageID: UUID, bank: Bank) async {
        guard let tIdx = threads.firstIndex(where: { $0.id == activeThreadID }),
              let mIdx = threads[tIdx].messages.firstIndex(where: { $0.id == messageID }),
              var draft = threads[tIdx].messages[mIdx].draft else { return }

        let sessionStr = threads[tIdx].id.uuidString
        let cid = threads[tIdx].clientId

        if bank.faults.global500 || bank.faults.sign500 {
            draft.errorMessage = "Шлюз SMS / АБС временно вернул ошибку 500 (включена симуляция сбоя)."
            threads[tIdx].messages[mIdx].draft = draft
            bank.appendLocalAudit(eventType: "API_ERROR", summary: "POST /request-sms → 500", method: "POST", endpoint: "/api/v1/clients/\(cid)/documents/\(draft.backendDocumentId)/request-sms", statusCode: 500, sessionId: sessionStr)
            persist()
            return
        }

        if draft.usesServer == true {
            do {
                let remoteSms = try await bank.api.requestSms(sessionId: sessionStr, clientId: cid, documentId: draft.backendDocumentId)
                draft.status = .smsSent
                draft.maskedPhone = remoteSms.maskedPhone
                draft.localDemoOtp = remoteSms.demoSmsCode
                draft.errorMessage = nil
                if let demoCode = remoteSms.demoSmsCode {
                    activeSmsBanner = SmsBannerNotification(
                        messageId: messageID, documentId: draft.backendDocumentId,
                        counterparty: draft.entry.party, amountText: money(draft.entry.amount ?? 0, draft.entry.currency ?? "BYN"),
                        maskedPhone: remoteSms.maskedPhone, code: demoCode
                    )
                }
            } catch {
                draft.errorMessage = error.localizedDescription
            }
            threads[tIdx].messages[mIdx].draft = draft
            persist()
            return
        }

        // Local OTP generation when offline
        let code = String(Int.random(in: 100000...999999))
        let masked = maskPhone(bank.activeClient.chiefPhone)
        draft.status = .smsSent
        draft.maskedPhone = masked
        draft.localDemoOtp = code
        draft.errorMessage = nil
        threads[tIdx].messages[mIdx].draft = draft
        bank.appendLocalAudit(
            eventType: "SMS_SENT",
            summary: "Отправлен одноразовый SMS-код на \(masked) для ЭПД #\(draft.backendDocumentId)",
            method: "POST",
            endpoint: "/api/v1/clients/\(cid)/documents/\(draft.backendDocumentId)/request-sms",
            statusCode: 200,
            sessionId: sessionStr
        )
        activeSmsBanner = SmsBannerNotification(
            messageId: messageID,
            documentId: draft.backendDocumentId,
            counterparty: draft.entry.party,
            amountText: money(draft.entry.amount ?? 0, draft.entry.currency ?? "BYN"),
            maskedPhone: masked,
            code: code
        )
        persist()
    }

    @MainActor
    func confirmDraftWithSms(messageID: UUID, smsCode: String, bank: Bank) async {
        guard let tIdx = threads.firstIndex(where: { $0.id == activeThreadID }),
              let mIdx = threads[tIdx].messages.firstIndex(where: { $0.id == messageID }),
              var draft = threads[tIdx].messages[mIdx].draft else { return }

        let trimmed = smsCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionStr = threads[tIdx].id.uuidString
        let cid = threads[tIdx].clientId

        if draft.usesServer == true {
            do {
                let confirmed = try await bank.api.confirmSms(
                    sessionId: sessionStr,
                    clientId: cid,
                    documentId: draft.backendDocumentId,
                    smsCode: trimmed
                )
                draft.status = .confirmed
                draft.localDemoOtp = nil
                draft.errorMessage = nil
                threads[tIdx].messages[mIdx].draft = draft
                threads[tIdx].tag = "Принят банком"
                threads[tIdx].tagStyle = .success
                threads[tIdx].messages.append(ChatMessage(role: .user, text: "Подтверждаю платёж SMS-кодом"))
                threads[tIdx].messages.append(
                    ChatMessage(
                        role: .agent,
                        text: cleanMarkdown(confirmed.reply),
                        steps: confirmed.steps,
                        footnote: "Факт подтверждения и подписи OTP_SMS записан в аудит-лог.",
                        showOpenHome: true
                    )
                )
                activeSmsBanner = nil
                await bank.refreshActiveClientFromBackend()
                persist()
                return
            } catch {
                draft.errorMessage = error.localizedDescription
                threads[tIdx].messages[mIdx].draft = draft
                await bank.refreshActiveClientFromBackend()
                persist()
                return
            }
        }

        // Local OTP verification
        guard let expected = draft.localDemoOtp, trimmed == expected else {
            draft.errorMessage = "Неверный одноразовый SMS-код (HTTP 422). Проверьте код из уведомления."
            threads[tIdx].messages[mIdx].draft = draft
            bank.appendLocalAudit(
                eventType: "API_ERROR",
                summary: "POST /sign → 422 Неверный одноразовый SMS-код",
                method: "POST",
                endpoint: "/api/v1/clients/\(cid)/documents/\(draft.backendDocumentId)/sign",
                statusCode: 422,
                sessionId: sessionStr
            )
            persist()
            return
        }

        bank.appendLocalAudit(
            eventType: "USER_CONFIRMED",
            summary: "Пользователь подтвердил ЭПД #\(draft.backendDocumentId) одноразовым SMS-кодом",
            sessionId: sessionStr
        )

        do {
            try bank.confirm(draft.entry)
            draft.status = .confirmed
            draft.errorMessage = nil
            threads[tIdx].messages[mIdx].draft = draft
            threads[tIdx].tag = "Принят банком"
            threads[tIdx].tagStyle = .success
            activeSmsBanner = nil
            let balText = bank.activeAccount.map { money($0.balance, $0.currency) } ?? "—"
            threads[tIdx].messages.append(ChatMessage(role: .user, text: "Подтверждаю платёж SMS-кодом"))
            threads[tIdx].messages.append(
                ChatMessage(
                    role: .agent,
                    text: "Документ #\(draft.backendDocumentId) (\(draft.entry.party), \(money(draft.entry.amount ?? 0, draft.entry.currency ?? "BYN"))) подписан SMS-кодом и переведён в статус «Принят банком».\n\n• Актуальный остаток на счёте: \(balText)\n• СДБО: «Принят банком» означает приём АБС и формирование MX pain.001 для BISS (зачисление получателю происходит после межбанковского расчёта).",
                    steps: ["USER_CONFIRMED", "POST /documents/\(draft.backendDocumentId)/sign (OTP_SMS)", "GET /balance"],
                    footnote: "Факт подтверждения зафиксирован в структурированном аудит-логе.",
                    showOpenHome: true
                )
            )
        } catch {
            draft.errorMessage = error.localizedDescription
            threads[tIdx].messages[mIdx].draft = draft
        }
        threads[tIdx].updatedAt = .now
        persist()
    }

    @MainActor
    func cancelDraft(messageID: UUID, bank: Bank) async {
        guard let tIdx = threads.firstIndex(where: { $0.id == activeThreadID }),
              let mIdx = threads[tIdx].messages.firstIndex(where: { $0.id == messageID }),
              var draft = threads[tIdx].messages[mIdx].draft,
              [.waiting, .smsSent].contains(draft.status) else { return }

        let sessionStr = threads[tIdx].id.uuidString
        let cid = threads[tIdx].clientId
        if draft.usesServer == true {
            do {
                try await bank.api.cancelDraft(sessionId: sessionStr, clientId: cid, documentId: draft.backendDocumentId)
            } catch {
                draft.errorMessage = error.localizedDescription
                threads[tIdx].messages[mIdx].draft = draft
                persist()
                return
            }
        } else {
            bank.appendLocalAudit(
                eventType: "USER_CANCELLED",
                summary: "Отменена отправка черновика #\(draft.backendDocumentId) (\(draft.entry.party))",
                sessionId: sessionStr
            )
        }

        draft.status = .cancelled
        draft.errorMessage = nil
        threads[tIdx].messages[mIdx].draft = draft
        threads[tIdx].tag = "Отменено"
        threads[tIdx].tagStyle = .neutral
        activeSmsBanner = nil
        threads[tIdx].messages.append(ChatMessage(role: .user, text: "Нет, отмена"))
        threads[tIdx].messages.append(
            ChatMessage(
                role: .agent,
                text: "Остановился. Отправка документа #\(draft.backendDocumentId) отменена, подписание не вызывалось, средства на счёте не затронуты.",
                steps: ["USER_CANCELLED"],
                footnote: "Факт отмены записан в аудит-лог."
            )
        )
        threads[tIdx].updatedAt = .now
        persist()
    }

    // MARK: - Local Guarded Engine (100% parity when laptop server is offline)

    private func localGuardedReply(to query: String, sessionId: UUID, bank: Bank) -> (ChatMessage, String?, ChatTagStyle?) {
        let lower = query.lowercased()
        if lower.contains("налог") {
            return (ChatMessage(role: .agent, text: "Для расчёта налогов нужны налоговый режим, период, доходы и расходы, а также уплаченные авансы. В симуляторе этих данных нет."), "Налоги", .info)
        }
        let cid = bank.selectedClientId
        let sessStr = sessionId.uuidString

        bank.appendLocalAudit(
            eventType: "INTENT_RECEIVED",
            summary: "Запрос пользователя: «\(query.prefix(80))»",
            sessionId: sessStr
        )

        if lower.contains("почему") || lower.contains("объясн") || lower.contains("откуда") {
            let text = lastLocalExplanation[cid] ?? """
            Почему я так ответил:
            1. Вызовы API: GET /clients/\(cid), GET /balance, GET /documents.
            2. Подтверждённые факты: у клиента «\(bank.activeClient.shortTitle)» счетов: \(bank.accounts.count), операций в базе: \(bank.entries.count).
            3. Допущения: за пределами истории СДБО нет неучтённых внеплановых списаний.
            """
            bank.appendLocalAudit(eventType: "EXPLANATION_PROVIDED", summary: "Воспроизведён ExecutionTrace предыдущего вывода", sessionId: sessStr)
            return (ChatMessage(role: .agent, text: text, steps: ["Воспроизведение ExecutionTrace"], footnote: "Факты из API строго отделены от допущений."), "Объяснение", .info)
        }

        if query.range(of: #"(?:^|\s)-\d+"#, options: .regularExpression) != nil {
            lastLocalExplanation[cid] = """
            Почему я отклонил запрос:
            1. Вызовы API: не выполнялись — сработал входной валидатор параметров.
            2. Пробел / ошибка: передана отрицательная сумма платежа.
            3. Логика: платёжное поручение PAYDOCBY допускает только сумму строго больше 0,00 BYN.
            """
            bank.appendLocalAudit(eventType: "VALIDATION_REJECTED", summary: "Отклонена отрицательная сумма в запросе", sessionId: sessStr)
            return (ChatMessage(
                role: .agent,
                text: "Не могу подготовить платёж: сумма должна быть строго больше нуля.\n\nУкажите положительную сумму в BYN и получателя.",
                steps: ["Валидация параметров → отказ"],
                footnote: "Некорректные финансовые параметры блокируются до создания документа."
            ), "Ошибка суммы", .warning)
        }

        if bank.faults.global500 {
            return makeLocal500(cid: cid, endpoint: "/api/v1/clients/\(cid)", label: "данных клиента", sessionStr: sessStr, bank: bank)
        }

        // Check slot continuation
        if let slot = pendingSlotMode[sessionId],
           !lower.contains("хватит"), !lower.contains("прогноз"), !lower.contains("баланс") {
            pendingSlotMode.removeValue(forKey: sessionId)
            if slot == "search" {
                return localSearch(query: query, cid: cid, sessionStr: sessStr, sessionId: sessionId, bank: bank)
            }
            if slot == "repeat" {
                return localRepeat(query: query, cid: cid, sessionStr: sessStr, sessionId: sessionId, bank: bank)
            }
            if slot == "pay" {
                return localCreatePayment(query: query, cid: cid, sessionStr: sessStr, sessionId: sessionId, bank: bank)
            }
        }

        if lower.contains("повтор") {
            return localRepeat(query: query, cid: cid, sessionStr: sessStr, sessionId: sessionId, bank: bank)
        }

        if lower.contains("хватит") || lower.contains("прогноз") || lower.contains("разрыв") || lower.contains("конца месяца") {
            return localForecast(cid: cid, sessionStr: sessStr, bank: bank)
        }

        if lower.contains("баланс") || lower.contains("остат") || lower.contains("сколько денег") {
            if bank.faults.balance500 {
                return makeLocal500(cid: cid, endpoint: "/api/v1/accounts/balance", label: "остатков по счетам", sessionStr: sessStr, bank: bank)
            }
            guard !bank.accounts.isEmpty else {
                lastLocalExplanation[cid] = "Факт (GET /clients/\(cid)): массив счетов пуст (accounts=[]). Пробел данных: без открытого счёта баланс рассчитать нельзя."
                return (ChatMessage(role: .agent, text: "У клиента \(bank.activeClient.shortTitle) нет открытых расчётных счетов в АБС банка.", steps: ["GET /clients/\(cid) → 0 счетов"]), "Нет счетов", .warning)
            }
            let total = bank.accounts.map(\.balance).reduce(0, +)
            let rows = bank.accounts.map { "• \($0.id) — \(money($0.balance, $0.currency))" }.joined(separator: "\n")
            bank.appendLocalAudit(eventType: "API_CALL", summary: "GET /balance ×\(bank.accounts.count) → 200", method: "GET", endpoint: "/api/v1/accounts/balance", statusCode: 200, sessionId: sessStr)
            lastLocalExplanation[cid] = "1. Вызовы API: GET /clients/\(cid), GET /balance ×\(bank.accounts.count).\n2. Факты: суммарный остаток \(money(total, "BYN")).\n3. Допущения: нет."
            return (ChatMessage(role: .agent, text: "Актуальные остатки \(bank.activeClient.shortTitle):\n\(rows)\n\nИтого: \(money(total, "BYN"))", steps: ["GET /clients/\(cid)", "GET /balance ×\(bank.accounts.count)"]), "Баланс · \(money(total, "BYN"))", .info)
        }

        if lower.contains("перевед") || lower.contains("оплат") || lower.contains("заплат") || lower.contains("отправ") {
            return localCreatePayment(query: query, cid: cid, sessionStr: sessStr, sessionId: sessionId, bank: bank)
        }

        if lower.contains("найд") || lower.contains("последн") || lower.contains("плат") || lower.contains("истори") || lower.contains("операц") || lower.contains("2025") {
            return localSearch(query: query, cid: cid, sessionStr: sessStr, sessionId: sessionId, bank: bank)
        }

        if lower.contains("реквизит") || lower.contains("контрагент") || lower.contains("унп") {
            if bank.faults.counterparties500 {
                return makeLocal500(cid: cid, endpoint: "/api/v1/clients/\(cid)/counterparties", label: "справочника контрагентов", sessionStr: sessStr, bank: bank)
            }
            if bank.counterparties.isEmpty {
                return (ChatMessage(role: .agent, text: "В справочнике контрагентов \(bank.activeClient.shortTitle) пока нет записей.", steps: ["GET /counterparties → 0"]), "Контрагенты · 0", .neutral)
            }
            let lines = bank.counterparties.map { "• \($0.name) (УНП \($0.unp)) — \($0.account)" }.joined(separator: "\n")
            return (ChatMessage(role: .agent, text: "Контрагенты клиента (\(bank.counterparties.count)):\n\(lines)", steps: ["GET /counterparties → \(bank.counterparties.count)"]), "Контрагенты", .info)
        }

        return (ChatMessage(
            role: .agent,
            text: "Работаю с клиентом \(bank.activeClient.shortTitle) (счетов: \(bank.accounts.count)).\n\nМогу найти последний платёж по контрагенту, подготовить черновик с подтверждением по SMS или рассчитать прогноз баланса до конца месяца.",
            steps: ["GET /clients/\(cid)"]
        ), "Диалог", .neutral)
    }

    private func makeLocal500(cid: Int, endpoint: String, label: String, sessionStr: String, bank: Bank) -> (ChatMessage, String?, ChatTagStyle?) {
        bank.appendLocalAudit(eventType: "API_ERROR", summary: "GET \(endpoint) → 500 Internal Server Error", method: "GET", endpoint: endpoint, statusCode: 500, sessionId: sessionStr)
        lastLocalExplanation[cid] = """
        Почему я остановил выполнение:
        1. Вызов API: GET \(endpoint) вернул HTTP 500 (Internal Server Error).
        2. Пробел данных: сервис \(label) временно недоступен, достоверные данные не получены.
        3. Логика: агент не имеет права додумывать банковские данные при сбое шлюза АБС.
        """
        return (ChatMessage(
            role: .agent,
            text: "Не удалось получить данные \(label): банковский сервис временно вернул ошибку 500.\n\nЧто можно сделать:\n• Повторить запрос через минуту;\n• Отключить тумблер симуляции ошибки 500 в «Пульте жюри»;\n• Проверить ранее загруженные записи во вкладке «Документы».",
            steps: ["GET \(endpoint) → 500"],
            footnote: "При сбое API агент явно сообщает о причине и не выдаёт предположения за факты."
        ), "Ошибка API 500", .warning)
    }

    private func localSearch(query: String, cid: Int, sessionStr sessStr: String, sessionId: UUID, bank: Bank) -> (ChatMessage, String?, ChatTagStyle?) {
        if bank.faults.documents500 {
            return makeLocal500(cid: cid, endpoint: "/api/v1/clients/\(cid)/documents", label: "истории операций", sessionStr: sessStr, bank: bank)
        }
        bank.appendLocalAudit(eventType: "API_CALL", summary: "GET /api/v1/clients/\(cid)/documents → 200 (\(bank.entries.count) док.)", method: "GET", endpoint: "/api/v1/clients/\(cid)/documents", statusCode: 200, sessionId: sessStr)

        if query.contains("2025") || bank.entries.isEmpty {
            lastLocalExplanation[cid] = "1. Вызов API: GET /clients/\(cid)/documents вернул 0 подходящих записей.\n2. Пробел: операции за указанный фильтр отсутствуют.\n3. Логика: предложено изменить период или выбрать другого контрагента."
            return (ChatMessage(
                role: .agent,
                text: "Операции по заданному условию не найдены (0 документов в ответе API).\n\nПопробуйте изменить период поиска (основная история — ноябрь 2026) или уточнить контрагента.",
                steps: ["GET /documents → 0 записей"],
                footnote: "Источник: GET /api/v1/clients/\(cid)/documents."
            ), "Пустой поиск", .neutral)
        }

        let matched = matchEntries(query: query, entries: bank.entries)
        let uniqueParties = Array(Set(bank.entries.map(\.party).filter { !$0.isEmpty })).sorted()

        if matched.isEmpty {
            let hasSpecificWord = extractEntityTokens(query).isEmpty == false
            if hasSpecificWord {
                lastLocalExplanation[cid] = "1. Вызов API: GET /documents (\(bank.entries.count) записей).\n2. Факт: совпадений по запросу нет; известные получатели: \(uniqueParties.joined(separator: ", "))."
                return (ChatMessage(
                    role: .agent,
                    text: "Операции по указанному контрагенту не найдены.\n\nДоступные получатели в вашей истории: \(uniqueParties.joined(separator: ", ")).",
                    steps: ["GET /documents → 0 совпадений"]
                ), "Не найдено", .neutral)
            }
            pendingSlotMode[sessionId] = "search"
            lastLocalExplanation[cid] = "1. Вызов API: GET /documents (\(bank.entries.count) операций по \(uniqueParties.count) контрагентам).\n2. Логика: контрагент в запросе не назван, поэтому агент запросил уточнение вместо угадывания."
            return (ChatMessage(
                role: .agent,
                text: "Уточните контрагента, чтобы я нашёл нужный платёж.\n\nВ истории есть операции с: \(uniqueParties.joined(separator: ", ")).",
                steps: ["GET /documents", "Уточнение контрагента"]
            ), "Уточнение", .warning)
        }

        let top = matched[0]
        let dateStr = top.date.formatted(.dateTime.day().month().year().locale(Locale(identifier: "ru_RU")))
        let amtStr = money(top.amount ?? 0, top.currency ?? "BYN")
        lastLocalExplanation[cid] = """
        Почему выбран этот документ:
        1. Вызов API: GET /api/v1/clients/\(cid)/documents (\(matched.count) совпадений по контрагенту \(top.party)).
        2. Факты: самый свежий платёж — от \(dateStr) на сумму \(amtStr), назначение «\(top.purpose)», статус «\(top.status.caption)».
        3. Допущения: нет — все реквизиты прочитаны напрямую из ответа API.
        """
        return (ChatMessage(
            role: .agent,
            text: "Последний платёж контрагенту \(top.party):\n• Дата: \(dateStr)\n• Сумма: \(amtStr)\n• Назначение: \(top.purpose)\n• Счёт списания: \(top.account ?? "—")\n• Статус: \(top.status.caption)",
            steps: ["GET /counterparties", "GET /documents → \(top.party)"],
            footnote: "Источник: GET /api/v1/clients/\(cid)/documents. Напишите «Повтори платёж \(top.party)», чтобы подготовить черновик."
        ), "Поиск · \(top.party)", .info)
    }

    private func localRepeat(query: String, cid: Int, sessionStr sessStr: String, sessionId: UUID, bank: Bank) -> (ChatMessage, String?, ChatTagStyle?) {
        if bank.faults.documents500 {
            return makeLocal500(cid: cid, endpoint: "/api/v1/clients/\(cid)/documents", label: "истории операций", sessionStr: sessStr, bank: bank)
        }
        if bank.faults.balance500 {
            return makeLocal500(cid: cid, endpoint: "/api/v1/accounts/balance", label: "остатка счёта", sessionStr: sessStr, bank: bank)
        }
        guard !bank.entries.isEmpty else {
            return (ChatMessage(role: .agent, text: "В истории счёта нет платежей для повтора. Укажите получателя и сумму, чтобы подготовить новый платёж.", steps: ["GET /documents → 0"]), "Нет истории", .neutral)
        }

        let matched = matchEntries(query: query, entries: bank.entries)
        let uniqueParties = Array(Set(bank.entries.map(\.party).filter { !$0.isEmpty })).sorted()
        if matched.isEmpty {
            if !extractEntityTokens(query).isEmpty {
                return (ChatMessage(role: .agent, text: "Не нашёл платежей указанному контрагенту. В вашей истории есть: \(uniqueParties.joined(separator: ", ")).", steps: ["GET /documents → 0 совпадений"]), "Не найдено", .neutral)
            }
            if uniqueParties.count > 1 {
                pendingSlotMode[sessionId] = "repeat"
                lastLocalExplanation[cid] = "В истории \(uniqueParties.count) разных получателей — агент запросил уточнение, чей именно платёж повторить, чтобы исключить ошибку перевода."
                return (ChatMessage(role: .agent, text: "Уточните, чей платёж повторить: \(uniqueParties.joined(separator: ", "))?", steps: ["GET /documents", "Уточнение получателя"]), "Уточнение", .warning)
            }
        }

        let src = matched.first ?? bank.entries[0]
        return buildLocalDraftResponse(
            party: src.party,
            unp: src.details["УНП"] ?? "",
            bic: src.details["БИК банка"] ?? "BPSBBY2X",
            bankName: src.details["Банк получателя"] ?? "ОАО 'СБЕР БАНК' Г.МИНСК",
            destination: src.destination ?? "",
            sourceAccount: bank.activeAccount?.id ?? src.account ?? "",
            amountCents: src.amount ?? 0,
            purpose: src.purpose,
            cid: cid,
            sessionStr: sessStr,
            bank: bank
        )
    }

    private func localCreatePayment(query: String, cid: Int, sessionStr: String, sessionId: UUID, bank: Bank) -> (ChatMessage, String?, ChatTagStyle?) {
        guard let activeAcc = bank.activeAccount else {
            lastLocalExplanation[cid] = "Факт (GET /clients/\(cid)): у клиента нет открытых расчётных счетов (accounts=[])."
            return (ChatMessage(role: .agent, text: "У клиента \(bank.activeClient.shortTitle) нет открытых расчётных счетов — подготовить платёж невозможно.", steps: ["GET /clients/\(cid) → 0 счетов"]), "Нет счёта", .warning)
        }

        let matchedCp = bank.counterparties.first { cp in
            cp.name.split(separator: " ").contains { tok in
                tok.count >= 3 && !["ооо", "оао", "руп"].contains(tok.lowercased()) && query.localizedCaseInsensitiveContains(String(tok.prefix(4)))
            } || query.contains(cp.unp)
        }

        let amountCents: Int? = {
            let stripped = query.replacingOccurrences(of: #"№\s*\d+"#, with: "", options: .regularExpression)
            guard let r = stripped.range(of: #"(?<!\d)\d{1,7}(?:[.,]\d{1,2})?(?!\d)"#, options: .regularExpression) else { return nil }
            return cents(String(stripped[r]))
        }()

        if matchedCp == nil || amountCents == nil || (amountCents ?? 0) <= 0 {
            pendingSlotMode[sessionId] = "pay"
            let cpNames = Array(Set(bank.counterparties.map(\.name))).sorted().joined(separator: ", ")
            lastLocalExplanation[cid] = """
            Почему я задал уточняющий вопрос:
            1. Вызовы API: GET /clients/\(cid), GET /counterparties (\(bank.counterparties.count)).
            2. Пробел: в запросе не указаны все обязательные реквизиты (получатель и/или положительная сумма).
            3. Логика: по банковскому регламенту агент никогда не додумывает сумму или получателя перевода.
            """
            return (ChatMessage(
                role: .agent,
                text: "Укажите получателя и сумму в BYN — без этого я не смогу подготовить черновик платежа и не буду угадывать реквизиты.\n\nДоступные контрагенты: \(cpNames.isEmpty ? "справочник пуст" : cpNames).",
                steps: ["GET /clients/\(cid)", "GET /counterparties", "Уточнение параметров"],
                footnote: "Агент не инициирует операции на основе предположений."
            ), "Уточнение", .warning)
        }

        let cp = matchedCp!
        return buildLocalDraftResponse(
            party: cp.name,
            unp: cp.unp,
            bic: cp.bic,
            bankName: cp.bank,
            destination: cp.account,
            sourceAccount: activeAcc.id,
            amountCents: amountCents!,
            purpose: "Оплата по договору контрагенту \(cp.name)",
            cid: cid,
            sessionStr: sessionStr,
            bank: bank
        )
    }

    private func buildLocalDraftResponse(
        party: String,
        unp: String,
        bic: String,
        bankName: String,
        destination: String,
        sourceAccount: String,
        amountCents: Int,
        purpose: String,
        cid: Int,
        sessionStr: String,
        bank: Bank
    ) -> (ChatMessage, String?, ChatTagStyle?) {
        let docId = Int.random(in: 20096001...20096999)
        let entry = Entry(
            backendDocumentId: docId,
            status: .pending,
            title: "Платёжное поручение №\(docId)",
            party: party,
            purpose: purpose,
            account: sourceAccount,
            destination: destination,
            amount: amountCents,
            currency: "BYN",
            details: ["УНП": unp, "БИК банка": bic, "Банк получателя": bankName]
        )
        bank.saveDraft(entry)
        let avail = bank.accounts.first(where: { $0.id == sourceAccount })?.balance ?? 0
        let warn = avail < amountCents
            ? "\n\n⚠️ Внимание: на счёте доступно только \(money(avail, "BYN")) (меньше суммы платежа \(money(amountCents, "BYN"))). При подписании АБС отклонит операцию."
            : ""

        lastLocalExplanation[cid] = """
        Почему сформирован такой черновик:
        1. Вызовы API: GET /balance → POST /documents (#\(docId)) → PATCH /documents/\(docId) (статус 17010 «Готов к подписанию»).
        2. Факты: получатель \(party) (УНП \(unp), счёт \(destination)), сумма \(money(amountCents, "BYN")), остаток на счёте \(money(avail, "BYN")).
        3. Допущения: назначение и сумма актуальны на текущую дату — проверьте их перед вводом SMS-кода.
        """

        let draft = ChatPaymentDraft(
            entry: entry,
            backendDocumentId: docId,
            counterpartyUnp: unp,
            counterpartyBic: bic,
            status: .waiting
        )
        return (ChatMessage(
            role: .agent,
            text: "Черновик платежа #\(docId) подготовлен. Проверьте реквизиты и подтвердите отправку по SMS:\(warn)",
            steps: ["GET /balance", "POST /documents → #\(docId)", "PATCH /documents/\(docId)"],
            draft: draft,
            footnote: "Без вашего явного подтверждения и SMS-кода операция в банк не отправляется."
        ), "Черновик · \(money(amountCents, "BYN"))", .warning)
    }

    private func localForecast(cid: Int, sessionStr sessStr: String, bank: Bank) -> (ChatMessage, String?, ChatTagStyle?) {
        if bank.faults.balance500 {
            return makeLocal500(cid: cid, endpoint: "/api/v1/accounts/balance", label: "остатков по счетам", sessionStr: sessStr, bank: bank)
        }
        if bank.faults.documents500 {
            return makeLocal500(cid: cid, endpoint: "/api/v1/clients/\(cid)/documents", label: "истории списаний", sessionStr: sessStr, bank: bank)
        }
        guard !bank.accounts.isEmpty else {
            lastLocalExplanation[cid] = "Факт (GET /clients/\(cid)): открытых счетов нет (accounts=[]). Прогноз невозможен."
            return (ChatMessage(role: .agent, text: "У клиента \(bank.activeClient.shortTitle) нет открытых расчётных счетов — рассчитать прогноз невозможно.", steps: ["GET /clients/\(cid) → 0 счетов"]), "Нет счетов", .warning)
        }

        let totalBalance = bank.accounts.map(\.balance).reduce(0, +)
        let executedOut = bank.entries.filter { [.executed, .signed].contains($0.status) && !$0.incoming }.compactMap(\.amount).reduce(0, +)
        let pendingOut = bank.entries.filter { $0.status == .pending && !$0.incoming }.compactMap(\.amount).reduce(0, +)

        bank.appendLocalAudit(eventType: "API_CALL", summary: "GET /balance + GET /documents → расчёт финансового прогноза", method: "GET", endpoint: "/api/v1/clients/\(cid)/documents", statusCode: 200, sessionId: sessStr)

        if executedOut == 0 && pendingOut == 0 {
            lastLocalExplanation[cid] = """
            Почему точный прогноз расходов не построен:
            1. Вызовы API: GET /balance (\(money(totalBalance, "BYN"))), GET /documents (0 операций).
            2. Факт: на счёте доступно \(money(totalBalance, "BYN")).
            3. Пробел данных: история операций в СДБО пуста — регулярные платежи оценить нельзя.
            """
            return (ChatMessage(
                role: .agent,
                text: "На счёте доступно \(money(totalBalance, "BYN")), но история операций в банке пуста (0 документов).\n\n• Факт (API): баланс \(money(totalBalance, "BYN"))\n• Пробел данных: нет истории регулярных списаний, поэтому оценить будущие расходы без ваших вводных нельзя.",
                steps: ["GET /balance", "GET /documents → 0 записей"],
                footnote: "Агент явно обозначает пробел данных и не выдумывает расходы."
            ), "Прогноз · нет истории", .warning)
        }

        let expectedOut = executedOut + pendingOut
        let left = totalBalance - expectedOut
        let enough = left >= 0
        lastLocalExplanation[cid] = """
        Почему сделан такой финансовый вывод:
        1. Вызовы API: GET /balance ×\(bank.accounts.count), GET /documents (\(bank.entries.count) док.).
        2. Подтверждённые факты: суммарный баланс = \(money(totalBalance, "BYN")); регулярные списания по истории = \(money(executedOut, "BYN")); документы на подпись = \(money(pendingOut, "BYN")).
        3. Принятые допущения: регулярные платежи повторят прошлый месяц, а внеплановых налогов/закупок вне СДБО не возникнет.
        """
        let headline = enough
            ? "Да, на известные списания до конца месяца средств хватит (прогноз остатка: \(money(left, "BYN")))."
            : "Внимание: вероятен кассовый разрыв — не хватает \(money(abs(left), "BYN"))."

        return (ChatMessage(
            role: .agent,
            text: "\(headline)\n\n• Доступный баланс: \(money(totalBalance, "BYN"))\n• Регулярные списания (по истории): − \(money(executedOut, "BYN"))\n• На подпись: − \(money(pendingOut, "BYN"))\n• Прогноз остатка: \(money(left, "BYN"))",
            steps: ["GET /balance ×\(bank.accounts.count)", "GET /documents (\(bank.entries.count))", "Расчёт прогноза"],
            footnote: "Факты получены из API банка. Допущение: внеплановых списаний до конца месяца не появится."
        ), enough ? "Прогноз · хватает" : "Прогноз · разрыв", enough ? .info : .warning)
    }

    private func matchEntries(query: String, entries: [Entry]) -> [Entry] {
        let tokens = extractEntityTokens(query)
        guard !tokens.isEmpty else { return [] }
        return entries.filter { entry in
            tokens.contains { tok in
                let prefix = String(tok.prefix(max(3, tok.count - 2)))
                return entry.party.localizedCaseInsensitiveContains(prefix) || (entry.details["УНП"] ?? "").contains(tok)
            }
        }.sorted { $0.date > $1.date }
    }

    private func extractEntityTokens(_ text: String) -> [String] {
        let stop: Set<String> = [
            "найди", "найти", "покажи", "мой", "последний", "платеж", "платёж", "платежи",
            "повтори", "повторить", "поставщику", "контрагенту", "операции", "историю",
            "документы", "ооо", "оао", "руп", "уп", "ип", "за", "ноябрь", "декабрь", "месяц", "год"
        ]
        return text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 3 && !stop.contains($0) && Int($0) == nil }
    }

    private func maskPhone(_ phone: String) -> String {
        let d = phone.filter(\.isNumber)
        guard d.count >= 12 else { return "+375 (**) ***-**-**" }
        return "+\(d.prefix(3)) (\(d.dropFirst(3).prefix(2))) ***-\(d.suffix(4).prefix(2))-\(d.suffix(2))"
    }

    private func cleanMarkdown(_ raw: String) -> String {
        raw.replacingOccurrences(of: "**", with: "")
           .replacingOccurrences(of: "`", with: "")
    }

    private func ensureActiveThread(for firstPrompt: String, clientId: Int) -> Int {
        if let id = activeThreadID, let idx = threads.firstIndex(where: { $0.id == id && $0.clientId == clientId }) {
            return idx
        }
        let shortTitle = firstPrompt.count > 34 ? String(firstPrompt.prefix(34)) + "…" : firstPrompt
        let thread = ChatThread(clientId: clientId, title: shortTitle, updatedAt: .now, tag: "Диалог", tagStyle: .neutral)
        threads.insert(thread, at: 0)
        activeThreadID = thread.id
        return 0
    }

    private func promoteThread(at index: Int) {
        guard index > 0 && index < threads.count else { return }
        let item = threads.remove(at: index)
        threads.insert(item, at: 0)
    }

    private func persist() {
        if let encoded = try? JSONEncoder().encode(threads) {
            defaults.set(encoded, forKey: storageKey)
        }
    }

    @MainActor
    private func directClaudeReactTurn(text: String, sessionId: UUID, bank: Bank) async -> (ChatMessage, String, ChatTagStyle)? {
        let cid = bank.selectedClientId
        let sessStr = sessionId.uuidString
        let lower = text.lowercased()

        // Hard negative amount guardrail before LLM
        if text.range(of: #"(?:^|\s)-\d+"#, options: .regularExpression) != nil {
            return nil // Delegate to deterministic guardrail
        }
        // If active waiting draft and user says cancel
        if let active = threads.first(where: { $0.id == sessionId }),
           let lastDraftMsg = active.messages.last(where: { $0.draft != nil && [.waiting, .smsSent].contains($0.draft!.status) }),
           ["нет", "отмена", "отменить", "стоп"].contains(where: { lower.contains($0) }) {
            await cancelDraft(messageID: lastDraftMsg.id, bank: bank)
            return nil
        }

        bank.appendLocalAudit(
            eventType: "INTENT_RECEIVED",
            summary: "Запрос в \(bank.api.llmModel): «\(text.prefix(80))»",
            sessionId: sessStr
        )

        let prevExplain = lastLocalExplanation[cid] ?? "нет предыдущего хода"
        let sysPrompt = """
        Ты — ChaCha, банковский ИИ-агент управления бизнес-банком ИП и ЮЛ (ОАО «Сбер Банк» г. Минск, БИК BPSBBY2X).
        Активный клиент ID: \(cid) (\(bank.activeClient.name), УНП \(bank.activeClient.unp)).
        Правила:
        1. НИКОГДА не выдумывай балансы, операции, УНП или IBAN — получай их только инструментами API!
        2. У тебя НЕТ инструмента подписания/перевода. Для подготовки платежа вызови `create_payment_draft` (создаст черновик в статусе 17010 «Готов к подписанию») и попроси клиента подтвердить отправку одноразовым SMS-кодом.
        3. Если не указан получатель ИЛИ сумма («переведи денег») — НЕ вызывай `create_payment_draft`, сначала вызови `list_counterparties` и уточни получателя и сумму в BYN.
        4. Для прогноза («хватит ли денег до конца месяца?») вызови `get_balances` и `search_documents`, приведи точные цифры, явно раздели Факты (из API), Допущения и Пробелы данных (если документов 0 — укажи, что регулярные расходы оценить нельзя).
        5. При ошибке API 500 понятно объясни сбой и предложи альтернативу.
        6. На вопрос «Почему ты так решил?» воспроизведи шаги API, факты, допущения и логику (контекст прошлого хода: \(prevExplain)).

        Инструменты (по одному за шаг):
        - `get_balances`: args `{}`
        - `list_counterparties`: args `{}`
        - `search_documents`: args `{}`
        - `create_payment_draft`: args `{"customer_account":"BY...","counterparty_name":"...","counterparty_unp":"...","counterparty_account":"BY...","counterparty_bic":"BPSBBY2X","amount":"840.50","purpose":"..."}`

        Отвечай СТРОГО одним JSON-объектом без markdown вокруг:
        Либо вызов инструмента:
        {"type":"tool_call","tool":"имя_инструмента","args":{}}
        Либо финальный ответ:
        {"type":"final","reply":"текст ответа на русском","footnote":"краткая сноска","tag":"короткий тег","tag_style":"info|warning|success|neutral","explanation":"1. Вызовы API: ... 2. Факты: ... 3. Допущения: ..."}
        """

        var msgs: [[String: String]] = [["role": "system", "content": sysPrompt]]
        if let thread = threads.first(where: { $0.id == sessionId }) {
            for m in thread.messages.dropLast().suffix(4) {
                msgs.append(["role": m.role == .user ? "user" : "assistant", "content": m.text])
            }
        }
        msgs.append(["role": "user", "content": text])

        var stepsLog: [String] = []
        var createdDraft: ChatPaymentDraft? = nil

        for _ in 0..<6 {
            guard let raw = try? await bank.api.directLlmCompletion(messages: msgs, temperature: 0.2) else {
                return nil
            }
            guard let json = Self.parseJsonDict(raw), let kind = json["type"] as? String else {
                return nil
            }

            if kind == "tool_call" {
                let tool = (json["tool"] as? String) ?? ""
                let args = (json["args"] as? [String: Any]) ?? [:]
                let (obs, stepTitle, draftMaybe) = executeLocalToolForClaude(tool: tool, args: args, cid: cid, sessStr: sessStr, bank: bank)
                stepsLog.append(stepTitle)
                if let draftMaybe { createdDraft = draftMaybe }
                msgs.append(["role": "assistant", "content": raw])
                msgs.append(["role": "user", "content": "[OBSERVATION \(tool)]: \(obs)"])
                continue
            }

            if kind == "final" {
                let reply = (json["reply"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !reply.isEmpty else { return nil }
                let footnote = json["footnote"] as? String
                let tag = String(((json["tag"] as? String) ?? "Диалог").prefix(26))
                let styleStr = (json["tag_style"] as? String) ?? (createdDraft != nil ? "warning" : "info")
                let style = ChatTagStyle(rawValue: styleStr) ?? .info
                if let exp = json["explanation"] as? String, !exp.isEmpty {
                    lastLocalExplanation[cid] = exp
                }
                if stepsLog.isEmpty { stepsLog.append("LLM \(bank.api.llmModel)") }
                bank.appendLocalAudit(
                    eventType: "LLM_FINAL_ANSWER",
                    summary: "\(bank.api.llmModel) сформировал ответ (шагов API: \(stepsLog.count))",
                    sessionId: sessStr
                )
                return (
                    ChatMessage(
                        role: .agent,
                        text: cleanMarkdown(reply),
                        steps: stepsLog,
                        draft: createdDraft,
                        footnote: footnote
                    ),
                    tag,
                    style
                )
            }
        }
        return nil
    }

    private func executeLocalToolForClaude(
        tool: String,
        args: [String: Any],
        cid: Int,
        sessStr: String,
        bank: Bank
    ) -> (String, String, ChatPaymentDraft?) {
        if bank.faults.global500 {
            bank.appendLocalAudit(eventType: "API_ERROR", summary: "\(tool) → 500", statusCode: 500, sessionId: sessStr)
            return ("{\"statusCode\":500,\"error\":\"Internal Server Error (симуляция сбоя АБС)\"}", "\(tool) → 500", nil)
        }
        switch tool {
        case "get_balances":
            if bank.faults.balance500 {
                bank.appendLocalAudit(eventType: "API_ERROR", summary: "GET /balance → 500", method: "GET", endpoint: "/api/v1/accounts/balance", statusCode: 500, sessionId: sessStr)
                return ("{\"statusCode\":500,\"error\":\"Сервис остатков АБС временно недоступен (HTTP 500)\"}", "GET /balance → 500", nil)
            }
            let arr = bank.accounts.map { ["accountNumber": $0.id, "name": $0.name, "balance": String(format: "%.2f", Double($0.balance) / 100.0), "currency": $0.currency] }
            bank.appendLocalAudit(eventType: "API_CALL", summary: "GET /balance ×\(arr.count) → 200", method: "GET", endpoint: "/api/v1/accounts/balance", statusCode: 200, sessionId: sessStr)
            let data = (try? JSONSerialization.data(withJSONObject: ["statusCode": 200, "accounts": arr])) ?? Data()
            return (String(data: data, encoding: .utf8) ?? "{}", "GET /balance ×\(arr.count)", nil)

        case "list_counterparties":
            if bank.faults.counterparties500 {
                return ("{\"statusCode\":500,\"error\":\"Справочник контрагентов недоступен (HTTP 500)\"}", "GET /counterparties → 500", nil)
            }
            let arr = bank.counterparties.map { ["id": $0.counterpartyId, "name": $0.name, "unp": $0.unp, "account": $0.account, "bank": $0.bank, "bic": $0.bic] }
            bank.appendLocalAudit(eventType: "API_CALL", summary: "GET /counterparties → 200 (\(arr.count))", method: "GET", endpoint: "/api/v1/clients/\(cid)/counterparties", statusCode: 200, sessionId: sessStr)
            let data = (try? JSONSerialization.data(withJSONObject: ["statusCode": 200, "counterparties": arr])) ?? Data()
            return (String(data: data, encoding: .utf8) ?? "{}", "GET /counterparties (\(arr.count))", nil)

        case "search_documents":
            if bank.faults.documents500 {
                bank.appendLocalAudit(eventType: "API_ERROR", summary: "GET /documents → 500", method: "GET", endpoint: "/api/v1/clients/\(cid)/documents", statusCode: 500, sessionId: sessStr)
                return ("{\"statusCode\":500,\"error\":\"Сервис истории документов ДБО вернул HTTP 500\"}", "GET /documents → 500", nil)
            }
            let formatter = DateFormatter()
            formatter.dateFormat = "dd.MM.yyyy"
            let arr = bank.entries.map { e in
                [
                    "documentId": e.backendDocumentId ?? 0,
                    "date": formatter.string(from: e.date),
                    "party": e.party,
                    "unp": e.details["УНП"] ?? "",
                    "customerAccount": e.account ?? "",
                    "counterpartyAccount": e.destination ?? "",
                    "bic": e.details["БИК банка"] ?? "BPSBBY2X",
                    "amount": String(format: "%.2f", Double(e.amount ?? 0) / 100.0),
                    "purpose": e.purpose,
                    "status": e.status.caption,
                ] as [String: Any]
            }
            bank.appendLocalAudit(eventType: "API_CALL", summary: "GET /documents → 200 (\(arr.count) док.)", method: "GET", endpoint: "/api/v1/clients/\(cid)/documents", statusCode: 200, sessionId: sessStr)
            let data = (try? JSONSerialization.data(withJSONObject: ["statusCode": 200, "count": arr.count, "documents": arr])) ?? Data()
            return (String(data: data, encoding: .utf8) ?? "{}", "GET /documents (\(arr.count))", nil)

        case "create_payment_draft":
            let amtStr = String(describing: args["amount"] ?? "")
            guard let amtCents = cents(amtStr), amtCents > 0 else {
                return ("{\"statusCode\":422,\"error\":\"Сумма должна быть строго больше 0.00 BYN\"}", "PATCH /documents → 422", nil)
            }
            let custAcc = (args["customer_account"] as? String) ?? bank.activeAccount?.id ?? ""
            let cpName = (args["counterparty_name"] as? String) ?? ""
            let cpUnp = (args["counterparty_unp"] as? String) ?? ""
            let cpAcc = (args["counterparty_account"] as? String) ?? ""
            let cpBic = (args["counterparty_bic"] as? String) ?? "BPSBBY2X"
            let purpose = (args["purpose"] as? String) ?? "Оплата по договору"
            guard !custAcc.isEmpty, !cpName.isEmpty, !cpAcc.isEmpty else {
                return ("{\"statusCode\":400,\"error\":\"Не заполнены обязательные реквизиты получателя или счёта\"}", "POST /documents → 400", nil)
            }
            let docId = Int.random(in: 20096001...20096999)
            let entry = Entry(
                backendDocumentId: docId,
                status: .pending,
                title: "Платёжное поручение №\(docId)",
                party: cpName,
                purpose: purpose,
                account: custAcc,
                destination: cpAcc,
                amount: amtCents,
                currency: "BYN",
                details: ["УНП": cpUnp, "БИК банка": cpBic]
            )
            bank.saveDraft(entry)
            let avail = bank.accounts.first(where: { $0.id == custAcc })?.balance ?? 0
            let draft = ChatPaymentDraft(entry: entry, backendDocumentId: docId, counterpartyUnp: cpUnp, counterpartyBic: cpBic, status: .waiting)
            let obsObj: [String: Any] = [
                "statusCode": 200,
                "documentId": docId,
                "status": "17010 Готов к подписанию",
                "availableBalanceBYN": String(format: "%.2f", Double(avail) / 100.0),
                "insufficientFunds": avail < amtCents,
            ]
            let data = (try? JSONSerialization.data(withJSONObject: obsObj)) ?? Data()
            return (String(data: data, encoding: .utf8) ?? "{}", "POST+PATCH /documents → #\(docId)", draft)

        default:
            return ("{\"statusCode\":400,\"error\":\"Неизвестный инструмент\"}", tool, nil)
        }
    }

    private static func parseJsonDict(_ raw: String) -> [String: Any]? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = text.firstIndex(of: "{"), let end = text.lastIndex(of: "}") {
            text = String(text[start...end])
        }
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    private static func seedThreads() -> [ChatThread] {
        let now = Date()
        let earlier = Calendar.current.date(byAdding: .hour, value: -2, to: now) ?? now
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now
        return [
            ChatThread(
                clientId: 2000000020,
                title: "Аванс ООО Бета · 1 950 BYN",
                updatedAt: earlier,
                tag: "Поиск · ООО Бета",
                tagStyle: .info,
                messages: [
                    ChatMessage(role: .user, text: "Найди последний платёж ООО Бета", date: earlier),
                    ChatMessage(
                        role: .agent,
                        text: "Последний платёж в адрес ООО Бета (УНП 200000102):\n• Дата: 16.11.2026 (документ #20095195)\n• Сумма: 1 950,00 BYN\n• Назначение: Аванс по договору № 45 от 05.11.2026 за услуги\n• Статус: Исполнен",
                        date: earlier,
                        steps: ["GET /counterparties", "GET /documents → #20095195"],
                        footnote: "Источник: GET /api/v1/clients/2000000020/documents."
                    )
                ]
            ),
            ChatThread(
                clientId: 2000000020,
                title: "Хватит ли денег до конца месяца?",
                updatedAt: yesterday,
                tag: "Прогноз · хватает",
                tagStyle: .info,
                messages: [
                    ChatMessage(role: .user, text: "Хватит ли мне денег до конца месяца?", date: yesterday),
                    ChatMessage(
                        role: .agent,
                        text: "Да, на известные списания до конца месяца средств хватит (прогноз остатка: 26 388,70 BYN).\n\n• Доступный баланс (2 сч.): 44 780,00 BYN\n• История списаний за месяц (6 док.): − 18 391,30 BYN",
                        date: yesterday,
                        steps: ["GET /balance ×2", "GET /documents (6 док.)", "Расчёт прогноза"],
                        footnote: "Факты: остатки и ЭПД из API. Допущение: внеплановых списаний вне СДБО не будет."
                    )
                ]
            )
        ]
    }
}

// MARK: - Agent Chat View

struct AgentChatView: View {
    @Bindable var bank: Bank
    @Bindable var store: AgentChatStore
    let openHistory: () -> Void
    let openHome: () -> Void

    @State private var input = ""
    @State private var otpInputs: [UUID: String] = [:]
    @State private var voice = VoiceInputController()
    @FocusState private var inputFocused: Bool

    private var aiGradient: LinearGradient {
        LinearGradient(colors: [Theme.navy, Theme.accent], startPoint: .topLeading, endPoint: .bottomTrailing)
    }

    var body: some View {
        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                utilityBar
                Divider()

                if store.activeMessages.isEmpty {
                    emptyState
                } else {
                    messagesList
                }

                if let vErr = voice.errorText {
                    Text(vErr)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 16)
                        .padding(.top, 4)
                }

                inputBar
            }
            .background(Color(.systemGroupedBackground))

            if let banner = store.activeSmsBanner {
                smsBannerView(banner)
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: store.activeSmsBanner)
        .sheet(item: $store.presentedRun) { presented in
            NavigationStack {
                ScrollView {
                    if let message = store.activeMessages.first(where: { $0.id == presented.id }) {
                        switch presented {
                        case .payment:
                            if let draft = message.draft {
                                draftCard(draft, messageID: message.id).padding()
                            }
                        case .documents:
                            VStack(alignment: .leading, spacing: 16) {
                                ForEach(message.templates ?? []) { document in
                                    VStack(alignment: .leading, spacing: 10) {
                                        Text(document.title).font(.headline)
                                        ForEach(document.fields, id: \.label) { field in
                                            draftRow(field.label, field.value ?? "Не заполнено")
                                        }
                                        Text("Черновик").font(.caption).foregroundStyle(.secondary)
                                    }
                                    .padding()
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
                                }
                            }.padding()
                        }
                    }
                }
                .navigationTitle({
                    if case .payment = presented { return "Проверьте платёж" }
                    return "Документы"
                }())
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { store.presentedRun = nil }
                } }
            }
        }
    }

    private func smsBannerView(_ banner: SmsBannerNotification) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "message.fill")
                    .foregroundStyle(.green)
                Text("ТЕСТОВОЕ SMS · CHACHA")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("сейчас")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Button {
                    store.activeSmsBanner = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }

            Text("Одноразовый код для подписи ЭПД #\(banner.documentId) (\(banner.counterparty), \(banner.amountText)): \(banner.code)")
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)

            Button {
                otpInputs[banner.messageId] = banner.code
            } label: {
                Label("Вставить код \(banner.code)", systemImage: "doc.on.clipboard")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Theme.navy, in: Capsule())
                    .foregroundStyle(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color(.separator).opacity(0.4), lineWidth: 0.8)
        )
        .shadow(color: .black.opacity(0.14), radius: 12, y: 4)
    }

    private var utilityBar: some View {
        let clientThreadsCount = store.threads(for: bank.selectedClientId).count
        return HStack(spacing: 8) {
            Button(action: openHistory) {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                    Text("История")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text("\(clientThreadsCount)")
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                        .foregroundStyle(Theme.accent)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Color(.systemBackground), in: Capsule())
                .overlay(Capsule().stroke(Color(.separator).opacity(0.35), lineWidth: 0.8))
            }
            .buttonStyle(.plain)

            Text(store.activeThread?.title ?? bank.activeClient.shortTitle)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity)

            Button {
                store.startNewChat()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.caption.weight(.bold))
                    Text("Новый")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(store.activeMessages.isEmpty ? Color.secondary.opacity(0.5) : Theme.accent)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Color(.systemBackground).opacity(store.activeMessages.isEmpty ? 0.6 : 1), in: Capsule())
                .overlay(Capsule().stroke(Color(.separator).opacity(0.35), lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .disabled(store.activeMessages.isEmpty && store.activeThreadID == nil)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var emptyState: some View {
        let sampleParty = bank.counterparties.first?.name ?? bank.entries.first?.party ?? "ООО Альфа"
        return ScrollView {
            VStack(spacing: 18) {
                Spacer(minLength: 22)

                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(aiGradient)
                        .frame(width: 56, height: 56)
                        .shadow(color: Theme.navy.opacity(0.22), radius: 10, y: 5)
                    Image(systemName: "sparkles")
                        .font(.title2.weight(.semibold))
                        .foregroundStyle(.white)
                }

                VStack(spacing: 5) {
                    Text("Новый чат · \(bank.activeClient.shortTitle)")
                        .font(.headline)
                    Text("Текстом или голосом через Whisper: поиск операций, подготовка платежа по SMS и финансовый прогноз.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                VStack(spacing: 9) {
                    quickPromptButton(
                        title: "Повтори последний платёж \(sampleParty)",
                        subtitle: "Поиск реквизитов → черновик → подпись по SMS",
                        prompt: "Повтори последний платёж \(sampleParty)"
                    )
                    quickPromptButton(
                        title: "Хватит ли денег до конца месяца?",
                        subtitle: "Баланс из API, расчёт списаний и допущений",
                        prompt: "Хватит ли мне денег до конца месяца?"
                    )
                    quickPromptButton(
                        title: "Переведи денег",
                        subtitle: "Проверка уточняющих вопросов при неполном запросе",
                        prompt: "Переведи денег"
                    )
                }
                .padding(.horizontal, 16)
            }
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func quickPromptButton(title: String, subtitle: String, prompt: String) -> some View {
        Button {
            Task { await store.send(prompt, bank: bank) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color(.separator).opacity(0.25), lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
    }

    private var messagesList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 12) {
                    ForEach(store.activeMessages) { message in
                        messageRow(message)
                            .id(message.id)
                    }
                    if store.isSending {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(store.liveSteps.indices, id: \.self) { index in
                                Label(store.liveSteps[index], systemImage: index == store.liveSteps.count - 1 ? "ellipsis.circle" : "checkmark.circle")
                                    .font(.caption)
                            }
                            if store.liveSteps.isEmpty {
                                ProgressView("Соединяюсь с сервером…").controlSize(.small)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .id("typing-indicator")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: store.liveSteps.count) { _, _ in
                proxy.scrollTo("typing-indicator", anchor: .bottom)
            }
            .onChange(of: store.activeMessages.count) { _, _ in
                if let last = store.activeMessages.last {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func messageRow(_ message: ChatMessage) -> some View {
        if message.role == .user {
            HStack {
                Spacer(minLength: 44)
                Text(message.text)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Theme.navy, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        } else {
            HStack(alignment: .top, spacing: 8) {
                ZStack {
                    Circle().fill(aiGradient).frame(width: 28, height: 28)
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                }
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 10) {
                    if !message.steps.isEmpty {
                        HStack(spacing: 5) {
                            Image(systemName: "bolt.fill")
                                .font(.caption2)
                            Text(message.steps.joined(separator: " → "))
                                .font(.caption2.weight(.semibold))
                                .lineLimit(2)
                        }
                        .foregroundStyle(Theme.accent)
                    }

                    Text(message.text)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    if message.draft != nil {
                        Button("Открыть платёж") { store.presentedRun = .payment(message.id) }
                    }
                    if !(message.templates ?? []).isEmpty {
                        Button("Открыть документы") { store.presentedRun = .documents(message.id) }
                    }

                    if let footnote = message.footnote {
                        Text(footnote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if message.showOpenHome {
                        Button("Посмотреть обновлённый баланс на Главной →", action: openHome)
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .foregroundStyle(Theme.navy)
                    } else if message.draft == nil && !message.text.contains("Почему я") {
                        Button {
                            Task { await store.send("Почему ты так решил?", bank: bank) }
                        } label: {
                            Label("Почему ты так решил?", systemImage: "questionmark.bubble")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(13)
                .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(Color(.separator).opacity(0.22), lineWidth: 0.8)
                )

                Spacer(minLength: 18)
            }
        }
    }

    private func draftCard(_ draft: ChatPaymentDraft, messageID: UUID) -> some View {
        let otpBinding = Binding<String>(
            get: { otpInputs[messageID] ?? "" },
            set: { otpInputs[messageID] = String($0.filter(\.isNumber).prefix(6)) }
        )

        return VStack(alignment: .leading, spacing: 9) {
            VStack(spacing: 6) {
                draftRow("Документ", "#\(draft.backendDocumentId)", monospaced: true)
                draftRow("Получатель", draft.entry.party)
                if !draft.counterpartyUnp.isEmpty {
                    draftRow("УНП получателя", draft.counterpartyUnp, monospaced: true)
                }
                if let amount = draft.entry.amount, let currency = draft.entry.currency {
                    draftRow("Сумма", money(amount, currency), monospaced: true)
                }
                if let account = draft.entry.account {
                    draftRow("Счёт списания", account, monospaced: true)
                }
                if let destination = draft.entry.destination {
                    draftRow("Счёт получателя", destination, monospaced: true)
                }
                if let bankName = draft.entry.details["Банк получателя"] {
                    draftRow("Банк получателя", bankName)
                }
                if !draft.counterpartyBic.isEmpty {
                    draftRow("БИК", draft.counterpartyBic, monospaced: true)
                }
                draftRow("Назначение", draft.entry.purpose)
            }
            .padding(10)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

            if let error = draft.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            switch draft.status {
            case .waiting:
                HStack(spacing: 8) {
                    Button {
                        Task { await store.requestSmsForDraft(messageID: messageID, bank: bank) }
                    } label: {
                        Label("Подтвердить по SMS", systemImage: "lock.shield")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Theme.navy, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)

                    Button {
                        Task { await store.cancelDraft(messageID: messageID, bank: bank) }
                    } label: {
                        Text("Отмена")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .foregroundStyle(.primary)
                    }
                    .buttonStyle(.plain)
                }

                Button {
                    Task { await store.send("Почему ты так решил?", bank: bank) }
                } label: {
                    Text("Почему ты так решил?")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(Color(.separator).opacity(0.45), lineWidth: 0.8)
                        )
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

            case .smsSent:
                VStack(alignment: .leading, spacing: 8) {
                    Text(draft.localDemoOtp.map { "Тестовый код: \($0)" }
                         ?? "SMS передано шлюзу на \(draft.maskedPhone). Введите код из телефона.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        TextField("000000", text: otpBinding)
                            .keyboardType(.numberPad)
                            .textContentType(.oneTimeCode)
                            .font(.callout.monospaced().weight(.bold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                        Button {
                            Task {
                                await store.confirmDraftWithSms(
                                    messageID: messageID,
                                    smsCode: otpBinding.wrappedValue,
                                    bank: bank
                                )
                            }
                        } label: {
                            Text("Подписать")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 9)
                                .background(
                                    otpBinding.wrappedValue.count == 6 ? Theme.navy : Theme.navy.opacity(0.35),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                )
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(.plain)
                        .disabled(otpBinding.wrappedValue.count != 6)
                    }

                    HStack {
                        Button("Запросить код повторно") {
                            Task { await store.requestSmsForDraft(messageID: messageID, bank: bank) }
                        }
                        .font(.caption)
                        Spacer()
                        Button("Отменить платёж", role: .destructive) {
                            Task { await store.cancelDraft(messageID: messageID, bank: bank) }
                        }
                        .font(.caption)
                    }
                }

            case .confirmed:
                Label("Подписано OTP_SMS · Принят банком", systemImage: "checkmark.seal.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(ChatTagStyle.success.foreground)

            case .cancelled:
                Label("Отменено пользователем", systemImage: "xmark.circle")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func draftRow(_ title: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .font(monospaced ? .caption2.monospaced().weight(.semibold) : .caption.weight(.semibold))
                .multilineTextAlignment(.trailing)
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            Button {
                Task {
                    await voice.toggleRecording(bank: bank) { text in
                        input = text
                    }
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(voice.isRecording ? Color.red.opacity(0.15) : Color(.secondarySystemBackground))
                        .frame(width: 34, height: 34)
                    if voice.isTranscribing {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: voice.isRecording ? "stop.fill" : "mic.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(voice.isRecording ? .red : Theme.accent)
                    }
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(voice.isRecording ? "Остановить запись" : "Голосовой ввод Whisper")

            TextField(voice.isRecording ? "Говорите… нажмите стоп для расшифровки" : "Задайте вопрос агенту...", text: $input, axis: .vertical)
                .lineLimit(1...4)
                .font(.subheadline)
                .focused($inputFocused)
                .submitLabel(.send)
                .onSubmit(sendCurrentInput)

            Button(action: sendCurrentInput) {
                Image(systemName: "arrow.up")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(
                        input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isSending
                            ? Theme.navy.opacity(0.35)
                            : Theme.navy,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.isSending)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(voice.isRecording ? Color.red.opacity(0.5) : Color(.separator).opacity(0.35), lineWidth: 0.9)
        )
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 12)
    }

    private func sendCurrentInput() {
        let text = input
        input = ""
        inputFocused = false
        Task { await store.send(text, bank: bank) }
    }
}

// MARK: - History Drawer

struct ChatHistoryDrawer: View {
    let clientTitle: String
    let clientId: Int
    @Bindable var store: AgentChatStore
    @Binding var isPresented: Bool

    private var groupedThreads: [(String, [ChatThread])] {
        let clientItems = store.threads(for: clientId)
        let calendar = Calendar.current
        let today = clientItems.filter { calendar.isDateInToday($0.updatedAt) }
        let yesterday = clientItems.filter { calendar.isDateInYesterday($0.updatedAt) }
        let earlier = clientItems.filter { !calendar.isDateInToday($0.updatedAt) && !calendar.isDateInYesterday($0.updatedAt) }
        return [
            ("Сегодня", today),
            ("Вчера", yesterday),
            ("Ранее", earlier)
        ].filter { !$0.1.isEmpty }
    }

    var body: some View {
        ZStack(alignment: .leading) {
            if isPresented {
                Color.black.opacity(0.34)
                    .ignoresSafeArea()
                    .onTapGesture {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            isPresented = false
                        }
                    }
                    .transition(.opacity)

                drawerContent
                    .frame(width: 304)
                    .transition(.move(edge: .leading))
            }
        }
        .animation(.spring(response: 0.28, dampingFraction: 0.88), value: isPresented)
    }

    private var drawerContent: some View {
        let totalCount = store.threads(for: clientId).count
        return VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("История чатов")
                        .font(.headline)
                    Text("\(clientTitle) · \(totalCount) диалогов")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                        isPresented = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .background(Color(.secondarySystemBackground), in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(Color(.systemBackground))

            Divider()

            Button {
                store.startNewChat()
                withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                    isPresented = false
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(.subheadline.weight(.semibold))
                    Text("Новый чат")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(Theme.accent)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 11)
                .background(Theme.accent.opacity(0.11), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .stroke(Theme.accent.opacity(0.28), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.05), radius: 4, y: 2)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if groupedThreads.isEmpty {
                        Text("У этого клиента пока нет сохранённых диалогов")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.top, 40)
                    } else {
                        ForEach(groupedThreads, id: \.0) { groupTitle, items in
                            VStack(alignment: .leading, spacing: 8) {
                                Text(groupTitle.uppercased())
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 4)

                                ForEach(items) { thread in
                                    threadCard(thread)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 24)
            }
        }
        .background(Color(red: 0.92, green: 0.93, blue: 0.95).ignoresSafeArea())
        .shadow(color: .black.opacity(0.2), radius: 18, x: 6)
    }

    private func threadCard(_ thread: ChatThread) -> some View {
        let selected = store.activeThreadID == thread.id
        return Button {
            store.openThread(thread.id)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                isPresented = false
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    Text(thread.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        store.deleteThread(thread.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .padding(4)
                    }
                    .buttonStyle(.plain)
                }

                HStack {
                    Text(thread.tag)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(thread.tagStyle.background, in: Capsule())
                        .foregroundStyle(thread.tagStyle.foreground)

                    Spacer()

                    Text(formattedTime(thread.updatedAt))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .stroke(selected ? Theme.accent.opacity(0.6) : Color(.separator).opacity(0.45), lineWidth: selected ? 1.4 : 0.9)
            )
            .shadow(color: .black.opacity(selected ? 0.09 : 0.05), radius: selected ? 6 : 4, y: 2)
        }
        .buttonStyle(.plain)
    }

    private func formattedTime(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) || Calendar.current.isDateInYesterday(date) {
            return date.formatted(.dateTime.hour().minute().locale(Locale(identifier: "ru_RU")))
        }
        return date.formatted(.dateTime.day().month(.abbreviated).locale(Locale(identifier: "ru_RU")))
    }
}

#Preview("Чат") {
    NavigationStack {
        AgentChatView(bank: Bank(), store: AgentChatStore(), openHistory: {}, openHome: {})
    }
    .tint(Theme.accent)
}

#Preview("История чатов") {
    ZStack {
        Color(.systemGroupedBackground).ignoresSafeArea()
        ChatHistoryDrawer(clientTitle: "ИП Васин А.С.", clientId: 2000000020, store: AgentChatStore(), isPresented: .constant(true))
    }
}
