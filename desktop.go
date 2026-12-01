package main

import (
	"context"
	"fmt"
	"strings"
	"time"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/container"
	"fyne.io/fyne/v2/dialog"
	"fyne.io/fyne/v2/layout"
	"fyne.io/fyne/v2/theme"
	"fyne.io/fyne/v2/widget"
)

type Desktop struct {
	win             fyne.Window
	engine          *Engine
	settings        Settings
	config          string
	current         Snapshot
	page            string
	root            *fyne.Container
	status          *widget.Label
	mode            *widget.Label
	prompt          *widget.Entry
	send            *widget.Button
	mic             *widget.Button
	messages        *fyne.Container
	scroll          *container.Scroll
	searchQuery     string
	history         string
	epoch           int
	ctx             context.Context
	cancel          context.CancelFunc
	recorder        *audioCapture
	cancelRecording chan struct{}
}

var pages = []string{"Обзор", "Документы", "Карты", "Счета", "Контрагенты", "Сервисы", "Налоги", "Поиск", "Помощь"}

func newDesktop(engine *Engine, win fyne.Window, path string, settings Settings) *Desktop {
	ctx, cancel := context.WithCancel(context.Background())
	return &Desktop{engine: engine, win: win, config: path, settings: settings,
		current: engine.snapshot(), page: pages[0], ctx: ctx, cancel: cancel}
}

func (d *Desktop) org() *Organization {
	return findOrg(d.current.Organizations, d.current.Active)
}

func (d *Desktop) content() fyne.CanvasObject {
	d.root = container.NewStack()
	d.status = widget.NewLabel("Симулятор банка · синтетические данные")
	d.mode = widget.NewLabel("Локальный помощник")
	d.prompt = widget.NewMultiLineEntry()
	d.prompt.SetMinRowsVisible(2)
	d.prompt.SetPlaceHolder("Например, «Покажи баланс»")
	d.messages = container.NewVBox()
	d.scroll = container.NewVScroll(d.messages)
	d.scroll.SetMinSize(fyne.NewSize(305, 340))
	d.send = widget.NewButtonWithIcon("Отправить", theme.MailSendIcon(), d.sendChat)
	d.send.Importance = widget.HighImportance
	d.mic = widget.NewButton("Микрофон", d.toggleRecording)

	d.message("ChaCha", "Помогу найти платёж, проверить остаток или подготовить перевод.")
	quick := container.NewGridWithColumns(3,
		widget.NewButton("Баланс", func() { d.prompt.SetText("Покажи баланс") }),
		widget.NewButton("Платёж", func() { d.prompt.SetText("Найди последний платёж") }),
		widget.NewButton("Прогноз", func() { d.prompt.SetText("Хватит ли денег до конца месяца?") }))

	assistant := container.NewBorder(
		container.NewVBox(title("ChaCha AI"), d.mode, widget.NewSeparator()),
		container.NewVBox(widget.NewSeparator(), quick, d.prompt, container.NewHBox(d.mic, layout.NewSpacer(), d.send)),
		nil, nil, d.scroll)
	split := container.NewHSplit(d.root, container.NewPadded(assistant))
	split.Offset = 0.63

	names := make([]string, 0, len(d.current.Organizations))
	for _, org := range d.current.Organizations {
		names = append(names, org.Name)
	}
	org := widget.NewSelect(names, nil)
	org.SetSelected(d.org().Name)
	org.OnChanged = d.selectOrganization
	header := container.NewBorder(nil, nil, title("ChaCha · Бизнес-банк"), container.NewHBox(widget.NewLabel("Организация"), container.NewGridWrap(fyne.NewSize(175, 36), org)), nil)
	bar := container.NewBorder(nil, nil, d.status, widget.NewButtonWithIcon("Настройки", theme.SettingsIcon(), d.editSettings), nil)
	left := container.NewVBox()
	for _, name := range pages {
		left.Add(widget.NewButton(name, func() { d.navigate(name) }))
	}
	d.render()
	return container.NewPadded(container.NewBorder(
		container.NewVBox(header, widget.NewSeparator()), container.NewVBox(widget.NewSeparator(), bar), left, nil, split))
}

func (d *Desktop) close() {
	d.cancel()
	if d.recorder != nil {
		if d.cancelRecording != nil {
			close(d.cancelRecording)
			d.cancelRecording = nil
		}
		d.recorder.stop()
		d.recorder = nil
	}
}

func (d *Desktop) selectOrganization(name string) {
	for _, org := range d.current.Organizations {
		if org.Name == name && org.ID != d.current.Active {
			result, err := d.engine.apply(Action{Org: d.current.Active, Op: "switch", Target: org.ID})
			if err != nil {
				dialog.ShowError(err, d.win)
				return
			}
			d.close()
			d.ctx, d.cancel = context.WithCancel(context.Background())
			d.epoch++
			d.current = *result.Snapshot
			d.history, d.searchQuery = "", ""
			d.messages.Objects = nil
			d.message("ChaCha", "Вы работаете от имени "+name+".")
			d.prompt.SetText("")
			d.mode.SetText("Локальный помощник")
			d.send.Enable()
			d.mic.SetText("Микрофон")
			d.mic.Enable()
			d.navigate("Обзор")
			return
		}
	}
}

