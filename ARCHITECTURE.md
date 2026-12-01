# Архитектура ChaCha — AI-агент для бизнес-банка ИП/ЮЛ

> **Space Hackathon with VADAROD (1–3 декабря 2026)**
> Полностью локальный защищённый контур: **iOS SwiftUI клиент** + **FastAPI Gateway** + **Agent Orchestrator (Ollama Qwen 7B/8B + Guardrails + ExecutionTrace)** + **Whisper STT** + **Mock Bank REST API (СДБО / АБС)** + **SQLite Audit Store**.

---

## 1. Общая схема компонентов

```mermaid
flowchart TD
    subgraph iOS["📱 iOS SwiftUI App (iPhone 17)"]
        Home["Главная (Счета, Выписка, Переключатель 10 клиентов)"]
        Chat["✨ Чат с ИИ-агентом + История диалогов + Микрофон"]
        SMSModal["SMS-подтверждение (6-значный OTP баннер + ввод)"]
        Docs["Документы / Платежи / Продукты"]
        Jury["🛠 Пульт жюри: Fault Injection (API 500) + Аудит-лог"]
    end

    subgraph Server["💻 Ноутбук RTX 5060 (8 ГБ VRAM) + Ryzen 7 260 — FastAPI (0.0.0.0:8000)"]
        Gateway["Agent & Demo API (/api/agent/*, /api/audit/*, /api/demo/*)"]
        Whisper["STT Service: faster-whisper (small, int8, CPU/CUDA)"]
        Orch["Agent Orchestrator + Hard Python Guardrails + Fallback NLU"]
        Ollama["Ollama Local LLM (qwen3:8b / qwen2.5:7b-instruct, Q4_K_M)"]
        BankAPI["Mock Bank REST API (/api/v1/...) — строгие заголовки и EAV"]
        DB[("Bank State + Idempotency + OTP Store")]
        Audit[("SQLite Structured Audit Log + ExecutionTrace")]
    end

    Chat -- "POST /api/agent/transcribe (m4a/wav)" --> Whisper
    Chat -- "POST /api/agent/chat" --> Gateway
    SMSModal -- "POST /api/agent/request-sms & /confirm-sms" --> Gateway
    Home & Docs -- "GET /api/v1/clients, /balance, /documents" --> BankAPI
    Jury -- "GET /api/audit/logs, POST /api/demo/faults, /reset" --> Gateway

    Gateway --> Orch
    Orch <--> Ollama
    Orch -- "HTTP (X-Request-ID, Authorization, X-Idempotency-Key)" --> BankAPI
    BankAPI <--> DB
    Orch & BankAPI --> Audit
```

### Распределение ресурсов под RTX 5060 Laptop (8 ГБ VRAM) + Ryzen 7 260
- **Ollama (`OLLAMA_NO_CLOUD=1`)**: `qwen3:8b` (`~5.2 ГБ VRAM`) или `qwen2.5:7b-instruct` (`~4.7 ГБ VRAM`), контекст `4096`, `temperature=0.1`. Все веса целиком в GDDR7 VRAM без свопа в RAM.
- **Whisper STT (`faster-whisper`)**: модель `small` в `int8` на `cpu` (8 ядер Zen 4 Ryzen 7 260 распознают 5–10 сек русской речи за ~0.4–0.7 с, оставляя **всю** видеопамять свободной для LLM) либо на `cuda` (`~0.8 ГБ VRAM`).
- **Режим отказоустойчивости на демо**: если Ollama не запущена или вернула невалидный tool-call после 1 ретрая, включается детерминированный NLU-маршрутизатор (`FallbackPlanner`), который выполняет те же реальные HTTP-вызовы к `/api/v1/...` и формирует честный `ExecutionTrace`. Агент **никогда** не зависает на защите.

---

## 2. Структура репозитория

