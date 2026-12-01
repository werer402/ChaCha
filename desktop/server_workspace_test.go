//go:build ci

package main

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"path/filepath"
	"testing"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/app"
	"fyne.io/fyne/v2/test"
	"fyne.io/fyne/v2/theme"
	"fyne.io/fyne/v2/widget"
)

func TestServerModeKeepsBankNavigation(t *testing.T) {
	application := app.NewWithID("com.chacha.workspace-test")
	application.Settings().SetTheme(chachaTheme{theme.DefaultTheme()})
	window := application.NewWindow("ChaCha")
	d := newDesktop(newEngine(), window, filepath.Join(t.TempDir(), "config.json"), defaultSettings())
	window.SetContent(d.content())
	window.Resize(fyne.NewSize(1320, 810))
	defer window.Close()
	defer d.close()
	if err := d.connectAgent("http://127.0.0.1:8000"); err != nil {
		t.Fatal(err)
	}
	d.remote = &remoteWorkspace{Name: "Тестовый профиль"}
	for _, page := range pages {
		test.Tap(d.nav[page])
		if d.page != page || !d.prompt.Visible() {
			t.Fatalf("page %q or chat disappeared in server mode", page)
		}
	}
	test.Tap(d.nav["Обзор"])
	find := func(label string) *widget.Button {
		t.Helper()
		var result *widget.Button
		walk(window.Content(), func(obj fyne.CanvasObject) {
			if button, ok := obj.(*widget.Button); ok && button.Text == label {
				result = button
			}
		})
		if result == nil {
			t.Fatalf("button %q missing", label)
		}
		return result
	}
	test.Tap(find("Локальная организация"))
	find("Перевод на карту")
}

func TestAgentReadsProgressAndWorkspace(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/api/agent/workspace":
			if r.URL.Query().Get("clientId") != "23" {
				t.Error("workspace request missing client id")
			}
			fmt.Fprintln(w, "{\"name\":\"Демо\",\"accounts\":[{\"accountNumber\":\"DEMO\",\"balance\":\"150.00\"}]}")
		case "/api/agent/chat/stream":
			writer := json.NewEncoder(w)
			_ = writer.Encode(map[string]string{"type": "step", "label": "Проверяю получателя"})
			_ = writer.Encode(map[string]any{"type": "result", "response": map[string]string{"reply": "Укажите точное имя"}})
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()
	agent, err := newServerAgent(context.Background(), nil, server.URL, 23)
	if err != nil {
		t.Fatal(err)
	}
	defer agent.cancel()
	workspace, err := agent.workspace()
	if err != nil || len(workspace.Accounts) != 1 || workspace.Accounts[0].Balance != "150.00" {
		t.Fatalf("workspace=%+v err=%v", workspace, err)
	}
	var step string
	result, err := agent.stream("Перешли Анне 150 BYN", func(label string) { step = label })
	if err != nil || step == "" || result.Reply != "Укажите точное имя" || result.Draft != nil {
		t.Fatalf("step=%q result=%+v err=%v", step, result, err)
	}
}
