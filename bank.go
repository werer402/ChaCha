package main

import (
	"crypto/rand"
	"crypto/subtle"
	"errors"
	"fmt"
	"math/big"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
	"unicode"
)

const (
	draft    = "Черновик"
	accepted = "Принят банком"
	executed = "Исполнен"
	rejected = "Отклонён"
)

type Account struct {
	ID, Name, Number string
	Available        int64
}
type Card struct {
	ID, Name, Last4 string
	Limit           int64
	Blocked         bool
}
type Counterparty struct{ ID, Name, UNP, Sector string }
type Document struct {
	ID, Type, Recipient, Purpose, AccountID, TargetID, Status, Date string
	Amount                                                          int64
	Version                                                         int
	Favorite, Priority                                              bool
	acceptedAt                                                      time.Time
}
type Organization struct {
	ID, Name, Role, Package string
	Accounts                []Account
	Cards                   []Card
	Parties                 []Counterparty
	Documents               []Document
	Rent                    int64
	RentDate                string
}
type Entry struct{ Time, Organization, Event, Document, Method string }
type Snapshot struct {
	Active        string
	Organizations []Organization
	Log           []Entry
}
type Action struct {
	Op, Org, ID, Target, Account, Purpose, Method, Code, Challenge, Name string
	Version                                                              int
	Amount                                                               int64
}
type Result struct {
	NeedsClarification bool `json:",omitempty"`
	Text               string
	Draft              *Document `json:",omitempty"`
	Snapshot           *Snapshot `json:",omitempty"`
	Challenge          string    `json:",omitempty"`
	DemoCode           string    `json:",omitempty"`
	Mode               string    `json:",omitempty"`
	PublicQuery        string    `json:",omitempty"`
}
type approval struct {
	ID, Org, Doc, Method, Code string
	Version, Attempts          int
	Expires                    time.Time
}
type Engine struct {
	mu           sync.Mutex
	active       string
	orgs         []Organization
	log          []Entry
	reservations map[string]Document
	approvals    map[string]approval
	completed    map[string]approval
}

func newEngine() *Engine {
	today := time.Now()
	date := func(days int) string { return today.AddDate(0, 0, days).Format("2006-01-02") }
	orgs := []Organization{
		{
			ID: "vector", Name: "ООО «Вектор»", Role: "Владелец", Package: "Старт",
			Accounts: []Account{{"a1", "Основной счёт", "•• 8042", 265000}, {"a2", "Резервный счёт", "•• 3170", 145000}},
			Cards:    []Card{{"c1", "Бизнес-карта", "4242", 90000, false}, {"c2", "Карта команды", "7210", 50000, false}},
			Parties:  []Counterparty{{"p1", "ПакПром", "DEMO-201", "Упаковка"}, {"p2", "ПакСервис", "DEMO-202", "Упаковка"}, {"p3", "Офис Сервис", "DEMO-203", "Аренда"}},
			Documents: []Document{
				{ID: "ПП-1042", Type: "Платёжное поручение", Recipient: "ПакПром", TargetID: "p1", Purpose: "Оплата упаковки", AccountID: "a1", Status: executed, Date: date(-2), Amount: 48000, Version: 1, Favorite: true},
				{ID: "ПП-1040", Type: "Платёжное поручение", Recipient: "Офис Сервис", TargetID: "p3", Purpose: "Аренда офиса", AccountID: "a1", Status: executed, Date: date(-8), Amount: 92000, Version: 1},
				{ID: "ПП-1035", Type: "Платёжное поручение", Recipient: "ПакПром", TargetID: "p1", Purpose: "Оплата упаковки", AccountID: "a1", Status: executed, Date: date(-18), Amount: 31000, Version: 1},
				{ID: "ПП-1030", Type: "Платёжное поручение", Recipient: "ПакСервис", TargetID: "p2", Purpose: "Доплата за упаковку", AccountID: "a1", Status: rejected, Date: date(-19), Amount: 11500, Version: 1},
				{ID: "ЗА-1028", Type: "Заявление", Recipient: "ChaCha Банк", Purpose: "Подключение уведомлений", Status: draft, Date: date(-1), Version: 1},
			}, Rent: 170000, RentDate: today.AddDate(0, 1, -today.Day()).Format("2006-01-02"),
		},
		{
			ID: "sokol", Name: "ИП Сокол", Role: "Владелец", Package: "Старт",
			Accounts:  []Account{{"b1", "Расчётный счёт", "•• 6193", 98000}},
			Cards:     []Card{{"d1", "Бизнес-карта ИП", "8830", 50000, false}},
			Parties:   []Counterparty{{"p4", "Мастер Снаб", "DEMO-204", "Материалы"}},
			Documents: []Document{{ID: "ПП-1021", Type: "Платёжное поручение", Recipient: "Мастер Снаб", TargetID: "p4", Purpose: "Оплата материалов", AccountID: "b1", Status: executed, Date: date(-4), Amount: 16700, Version: 1}},
			Rent:      74000, RentDate: today.AddDate(0, 1, -today.Day()).Format("2006-01-02"),
		},
	}
	return &Engine{active: orgs[0].ID, orgs: orgs, reservations: map[string]Document{}, approvals: map[string]approval{}, completed: map[string]approval{}}
}