func (d *Desktop) navigate(page string) {
	d.page = page
	d.current = d.engine.snapshot()
	d.render()
}

func (d *Desktop) act(a Action) (Result, error) {
	a.Org = d.current.Active
	result, err := d.engine.apply(a)
	if err == nil {
		d.current = *result.Snapshot
		if result.Text != "" {
			d.status.SetText(result.Text)
		}
		d.render()
	}
	return result, err
}

func (d *Desktop) message(who, text string, extra ...fyne.CanvasObject) {
	items := []fyne.CanvasObject{widget.NewLabelWithStyle(who, fyne.TextAlignLeading, fyne.TextStyle{Bold: true}), wrapped(text)}
	items = append(items, extra...)
	d.messages.Add(container.NewVBox(items...))
	d.scroll.ScrollToBottom()
}

func (d *Desktop) sendChat() {
	text := strings.TrimSpace(d.prompt.Text)
	if text == "" {
		return
	}
	if len([]rune(text)) > 800 {
		dialog.ShowError(fmt.Errorf("сократите запрос до 800 символов"), d.win)
		return
	}
	org := d.org()
	pending := d.history
	operation := fallback(text, org).Op
	if operation != "unknown" && operation != "lookup" {
		pending = ""
	}
	ctx, epoch, settings := d.ctx, d.epoch, d.settings
	input := ChatInput{Org: org.ID, Text: text, Clarify: pending}
	d.history = ""
	d.prompt.SetText("")
	d.message("Вы", text)
	d.send.Disable()
	d.mode.SetText("Обрабатываю запрос…")
	go func() {
		reply, err := chat(ctx, d.engine, settings, input)
		fyne.Do(func() {
			if ctx.Err() != nil || epoch != d.epoch {
				return
			}
			d.send.Enable()
			if err != nil {
				d.message("ChaCha", err.Error())
				d.mode.SetText("Локальный помощник")
				return
			}
			d.mode.SetText(reply.Mode)
			if reply.NeedsClarification {
				history := []rune(strings.TrimSpace(pending + " " + text))
				if len(history) > 800 {
					history = history[len(history)-800:]
				}
				d.history = string(history)
			}
			var buttons []fyne.CanvasObject
			if reply.Draft != nil {
				doc := *reply.Draft
				buttons = append(buttons, widget.NewButton("Открыть черновик", func() { d.openDraft(org.ID, doc) }))
			}
			if reply.PublicQuery != "" {
				query := reply.PublicQuery
				buttons = append(buttons, widget.NewButton("Открыть публичный поиск", func() {
					d.searchQuery = query
					d.navigate("Поиск")
				}))
			}
			d.message("ChaCha", reply.Text, buttons...)
			// A form may have changed the bank while the model was answering.
			d.current = d.engine.snapshot()
			d.render()
		})
	}()
}

func (d *Desktop) toggleRecording() {
	if d.recorder != nil {
		d.finishRecording(d.recorder)
		return
	}
	record, err := startCapture()
	if err != nil {
		dialog.ShowError(err, d.win)
		return
	}
	d.recorder = record
	stopTimer := make(chan struct{})
	d.cancelRecording = stopTimer
	d.mic.SetText("Остановить запись")
	d.status.SetText("Идёт запись · максимум 20 секунд")
	go func() {
		timer := time.NewTimer(20 * time.Second)
		defer timer.Stop()
		select {
		case <-timer.C:
			fyne.Do(func() {
				if d.recorder == record {
					d.finishRecording(record)
				}
			})
		case <-stopTimer:
		}
	}()
}

func (d *Desktop) finishRecording(record *audioCapture) {
	close(d.cancelRecording)
	d.cancelRecording = nil
	d.recorder = nil
	audio := record.stop()
	d.mic.SetText("Распознаю…")
	d.mic.Disable()
	ctx, epoch, settings := d.ctx, d.epoch, d.settings
	go func() {
		text, err := transcribe(ctx, settings, audio)
		fyne.Do(func() {
			if ctx.Err() != nil || epoch != d.epoch {
				return
			}
			d.mic.SetText("Микрофон")
			d.mic.Enable()
			if err != nil {
				dialog.ShowError(err, d.win)
				d.status.SetText("Речь не распознана")
				return
			}
			d.prompt.SetText(text)
			d.win.Canvas().Focus(d.prompt)
			d.status.SetText("Проверьте текст записи и отправьте его в чат")
		})
	}()
}

func title(text string) *widget.Label {
	return widget.NewLabelWithStyle(text, fyne.TextAlignLeading, fyne.TextStyle{Bold: true})
}

func wrapped(text string) *widget.Label {
	result := widget.NewLabel(text)
	result.Wrapping = fyne.TextWrapWord
	return result
}
