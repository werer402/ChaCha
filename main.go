package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"embed"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"io/fs"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

//go:embed ui/*
var embedded embed.FS

type Settings struct {
	OllamaURL     string `json:"ollama_url"`
	OllamaModel   string `json:"ollama_model"`
	OllamaTimeout int    `json:"ollama_timeout_seconds"`
	VoiceURL      string `json:"voice_url"`
	VoiceTimeout  int    `json:"voice_timeout_seconds"`
	StrictModel   bool   `json:"strict_model"`
	PublicSearch  bool   `json:"public_search"`
	TaxPortalURL  string `json:"tax_portal_url"`
}

func loadSettings(path string) (Settings, error) {
	settings := Settings{"http://127.0.0.1:11434", "qwen3:8b", 90, "http://127.0.0.1:8765", 120, false, false, ""}
	data, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return settings, nil
	}
	if err != nil {
		return settings, err
	}
	decoder := json.NewDecoder(bytes.NewReader(data))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&settings); err != nil {
		return settings, err
	}
	var extra any
	if err := decoder.Decode(&extra); err != io.EOF {
		return settings, errors.New("в настройках ожидается один объект JSON")
	}
	if settings.OllamaModel == "" || settings.OllamaTimeout < 1 || settings.OllamaTimeout > 300 || settings.VoiceTimeout < 1 || settings.VoiceTimeout > 300 {
		return settings, errors.New("укажите модель и тайм-ауты от 1 до 300 секунд")
	}
	if strings.Contains(strings.ToLower(settings.OllamaModel), "cloud") {
		return settings, errors.New("укажите локальный тег модели Ollama без cloud")
	}
	for _, endpoint := range []string{settings.OllamaURL, settings.VoiceURL} {
		address, err := url.Parse(endpoint)
		if err != nil || address.Scheme != "http" || address.User != nil || address.Port() == "" || address.RawQuery != "" || address.Fragment != "" || (address.Path != "" && address.Path != "/") {
			return settings, errors.New("для локальной модели нужен URL вида http://127.0.0.1:порт")
		}
		host := net.ParseIP(address.Hostname())
		if host == nil || !host.IsLoopback() {
			return settings, errors.New("модели должны использовать IP loopback (127.0.0.1 или ::1)")
		}
	}
	if settings.TaxPortalURL != "" {
		address, err := url.Parse(settings.TaxPortalURL)
		if err != nil || address.Scheme != "https" || address.Hostname() == "" || address.User != nil {
			return settings, errors.New("для налогового портала нужен корректный HTTPS URL")
		}
	}
	return settings, nil
}

func jsonReply(w http.ResponseWriter, status int, value any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(status)
	if err := json.NewEncoder(w).Encode(value); err != nil {
		log.Print(err)
	}
}

func fail(w http.ResponseWriter, status int, message string) {
	jsonReply(w, status, map[string]string{"error": message})
}

func readJSON(w http.ResponseWriter, r *http.Request, input any) bool {
	r.Body = http.MaxBytesReader(w, r.Body, 32<<10)
	decoder := json.NewDecoder(r.Body)
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(input); err != nil {
		fail(w, 400, "Некорректный запрос")
		return false
	}
	var extra any
	if err := decoder.Decode(&extra); err != io.EOF {
		fail(w, 400, "Некорректный запрос")
		return false
	}
	return true
}

func nonce() string {
	var value [16]byte
	if _, err := rand.Read(value[:]); err != nil {
		panic(err)
	}
	return hex.EncodeToString(value[:])
}

func localClient(seconds int) *http.Client {
	return &http.Client{
		Timeout:       time.Duration(seconds) * time.Second,
		Transport:     &http.Transport{},
		CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse },
	}
}

func checkedHandler(handler http.Handler, host, token string) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Permissions-Policy", "microphone=(self)")
		w.Header().Set("Content-Security-Policy", "default-src 'self'; style-src 'self'; script-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
		if r.Host != host || (r.Header.Get("Origin") != "" && r.Header.Get("Origin") != "http://"+host) {
			fail(w, 403, "Доступен только локальный интерфейс")
			return
		}
		if strings.HasPrefix(r.URL.Path, "/api/") {
			w.Header().Set("Cache-Control", "no-store")
			if r.Method != http.MethodGet && r.Header.Get("X-Chacha-Token") != token {
				fail(w, 403, "Откройте интерфейс ChaCha заново")
				return
			}
		}
		handler.ServeHTTP(w, r)
	}
}

