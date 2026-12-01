package main

import (
	"errors"
	"fmt"
	"strconv"
	"strings"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/container"
	"fyne.io/fyne/v2/dialog"
	"fyne.io/fyne/v2/storage"
	"fyne.io/fyne/v2/widget"
)

func (d *Desktop) report(err error) {
	if err != nil {
		dialog.ShowError(err, d.win)
	}
}

func (d *Desktop) show(name string, content fyne.CanvasObject) {
	box := dialog.NewCustom(name, "Закрыть", content, d.win)
	box.Resize(fyne.NewSize(570, content.MinSize().Height+95))
	box.Show()
}

// form keeps the fields visible when validation fails.
func (d *Desktop) form(name, submit string, fields []*widget.FormItem, apply func() error, next func()) {
	failure := wrapped("")
	var box dialog.Dialog
	form := widget.NewForm(fields...)
	form.SubmitText = submit
	form.OnSubmit = func() {
		if err := apply(); err != nil {
			failure.SetText(err.Error())
			return
		}
		box.Hide()
		if next != nil {
			next()
		}
	}
	box = dialog.NewCustom(name, "Отмена", container.NewVBox(form, failure), d.win)
	box.Resize(fyne.NewSize(570, form.MinSize().Height+140))
	box.Show()
}

func (d *Desktop) transfer(toCard bool, cardID string) {
	org := d.org()
	sourceNames := make([]string, 0, len(org.Accounts))
	sources := map[string]string{}
	for _, a := range org.Accounts {
		name := a.Name + " " + a.Number
		sourceNames = append(sourceNames, name)
		sources[name] = a.ID
	}
	targetNames := []string{}
	targets := map[string]string{}
	name, op := "Платёж поставщику", "prepare_payment"
	if toCard {
		name, op = "Перевод на бизнес-карту", "prepare_card"
		for _, c := range org.Cards {
			if c.Blocked {
				continue
			}
			label := c.Name + " •• " + c.Last4
			targetNames = append(targetNames, label)
			targets[label] = c.ID
		}
	} else {
		for _, p := range org.Parties {
			targetNames = append(targetNames, p.Name)
			targets[p.Name] = p.ID
		}
	}
	if len(targetNames) == 0 {
		d.report(errors.New("нет доступных получателей"))
		return
	}
	source := widget.NewSelect(sourceNames, nil)
	source.SetSelectedIndex(0)
	target := widget.NewSelect(targetNames, nil)
	if len(targetNames) == 1 {
		target.SetSelectedIndex(0)
	}
	for _, label := range targetNames {
		if targets[label] == cardID {
			target.SetSelected(label)
		}
	}
	amount, purpose := widget.NewEntry(), widget.NewEntry()
	amount.SetPlaceHolder("150,00")
	fields := []*widget.FormItem{widget.NewFormItem("Счёт списания", source), widget.NewFormItem("Получатель", target), widget.NewFormItem("Сумма в BYN", amount)}
	if !toCard {
		fields = append(fields, widget.NewFormItem("Назначение", purpose))
	}
	var prepared Document
	d.form(name, "Подготовить черновик", fields, func() error {
		value, err := moneyText(amount.Text)
		if err != nil {
			return err
		}
		result, err := d.act(Action{Op: op, Target: targets[target.Selected], Account: sources[source.Selected], Purpose: purpose.Text, Amount: value})
		if err != nil {
			return err
		}
		prepared = *result.Draft
		return nil
	}, func() { d.openDraft(org.ID, prepared) })
}

func (d *Desktop) docText(doc Document) string {
	s := strings.Join([]string{doc.ID + " · " + doc.Status, "Организация: " + d.org().Name,
		"Получатель: " + doc.Recipient, "Назначение: " + doc.Purpose, "Дата: " + doc.Date}, "\n")
	if doc.Amount > 0 {
		s += "\nСумма: " + money(doc.Amount)
		if source := account(d.org(), doc.AccountID); source != nil {
			s += "\nСчёт списания: " + source.Name + " " + source.Number
			if doc.Status == draft {
				s += "\nОжидаемый остаток: " + money(source.Available-doc.Amount)
			}
		}
	}
	return s
}