```text
ChaCha/
├── ARCHITECTURE.md                 # Этот документ
├── backend/                        # Python 3.11+ серверная часть (FastAPI)
│   ├── README.md                   # Быстрый старт на Windows/Linux (RTX 5060) и macOS
│   ├── requirements.txt            # Зависимости бэкенда и Whisper
│   ├── run_server.py               # Точка запуска uvicorn (0.0.0.0:8000)
│   ├── seed_from_docx.py           # Парсер .docx из папки «Хакатон» с нормализацией аномалий
│   ├── data/
│   │   ├── seed_data.json          # Готовый нормализованный слепок всех 10 клиентов, счетов, 15 контрагентов, 30 документов
│   │   └── audit.sqlite3           # Структурированный журнал аудита (создаётся автоматически)
│   ├── app/
│   │   ├── __init__.py
│   │   ├── main.py                 # FastAPI-приложение, CORS, роутеры, /api/health
│   │   ├── schemas.py              # Строгие схемы Pydantic v2 (Bank API, Agent API, Audit, Faults)
│   │   ├── audit.py                # SQLite + JSON структурированное логирование для аудита жюри
│   │   ├── bank_store.py           # Хранилище АБС/СДБО, идемпотентность, OTP-коды, Fault Injection
│   │   ├── bank_router.py          # Mock Bank REST API (/api/v1/...) строго по спецификациям .docx
│   │   ├── agent_orchestrator.py   # Оркестратор Qwen/Ollama + Guardrails + ExecutionTrace + Fallback NLU
│   │   ├── agent_router.py         # Эндпоинты чата, SMS-подтверждения, отмены, истории и голоса
│   │   └── speech.py               # Интеграция faster-whisper / прокси к локальному voice_server.py
│   └── tests/
│       └── test_chacha_backend.py  # Автотесты всех эндпоинтов Bank API, 7 операций MVP, SMS и 4 сценариев ошибок
└── iOS/                            # Нативное iOS 17+ SwiftUI приложение (установлено на iPhone 17)
    ├── ChaCha.xcodeproj
    └── ChaCha/
        ├── ChaChaApp.swift         # Навигация, верхний переключатель «Главная / ✨ Чат», переключатель 10 клиентов
        ├── Bank.swift              # Модели, синхронизация с FastAPI + встроенный офлайн-сид всех 10 клиентов
        ├── BackendClient.swift     # Сетевой клиент (Bank API, Agent API, SMS OTP, Whisper upload, Audit, Faults)
        ├── AgentChat.swift         # Чат с ИИ-агентом, микрофон, карточка черновика + SMS-баннер, история чатов
        ├── JuryPanelView.swift     # Пульт жюри: настройка URL сервера, тумблеры API 500, сброс, экран Аудит-лога
        ├── BankForms.swift         # Ручные формы платежей и просмотр документов
        └── Services.swift          # Продукты, контрагенты, раздел «Инфо» с выходом в Пульт жюри
```

---

## 3. Полные контракты API

### 3.1. Mock Bank REST API (`/api/v1/...`)
Все эндпоинты требуют заголовки:
- `Authorization: Bearer <token>` (`401` при отсутствии/пустом значении)
- `X-Request-ID: <UUID>` (`400` при отсутствии/невалидном UUID)
- `X-Idempotency-Key: <UUID>` — обязателен для `POST /documents` и `POST .../sign`:
  - Повтор с тем же ключом и тем же телом возвращает сохранённый ответ (`200`/`201`) без повторного списания.
  - Повтор с тем же ключом и изменённым телом возвращает `409 Conflict`.

