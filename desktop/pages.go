package main

import (
	"fmt"
	"net/url"
	"sort"
	"strings"
	"time"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/container"
	"fyne.io/fyne/v2/widget"
)

func (d *Desktop) render() {
	var content fyne.CanvasObject
	switch d.page {
	case "Документы":
		content = d.documents()
	case "Карты":
		content = d.cards()
	case "Счета":
		content = d.accounts()
	case "Контрагенты":
		content = d.parties()
	case "Сервисы":
		content = d.products()
	case "Налоги":
		content = d.tax()
	case "Поиск":
		content = d.searchPage()
	case "Помощь":
		content = d.help()
	default:
		content = d.overview()
	}
	for name, button := range d.nav {
		button.Importance = widget.LowImportance
		if name == d.page {
			button.Importance = widget.HighImportance
		}
		button.Refresh()
	}
	d.workspace.SetText("Бизнес-банк · " + d.modeLabel())
	localTitle := "Данные локального банка"
	if d.server == nil {
		localTitle = d.org().Name
	}
	body := container.NewVBox(display(d.page, 32, ink))
	if d.server != nil {
		switch d.page {
		case "Обзор", "Счета", "Документы", "Контрагенты":
			page := d.page
			selector := container.NewGridWithColumns(2,
				widget.NewButton("Серверный профиль", func() { d.showLocalBank[page] = false; d.render() }),
				widget.NewButton("Локальная организация", func() { d.showLocalBank[page] = true; d.render() }))
			body.Add(selector)
			if !d.showLocalBank[page] {
				content = d.serverPanel()
				localTitle = ""
			}
		}
	}
	if localTitle != "" {
		body.Add(widget.NewLabel(localTitle))
	}
	body.Add(content)
	d.root.Objects = []fyne.CanvasObject{container.NewVScroll(container.NewPadded(body))}
	d.root.Refresh()
}

func panel(heading, detail string, items ...fyne.CanvasObject) *widget.Card {
	return widget.NewCard(heading, detail, tile(surface, 12, container.NewVBox(items...)))
}

func (d *Desktop) overview() fyne.CanvasObject {
	org := d.org()
	var total int64
	for _, a := range org.Accounts {
		total += a.Available
	}
	documents := listDocuments(org, "", "", false)
	recent := d.documentRows(documents[:min(4, len(documents))])
	return container.NewVBox(
		tile(navy, 16, container.NewVBox(display("Доступно на счетах", 15, tint), display(money(total), 35, surface))),
		container.NewGridWithColumns(2,
			primary("Перевод на карту", func() { d.transfer(true, "") }),
			widget.NewButton("Платёж поставщику", func() { d.transfer(false, "") })),
		panel("Последние документы", "", recent, widget.NewButton("Все документы", func() { d.navigate("Документы") })),
		panel("Прогноз до конца месяца", "", wrapped("В расчёт входит известный расход на аренду."),
			widget.NewButton("Спросить ChaCha", func() { d.prompt.SetText("Хватит ли денег до конца месяца?") })))
}

func (d *Desktop) documentRows(documents []Document) *fyne.Container {
	result := container.NewVBox()
	if len(documents) == 0 {
		result.Add(wrapped("Документы по этим условиям не найдены."))
	}
	org := d.org().ID
	for _, doc := range documents {
		label := doc.Recipient
		if doc.Favorite {
			label = "★ " + label
		}
		if doc.Priority {
			label = "Приоритет · " + label
		}
		summary := doc.Date + " · " + doc.Status
		if doc.Amount > 0 {
			summary += " · " + money(doc.Amount)
		}
		result.Add(container.NewBorder(nil, nil, nil,
			widget.NewButton("Открыть", func() { d.openDraft(org, doc) }),
			container.NewVBox(title(label), wrapped(summary+"\n"+doc.Purpose))))
	}
	return result
}

