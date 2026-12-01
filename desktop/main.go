package main

import (
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"path/filepath"

	"fyne.io/fyne/v2"
	"fyne.io/fyne/v2/app"
	"fyne.io/fyne/v2/dialog"
	"fyne.io/fyne/v2/theme"
)

func settingsPath() string {
	if dir, err := os.UserConfigDir(); err == nil {
		return filepath.Join(dir, "ChaCha", "chacha.offline.json")
	}
	return "chacha.offline.json"
}

func writeSettings(path string, value Settings) error {
	if err := validateSettings(value); err != nil {
		return err
	}
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	file, err := os.CreateTemp(filepath.Dir(path), ".chacha-settings-*")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	_, writeError := file.Write(append(data, '\n'))
	if err := errors.Join(writeError, file.Close()); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}

func main() {
	path := flag.String("config", settingsPath(), "путь к настройкам")
	verify := flag.Bool("self-test", false, "проверить запуск двоичного файла и банковское ядро")
	bundle := flag.String("bundle", "", "папка с запускателями и весами")
	backend := flag.String("backend", "", "адрес сервера сценариев ChaCha")
	clientID := flag.Int("client-id", 2000000020, "идентификатор демо-клиента на сервере")
	flag.Parse()
	engine := newEngine()
	if *verify {
		snapshot := engine.snapshot()
		if snapshot.Active != "vector" || len(snapshot.Organizations) != 2 {
			fmt.Fprintln(os.Stderr, "Не удалось инициализировать банковский симулятор")
			os.Exit(1)
		}
		fmt.Println("ChaCha Desktop: OK")
		return
	}

	preferences, err := loadSettings(*path)
	if err != nil {
		preferences = defaultSettings()
	}
	if *bundle != "" {
		preferences = bundleSettings(preferences, *bundle)
	}
	desktop := app.NewWithID("com.chacha.hackathon.desktop")
	desktop.Settings().SetTheme(chachaTheme{theme.DefaultTheme()})
	window := desktop.NewWindow("ChaCha · Бизнес-банк")
	window.Resize(fyne.NewSize(1320, 810))
	window.CenterOnScreen()
	screen := newDesktop(engine, window, *path, preferences)
	screen.serverClientID = *clientID
	address := *backend
	if address == "" {
		address = preferences.AgentURL
	}
	if address != "" {
		if connectionErr := screen.connectAgent(address); connectionErr != nil {
			dialog.ShowError(connectionErr, window)
		}
	}
	window.SetContent(screen.content())
	window.SetOnClosed(screen.close)
	if err != nil {
		dialog.ShowInformation("Настройки", "Использованы настройки по умолчанию. "+err.Error(), window)
	}
	window.ShowAndRun()
}
