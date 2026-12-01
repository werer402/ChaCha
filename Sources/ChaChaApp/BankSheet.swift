#if os(macOS)
import AppKit
import ChaChaCore
import SwiftUI

struct BankSheet: View {
    @Bindable var model: WorkspaceModel
    let item: Modal
    @Environment(\.dismiss) private var dismiss
    @State private var documentID: String?
    @State private var approval: Approval?
    @State private var edit = false
    @State private var amount = ""
    @State private var purpose = ""
    @State private var accountID = ""
    @State private var targetID = ""
    @State private var code = ""
    @State private var name = ""
    @State private var blocked = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text(title).font(.title2.bold())
                Spacer()
                Button("Закрыть", role: .cancel) { dismiss() }
            }
            Divider()
            content
            if let error {
                Text(error).font(.callout).foregroundStyle(.red)
                    .accessibilityLabel("Ошибка: \(error)")
            }
        }
        .padding(22)
        .frame(width: 535, alignment: .leading)
        .onAppear(perform: initializeForm)
        .onDisappear {
            if let approval { model.bank.cancel(approval) }
        }
    }

    private var title: String {
        if let approval { return approval.method == .sms ? "Подтверждение по SMS" : "Подписание ЭЦП" }
        if edit { return "Изменить черновик" }
        if let documentID, let doc = model.bank.document(documentID) { return doc.kind.rawValue }
        switch item {
        case .transfer(let type, _): return type.rawValue
        case .document: return "Платёжный документ"
        case .report: return "Проверка контрагента"
        case .account: return "Название счёта"
        case .card(let card): return "\(card.name) •• \(card.last4)"
        }
    }

    @ViewBuilder private var content: some View {
        if let id = documentID, let doc = model.bank.document(id) {
            if let approval {
                confirmation(doc, approval: approval)
            } else if edit {
                editor(doc)
            } else {
                document(doc)
            }
        } else {
            switch item {
            case .transfer(let type, _): transfer(type)
            case .document: Text("Документ не найден в выбранной организации.")
            case .report(let item): report(item)
            case .account(let item): accountSettings(item)
            case .card(let item): cardSettings(item)
            }
        }
    }

    private func initializeForm() {
        switch item {
        case .transfer(let kind, let target):
            accountID = model.org.accounts.first?.id ?? ""
            let candidate = kind == .cardTransfer ? model.org.cards.first(where: { !$0.blocked })?.id : model.org.parties.first?.id
            targetID = target ?? candidate ?? ""
        case .document(let id): documentID = id
        case .report: break
        case .account(let item): name = item.name
        case .card(let item):
            amount = amountField(item.limit)
            blocked = item.blocked
        }
    }

    private func transfer(_ kind: DocumentKind) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            Picker("Счёт списания", selection: $accountID) {
                ForEach(model.org.accounts) { item in Text("\(item.name) •• \(item.last4)").tag(item.id) }
            }
            Picker(kind == .cardTransfer ? "Карта" : "Получатель", selection: $targetID) {
                Text("Выберите получателя").tag("")
                if kind == .cardTransfer {
                    ForEach(model.org.cards.filter { !$0.blocked }) { item in Text("\(item.name) •• \(item.last4)").tag(item.id) }
                } else {
                    ForEach(model.org.parties) { item in Text(item.name).tag(item.id) }
                }
            }
            TextField("Сумма в BYN", text: $amount).textFieldStyle(.roundedBorder)
            if kind == .payment {
                TextField("Назначение", text: $purpose).textFieldStyle(.roundedBorder)
            }
            Button("Подготовить черновик") {
                run {
                    let doc = try model.bank.prepare(kind, accountID: accountID, targetID: targetID,
                                                     amount: parseAmount(amount), purpose: purpose)
                    documentID = doc.id
                }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func document(_ doc: BankDocument) -> some View {
        let saved = model.org.documents.contains { $0.id == doc.id }
        return VStack(alignment: .leading, spacing: 11) {
            LabeledContent("Документ", value: doc.id)
            LabeledContent("Статус") { StatusTag(status: doc.status) }
            LabeledContent("Организация", value: model.org.name)
            LabeledContent("Получатель", value: doc.recipient)
            LabeledContent("Назначение", value: doc.purpose)
            LabeledContent("Дата", value: shortDate(doc.date))
            if doc.amount > 0 {
                LabeledContent("Сумма", value: byn(doc.amount))
                if let account = model.org.accounts.first(where: { $0.id == doc.accountID }) {
                    LabeledContent("Счёт списания", value: "\(account.name) •• \(account.last4)")
                    if doc.status == .draft {
                        LabeledContent("Ожидаемый доступный остаток", value: byn(account.available - doc.amount))
                    }
                }
            }
            Divider()
            if doc.status == .draft {
                HStack {
                    Button("Изменить") {
                        amount = amountField(doc.amount)
                        purpose = doc.purpose
                        edit = true
                    }
                    if !saved {
                        Button("Сохранить") { run { _ = try model.bank.save(doc) } }
                    }
                    Spacer()
                    Button(doc.kind.method == .sms ? "Подтвердить по SMS" : "Подписать и отправить") {
                        run {
                            approval = try model.bank.challenge(for: doc, method: doc.kind.method)
                            code = ""
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            HStack {
                Button("Печатная форма") { printDocument(doc) }
                if doc.status == .accepted {
                    Button("Обновить статус") { model.bank.refresh() }
                }
                if saved {
                    Button(doc.favorite ? "Убрать из избранного" : "В избранное") { model.bank.toggleFavorite(doc.id) }
                    Button(doc.priority ? "Снять приоритет" : "Приоритет") { model.bank.togglePriority(doc.id) }
                }
            }
        }
    }

    private func confirmation(_ doc: BankDocument, approval: Approval) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            LabeledContent("Организация", value: model.org.name)
            LabeledContent("Получатель", value: doc.recipient)
            LabeledContent("Документ", value: doc.id)
            if doc.amount > 0 { LabeledContent("Сумма", value: byn(doc.amount)) }
            if let sample = approval.demoCode {
                Text("Имитация SMS. Тестовый код: \(sample). Действует две минуты.").foregroundStyle(.secondary)
                SecureField("SMS-код", text: $code).textFieldStyle(.roundedBorder)
            } else {
                Text("Банк использует демонстрационную подпись для этого документа.")
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Назад") {
                    model.bank.cancel(approval)
                    self.approval = nil
                    error = nil
                }
                Spacer()
                Button(approval.method == .sms ? "Подтвердить перевод" : "Подписать тестовой ЭЦП") {
                    run {
                        let credentials: Credentials = approval.method == .sms
                            ? .sms(code.trimmingCharacters(in: .whitespacesAndNewlines)) : .demoSignature
                        let result = try model.bank.confirm(approval, with: credentials)
                        self.approval = nil
                        model.didConfirm(result)
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(approval.method == .sms && code.count < 6)
            }
        }
    }

    private func editor(_ doc: BankDocument) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            if doc.amount > 0 {
                TextField("Сумма в BYN", text: $amount).textFieldStyle(.roundedBorder)
            }
            if doc.kind != .cardTransfer {
                TextField("Назначение", text: $purpose).textFieldStyle(.roundedBorder)
            }
            HStack {
                Button("Назад") { edit = false; error = nil }
                Spacer()
                Button("Сохранить изменения") {
                    run {
                        let minor = doc.amount > 0 ? try parseAmount(amount) : nil
                        _ = try model.bank.save(doc, amount: minor, purpose: doc.kind == .cardTransfer ? nil : purpose)
                        edit = false
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func report(_ party: Counterparty) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            LabeledContent("Контрагент", value: party.name)
            LabeledContent("УНП", value: party.unp)
            LabeledContent("Отрасль", value: party.sector)
            LabeledContent("Проверено", value: shortDate(.now))
            LabeledContent("Источник", value: "Демонстрационный справочник")
            LabeledContent("Госреестры", value: "Не подключены")
            LabeledContent("Финансовое состояние", value: "Недостаточно данных")
            Text("Отчёт показывает наличие записи в справочнике.").foregroundStyle(.secondary)
        }
    }

    private func accountSettings(_ account: Account) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Новое название", text: $name).textFieldStyle(.roundedBorder)
            Button("Сохранить") {
                run { try model.bank.renameAccount(account.id, name: name); dismiss() }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func cardSettings(_ card: Card) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Лимит в BYN", text: $amount).textFieldStyle(.roundedBorder)
            Toggle("Заблокировать тестовую карту", isOn: $blocked)
            Button("Применить") {
                run {
                    try model.bank.updateCard(card.id, limit: parseAmount(amount), blocked: blocked)
                    dismiss()
                }
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func run(_ action: () throws -> Void) {
        error = nil
        do { try action() } catch { self.error = error.localizedDescription }
    }

    private func amountField(_ amount: MinorUnits) -> String {
        byn(amount).replacingOccurrences(of: " BYN", with: "")
    }

    private func printDocument(_ doc: BankDocument) {
        let source = model.org.accounts.first { $0.id == doc.accountID }
        var lines = [doc.kind.rawValue, "", "Документ: \(doc.id)", "Организация: \(model.org.name)",
                     "Получатель: \(doc.recipient)", "Назначение: \(doc.purpose)",
                     "Дата: \(shortDate(doc.date))", "Статус: \(doc.status.rawValue)"]
        if doc.amount > 0 {
            lines.append("Сумма: \(byn(doc.amount))")
            if let source { lines.append("Счёт списания: \(source.name) •• \(source.last4)") }
        }
        lines.append(contentsOf: ["", "Демонстрационная печатная форма ChaCha"])
        let printView = NSTextView(frame: NSRect(x: 0, y: 0, width: 460, height: 380))
        printView.string = lines.joined(separator: "\n")
        printView.font = .systemFont(ofSize: 13)
        printView.textColor = .black
        printView.backgroundColor = .white
        NSPrintOperation(view: printView).run()
    }
}
#endif
