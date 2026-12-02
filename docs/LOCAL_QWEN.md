# Qwen на ноутбуке, ChaCha на iPhone

Объединённое приложение находится в iOS/ChaCha.xcodeproj и рассчитано на iPhone с iOS 17+. Для сборки нужен Mac с Xcode 16+. Сервис FastAPI и Qwen можно запустить на Linux или macOS. Отдельная macOS-версия в Sources/ собирается для macOS 14+.

## Первая подготовка ноутбука

На Ubuntu или Debian установите зависимости.

    sudo apt update
    sudo apt install -y python3-venv curl unzip

Из корня этого репозитория подготовьте Python.

    python3 -m venv backend/.venv
    backend/.venv/bin/python -m pip install -r backend/requirements.txt

При уже настроенной виртуальной среде повторная установка не требуется. Возьмите llama-server из установленной ранее папки runtime/llama или скачайте [llama.cpp b6500](https://github.com/ggml-org/llama.cpp/releases/tag/b6500). Для Linux x64:

    mkdir -p runtime/llama
    curl -fL -o /tmp/chacha-llama.zip https://github.com/ggml-org/llama.cpp/releases/download/b6500/llama-b6500-bin-ubuntu-x64.zip
    unzip -q /tmp/chacha-llama.zip -d /tmp/chacha-llama
    cp -a /tmp/chacha-llama/build/bin/. runtime/llama/
    chmod +x runtime/llama/llama-server

Для Apple Silicon возьмите macos-arm64, для Intel Mac — macos-x64. Сохраните llama-server и библиотеки рядом в runtime/llama.

Для первого запуска используются стандартные веса Qwen3-0.6B Q8_0, около 610 МиБ. На более мощном ноутбуке можно указать GGUF Qwen3 большей размерности. Качество выбора инструментов зависит от весов.

    curl -fL -o Qwen3-0.6B-Q8_0.gguf https://huggingface.co/Qwen/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q8_0.gguf

## Запуск одной командой

    ./scripts/start-local-qwen.sh

Существующие веса и движок можно использовать без копирования.

    CHACHA_LLAMA_SERVER=/home/yaroslav/Chacaton/ChaCha/runtime/llama/llama-server \
      ./scripts/start-local-qwen.sh /home/yaroslav/Chacaton/ChaCha/Qwen3-0.6B-Q8_0.gguf

Скрипт запускает Qwen на 127.0.0.1:8081 и FastAPI на порту 8000. Он ждёт готовности модели и завершает оба процесса по Ctrl+C. Сохранённые настройки внешнего провайдера переопределяются для этого запуска. Ключ для Qwen не требуется.

    curl http://127.0.0.1:8000/api/health

В поле llm должна быть модель qwen3 с адресом http://127.0.0.1:8081/v1. Поле ollama.ready сохраняется для совместимости клиента и показывает готовность выбранной локальной модели.

## Подключение iPhone

Телефон и ноутбук подключите к одной Wi-Fi сети. На iPhone откройте «Пульт жюри и Настройки». В поле сервера ноутбука вставьте адрес, который напечатал backend, например http://192.168.0.182:8000. Разрешите приложению доступ к локальной сети при запросе iOS. На ноутбуке разрешите входящий TCP-порт 8000 для домашней сети.

Нажмите «Подключить FastAPI сервер ноутбука», затем «Сохранить и проверить Qwen». Адрес модели 127.0.0.1:8081/v1 в верхнем разделе относится к ноутбуку. Проверка выполняется сервером ноутбука. Поле ключа оставьте пустым.

Для iPhone Simulator на том же Mac укажите http://127.0.0.1:8000. Для физического iPhone нужен LAN-адрес ноутбука.

Проверьте «Найди последний платёж ООО Альфа», «Повтори последний платёж ООО Альфа», «Хватит ли денег до конца месяца?». Ход работы показывается в существующих карточках плана. При сбое модели включается резервный разбор. Финансовые действия требуют отдельного SMS-подтверждения.

Зависимости и веса скачиваются один раз. После подготовки модель и банк работают в локальном контуре. Голосовой ввод работает встроено на iPhone через Apple Speech (`ru-RU`), сервер Whisper не требуется.

## Более умный Qwen (8B / 14B / 32B) на другом компьютере в локальной сети

Бэкенд ChaCha доверяет приватным LAN-адресам (`192.168.x.x`, `10.x.x.x`, `172.16-31.x.x`, `*.local`) без API-ключа — данные не покидают локальную сеть. Для моделей от `7B` (`qwen3-8b`, `qwen3-14b`, `qwen3-32b`) автоматически включается полноценный ReAct-режим с защитой от галлюцинаций.

### Вариант 1: через `llama-server` на мощном ПК
1. Клонируйте репозиторий с GitHub и скачайте веса (например, `Qwen3-8B-Q4_K_M.gguf` или `Qwen3-14B-Q4_K_M.gguf`):
   ```bash
   curl -fL -o Qwen3-8B-Q4_K_M.gguf https://huggingface.co/unsloth/Qwen3-8B-GGUF/resolve/main/Qwen3-8B-Q4_K_M.gguf
   ```
2. Запустите Qwen на другом ПК (слушает `0.0.0.0:8081` и печатает LAN-адрес):
   ```bash
   ./scripts/start-qwen-host.sh ./Qwen3-8B-Q4_K_M.gguf
   ```
3. Подключите ChaCha к этому ПК любым способом:
   - На ноутбуке с бэкендом:
     ```bash
     CHACHA_REMOTE_QWEN_URL=http://<IP_ПК>:8081/v1 CHACHA_MODEL_NAME=qwen3-8b ./scripts/start-local-qwen.sh
     ```
   - Либо прямо в приложении на iPhone в «Пульте жюри и Настройки» укажите `http://<IP_ПК>:8081/v1` и модель `qwen3-8b` (ключ оставьте пустым) → «Сохранить и проверить Qwen».

### Вариант 2: через Ollama на мощном ПК
```bash
OLLAMA_HOST=0.0.0.0 ollama serve
ollama pull qwen3:8b   # или qwen3:14b
```
И укажите в «Пульте жюри» (или `CHACHA_REMOTE_QWEN_URL`) адрес `http://<IP_ПК>:11434/v1` и модель `qwen3:8b`.