func money(k int64) string {
	sign := ""
	if k < 0 {
		sign = "-"
		k = -k
	}
	return fmt.Sprintf("%s%d,%02d BYN", sign, k/100, k%100)
}

func (e *Engine) snapshot() Snapshot {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.snapshotLocked()
}

func (e *Engine) snapshotLocked() Snapshot {
	orgs := make([]Organization, len(e.orgs))
	copy(orgs, e.orgs)
	for i := range e.orgs {
		org := &e.orgs[i]
		for j := range org.Documents {
			doc := &org.Documents[j]
			if doc.Status == accepted && time.Since(doc.acceptedAt) >= 4*time.Second {
				doc.Status = executed
				e.audit(org.ID, "Исполнено", doc.ID, "")
			}
		}
		orgs[i].Accounts = append([]Account{}, org.Accounts...)
		orgs[i].Cards = append([]Card{}, org.Cards...)
		orgs[i].Parties = append([]Counterparty{}, org.Parties...)
		orgs[i].Documents = append([]Document{}, org.Documents...)
	}
	return Snapshot{e.active, orgs, append([]Entry{}, e.log...)}
}

func (e *Engine) audit(org, event, id, method string) {
	e.log = append(e.log, Entry{time.Now().Format(time.RFC3339), org, event, id, method})
}

func (e *Engine) apply(a Action) (Result, error) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if a.Org != e.active {
		return Result{}, errors.New("Активная организация изменилась. Повторите запрос.")
	}
	org := findOrg(e.orgs, e.active)
	result, err := e.applyLocked(org, a)
	if err == nil {
		snapshot := e.snapshotLocked()
		result.Snapshot = &snapshot
		if result.Draft != nil {
			doc := *result.Draft
			result.Draft = &doc
		}
	}
	return result, err
}

func findOrg(orgs []Organization, id string) *Organization {
	for i := range orgs {
		if orgs[i].ID == id {
			return &orgs[i]
		}
	}
	return nil
}
func account(org *Organization, id string) *Account {
	for i := range org.Accounts {
		if org.Accounts[i].ID == id {
			return &org.Accounts[i]
		}
	}
	return nil
}
func card(org *Organization, id string) *Card {
	for i := range org.Cards {
		if org.Cards[i].ID == id {
			return &org.Cards[i]
		}
	}
	return nil
}
func party(org *Organization, id string) *Counterparty {
	for i := range org.Parties {
		if org.Parties[i].ID == id {
			return &org.Parties[i]
		}
	}
	return nil
}
func document(org *Organization, id string) *Document {
	for i := range org.Documents {
		if org.Documents[i].ID == id {
			return &org.Documents[i]
		}
	}
	return nil
}
func (e *Engine) currentDraft(org *Organization, id string) (*Document, bool) {
	if doc := document(org, id); doc != nil {
		return doc, true
	}
	doc, ok := e.reservations[org.ID+":"+id]
	return &doc, ok
}
func (e *Engine) saveDraft(org *Organization, doc Document) {
	if saved := document(org, doc.ID); saved != nil {
		*saved = doc
		return
	}
	delete(e.reservations, org.ID+":"+doc.ID)
	org.Documents = append([]Document{doc}, org.Documents...)
}
func (e *Engine) checkDraft(org *Organization, a Action) (*Document, error) {
	doc, ok := e.currentDraft(org, a.ID)
	if !ok || doc.Status != draft || doc.Version != a.Version {
		return nil, errors.New("Черновик изменился или уже отправлен. Откройте актуальную версию.")
	}
	return doc, nil
}

