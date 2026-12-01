package main

import (
	"encoding/json"
	"fmt"
	"io"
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
	req, err := http.NewRequestWithContext(a.ctx, http.MethodGet, a.base+"/api/agent/workspace?"+args.Encode(), nil)
	var workspace remoteWorkspace
	if err != nil {
		return workspace, err
	}
	resp, err := a.http.Do(req)
	if err != nil {
		return workspace, err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return workspace, fmt.Errorf("данные недоступны (HTTP %d). Проверьте адрес и версию сервера ChaCha", resp.StatusCode)
	}
	err = json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(&workspace)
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
			d.message("ChaCha", readable(reply.Reply), actions...)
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
			for _, account := range d.remote.Accounts {
				accounts = append(accounts, account.AccountNumber)
				body.Add(tile(navy, 12, container.NewVBox(display(account.Balance+" BYN", 24, surface),
					display(account.AccountNumber, 13, tint))))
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
			for _, doc := range d.remote.Documents {
				summary := wrapped(fmt.Sprintf("#%d · %s · %s · %s BYN", doc.ID, doc.Date, doc.Status, doc.Amount))
				body.Add(container.NewBorder(nil, nil, nil, widget.NewButton("Подробнее", func() {
					d.show(doc.Name, container.NewVBox(summary, wrapped(doc.Purpose)))
				}), title(doc.Name)))
				body.Add(summary)
			}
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

func replyTemplates(items map[string]serverTemplate) []serverTemplate {
	result := make([]serverTemplate, 0, len(items))
	for _, item := range items {
		result = append(result, item)
	}
	slices.SortFunc(result, func(a, b serverTemplate) int { return strings.Compare(a.Title, b.Title) })
	return result
}
