//go:build ci

package main

import (
	"path/filepath"
	"strings"
	"testing"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/app"
	"fyne.io/fyne/v2/container"
	"fyne.io/fyne/v2/test"
	"fyne.io/fyne/v2/widget"
)

func TestDesktopFormsAndNavigation(t *testing.T) {
	desktop := app.NewWithID("com.chacha.smoke")
	win := desktop.NewWindow("ChaCha")
	d := newDesktop(newEngine(), win, filepath.Join(t.TempDir(), "settings.json"), defaultSettings())
	win.SetContent(d.content())
	win.Resize(fyne.NewSize(1180, 765))
	t.Cleanup(win.Close)
	run := func(label string, parent fyne.CanvasObject) {
		t.Helper()
		var button *widget.Button
		walk(parent, func(obj fyne.CanvasObject) {
			if found, ok := obj.(*widget.Button); ok && found.Text == label {
				button = found
			}
		})
		if button == nil {
			t.Fatalf("button %q missing", label)
		}
		test.Tap(button)
	}
	for _, page := range pages {
		run(page, win.Content())
		if d.page != page {
			t.Fatalf("wanted page %s, got %s", page, d.page)
		}
	}
	run("Обзор", win.Content())
	run("Перевод на карту", win.Content())
	overlay := win.Canvas().Overlays().Top()
	walk(overlay, func(obj fyne.CanvasObject) {
		switch field := obj.(type) {
		case *widget.Select:
			if strings.Contains(strings.Join(field.Options, " "), "4242") {
				field.SetSelectedIndex(0)
			}
		case *widget.Entry:
			field.SetText("150")
		}
	})
	run("Подготовить черновик", overlay)
	run("Подтвердить по SMS", win.Canvas().Overlays().Top())
	overlay = win.Canvas().Overlays().Top()
	var code *widget.Entry
	walk(overlay, func(obj fyne.CanvasObject) {
		if input, ok := obj.(*widget.Entry); ok {
			code = input
		}
	})
	if code == nil {
		t.Fatal("no code input")
	}
	code.SetText("bad")
	run("Подтвердить по SMS", overlay)
	if d.org().Accounts[0].Available != 265000 {
		t.Fatal("invalid SMS code debited account")
	}
	for _, challenge := range d.engine.approvals {
		code.SetText(challenge.Code)
	}
	run("Подтвердить по SMS", overlay)
	if d.org().Accounts[0].Available != 250000 {
		t.Fatal("confirmed card transfer not reflected in UI state")
	}
}

func walk(obj fyne.CanvasObject, visit func(fyne.CanvasObject)) {
	if obj == nil {
		return
	}
	visit(obj)
	switch item := obj.(type) {
	case *fyne.Container:
		for _, child := range item.Objects {
			walk(child, visit)
		}
	case *container.Scroll:
		walk(item.Content, visit)
	case *container.Split:
		walk(item.Leading, visit)
		walk(item.Trailing, visit)
	case *widget.Card:
		walk(item.Content, visit)
	case *widget.PopUp:
		walk(item.Content, visit)
	case *widget.Form:
		for _, field := range item.Items {
			walk(field.Widget, visit)
		}
	}
	if w, ok := obj.(fyne.Widget); ok {
		if _, ok := w.(*widget.Form); ok {
			for _, child := range test.WidgetRenderer(w).Objects() {
				walk(child, visit)
			}
		}
	}
}
