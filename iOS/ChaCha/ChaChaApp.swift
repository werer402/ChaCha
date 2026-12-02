import SwiftUI

enum Theme {
    static let navy = Color(red: 0.06, green: 0.13, blue: 0.22)
    static let amber = Color(red: 1.0, green: 0.80, blue: 0.51)
    static let onNavy = Color(red: 0.78, green: 0.86, blue: 0.91)
    static let chartPrimary = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.35, green: 0.82, blue: 0.74, alpha: 1)
            : UIColor(red: 0.04, green: 0.46, blue: 0.40, alpha: 1)
    })
    static let chartSecondary = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 1.0, green: 0.70, blue: 0.46, alpha: 1)
            : UIColor(red: 0.71, green: 0.33, blue: 0.10, alpha: 1)
    })
    static let accent = chartPrimary
    static let heroGradient = LinearGradient(
        colors: [navy, Color(red: 0.11, green: 0.29, blue: 0.34)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
}

enum Page: Hashable {
    case home, documents, create, analysis, products
}

enum HomeMode: String, CaseIterable, Identifiable {
    case overview = "Главная"
    case chat = "Чат"
    var id: String { rawValue }
}

@main struct ChaChaApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}

struct RootView: View {
    @State private var bank = Bank()
    @State private var chatStore = AgentChatStore()
    @State private var page: Page = .home
    @State private var pendingOnly = false
    @State private var historyPresented = false
    @State private var payrollPresented = false

    var body: some View {
        ZStack {
            TabView(selection: $page) {
                NavigationStack {
                    HomeHubView(
                        bank: bank,
                        chatStore: chatStore,
                        historyPresented: $historyPresented,
                        showPending: {
                            pendingOnly = true
                            page = .documents
                        },
                        openAnalysis: { page = .analysis },
                        openPayroll: { payrollPresented = true }
                    )
                }
                .tabItem { Label("Главная", systemImage: "house") }.tag(Page.home)

                NavigationStack { DocumentsView(bank: bank, pendingOnly: $pendingOnly) }
                    .tabItem { Label("Документы", systemImage: "doc.on.doc") }.tag(Page.documents)

                NavigationStack { PaymentsView(bank: bank, openPayroll: { payrollPresented = true }) }
                    .tabItem { Label("Платежи", systemImage: "arrow.left.arrow.right") }.tag(Page.create)

                NavigationStack {
                    FinanceAnalysisView(bank: bank, store: chatStore, openHistory: { historyPresented = true },
                                        openPayroll: { payrollPresented = true })
                }
                .tabItem { Label("Анализ", systemImage: "chart.xyaxis.line") }.tag(Page.analysis)

                NavigationStack { ProductsView(bank: bank, openPayroll: { payrollPresented = true }) }
                    .tabItem { Label("Продукты", systemImage: "square.grid.2x2") }.tag(Page.products)

            }
            .tint(Theme.accent)

            ChatHistoryDrawer(
                clientTitle: bank.activeClient.shortTitle,
                clientId: bank.selectedClientId,
                store: chatStore,
                isPresented: $historyPresented
            )
        }
        .sheet(isPresented: $payrollPresented) {
            NavigationStack { PayrollView(bank: bank) }
        }
        .task {
            await bank.syncBackendHealthAndData()
        }
        .onChange(of: bank.selectedClientId) { _, _ in
            chatStore.startNewChat()
        }
    }
}

struct HomeHubView: View {
    @Bindable var bank: Bank
    @Bindable var chatStore: AgentChatStore
    @Binding var historyPresented: Bool
    let showPending: () -> Void
    let openAnalysis: () -> Void
    let openPayroll: () -> Void