func (d *Desktop) documents() fyne.CanvasObject {
	query := widget.NewEntry()
	query.SetPlaceHolder("Получатель, номер, тип или назначение")
	status := widget.NewSelect([]string{"Все", draft, accepted, executed, rejected}, nil)
	status.SetSelected("Все")
	favorites := widget.NewCheck("Избранное", nil)
	from, to := widget.NewEntry(), widget.NewEntry()
	from.SetPlaceHolder("С YYYY-MM-DD")
	to.SetPlaceHolder("По YYYY-MM-DD")
	filterError := wrapped("")
	list := container.NewVBox()
	summary := wrapped("")
	apply := func() {
		for _, date := range []string{from.Text, to.Text} {
			if date == "" {
				continue
			}
			if _, err := time.Parse("2006-01-02", date); err != nil {
				filterError.SetText("Укажите дату в формате YYYY-MM-DD")
				return
			}
		}
		if from.Text != "" && to.Text != "" && from.Text > to.Text {
			filterError.SetText("Проверьте границы периода")
			return
		}
		filterError.SetText("")
		selected := status.Selected
		if selected == "Все" {
			selected = ""
		}
		result := listDocuments(d.org(), selected, query.Text, favorites.Checked)
		filtered := result[:0]
		for _, doc := range result {
			if (from.Text == "" || doc.Date >= from.Text) && (to.Text == "" || doc.Date <= to.Text) {
				filtered = append(filtered, doc)
			}
		}
		sort.SliceStable(filtered, func(i, j int) bool { return filtered[i].Priority && !filtered[j].Priority })
		var total int64
		count := 0
		byRecipient := map[string]int64{}
		for _, doc := range filtered {
			if doc.Status == executed && doc.Amount > 0 {
				total += doc.Amount
				count++
				byRecipient[doc.Recipient] += doc.Amount
			}
		}
		names := make([]string, 0, len(byRecipient))
		for name := range byRecipient {
			names = append(names, name)
		}
		sort.Slice(names, func(i, j int) bool {
			if byRecipient[names[i]] == byRecipient[names[j]] {
				return names[i] < names[j]
			}
			return byRecipient[names[i]] > byRecipient[names[j]]
		})
		text := fmt.Sprintf("Документов: %d · исполненных платежей: %d · исходящие: %s", len(filtered), count, money(total))
		for _, name := range names {
			text += "\n" + name + " · " + money(byRecipient[name])
		}
		summary.SetText(text)
		list.Objects = []fyne.CanvasObject{d.documentRows(filtered)}
		list.Refresh()
	}
	apply()
	query.OnSubmitted = func(string) { apply() }
	return container.NewVBox(
		panel("Документы", "Поручения, переводы, заявки и заявления",
			query, container.NewGridWithColumns(2, from, to),
			container.NewHBox(status, favorites, widget.NewButton("Применить", apply)), filterError,
			container.NewHBox(widget.NewButton("Обновить статусы", func() { d.current = d.engine.snapshot(); apply() }),
				widget.NewButton("Новое поручение", func() { d.transfer(false, "") }))),
		panel("Статистика по фильтру", "", summary), list)
}

func (d *Desktop) cards() fyne.CanvasObject {
	content := container.NewVBox(title("Карты"))
	for _, c := range d.org().Cards {
		status := "Активна"
		if c.Blocked {
			status = "Заблокирована"
		}
		fund := widget.NewButton("Пополнить", func() { d.transfer(true, c.ID) })
		if c.Blocked {
			fund.Disable()
		}
		toggle := "Заблокировать"
		if c.Blocked {
			toggle = "Разблокировать"
		}
		content.Add(panel(c.Name+" •• "+c.Last4, status, wrapped("Лимит: "+money(c.Limit)),
			container.NewHBox(fund, widget.NewButton("Лимит", func() { d.editCard(c) }),
				widget.NewButton(toggle, func() {
					_, err := d.act(Action{Op: "card_block", Target: c.ID})
					d.report(err)
				}))))
	}
	var transfers []Document
	for _, doc := range d.org().Documents {
		if doc.Type == "Перевод на карту" {
			transfers = append(transfers, doc)
		}
	}
	content.Add(panel("Операции по картам", "", d.documentRows(transfers)))
	return content
}

func (d *Desktop) accounts() fyne.CanvasObject {
	content := container.NewVBox(title("Счета"))
	for _, a := range d.org().Accounts {
		content.Add(panel(a.Name+" "+a.Number, "", title(money(a.Available)), widget.NewButton("Переименовать", func() {
			entry := widget.NewEntry()
			entry.SetText(a.Name)
			d.form("Название счёта", "Сохранить", []*widget.FormItem{widget.NewFormItem("Название", entry)}, func() error {
				_, err := d.act(Action{Op: "rename_account", Account: a.ID, Name: entry.Text})
				return err
			}, nil)
		})))
	}
	return content
}

func (d *Desktop) parties() fyne.CanvasObject {
	content := container.NewVBox(title("Контрагенты"))
	for _, p := range d.org().Parties {
		content.Add(panel(p.Name, p.UNP+" · "+p.Sector, widget.NewButton("Проверить", func() {
			d.show("Проверка контрагента", wrapped(p.Name+" · "+p.UNP+" · "+p.Sector+
				"\nДата: "+time.Now().Format("2006-01-02")+"\nИсточник: демонстрационный справочник ChaCha"+
				"\nГосреестры не подключены. Данных для оценки финансового состояния недостаточно."))
		})))
	}
	return content
}

