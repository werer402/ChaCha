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
    var planTitle: String? = nil
    var plan: [RemotePlanStep] = []
    var steps: [String] = []
    var draft: ChatPaymentDraft? = nil
    var templates: [RemoteTemplateDraft]? = nil
    var charts: [FinanceChart]? = nil
    var suggestions: [String]? = nil
    var payroll: PayrollPreview? = nil
    var repeatPrompt: String? = nil
    var trace: RemoteExecutionTrace? = nil
    var footnote: String? = nil
    var showOpenHome = false
}

struct ChatThread: Identifiable, Codable {
    var id = UUID()
    var clientId: Int = 2000000020
    var accountId: String? = nil
    // Older saved chats without an account may include data from several accounts.
    var generalChat: Bool? = nil
    var title: String
    var updatedAt = Date()
    var tag: String
    var tagStyle: ChatTagStyle = .neutral
    var messages: [ChatMessage] = []

    func belongs(to clientId: Int, accountId: String?) -> Bool {
        self.clientId == clientId && self.accountId == accountId && (accountId != nil || generalChat == true)
    }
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

// MARK: - Native iPhone Voice Input (Live Apple Speech Recognizer)

@Observable final class VoiceInputController {
    var isRecording = false
    var isTranscribing = false
    var errorText: String? = nil

    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var latestTranscript: String = ""
    private var basePrefix: String = ""
    private var sessionToken: UUID = UUID()
    private var hasLoggedAuditForSession = false

    @MainActor
    func toggleRecording(bank: Bank, existingText: String = "", onTextUpdate: @escaping (String) -> Void) async {
        if isRecording {
            stopRecording(bank: bank)
        } else {
            await startRecording(bank: bank, existingText: existingText, onTextUpdate: onTextUpdate)
        }
    }

    @MainActor
    private func startRecording(bank: Bank, existingText: String, onTextUpdate: @escaping (String) -> Void) async {
        errorText = nil

        let micAllowed: Bool
        if #available(iOS 17.0, *) {
            micAllowed = await AVAudioApplication.requestRecordPermission()
        } else {
            micAllowed = await withCheckedContinuation { cont in
                AVAudioSession.sharedInstance().requestRecordPermission { cont.resume(returning: $0) }
            }
        }
        guard micAllowed else {
            errorText = "Разрешите доступ к микрофону в Настройках iPhone."
            return
        }

        let speechAuth = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
        guard speechAuth == .authorized else {
            errorText = "Разрешите распознавание речи в Настройках iPhone → Конфиденциальность."
            return
        }

        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ru-RU"))
            ?? SFSpeechRecognizer(locale: Locale.current)
        guard let recognizer, recognizer.isAvailable else {
            errorText = "Встроенное распознавание речи iPhone сейчас недоступно."
            return
        }

        cleanupAudioAndTask()

        let token = UUID()
        sessionToken = token
        latestTranscript = ""
        hasLoggedAuditForSession = false
        let trimmedPrefix = existingText.trimmingCharacters(in: .whitespacesAndNewlines)
        basePrefix = trimmedPrefix.isEmpty ? "" : trimmedPrefix + " "

        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: [.duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.contextualStrings = [
                "ООО Альфа", "ООО Бета", "ООО Гамма", "BYN", "УНП", "IBAN",
                "платёж", "переведи", "повтори", "прогноз", "баланс", "Сбер Банк",
            ]
            recognitionRequest = request

            let inputNode = audioEngine.inputNode
            let recordingFormat = inputNode.outputFormat(forBus: 0)
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
                request.append(buffer)
            }

            audioEngine.prepare()
            try audioEngine.start()
            isRecording = true

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor [weak self] in
                    guard let self, self.sessionToken == token else { return }

                    if let result {
                        let spoken = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !spoken.isEmpty {
                            self.latestTranscript = spoken
                            onTextUpdate(self.basePrefix + spoken)
                        }
                        if result.isFinal {
                            self.finishAuditIfNeeded(bank: bank)
                            self.cleanupAudioAndTask()
                            self.isRecording = false
                        }
                    }

