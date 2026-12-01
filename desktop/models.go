package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"time"
)

type Settings struct {
	TaxPortalURL  string `json:"tax_portal_url,omitempty"`
	AgentURL      string `json:"agent_url,omitempty"`
	LlamaBinary   string `json:"llama_binary"`
	LlamaModel    string `json:"llama_model"`
	LlamaTimeout  int    `json:"llama_timeout_seconds"`
	WhisperBinary string `json:"whisper_binary"`
	WhisperModel  string `json:"whisper_model"`
	VoiceTimeout  int    `json:"whisper_timeout_seconds"`
	StrictModel   bool   `json:"strict_model"`
}

func defaultSettings() Settings {
	return Settings{LlamaTimeout: 90, VoiceTimeout: 120}
}

func loadSettings(path string) (Settings, error) {
	settings := defaultSettings()
	file, err := os.Open(path)
	if errors.Is(err, os.ErrNotExist) {
		return settings, nil
	}
	if err != nil {
		return settings, err
	}
	defer file.Close()
	decoder := json.NewDecoder(file)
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

func validateSettings(settings Settings) error {
	if settings.TaxPortalURL != "" {
		port, err := url.Parse(settings.TaxPortalURL)
		if err != nil || port.Scheme != "https" || port.Hostname() == "" || port.User != nil {
			return errors.New("для налогового сервиса нужен полный HTTPS-адрес")
		}
	}
	if settings.LlamaTimeout < 1 || settings.LlamaTimeout > 300 || settings.VoiceTimeout < 1 || settings.VoiceTimeout > 300 {
		return errors.New("укажите тайм-ауты от 1 до 300 секунд")
	}
	for _, model := range []struct{ label, binary, weights, suffix string }{
		{"Qwen", settings.LlamaBinary, settings.LlamaModel, ".gguf"},
		{"Whisper", settings.WhisperBinary, settings.WhisperModel, ".bin"},
	} {
		if model.binary == "" && model.weights == "" {
			continue
		}
		if !filepath.IsAbs(model.binary) || !filepath.IsAbs(model.weights) || !strings.EqualFold(filepath.Ext(model.weights), model.suffix) {
			return fmt.Errorf("%s: задайте абсолютные пути к программе и файлу %s", model.label, model.suffix)
		}
	}
	return nil
}

func bundleSettings(settings Settings, root string) Settings {
	root, err := filepath.Abs(root)
	if err != nil {
		return settings
	}
	suffix := ""
	if runtime.GOOS == "windows" {
		suffix = ".exe"
	}
	for _, pair := range []struct {
		binary, weights      *string
		tool, model, pattern string
	}{
		{&settings.LlamaBinary, &settings.LlamaModel, "llama", "Qwen3-0.6B-Q8_0.gguf", "*.gguf"},
		{&settings.WhisperBinary, &settings.WhisperModel, "whisper", "ggml-small-q5_1.bin", "ggml-*.bin"},
	} {
		if *pair.binary != "" || *pair.weights != "" {
			continue
		}
		binary := filepath.Join(root, "runtime", pair.tool, pair.tool+"-cli"+suffix)
		model := filepath.Join(root, pair.model)
		if !regularFile(model) {
			entries, _ := os.ReadDir(root)
			var candidates []string
			for _, entry := range entries {
				match, _ := filepath.Match(pair.pattern, entry.Name())
				if match && regularFile(filepath.Join(root, entry.Name())) {
					candidates = append(candidates, entry.Name())
				}
			}
			if len(candidates) != 1 {
				continue
			}
			model = filepath.Join(root, candidates[0])
		}
		if regularFile(binary) {
			*pair.binary, *pair.weights = binary, model
		}
	}
	return settings
}

func regularFile(path string) bool {
	info, err := os.Stat(path)
	return err == nil && info.Mode().IsRegular()
}

func nonce() string {
	var value [16]byte
	if _, err := rand.Read(value[:]); err != nil {
		panic(err)
	}
	return hex.EncodeToString(value[:])
}

const intentPrompt = `Извлеки намерение для бизнес-банка. Верни JSON с полями Op, Target, Account, Amount, Purpose. Op: balance (остаток), history (найти платежи), latest (статус), repeat (повторить платёж), card (пополнить карту), payment (оплатить поставщику), forecast (хватит ли денег), stats (расходы), lookup (контрагент), web (интернет-поиск), help (навигация), unknown. Для карты Target — последние четыре цифры, для контрагента — название из запроса. Amount — сумма в BYN десятичной строкой. Пустые поля — "". Не выдумывай данные. Подтверждение и коды: unknown.
Запрос: Покажи, сколько денег доступно
JSON: {"Op":"balance","Target":"","Account":"","Amount":"","Purpose":""}
Запрос: Переведи 150 BYN на бизнес-карту 4242
JSON: {"Op":"card","Target":"4242","Account":"","Amount":"150","Purpose":""}`

func classifyLocal(ctx context.Context, settings Settings, query string) (Intent, error) {
	if settings.LlamaBinary == "" || settings.LlamaModel == "" {
		return Intent{}, errors.New("положите GGUF рядом с запускателями или задайте пути в настройках")
	}
	query = strings.NewReplacer("<|", "< |", "|>", "| >").Replace(query)
	prompt := "<|im_start|>system\n" + intentPrompt + "<|im_end|>\n<|im_start|>user\n" + query + "<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
	enum, err := json.Marshal(scopes)
	if err != nil {
		return Intent{}, err
	}
	schema := `{"type":"object","required":["Op","Target","Account","Amount","Purpose"],"additionalProperties":false,"properties":{"Op":{"type":"string","enum":` + string(enum) + `},"Target":{"type":"string"},"Account":{"type":"string"},"Amount":{"type":"string"},"Purpose":{"type":"string"}}}`
	work, err := os.MkdirTemp("", "chacha-qwen-")
	if err != nil {
		return Intent{}, err
	}
	defer os.RemoveAll(work)
	input := filepath.Join(work, "prompt.txt")
	if err := os.WriteFile(input, []byte(prompt), 0600); err != nil {
		return Intent{}, err
	}
	output, err := runLocal(ctx, settings.LlamaTimeout, settings.LlamaBinary, settings.LlamaModel,
		"-f", input, "--json-schema", schema, "-no-cnv", "--no-display-prompt", "--no-warmup",
		"-c", "2048", "-n", "160", "--temp", "0", "-ngl", "0", "-t", "4")
	if err != nil {
		return Intent{}, err
	}
	var intent Intent
	decoder := json.NewDecoder(bytes.NewReader(output))
	decoder.DisallowUnknownFields()
	if err := decoder.Decode(&intent); err != nil || !slices.Contains(scopes, intent.Op) {
		return Intent{}, errors.New("модель вернула некорректное намерение")
	}
	return intent, nil
}

func runLocal(ctx context.Context, seconds int, binary, model string, args ...string) ([]byte, error) {
	for _, path := range []string{binary, model} {
		if !regularFile(path) {
			return nil, fmt.Errorf("проверьте путь к файлу %s", path)
		}
	}
	ctx, cancel := context.WithTimeout(ctx, time.Duration(seconds)*time.Second)
	defer cancel()
	command := exec.CommandContext(ctx, binary, append([]string{"-m", model}, args...)...)
	command.Dir = filepath.Dir(binary)
	output, err := command.Output()
	if ctx.Err() != nil {
		return nil, ctx.Err()
	}
	if err != nil {
		return nil, fmt.Errorf("%s: %w", filepath.Base(binary), err)
	}
	return output, nil
}

func transcribe(ctx context.Context, settings Settings, data []byte) (string, error) {
	if settings.WhisperBinary == "" || settings.WhisperModel == "" {
		return "", errors.New("положите веса Whisper рядом с запускателями или задайте пути в настройках")
	}
	if len(data) == 0 || len(data) > 8<<20 {
		return "", errors.New("запись пуста или превышает 8 МБ")
	}
	work, err := os.MkdirTemp("", "chacha-whisper-")
	if err != nil {
		return "", err
	}
	defer os.RemoveAll(work)
	input, output := filepath.Join(work, "voice.wav"), filepath.Join(work, "result")
	if err := os.WriteFile(input, data, 0600); err != nil {
		return "", err
	}
	if _, err := runLocal(ctx, settings.VoiceTimeout, settings.WhisperBinary, settings.WhisperModel,
		"-f", input, "-l", "ru", "-ng", "-nt", "-np", "-otxt", "-of", output); err != nil {
		return "", fmt.Errorf("Whisper: %w", err)
	}
	result, err := os.ReadFile(output + ".txt")
	if err != nil || strings.TrimSpace(string(result)) == "" {
		return "", errors.New("не удалось распознать речь. Попробуйте ещё раз")
	}
	return strings.TrimSpace(string(result)), nil
}
