import SwiftUI

struct ProductsView: View {
    let bank: Bank
    let openPayroll: () -> Void

    var body: some View {
        List {
            Section("Финансы") {
                product("Депозиты", icon: "banknote", description: "Размещение свободных средств.")
                product("Кредиты", icon: "chart.line.uptrend.xyaxis", description: "Финансирование бизнеса.")
                product("Карты", icon: "creditcard", description: "Корпоративные карты.")
                NavigationLink {
                    ApplicationForm(bank: bank, kind: .product)
                } label: { Label("Заявка на продукт", systemImage: "square.and.pencil") }
            }
            Section("Обслуживание") {
                NavigationLink {
                    ApplicationForm(bank: bank, kind: .account)
                } label: { Label("Новый счёт", systemImage: "plus.rectangle") }
                product("Пакеты услуг", icon: "shippingbox", description: "Обслуживание бизнеса.")
                NavigationLink {
                    ApplicationForm(bank: bank, kind: .certificate)
                } label: { Label("Выдача справки", systemImage: "doc.text") }
            }
            Section("Сервисы для бизнеса") {
                product("Кредитные возможности", icon: "chart.bar", description: "Демо-заявка на финансирование бизнеса.")
                NavigationLink {
                    CounterpartyView(bank: bank)
                } label: { Label("Проверка контрагента", systemImage: "magnifyingglass") }
                Button(action: openPayroll) { Label("Зарплатный проект", systemImage: "person.2") }
                product("Эквайринг", icon: "point.3.connected.trianglepath.dotted", description: "Приём платежей.")
                product("Самоинкассация", icon: "banknote", description: "Приём наличных через банкомат.")
                product("BitTax", icon: "calculator", description: "Сервис бухгалтерского учёта.")
                product("Платформа inSales", icon: "cart", description: "Платформа интернет-магазина.")
            }
            Section("Справка") {
                NavigationLink { InfoView(bank: bank) } label: { Label("Информация и подсказки", systemImage: "info.circle") }
            }
        }
        .navigationTitle("Продукты и сервисы")
    }

    private func product(_ title: String, icon: String, description: String) -> some View {
        NavigationLink {
            List {
                Text(description)
                NavigationLink("Оформить демо-заявку") {
                    ApplicationForm(bank: bank, kind: .product, initialCategory: title)
                }
            }.navigationTitle(title)
        } label: { Label(title, systemImage: icon) }
    }
}

struct ApplicationForm: View {
    enum Kind: String {
        case account = "Открытие счёта", product = "Заявка на продукт", certificate = "Справка об остатках"
    }

    let bank: Bank
    let kind: Kind
    var initialCategory = ""
    @State private var category = ""
    @State private var currency = "BYN"
    @State private var matching = ""
    @State private var agreed = false
    @State private var person = ""
    @State private var position = ""
    @State private var authority = ""
    @State private var comment = ""
    @State private var mobile = ""
    @State private var workPhone = ""
    @State private var email = ""
    @State private var statementDate = Date.now
    @State private var format = "Электронный"
    @State private var review: Entry?

    private var valid: Bool {
        switch kind {
        case .account:
            !category.isEmpty && !matching.isEmpty && agreed && !person.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !authority.isEmpty
        case .product:
            !category.isEmpty && !person.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                (email.isEmpty || (email.contains("@") && email.split(separator: "@").count == 2))
        case .certificate: bank.activeAccount != nil
        }
    }