func setup(e *Engine, settings Settings, token string) http.Handler {
	mux := http.NewServeMux()
	public, err := fs.Sub(embedded, "ui")
	if err != nil {
		panic(err)
	}
	mux.Handle("GET /", http.FileServer(http.FS(public)))
	mux.HandleFunc("GET /api/bootstrap", func(w http.ResponseWriter, r *http.Request) {
		jsonReply(w, 200, map[string]any{"token": token, "snapshot": e.snapshot(), "public_search": settings.PublicSearch, "tax_portal_url": settings.TaxPortalURL})
	})
	mux.HandleFunc("POST /api/action", func(w http.ResponseWriter, r *http.Request) {
		var action Action
		if readJSON(w, r, &action) {
			result, err := e.apply(action)
			if err != nil {
				fail(w, 400, err.Error())
				return
			}
			jsonReply(w, 200, result)
		}
	})
	mux.HandleFunc("POST /api/chat", func(w http.ResponseWriter, r *http.Request) {
		var input ChatInput
		if readJSON(w, r, &input) {
			result, err := chat(r.Context(), e, settings, input)
			if err != nil {
				fail(w, 400, err.Error())
				return
			}
			jsonReply(w, 200, result)
		}
	})
	mux.HandleFunc("POST /api/voice", func(w http.ResponseWriter, r *http.Request) {
		r.Body = http.MaxBytesReader(w, r.Body, 8<<20)
		data, err := io.ReadAll(r.Body)
		if err != nil || len(data) == 0 {
			fail(w, 400, "Запись пуста или превышает 8 МБ")
			return
		}
		request, err := http.NewRequestWithContext(r.Context(), http.MethodPost, strings.TrimRight(settings.VoiceURL, "/")+"/transcribe", bytes.NewReader(data))
		if err != nil {
			fail(w, 502, "Проверьте адрес voice_server.py")
			return
		}
		response, err := localClient(settings.VoiceTimeout).Do(request)
		if err != nil {
			fail(w, 502, "Локальный голосовой сервер недоступен. Запустите voice_server.py или введите запрос текстом.")
			return
		}
		defer response.Body.Close()
		var result struct{ Text, Error string }
		err = json.NewDecoder(io.LimitReader(response.Body, 64<<10)).Decode(&result)
		if response.StatusCode != 200 || err != nil || strings.TrimSpace(result.Text) == "" {
			fail(w, 502, "Речь не распознана. Проверьте голосовой сервер и попробуйте ещё раз.")
			return
		}
		jsonReply(w, 200, map[string]string{"text": result.Text})
	})
	mux.HandleFunc("POST /api/public-search", func(w http.ResponseWriter, r *http.Request) {
		var input struct {
			Query string `json:"query"`
		}
		if !readJSON(w, r, &input) {
			return
		}
		if !settings.PublicSearch {
			fail(w, 403, "Веб-поиск выключен в настройках")
			return
		}
		result, err := publicSearch(r.Context(), input.Query)
		if err != nil {
			fail(w, 502, err.Error())
			return
		}
		jsonReply(w, 200, result)
	})
	return mux
}

func openBrowser(address string) error {
	switch runtime.GOOS {
	case "windows":
		return exec.Command("rundll32.exe", "url.dll,FileProtocolHandler", address).Start()
	case "darwin":
		return exec.Command("open", address).Start()
	default:
		return exec.Command("xdg-open", address).Start()
	}
}

func main() {
	exe, err := os.Executable()
	if err != nil {
		log.Fatal(err)
	}
	config := flag.String("config", filepath.Join(filepath.Dir(exe), "chacha.settings.json"), "путь к настройкам")
	listen := flag.String("listen", "127.0.0.1:0", "локальный адрес интерфейса")
	noBrowser := flag.Bool("no-browser", false, "не открывать браузер")
	flag.Parse()
	settings, err := loadSettings(*config)
	if err != nil {
		log.Fatal(err)
	}
	host, _, err := net.SplitHostPort(*listen)
	if err != nil || net.ParseIP(host) == nil || !net.ParseIP(host).IsLoopback() {
		log.Fatal("Используйте локальный адрес, например 127.0.0.1:8090")
	}
	listener, err := net.Listen("tcp", *listen)
	if err != nil {
		log.Fatal(err)
	}
	defer listener.Close()
	token := nonce()
	server := &http.Server{Handler: checkedHandler(setup(newEngine(), settings, token), listener.Addr().String(), token), ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 60 * time.Second, ReadTimeout: 30 * time.Second, WriteTimeout: 6 * time.Minute}
	address := "http://" + listener.Addr().String()
	fmt.Println("ChaCha:", address)
	fmt.Println("Демо на синтетических данных. Для выхода закройте это окно или нажмите Ctrl+C.")
	if !*noBrowser {
		if err := openBrowser(address); err != nil {
			log.Printf("Откройте %s в браузере самостоятельно.", address)
		}
	}
	if err := server.Serve(listener); err != nil && !errors.Is(err, http.ErrServerClosed) {
		log.Fatal(err)
	}
}

func publicSearch(ctx context.Context, query string) ([][2]string, error) {
	query = strings.TrimSpace(query)
	if len([]rune(query)) < 3 || len([]rune(query)) > 150 || strings.Count(query, "\n") != 0 {
		return nil, errors.New("Укажите публичный запрос длиной от 3 до 150 символов")
	}
	// The separate public form never forwards chat, bank state or model output.
	values := url.Values{"action": {"opensearch"}, "format": {"json"}, "limit": {"5"}, "namespace": {"0"}, "search": {query}}
	request, err := http.NewRequestWithContext(ctx, "GET", "https://ru.wikipedia.org/w/api.php?"+values.Encode(), nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("User-Agent", "ChaCha-Hackathon/1.0 (https://github.com/werer402/ChaCha)")
	response, err := (&http.Client{Timeout: 12 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}).Do(request)
	if err != nil {
		return nil, errors.New("Публичный источник недоступен")
	}
	defer response.Body.Close()
	var raw []json.RawMessage
	if response.StatusCode != 200 || json.NewDecoder(io.LimitReader(response.Body, 256<<10)).Decode(&raw) != nil || len(raw) != 4 {
		return nil, errors.New("Публичный источник не вернул результаты")
	}
	var titles, links []string
	if json.Unmarshal(raw[1], &titles) != nil || json.Unmarshal(raw[3], &links) != nil || len(titles) != len(links) {
		return nil, errors.New("Некорректные данные публичного источника")
	}
	results := make([][2]string, 0, len(titles))
	for i, title := range titles {
		link, err := url.Parse(links[i])
		if err == nil && link.Scheme == "https" && link.Host == "ru.wikipedia.org" {
			results = append(results, [2]string{title, link.String()})
		}
	}
	return results, nil
}
