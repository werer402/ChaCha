package main

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/container"
	"fyne.io/fyne/v2/dialog"
	"fyne.io/fyne/v2/widget"
)

type serverDraft struct {
	DocumentID                                                              int
	CustomerAccount, CounterpartyName, CounterpartyUnp, CounterpartyAccount string
	CounterpartyBank, CounterpartyBic, Amount, Currency, Purpose, Status    string
}

type serverTemplate struct {
	ID     string
	Title  string
	Fields []struct{ Label, Value string }
}

type serverTrace struct {
	Intent, Engine, DecisionReason string
	Facts, Assumptions, Gaps       []string
	APICalls                       []struct{ Summary, RequestID string }
}

type serverResult struct {
	Reply, Tag, TagStyle, Footnote, RepeatPrompt string
	Steps                                        []string
	Trace                                        serverTrace
	Draft                                        *serverDraft
	TemplateDrafts                               []serverTemplate
}

type serverAgent struct {
	base, sessionID string
	clientID        int
	http            *http.Client
	ctx             context.Context
	win             fyne.Window
	cancel          context.CancelFunc
}

func newServerAgent(ctx context.Context, win fyne.Window, base string, clientID int) (*serverAgent, error) {
	address, err := url.Parse(base)
	if err != nil || (address.Scheme != "http" && address.Scheme != "https") || address.Hostname() == "" || address.User != nil || address.RawQuery != "" || address.Fragment != "" {
		return nil, errors.New("укажите HTTP(S)-адрес сервера ChaCha")
	}
	ctx, cancel := context.WithCancel(ctx)
	return &serverAgent{
		base: strings.TrimRight(base, "/"), sessionID: nonce(), clientID: clientID,
		http: &http.Client{Timeout: 100 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }},
		ctx:  ctx, cancel: cancel, win: win,
	}, nil
}