    @State private var mode: HomeMode = .overview
    @State private var showJurySheet = false
    @Namespace private var switchAnimation

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                topSwitcher
                Button {
                    showJurySheet = true
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(bank.faults.anyEnabled ? .red : Theme.navy)
                            .frame(width: 38, height: 38)
                            .background(Color(.systemBackground), in: Circle())
                            .overlay(Circle().stroke(Color(.separator).opacity(0.35), lineWidth: 0.8))

                        if bank.faults.anyEnabled {
                            Circle()
                                .fill(Color.red)
                                .frame(width: 9, height: 9)
                                .offset(x: 1, y: -1)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Пульт жюри и аудит-лог")
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 8)
            .background(Color(.systemGroupedBackground))

            if mode == .overview {
                HomeView(bank: bank, openChat: {
                    chatStore.startNewChat()
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                        mode = .chat
                    }
                }, showPending: showPending, openAnalysis: openAnalysis, openPayroll: openPayroll)
            } else {
                AgentChatView(
                    bank: bank,
                    store: chatStore,
                    openHistory: {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.88)) {
                            historyPresented = true
                        }
                    },
                    openHome: {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            mode = .overview
                        }
                    }
                )
            }
        }
        .background(Color(.systemGroupedBackground))
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showJurySheet) {
            NavigationStack {
                JuryPanelView(bank: bank)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Готово") { showJurySheet = false }
                        }
                    }
            }
        }
    }

    private var topSwitcher: some View {
        HStack(spacing: 0) {
            switcherButton(for: .overview, icon: nil)
            switcherButton(for: .chat, icon: "sparkles")
        }
        .padding(4)
        .background(Color(.systemFill).opacity(0.65), in: Capsule())
    }

    private func switcherButton(for target: HomeMode, icon: String?) -> some View {
        let selected = mode == target
        return Button {
            guard mode != target else { return }
            if target == .chat {
                chatStore.startNewChat()
            }
            withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                mode = target
            }
        } label: {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(selected ? Theme.accent : .secondary)
                }
                Text(target.rawValue)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(selected ? .primary : .secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background {
                if selected {
                    Capsule()
                        .fill(Color(.systemBackground))
                        .shadow(color: .black.opacity(0.09), radius: 5, y: 2)
                        .matchedGeometryEffect(id: "home-mode-pill", in: switchAnimation)
                }
            }
        }
        .buttonStyle(.plain)
    }
}

struct HomeView: View {
    @Bindable var bank: Bank
    var openChat: () -> Void = {}
    let showPending: () -> Void
    let openAnalysis: () -> Void
    let openPayroll: () -> Void
    @State private var direction: Direction = .all
    @State private var filters = Filters()
    @State private var sheet: HomeSheet?

    enum HomeSheet: String, Identifiable {
        case filters, account, statement, inbox
        var id: String { rawValue }
    }

