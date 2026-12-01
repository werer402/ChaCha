package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/container"
	"fyne.io/fyne/v2/dialog"
	"fyne.io/fyne/v2/widget"
)

func (a *serverAgent) jsonEndpoint(method, path string, body, result any) error {
	var payload []byte
	if body != nil {
		var err error
		payload, err = json.Marshal(body)
		if err != nil {
			return err
		}
	}
	req, err := http.NewRequestWithContext(a.ctx, method, a.base+path, bytes.NewReader(payload))
	if err != nil {
		return err
	}
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	response, err := a.http.Do(req)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return fmt.Errorf("сервер вернул HTTP %d. Проверьте подключение и настройки демо", response.StatusCode)
	}
	return json.NewDecoder(io.LimitReader(response.Body, 1<<20)).Decode(result)
}

func (d *Desktop) showReport(reply serverResult) {
	body := container.NewVBox()
	add := func(heading string, lines []string) {
		if len(lines) == 0 {
			return
		}
		group := container.NewVBox(title(heading))
		for _, line := range lines {
			group.Add(wrapped(readable(line)))
		}
		body.Add(tile(surface, 12, group))
	}
	if reply.Trace.DecisionReason != "" {
		add("Основание вывода", []string{reply.Trace.DecisionReason})
	}
	add("Подтверждённые данные", reply.Trace.Facts)
	add("Допущения", reply.Trace.Assumptions)
	add("Чего не хватает", reply.Trace.Gaps)
	calls := make([]string, 0, len(reply.Trace.APICalls))
	for _, call := range reply.Trace.APICalls {
		calls = append(calls, call.Summary+" · "+call.RequestID)
	}
	add("Вызовы банка", calls)
	if len(calls) == 0 {
		add("Шаги", reply.Steps)
	}
	if reply.Footnote != "" {
		add("Источник", []string{reply.Footnote})
	}
	box := dialog.NewCustom("Как агент пришёл к ответу", "Закрыть", container.NewVScroll(body), d.win)
	box.Resize(fyne.NewSize(720, 550))
	box.Show()
}

type auditEvent struct {
	Timestamp, EventType, Method, Endpoint, Summary, RequestID string
	StatusCode                                                 int
}

func (d *Desktop) showAgentAudit() {
	agent := d.server
	if agent == nil {
		return
	}
	list := container.NewVBox(wrapped("Загружаю журнал текущего диалога…"))
	box := dialog.NewCustom("Журнал серверного агента", "Закрыть", container.NewVScroll(list), d.win)
	box.Resize(fyne.NewSize(760, 550))
	box.Show()
	go func() {
		query := url.Values{"clientId": {strconv.Itoa(agent.clientID)}, "sessionId": {agent.sessionID}, "limit": {"60"}}
		var events []auditEvent
		err := agent.jsonEndpoint(http.MethodGet, "/api/audit/logs?"+query.Encode(), nil, &events)
		fyne.Do(func() {
			if agent.ctx.Err() != nil {
				return
			}
			list.RemoveAll()
			if err != nil {
				list.Add(wrapped("Журнал недоступен. " + err.Error()))
				return
			}
			for _, event := range events {
				details := []string{event.Timestamp}
				if event.Method != "" {
					details = append(details, fmt.Sprintf("%s %s → HTTP %d", event.Method, event.Endpoint, event.StatusCode))
				}
				if event.RequestID != "" {
					details = append(details, "Запрос "+event.RequestID)
				}
				list.Add(tile(surface, 12, container.NewVBox(title(event.EventType), wrapped(event.Summary), wrapped(strings.Join(details, "\n")))))
			}
			if len(events) == 0 {
				list.Add(wrapped("В этом диалоге пока нет записей. Запустите поиск или подготовьте платёж."))
			}
		})
	}()
}

func (d *Desktop) showFaultControls() {
	agent := d.server
	if agent == nil {
		return
	}
	message := wrapped("Загружаю текущие настройки…")
	checks := map[string]*widget.Check{}
	var fields []fyne.CanvasObject
	for _, item := range [][2]string{{"documents500", "Документы и история"}, {"balance500", "Остатки по счетам"},
		{"counterparties500", "Справочник контрагентов"}, {"sign500", "SMS и подписание"}} {
		checks[item[0]] = widget.NewCheck(item[1], nil)
		checks[item[0]].Disable()
		fields = append(fields, checks[item[0]])
	}
	save := primary("Применить к демосерверу", nil)
	save.Disable()
	save.OnTapped = func() {
		flags := make(map[string]bool, len(checks))
		for name, control := range checks {
			flags[name] = control.Checked
		}
		save.Disable()
		go func() {
			var applied map[string]bool
			err := agent.jsonEndpoint(http.MethodPost, "/api/demo/faults", flags, &applied)
			fyne.Do(func() {
				if agent.ctx.Err() != nil {
					return
				}
				save.Enable()
				if err != nil {
					message.SetText("Настройки не применены. " + err.Error())
					return
				}
				message.SetText("Сохранено. Отправьте запрос в чат. Чтобы снять сбой, уберите галочку и примените снова.")
			})
		}()
	}
	fields = append(fields, message, save)
	d.show("Симуляция ошибки API 500", container.NewVBox(fields...))
	go func() {
		var state map[string]bool
		err := agent.jsonEndpoint(http.MethodGet, "/api/demo/faults", nil, &state)
		fyne.Do(func() {
			if agent.ctx.Err() != nil {
				return
			}
			if err != nil {
				message.SetText("Настройки недоступны. " + err.Error())
				return
			}
			for name, control := range checks {
				control.SetChecked(state[name])
				control.Enable()
			}
			save.Enable()
			message.SetText("Включённые операции будут отвечать с кодом HTTP 500.")
		})
	}()
}
