package main

import (
	"context"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

func TestBundleFindsRootWeights(t *testing.T) {
	root := filepath.Join(t.TempDir(), "portable ChaCha")
	suffix := ""
	if runtime.GOOS == "windows" {
		suffix = ".exe"
	}
	qwenBinary := filepath.Join(root, "runtime", "llama", "llama-cli"+suffix)
	voiceBinary := filepath.Join(root, "runtime", "whisper", "whisper-cli"+suffix)
	qwenWeights := filepath.Join(root, "my-trained-qwen.gguf")
	voiceWeights := filepath.Join(root, "ggml-small-q5_1.bin")
	for _, path := range []string{qwenBinary, voiceBinary, qwenWeights, voiceWeights} {
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, nil, 0600); err != nil {
			t.Fatal(err)
		}
	}
	settings := bundleSettings(defaultSettings(), root)
	if settings.LlamaBinary != qwenBinary || settings.LlamaModel != qwenWeights || settings.WhisperBinary != voiceBinary || settings.WhisperModel != voiceWeights {
		t.Fatalf("unexpected bundle settings: %+v", settings)
	}
}

func TestLocalModelFiles(t *testing.T) {
	root := os.Getenv("CHACHA_TEST_BUNDLE")
	if root == "" {
		t.Skip("set CHACHA_TEST_BUNDLE to run with local model files")
	}
	settings := bundleSettings(defaultSettings(), root)
	settings.StrictModel = true
	ctx := context.Background()
	engine := newEngine()
	for _, tc := range []struct{ query, want string }{
		{"Покажи баланс", "2650,00 BYN"},
		{"Хватит ли денег до конца месяца?", "аренда"},
		{"Найди последний платёж ПакПром", "ПП-1042"},
	} {
		result, err := chat(ctx, engine, settings, ChatInput{Org: "vector", Text: tc.query})
		if err != nil || !strings.Contains(result.Text, tc.want) {
			t.Fatalf("%q: %+v %v", tc.query, result, err)
		}
	}
	result, err := chat(ctx, engine, settings, ChatInput{Org: "vector", Text: "Переведи 150 BYN на бизнес-карту 4242"})
	if err != nil || result.Draft == nil || result.Draft.Amount != 15000 || engine.snapshot().Organizations[0].Accounts[0].Available != 265000 {
		t.Fatalf("unexpected draft: %+v %v", result, err)
	}
	if audioPath := os.Getenv("CHACHA_TEST_WAV"); audioPath != "" {
		audio, err := os.ReadFile(audioPath)
		if err != nil {
			t.Fatal(err)
		}
		spoken, err := transcribe(ctx, settings, audio)
		if err != nil || !strings.Contains(strings.ToLower(spoken), "баланс") {
			t.Fatalf("unexpected transcription: %q %v", spoken, err)
		}
		t.Logf("Whisper: %s", spoken)
		answer, err := chat(ctx, engine, settings, ChatInput{Org: "vector", Text: spoken})
		if err != nil || !strings.Contains(answer.Text, "2650,00 BYN") {
			t.Fatalf("unexpected voice reply: %+v %v", answer, err)
		}
	}
}

func TestTaxQuestionNeverRunsForecast(t *testing.T) {
	settings := defaultSettings()
	settings.StrictModel = true
	result, err := chat(context.Background(), newEngine(), settings, ChatInput{
		Org: "vector", Text: "Посчитай какие налоги мне нужно заплатить",
	})
	if err != nil || !strings.Contains(result.Text, "налоговый режим") || strings.Contains(result.Text, "аренда") {
		t.Fatalf("unexpected answer to tax question: %+v %v", result, err)
	}
}