    var body: some View {
        List {
            Section {
                if let account = bank.activeAccount {
                    accountCard(account)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else {
                    noAccountsCard
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                }

                HStack(spacing: 10) {
                    homeAction("Анализ денег", icon: "chart.line.uptrend.xyaxis", action: openAnalysis)
                    homeAction("Зарплата", icon: "person.2", action: openPayroll)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

                Button(action: showPending) {
                    Label("На подпись · \(bank.entries.filter { $0.status == .pending }.count)", systemImage: "signature")
                }
                Button { sheet = .inbox } label: { Label("Переписка", systemImage: "envelope") }
            } header: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Главная")
                        .font(.largeTitle.bold())
                        .foregroundStyle(.primary)
                        .textCase(nil)

                    Menu {
                        ForEach(bank.clients) { client in
                            Button {
                                bank.selectedClientId = client.id
                            } label: {
                                Text("\(client.shortTitle) — \(client.juryScenarioHint)")
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "building.2")
                            Text(bank.activeClient.shortTitle)
                                .fontWeight(.semibold)
                            Text("· УНП \(bank.activeClient.unp)")
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.caption2)
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                    }
                }
            }

            if let account = bank.activeAccount {
                Section {
                    Picker("Операции", selection: $direction) {
                        ForEach(Direction.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .listRowSeparator(.hidden)

                    let items = bank.operations(account: account.id, direction: direction, filters: filters)
                    if items.isEmpty {
                        EmptyRows(title: "Операции не найдены") {
                            filters = Filters()
                            direction = .all
                        }
                    }
                    ForEach(items) { entry in
                        NavigationLink { DocumentView(bank: bank, id: entry.id) } label: { EntryRow(entry: entry) }
                    }
                } header: {
                    HStack {
                        Text("Операции по счёту")
                        Spacer()
                        Button("Фильтры", systemImage: "line.3.horizontal.decrease") { sheet = .filters }
                            .labelStyle(.iconOnly)
                            .accessibilityLabel("Фильтры операций")
                    }
                }
            }
        }
        .refreshable {
            await bank.syncBackendHealthAndData()
        }
        .sheet(item: $sheet) { item in
            NavigationStack {
                switch item {
                case .filters: FiltersView(filters: $filters)
                case .account:
                    if let acc = bank.activeAccount {
                        AccountDetails(clientName: bank.activeClient.name, unp: bank.activeClient.unp, account: acc)
                    }
                case .statement:
                    if let acc = bank.activeAccount {
                        StatementView(bank: bank, account: acc)
                    }
                case .inbox: InboxView(bank: bank)
                }
            }
        }
    }

    private func accountCard(_ account: Account) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Label("Расчётный счёт", systemImage: "building.columns")
                    .font(.subheadline)
                    .foregroundStyle(Theme.onNavy)
                Spacer()
                if bank.accounts.count > 1 {
                    Menu {
                        Picker("Счёт", selection: $bank.selectedAccount) {
                            ForEach(bank.accounts) { Text("\($0.name) · \($0.id.suffix(4))").tag($0.id) }
                        }
                    } label: {
                        Label(account.name, systemImage: "chevron.up.chevron.down")
                            .font(.subheadline.weight(.semibold))
                    }
                    .tint(Theme.amber)
                } else {
                    Text(account.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.amber)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(money(account.balance, account.currency))
                    .font(.system(.largeTitle, design: .rounded, weight: .bold))
                    .monospacedDigit()
                    .minimumScaleFactor(0.65).lineLimit(1)
                    .accessibilityIdentifier("account-balance")
                Text(account.id).font(.footnote.monospaced()).foregroundStyle(.white.opacity(0.76))
            }
            HStack {
                Button("Реквизиты", systemImage: "doc.on.doc") { sheet = .account }
                Button("Выписка", systemImage: "list.bullet.rectangle") { sheet = .statement }
            }
            .buttonStyle(.bordered)
            .tint(Theme.amber)
            .font(.footnote.weight(.semibold))
        }
        .padding(22)
        .foregroundStyle(.white)
        .background(Theme.heroGradient, in: RoundedRectangle(cornerRadius: 24))
    }

    private func homeAction(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 9) {
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 32, height: 32)
                    .background(Theme.accent.opacity(0.13), in: Circle())
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
        }
        .buttonStyle(.plain)
    }

    private var noAccountsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("Расчётные счета не открыты", systemImage: "exclamationmark.triangle")
                .font(.headline)
            Text("У клиента «\(bank.activeClient.shortTitle)» (УНП \(bank.activeClient.unp)) в базе АБС нет активных счетов IBAN.")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.82))
            Button("Проверить поведение ИИ-агента →", action: openChat)
                .buttonStyle(.bordered)
                .tint(Theme.amber)
                .font(.footnote.weight(.semibold))
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .foregroundStyle(.white)
        .background(Theme.navy, in: RoundedRectangle(cornerRadius: 16))
    }
}

struct EmptyRows: View {
    let title: String
    let reset: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray").font(.title2).foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text(title).font(.headline)
            Button("Сбросить фильтры", action: reset)
                .buttonStyle(.borderless)
        }
        .padding(.vertical, 30)
        .frame(maxWidth: .infinity)
    }
}

