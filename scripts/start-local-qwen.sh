#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)

if [[ -n "${CHACHA_PYTHON:-}" ]]; then
    python="$CHACHA_PYTHON"
elif [[ -x "$root/backend/.venv/bin/python" ]]; then
    python="$root/backend/.venv/bin/python"
else
    python=$(command -v python3)
fi

# Mode A: Qwen runs on another PC in LAN (e.g. CHACHA_REMOTE_QWEN_URL=http://192.168.1.50:8081/v1)
if [[ -n "${CHACHA_REMOTE_QWEN_URL:-}" ]]; then
    remote_url="${CHACHA_REMOTE_QWEN_URL%/}"
    export CHACHA_MODEL_BASE_URL="$remote_url"
    export CHACHA_MODEL_NAME="${CHACHA_MODEL_NAME:-qwen3-8b}"
    export CHACHA_MODEL_API_KEY="${CHACHA_MODEL_API_KEY:-}"
    export CHACHA_LLM_TEMPERATURE="${CHACHA_LLM_TEMPERATURE:-0.2}"
    echo "Подключаю ChaCha Backend к Qwen на другом ПК: $CHACHA_MODEL_BASE_URL (модель: $CHACHA_MODEL_NAME)"
    cd "$root/backend"
    exec "$python" run_server.py --host "${CHACHA_BACKEND_HOST:-0.0.0.0}" --port 8000
fi

# Mode B: Pick the smartest available local GGUF model automatically
default_weights=""
for pattern in \
    "$root"/Qwen3-32B*.gguf \
    "$root"/Qwen3-14B*.gguf \
    "$root"/Qwen3-8B*.gguf \
    "$root"/Qwen3-4B*.gguf \
    "$root"/Qwen3-1.7B*.gguf \
    "$root"/Qwen3-0.6B*.gguf; do
    if [[ -f "$pattern" ]]; then
        default_weights="$pattern"
        break
    fi
done
default_weights="${default_weights:-$root/Qwen3-1.7B-Q4_K_M.gguf}"

weights=${1:-${CHACHA_MODEL_FILE:-"$default_weights"}}
engine=${CHACHA_LLAMA_SERVER:-"$root/runtime/llama/llama-server"}
model_host="${CHACHA_MODEL_HOST:-127.0.0.1}"
model_port="${CHACHA_MODEL_PORT:-8081}"

# Infer model alias so backend enables full ReAct automatically for >=7B models
weights_base=$(basename "$weights" | tr '[:upper:]' '[:lower:]')
inferred_alias="qwen3"
if [[ "$weights_base" =~ qwen3[^0-9]*([0-9]+(\.[0-9]+)?b) ]]; then
    inferred_alias="qwen3-${BASH_REMATCH[1]}"
fi
model_alias="${CHACHA_MODEL_NAME:-$inferred_alias}"

if [[ ! -x "$engine" || ! -f "$weights" || ! -x "$python" ]]; then
    printf '%s\n' "Проверьте llama-server, файл GGUF ($weights) и python3." "Инструкция: docs/LOCAL_QWEN.md" >&2
    exit 1
fi
"$python" - "$model_port" <<'PY'
import socket, sys
for port in (int(sys.argv[1]), 8000):
    with socket.socket() as test:
        try:
            test.bind(("127.0.0.1", port))
        except OSError:
            raise SystemExit(f"Порт {port} занят. Завершите предыдущую копию ChaCha/Qwen.")
PY
model_pid=""
backend_pid=""
cleanup() {
    [[ -z "$backend_pid" ]] || kill "$backend_pid" 2>/dev/null || true
    [[ -z "$model_pid" ]] || kill "$model_pid" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
"$engine" -m "$weights" --host "$model_host" --port "$model_port" --alias "$model_alias" --jinja \
    --chat-template-kwargs '{"enable_thinking":false}' --reasoning-budget 0 \
    -c "${CHACHA_MODEL_CTX:-8192}" -t "${CHACHA_MODEL_THREADS:-4}" &
model_pid=$!
"$python" - "$model_port" <<'PY'
import sys, time, urllib.error, urllib.request
port = int(sys.argv[1])
request = urllib.request.build_opener(urllib.request.ProxyHandler({}))
for _ in range(120):
    try:
        with request.open(f"http://127.0.0.1:{port}/health", timeout=1) as response:
            if response.status == 200:
                break
    except (OSError, urllib.error.URLError):
        time.sleep(1)
else:
    raise SystemExit("Qwen не загрузился за 120 секунд. Проверьте вывод llama-server.")
PY
# Override any prior provider configuration for this local run.
export CHACHA_MODEL_BASE_URL="http://127.0.0.1:${model_port}/v1"
export CHACHA_MODEL_NAME="$model_alias"
export CHACHA_MODEL_API_KEY=""
export CHACHA_LLM_TEMPERATURE="${CHACHA_LLM_TEMPERATURE:-0.2}"
cd "$root/backend"
"$python" run_server.py --host "${CHACHA_BACKEND_HOST:-0.0.0.0}" --port 8000 &
backend_pid=$!
wait "$backend_pid"
