package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"os"
	"strconv"
	"strings"
	"time"
)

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
	settings := defaultSettings()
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
	return settings, validateSettings(settings)
}

func defaultSettings() Settings {
	return Settings{
		OllamaURL: "http://127.0.0.1:11434", OllamaModel: "qwen3:8b", OllamaTimeout: 90,
		VoiceURL: "http://127.0.0.1:8765", VoiceTimeout: 120,
	}
}

func validateSettings(settings Settings) error {
	if settings.OllamaModel == "" || settings.OllamaTimeout < 1 || settings.OllamaTimeout > 300 || settings.VoiceTimeout < 1 || settings.VoiceTimeout > 300 {
		return errors.New("укажите модель и тайм-ауты от 1 до 300 секунд")
	}
	if strings.Contains(strings.ToLower(settings.OllamaModel), "cloud") {
		return errors.New("укажите локальный тег модели Ollama без cloud")
	}
	for _, endpoint := range []string{settings.OllamaURL, settings.VoiceURL} {
		address, err := url.Parse(endpoint)
		if err != nil || address.Scheme != "http" || address.User != nil || address.Port() == "" || address.RawQuery != "" || address.Fragment != "" || (address.Path != "" && address.Path != "/") {
			return errors.New("для локальной модели нужен URL вида http://127.0.0.1:порт")
		}
		port, err := strconv.Atoi(address.Port())
		if err != nil || port < 1 || port > 65535 {
			return errors.New("порт локального сервиса должен быть от 1 до 65535")
		}
		host := net.ParseIP(address.Hostname())
		if host == nil || !host.IsLoopback() {
			return errors.New("модели должны использовать IP loopback (127.0.0.1 или ::1)")
		}
	}
	if settings.TaxPortalURL != "" {
		address, err := url.Parse(settings.TaxPortalURL)
		if err != nil || address.Scheme != "https" || address.Hostname() == "" || address.User != nil {
			return errors.New("для налогового портала нужен корректный HTTPS URL")
		}
	}
	return nil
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

func transcribe(ctx context.Context, settings Settings, data []byte) (string, error) {
	if len(data) == 0 || len(data) > 8<<20 {
		return "", errors.New("запись пуста или превышает 8 МБ")
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, strings.TrimRight(settings.VoiceURL, "/")+"/transcribe", bytes.NewReader(data))
	if err != nil {
		return "", err
	}
	request.Header.Set("Content-Type", "application/octet-stream")
	response, err := localClient(settings.VoiceTimeout).Do(request)
	if err != nil {
		return "", errors.New("локальный Whisper недоступен. Запустите voice_server.py")
	}
	defer response.Body.Close()
	var result struct{ Text string }
	err = json.NewDecoder(io.LimitReader(response.Body, 64<<10)).Decode(&result)
	if response.StatusCode != 200 || err != nil || strings.TrimSpace(result.Text) == "" {
		return "", errors.New("не удалось распознать речь. Попробуйте ещё раз")
	}
	return result.Text, nil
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