    var body: some View {
        Form {
            switch kind {
            case .account:
                Section("Детали счёта") {
                    options("Вид счёта", selection: $category, items: ["Расчётный", "Депозитный", "Карточный"])
                    options("Валюта счёта", selection: $currency, items: ["BYN", "USD", "EUR", "RUB"], placeholder: false)
                    options("Документы совпадают с ранее предоставленными?", selection: $matching, items: ["Да", "Нет"])
                    Toggle("Согласие с условиями демонстрации", isOn: $agreed)
                }
                Section("Уполномоченное лицо") {
                    TextField("ФИО", text: $person)
                    TextField("Должность", text: $position)
                    options("Действует на основании", selection: $authority, items: ["Устава", "Доверенности", "Иного документа"])
                }
            case .product:
                Section("Параметры продукта") {
                    let kinds = ["Депозиты", "Кредиты", "Карты", "Пакеты услуг", "Зарплатный проект", "Эквайринг",
                                 "Самоинкассация", "Кредитные возможности", "BitTax", "Платформа inSales"]
                    options("Вид продукта", selection: $category, items: kinds)
                    TextField("Дополнительная информация", text: $comment, axis: .vertical)
                }
                Section("Контактные данные") {
                    TextField("Фамилия, имя, отчество", text: $person)
                    TextField("Должность", text: $position)
                    TextField("Мобильный телефон", text: $mobile).keyboardType(.phonePad)
                    TextField("Рабочий телефон", text: $workPhone).keyboardType(.phonePad)
                    TextField("Электронная почта", text: $email).keyboardType(.emailAddress).textInputAutocapitalization(.never)
                }
            case .certificate:
                Section("Параметры справки") {
                    LabeledContent("Счёт", value: bank.activeAccount?.id ?? "Счёт не открыт")
                    DatePicker("Остаток на дату", selection: $statementDate, in: ...Date.now, displayedComponents: .date)
                    options("Формат", selection: $format, items: ["Электронный", "Бумажный"], placeholder: false)
                }
            }
            Section {
                Button("Проверить и отправить", action: prepare).disabled(!valid)
            } footer: {
                Text("Используйте синтетические данные.")
            }
        }
        .navigationTitle(kind.rawValue)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { if category.isEmpty { category = initialCategory } }
        .sheet(item: $review) { entry in
            NavigationStack {
                ReviewView(bank: bank, entry: entry, canSaveDraft: true, completed: clearForm)
            }
        }
    }

    private func options(_ title: String, selection: Binding<String>, items: [String], placeholder: Bool = true) -> some View {
        Picker(title, selection: selection) {
            if placeholder { Text("Выберите").tag("") }
            ForEach(items, id: \.self) { Text($0).tag($0) }
        }
    }

    private func clearForm() {
        category = initialCategory
        matching = ""
        agreed = false
        person = ""
        position = ""
        authority = ""
        comment = ""
        mobile = ""
        workPhone = ""
        email = ""
    }

    private func prepare() {
        guard valid else { return }
        let details: [String: String] = switch kind {
        case .account: ["Вид счёта": category, "Валюта": currency, "Документы совпадают": matching,
                        "Представитель": person, "Должность": position, "Основание": authority, "Согласие": "Да"]
        case .product: ["Продукт": category, "Представитель": person, "Должность": position, "Комментарий": comment,
                        "Мобильный телефон": mobile, "Рабочий телефон": workPhone, "Почта": email]
        case .certificate: ["Формат": format, "Остаток на дату": statementDate.formatted(date: .numeric, time: .omitted)]
        }
        review = Entry(title: kind.rawValue, purpose: category, account: kind == .certificate ? bank.activeAccount?.id : nil,
                       details: details.filter { !$0.value.isEmpty })
    }
}