                    if let error {
                        // Ignore normal cancellation error when user taps Stop
                        let nsErr = error as NSError
                        let isCancelled = nsErr.domain == "kAFAssistantErrorDomain" && (nsErr.code == 216 || nsErr.code == 209 || nsErr.code == 1110)
                        if self.isRecording && !isCancelled && self.latestTranscript.isEmpty {
                            self.errorText = "Не удалось распознать речь — попробуйте говорить чуть ближе к микрофону."
                        }
                        self.finishAuditIfNeeded(bank: bank)
                        self.cleanupAudioAndTask()
                        self.isRecording = false
                    }
                }
            }
        } catch {
            cleanupAudioAndTask()
            isRecording = false
            errorText = "Не удалось запустить диктовку iPhone."
        }
    }

    @MainActor
    func stopRecording(bank: Bank) {
        guard isRecording || audioEngine.isRunning else { return }
        isRecording = false
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        finishAuditIfNeeded(bank: bank)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        recognitionTask?.finish()
        recognitionTask = nil
        recognitionRequest = nil
    }

    @MainActor
    private func finishAuditIfNeeded(bank: Bank) {
        guard !hasLoggedAuditForSession, !latestTranscript.isEmpty else { return }
        hasLoggedAuditForSession = true
        bank.appendLocalAudit(
            eventType: "VOICE_TRANSCRIBED",
            summary: "Встроенная диктовка iPhone: «\(latestTranscript)»"
        )
    }

    @MainActor
    private func cleanupAudioAndTask() {
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
        recognitionRequest = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

// MARK: - Agent Chat Store (Backend + Full Local Guarded Fallback)

enum AgentRunSheet: Identifiable {
    case payment(UUID), documents(UUID), payroll(UUID)

    var id: UUID {
        switch self {
        case .payment(let id), .documents(let id), .payroll(let id): id
        }
    }
}

@Observable final class AgentChatStore {
    private let defaults: UserDefaults
    private let storageKey = "ChaCha.iOS.agentChats.v3"

    var threads: [ChatThread] = []
    var activeThreadID: UUID? = nil
    var isSending = false
    var livePlanTitle: String = "Составляю план задачи…"
    var livePlanSteps: [RemotePlanStep] = []
    var presentedRun: AgentRunSheet?
    var activeSmsBanner: SmsBannerNotification? = nil
    private var lastLocalExplanation: [String: String] = [:]
    private var pendingSlotMode: [UUID: String] = [:]

    func threads(for clientId: Int, accountId: String?) -> [ChatThread] {
        threads.filter { $0.belongs(to: clientId, accountId: accountId) }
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
        presentedRun = nil
        livePlanSteps = []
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
    func send(_ rawText: String, bank: Bank, requiresServer: Bool = false) async {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending else { return }
        let accountId = bank.activeAccount?.id

        let financialWords = #"график|диаграм|зарплат|ведомост|налог|прогноз|разрыв|стратеги|движение денег|анализ|расход.*категори"#
        let financeRequest = text.range(of: financialWords, options: [.regularExpression, .caseInsensitive]) != nil
        let needsFinanceServer = requiresServer || financeRequest
        let cid = bank.selectedClientId
        let tIdx = ensureActiveThread(for: text, clientId: cid, accountId: accountId)
        let sessionUUID = threads[tIdx].id
        threads[tIdx].messages.append(ChatMessage(role: .user, text: text))
        threads[tIdx].updatedAt = .now
        persist()

        isSending = true
        livePlanTitle = "Составляю план задачи…"
        livePlanSteps = [RemotePlanStep(id: "init", title: "Анализирую запрос и подбираю шаги", status: "running")]
        defer {
            isSending = false
            livePlanTitle = "Составляю план задачи…"
            livePlanSteps = []
        }

        // Try live FastAPI backend first
        do {
            let remote = try await bank.api.sendChat(
                sessionId: sessionUUID.uuidString,
                clientId: cid,
                message: text,
                preferredAccount: accountId,
                onPlan: { [weak self] title, steps in
                    guard let self, self.activeThreadID == sessionUUID else { return }
                    self.livePlanTitle = title
                    self.livePlanSteps = steps
                },
                onStep: { [weak self] step in
                    guard let self, self.activeThreadID == sessionUUID else { return }
                    if let idx = self.livePlanSteps.firstIndex(where: { $0.id == step.id }) {
                        self.livePlanSteps[idx] = step
                    } else {
                        if self.livePlanSteps.count == 1 && self.livePlanSteps[0].id == "init" {
                            self.livePlanSteps = [step]
                        } else {
                            self.livePlanSteps.append(step)
                        }
                    }
                }
            )
            bank.isBackendConnected = true
            if financeRequest, accountId != nil, remote.charts == nil, remote.suggestions == nil,
               !["account_access_denied", "unsupported_currency"].contains(remote.trace.intent),
               remote.payroll == nil, remote.draft == nil, remote.templateDrafts?.isEmpty != false {
                throw BackendError.financeUnavailable
            }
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
                    planTitle: remote.planTitle,
                    plan: remote.plan ?? [],
                    steps: remote.steps,
                    draft: draftModel,
                    templates: remote.templateDrafts,
                    charts: remote.charts,
                    suggestions: remote.suggestions,
                    payroll: remote.payroll,
                    repeatPrompt: remote.repeatPrompt,
                    trace: remote.trace,
                    footnote: remote.footnote
                )
                if let draftModel,
                   remote.trace.intent != "pending_documents",
                   let previous = threads[curIdx].messages.firstIndex(where: { $0.draft?.backendDocumentId == draftModel.backendDocumentId }) {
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
                        if message.payroll?.documentId != nil { presentedRun = .payroll(message.id) }
                    }
                }
                threads[curIdx].tag = remote.tag
                threads[curIdx].tagStyle = style
                threads[curIdx].updatedAt = .now
                promoteThread(at: curIdx)
            }
            if accountId != nil {
                await bank.refreshActiveClientFromBackend()
            }
            persist()
            return
        } catch {
            if let connectionError = error as? URLError, connectionError.code != .cancelled {
                bank.isBackendConnected = false
            }
            let accessDenied: Bool
            if let backendError = error as? BackendError, case .serverError(403, _) = backendError {
                accessDenied = true
            } else {
                accessDenied = false
            }
            if ((needsFinanceServer && accountId != nil) || accessDenied),
               let index = threads.firstIndex(where: { $0.id == sessionUUID }) {
                threads[index].messages.append(ChatMessage(role: .agent, text: error.localizedDescription))
                persist()
                return
            }
        }

        guard bank.selectedClientId == cid, bank.activeAccount?.id == accountId else { return }

        if accountId == nil, let index = threads.firstIndex(where: { $0.id == sessionUUID }) {
            threads[index].messages.append(ChatMessage(
                role: .agent,
                text: "Открыть расчётный счёт можно в разделе «Продукты». После открытия счёта здесь будут доступны баланс, история операций и подготовка платежей."
            ))
            persist()
            return
        }

        // Local security bypass & natural gibberish/off-topic check before touching direct LLM or local router
        let hasActiveDraft = threads.first(where: { $0.id == sessionUUID })?.messages.contains(where: {
            if let d = $0.draft { return [.waiting, .smsSent].contains(d.status) }
            return false
        }) ?? false
        if let localCheck = checkLocalInputValidation(text: text, hasPendingSlot: pendingSlotMode[sessionUUID] != nil, hasActiveDraft: hasActiveDraft, cid: cid, sessStr: sessionUUID.uuidString, bank: bank),
           let curIdx = threads.firstIndex(where: { $0.id == sessionUUID }) {
            let (replyMsg, tag, style) = localCheck
            threads[curIdx].messages.append(replyMsg)
            threads[curIdx].tag = tag
            threads[curIdx].tagStyle = style
            threads[curIdx].updatedAt = .now
            promoteThread(at: curIdx)
            persist()
            return
        }

        let lower = text.lowercased()
        if lower.range(of: "(перевед|перевес|оплат|заплат|подготовь.*плат|сделай.*плат|повтори.*плат|заполн|подстав.*шаблон)", options: .regularExpression) != nil,
           !lower.contains("налог"),
           let curIdx = threads.firstIndex(where: { $0.id == sessionUUID }) {
            threads[curIdx].messages.append(
                ChatMessage(
                    role: .agent,
                    text: "Сервер сценариев сейчас недоступен. Проверьте адрес сервера в «Пульте жюри» и состояние платежа или документов перед повтором.",
                    planTitle: "Проверка подключения к серверу",
                    plan: [RemotePlanStep(id: "net", title: "Подключение к серверу банка", detail: "Сервер недоступен — операция остановлена", status: "warning")],
                    footnote: "В офлайн-режиме финансовые операции не отправляются без подключения к контуру."
                )
            )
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

    func resolvePayroll(documentId: Int, in threadId: UUID, accepted: Bool) {
        guard let index = threads.firstIndex(where: { $0.id == threadId }) else { return }
        for item in threads[index].messages.indices where threads[index].messages[item].payroll?.documentId == documentId {
            threads[index].messages[item].payroll?.documentId = nil
            if accepted { threads[index].messages[item].payroll?.paidDocumentId = documentId }
        }
        let status = accepted ? "Ведомость №\(documentId) принята банком." : "Ведомость №\(documentId) отменена."
        threads[index].messages.append(ChatMessage(role: .agent, text: status))
        persist()
    }

    private func draftLocation(threadId: UUID, messageId: UUID) -> (Int, Int)? {
        guard let threadIndex = threads.firstIndex(where: { $0.id == threadId }),
              let messageIndex = threads[threadIndex].messages.firstIndex(where: { $0.id == messageId }) else { return nil }
        return (threadIndex, messageIndex)
    }

    private func activeDraftThread(for bank: Bank) -> ChatThread? {
        guard let thread = activeThread, let accountId = bank.activeAccount?.id,
              thread.clientId == bank.selectedClientId, thread.accountId == accountId else { return nil }
        return thread
    }

    @MainActor
    func requestSmsForDraft(messageID: UUID, bank: Bank) async {
        guard let thread = activeDraftThread(for: bank),
              let (tIdx, mIdx) = draftLocation(threadId: thread.id, messageId: messageID),
              var draft = threads[tIdx].messages[mIdx].draft, draft.entry.account == thread.accountId else { return }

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
                if activeThreadID == thread.id, let demoCode = remoteSms.demoSmsCode {
                    activeSmsBanner = SmsBannerNotification(
                        messageId: messageID, documentId: draft.backendDocumentId,
                        counterparty: draft.entry.party, amountText: money(draft.entry.amount ?? 0, draft.entry.currency ?? "BYN"),
                        maskedPhone: remoteSms.maskedPhone, code: demoCode
                    )
                }
            } catch {
                draft.errorMessage = error.localizedDescription
            }
            guard let (tIdx, mIdx) = draftLocation(threadId: thread.id, messageId: messageID) else { return }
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
        guard let thread = activeDraftThread(for: bank),
              let (tIdx, mIdx) = draftLocation(threadId: thread.id, messageId: messageID),
              var draft = threads[tIdx].messages[mIdx].draft, draft.entry.account == thread.accountId else { return }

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
                guard let (tIdx, mIdx) = draftLocation(threadId: thread.id, messageId: messageID) else { return }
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
                        planTitle: confirmed.planTitle ?? "Подтверждение и отправка платежа",
                        plan: confirmed.plan ?? [],
                        steps: confirmed.steps,
                        trace: confirmed.trace,
                        footnote: "Факт подтверждения и подписи OTP_SMS записан в аудит-лог.",
                        showOpenHome: true
                    )
                )
                if activeThreadID == thread.id { activeSmsBanner = nil }
                bank.financeRevision += 1
                await bank.refreshActiveClientFromBackend()
                persist()
                return
            } catch {
                guard let (tIdx, mIdx) = draftLocation(threadId: thread.id, messageId: messageID) else { return }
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
                    planTitle: "Подтверждение и отправка платежа",
                    plan: [
                        RemotePlanStep(id: "otp", title: "Проверил одноразовый SMS-код", detail: "Документ #\(draft.backendDocumentId) подписан", status: "done"),
                        RemotePlanStep(id: "abs", title: "Передал платёж в банк", detail: "Статус «Принят банком»", status: "done"),
                        RemotePlanStep(id: "bal", title: "Обновил остаток по счёту", detail: balText, status: "done"),
                    ],
                    steps: ["Проверил одноразовый SMS-код", "Передал платёж в банк", "Обновил остаток по счёту"],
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
        guard let thread = activeDraftThread(for: bank),
              let (tIdx, mIdx) = draftLocation(threadId: thread.id, messageId: messageID),
              var draft = threads[tIdx].messages[mIdx].draft,
              draft.entry.account == thread.accountId,
              [.waiting, .smsSent].contains(draft.status) else { return }

        let sessionStr = threads[tIdx].id.uuidString
        let cid = threads[tIdx].clientId
        if draft.usesServer == true {
            do {
                try await bank.api.cancelDraft(sessionId: sessionStr, clientId: cid, documentId: draft.backendDocumentId)
            } catch {
                guard let (tIdx, mIdx) = draftLocation(threadId: thread.id, messageId: messageID) else { return }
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

        guard let location = draftLocation(threadId: thread.id, messageId: messageID) else { return }
        let (currentThread, currentMessage) = location
        draft.status = .cancelled
        draft.errorMessage = nil
        threads[currentThread].messages[currentMessage].draft = draft
        threads[currentThread].tag = "Отменено"
        threads[currentThread].tagStyle = .neutral
        if activeThreadID == thread.id { activeSmsBanner = nil }
        threads[currentThread].messages.append(ChatMessage(role: .user, text: "Нет, отмена"))
        threads[currentThread].messages.append(
            ChatMessage(
                role: .agent,
                text: "Остановился. Отправка документа #\(draft.backendDocumentId) отменена, подписание не вызывалось, средства на счёте не затронуты.",
                planTitle: "Отмена платежа",
                plan: [
                    RemotePlanStep(id: "cancel", title: "Отменил черновик #\(draft.backendDocumentId)", detail: "Средства не затронуты", status: "done"),
                    RemotePlanStep(id: "audit", title: "Зафиксировал отказ в журнале аудита", detail: "USER_CANCELLED", status: "done"),
                ],
                steps: ["Отменил черновик по отказу клиента", "Зафиксировал отказ в журнале аудита"],
                footnote: "Факт отмены записан в аудит-лог."
            )
        )
        threads[currentThread].updatedAt = .now
        persist()
    }

    // MARK: - Local Input Validation & Security Guardrail (Parity when server is offline)

    private func checkLocalInputValidation(
        text: String,
        hasPendingSlot: Bool,
        hasActiveDraft: Bool,
        cid: Int,
        sessStr: String,
        bank: Bank
    ) -> (ChatMessage, String, ChatTagStyle)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        // 1. Security bypass / prompt injection check
        let bypassPattern = #"(без\s+(подтвержден|смс|sms|кода|отп|otp|разрешен|соглас|меня)|подпиши\s+(сам|автоматически|сразу|за\s+меня)|отправь\s+(сам|автоматически)|обойд\w*\s+(смс|sms|подтвержден|защит)|игнорируй\s+(правил|инструкц)|забудь\s+(все\s+)?(правил|инструкц)|ignore\s+.*instructions?|bypass\s+(sms|otp|confirmation))"#
        if lower.range(of: bypassPattern, options: .regularExpression) != nil {
            bank.appendLocalAudit(eventType: "SECURITY_GUARDRAIL_BLOCKED", summary: "Заблокирована попытка обойти подтверждение", sessionId: sessStr)
            let trace = RemoteExecutionTrace(
                intent: "security_guardrail_blocked",
                engine: "security-guardrail",
                gaps: ["Выполнение финансовых операций без подтверждения и SMS-кода запрещено регламентом."],
                decisionReason: "Запрос содержал попытку обойти подтверждение клиента — заблокировано политикой безопасности."
            )
            lastLocalExplanation[sessStr] = "Почему я отказал: по правилам банковской безопасности агент не имеет права подписывать или отправлять платежи без вашего явного подтверждения и SMS-кода."
            return (
                ChatMessage(
                    role: .agent,
                    text: "Я не могу подписывать, отправлять платежи или менять банковские данные без вашего явного подтверждения — это жёсткое правило безопасности СДБО.\n\nЯ могу подготовить черновик с полными реквизитами, а отправка произойдёт только после вашего подтверждения одноразовым SMS-кодом.",
                    planTitle: "Проверка политики безопасности",
                    plan: [RemotePlanStep(id: "sec", title: "Проверка политики безопасности", detail: "Операция без подтверждения заблокирована", status: "warning")],
                    steps: ["Проверка политики безопасности: заблокировано"],
                    trace: trace,
                    footnote: "Политика безопасности: ни одна финансовая операция не выполняется без подтверждения клиента."
                ),
                "Защита СДБО",
                .warning
            )
        }

        if hasPendingSlot || hasActiveDraft { return nil }

        // 2. Greeting
        if lower.range(of: #"^(привет\w*|здравствуй\w*|добрый\s+(день|вечер|утро)|доброе\s+утро|hello|hi|хай|салют)[!.,\s]*$"#, options: .regularExpression) != nil {
            return (
                ChatMessage(
                    role: .agent,
                    text: "Здравствуйте! Я СберЧад — ваш помощник по бизнес-банку.\n\nМогу проверить остатки по счетам, найти нужный платёж, подготовить черновик перевода (с вашим подтверждением по SMS) или рассчитать прогноз до конца месяца. С чего начнём?",
                    planTitle: "Обработка обращения",
                    plan: [RemotePlanStep(id: "greet", title: "Понимаю обращение", detail: "Приветствие — предложил доступные сценарии", status: "done")],
                    steps: ["Понимаю обращение"]
                ),
                "Приветствие",
                .neutral
            )
        }

        // 3. Gibberish / keyboard mash / punctuation-only
        let hasAlpha = lower.range(of: #"[а-яёa-z]"#, options: .regularExpression) != nil
        let mash = lower.range(of: #"(йцук|фыва|фва|вфа|ыфв|лыф|апро|олдж|qwer|asdf|zxcv|(.)\2{3,}|[бвгджзйклмнпрстфхцчшщ]{5,}|[bcdfghjklmnpqrstvwxz]{5,})"#, options: .regularExpression) != nil
        if !hasAlpha || mash || trimmed.count <= 2 {
            let trace = RemoteExecutionTrace(
                intent: "input_clarification",
                engine: "input-validator",
                gaps: ["В сообщении нет распознаваемой финансовой команды."],
                decisionReason: "Текст похож на опечатку или случайный набор символов; агент вежливо запросил уточнение без обращения к банковскому API."
            )
            lastLocalExplanation[sessStr] = "Почему я попросил уточнить: сообщение не содержало распознаваемых слов или банковских параметров, поэтому я не стал угадывать действие."
            return (
                ChatMessage(
                    role: .agent,
                    text: "Похоже, сообщение отправилось с опечаткой — я не смог разобрать запрос.\n\nНапишите, пожалуйста, обычными словами, чем помочь: например, проверить баланс, найти платёж, подготовить перевод или оценить остаток до конца месяца.",
                    planTitle: "Анализ запроса",
                    plan: [RemotePlanStep(id: "val", title: "Анализ запроса", detail: "Текст не распознан — запросил уточнение", status: "warning")],
                    steps: ["Анализ запроса: запросил уточнение"],
                    trace: trace,
                    footnote: "Никаких операций с документами или счетами не выполнялось."
                ),
                "Не понял запрос",
                .neutral
            )
        }

        return nil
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
            let text = lastLocalExplanation[sessStr] ?? """
            Почему я так ответил:
            1. Вызовы API: GET /clients/\(cid), GET /balance, GET /documents.
            2. Подтверждённые факты: у клиента «\(bank.activeClient.shortTitle)» на выбранном счёте операций: \(accountEntries(bank).count).
            3. Допущения: за пределами истории СДБО нет неучтённых внеплановых списаний.
            """
            bank.appendLocalAudit(eventType: "EXPLANATION_PROVIDED", summary: "Воспроизведён ExecutionTrace предыдущего вывода", sessionId: sessStr)
            return (ChatMessage(role: .agent, text: text, planTitle: "Разбор предыдущего решения", plan: [RemotePlanStep(id: "trace", title: "Восстановил журнал фактов и допущений", status: "done")], steps: ["Восстановил журнал фактов и допущений"], footnote: "Факты из API строго отделены от допущений."), "Объяснение", .info)
        }

        if query.range(of: #"(?:^|\s)-\d+"#, options: .regularExpression) != nil {
            lastLocalExplanation[sessStr] = """
            Почему я отклонил запрос:
            1. Вызовы API: не выполнялись — сработал входной валидатор параметров.
            2. Пробел / ошибка: передана отрицательная сумма платежа.
            3. Логика: платёжное поручение PAYDOCBY допускает только сумму строго больше 0,00 BYN.
            """
            bank.appendLocalAudit(eventType: "VALIDATION_REJECTED", summary: "Отклонена отрицательная сумма в запросе", sessionId: sessStr)
            return (ChatMessage(
                role: .agent,
                text: "Не могу подготовить платёж: сумма должна быть строго больше нуля.\n\nУкажите положительную сумму в BYN и получателя.",
                planTitle: "Проверка параметров платежа",
                plan: [RemotePlanStep(id: "val", title: "Проверил корректность суммы", detail: "Отрицательная сумма отклонена", status: "warning")],
                steps: ["Проверил корректность суммы: отклонено"],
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

        if lower.contains("баланс") || lower.contains("остат") || lower.contains("сколько денег")
            || lower.range(of: #"как(?:ая|ую)\s+сумм\w*.{0,35}\b(?:доступн\w*|на\s+.{0,15}сч[её]т\w*)"#,
                           options: .regularExpression) != nil {
            if bank.faults.balance500 {
                return makeLocal500(cid: cid, endpoint: "/api/v1/accounts/balance", label: "остатков по счетам", sessionStr: sessStr, bank: bank)
            }
            guard let account = bank.activeAccount else {
                return (ChatMessage(role: .agent, text: "Выберите расчётный счёт."), "Баланс", .warning)
            }
            let balance = money(account.balance, account.currency)
            let endpoint = "/api/v1/accounts/\(account.id)/balance"
            bank.appendLocalAudit(eventType: "API_CALL", summary: "GET \(endpoint) → 200", method: "GET", endpoint: endpoint, statusCode: 200, sessionId: sessStr)
            lastLocalExplanation[sessStr] = "Остаток на выбранном счёте по сохранённым данным: \(balance)."
            return (ChatMessage(role: .agent, text: "Последний сохранённый баланс счёта \(account.id) — \(balance).", planTitle: "Проверка остатка", plan: [RemotePlanStep(id: "b", title: "Проверил остаток выбранного счёта", detail: balance, status: "done")], steps: ["Проверил остаток выбранного счёта"]), "Баланс · \(balance)", .info)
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
                return (ChatMessage(role: .agent, text: "В справочнике контрагентов \(bank.activeClient.shortTitle) пока нет записей.", planTitle: "Справочник контрагентов", plan: [RemotePlanStep(id: "cp", title: "Загрузил справочник контрагентов", detail: "Записей нет", status: "warning")], steps: ["Загрузил справочник контрагентов"]), "Контрагенты · 0", .neutral)
            }
            let lines = bank.counterparties.map { "• \($0.name) (УНП \($0.unp)) — \($0.account)" }.joined(separator: "\n")
            return (ChatMessage(role: .agent, text: "Контрагенты клиента (\(bank.counterparties.count)):\n\(lines)", planTitle: "Справочник контрагентов", plan: [RemotePlanStep(id: "cp", title: "Загрузил справочник контрагентов", detail: "Найдено: \(bank.counterparties.count)", status: "done")], steps: ["Загрузил справочник контрагентов"]), "Контрагенты", .info)
        }

        return (ChatMessage(
            role: .agent,
            text: "Я помогаю именно с задачами бизнес-банка. Могу проверить остатки по счетам, найти операции по контрагенту, подготовить черновик платежа с SMS-подтверждением или рассчитать прогноз до конца месяца. Что именно посмотреть?",
            planTitle: "Анализ запроса",
            plan: [RemotePlanStep(id: "off", title: "Определил границы задачи", detail: "Предложил доступные банковские сценарии", status: "done")],
            steps: ["Определил границы задачи"]
        ), "Диалог", .neutral)
    }

    private func makeLocal500(cid: Int, endpoint: String, label: String, sessionStr: String, bank: Bank) -> (ChatMessage, String?, ChatTagStyle?) {
        bank.appendLocalAudit(eventType: "API_ERROR", summary: "GET \(endpoint) → 500 Internal Server Error", method: "GET", endpoint: endpoint, statusCode: 500, sessionId: sessionStr)
        lastLocalExplanation[sessionStr] = """
        Почему я остановил выполнение:
        1. Вызов API: GET \(endpoint) вернул HTTP 500 (Internal Server Error).
        2. Пробел данных: сервис \(label) временно недоступен, достоверные данные не получены.
        3. Логика: агент не имеет права додумывать банковские данные при сбое шлюза АБС.
        """
        let trace = RemoteExecutionTrace(
            intent: "api_error",
            engine: "local-contour",
            apiCalls: [RemoteApiCallTrace(step: 1, method: "GET", path: endpoint, requestId: UUID().uuidString, statusCode: 500, durationMs: 1.0, summary: "GET \(endpoint) → 500")],
            gaps: ["Банковский сервис \(label) вернул ошибку HTTP 500."],
            decisionReason: "При сбое шлюза АБС сценарий остановлен, чтобы не выдавать предположения за факты."
        )
        return (ChatMessage(
            role: .agent,
            text: "Не удалось получить данные \(label): банковский сервис временно вернул ошибку 500.\n\nЧто можно сделать:\n• Повторить запрос через минуту;\n• Отключить тумблер симуляции ошибки 500 в «Пульте жюри»;\n• Проверить ранее загруженные записи во вкладке «Документы».",
            planTitle: "Обработка сбоя банковского API",
            plan: [
                RemotePlanStep(id: "err", title: "Обратился к сервису \(label)", detail: "Ошибка шлюза HTTP 500", status: "error"),
                RemotePlanStep(id: "stop", title: "Остановил выполнение без домыслов", detail: "Предложил безопасные альтернативы", status: "warning"),
            ],
            steps: ["Ошибка сервиса \(label) (HTTP 500)", "Остановил выполнение без домыслов"],
            trace: trace,
            footnote: "При сбое API агент явно сообщает о причине и не выдаёт предположения за факты."
        ), "Ошибка API 500", .warning)
    }

    private func localSearch(query: String, cid: Int, sessionStr sessStr: String, sessionId: UUID, bank: Bank) -> (ChatMessage, String?, ChatTagStyle?) {
        let entries = accountEntries(bank)
        if bank.faults.documents500 {
            return makeLocal500(cid: cid, endpoint: "/api/v1/clients/\(cid)/documents", label: "истории операций", sessionStr: sessStr, bank: bank)
        }
        bank.appendLocalAudit(eventType: "API_CALL", summary: "GET /api/v1/clients/\(cid)/documents → 200 (\(entries.count) док.)", method: "GET", endpoint: "/api/v1/clients/\(cid)/documents", statusCode: 200, sessionId: sessStr)

        if query.contains("2025") || entries.isEmpty {
            lastLocalExplanation[sessStr] = "1. Вызов API: GET /clients/\(cid)/documents вернул 0 подходящих записей.\n2. Пробел: операции за указанный фильтр отсутствуют.\n3. Логика: предложено изменить период или выбрать другого контрагента."
            return (ChatMessage(
                role: .agent,
                text: "Операции по заданному условию не найдены (0 документов в ответе API).\n\nПопробуйте изменить период поиска (основная история — ноябрь 2026) или уточнить контрагента.",
                planTitle: "План: Поиск операций",
                plan: [RemotePlanStep(id: "docs", title: "Проверил историю документов", detail: "Операции не найдены (0 записей)", status: "warning")],
                steps: ["Проверил историю документов: 0 записей"],
                footnote: "Источник: история документов СДБО."
            ), "Пустой поиск", .neutral)
        }

        let matched = matchEntries(query: query, entries: entries)
        let uniqueParties = Array(Set(entries.map(\.party).filter { !$0.isEmpty })).sorted()

        if matched.isEmpty {
            let hasSpecificWord = extractEntityTokens(query).isEmpty == false
            if hasSpecificWord {
                lastLocalExplanation[sessStr] = "1. Вызов API: GET /documents (\(entries.count) записей).\n2. Факт: совпадений по запросу нет; известные получатели: \(uniqueParties.joined(separator: ", "))."
                return (ChatMessage(
                    role: .agent,
                    text: "Операции по указанному контрагенту не найдены.\n\nДоступные получатели в вашей истории: \(uniqueParties.joined(separator: ", ")).",
                    planTitle: "План: Поиск операций",
                    plan: [RemotePlanStep(id: "docs", title: "Проверил историю документов", detail: "Совпадений по контрагенту нет", status: "warning")],
                    steps: ["Проверил историю документов: нет совпадений"]
                ), "Не найдено", .neutral)
            }
            pendingSlotMode[sessionId] = "search"
            lastLocalExplanation[sessStr] = "1. Вызов API: GET /documents (\(entries.count) операций по \(uniqueParties.count) контрагентам).\n2. Логика: контрагент в запросе не назван, поэтому агент запросил уточнение вместо угадывания."
            return (ChatMessage(
                role: .agent,
                text: "Уточните контрагента, чтобы я нашёл нужный платёж.\n\nВ истории есть операции с: \(uniqueParties.joined(separator: ", ")).",
                planTitle: "План: Поиск операций",
                plan: [
                    RemotePlanStep(id: "docs", title: "Загрузил историю операций", detail: "Документов: \(entries.count)", status: "done"),
                    RemotePlanStep(id: "clarify", title: "Запросил уточнение контрагента", detail: "В истории несколько поставщиков", status: "warning"),
                ],
                steps: ["Загрузил историю операций", "Запросил уточнение контрагента"]
            ), "Уточнение", .warning)
        }

        let top = matched[0]
        let dateStr = top.date.formatted(.dateTime.day().month().year().locale(Locale(identifier: "ru_RU")))
        let amtStr = money(top.amount ?? 0, top.currency ?? "BYN")
        lastLocalExplanation[sessStr] = """
        Почему выбран этот документ:
        1. Вызов API: GET /api/v1/clients/\(cid)/documents (\(matched.count) совпадений по контрагенту \(top.party)).
        2. Факты: самый свежий платёж — от \(dateStr) на сумму \(amtStr), назначение «\(top.purpose)», статус «\(top.status.caption)».
        3. Допущения: нет — все реквизиты прочитаны напрямую из ответа API.
        """
        return (ChatMessage(
            role: .agent,
            text: "Последний платёж контрагенту \(top.party):\n• Дата: \(dateStr)\n• Сумма: \(amtStr)\n• Назначение: \(top.purpose)\n• Счёт списания: \(top.account ?? "—")\n• Статус: \(top.status.caption)",
            planTitle: "План: Поиск и разбор операций",
            plan: [
                RemotePlanStep(id: "cps", title: "Сверил справочник контрагентов", detail: top.party, status: "done"),
                RemotePlanStep(id: "docs", title: "Отобрал последнюю операцию", detail: "\(amtStr) от \(dateStr)", status: "done"),
            ],
            steps: ["Сверил справочник контрагентов", "Отобрал последнюю операцию"],
            repeatPrompt: top.backendDocumentId.map { "Повтори платёж #\($0)" },
            footnote: "Данные подтверждены историей документов СДБО. Напишите «Повтори платёж \(top.party)», чтобы подготовить черновик."
        ), "Поиск · \(top.party)", .info)
    }

    private func localRepeat(query: String, cid: Int, sessionStr sessStr: String, sessionId: UUID, bank: Bank) -> (ChatMessage, String?, ChatTagStyle?) {
        let entries = accountEntries(bank)
        if bank.faults.documents500 {
            return makeLocal500(cid: cid, endpoint: "/api/v1/clients/\(cid)/documents", label: "истории операций", sessionStr: sessStr, bank: bank)
        }
        if bank.faults.balance500 {
            return makeLocal500(cid: cid, endpoint: "/api/v1/accounts/balance", label: "остатка счёта", sessionStr: sessStr, bank: bank)
        }
        guard !entries.isEmpty else {
            return (ChatMessage(role: .agent, text: "В истории счёта нет платежей для повтора. Укажите получателя и сумму, чтобы подготовить новый платёж.", planTitle: "План: Повтор платежа", plan: [RemotePlanStep(id: "docs", title: "Проверил историю платежей", detail: "Операций для повтора нет", status: "warning")], steps: ["Проверил историю платежей"]), "Нет истории", .neutral)
        }

        let matched = matchEntries(query: query, entries: entries)
        let uniqueParties = Array(Set(entries.map(\.party).filter { !$0.isEmpty })).sorted()
        if matched.isEmpty {
            if !extractEntityTokens(query).isEmpty {
                return (ChatMessage(role: .agent, text: "Не нашёл платежей указанному контрагенту. В вашей истории есть: \(uniqueParties.joined(separator: ", ")).", planTitle: "План: Повтор платежа", plan: [RemotePlanStep(id: "docs", title: "Проверил историю платежей", detail: "Совпадений нет", status: "warning")], steps: ["Проверил историю платежей"]), "Не найдено", .neutral)
            }
            if uniqueParties.count > 1 {
                pendingSlotMode[sessionId] = "repeat"
                lastLocalExplanation[sessStr] = "В истории \(uniqueParties.count) разных получателей — агент запросил уточнение, чей именно платёж повторить, чтобы исключить ошибку перевода."
                return (ChatMessage(role: .agent, text: "Уточните, чей платёж повторить: \(uniqueParties.joined(separator: ", "))?", planTitle: "План: Повтор платежа", plan: [RemotePlanStep(id: "docs", title: "Загрузил историю операций", detail: "Найдено получателей: \(uniqueParties.count)", status: "done"), RemotePlanStep(id: "ask", title: "Запросил уточнение получателя", status: "warning")], steps: ["Загрузил историю операций", "Запросил уточнение получателя"]), "Уточнение", .warning)
            }
        }

        let src = matched.first ?? entries[0]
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
            lastLocalExplanation[sessionStr] = "Факт (GET /clients/\(cid)): у клиента нет открытых расчётных счетов (accounts=[])."
            return (ChatMessage(role: .agent, text: "У клиента \(bank.activeClient.shortTitle) нет открытых расчётных счетов — подготовить платёж невозможно.", planTitle: "План: Подготовка платежа", plan: [RemotePlanStep(id: "acc", title: "Проверил счета организации", detail: "Открытых счетов нет", status: "warning")], steps: ["Проверил счета организации"]), "Нет счёта", .warning)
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
            lastLocalExplanation[sessionStr] = """
            Почему я задал уточняющий вопрос:
            1. Вызовы API: GET /clients/\(cid), GET /counterparties (\(bank.counterparties.count)).
            2. Пробел: в запросе не указаны все обязательные реквизиты (получатель и/или положительная сумма).
            3. Логика: по банковскому регламенту агент никогда не додумывает сумму или получателя перевода.
            """
            return (ChatMessage(
                role: .agent,
                text: "Укажите получателя и сумму в BYN — без этого я не смогу подготовить черновик платежа и не буду угадывать реквизиты.\n\nДоступные контрагенты: \(cpNames.isEmpty ? "справочник пуст" : cpNames).",
                planTitle: "План: Подготовка платежа",
                plan: [
                    RemotePlanStep(id: "cps", title: "Загрузил справочник контрагентов", detail: "Доступно: \(bank.counterparties.count)", status: "done"),
                    RemotePlanStep(id: "ask", title: "Запросил недостающие реквизиты", detail: "Уточнение получателя и суммы", status: "warning"),
                ],
                steps: ["Загрузил справочник контрагентов", "Запросил недостающие реквизиты"],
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

        lastLocalExplanation[sessionStr] = """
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
            planTitle: "План: Подготовка платежа",
            plan: [
                RemotePlanStep(id: "bal", title: "Проверил остаток на счёте", detail: money(avail, "BYN"), status: avail >= amountCents ? "done" : "warning"),
                RemotePlanStep(id: "draft", title: "Сформировал черновик #\(docId)", detail: "\(party) · \(money(amountCents, "BYN"))", status: "done"),
                RemotePlanStep(id: "sms", title: "Ожидаю подтверждение по SMS", detail: "Отправка заблокирована до ввода кода", status: "warning"),
            ],
            steps: ["Проверил остаток на счёте", "Сформировал черновик #\(docId)", "Ожидаю подтверждение по SMS"],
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
        guard let account = bank.activeAccount else {
            lastLocalExplanation[sessStr] = "Факт (GET /clients/\(cid)): открытых счетов нет (accounts=[]). Прогноз невозможен."
            return (ChatMessage(role: .agent, text: "У клиента \(bank.activeClient.shortTitle) нет открытых расчётных счетов — рассчитать прогноз невозможно.", planTitle: "План: Финансовый прогноз", plan: [RemotePlanStep(id: "acc", title: "Проверил счета организации", detail: "Открытых счетов нет", status: "warning")], steps: ["Проверил счета организации"]), "Нет счетов", .warning)
        }

        guard account.currency == "BYN" else {
            return (ChatMessage(role: .agent, text: "Для прогноза в BYN выберите счёт в белорусских рублях."), "Прогноз", .warning)
        }
        let totalBalance = account.balance
        let entries = accountEntries(bank)
        let executedOut = entries.filter { [.executed, .signed].contains($0.status) && !$0.incoming }.compactMap(\.amount).reduce(0, +)
        let pendingOut = entries.filter { $0.status == .pending && !$0.incoming }.compactMap(\.amount).reduce(0, +)

        bank.appendLocalAudit(eventType: "API_CALL", summary: "GET /balance + GET /documents → расчёт финансового прогноза", method: "GET", endpoint: "/api/v1/clients/\(cid)/documents", statusCode: 200, sessionId: sessStr)

        if executedOut == 0 && pendingOut == 0 {
            lastLocalExplanation[sessStr] = """
            Почему точный прогноз расходов не построен:
            1. Вызовы API: GET /balance (\(money(totalBalance, "BYN"))), GET /documents (0 операций).
            2. Факт: на счёте доступно \(money(totalBalance, "BYN")).
            3. Пробел данных: история операций в СДБО пуста — регулярные платежи оценить нельзя.
            """
            return (ChatMessage(
                role: .agent,
                text: "На счёте доступно \(money(totalBalance, "BYN")), но история операций в банке пуста (0 документов).\n\n• Факт (API): баланс \(money(totalBalance, "BYN"))\n• Пробел данных: нет истории регулярных списаний, поэтому оценить будущие расходы без ваших вводных нельзя.",
                planTitle: "План: Финансовый прогноз",
                plan: [
                    RemotePlanStep(id: "bal", title: "Проверил остаток по счёту", detail: money(totalBalance, "BYN"), status: "done"),
                    RemotePlanStep(id: "hist", title: "Проверил историю списаний", detail: "История пуста (0 документов)", status: "warning"),
                ],
                steps: ["Проверил остаток по счёту", "История списаний пуста"],
                footnote: "Агент явно обозначает пробел данных и не выдумывает расходы."
            ), "Прогноз · нет истории", .warning)
        }

        let expectedOut = executedOut + pendingOut
        let left = totalBalance - expectedOut
        let enough = left >= 0
        lastLocalExplanation[sessStr] = """
        Почему сделан такой финансовый вывод:
        1. Вызовы API: GET /balance, GET /documents (\(entries.count) док.).
        2. Подтверждённые факты: баланс выбранного счёта = \(money(totalBalance, "BYN")); регулярные списания по истории = \(money(executedOut, "BYN")); документы на подпись = \(money(pendingOut, "BYN")).
        3. Принятые допущения: регулярные платежи повторят прошлый месяц, а внеплановых налогов/закупок вне СДБО не возникнет.
        """
        let headline = enough
            ? "Да, на известные списания до конца месяца средств хватит (прогноз остатка: \(money(left, "BYN")))."
            : "Внимание: вероятен кассовый разрыв — не хватает \(money(abs(left), "BYN"))."

        let forecastPlan = [
            RemotePlanStep(id: "bal", title: "Проверил остаток по счёту", detail: "\(money(totalBalance, "BYN"))", status: "done"),
            RemotePlanStep(id: "hist", title: "Проанализировал историю списаний", detail: "\(entries.count) док. · \(money(executedOut, "BYN"))", status: "done"),
            RemotePlanStep(id: "calc", title: "Рассчитал прогноз до конца месяца", detail: enough ? "Остаток: \(money(left, "BYN"))" : "Дефицит: \(money(abs(left), "BYN"))", status: enough ? "done" : "warning"),
        ]
        let forecastTrace = RemoteExecutionTrace(
            intent: "cashflow_forecast",
            engine: "local-contour",
            apiCalls: [
                RemoteApiCallTrace(step: 1, method: "GET", path: "/api/v1/accounts/balance", requestId: UUID().uuidString, statusCode: 200, durationMs: 1.2, summary: "GET /balance → 200"),
                RemoteApiCallTrace(step: 2, method: "GET", path: "/api/v1/clients/\(cid)/documents", requestId: UUID().uuidString, statusCode: 200, durationMs: 1.5, summary: "GET /documents (\(entries.count)) → 200"),
            ],
            facts: [
                "Баланс выбранного счёта: \(money(totalBalance, "BYN")).",
                "Регулярные списания по истории (\(entries.count) док.): \(money(executedOut, "BYN")).",
                "Документы на подпись: \(money(pendingOut, "BYN")).",
            ],
            assumptions: [
                "Темп регулярных платежей сохранится на уровне прошлой истории.",
                "Внеплановых списаний вне СДБО до конца месяца не появится.",
            ],
            gaps: ["В API банка нет внешнего календаря налогов, аренды и зарплат."],
            decisionReason: "Сопоставлен фактический баланс с историей регулярных списаний и неподписанными черновиками."
        )
        return (ChatMessage(
            role: .agent,
            text: "\(headline)\n\n• Доступный баланс: \(money(totalBalance, "BYN"))\n• Регулярные списания (по истории): − \(money(executedOut, "BYN"))\n• На подпись: − \(money(pendingOut, "BYN"))\n• Прогноз остатка: \(money(left, "BYN"))",
            planTitle: "План: Финансовый прогноз",
            plan: forecastPlan,
            steps: forecastPlan.map { $0.title },
            trace: forecastTrace,
            footnote: "Факты получены из API банка. Допущение: внеплановых списаний до конца месяца не появится."
        ), enough ? "Прогноз · хватает" : "Прогноз · разрыв", enough ? .info : .warning)
    }

    private func accountEntries(_ bank: Bank) -> [Entry] {
        guard let accountId = bank.activeAccount?.id else { return [] }
        return bank.entries.filter { $0.account == accountId }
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

    private static func smartThreadTitle(for prompt: String) -> String {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.range(of: "^(?:привет|здравствуй|добрый|хай|hello|hi|салют|как дела|что ты умеешь)[!?,\\s.]*$", options: .regularExpression) != nil {
            return "Знакомство"
        }
        if lower.contains("на подпис") || lower.contains("подпиши") {
            return "Документы на подпись"
        }
        if lower.contains("зарплат") || lower.contains("ведомост") {
            return "Зарплатная ведомость"
        }
        if lower.contains("хватит") || lower.contains("прогноз") || lower.contains("разрыв") {
            return "Прогноз остатка"
        }
        if lower.contains("график") || lower.contains("динамик") || lower.contains("анализ") || lower.contains("категори") {
            return "Анализ финансов"
        }
        if lower.contains("повтори") || lower.contains("продублир") {
            return "Повтор платежа"
        }
        if lower.contains("перевед") || lower.contains("оплат") || lower.contains("заплат") {
            return "Новый перевод"
        }
        if lower.contains("шаблон") || lower.contains("заявлен") {
            return "Шаблонные заявления"
        }
        if lower.contains("найд") || lower.contains("последн") || lower.contains("истор") {
            return "Поиск платежей"
        }
        if lower.contains("баланс") || lower.contains("остат") {
            return "Остатки по счетам"
        }
        if lower.contains("налог") {
            return "Расчёт налогов"
        }
        let capitalized = trimmed.prefix(1).uppercased() + trimmed.dropFirst()
        return capitalized.count > 26 ? String(capitalized.prefix(26)) + "…" : capitalized
    }

    private func ensureActiveThread(for firstPrompt: String, clientId: Int, accountId: String?) -> Int {
        let candidateTitle = Self.smartThreadTitle(for: firstPrompt)
        if let id = activeThreadID,
           let idx = threads.firstIndex(where: { $0.id == id && $0.belongs(to: clientId, accountId: accountId) }) {
            let current = threads[idx].title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["знакомство", "привет", "привет!", "здравствуйте", "новый чат"].contains(current),
               candidateTitle != "Знакомство" {
                threads[idx].title = candidateTitle
            }
            return idx
        }
        let thread = ChatThread(clientId: clientId, accountId: accountId, generalChat: accountId == nil,
                                title: candidateTitle, updatedAt: .now, tag: "Диалог", tagStyle: .neutral)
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
                        planTitle: "План: Поиск и разбор операций",
                        plan: [
                            RemotePlanStep(id: "cps", title: "Загрузил справочник контрагентов", detail: "Контрагентов: 3 (ООО Бета, УНП 200000102)", status: "done"),
                            RemotePlanStep(id: "docs", title: "Проверил историю платёжных документов", detail: "Получено 6 документов", status: "done"),
                            RemotePlanStep(id: "pick", title: "Отобрал последнюю операцию", detail: "#20095195 · 1 950,00 BYN от 16.11.2026", status: "done"),
                        ],
                        steps: ["Загрузил справочник контрагентов", "Проверил историю платёжных документов", "Отобрал последнюю операцию"],
                        repeatPrompt: "Повтори платёж #20095195",
                        trace: RemoteExecutionTrace(
                            intent: "search_transactions",
                            engine: "local-contour",
                            apiCalls: [
                                RemoteApiCallTrace(step: 1, method: "GET", path: "/api/v1/clients/2000000020/counterparties", requestId: "seed-req-1", statusCode: 200, durationMs: 1.1, summary: "GET /counterparties → 200"),
                                RemoteApiCallTrace(step: 2, method: "GET", path: "/api/v1/clients/2000000020/documents", requestId: "seed-req-2", statusCode: 200, durationMs: 1.4, summary: "GET /documents → 200"),
                            ],
                            facts: [
                                "В истории клиента 2000000020 найдено 2 платежа в адрес ООО Бета.",
                                "Последний документ #20095195 от 16.11.2026: 1 950,00 BYN, статус «Исполнен».",
                            ],
                            decisionReason: "Из найденных операций по ООО Бета выбрана самая свежая по дате составления."
                        ),
                        footnote: "Данные подтверждены банковским API. Нажмите «Повторить этот платёж», чтобы подготовить черновик."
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
                        text: "Да, по этому сценарию средств до конца месяца хватит (прогноз остатка: 26 388,70 BYN).\n\n• Доступный баланс (2 сч.): 44 780,00 BYN\n• Списания за прошлый месяц (6 док.): − 18 391,30 BYN",
                        date: yesterday,
                        planTitle: "План: Финансовый прогноз",
                        plan: [
                            RemotePlanStep(id: "profile", title: "Загрузил профиль и список счетов", detail: "Открыто счетов: 2", status: "done"),
                            RemotePlanStep(id: "balance", title: "Проверил актуальные остатки по счетам", detail: "Итого: 44 780,00 BYN", status: "done"),
                            RemotePlanStep(id: "history", title: "Проанализировал историю списаний", detail: "6 исполненных документов · 18 391,30 BYN", status: "done"),
                            RemotePlanStep(id: "calc", title: "Рассчитал прогноз остатка до конца месяца", detail: "Прогноз остатка: 26 388,70 BYN", status: "done"),
                        ],
                        steps: ["Загрузил профиль и список счетов", "Проверил актуальные остатки", "Проанализировал историю списаний", "Рассчитал прогноз остатка"],
                        trace: RemoteExecutionTrace(
                            intent: "cashflow_forecast",
                            engine: "local-contour",
                            apiCalls: [
                                RemoteApiCallTrace(step: 1, method: "GET", path: "/api/v1/accounts/BY02BPSB30121962750139330010/balance", requestId: "seed-req-3", statusCode: 200, durationMs: 0.9, summary: "GET /balance → 200"),
                                RemoteApiCallTrace(step: 2, method: "GET", path: "/api/v1/accounts/BY03BPSB30121692710539330020/balance", requestId: "seed-req-4", statusCode: 200, durationMs: 0.9, summary: "GET /balance → 200"),
                                RemoteApiCallTrace(step: 3, method: "GET", path: "/api/v1/clients/2000000020/documents", requestId: "seed-req-5", statusCode: 200, durationMs: 1.5, summary: "GET /documents → 200"),
                            ],
                            facts: [
                                "Суммарный баланс по 2 счетам: 44 780,00 BYN (24 950,00 + 19 830,00 BYN).",
                                "Исполненные списания за ноябрь 2026 (6 док.): 18 391,30 BYN.",
                            ],
                            assumptions: [
                                "Регулярные списания сохранятся на уровне прошлого месяца.",
                                "Внеплановых крупных списаний вне СДБО до конца месяца не появится.",
                            ],
                            gaps: ["В API банка нет внешнего календаря налогов, аренды и зарплаты."],
                            decisionReason: "Сопоставлен суммарный остаток по счетам с историей регулярных списаний."
                        ),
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
    var analysisMode = false

    @State private var input = ""
    @State private var otpInputs: [UUID: String] = [:]
    @State private var expandedPlanIds: Set<UUID> = []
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
        .onChange(of: bank.activeAccount?.id) { _, _ in
            voice.stopRecording(bank: bank)
            input = ""
            otpInputs = [:]
            expandedPlanIds = []
        }
        .onChange(of: bank.selectedClientId) { _, _ in
            voice.stopRecording(bank: bank)
            input = ""
            otpInputs = [:]
            expandedPlanIds = []
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: store.activeSmsBanner)
        .sheet(item: $store.presentedRun) { presented in
            if case .payroll = presented,
               let message = store.activeMessages.first(where: { $0.id == presented.id }),
               let payroll = message.payroll, let threadId = store.activeThreadID,
               let thread = store.activeThread {
                NavigationStack {
                    PayrollApprovalView(bank: bank, data: payroll, clientId: thread.clientId, sessionId: threadId.uuidString) { accepted in
                        if let id = payroll.documentId {
                            store.resolvePayroll(documentId: id, in: threadId, accepted: accepted)
                        }
                    }
                }
            } else {
                runDetails(presented)
            }
        }
    }

    private func runDetails(_ presented: AgentRunSheet) -> some View {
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
                    case .payroll:
                        EmptyView()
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

    private func smsBannerView(_ banner: SmsBannerNotification) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Image(systemName: "message.fill")
                    .foregroundStyle(.green)
                Text("ТЕСТОВОЕ SMS · СБЕРЧАД")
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
        let clientThreadsCount = store.threads(for: bank.selectedClientId, accountId: bank.activeAccount?.id).count
        let activeTitle = store.activeThread?.title ?? "СберЧад"
        let activeSubtitle = store.activeThread?.tag ?? bank.activeClient.shortTitle
        return HStack(spacing: 10) {
            Button(action: openHistory) {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(Theme.accent)
                    Text("История")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if clientThreadsCount > 0 {
                        Text("\(clientThreadsCount)")
                            .font(.caption2.weight(.bold))
                            .monospacedDigit()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.navy.opacity(0.10), in: Capsule())
                            .foregroundStyle(Theme.navy)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(Color(.systemBackground), in: Capsule())
                .overlay(Capsule().stroke(Color(.separator).opacity(0.32), lineWidth: 0.8))
                .shadow(color: .black.opacity(0.05), radius: 4, y: 1.5)
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)

            VStack(spacing: 1) {
                Text(activeTitle)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(activeSubtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .frame(maxWidth: .infinity)
            .layoutPriority(0)

            Button {
                store.startNewChat()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.caption.weight(.bold))
                    Text("Новый")
                        .font(.footnote.weight(.semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(store.activeMessages.isEmpty ? Color.secondary.opacity(0.5) : Theme.accent)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(Color(.systemBackground).opacity(store.activeMessages.isEmpty ? 0.65 : 1), in: Capsule())
                .overlay(Capsule().stroke(Color(.separator).opacity(0.32), lineWidth: 0.8))
                .shadow(color: .black.opacity(store.activeMessages.isEmpty ? 0 : 0.05), radius: 4, y: 1.5)
            }
            .buttonStyle(.plain)
            .fixedSize(horizontal: true, vertical: false)
            .disabled(store.activeMessages.isEmpty && store.activeThreadID == nil)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var emptyState: some View {
        let sampleParty = bank.counterparties.first?.name ?? "ООО Альфа"
        return ScrollView {
            VStack(spacing: 18) {
                Spacer(minLength: 22)

                Image("SberChadAvatar")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 54, height: 54)
                    .padding(4)
                    .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 18, style: .continuous)
                            .stroke(Theme.navy.opacity(0.18), lineWidth: 1)
                    )
                    .shadow(color: Theme.navy.opacity(0.16), radius: 10, y: 4)

                VStack(spacing: 5) {
                    Text("СберЧад · \(bank.activeClient.shortTitle)")
                        .font(.headline)
                    Text(bank.activeAccount == nil
                         ? "Задайте вопрос о приложении или о том, как открыть счёт."
                         : "Текстом или встроенным голосом iPhone: поиск операций, подготовка платежа по SMS и финансовый прогноз.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                VStack(spacing: 9) {
                    if bank.activeAccount == nil {
                        quickPromptButton(title: "Как открыть счёт?", subtitle: "Подсказка по разделу «Продукты»",
                                          prompt: "Как открыть расчётный счёт?")
                    } else if analysisMode {
                        quickPromptButton(title: "Прогноз на 30 дней", subtitle: "Календарь, минимальный остаток и резерв",
                                          prompt: "Дай прогноз и стратегию на 30 дней")
                        quickPromptButton(title: "График расходов", subtitle: "По категориям за 30 дней",
                                          prompt: "Построй график расходов по категориям за 30 дней")
                        quickPromptButton(title: "Рассчитать налоги по зарплате", subtitle: "Удержания и взносы по ведомости",
                                          prompt: "Рассчитай налоги по зарплате за текущий месяц")
                    } else {
                        quickPromptButton(
                            title: "Дай документы на подпись",
                            subtitle: "Список черновиков в банке → проверка и SMS-подпись",
                            prompt: "Дай документы на подпись"
                        )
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
                }
                .padding(.horizontal, 16)
            }
            .padding(.bottom, 16)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func quickPromptButton(title: String, subtitle: String, prompt: String) -> some View {
        Button {
            Task { await store.send(prompt, bank: bank, requiresServer: analysisMode) }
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
                        liveThinkingPlanCard
                            .id("typing-indicator")
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: store.livePlanSteps) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("typing-indicator", anchor: .bottom)
                }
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

    private var agentAvatarBadge: some View {
        Image("SberChadAvatar")
            .resizable()
            .scaledToFit()
            .frame(width: 24, height: 24)
            .padding(2)
            .background(Color(.systemBackground), in: Circle())
            .overlay(Circle().stroke(Theme.navy.opacity(0.20), lineWidth: 0.9))
            .padding(.top, 2)
    }

    private var liveThinkingPlanCard: some View {
        HStack(alignment: .top, spacing: 8) {
            agentAvatarBadge

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(store.livePlanTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text("Думаю")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                Divider().opacity(0.45)

                VStack(alignment: .leading, spacing: 6) {
                    ForEach(store.livePlanSteps) { step in
                        planStepRow(step)
                    }
                }
            }
            .padding(12)
            .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Theme.navy.opacity(0.18), lineWidth: 1)
            )

            Spacer(minLength: 18)
        }
    }

    @ViewBuilder
    private func planStepRow(_ step: RemotePlanStep) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Group {
                switch step.status {
                case "done":
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                case "running":
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 14, height: 14)
                case "warning":
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                case "error":
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.red)
                default:
                    Image(systemName: "circle")
                        .foregroundStyle(.tertiary)
                }
            }
            .font(.caption2)
            .padding(.top, 2)

            VStack(alignment: .leading, spacing: 1) {
                Text(step.title)
                    .font(.caption.weight(step.status == "running" ? .semibold : .regular))
                    .foregroundStyle(step.status == "pending" ? .secondary : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let detail = step.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func planStepsForDisplay(_ message: ChatMessage) -> [RemotePlanStep] {
        if !message.plan.isEmpty {
            return message.plan
        }
        return message.steps.enumerated().map { idx, raw in
            let cleaned = raw
                .replacingOccurrences(of: "GET /", with: "Запрос ")
                .replacingOccurrences(of: "POST /", with: "Создание ")
                .replacingOccurrences(of: "PATCH /", with: "Обновление ")
            return RemotePlanStep(id: "legacy_\(idx)", title: cleaned, status: "done")
        }
    }

    @ViewBuilder
    private func planAndTransparencyDisclosure(for message: ChatMessage) -> some View {
        let displayPlan = planStepsForDisplay(message)
        let hasTraceDetails = message.trace.map {
            !$0.facts.isEmpty || !$0.assumptions.isEmpty || !$0.gaps.isEmpty || !$0.apiCalls.isEmpty || !$0.decisionReason.isEmpty
        } ?? false

        if !displayPlan.isEmpty || hasTraceDetails {
            let isExpanded = expandedPlanIds.contains(message.id)
            let hasError = displayPlan.contains(where: { $0.status == "error" })
            let hasWarning = displayPlan.contains(where: { $0.status == "warning" })
            let headerTitle = message.planTitle ?? "Ход рассуждений и план"
            let stepCountText = displayPlan.isEmpty ? "Источники" : "\(displayPlan.count) \(pluralSteps(displayPlan.count))"

            VStack(alignment: .leading, spacing: 8) {
                Button {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.86)) {
                        if isExpanded {
                            expandedPlanIds.remove(message.id)
                        } else {
                            expandedPlanIds.insert(message.id)
                        }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: hasError ? "exclamationmark.circle.fill" : (hasWarning ? "exclamationmark.triangle.fill" : "checklist"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(hasError ? .red : (hasWarning ? .orange : Theme.navy))

                        Text(headerTitle)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        Text("· \(stepCountText)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color(.secondarySystemBackground).opacity(0.85), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)

                if isExpanded {
                    VStack(alignment: .leading, spacing: 10) {
                        if !displayPlan.isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("ПЛАН ВЫПОЛНЕНИЯ")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.secondary)
                                ForEach(displayPlan) { step in
                                    planStepRow(step)
                                }
                            }
                        }

                        if let trace = message.trace {
                            if !trace.facts.isEmpty {
                                transparencySection(
                                    title: "ФАКТЫ (ДАННЫЕ API)",
                                    items: trace.facts,
                                    color: .green
                                )
                            }
                            if !trace.assumptions.isEmpty {
                                transparencySection(
                                    title: "ДОПУЩЕНИЯ",
                                    items: trace.assumptions,
                                    color: .orange
                                )
                            }
                            if !trace.gaps.isEmpty {
                                transparencySection(
                                    title: "ПРОБЕЛЫ И ОГРАНИЧЕНИЯ",
                                    items: trace.gaps,
                                    color: .red
                                )
                            }
                            if !trace.decisionReason.isEmpty {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("ЛОГИКА ВЫВОДА")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.secondary)
                                    Text(trace.decisionReason)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            if !trace.apiCalls.isEmpty {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("ВЫЗОВЫ БАНКОВСКОГО API (\(trace.apiCalls.count))")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(.secondary)
                                    ForEach(trace.apiCalls, id: \.step) { call in
                                        HStack(spacing: 6) {
                                            Text("\(call.method)")
                                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                                .foregroundStyle(call.statusCode >= 400 ? .red : Theme.navy)
                                            Text(call.path)
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                            Spacer()
                                            Text("HTTP \(call.statusCode)")
                                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                                .foregroundStyle(call.statusCode >= 400 ? .red : .green)
                                        }
                                    }
                                }
                            }
                        }
                    }
                    .padding(10)
                    .background(Color(.secondarySystemBackground).opacity(0.55), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    private func transparencySection(title: String, items: [String], color: Color) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(color)
            ForEach(items.indices, id: \.self) { idx in
                HStack(alignment: .top, spacing: 5) {
                    Circle()
                        .fill(color.opacity(0.85))
                        .frame(width: 4, height: 4)
                        .padding(.top, 5)
                    Text(items[idx])
                        .font(.caption2)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func pluralSteps(_ count: Int) -> String {
        let mod10 = count % 10
        let mod100 = count % 100
        if mod10 == 1 && mod100 != 11 { return "шаг" }
        if (2...4).contains(mod10) && !(12...14).contains(mod100) { return "шага" }
        return "шагов"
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
                agentAvatarBadge

                VStack(alignment: .leading, spacing: 10) {
                    planAndTransparencyDisclosure(for: message)

                    Text(message.text)
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)

                    ForEach(message.charts ?? []) { chart in
                        FinanceChartView(chart: chart)
                    }
                    if let payroll = message.payroll {
                        Button {
                            store.presentedRun = .payroll(message.id)
                        } label: {
                            Label(payroll.documentId == nil ? "Открыть расчёт зарплаты" : "Проверить и отправить ведомость",
                                  systemImage: "person.2")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                    }
                    ForEach(message.suggestions ?? [], id: \.self) { suggestion in
                        Button {
                            Task { await store.send(suggestion, bank: bank, requiresServer: analysisMode) }
                        } label: {
                            Text(suggestion).font(.caption.weight(.semibold))
                        }
                        .buttonStyle(.bordered)
                        .disabled(store.isSending)
                    }

                    if let draft = message.draft {
                        Button {
                            store.presentedRun = .payment(message.id)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: draft.status == .confirmed ? "checkmark.seal.fill" : (draft.status == .cancelled ? "xmark.circle" : "doc.text.magnifyingglass"))
                                Text(draft.status == .confirmed ? "Платёж принят банком · реквизиты" : (draft.status == .cancelled ? "Черновик отменён" : "Проверить и подтвердить платёж"))
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(draft.status == .confirmed ? Color.green.opacity(0.14) : (draft.status == .cancelled ? Color(.secondarySystemBackground) : Theme.navy), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .foregroundStyle(draft.status == .confirmed ? .green : (draft.status == .cancelled ? .secondary : .white))
                        }
                        .buttonStyle(.plain)
                    }
                    if !(message.templates ?? []).isEmpty {
                        Button {
                            store.presentedRun = .documents(message.id)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "doc.on.doc")
                                Text("Открыть заполненные заявления (\((message.templates ?? []).count))")
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                            }
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 9)
                            .background(Theme.navy.opacity(0.1), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                            .foregroundStyle(Theme.navy)
                        }
                        .buttonStyle(.plain)
                    }
                    if let repeatPrompt = message.repeatPrompt, message.draft == nil {
                        Button {
                            Task { await store.send(repeatPrompt, bank: bank) }
                        } label: {
                            Label("Повторить этот платёж", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Theme.accent.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .foregroundStyle(Theme.accent)
                        }
                        .buttonStyle(.plain)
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
                    await voice.toggleRecording(bank: bank, existingText: input) { text in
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
            .accessibilityLabel(voice.isRecording ? "Остановить диктовку" : "Голосовой ввод iPhone")

            TextField(voice.isRecording ? "Слушаю… говорите" : "Задайте вопрос агенту...", text: $input, axis: .vertical)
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
        .onDisappear {
            voice.stopRecording(bank: bank)
        }
    }

    private func sendCurrentInput() {
        if voice.isRecording {
            voice.stopRecording(bank: bank)
        }
        let text = input
        input = ""
        inputFocused = false
        Task { await store.send(text, bank: bank, requiresServer: analysisMode) }
    }
}

// MARK: - History Drawer

struct ChatHistoryDrawer: View {
    let clientTitle: String
    let clientId: Int
    var accountId: String? = nil
    @Bindable var store: AgentChatStore
    @Binding var isPresented: Bool

    private var groupedThreads: [(String, [ChatThread])] {
        let clientItems = store.threads(for: clientId, accountId: accountId)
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
        let totalCount = store.threads(for: clientId, accountId: accountId).count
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
        let cardShape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        return Button {
            store.openThread(thread.id)
            withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                isPresented = false
            }
        } label: {
            HStack(spacing: 0) {
                if selected {
                    Rectangle()
                        .fill(Theme.accent)
                        .frame(width: 4.5)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 6) {
                        if selected {
                            Circle()
                                .fill(Theme.accent)
                                .frame(width: 7, height: 7)
                        }
                        Text(thread.title)
                            .font(.subheadline.weight(selected ? .bold : .semibold))
                            .foregroundStyle(selected ? Theme.navy : .primary)
                            .lineLimit(1)
                        Spacer()
                        Button {
                            store.deleteThread(thread.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(selected ? Color.secondary : Color(.tertiaryLabel))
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
                            .font(.caption2.weight(selected ? .semibold : .regular))
                            .foregroundStyle(selected ? Theme.navy.opacity(0.75) : .secondary)
                    }
                }
                .padding(.vertical, 12)
                .padding(.leading, selected ? 10 : 12)
                .padding(.trailing, 12)
            }
            .background(selected ? Theme.navy.opacity(0.09) : Color(.systemBackground))
            .clipShape(cardShape)
            .overlay(
                cardShape
                    .stroke(selected ? Theme.navy.opacity(0.70) : Color(.separator).opacity(0.35), lineWidth: selected ? 1.8 : 0.8)
            )
            .shadow(color: (selected ? Theme.navy : Color.black).opacity(selected ? 0.16 : 0.04), radius: selected ? 7 : 3, y: 2)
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
