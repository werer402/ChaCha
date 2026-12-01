#if os(macOS)
import ChaChaCore
import SwiftUI

struct BankPages: View {
    @Bindable var model: WorkspaceModel
    let prefs: Preferences

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch model.section ?? .home {
                case .home: overview
                case .documents: DocumentsPage(model: model).id(model.org.id)
                case .cards: cards
                case .accounts: accounts
                case .parties: parties
                case .services: services
                case .tax: tax
                case .search: PublicSearchPage(model: model, prefs: prefs)
                case .help: help
                }
            }
            .padding(22)
            .frame(maxWidth: 1050)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 16) {
            PageTitle("Обзор бизнеса", subtitle: model.org.name)
            VStack(alignment: .leading, spacing: 11) {
                Text("Доступно на счетах").foregroundStyle(.white.opacity(0.85))
                Text(byn(model.org.totalAvailable))
                    .font(.system(size: 43, weight: .bold, design: .rounded)).monospacedDigit()
                HStack {
                    Button("Перевод на карту") { model.modal = .transfer(.cardTransfer, target: nil) }
                    Button("Платёж поставщику") { model.modal = .transfer(.payment, target: nil) }
                }
                .buttonStyle(.bordered)
                .tint(.white)
            }
            .padding(20)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(LinearGradient(colors: [Color(red: 0.21, green: 0.13, blue: 0.36),
                                                Color(red: 0.37, green: 0.22, blue: 0.64)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing),
                        in: RoundedRectangle(cornerRadius: 16))
            HStack(spacing: 10) {
                Metric("Счетов в BYN", value: String(model.org.accounts.count))
                Metric("Исполненных операций", value: String(model.org.documents.filter { $0.amount > 0 && $0.status == .executed }.count))
                Metric("Пакет услуг", value: model.org.package)
            }
            BankPanel("Последние документы") {
                ForEach(Array(model.org.documents.sorted { $0.date > $1.date }.prefix(4))) { doc in
                    DocumentRow(doc: doc) { model.modal = .document(doc.id) }
                }
                Button("Все документы") { model.section = .documents }
            }
            BankPanel("Прогноз до конца месяца") {
                Text("В расчёте учтён демонстрационный расход на аренду.").foregroundStyle(.secondary)
                Button("Спросить ChaCha") { model.prompt = "Хватит ли денег до конца месяца?" }
            }
        }
    }

    private var cards: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageTitle("Карты", subtitle: "Бизнес-карты выбранной организации")
            ForEach(model.org.cards) { item in
                BankPanel("\(item.name) •• \(item.last4)") {
                    Text(item.blocked ? "Заблокирована" : "Активна").foregroundStyle(item.blocked ? .red : .green)
                    Text("Лимит: \(byn(item.limit))")
                    HStack {
                        Button("Пополнить") { model.modal = .transfer(.cardTransfer, target: item.id) }
                            .disabled(item.blocked)
                        Button("Настройки") { model.modal = .card(item) }
                    }
                }
            }
            BankPanel("Переводы на карты") {
                let transfers = model.org.documents.filter { $0.kind == .cardTransfer }
                if transfers.isEmpty { Text("Переводов пока нет.").foregroundStyle(.secondary) }
                ForEach(transfers) { doc in
                    DocumentRow(doc: doc) { model.modal = .document(doc.id) }
                }
            }
        }
    }

    private var accounts: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageTitle("Счета", subtitle: "Доступные остатки и настройки")
            ForEach(model.org.accounts) { item in
                BankPanel("\(item.name) •• \(item.last4)") {
                    Text(byn(item.available)).font(.title2.bold()).monospacedDigit()
                    Button("Переименовать") { model.modal = .account(item) }
                }
            }
        }
    }

    private var parties: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageTitle("Контрагенты", subtitle: "Справочник получателей организации")
            BankPanel("Справочник") {
                ForEach(model.org.parties) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.name).fontWeight(.semibold)
                            Text("\(item.unp) · \(item.sector)").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Проверить") { model.modal = .report(item) }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private var services: some View {
        let paid = model.org.documents.filter {
            $0.amount > 0 && $0.status == .executed && Calendar.current.isDate($0.date, equalTo: .now, toGranularity: .month)
        }.count
        let salary = model.org.documents.filter { $0.purpose == Product.salary.rawValue }
        return VStack(alignment: .leading, spacing: 14) {
            PageTitle("Продукты и сервисы", subtitle: "Витрина для бизнеса")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 205), spacing: 11)], spacing: 11) {
                ForEach(Product.allCases.filter { $0 != .package }) { product in
                    BankPanel(product.rawValue) {
                        Text(product.detail).foregroundStyle(.secondary)
                        Button("Подготовить заявку") { start(product) }
                    }
                }
            }
            BankPanel("Пакеты услуг") {
                Text("Текущий пакет: \(model.org.package)")
                Text("Исполненных платёжных операций за текущий месяц: \(paid). Тарифы демонстрационные.")
                    .foregroundStyle(.secondary)
                LabeledContent("Старт · 1,80 BYN за операцию") { Text(byn(Int64(paid) * 180)) }
                LabeledContent("Бизнес · 7,50 BYN в месяц + 0,45 за операцию") { Text(byn(750 + Int64(paid) * 45)) }
                Button("Подготовить заявку на смену") { start(.package) }
            }
            BankPanel("Зарплатный проект") {
                if salary.isEmpty { Text("Заявок на зарплатный договор пока нет.").foregroundStyle(.secondary) }
                ForEach(salary) { doc in
                    DocumentRow(doc: doc) { model.modal = .document(doc.id) }
                }
            }
        }
    }

    private var tax: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageTitle("Налоги", subtitle: "BiTax и консультационный поиск")
            BankPanel("BiTax") {
                if let url = prefs.local.taxLink {
                    Link("Открыть налоговый портал", destination: url)
                } else {
                    Text("Укажите подтверждённый HTTPS-адрес портала в настройках.").foregroundStyle(.secondary)
                    SettingsLink { Text("Открыть настройки") }
                }
            }
            BankPanel("Налоговые вопросы") {
                Text("Можно найти публичную справочную информацию. В демо нет подключения к налоговому кабинету.")
                    .foregroundStyle(.secondary)
                Button("Публичный поиск") { model.section = .search }
            }
        }
    }

    private var help: some View {
        let entries = model.bank.audit.filter { $0.organizationID == model.org.id }.reversed().prefix(12)
        return VStack(alignment: .leading, spacing: 14) {
            PageTitle("Помощь", subtitle: "Подписание и приём документов")
            BankPanel("Подтверждение") {
                Text("Поручения и заявки подтверждаются тестовой ЭЦП. Переводы на карту — тестовым SMS-кодом.")
                Text("График приёма в демонстрации: рабочие дни, 09:00–17:00.")
                    .foregroundStyle(.secondary)
            }
            BankPanel("Журнал действий") {
                if entries.isEmpty { Text("Подтверждения и отправки появятся здесь.").foregroundStyle(.secondary) }
                ForEach(Array(entries)) { entry in
                    LabeledContent {
                        Text(entry.method?.rawValue ?? "")
                    } label: {
                        Text(entry.event)
                        Text(entry.documentID + " · " + entry.date.formatted(date: .omitted, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func start(_ product: Product) {
        let doc = model.bank.prepare(product)
        model.modal = .document(doc.id)
    }
}

struct DocumentsPage: View {
    @Bindable var model: WorkspaceModel
    @State private var search = ""
    @State private var status: Status?
    @State private var kind: DocumentKind?
    @State private var hasPeriod = false
    @State private var from = Calendar.current.date(byAdding: .day, value: -30, to: .now) ?? .now
    @State private var until = Date()
    @State private var favorites = false

    private var visible: [BankDocument] {
        let calendar = Calendar.current
        let start = calendar.startOfDay(for: from)
        let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: until)) ?? until
        let needle = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.org.documents.filter { doc in
            (status == nil || doc.status == status) &&
                (kind == nil || doc.kind == kind) &&
                (!hasPeriod || (doc.date >= start && doc.date < end)) &&
                (!favorites || doc.favorite) &&
                (needle.isEmpty || [doc.id, doc.recipient, doc.purpose].contains { $0.localizedCaseInsensitiveContains(needle) })
        }.sorted {
            if $0.priority != $1.priority { return $0.priority }
            return $0.date > $1.date
        }
    }

    var body: some View {
        let documents = visible
        let paid = documents.filter { $0.amount > 0 && $0.status == .executed }
        let total = paid.reduce(0) { $0 + $1.amount }
        let recipients = Dictionary(grouping: paid, by: \.recipient).map {
            RecipientTotal(name: $0.key, amount: $0.value.reduce(0) { $0 + $1.amount })
        }.sorted { $0.amount > $1.amount }
        VStack(alignment: .leading, spacing: 14) {
            PageTitle("Документы", subtitle: "Поручения, переводы, заявки и заявления")
            HStack(spacing: 9) {
                Metric("По фильтру", value: String(documents.count))
                Metric("Исполнено", value: String(paid.count))
                Metric("Исходящие", value: byn(total))
            }
            BankPanel("Фильтры") {
                TextField("Поиск по получателю, номеру и назначению", text: $search)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Picker("Статус", selection: $status) {
                        Text("Все").tag(nil as Status?)
                        ForEach(Status.allCases) { Text($0.rawValue).tag(Optional($0)) }
                    }
                    Picker("Тип", selection: $kind) {
                        Text("Все").tag(nil as DocumentKind?)
                        ForEach(DocumentKind.allCases) { Text($0.rawValue).tag(Optional($0)) }
                    }
                }
                HStack {
                    Toggle("Избранное", isOn: $favorites)
                    Toggle("За период", isOn: $hasPeriod)
                }
                if hasPeriod {
                    HStack {
                        DatePicker("С", selection: $from, displayedComponents: .date)
                        DatePicker("По", selection: $until, displayedComponents: .date)
                    }
                }
            }
            BankPanel("Документы") {
                HStack {
                    Button("Новое поручение") { model.modal = .transfer(.payment, target: nil) }
                    Button("Обновить статусы") { model.bank.refresh() }
                }
                if documents.isEmpty { Text("Документы по этим фильтрам не найдены.").foregroundStyle(.secondary) }
                ForEach(documents) { doc in
                    DocumentRow(doc: doc) { model.modal = .document(doc.id) }
                }
            }
            BankPanel("Исполнено по получателям") {
                if recipients.isEmpty { Text("По текущим фильтрам исполненных операций нет.").foregroundStyle(.secondary) }
                ForEach(recipients) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        LabeledContent(entry.name) { Text(byn(entry.amount)).monospacedDigit() }
                        ProgressView(value: Double(entry.amount) / Double(max(total, 1)))
                    }
                }
            }
        }
    }

    private struct RecipientTotal: Identifiable {
        let name: String
        let amount: MinorUnits
        var id: String { name }
    }
}

struct PublicSearchPage: View {
    @Bindable var model: WorkspaceModel
    let prefs: Preferences
    @State private var results: [PublicHit]?
    @State private var error: String?
    @State private var searching = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageTitle("Публичный поиск", subtitle: "Результаты из русской Википедии")
            BankPanel("Поиск") {
                if prefs.publicSearch {
                    Text("Вводите общедоступные сведения. Эта строка будет передана внешнему источнику.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        TextField("Публичный запрос", text: $model.searchText)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit(search)
                        Button("Искать", action: search)
                            .buttonStyle(.borderedProminent)
                            .disabled(searching)
                    }
                    if searching { ProgressView().controlSize(.small) }
                    if let error { Text(error).foregroundStyle(.red) }
                    if let results {
                        if results.isEmpty { Text("Результатов нет.").foregroundStyle(.secondary) }
                        ForEach(results) { hit in Link(hit.title, destination: hit.url) }
                    }
                } else {
                    Text("Публичный поиск выключен.").foregroundStyle(.secondary)
                    SettingsLink { Text("Открыть настройки") }
                }
            }
        }
    }

    private func search() {
        guard !searching, prefs.publicSearch else { return }
        let text = model.searchText
        searching = true
        results = nil
        error = nil
        Task {
            defer { searching = false }
            do { results = try await LocalModels.search(text) }
            catch { self.error = error.localizedDescription }
        }
    }
}

