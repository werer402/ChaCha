package main

import (
	"fmt"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/container"
	"fyne.io/fyne/v2/widget"
)

type remoteWorkspace struct {
	Name      string
	Accounts  []struct{ AccountNumber, Balance string }
	Documents []struct {
		ID                                  int
		Name, Status, Date, Amount, Purpose string
	}
	Counterparties []struct{ Name, Unp, Account, Bank, Bic string }
	Templates      []serverTemplate
}

func (a *serverAgent) workspace() (remoteWorkspace, error) {
	args := url.Values{"sessionId": {a.sessionID}, "clientId": {strconv.Itoa(a.clientID)}}
	var workspace remoteWorkspace
	err := a.jsonEndpoint(http.MethodGet, "/api/agent/workspace?"+args.Encode(), nil, &workspace)
	return workspace, err
}

func (d *Desktop) resetServerWorkspace() {
	d.remote = nil
	d.serverAccount = ""
	d.remoteErr = ""
	d.remoteLoading = false
	d.serverTemplates = nil
}

func (d *Desktop) refreshServerWorkspace() {
	if d.server == nil || d.remoteLoading {
		return
	}
	d.remoteLoading = true
	d.remoteErr = ""
	server := d.server
	go func() {
		workspace, err := server.workspace()
		fyne.Do(func() {
			if server.ctx.Err() != nil || d.server != server {
				return
			}
			d.remoteLoading = false
			if err != nil {
				d.remoteErr = err.Error()
			} else {
				d.remote = &workspace
			}
			d.render()
		})
	}()
}

func readable(text string) string {
	return strings.NewReplacer("**", "", "### ", "", "## ", "", "\x60", "").Replace(text)
}

func (d *Desktop) sendRemote(query string) {
	server := d.server
	account := d.serverAccount
	d.prompt.SetText("")
	d.message("Вы", query)
	d.send.Disable()
	d.mode.SetText("Выполняю запрос…")
	timeline := container.NewVBox(title("Ход работы"))
	d.messages.Add(tile(tint, 12, timeline))
	d.scroll.ScrollToBottom()
	go func() {
		reply, err := server.stream(query, func(label string) {
			fyne.Do(func() {
				if d.server == server && server.ctx.Err() == nil {
					timeline.Add(wrapped(label))
					d.scroll.ScrollToBottom()
				}
			})
		}, account)
		fyne.Do(func() {
			if d.server != server || server.ctx.Err() != nil {
				return
			}
			d.send.Enable()
			d.mode.SetText(d.modeLabel())
			if err != nil {
				d.message("ChaCha", "Запрос не завершён. Проверьте, запущен ли сервер ChaCha и правильно ли указан его адрес в настройках. Перед повтором платежа проверьте документы.\n\nПричина: "+err.Error(),
					widget.NewButton("Вернуть запрос", func() { d.prompt.SetText(query) }))
				d.refreshServerWorkspace()
				return
			}
			var actions []fyne.CanvasObject
			if reply.RepeatPrompt != "" {
				actions = append(actions, primary("Подготовить повтор", func() {
					d.prompt.SetText(reply.RepeatPrompt)
					d.win.Canvas().Focus(d.prompt)
				}))
			}
			if reply.Trace.Intent != "" {
				actions = append(actions, widget.NewButton("Разбор ответа", func() { d.showReport(reply) }))
			}
			show := func() {}
			if reply.Draft != nil {
				show = func() {
					server.showPayment(reply.Draft, func(who, text string) {
						d.message(who, readable(text))
						d.refreshServerWorkspace()
					})
				}
				actions = append(actions, primary("Проверить платёж", show))
			}
			if len(reply.TemplateDrafts) > 0 {
				if d.serverTemplates == nil {
					d.serverTemplates = make(map[string]serverTemplate)
				}
				for _, item := range reply.TemplateDrafts {
					d.serverTemplates[item.ID] = item
				}
				d.showLocalBank["Документы"] = false
				d.navigate("Документы")
				action := func() { server.showTemplates(reply.TemplateDrafts) }
				actions = append(actions, primary("Открыть заполненные шаблоны", action))
			}
			heading := "ChaCha"
			if reply.Tag != "" {
				heading = reply.Tag
			}
			d.message(heading, readable(reply.Reply), actions...)
			d.refreshServerWorkspace()
			show()
		})
	}()
}