func (d *Desktop) openDraft(org string, original Document) {
	d.current = d.engine.snapshot()
	if d.current.Active != org {
		d.report(errors.New("переключитесь на исходную организацию"))
		return
	}
	doc := original
	saved := document(d.org(), doc.ID)
	if saved != nil {
		doc = *saved
	}
	var box *dialog.CustomDialog
	open := func(next func()) { box.Hide(); next() }
	items := []fyne.CanvasObject{wrapped(d.docText(doc))}
	if doc.Status == draft {
		items = append(items, container.NewHBox(widget.NewButton("Изменить", func() { open(func() { d.editDraft(doc) }) }),
			widget.NewButton(confirmLabel(doc), func() { open(func() { d.confirmDraft(doc) }) })))
		if saved == nil {
			items = append(items, widget.NewButton("Сохранить черновик", func() {
				result, err := d.act(Action{Op: "save", ID: doc.ID, Version: doc.Version})
				if err != nil {
					d.report(err)
					return
				}
				open(func() { d.openDraft(org, *result.Draft) })
			}))
		}
	}
	other := container.NewHBox(widget.NewButton("Печатная форма (TXT)", func() { open(func() { d.exportDocument(doc) }) }))
	if saved != nil {
		for _, option := range [][3]string{{"favorite", "В избранное", "Убрать из избранного"}, {"priority", "Задать приоритет", "Убрать приоритет"}} {
			label := option[1]
			if (option[0] == "favorite" && doc.Favorite) || (option[0] == "priority" && doc.Priority) {
				label = option[2]
			}
			other.Add(widget.NewButton(label, func() {
				if _, err := d.act(Action{Op: option[0], ID: doc.ID}); err != nil {
					d.report(err)
					return
				}
				open(func() { d.openDraft(org, doc) })
			}))
		}
	}
	if doc.Status == accepted {
		items = append(items, widget.NewButton("Обновить статус", func() { open(func() { d.openDraft(org, doc) }) }))
	}
	items = append(items, other)
	content := container.NewVBox(items...)
	box = dialog.NewCustom(doc.Type, "Закрыть", content, d.win)
	box.Resize(fyne.NewSize(610, content.MinSize().Height+100))
	box.Show()
}

func confirmLabel(doc Document) string {
	if doc.Type == "Перевод на карту" {
		return "Подтвердить по SMS"
	}
	return "Подписать тестовой ЭЦП"
}

func (d *Desktop) confirmDraft(doc Document) {
	method := "ЭЦП"
	if doc.Type == "Перевод на карту" {
		method = "SMS"
	}
	base := Action{ID: doc.ID, Version: doc.Version, Op: "challenge", Method: method}
	result, err := d.act(base)
	if err != nil {
		d.report(err)
		return
	}
	base.Op, base.Challenge = "confirm", result.Challenge
	origin := d.current.Active
	code := widget.NewEntry()
	failure := wrapped("")
	items := []fyne.CanvasObject{wrapped(d.docText(doc))}
	if method == "SMS" {
		items = append(items, wrapped("Имитация SMS. Введите тестовый код "+result.DemoCode+". Он действует две минуты."), code)
	} else {
		items = append(items, wrapped("Проверьте реквизиты. Операция будет подписана демонстрационной ЭЦП."))
	}
	var box *dialog.CustomDialog
	done := false
	submit := widget.NewButton(confirmLabel(doc), func() {
		base.Code = "demo-signature"
		if method == "SMS" {
			base.Code = strings.TrimSpace(code.Text)
		}
		out, err := d.act(base)
		if err != nil {
			failure.SetText(err.Error())
			return
		}
		done = true
		box.Hide()
		d.message("ChaCha", out.Text)
		d.openDraft(origin, *out.Draft)
	})
	submit.Importance = widget.HighImportance
	items = append(items, submit, failure)
	content := container.NewVBox(items...)
	box = dialog.NewCustom("Банковское подтверждение", "Отмена", content, d.win)
	box.SetOnClosed(func() {
		if !done {
			_, _ = d.engine.apply(Action{Org: origin, Op: "cancel_approval", Challenge: result.Challenge})
		}
	})
	box.Resize(fyne.NewSize(570, content.MinSize().Height+130))
	box.Show()
}

func (d *Desktop) editDraft(doc Document) {
	origin := d.current.Active
	amount, purpose := widget.NewEntry(), widget.NewEntry()
	amount.SetText(strings.TrimSuffix(money(doc.Amount), " BYN"))
	purpose.SetText(doc.Purpose)
	fields := []*widget.FormItem{}
	if doc.Amount > 0 {
		fields = append(fields, widget.NewFormItem("Сумма в BYN", amount))
	}
	if doc.Type != "Перевод на карту" {
		fields = append(fields, widget.NewFormItem("Назначение", purpose))
	}
	var updated Document
	d.form("Изменить черновик", "Сохранить", fields, func() error {
		value := doc.Amount
		if value > 0 {
			var err error
			value, err = moneyText(amount.Text)
			if err != nil {
				return err
			}
		}
		if size := len([]rune(strings.TrimSpace(purpose.Text))); size == 0 || size > 180 {
			return errors.New("назначение должно содержать от 1 до 180 символов")
		}
		result, err := d.act(Action{Op: "edit", ID: doc.ID, Version: doc.Version, Amount: value, Purpose: purpose.Text})
		if err != nil {
			return err
		}
		updated = *result.Draft
		return nil
	}, func() { d.openDraft(origin, updated) })
}