func validateTransfer(org *Organization, doc Document) (*Account, error) {
	src := account(org, doc.AccountID)
	if doc.Amount < 1 || doc.Amount > 1000000000 || src == nil {
		return nil, errors.New("Укажите допустимую сумму и счёт списания")
	}
	if src.Available < doc.Amount {
		return nil, fmt.Errorf("На счёте доступно %s. Выберите другой счёт или измените сумму.", money(src.Available))
	}
	if doc.Type == "Перевод на карту" {
		target := card(org, doc.TargetID)
		if target == nil || target.Blocked {
			return nil, errors.New("Карта недоступна для операции")
		}
	}
	return src, nil
}

func (e *Engine) prepare(org *Organization, a Action) (Result, error) {
	if a.Op == "prepare_request" {
		names := map[string]string{"salary": "Зарплатный проект", "package": "Смена пакета услуг", "currency": "Валютный счёт", "deposit": "Депозит для бизнеса", "merchant": "Торговый эквайринг"}
		name, ok := names[a.Target]
		if !ok {
			return Result{}, errors.New("Выберите доступный продукт")
		}
		doc := Document{ID: "ЗА-" + strings.ToUpper(nonce()[:8]), Type: "Заявка", Recipient: "ChaCha Банк", Purpose: name, Status: draft, Date: time.Now().Format("2006-01-02"), Version: 1}
		e.reservations[org.ID+":"+doc.ID] = doc
		return Result{Text: "Заявка подготовлена к просмотру.", Draft: &doc}, nil
	}
	doc := Document{ID: "ПП-" + strings.ToUpper(nonce()[:8]), Type: "Платёжное поручение", Purpose: strings.TrimSpace(a.Purpose), AccountID: a.Account, TargetID: a.Target, Status: draft, Date: time.Now().Format("2006-01-02"), Amount: a.Amount, Version: 1}
	if doc.AccountID == "" && len(org.Accounts) == 1 {
		doc.AccountID = org.Accounts[0].ID
	}
	if a.Op == "prepare_card" {
		c := card(org, a.Target)
		if c == nil {
			return Result{}, errors.New("Выберите бизнес-карту организации")
		}
		doc.Type, doc.Recipient = "Перевод на карту", c.Name+" •• "+c.Last4
		doc.Purpose = "Пополнение бизнес-карты"
	} else {
		p := party(org, a.Target)
		if p == nil || doc.Purpose == "" || len([]rune(doc.Purpose)) > 180 {
			return Result{}, errors.New("Выберите контрагента и укажите назначение платежа до 180 символов")
		}
		doc.Recipient = p.Name
	}
	src, err := validateTransfer(org, doc)
	if err != nil {
		return Result{}, err
	}
	e.reservations[org.ID+":"+doc.ID] = doc
	return Result{Text: fmt.Sprintf("Подготовил черновик на %s. Ожидаемый доступный остаток — %s. Источник: счёт «%s».", money(doc.Amount), money(src.Available-doc.Amount), src.Name), Draft: &doc}, nil
}