func (a *serverAgent) request(path string, payload map[string]any) (*http.Response, error) {
	payload["sessionId"], payload["clientId"] = a.sessionID, a.clientID
	body, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	req, err := http.NewRequestWithContext(a.ctx, http.MethodPost, a.base+"/api/agent/"+path, bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	req.Header.Set("Content-Type", "application/json")
	resp, err := a.http.Do(req)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode == http.StatusOK {
		return resp, nil
	}
	defer resp.Body.Close()
	var remote struct{ Detail string }
	_ = json.NewDecoder(io.LimitReader(resp.Body, 65536)).Decode(&remote)
	if remote.Detail == "" {
		remote.Detail = fmt.Sprintf("сервер вернул HTTP %d", resp.StatusCode)
	}
	return nil, errors.New(remote.Detail)
}

func (a *serverAgent) stream(text string, onStep func(string), account ...string) (serverResult, error) {
	payload := map[string]any{"message": text}
	if len(account) > 0 && account[0] != "" {
		payload["preferredAccount"] = account[0]
	}
	resp, err := a.request("chat/stream", payload)
	if err != nil {
		return serverResult{}, err
	}
	defer resp.Body.Close()
	scanner := bufio.NewScanner(resp.Body)
	scanner.Buffer(make([]byte, 4096), 1<<20)
	for scanner.Scan() {
		var event struct {
			Type, Label string
			Response    serverResult
		}
		if err := json.Unmarshal(scanner.Bytes(), &event); err != nil {
			return serverResult{}, err
		}
		switch event.Type {
		case "step":
			onStep(event.Label)
		case "result":
			return event.Response, nil
		case "error":
			return serverResult{}, errors.New(event.Label)
		}
	}
	if err := scanner.Err(); err != nil {
		return serverResult{}, err
	}
	return serverResult{}, errors.New("сервер завершил ответ без результата")
}

func (a *serverAgent) action(path string, payload map[string]any, result any) error {
	resp, err := a.request(path, payload)
	if err != nil {
		return err
	}
	defer resp.Body.Close()
	return json.NewDecoder(io.LimitReader(resp.Body, 1<<20)).Decode(result)
}

func (a *serverAgent) showTemplates(templates []serverTemplate) {
	list := container.NewVBox()
	for _, template := range templates {
		rows := container.NewVBox(title(template.Title), wrapped("Черновик"))
		for _, field := range template.Fields {
			value := field.Value
			if value == "" {
				value = "Не заполнено"
			}
			rows.Add(wrapped(field.Label + " · " + value))
		}
		list.Add(rows)
		list.Add(widget.NewSeparator())
	}
	box := dialog.NewCustom("Режим документов", "Закрыть", container.NewVScroll(list), a.win)
	box.Resize(fyne.NewSize(680, 520))
	box.Show()
}

func (a *serverAgent) showPayment(d *serverDraft, message func(string, string)) {
	otp := widget.NewEntry()
	otp.SetPlaceHolder("Шесть цифр")
	otp.Hide()
	options := container.NewVBox()
	status := wrapped("")
	status.Hide()
	setStatus := func(text string) {
		status.SetText(text)
		if text == "" {
			status.Hide()
		} else {
			status.Show()
		}
	}
	amount := tile(navy, 14, container.NewVBox(
		display("К подтверждению", 15, tint), display(d.Amount+" "+d.Currency, 29, surface),
		display(d.CounterpartyName, 20, surface)))
	rows := container.NewVBox()
	for _, row := range [][2]string{{"Документ", fmt.Sprintf("#%d", d.DocumentID)}, {"УНП", d.CounterpartyUnp},
		{"Счёт получателя", d.CounterpartyAccount}, {"Банк получателя", d.CounterpartyBank + " · " + d.CounterpartyBic},
		{"Счёт списания", d.CustomerAccount}, {"Назначение", d.Purpose}} {
		rows.Add(container.NewBorder(nil, nil,
			container.NewGridWrap(fyne.NewSize(170, 34), title(row[0])), nil, wrapped(row[1])))
	}
	body := container.NewBorder(amount, container.NewVBox(status, otp, options), nil, nil, container.NewScroll(rows))
	box := dialog.NewCustom("Платёжное поручение", "Закрыть", body, a.win)
	if d.Status == "confirmed" || d.Status == "cancelled" {
		setStatus("Состояние: " + map[string]string{"confirmed": "Подтверждён", "cancelled": "Отменён"}[d.Status])
		box.Resize(fyne.NewSize(630, 550))
		box.Show()
		return
	}
	var buttons []*widget.Button
	run := func(path string, payload map[string]any, result any, done func()) {
		for _, button := range buttons {
			button.Disable()
		}
		setStatus("Ожидаю ответ сервера…")
		payload["documentId"] = d.DocumentID
		go func() {
			err := a.action(path, payload, result)
			fyne.Do(func() {
				if a.ctx.Err() != nil {
					return
				}
				for _, button := range buttons {
					button.Enable()
				}
				if err != nil {
					setStatus(err.Error())
					return
				}
				setStatus("")
				done()
			})
		}()
	}
	var confirmation struct{ Reply string }
	confirm := primary("Подписать кодом", func() {
		code := strings.TrimSpace(otp.Text)
		if len(code) != 6 || strings.ContainsFunc(code, func(r rune) bool { return r < '0' || r > '9' }) {
			setStatus("Введите шестизначный код.")
			return
		}
		run("confirm-sms", map[string]any{"smsCode": code}, &confirmation, func() {
			d.Status = "confirmed"
			box.Hide()
			message("ChaCha", confirmation.Reply)
		})
	})
	confirm.Hide()
	cancel := widget.NewButton("Отменить платёж", func() {
		var cancelled struct{ Reply string }
		run("cancel", map[string]any{}, &cancelled, func() {
			d.Status = "cancelled"
			box.Hide()
			message("ChaCha", cancelled.Reply)
		})
	})
	request := primary("Подтвердить по SMS", func() {
		var sms struct{ MaskedPhone, Message, DemoSmsCode string }
		run("request-sms", map[string]any{}, &sms, func() {
			if sms.DemoSmsCode != "" {
				setStatus("Тестовый код: " + sms.DemoSmsCode)
			} else {
				setStatus(sms.Message)
			}
			d.Status = "sms_sent"
			otp.Show()
			confirm.Show()
		})
	})
	buttons = []*widget.Button{request, confirm, cancel}
	for _, button := range buttons {
		options.Add(button)
	}
	if d.Status == "sms_sent" {
		setStatus("Код уже запрошен.")
		otp.Show()
		confirm.Show()
	}
	box.Resize(fyne.NewSize(650, 645))
	box.Show()
}