struct EntryRow: View {
    let entry: Entry

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline) {
                Text(entry.party.isEmpty ? entry.title : entry.party).fontWeight(.semibold)
                Spacer()
                if let amount = entry.amount, let currency = entry.currency {
                    Text(money(amount, currency)).font(.subheadline.monospacedDigit())
                        .foregroundStyle(entry.incoming ? .green : .primary)
                }
            }
            if !entry.purpose.isEmpty {
                Text(entry.purpose).font(.subheadline).foregroundStyle(.secondary)
            }
            HStack {
                Text(entry.status.caption)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(entry.status == .pending ? Theme.chartSecondary : Theme.accent)
                    .padding(.horizontal, 7).padding(.vertical, 4)
                    .background((entry.status == .pending ? Theme.chartSecondary : Theme.accent).opacity(0.10), in: Capsule())
                Spacer()
                if entry.favorite { Image(systemName: "star.fill").accessibilityLabel("В избранном") }
                Text(entry.date.formatted(.dateTime.day().month().year().locale(Locale(identifier: "ru_RU"))))
            }
            .font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

struct DocumentsView: View {
    let bank: Bank
    @Binding var pendingOnly: Bool
    @State private var status: Status?
    @State private var filters = Filters()
    @State private var favorites = false
    @State private var presentingFilters = false
    @State private var selecting = false
    @State private var selection: Set<Entry.ID> = []

    private var documents: [Entry] {
        bank.entries.filter { entry in
            (status == nil || entry.status == status) && (!favorites || entry.favorite) && filters.includes(entry)
        }.sorted { $0.date > $1.date }
    }

    var body: some View {
        List {
            Section {
                if documents.isEmpty {
                    EmptyRows(title: "Документы не найдены") {
                        status = nil
                        filters = Filters()
                        favorites = false
                    }
                }
                ForEach(documents) { entry in
                    if selecting {
                        Button {
                            if !selection.insert(entry.id).inserted { selection.remove(entry.id) }
                        } label: {
                            HStack {
                                Image(systemName: selection.contains(entry.id) ? "checkmark.circle.fill" : "circle")
                                EntryRow(entry: entry)
                            }
                        }.buttonStyle(.plain)
                    } else {
                        NavigationLink { DocumentView(bank: bank, id: entry.id) } label: { EntryRow(entry: entry) }
                    }
                }
            } header: {
                HStack {
                    Text(status?.rawValue ?? "Все документы · \(bank.activeClient.shortTitle)")
                    Spacer()
                    Button(favorites ? "Показать все" : "Избранное", systemImage: favorites ? "star.fill" : "star") {
                        favorites.toggle()
                        selection = []
                    }
                    .labelStyle(.iconOnly)
                }
            }
        }
        .navigationTitle("Документы")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(selecting ? "Готово" : "Выбрать") {
                    selecting.toggle()
                    selection = []
                }
                .disabled(documents.isEmpty && !selecting)
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Picker("Статус", selection: $status) {
                        Text("Все документы").tag(nil as Status?)
                        ForEach(Status.allCases) { Text($0.rawValue).tag(Optional($0)) }
                    }
                } label: { Label("Статус документа", systemImage: "list.bullet.circle") }
                Button("Фильтры документов", systemImage: "line.3.horizontal.decrease") { presentingFilters = true }
            }
            if selecting && !selection.isEmpty {
                ToolbarItem(placement: .bottomBar) {
                    Button("В избранное · \(selection.count)") {
                        bank.addFavorites(selection)
                        selecting = false
                        selection = []
                    }
                }
            }
        }
        .onChange(of: status) { _, _ in selection = [] }
        .onChange(of: pendingOnly, initial: true) { _, value in
            if value {
                status = .pending
                favorites = false
                filters = Filters()
                pendingOnly = false
            }
        }
        .sheet(isPresented: $presentingFilters) {
            NavigationStack { FiltersView(filters: $filters) }
        }
    }
}