func (d *Desktop) products() fyne.CanvasObject {
	content := container.NewVBox(title("Продукты и сервисы"))
	org := d.org()
	add := func(product string) {
		result, err := d.act(Action{Op: "prepare_request", Target: product})
		if err != nil {
			d.report(err)
			return
		}
		d.openDraft(org.ID, *result.Draft)
	}
	for _, product := range [][2]string{{"salary", "Зарплатный проект"}, {"currency", "Валютный счёт"},
		{"deposit", "Депозит для бизнеса"}, {"merchant", "Торговый эквайринг"}} {
		content.Add(panel(product[1], "", widget.NewButton("Подготовить заявку", func() { add(product[0]) })))
	}
	var count int64
	month := time.Now().Format("2006-01")
	var salary []Document
	for _, doc := range org.Documents {
		if doc.Status == executed && doc.Amount > 0 && strings.HasPrefix(doc.Date, month) {
			count++
		}
		if doc.Purpose == "Зарплатный проект" {
			salary = append(salary, doc)
		}
	}
	content.Add(panel("Пакеты услуг", "Текущий пакет: "+org.Package,
		wrapped(fmt.Sprintf("Демонстрационные тарифы · %d операций за месяц\nСтарт: %s · Бизнес: %s", count, money(count*180), money(750+count*45))),
		widget.NewButton("Заявка на смену пакета", func() { add("package") })))
	content.Add(panel("Заявки на зарплатный проект", "", d.documentRows(salary)))
	return content
}

func (d *Desktop) tax() fyne.CanvasObject {
	settings := widget.NewButton("Настроить адрес BiTax", d.editSettings)
	var action fyne.CanvasObject = settings
	if d.settings.TaxPortalURL != "" {
		if address, err := url.Parse(d.settings.TaxPortalURL); err == nil {
			action = widget.NewHyperlink("Открыть BiTax в браузере", address)
		}
	}
	return panel("Налоги", "Налоговый расчёт и внешние сервисы",
		wrapped("Для расчёта нужны налоговый режим, период, доходы и расходы, а также уплаченные авансы."),
		action, widget.NewButton("Открыть документы", func() { d.navigate("Документы") }))
}

func (d *Desktop) searchPage() fyne.CanvasObject {
	query := widget.NewEntry()
	query.SetPlaceHolder("Поисковый запрос без реквизитов и личных данных")
	fail := wrapped("")
	open := func() {
		text := strings.TrimSpace(query.Text)
		if text == "" {
			fail.SetText("Введите поисковый запрос")
			return
		}
		address := &url.URL{Scheme: "https", Host: "duckduckgo.com", RawQuery: url.Values{"q": {text}}.Encode()}
		if err := fyne.CurrentApp().OpenURL(address); err != nil {
			fail.SetText("Не удалось открыть браузер. " + err.Error())
		}
	}
	return container.NewVBox(
		panel("Поиск по банку", "Платежи, документы и контрагенты",
			widget.NewButton("Документы", func() { d.navigate("Документы") }),
			widget.NewButton("Контрагенты", func() { d.navigate("Контрагенты") })),
		panel("Поиск в интернете", "Запрос отправится в браузер после нажатия кнопки", query, primary("Открыть поиск", open), fail))
}

func (d *Desktop) help() fyne.CanvasObject {
	log := container.NewVBox()
	for i, count := len(d.current.Log)-1, 0; i >= 0 && count < 15; i-- {
		item := d.current.Log[i]
		if item.Organization != d.current.Active {
			continue
		}
		log.Add(wrapped(item.Time + " · " + item.Event + " · " + item.Document + " " + item.Method))
		count++
	}
	if len(log.Objects) == 0 {
		log.Add(wrapped("Подтверждения и отправка появятся здесь."))
	}
	if d.server != nil {
		return container.NewVBox(
			panel("Демо для жюри", "Все действия в симуляторе",
				primary("Журнал серверного агента", d.showAgentAudit),
				widget.NewButton("Настроить сбой API 500", d.showFaultControls)),
			panel("Журнал локального банка", "", log))
	}
	return container.NewVBox(panel("Помощь", "",
		wrapped("Рабочий график приёма для примера: понедельник–пятница, 09:00–17:00."),
		wrapped("Карта подтверждается тестовым SMS-кодом. Поручение и заявка — имитацией ЭЦП.")),
		panel("Журнал действий", "", log))
}
