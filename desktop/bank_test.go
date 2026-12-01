package main

import (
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

func TestWithoutConfirmationMoneyDoesNotMove(t *testing.T) {
	e := newEngine()
	org := findOrg(e.snapshot().Organizations, "vector")
	intent := fallback("Переведи 150 BYN на бизнес-карту 4242", org)
	prepared, err := runIntent(e, org, intent, "Переведи 150 BYN на бизнес-карту 4242")
	if err != nil || prepared.Draft == nil || prepared.Draft.Amount != 15000 {
		t.Fatalf("unexpected result: %+v %v", prepared, err)
	}
	if prepared.Snapshot.Organizations[0].Accounts[0].Available != 265000 {
		t.Fatal("preparation debited account")
	}
	result, err := runIntent(e, org, fallback("да", org), "да")
	if err != nil || result.Draft != nil || len(e.snapshot().Log) != 0 {
		t.Fatal("chat confirmed an operation")
	}
}

func TestDesktopMoneyAndCardReferences(t *testing.T) {
	e := newEngine()
	org := findOrg(e.snapshot().Organizations, "vector")
	input := "Переведи 1 500,50 BYN на бизнес-карту 4242"
	reply, err := runIntent(e, org, fallback(input, org), input)
	if err != nil || reply.Draft == nil || reply.Draft.Amount != 150050 {
		t.Fatalf("grouped amount was not preserved: %+v %v", reply, err)
	}
	for _, query := range []string{
		"Переведи 150 BYN на карту 12344242",
		"Переведи 150 BYN на карту 4242 или 7210",
		"Переведи 1 50 BYN на карту 4242",
	} {
		result, err := runIntent(e, org, fallback(query, org), query)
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