struct CounterpartyView: View {
    let bank: Bank
    @State private var search = ""

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let results = bank.counterparties.filter {
            query.isEmpty ||
            $0.name.localizedCaseInsensitiveContains(query) ||
            $0.unp.localizedCaseInsensitiveContains(query) ||
            $0.account.localizedCaseInsensitiveContains(query)
        }
        List {
            if results.isEmpty {
                ContentUnavailableView("Контрагенты не найдены", systemImage: "magnifyingglass")
            }
            ForEach(results) { party in
                VStack(alignment: .leading, spacing: 4) {
                    Text(party.name).fontWeight(.semibold)
                    Text("УНП \(party.unp) · БИК \(party.bic)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(party.account)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
        }
        .navigationTitle("Контрагенты")
        .searchable(text: $search, prompt: "Название, УНП или IBAN")
    }
}

struct InfoView: View {
    @Bindable var bank: Bank

    var body: some View {
        List {
            Section("Демо для жюри VADAROD") {
                NavigationLink {
                    JuryPanelView(bank: bank)
                } label: {
                    Label("Пульт жюри, Сервер и Аудит-лог", systemImage: "slider.horizontal.3")
                        .fontWeight(.semibold)
                        .foregroundStyle(Theme.navy)
                }
            }

            Section("Управление") {
                item("Профиль организации", icon: "building.2") {
                    LabeledContent("Наименование", value: bank.activeClient.name)
                    LabeledContent("УНП", value: bank.activeClient.unp)
                    LabeledContent("Руководитель", value: bank.activeClient.chiefName)
                    LabeledContent("Открыто счетов", value: "\(bank.accounts.count)")
                }
                item("Уведомления", icon: "bell") { Text("На подпись: \(bank.entries.filter { $0.status == .pending }.count)") }
                item("Пароли и безопасность", icon: "lock") { Text("Подписание платёжных документов защищено одноразовым SMS-кодом (OTP_SMS).") }
                item("Журнал действий", icon: "list.bullet.rectangle") {
                    if bank.journal.isEmpty { Text("Действий пока нет") }
                    ForEach(bank.journal) { event in
                        VStack(alignment: .leading) {
                            Text(event.action)
                            Text(event.date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Обратная связь") {
                NavigationLink {
                    InboxView(bank: bank)
                } label: { Label("Написать в чат", systemImage: "bubble.left") }
                NavigationLink {
                    InboxView(bank: bank)
                } label: { Label("Переписка с банком", systemImage: "envelope") }
                NavigationLink {
                    InboxView(bank: bank, template: "Запрос справки")
                } label: { Label("Шаблоны писем", systemImage: "square.and.pencil") }
                item("Контакты", icon: "person.crop.rectangle") { Text("Для учебного обращения используйте переписку.") }
                NavigationLink {
                    RatingView()
                } label: { Label("Оценить приложение", systemImage: "star") }
            }

            Section("Справка") {
                item("Курсы валют", icon: "dollarsign.circle") { Text("USD · 3,25 BYN (учебный курс)") }
                item("Отделения на карте", icon: "map") { Text("ОАО 'СБЕР БАНК' Г.МИНСК · БИК BPSBBY2X") }
                if let acc = bank.activeAccount {
                    NavigationLink {
                        AccountDetails(clientName: bank.activeClient.name, unp: bank.activeClient.unp, account: acc)
                    } label: { Label("Реквизиты", systemImage: "doc.on.doc") }
                }
                item("Банковский день и BISS", icon: "clock") {
                    Text("«Принят банком» означает приём ЭПД в АБС и формирование ISO 20022 MX pain.001 для системы BISS. Зачисление получателю происходит после межбанковского расчёта.")
                }
                item("Политика обработки ПД", icon: "hand.raised") {
                    Text("Используются исключительно синтетические профили Хакатона. Обработка выполняется в локальном контуре без отправки данных в публичные LLM.")
                }
                item("О приложении", icon: "info.circle") { Text("СберЧад · Space Hackathon with VADAROD") }
            }
        }
        .navigationTitle("Инфо")
    }

    private func item<Content: View>(_ title: String, icon: String, @ViewBuilder content: () -> Content) -> some View {
        NavigationLink {
            List { content() }.navigationTitle(title)
        } label: { Label(title, systemImage: icon) }
    }
}

struct InboxView: View {
    let bank: Bank
    var template = ""
    @State private var message = ""

    var body: some View {
        Form {
            Section("Учебная переписка") {
                if bank.messages.isEmpty { Text("Сообщений пока нет").foregroundStyle(.secondary) }
                ForEach(bank.messages) { item in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.action)
                        Text(eventDateString(item.date)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section {
                TextField("Сообщение", text: $message, axis: .vertical)
                Button("Сохранить сообщение") {
                    let value = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty { bank.sendDemoMessage(value); message = "" }
                }
                .disabled(message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear { if message.isEmpty { message = template } }
        .navigationTitle("Переписка")
    }

    private func eventDateString(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .shortened)
    }
}

struct RatingView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage("ChaCha.rating") private var saved = 5
    @State private var rating = 5

    var body: some View {
        Form {
            Picker("Оценка", selection: $rating) {
                ForEach(1...5, id: \.self) { value in Text(String(value)).tag(value) }
            }
            Button("Сохранить") { saved = rating; dismiss() }
        }
        .onAppear { rating = saved }
        .navigationTitle("Оценка")
    }
}

#Preview("Продукты") {
    NavigationStack {
        ProductsView(bank: Bank(), openPayroll: {})
    }
    .tint(Theme.accent)
}

#Preview("Инфо") {
    NavigationStack {
        InfoView(bank: Bank())
    }
    .tint(Theme.accent)
}
