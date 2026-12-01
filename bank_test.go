package main

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func mustApply(t *testing.T, e *Engine, a Action) Result {
	t.Helper()
	r, err := e.apply(a)
	if err != nil {
		t.Fatal(err)
	}
	return r
}

func TestTransferApprovalAndRetry(t *testing.T) {
	e := newEngine()
	original := e.snapshot().Organizations[0].Accounts[0].Available
	result := mustApply(t, e, Action{Op: "prepare_card", Org: "vector", Target: "c1", Account: "a1", Amount: 15000})
	doc := result.Draft
	if result.Snapshot.Organizations[0].Accounts[0].Available != original {
		t.Fatal("draft changed available balance")
	}
	action := Action{Org: "vector", ID: doc.ID, Version: doc.Version, Method: "SMS", Op: "challenge"}
	challenge := mustApply(t, e, action)
	action.Op, action.Challenge, action.Code = "confirm", challenge.Challenge, "bad"
	if _, err := e.apply(action); err == nil {
		t.Fatal("accepted wrong SMS code")
	}
	action.Code = challenge.DemoCode
	mustApply(t, e, action)
	mustApply(t, e, action)
	final := e.snapshot()
	if final.Organizations[0].Accounts[0].Available != original-15000 || len(final.Log) != 2 {
		t.Fatalf("unexpected result after duplicate confirmation: %+v", final)
	}
}

func TestEditInvalidatesElectronicSignature(t *testing.T) {
	e := newEngine()
	result := mustApply(t, e, Action{Op: "prepare_payment", Org: "vector", Target: "p1", Account: "a1", Amount: 4000, Purpose: "Упаковка"})
	doc := result.Draft
	a := Action{Op: "challenge", Org: "vector", ID: doc.ID, Version: doc.Version, Method: "ЭЦП"}
	challenge := mustApply(t, e, a)
	edited := mustApply(t, e, Action{Op: "edit", Org: "vector", ID: doc.ID, Version: doc.Version, Amount: 4100, Purpose: "Подготовка заказа"})
	a.Op, a.Challenge, a.Code = "confirm", challenge.Challenge, "demo-signature"
	if _, err := e.apply(a); err == nil {
		t.Fatal("old signature still valid after edit")
	}
	a.Op, a.Version = "challenge", edited.Draft.Version
	challenge = mustApply(t, e, a)
	a.Op, a.Challenge = "confirm", challenge.Challenge
	final := mustApply(t, e, a)
	if final.Draft.Amount != 4100 || final.Draft.Status != accepted {
		t.Fatalf("unexpected payment: %+v", final.Draft)
	}
}

func TestOllamaClientDoesNotSendBankState(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/chat" {
			t.Errorf("path %s", r.URL.Path)
		}
		var body map[string]any
		if err := json.NewDecoder(r.Body).Decode(&body); err != nil {
			t.Error(err)
		}
		messages := body["messages"].([]any)
		if len(messages) != 2 || messages[1].(map[string]any)["content"] != "Покажи баланс" {
			t.Errorf("unexpected model input: %v", messages)
		}
		json.NewEncoder(w).Encode(map[string]any{"message": map[string]string{"content": `{"Op":"balance","Target":"","Account":"","Amount":"","Purpose":""}`}})
	}))
	defer server.Close()
	e := newEngine()
	got, err := chat(context.Background(), e, Settings{OllamaURL: server.URL, OllamaModel: "qwen3:8b", OllamaTimeout: 2, StrictModel: true}, ChatInput{Org: "vector", Text: "Покажи баланс"})
	if err != nil || !strings.Contains(got.Text, "2650,00 BYN") || !strings.Contains(got.Mode, "qwen3:8b") {
		t.Fatalf("unexpected reply: %+v %v", got, err)
	}
}

func TestWithoutConfirmationMoneyDoesNotMove(t *testing.T) {
	e := newEngine()
	org := findOrg(e.snapshot().Organizations, "vector")
	intent := fallback("Переведи 150 BYN на бизнес-карту 4242", org)
	prepared, err := runIntent(e, org, intent, "Переведи 150 BYN на бизнес-карту 4242", false)
	if err != nil || prepared.Draft == nil || prepared.Draft.Amount != 15000 {
		t.Fatalf("unexpected result: %+v %v", prepared, err)
	}
	if prepared.Snapshot.Organizations[0].Accounts[0].Available != 265000 {
		t.Fatal("preparation debited account")
	}
	result, err := runIntent(e, org, fallback("да", org), "да", false)
	if err != nil || result.Draft != nil || len(e.snapshot().Log) != 0 {
		t.Fatal("chat confirmed an operation")
	}
}

func TestDesktopMoneyAndCardReferences(t *testing.T) {
	e := newEngine()
	org := findOrg(e.snapshot().Organizations, "vector")
	input := "Переведи 1 500,50 BYN на бизнес-карту 4242"
	reply, err := runIntent(e, org, fallback(input, org), input, false)
	if err != nil || reply.Draft == nil || reply.Draft.Amount != 150050 {
		t.Fatalf("grouped amount was not preserved: %+v %v", reply, err)
	}
	for _, query := range []string{
		"Переведи 150 BYN на карту 12344242",
		"Переведи 150 BYN на карту 4242 или 7210",
		"Переведи 1 50 BYN на карту 4242",
	} {
		result, err := runIntent(e, org, fallback(query, org), query, false)
		if err != nil || result.Draft != nil {
			t.Fatalf("created a draft for %q: %+v %v", query, result, err)
		}
	}
}

func TestClosingConfirmationInvalidatesChallenge(t *testing.T) {
	e := newEngine()
	r := mustApply(t, e, Action{Org: "vector", Op: "prepare_card", Target: "c1", Account: "a1", Amount: 15000})
	action := Action{Org: "vector", Op: "challenge", ID: r.Draft.ID, Version: r.Draft.Version, Method: "SMS"}
	approval := mustApply(t, e, action)
	mustApply(t, e, Action{Org: "vector", Op: "cancel_approval", Challenge: approval.Challenge})
	action.Op, action.Challenge, action.Code = "confirm", approval.Challenge, approval.DemoCode
	if _, err := e.apply(action); err == nil {
		t.Fatal("canceled code debited the account")
	}
}