func (d *Desktop) serverPanel() fyne.CanvasObject {
	body := container.NewVBox()
	if d.remoteLoading {
		body.Add(widget.NewProgressBarInfinite())
	}
	if d.remoteErr != "" {
		body.Add(wrapped("Проверьте подключение к серверу. " + d.remoteErr))
	}
	if d.remote == nil {
		body.Add(wrapped("Здесь появятся данные профиля, с которым работает ассистент."))
	} else {
		body.Add(wrapped(d.remote.Name))
		switch d.page {
		case "Обзор", "Счета":
			var accounts []string
			var total int64
			for _, account := range d.remote.Accounts {
				accounts = append(accounts, account.AccountNumber)
				if amount, err := balanceCents(account.Balance); err == nil {
					total += amount
				}
			}
			if d.page == "Обзор" && len(accounts) > 0 {
				body.Add(tile(navy, 16, container.NewVBox(
					display("Доступно на счетах", 15, tint), display(money(total), 34, surface))))
				body.Add(container.NewGridWithColumns(2,
					widget.NewButton(fmt.Sprintf("Счета · %d", len(accounts)), func() { d.navigate("Счета") }),
					widget.NewButton("Последние документы", func() { d.navigate("Документы") })))
			}
			if d.page == "Счета" {
				for _, account := range d.remote.Accounts {
					body.Add(tile(navy, 12, container.NewVBox(display(account.Balance+" BYN", 24, surface),
						display(account.AccountNumber, 13, tint))))
				}
			}
			if len(accounts) > 0 {
				selectAccount := widget.NewSelect(accounts, nil)
				if slices.Contains(accounts, d.serverAccount) {
					selectAccount.SetSelected(d.serverAccount)
				} else {
					selectAccount.SetSelectedIndex(0)
				}
				selectAccount.OnChanged = func(value string) { d.serverAccount = value }
				body.Add(container.NewVBox(title("Счёт списания для ассистента"), selectAccount))
			}
		case "Документы":
			views := make(map[string]serverTemplate, len(d.serverTemplates)+len(d.remote.Templates))
			for id, item := range d.serverTemplates {
				views[id] = item
			}
			for _, item := range d.remote.Templates {
				views[item.ID] = item
			}
			for _, item := range replyTemplates(views) {
				body.Add(widget.NewButton(item.Title+" · Черновик", func() {
					d.server.showTemplates([]serverTemplate{item})
				}))
			}
			filter := widget.NewEntry()
			filter.SetPlaceHolder("Поиск по номеру, получателю, статусу или назначению")
			results := container.NewVBox()
			populate := func(query string) {
				results.RemoveAll()
				for _, doc := range d.remote.Documents {
					haystack := fmt.Sprintf("%d %s %s %s %s", doc.ID, doc.Name, doc.Status, doc.Purpose, doc.Date)
					if !strings.Contains(strings.ToLower(haystack), strings.ToLower(strings.TrimSpace(query))) {
						continue
					}
					summary := fmt.Sprintf("#%d · %s · %s", doc.ID, doc.Date, doc.Status)
					if doc.Amount != "" {
						summary += " · " + doc.Amount + " BYN"
					}
					details := container.NewVBox(title(doc.Name), wrapped(summary))
					results.Add(tile(background, 10, container.NewBorder(nil, nil, nil, widget.NewButton("Подробнее", func() {
						d.show(doc.Name, container.NewVBox(wrapped(summary), wrapped(doc.Purpose)))
					}), details)))
				}
				if len(results.Objects) == 0 {
					results.Add(wrapped("Документы по этому запросу не найдены."))
				}
			}
			filter.OnChanged = populate
			populate("")
			body.Add(filter)
			body.Add(results)
		case "Контрагенты":
			for _, p := range d.remote.Counterparties {
				body.Add(container.NewBorder(nil, nil, nil, widget.NewButton("Реквизиты", func() {
					d.show("Запись в справочнике", wrapped(p.Name+"\nУНП: "+p.Unp+"\nСчёт: "+p.Account+"\nБанк: "+p.Bank+" · "+p.Bic+"\nИсточник: справочник банковского симулятора"))
				}), title(p.Name)))
			}
		}
	}
	body.Add(widget.NewButton("Обновить данные сервера", d.refreshServerWorkspace))
	return panel("Данные ассистента", "Серверный банковский симулятор", body)
}

func balanceCents(value string) (int64, error) {
	before, after, ok := strings.Cut(value, ".")
	if !ok || len(after) != 2 {
		return 0, fmt.Errorf("неверный формат остатка")
	}
	return strconv.ParseInt(before+after, 10, 64)
}

func replyTemplates(items map[string]serverTemplate) []serverTemplate {
	result := make([]serverTemplate, 0, len(items))
	for _, item := range items {
		result = append(result, item)
	}
	slices.SortFunc(result, func(a, b serverTemplate) int { return strings.Compare(a.Title, b.Title) })
	return result
}
