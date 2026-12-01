package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"strings"
)

type ChatInput struct{ Org, Text, Clarify string }
type Intent struct{ Op, Target, Account, Amount, Purpose string }

var scopes = []string{"balance", "history", "latest", "repeat", "card", "payment", "forecast", "stats", "lookup", "web", "help", "unknown"}

const numberPattern = `[+−-]?[0-9]+([ \x{00A0}\x{202F}]+[0-9]+)*([.,][0-9]+)?`

var numericAmount = regexp.MustCompile(`(` + numberPattern + `)[[:space:]]*(byn|руб(лей|ля)?|белорусских рублей)`)
var numberTokens = regexp.MustCompile(numberPattern)

func refs(query string) []string {
	return numberTokens.FindAllString(numericAmount.ReplaceAllString(strings.ToLower(query), " "), -1)
}

var documentID = regexp.MustCompile(`(?i)(ПП|ЗА)-[0-9a-f]{4,8}`)
var negativeAmount = regexp.MustCompile(`(^|[[:space:]])-[[:space:]]*[0-9]`)

func fromOllama(ctx context.Context, settings Settings, prompt string) (Intent, error) {
	const system = "Ты извлекаешь намерение для локального бизнес-банка. Верни только JSON по схеме. Допустимые op: balance для остатков, history для поиска платежей, latest для статуса, repeat для повторения предыдущего платежа, card для пополнения бизнес-карты, payment для оплаты поставщику, forecast для прогноза денег, stats для статистики, lookup для поиска контрагента, web для публичного поиска, help для навигации, unknown. Никогда не подтверждай действия: голосовое да и коды относятся к unknown. amount — десятичная строка в BYN, target — точное название или последние 4 цифры карты из запроса, account — название счёта из запроса, purpose — назначение из запроса. Для web в target укажи публичный поисковый запрос. При отсутствии значения используй пустую строку. Не выдумывай параметры."
	payload := map[string]any{
		"model": settings.OllamaModel, "stream": false, "think": false,
		"messages": []map[string]string{{"role": "system", "content": system}, {"role": "user", "content": prompt}},
		"format": map[string]any{
			"type": "object", "additionalProperties": false,
			"required": []string{"Op", "Target", "Account", "Amount", "Purpose"},
			"properties": map[string]any{
				"Op":     map[string]any{"type": "string", "enum": scopes},
				"Target": map[string]string{"type": "string"}, "Account": map[string]string{"type": "string"},
				"Amount": map[string]string{"type": "string"}, "Purpose": map[string]string{"type": "string"},
			},
		},
		"options": map[string]any{"temperature": 0, "num_predict": 250, "num_ctx": 4096},
	}
	data, err := json.Marshal(payload)
	if err != nil {
		return Intent{}, err
	}
	request, err := http.NewRequestWithContext(ctx, "POST", strings.TrimRight(settings.OllamaURL, "/")+"/api/chat", bytes.NewReader(data))
	if err != nil {
		return Intent{}, err
	}
	request.Header.Set("Content-Type", "application/json")
	response, err := localClient(settings.OllamaTimeout).Do(request)
	if err != nil {
		return Intent{}, err
	}
	defer response.Body.Close()
	var result struct{ Message struct{ Content string } }
	if response.StatusCode != 200 || json.NewDecoder(io.LimitReader(response.Body, 1<<20)).Decode(&result) != nil {
		return Intent{}, errors.New("Ollama вернул ошибку")
	}
	var intent Intent
	if err := json.Unmarshal([]byte(result.Message.Content), &intent); err != nil {
		return Intent{}, err
	}
	for _, op := range scopes {
		if op == intent.Op {
			return intent, nil
		}
	}
	return Intent{}, errors.New("Ollama вернул неизвестное намерение")
}

func includes(text string, options ...string) bool {
	for _, option := range options {
		if strings.Contains(text, option) {
			return true
		}
	}
	return false
}

