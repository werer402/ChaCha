#!/usr/bin/env bash
# Запуск выделенного сервера Qwen (например, Qwen3-8B / Qwen3-14B / Qwen3-32B)
# на другом (более мощном) компьютере в локальной сети.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)

default_weights=""
for pattern in \
    "$root"/Qwen3-32B*.gguf \
    "$root"/Qwen3-14B*.gguf \
    "$root"/Qwen3-8B*.gguf \
    "$root"/Qwen3-4B*.gguf \
    "$root"/Qwen3-1.7B*.gguf; do
    if [[ -f "$pattern" ]]; then
        default_weights="$pattern"
        break
    fi
done

weights=${1:-${CHACHA_MODEL_FILE:-"$default_weights"}}
engine=${CHACHA_LLAMA_SERVER:-"$root/runtime/llama/llama-server"}
host="${CHACHA_MODEL_HOST:-0.0.0.0}"
port="${CHACHA_MODEL_PORT:-8081}"

if [[ -z "$weights" || ! -f "$weights" ]]; then
    echo "Не найден файл весов GGUF. Скачайте, например, Qwen3-8B-Q4_K_M.gguf или Qwen3-14B-Q4_K_M.gguf:" >&2
    echo "  curl -fL -o Qwen3-8B-Q4_K_M.gguf https://huggingface.co/unsloth/Qwen3-8B-GGUF/resolve/main/Qwen3-8B-Q4_K_M.gguf" >&2
    echo "Затем запустите: ./scripts/start-qwen-host.sh ./Qwen3-8B-Q4_K_M.gguf" >&2
    exit 1
fi
if [[ ! -x "$engine" ]]; then
    echo "Не найден llama-server по пути $engine. Инструкция: docs/LOCAL_QWEN.md" >&2
    exit 1
fi

weights_base=$(basename "$weights" | tr '[:upper:]' '[:lower:]')
inferred_alias="qwen3-8b"
if [[ "$weights_base" =~ qwen3[^0-9]*([0-9]+(\.[0-9]+)?b) ]]; then
    inferred_alias="qwen3-${BASH_REMATCH[1]}"
fi
model_alias="${CHACHA_MODEL_NAME:-$inferred_alias}"

lan_ip=$(python3 - <<'PY' 2>/dev/null || echo "<IP_ЭТОГО_ПК>"
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
try:
    s.connect(("8.8.8.8", 80))
    print(s.getsockname()[0])
finally:
    s.close()
PY
)

echo "============================================================"
echo " Запускаю Qwen Host для ChaCha в локальной сети"
echo " Веса:    $weights"
echo " Модель:  $model_alias"
echo " URL:     http://${lan_ip}:${port}/v1"
echo ""
echo " Подключение с ноутбука с бэкендом:"
echo "   CHACHA_REMOTE_QWEN_URL=http://${lan_ip}:${port}/v1 CHACHA_MODEL_NAME=${model_alias} ./scripts/start-local-qwen.sh"
echo " Или укажите URL и модель прямо в «Пульте жюри» на iPhone (ключ пустой)."
echo "============================================================"

exec "$engine" -m "$weights" --host "$host" --port "$port" --alias "$model_alias" --jinja \
    --chat-template-kwargs '{"enable_thinking":false}' --reasoning-budget 0 \
    -c "${CHACHA_MODEL_CTX:-16384}" -ngl "${CHACHA_MODEL_GPU_LAYERS:-99}" -t "${CHACHA_MODEL_THREADS:-8}"