func (d *Desktop) exportDocument(doc Document) {
	output := doc.Type + "\n" + d.docText(doc) + "\n\nДемонстрационная печатная форма ChaCha\n"
	save := dialog.NewFileSave(func(file fyne.URIWriteCloser, err error) {
		if err != nil || file == nil {
			d.report(err)
			return
		}
		_, writeError := file.Write([]byte(output))
		d.report(errors.Join(writeError, file.Close()))
	}, d.win)
	save.SetFileName(doc.ID + ".txt")
	save.SetFilter(storage.NewExtensionFileFilter([]string{".txt"}))
	save.Show()
}

func (d *Desktop) editCard(card Card) {
	limit := widget.NewEntry()
	limit.SetText(strings.TrimSuffix(money(card.Limit), " BYN"))
	d.form(card.Name+" •• "+card.Last4, "Сохранить лимит", []*widget.FormItem{widget.NewFormItem("Лимит в BYN", limit)}, func() error {
		value, err := moneyText(limit.Text)
		if err != nil {
			return err
		}
		_, err = d.act(Action{Op: "card_limit", Target: card.ID, Amount: value})
		return err
	}, nil)
}

func (d *Desktop) editSettings() {
	fields := []*widget.FormItem{}
	add := func(label, value string) *widget.Entry {
		entry := widget.NewEntry()
		entry.SetText(value)
		fields = append(fields, widget.NewFormItem(label, entry))
		return entry
	}
	address := d.settings.AgentURL
	if d.server != nil {
		address = d.server.base
	}
	agentURL := add("Сервер агента (пусто — локально)", address)
	taxURL := add("BiTax · HTTPS-адрес", d.settings.TaxPortalURL)
	llamaBinary := add("Файл llama-cli", d.settings.LlamaBinary)
	llamaModel := add("Веса Qwen (.gguf)", d.settings.LlamaModel)
	modelTimeout := add("Тайм-аут Qwen, с", strconv.Itoa(d.settings.LlamaTimeout))
	whisperBinary := add("Файл whisper-cli", d.settings.WhisperBinary)
	whisperModel := add("Веса Whisper (.bin)", d.settings.WhisperModel)
	voiceTimeout := add("Тайм-аут Whisper, с", strconv.Itoa(d.settings.VoiceTimeout))
	strict := widget.NewCheck("Требовать ответ Qwen (без деморежима)", nil)
	strict.SetChecked(d.settings.StrictModel)
	fields = append(fields, widget.NewFormItem("", strict))
	d.form("Подключение и модели", "Сохранить", fields, func() error {
		modelSeconds, errModel := strconv.Atoi(strings.TrimSpace(modelTimeout.Text))
		voiceSeconds, errVoice := strconv.Atoi(strings.TrimSpace(voiceTimeout.Text))
		if errModel != nil || errVoice != nil {
			return fmt.Errorf("тайм-ауты указываются целыми числами")
		}
		value := Settings{
			TaxPortalURL: strings.TrimSpace(taxURL.Text),
			AgentURL:     strings.TrimSpace(agentURL.Text),
			LlamaBinary:  strings.TrimSpace(llamaBinary.Text), LlamaModel: strings.TrimSpace(llamaModel.Text),
			WhisperBinary: strings.TrimSpace(whisperBinary.Text), WhisperModel: strings.TrimSpace(whisperModel.Text),
			LlamaTimeout: modelSeconds, VoiceTimeout: voiceSeconds, StrictModel: strict.Checked,
		}
		current := d.server
		if value.AgentURL != address {
			if err := d.connectAgent(value.AgentURL); err != nil {
				return err
			}
		}
		if err := writeSettings(d.config, value); err != nil {
			if d.server != current && d.server != nil {
				d.server.cancel()
			}
			d.server = current
			return err
		}
		if d.server != current {
			if current != nil {
				current.cancel()
			}
			d.resetServerWorkspace()
			d.refreshServerWorkspace()
			d.history = ""
			d.messages.Objects = nil
			d.message("ChaCha", "Подключение изменено. Можно начать новый диалог.")
			d.send.Enable()
		}
		d.mode.SetText(d.modeLabel())
		d.settings = value
		d.status.SetText("Настройки сохранены")
		d.render()
		return nil
	}, nil)
}