func fallback(query string, org *Organization) Intent {
	q := strings.ToLower(query)
	intent := Intent{Op: "unknown"}
	switch {
	case includes(q, "в интернете", "найди в сети", "веб-поиск", "поищи в интернете"):
		intent.Op = "web"
		target := q
		for _, prefix := range []string{"поищи в интернете", "найди в интернете", "в интернете", "найди в сети", "веб-поиск"} {
			target = strings.ReplaceAll(target, prefix, "")
		}
		intent.Target = strings.Trim(target, " :,.")
	case includes(q, "хватит", "прогноз", "до конца месяца", "кассовый разрыв"):
		intent.Op = "forecast"
	case includes(q, "повтори", "повторить"):
		intent.Op = "repeat"
	case includes(q, "переведи", "перевести", "пополни", "пополнить") && includes(q, "карт"):
		intent.Op = "card"
	case includes(q, "оплати", "оплатить", "подготовь платеж", "подготовь платёж", "переведи поставщ"):
		intent.Op = "payment"
	case includes(q, "статус", "платёж прош", "платеж прош", "исполнен") || documentID.MatchString(q):
		intent.Op = "latest"
	case includes(q, "статистик", "сколько заплатили", "сколько потратили", "аналити", "расходы"):
		intent.Op = "stats"
	case includes(q, "баланс", "остат", "сколько денег", "сколько доступно"):
		intent.Op = "balance"
	case includes(q, "платеж", "платёж", "платежи", "операц", "транзакц", "выписк"):
		intent.Op = "history"
	case includes(q, "контрагент", "поставщик", "проверь компанию"):
		intent.Op = "lookup"
	case includes(q, "где", "как", "что уме", "помощь", "привет", "bitax"):
		intent.Op = "help"
	}
	for _, p := range org.Parties {
		if includes(q, strings.ToLower(p.Name), strings.ToLower(p.UNP)) {
			intent.Target = p.Name
			break
		}
	}
	if intent.Op == "card" {
		candidates := refs(q)
		for _, c := range org.Cards {
			for _, number := range candidates {
				if number == c.Last4 {
					intent.Target = c.Last4
				}
			}
		}
		if intent.Target == "" && len(candidates) == 0 {
			for _, c := range org.Cards {
				if strings.Contains(q, strings.ReplaceAll(strings.ToLower(c.Name), "карта", "карт")) {
					intent.Target = c.Last4
					break
				}
			}
		}
	}
	for _, a := range org.Accounts {
		if includes(q, strings.ToLower(a.Name), strings.TrimPrefix(a.Number, "•• ")) {
			intent.Account = a.Name
			break
		}
		alias := strings.Split(strings.ToLower(a.Name), " ")[0]
		if len([]rune(alias)) > 4 && strings.Contains(q, strings.TrimSuffix(alias, "ый")) {
			intent.Account = a.Name
			break
		}
	}
	if intent.Op == "payment" || intent.Op == "card" {
		for _, part := range strings.Split(q, " — уточнение: ") {
			if matched := numericAmount.FindStringSubmatch(part); len(matched) > 1 {
				intent.Amount = matched[1]
				continue
			}
			numbers := numberTokens.FindAllString(part, -1)
			for _, number := range numbers {
				bankID := false
				for _, c := range org.Cards {
					bankID = bankID || c.Last4 == number
				}
				for _, a := range org.Accounts {
					bankID = bankID || strings.HasSuffix(a.Number, " "+number)
				}
				if !bankID {
					intent.Amount = number
					break
				}
			}
		}
		if start := strings.Index(q, " за "); start != -1 {
			purpose, _, _ := strings.Cut(query[start+4:], " — уточнение: ")
			intent.Purpose = "Оплата " + strings.TrimSpace(purpose)
		}
	}
	return intent
}

func chat(ctx context.Context, e *Engine, settings Settings, input ChatInput) (Result, error) {
	query := strings.TrimSpace(input.Text)
	if query == "" || len([]rune(query)) > 800 {
		return Result{}, errors.New("Введите запрос до 800 символов")
	}
	snapshot := e.snapshot()
	org := findOrg(snapshot.Organizations, input.Org)
	if input.Org != snapshot.Active || org == nil {
		return Result{}, errors.New("Активная организация изменилась")
	}
	fullQuery := query
	if input.Clarify != "" && len([]rune(input.Clarify)) <= 800 {
		fullQuery = input.Clarify + " — уточнение: " + query
	}
	intent, err := fromOllama(ctx, settings, fullQuery)
	mode := "Локальная модель · " + settings.OllamaModel
	if ctx.Err() != nil {
		return Result{}, ctx.Err()
	}
	if err != nil {
		if settings.StrictModel {
			return Result{}, errors.New("Локальная модель не ответила. Проверьте Ollama, тег модели и тайм-аут.")
		}
		intent = fallback(fullQuery, org)
		mode = "Демо-режим · встроенные сценарии"
	}
	result, err := runIntent(e, org, intent, fullQuery, settings.PublicSearch)
	result.Mode = mode
	if result.Snapshot == nil {
		latest := e.snapshot()
		if latest.Active != input.Org {
			return Result{}, errors.New("Организация изменилась, повторите запрос")
		}
		result.Snapshot = &latest
	}
	return result, err
}