| Метод и путь | Назначение | Коды ответа |
|---|---|---|
| `GET /api/v1/clients` | Служебный список всех 10 синтетических клиентов для UI-переключателя | `200`, `500` |
| `GET /api/v1/clients/{id}` | Профиль ЮЛ/ИП, УНП, филиал (`BPSBBY2X`), контакты, массив IBAN | `200`, `400`, `401`, `403`, `404`, `500` |
| `GET /api/v1/accounts/{accountNumber}/balance` | Остаток счёта (`balance` строкой с 2 знаками, `currency {code, alphaCode}`) | `200`, `400`, `401`, `403`, `404`, `500`, `502`, `504` |
| `GET /api/v1/clients/{id}/counterparties?unp=&name=` | Справочник контрагентов клиента (поиск по УНП и подстроке имени) | `200`, `400`, `401`, `403`, `404`, `500` |
| `GET /api/v1/clients/{id}/documents` | Фильтрация документов (`docType`, `statusId`, `dateFrom`, `dateTo`, `isFavorite`, `limit`, `offset`) в каноническом EAV-формате | `200`, `400`, `401`, `403`, `404`, `500` |
| `POST /api/v1/clients/{id}/documents` | Инициализация пустого черновика (`PAYDOCBY`), возвращает `201` + `Location` + `{"id": docId}` | `201`, `400`, `401`, `403`, `404`, `409`, `500` |
| `PATCH /api/v1/clients/{id}/documents/{documentId}` | Заполнение EAV-атрибутов черновика и `isFavorite`; при полноте обязательных полей переводит статус в `17010` («Готов к подписанию») | `200`, `400`, `401`, `403`, `404`, `409`, `422`, `500` |
| `POST /api/v1/clients/{id}/documents/{documentId}/request-sms` | Генерация одноразового 6-значного SMS-кода на 5 минут для документа в статусе `17010`; пишет `SMS_SENT` в аудит-лог | `200`, `400`, `401`, `404`, `409`, `500` |
| `POST /api/v1/clients/{id}/documents/{documentId}/sign` | Проверка `signType: "OTP_SMS"` (или `"GOS_ECP"`), проверка остатка счёта, списание в симуляции, установка `COMMON_COLUMNS_DATE_RECEIVED` и статуса `17020` (**«Принят банком»**) | `200`, `400`, `401`, `403`, `404`, `409`, `422`, `500` |

### 3.2. Agent API (`/api/agent/...`)
- `POST /api/agent/chat`
  - **Вход:** `{session_id, client_id, message, preferred_account?}`
  - **Выход:** `{session_id, message_id, reply, steps[], draft?, execution_trace, tag, tag_style}`
  - Если запрос требует создания платежа и все параметры валидны — агент через HTTP вызывает `POST /documents` + `PATCH /documents/{id}`, возвращает карточку черновика (`status = "waiting"`, `document_id`, полные реквизиты), но **не вызывает** `/sign`.
- `POST /api/agent/request-sms`
  - **Вход:** `{session_id, client_id, document_id}`
  - **Выход:** `{document_id, masked_phone, demo_sms_code, expires_in_sec, message}` — вызывает банковский `/request-sms` и возвращает демо-код для отображения имитации SMS-уведомления на экране iPhone.
- `POST /api/agent/confirm-sms`
  - **Вход:** `{session_id, client_id, document_id, sms_code}`
  - **Действие:** фиксирует `USER_CONFIRMED` в аудит-логе, вызывает `POST /api/v1/clients/{id}/documents/{documentId}/sign` с `signType="OTP_SMS"` и `signature=sms_code`, возвращает обновлённый статус документа (`17020 Принят банком`) и актуальный баланс счёта.
- `POST /api/agent/cancel`
  - **Вход:** `{session_id, client_id, document_id, reason?}`
  - **Действие:** фиксирует `USER_CANCELLED` в аудит-логе, помечает черновик отменённым без движения средств.
- `POST /api/agent/transcribe`
  - **Вход:** `multipart/form-data` (`file`: `.m4a`/`.wav`)
  - **Выход:** `{text, language: "ru", duration_ms, engine}`

### 3.3. Audit & Jury Demo API (`/api/audit/...`, `/api/demo/...`)
- `GET /api/audit/logs?client_id=&session_id=&limit=100` — структурированные записи аудита (в обратном хронологическом порядке).
- `GET /api/demo/faults` / `POST /api/demo/faults` — управление симуляцией сбоев `{global_500, balance_500, documents_500, counterparties_500, sign_500}`.
- `POST /api/demo/reset` — полный сброс балансов, документов, идемпотентности и сбоев к исходному синтетическому набору из папки «Хакатон».
- `GET /api/health` — статус бэкенда, доступности Ollama (`model`, `connected`), Whisper и активных флагов Fault Injection.

---

## 4. Архитектура AI-агента, Guardrails и объяснимости