struct FiltersView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var filters: Filters
    @State private var draft = Filters()

    var body: some View {
        Form {
            Section("Период") {
                Picker("Период", selection: $draft.period) {
                    ForEach(Period.allCases) { Text($0.rawValue).tag($0) }
                }
                if draft.period == .custom {
                    DatePicker("С", selection: $draft.from, displayedComponents: .date)
                    DatePicker("По", selection: $draft.to, displayedComponents: .date)
                }
            }
            Section("Сумма") {
                TextField("От", text: $draft.minimum).keyboardType(.decimalPad)
                TextField("До", text: $draft.maximum).keyboardType(.decimalPad)
            }
            Section("Расширенный поиск") {
                TextField("Наименование контрагента", text: $draft.party)
                TextField("УНП", text: $draft.unp)
                TextField("Счёт контрагента", text: $draft.number)
                TextField("Назначение платежа", text: $draft.purpose)
            }
            if let error = draft.error {
                Text(error).foregroundStyle(.red)
            }
            Button("Применить") { filters = draft; dismiss() }
                .disabled(draft.error != nil)
        }
        .navigationTitle("Фильтры")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Назад") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Сбросить") { draft = Filters() } }
        }
        .onAppear { draft = filters }
    }
}

struct AccountDetails: View {
    let clientName: String
    let unp: String
    let account: Account

    var body: some View {
        List {
            LabeledContent("Организация", value: clientName)
            LabeledContent("УНП", value: unp)
            LabeledContent("Номер счёта (IBAN)", value: account.id)
            LabeledContent("Банк", value: "ОАО 'СБЕР БАНК' Г.МИНСК (BPSBBY2X)")
            LabeledContent("Валюта", value: account.currency)
            ShareLink(item: "\(clientName)\nУНП: \(unp)\nIBAN: \(account.id)\nБИК: BPSBBY2X") {
                Label("Поделиться реквизитами", systemImage: "square.and.arrow.up")
            }
        }
        .navigationTitle("Реквизиты")
    }
}

struct StatementView: View {
    let bank: Bank
    let account: Account
    @State private var from = Calendar.current.date(byAdding: .month, value: -1, to: .now) ?? .now
    @State private var to = Date.now

    private var items: [Entry] {
        var filters = Filters()
        filters.period = .custom
        filters.from = from
        filters.to = to
        return bank.operations(account: account.id, filters: filters)
    }

    private var statement: String {
        (["Дата;Контрагент;Сумма;Валюта;Назначение"] + items.map { entry in
            let sign = entry.incoming ? "" : "-"
            let date = entry.date.formatted(.iso8601.year().month().day().dateSeparator(.dash))
            let values = [date, entry.party, sign + money(entry.amount ?? 0, "").trimmingCharacters(in: .whitespaces), entry.currency ?? "", entry.purpose]
            return values.map { field in
                let guarded = field.trimmingCharacters(in: .whitespaces).first.map { "=+@".contains($0) } == true ? "'" + field : field
                return "\"" + guarded.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }.joined(separator: ";")
        }).joined(separator: "\n")
    }

    var body: some View {
        Form {
            DatePicker("С", selection: $from, displayedComponents: .date)
            DatePicker("По", selection: $to, displayedComponents: .date)
            Section("Счёт \(account.id)") { Text("Операций за период: \(items.count)") }
            ShareLink(item: statement) { Label("Поделиться выпиской", systemImage: "square.and.arrow.up") }
                .disabled(Calendar.current.startOfDay(for: from) > Calendar.current.startOfDay(for: to))
        }
        .navigationTitle("Выписка")
    }
}

#Preview("Приложение") {
    RootView()
}

#Preview("Главная") {
    NavigationStack {
        HomeView(bank: Bank(), showPending: {}, openAnalysis: {}, openPayroll: {})
    }
    .tint(Theme.accent)
}

#Preview("Документы") {
    NavigationStack {
        DocumentsView(bank: Bank(), pendingOnly: .constant(false))
    }
    .tint(Theme.accent)
}