func namedParty(org *Organization, target string) *Counterparty {
	target = strings.ToLower(strings.TrimSpace(target))
	if target == "" {
		return nil
	}
	for i := range org.Parties {
		p := &org.Parties[i]
		if strings.EqualFold(p.Name, target) || strings.EqualFold(p.UNP, target) || p.ID == target {
			return p
		}
	}
	var found *Counterparty
	for i := range org.Parties {
		p := &org.Parties[i]
		if strings.Contains(strings.ToLower(p.Name), target) {
			if found != nil {
				return nil
			}
			found = p
		}
	}
	return found
}

func namedCard(org *Organization, target, request string, amount int64) *Card {
	target = strings.TrimSpace(target)
	known := map[string]bool{}
	for _, c := range org.Cards {
		known[c.Last4] = true
	}
	for _, a := range org.Accounts {
		known[strings.TrimPrefix(a.Number, "•• ")] = true
	}
	specified := ""
	spoken := strings.ToLower(request)
	for _, reference := range refs(spoken) {
		for _, c := range org.Cards {
			if reference != c.Last4 {
				continue
			}
			if specified != "" && specified != reference {
				return nil
			}
			specified = reference
		}
		if len(reference) >= 4 && !known[reference] {
			value, err := moneyText(reference)
			if err != nil || value != amount {
				return nil
			}
		}
	}
	for i := range org.Cards {
		c := &org.Cards[i]
		named := strings.Contains(spoken, strings.ReplaceAll(strings.ToLower(c.Name), "карта", "карт"))
		verified := (specified == c.Last4) || (specified == "" && named)
		if verified && (target == c.Last4 || strings.EqualFold(target, c.Name)) {
			return c
		}
	}
	if target == "" && specified == "" && len(org.Cards) == 1 {
		return &org.Cards[0]
	}
	return nil
}

func namedAccount(org *Organization, target string) *Account {
	target = strings.TrimSpace(target)
	if target == "" && len(org.Accounts) > 0 {
		return &org.Accounts[0]
	}
	for i := range org.Accounts {
		a := &org.Accounts[i]
		if strings.EqualFold(target, a.Name) || a.Number == target || strings.TrimPrefix(a.Number, "•• ") == target {
			return a
		}
	}
	return nil
}