### 4.1. Инструменты агента (Read/Draft Only — без права подписи!)
В список инструментов, доступных модели `qwen3:8b` / `qwen2.5:7b-instruct`, включены **только безопасные операции чтения и подготовки черновика**:
1. `get_client_profile()` → `GET /api/v1/clients/{id}`
2. `get_account_balance(account_number)` → `GET /api/v1/accounts/{account}/balance`
3. `list_counterparties(name?, unp?)` → `GET /api/v1/clients/{id}/counterparties`
4. `search_documents(counterparty_query?, date_from?, date_to?, status_id?)` → `GET /api/v1/clients/{id}/documents` + фильтрация по EAV-атрибутам
5. `prepare_payment_draft(counterparty_name, counterparty_unp, counterparty_account, counterparty_bic, counterparty_bank, customer_account, amount, purpose)` → `POST /documents` + `PATCH /documents/{docId}`
6. `calculate_cashflow_forecast(horizon_days=30)` → агрегирует `GET /balance` по всем счетам + историю `GET /documents`, считает среднюю нагрузку/предстоящие регулярные платежи и возвращает точные цифры + допущения.

> **Жёсткий архитектурный Guardrail:** функция подписания (`sign_document`) **отсутствует** в списке инструментов LLM. Даже при prompt-injection модель физически не способна инициировать подписание — вызов `/sign` существует исключительно в обработчике `POST /api/agent/confirm-sms`, требующем валидного 6-значного OTP-кода.

### 4.2. State Machine подтверждения платежа по SMS
```mermaid
stateDiagram-v2
    [*] --> DraftCreated: POST /documents + PATCH /documents/{id} (status=17010)
    DraftCreated --> AwaitingUserDecision: Показ полных реквизитов в чате
    AwaitingUserDecision --> Cancelled: «Нет» / кнопка «Отмена» (USER_CANCELLED в аудит-лог)
    AwaitingUserDecision --> SmsRequested: Нажатие «Подтвердить по SMS» (SMS_SENT, 6-значный OTP)
    SmsRequested --> SmsRequested: Неверный код -> 422 Unprocessable Entity
    SmsRequested --> Cancelled: Нажатие «Отмена»
    SmsRequested --> AcceptedByBank: Верный OTP -> POST /sign (USER_CONFIRMED + DOCUMENT_SIGNED, status=17020 «Принят банком»)
```

### 4.3. Структура `ExecutionTrace` (100% объяснимость на вопрос «Почему ты так решил?»)
Каждый ход агента сохраняет в сессии объект `ExecutionTrace`:
- `intent`: распознанный тип сценария (`search_tx`, `repeat_payment`, `create_payment`, `forecast`, `ambiguous_request`, `invalid_params`, `api_error`, `explain`)
- `api_calls`: массив `{step, method, path, request_id, status_code, duration_ms, summary}`
- `facts`: массив подтверждённых фактов с цифрами и источником (`GET /balance → 24 950.00 BYN`)
- `assumptions`: явные допущения (`«Допущение: до конца месяца не возникнет внеплановых списаний и налоговых требований»`)
- `gaps`: пробелы данных или ошибки API (`«У клиента 2000000023 нет истории операций в АБС — регулярные расходы оценить нельзя»`)
- `decision_reason`: почему агент выдал этот вывод или почему задал уточняющий вопрос.

При вопросе пользователя *«Почему ты так решил?»* (или *«Объясни»*) оркестратор поднимает последний `ExecutionTrace` сессии и формирует строго структурированный ответ: **Шаги API → Факты → Расчёт → Допущения и ограничения**, который гарантированно не противоречит предыдущему сообщению.

---

## 5. Нормализация синтетической базы (10 клиентов из папки «Хакатон»)

Парсер `backend/seed_from_docx.py` автоматически исправляет 4 коллизии исходных `.docx`:
1. **`NULL` в верхнем регистре** у клиентов `2000000024` (`type.id: NULL`) и `2000000034` (`branch.bic: NULL`) → конвертируется в валидный JSON `null`.
2. **Расхождение IBAN в `Балансы счетов.docx`** у `2000000022` и `2000000030` → балансы привязываются по `(client_id, индекс_счёта)` к каноническим IBAN из `Клиенты список.docx`, а `COMMON_COLUMNS_CUSTOMER_ACCOUNT` в документах этих клиентов синхронизируется с тем же каноническим IBAN.
3. **Дублирующиеся `CP-007` и `CP-010`** с разными счетами в `Контрагенты список.docx` → оба счёта сохраняются без потери данных.
4. **Пропущенные в JSON справочника `CP-008` (ООО Тета) и `CP-011` (ООО Сигма)**, которые присутствуют в таблице связей и в документах `2000000030` / `2000000031` → автоматически восстанавливаются из EAV-атрибутов соответствующих платёжных поручений.
