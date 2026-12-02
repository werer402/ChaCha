#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
weights=${1:-${CHACHA_MODEL_FILE:-"$root/Qwen3-0.6B-Q8_0.gguf"}}
engine=${CHACHA_LLAMA_SERVER:-"$root/runtime/llama/llama-server"}
python=${CHACHA_PYTHON:-"$root/backend/.venv/bin/python"}
if [[ ! -x "$engine" || ! -f "$weights" || ! -x "$python" ]]; then
    printf '%s\n' "Проверьте llama-server, файл GGUF и backend/.venv." "Инструкция: docs/LOCAL_QWEN.md" >&2
    exit 1
fi
"$python" - <<'PY'
import socket
for port in (8081, 8000):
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
"$engine" -m "$weights" --host 127.0.0.1 --port 8081 --alias qwen3 --jinja \
    --chat-template-kwargs '{"enable_thinking":false}' --reasoning-budget 0 \
    -c 8192 -t "${CHACHA_MODEL_THREADS:-4}" &
model_pid=$!
"$python" - <<'PY'
import time
import urllib.error
import urllib.request
request = urllib.request.build_opener(urllib.request.ProxyHandler({}))
for _ in range(120):
    try:
        with request.open("http://127.0.0.1:8081/health", timeout=1) as response:
            if response.status == 200:
                break
    except (OSError, urllib.error.URLError):
        time.sleep(1)
else:
    raise SystemExit("Qwen не загрузился за 120 секунд. Проверьте вывод llama-server.")
PY
# Override any prior provider configuration for this local run.
export CHACHA_MODEL_BASE_URL=http://127.0.0.1:8081/v1
export CHACHA_MODEL_NAME=qwen3
export CHACHA_MODEL_API_KEY=""
export CHACHA_LLM_TEMPERATURE=0
cd "$root/backend"
"$python" run_server.py --host "${CHACHA_BACKEND_HOST:-0.0.0.0}" --port 8000 &
backend_pid=$!
wait "$backend_pid"