func (e *Engine) issueApproval(org *Organization, a Action) (Result, error) {
	doc, err := e.checkDraft(org, a)
	if err != nil {
		return Result{}, err
	}
	method := "ЭЦП"
	if doc.Type == "Перевод на карту" {
		method = "SMS"
	}
	if a.Method != method {
		return Result{}, fmt.Errorf("Для этого документа используется %s", method)
	}
	for id, item := range e.approvals {
		if time.Now().After(item.Expires) || (item.Org == org.ID && item.Doc == doc.ID) {
			delete(e.approvals, id)
		}
	}
	item := approval{ID: nonce(), Org: org.ID, Doc: doc.ID, Version: doc.Version, Method: method, Expires: time.Now().Add(2 * time.Minute)}
	if method == "SMS" {
		number, err := rand.Int(rand.Reader, big.NewInt(1000000))
		if err != nil {
			return Result{}, err
		}
		item.Code = fmt.Sprintf("%06d", number.Int64())
	}
	e.approvals[item.ID] = item
	return Result{Text: "Подтвердите операцию в банковской форме.", Challenge: item.ID, DemoCode: item.Code, Draft: doc}, nil
}

func (e *Engine) confirm(org *Organization, a Action) (Result, error) {
	if done, ok := e.completed[a.Challenge]; ok && done.Org == org.ID && done.Doc == a.ID && done.Method == a.Method && done.Version == a.Version {
		doc := document(org, a.ID)
		if doc != nil {
			return Result{Text: "Операция уже была отправлена. Текущий статус: " + doc.Status + ".", Draft: doc}, nil
		}
	}
	item, ok := e.approvals[a.Challenge]
	if !ok || item.Org != org.ID || item.Doc != a.ID || item.Version != a.Version || item.Method != a.Method || time.Now().After(item.Expires) {
		return Result{}, errors.New("Подтверждение устарело. Откройте форму заново.")
	}
	doc, err := e.checkDraft(org, a)
	if err != nil {
		return Result{}, err
	}
	valid := item.Method == "ЭЦП" && a.Code == "demo-signature"
	if item.Method == "SMS" {
		valid = subtle.ConstantTimeCompare([]byte(item.Code), []byte(a.Code)) == 1
	}
	if !valid {
		item.Attempts++
		if item.Attempts >= 3 {
			delete(e.approvals, item.ID)
			return Result{}, errors.New("Три неверные попытки. Запросите новый код.")
		}
		e.approvals[item.ID] = item
		return Result{}, errors.New("Подтверждение не прошло проверку. Проверьте код.")
	}
	updated := *doc
	if updated.Amount > 0 {
		src, err := validateTransfer(org, updated)
		if err != nil {
			return Result{}, err
		}
		src.Available -= updated.Amount
	}
	updated.Status, updated.acceptedAt = accepted, time.Now()
	e.saveDraft(org, updated)
	delete(e.approvals, item.ID)
	e.completed[item.ID] = item
	e.audit(org.ID, "Подтверждено", updated.ID, item.Method)
	e.audit(org.ID, "Принято симулятором", updated.ID, "")
	return Result{Text: "Подтверждение принято. Документ " + updated.ID + " — «Принят банком».", Draft: &updated}, nil
}

