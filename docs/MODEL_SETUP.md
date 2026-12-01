# Установка ChaCha Offline

В корневой папке рядом с запускателями должны лежать файлы весов. Приложение берётся из `app/`, а движки из `runtime/llama/` и `runtime/whisper/`. Папку можно перенести между компьютерами с одинаковой ОС и архитектурой. После установки движков и копирования весов приложению не нужны Ollama, сервер, туннель, ключ API или интернет.

## Linux · с чистой системы

Установите пакеты Debian или Ubuntu.

```bash
sudo apt update
sudo apt install -y git curl unzip build-essential cmake pkg-config libgl1-mesa-dev xorg-dev libgomp1
```

Скачайте архив `ChaCha-Linux-x64.tar.gz` из релиза с тегом `offline-…` и распакуйте в отдельную папку. Если пакет ещё не появился, установите [Go 1.25 или новее](https://go.dev/doc/install) и клонируйте ветку. `go version` должен показывать установленный Go.

```bash
git clone --branch offline-local https://github.com/werer402/ChaCha.git
cd ChaCha
```

В корне распакованного архива или репозитория один раз выполните:

```bash
./runtime/setup-linux.sh --demo-weights
```

Скрипт подготовит движки, скачает демонстрационные веса и при необходимости соберёт `app/ChaCha` из исходников. Для своей модели запустите скрипт без `--demo-weights` и скопируйте веса в корень вручную. После подготовки откройте `Start-Linux.sh`. Если файловый менеджер показывает текст скрипта, запустите `./Start-Linux.sh` из терминала.

Установка требует интернета. Запуск после установки работает локально. Если архив `llama.cpp` несовместим с вашей версией Linux, соберите тот же тег `b6500` из исходников с CMake и `-DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF`, затем поместите `llama-cli` в `runtime/llama/`.

[Настольные релизы](https://github.com/werer402/ChaCha/releases)

## Windows и macOS

Распакуйте архив релиза с тегом `offline-…`. Для сборки macOS из исходников установите Go и инструменты Xcode, затем выполните `bash desktop/packaging/build-macos.sh`. Для сборки Windows из исходников установите Go и MinGW-w64 GCC и выполните из `desktop/` `go build -ldflags "-H=windowsgui" -o ../app/ChaCha.exe .`.

| ОС | Запуск | Установка движков |
|---|---|---|
| Windows x64 | Двойной щелчок по `Start-Windows.cmd` | Распакуйте `llama-b6500-bin-win-cpu-x64.zip` и `whisper-bin-x64.zip`. Поместите `llama-cli.exe` и соседние DLL в `runtime/llama/`, `whisper-cli.exe` и соседние DLL в `runtime/whisper/`. |
| macOS | Двойной щелчок по `Start-macOS.command` | Для Apple Silicon возьмите `llama-b6500-bin-macos-arm64.zip`, для Intel — `llama-b6500-bin-macos-x64.zip`. Поместите `llama-cli` и библиотеки рядом в `runtime/llama/`. Соберите Whisper командой ниже. |

[llama.cpp b6500](https://github.com/ggml-org/llama.cpp/releases/tag/b6500) · [whisper.cpp v1.8.3](https://github.com/ggml-org/whisper.cpp/releases/tag/v1.8.3)

На macOS установите CMake и выполните из корня ChaCha:

```bash
xcode-select --install
mkdir -p runtime/whisper
scratch=$(mktemp -d)
git clone --depth 1 --branch v1.8.3 https://github.com/ggml-org/whisper.cpp.git "$scratch/whisper"
cmake -S "$scratch/whisper" -B "$scratch/whisper/build" -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF -DGGML_NATIVE=OFF
cmake --build "$scratch/whisper/build" --target whisper-cli -j 4
cp "$scratch/whisper/build/bin/whisper-cli" runtime/whisper/
rm -rf "$scratch"
```

Разрешите ChaCha доступ к микрофону в настройках ОС. Скачиваемый пакет macOS имеет подпись ad hoc для демо. При блокировке Gatekeeper соберите приложение на своём Mac из исходников.

## Какие веса нужны

| Файл в корне | Назначение | Размер |
|---|---|---:|
| [Qwen3-0.6B-Q8_0.gguf](https://huggingface.co/Qwen/Qwen3-0.6B-GGUF/resolve/main/Qwen3-0.6B-Q8_0.gguf) | Текстовые команды. Apache 2.0. | ≈ 610 МиБ |
| [ggml-small-q5_1.bin](https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin) | Многоязычное распознавание, включая русский. | ≈ 182 МиБ |

Свой экспортированный Qwen3 в формате GGUF подхватится автоматически, когда в корне один файл `*.gguf`. Если файлов несколько, приложение отдаёт приоритет `Qwen3-0.6B-Q8_0.gguf`. Для альтернативного Whisper применяется такой же порядок с `ggml-small-q5_1.bin` и шаблоном `ggml-*.bin`. Собственные веса и движки храните локально. Для установки достаточно двух файлов весов, GitHub не нужен после их загрузки.

Для сохранения работы в Git открывайте `git status` и добавляйте изменения по конкретным путям, чтобы не включить файлы весов. Можно добавить `/*.gguf` и `/*.bin` в `.git/info/exclude` своего клона.

## Параметры, если автоопределение не подошло

Откройте **Настройки** и укажите абсолютные пути. По умолчанию кнопки запуска автоматически ищут стандартные пути внутри папки приложения. Сохранённые явные пути имеют приоритет.

| Поле | Ключ JSON | Что вставить |
|---|---|---|
| Файл llama-cli | `llama_binary` | Полный путь к `llama-cli` или `llama-cli.exe`. |
| Веса Qwen | `llama_model` | Полный путь к `.gguf`. |
| Тайм-аут Qwen | `llama_timeout_seconds` | 90 секунд, максимум 300. |
| Файл whisper-cli | `whisper_binary` | Полный путь к `whisper-cli` или `whisper-cli.exe`. |
| Веса Whisper | `whisper_model` | Полный путь к `.bin`. |
| Тайм-аут Whisper | `whisper_timeout_seconds` | 120 секунд, максимум 300. |
| Требовать ответ Qwen | `strict_model` | Включите при проверке. При отключении ошибки модели могут приводить к встроенному разбору. |

Настройки хранятся в `chacha.offline.json` в каталоге конфигурации ChaCha. Для ручной настройки используйте `chacha.settings.example.json` из `desktop/` в исходниках или `docs/` в архиве. Приложение также принимает `-config` с путём к своему JSON. На Windows в JSON можно использовать прямые слэши, например `C:/ChaCha/ggml-small-q5_1.bin`.

## Проверка без интернета

1. Выключите сеть, заново откройте ChaCha и отправьте «Покажи баланс». В чате должна появиться отметка «Локальная модель».
2. Нажмите микрофон, скажите «Покажи баланс» и остановите запись. Проверьте текст Whisper в поле ввода и отправьте его.
3. Отправьте «Переведи 150 BYN на бизнес-карту 4242». До подтверждения на счёте `2650,00 BYN`. Откройте черновик, запросите тестовый SMS-код и подтвердите. Должно остаться `2500,00 BYN`.

У симулятора синтетические данные. Текст и голос могут создать черновик, отдельная форма подтверждает операцию. Для интернета и BiTax требуется подключение, офлайн доступны документы и справочник симулятора.