struct PageTitle: View {
    let title: String
    let subtitle: String

    init(_ title: String, subtitle: String) {
        self.title = title
        self.subtitle = subtitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 32, weight: .bold))
            Text(subtitle).foregroundStyle(.secondary)
        }
        .padding(.bottom, 3)
    }
}

struct BankPanel<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            Text(title).font(.headline)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.line))
    }
}

struct Metric: View {
    let label: String
    let value: String

    init(_ label: String, value: String) {
        self.label = label
        self.value = value
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 19, weight: .semibold)).monospacedDigit()
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 65, alignment: .leading)
        .background(Theme.panel, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.line))
    }
}

struct StatusTag: View {
    let status: Status
    private var color: Color {
        switch status {
        case .executed: .green
        case .rejected: .red
        case .draft, .accepted: Theme.accent
        }
    }

    var body: some View {
        Text(status.rawValue)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.vertical, 4).padding(.horizontal, 7)
            .background(color.opacity(0.13), in: Capsule())
    }
}

struct DocumentRow: View {
    let doc: BankDocument
    let open: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            VStack(alignment: .leading, spacing: 3) {
                Text(doc.recipient).fontWeight(.semibold)
                Text("\(doc.id) · \(doc.purpose) · \(shortDate(doc.date))")
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            if doc.favorite { Image(systemName: "star.fill").foregroundStyle(.orange).accessibilityLabel("Избранное") }
            if doc.priority { Image(systemName: "flag.fill").foregroundStyle(Theme.accent).accessibilityLabel("Приоритет") }
            if doc.amount > 0 { Text(byn(doc.amount)).monospacedDigit().font(.caption) }
            StatusTag(status: doc.status)
            Button("Открыть", action: open).controlSize(.small)
        }
        .padding(.vertical, 4)
    }
}
#endif