func (e *Engine) applyLocked(org *Organization, a Action) (Result, error) {
	switch a.Op {
	case "refresh":
		return Result{}, nil
	case "switch":
		if findOrg(e.orgs, a.Target) == nil {
			return Result{}, errors.New("Организация не найдена")
		}
		if a.Target != e.active {
			clear(e.approvals)
			e.active = a.Target
		}
		return Result{Text: "Организация переключена."}, nil
	case "prepare_card", "prepare_payment", "prepare_request":
		return e.prepare(org, a)
	case "save", "edit":
		doc, err := e.checkDraft(org, a)
		if err != nil {
			return Result{}, err
		}
		updated := *doc
		if a.Op == "edit" {
			if updated.Amount > 0 {
				updated.Amount = a.Amount
			}
			if strings.TrimSpace(a.Purpose) != "" && len([]rune(a.Purpose)) <= 180 {
				updated.Purpose = strings.TrimSpace(a.Purpose)
			}
			if doc.Amount > 0 {
				if _, err := validateTransfer(org, updated); err != nil {
					return Result{}, err
				}
			}
			updated.Version++
		}
		e.saveDraft(org, updated)
		e.audit(org.ID, "Сохранён черновик", updated.ID, "")
		return Result{Text: "Черновик сохранён.", Draft: &updated}, nil
	case "challenge":
		return e.issueApproval(org, a)
	case "confirm":
		return e.confirm(org, a)
	case "cancel_approval":
		if item, ok := e.approvals[a.Challenge]; ok && item.Org == org.ID {
			delete(e.approvals, a.Challenge)
		}
		return Result{}, nil
	case "favorite", "priority":
		doc := document(org, a.ID)
		if doc == nil {
			return Result{}, errors.New("Сначала сохраните документ")
		}
		if a.Op == "favorite" {
			doc.Favorite = !doc.Favorite
		} else {
			doc.Priority = !doc.Priority
		}
		return Result{Text: "Список документов обновлён."}, nil
	case "card_limit", "card_block":
		selected := card(org, a.Target)
		if selected == nil {
			return Result{}, errors.New("Карта не найдена")
		}
		if a.Op == "card_limit" {
			if a.Amount < 1 || a.Amount > 100000000 {
				return Result{}, errors.New("Укажите корректный лимит")
			}
			selected.Limit = a.Amount
		} else {
			selected.Blocked = !selected.Blocked
		}
		e.audit(org.ID, "Настройки карты", selected.ID, "")
		return Result{Text: "Настройки тестовой карты обновлены."}, nil
	case "rename_account":
		selected := account(org, a.Account)
		name := strings.TrimSpace(a.Name)
		if selected == nil || name == "" || len([]rune(name)) > 40 {
			return Result{}, errors.New("Введите название счёта до 40 символов")
		}
		selected.Name = name
		e.audit(org.ID, "Название счёта", selected.ID, "")
		return Result{Text: "Название счёта обновлено."}, nil
	default:
		return Result{}, errors.New("Действие недоступно")
	}
}

func listDocuments(org *Organization, status, query string, favorites bool) []Document {
	query = strings.ToLower(strings.TrimSpace(query))
	out := make([]Document, 0, len(org.Documents))
	for _, d := range org.Documents {
		if (status != "" && d.Status != status) || (favorites && !d.Favorite) {
			continue
		}
		if query != "" && !strings.Contains(strings.ToLower(d.Recipient+" "+d.ID+" "+d.Purpose+" "+d.Type), query) {
			continue
		}
		out = append(out, d)
	}
	sort.SliceStable(out, func(i, j int) bool { return out[i].Date > out[j].Date })
	return out
}

var groupedAmount = regexp.MustCompile(`^([0-9]+|[0-9]{1,3}([ \x{00A0}\x{202F}][0-9]{3})+)([.,][0-9]{1,2})?$`)

func moneyText(s string) (int64, error) {
	s = strings.TrimSpace(s)
	if !groupedAmount.MatchString(s) {
		return 0, errors.New("укажите положительную сумму с точностью до двух знаков")
	}
	s = strings.ReplaceAll(strings.Map(func(r rune) rune {
		if unicode.IsSpace(r) {
			return -1
		}
		return r
	}, s), ",", ".")
	parts := strings.Split(s, ".")
	rubles, err := strconv.ParseInt(parts[0], 10, 64)
	if err != nil || rubles > 10000000 {
		return 0, errors.New("Сумма выходит за диапазон симулятора")
	}
	cents := int64(0)
	if len(parts) == 2 {
		cents, _ = strconv.ParseInt((parts[1] + "0")[:2], 10, 64)
	}
	value := rubles*100 + cents
	if value < 1 || value > 1000000000 {
		return 0, errors.New("Укажите положительную сумму до 10 000 000 BYN")
	}
	return value, nil
}