func runIntent(e *Engine, org *Organization, i Intent, query string, search bool) (Result, error) {
	result := Result{}
	docs := listDocuments(org, "", "", false)
	switch i.Op {
	case "balance":
		var lines []string
		for _, a := range org.Accounts {
			lines = append(lines, a.Name+" "+a.Number+" — "+money(a.Available))
		}
		result.Text = strings.Join(lines, "\n") + "\nИсточник: баланс в банковском симуляторе."
	case "history", "latest", "repeat":
		p := namedParty(org, i.Target)
		id := documentID.FindString(query)
		if i.Target != "" && p == nil && id == "" {
			return Result{Text: "Уточните контрагента или откройте «Документы» для поиска по названиям.", NeedsClarification: true}, nil
		}
		var d *Document
		for index := range docs {
			current := &docs[index]
			if (current.Amount > 0 || id != "") && (id == "" || strings.EqualFold(id, current.ID)) && (p == nil || p.ID == current.TargetID) && (i.Op != "repeat" || (current.Status == executed && current.Type == "Платёжное поручение")) {
				d = current
				break
			}
		}
		if d == nil {
			return Result{Text: "Подходящих операций нет. Уточните контрагента или откройте историю."}, nil
		}
		if i.Op == "repeat" {
			return e.apply(Action{Org: org.ID, Op: "prepare_payment", Target: d.TargetID, Account: d.AccountID, Purpose: d.Purpose, Amount: d.Amount})
		}
		result.Text = fmt.Sprintf("%s · %s · %s\n%s — %s. Статус: «%s».\nИсточник: документы банковского симулятора.", d.ID, d.Date, d.Recipient, money(d.Amount), d.Purpose, d.Status)
	case "card", "payment":
		amount, err := moneyText(i.Amount)
		parts := strings.Split(query, " — уточнение: ")
		if negativeAmount.MatchString(parts[len(parts)-1]) || err != nil {
			return Result{Text: "Укажите положительную сумму в BYN, например 150,50 BYN.", NeedsClarification: true}, nil
		}
		a := namedAccount(org, i.Account)
		if a == nil {
			return Result{Text: "Уточните счёт списания. Названия доступны в разделе «Счета».", NeedsClarification: true}, nil
		}
		action := Action{Org: org.ID, Account: a.ID, Amount: amount}
		if i.Op == "card" {
			c := namedCard(org, i.Target, query, amount)
			if c == nil {
				var names []string
				for _, candidate := range org.Cards {
					names = append(names, candidate.Name+" •• "+candidate.Last4)
				}
				return Result{Text: "Укажите одну из карт организации: " + strings.Join(names, ", ") + ".", NeedsClarification: true}, nil
			}
			action.Op = "prepare_card"
			action.Target = c.ID
		} else {
			p := namedParty(org, i.Target)
			if p == nil || strings.TrimSpace(i.Purpose) == "" {
				return Result{Text: "Укажите название получателя, сумму и назначение, например «Оплати ПакПрому 150 BYN за упаковку».", NeedsClarification: true}, nil
			}
			action.Op, action.Target, action.Purpose = "prepare_payment", p.ID, i.Purpose
		}
		result, err = e.apply(action)
		if err != nil {
			return Result{Text: err.Error()}, nil
		}
	case "forecast":
		var available int64
		for _, a := range org.Accounts {
			available += a.Available
		}
		diff := available - org.Rent
		summary := "Ожидаемый остаток — " + money(diff) + "."
		if diff < 0 {
			summary = "На известные списания не хватит " + money(-diff) + "."
		}
		result.Text = fmt.Sprintf("До конца месяца доступно %s. Известный расход: аренда %s (%s). %s\nИсточники: балансы счетов и демонстрационный график расходов. Другие поступления и списания в расчёт не вошли.", money(available), money(org.Rent), org.RentDate, summary)
	case "stats":
		var total int64
		count := 0
		for _, d := range docs {
			if d.Status == executed && d.Amount > 0 {
				total += d.Amount
				count++
			}
		}
		result.Text = fmt.Sprintf("В доступной истории %d исполненных исходящих операций на %s. Периоды, получателей и статусы можно посмотреть в «Документах».\nИсточник: документы банковского симулятора.", count, money(total))
	case "lookup":
		if p := namedParty(org, i.Target); p != nil {
			result.Text = fmt.Sprintf("%s · %s · %s. Отчёт доступен по кнопке «Проверить» в справочнике.\nИсточник: справочник симулятора.", p.Name, p.UNP, p.Sector)
		} else {
			var names []string
			for _, p := range org.Parties {
				names = append(names, p.Name)
			}
			result.Text = "В справочнике: " + strings.Join(names, ", ") + ". Укажите, кого найти."
		}
	case "web":
		if !search {
			result.Text = "Публичный поиск выключен. Параметр public_search описан в MODEL_SETUP.md."
			break
		}
		result.Text = "Проверьте формулировку и отправьте публичный запрос в разделе «Поиск». Используется поиск по русской Википедии."
		result.PublicQuery = i.Target
	case "help":
		result.Text = "Могу показать баланс, последний платёж и прогноз до конца месяца, подготовить платёж или перевод на карту. Для печати и подписания откройте «Документы», для продуктов и зарплатного проекта — «Сервисы»."
	default:
		result.Text = "Уточните задачу. Например: «Найди последний платёж ПакПром», «Покажи баланс» или «Хватит ли денег до конца месяца?»"
	}
	return result, nil
}
