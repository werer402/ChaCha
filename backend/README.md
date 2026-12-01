# Сервер сценариев ChaCha

Запрос проходит через FastAPI. Qwen выбирает действие из поддерживаемых инструментов. Порядок банковских операций задаёт сервер. Он отправляет интерфейсу каждое действие, которое начинает выполнять, и возвращает заполненные черновики по завершении. Для отделения ответов от хода работы используется поток NDJSON по /api/agent/chat/stream.

## Запуск на Linux

Нужны Python 3.11+ с venv и установленная сборка ChaCha из ветки offline-local. В этой ветке backend можно держать в соседней папке. Открой три терминала.

### 1. Модель

Возьми llama-server из той же папки runtime/llama, где лежит llama-cli. Используй уже загруженный GGUF Qwen в корне ChaCha. Если это готовая установка на другом пути, подставь каталог.

    cd /home/yaroslav/Chacaton/ChaCha
    chmod +x ./runtime/llama/llama-server
    ./runtime/llama/llama-server -m ./Qwen3-0.6B-Q8_0.gguf \
      --host 127.0.0.1 --port 8081 --alias qwen3 --jinja \
      --chat-template-kwargs '{"enable_thinking":false}' --reasoning-budget 0 -c 4096

[Движок и поддержка вызова инструментов](https://github.com/ggml-org/llama.cpp/blob/master/docs/features/function-calling.md)

Вместо локального llama-server можно задать свой OpenAI-совместимый сервер Qwen с поддержкой инструментов. Укажи CHACHA_QWEN_BASE_URL, CHACHA_QWEN_MODEL и, если нужен, CHACHA_QWEN_API_KEY в backend/.env. Подключение Ollama из предыдущего демо также доступно, когда CHACHA_QWEN_BASE_URL оставлен пустым.

### 2. Сервер ChaCha

    cd /home/yaroslav/Chacaton
    git clone --branch ios-agent-workflows https://github.com/werer402/ChaCha.git ChaChaAgent
    cd ChaChaAgent/backend
    python3 -m venv .venv
    .venv/bin/python -m pip install -r requirements.txt
    cp -n .env.example .env
    .venv/bin/python run_server.py

По умолчанию конфигурация примера использует Qwen по адресу 127.0.0.1:8081 и тестовое SMS. На первом запуске рабочие данные синтетические и лежат в памяти; перезапуск сбрасывает сохранённые в этой сессии черновики и балансы. Файл .env хранится только на машине с сервером.

### 3. Приложение

    cd /home/yaroslav/Chacaton/ChaCha
    git pull --ff-only origin offline-local
    (cd desktop && go build -o ../app/ChaCha .)
    ./Start-Linux.sh -backend http://127.0.0.1:8000

Если открыли новый терминал и Go установлен в личную папку, сначала добавь его в PATH, как при установке.

На iPhone открой проект iOS/ChaCha.xcodeproj из ветки ios-agent-workflows в Xcode. Для проверки на одной доверенной Wi-Fi сети явно запусти backend с --host 0.0.0.0 и укажи LAN-адрес ноутбука в «Пульт жюри → Сервер ноутбука». Для серверного запуска укажи тот же адрес сервиса через HTTPS внутри закрытой сети. Если используется reverse proxy, отключи буферизацию ответа для /api/agent/chat/stream. Демобэкенд содержит открытые служебные ручки и использует имитацию банка. Запускай его с одним процессом внутри приватной сети или за VPN.

## Что показать

| Фраза | Что увидишь |
|---|---|
| Переведи 150 BYN Николаю Петровичу | Проверка профиля, реквизитов и остатка, затем отдельное окно с заполненным платёжным поручением. |
| Заполни дефолтные данные в шаблонных документах | Режим документов, отдельный шаг для каждого шаблона, заполненные формы «Обновление реквизитов» и «Подключение уведомлений». |
| Посчитай какие налоги мне нужно заплатить | Запрос исходных данных для налогового расчёта без подмены прогнозом движения денег. |

Для платежа нажми «Подтвердить по SMS» и введи код в платежном окне. Реквизиты Николая Петровича вымышленные и добавлены в справочник первого демо-клиента. Подтверждение меняет остаток в тестовом банке. Для шаблонов доступны только заполнение и просмотр.

## Настоящее SMS для демо

В стандартном режиме backend показывает тестовый код. Для доставки на телефон заполни backend/.env.

    CHACHA_SMS_MODE=twilio
    CHACHA_SMS_CLIENT_ID=2000000020
    CHACHA_SMS_RECIPIENT=+XXXXXXXXXXX
    TWILIO_ACCOUNT_SID=AC...
    TWILIO_API_KEY_SID=SK...
    TWILIO_API_KEY_SECRET=...
    TWILIO_FROM_NUMBER=+XXXXXXXXXXX

Перезапусти backend. Отправитель и получатель задаются в формате E.164. Номер получателя фиксируется на сервере и не берётся из сообщения модели или тестовой базы. Тестовый аккаунт Twilio может требовать предварительной проверки номера и поддерживаемого SMS-маршрута. Код в режиме Twilio не возвращается клиенту. Статус принятия запроса шлюзом и доставка на телефон — разные события. [Настройка Twilio Messaging](https://www.twilio.com/docs/messaging/tutorials/how-to-send-sms-messages)

## Проверки

    cd backend
    python -m unittest discover -s tests -v
