import SwiftUI

enum Theme {
    static let navy = Color(red: 0.10, green: 0.15, blue: 0.27)
    static let amber = Color(red: 0.99, green: 0.79, blue: 0.49)
    static let accent = Color(red: 0.49, green: 0.26, blue: 0.08)
}

enum Page: Hashable {
    case home, documents, create, products, info
}

@main struct ChaChaApp: App {
    @State private var bank = Bank()
    @State private var page: Page = .home
    @State private var pendingOnly = false

    var body: some Scene {
        WindowGroup {
            TabView(selection: $page) {
                NavigationStack {
                    HomeView(bank: bank, showPending: {
                        pendingOnly = true
                        page = .documents
                    })
                }
                .tabItem { Label("Главная", systemImage: "house") }.tag(Page.home)

                NavigationStack { DocumentsView(bank: bank, pendingOnly: $pendingOnly) }
                    .tabItem { Label("Документы", systemImage: "doc.on.doc") }.tag(Page.documents)

                NavigationStack { PaymentsView(bank: bank) }
                    .tabItem { Label("Создать", systemImage: "plus.square") }.tag(Page.create)

                NavigationStack { ProductsView(bank: bank) }
                    .tabItem { Label("Продукты", systemImage: "square.grid.2x2") }.tag(Page.products)

                NavigationStack { InfoView(bank: bank) }
                    .tabItem { Label("Инфо", systemImage: "info.circle") }.tag(Page.info)
            }
            .tint(Theme.accent)
        }
    }
}

struct HomeView: View {
    @Bindable var bank: Bank
    let showPending: () -> Void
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
                accountCard
                    .listRowInsets(EdgeInsets())
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)

                Button(action: showPending) {
                    Label("На подпись · \(bank.entries.filter { $0.status == .pending }.count)", systemImage: "signature")
                }
                Button { sheet = .inbox } label: { Label("Переписка", systemImage: "envelope") }
            } header: {
                Label("Студия Демо", systemImage: "building.2")
                    .accessibilityLabel("Демо-организация Студия Демо")
            }

            Section {
                Picker("Операции", selection: $direction) {
                    ForEach(Direction.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowSeparator(.hidden)
                let items = bank.operations(account: bank.activeAccount.id, direction: direction, filters: filters)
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
        .navigationTitle("Главная")
        .sheet(item: $sheet) { item in
            NavigationStack {
                switch item {
                case .filters: FiltersView(filters: $filters)
                case .account: AccountDetails(account: bank.activeAccount)
                case .statement: StatementView(bank: bank, account: bank.activeAccount)
                case .inbox: InboxView(bank: bank)
                }
            }
        }
    }

    private var accountCard: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Text("Расчётный счёт").font(.subheadline)
                Spacer()
                Menu {
                    Picker("Счёт", selection: $bank.selectedAccount) {
                        ForEach(bank.accounts) { Text($0.name).tag($0.id) }
                    }
                } label: {
                    Label(bank.activeAccount.name, systemImage: "chevron.up.chevron.down")
                        .font(.subheadline.weight(.semibold))
                }
                .tint(Theme.amber)
            }
            VStack(alignment: .leading, spacing: 5) {
                Text(money(bank.activeAccount.balance, bank.activeAccount.currency))
                    .font(.system(.largeTitle, design: .monospaced, weight: .semibold))
                    .minimumScaleFactor(0.65).lineLimit(1)
                    .accessibilityIdentifier("account-balance")
                Text(bank.activeAccount.id).font(.footnote.monospaced()).foregroundStyle(.white.opacity(0.76))
            }
            HStack {
                Button("Реквизиты", systemImage: "doc.on.doc") { sheet = .account }
                Button("Выписка", systemImage: "list.bullet.rectangle") { sheet = .statement }
            }
            .buttonStyle(.bordered)
            .tint(Theme.amber)
            .font(.footnote.weight(.semibold))
        }
        .padding(18)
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
                Text(entry.status.caption).foregroundStyle(Theme.accent)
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
                    Text(status?.rawValue ?? "Все документы")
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
    let account: Account

    var body: some View {
        List {
            LabeledContent("Организация", value: "Студия Демо")
            LabeledContent("Номер счёта", value: account.id)
            LabeledContent("Валюта", value: account.currency)
            ShareLink(item: account.id) { Label("Поделиться реквизитами", systemImage: "square.and.arrow.up") }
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
