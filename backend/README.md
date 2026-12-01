# ChaCha Backend (FastAPI + Qwen/Ollama + Whisper + Mock СДБО API)

## Запуск на ноутбуке с RTX 5060 (8 ГБ VRAM) + Ryzen 7 260

### 1. Локальная модель Ollama (защищённый контур без облака)
```bash
# Windows PowerShell: $env:OLLAMA_NO_CLOUD="1"; ollama serve
# Linux / macOS:
OLLAMA_NO_CLOUD=1 ollama serve

# В соседнем окне скачайте модель (~5 ГБ, полностью помещается в 8 ГБ VRAM):
ollama pull qwen3:8b
```

### 2. Сервер FastAPI + Whisper
```bash
cd backend
python -m venv .venv
# Windows: .venv\Scripts\activate
# Linux/macOS: source .venv/bin/activate
pip install -r requirements.txt

# Whisper по умолчанию использует модель small (int8 на CPU Ryzen 7 260),
# чтобы оставить всю VRAM видеокарты под Qwen3:8b.
python run_server.py --host 0.0.0.0 --port 8000
```

Сервер выведет свой локальный IP вида `http://192.168.x.x:8000` — впишите его в iOS-приложении (`Инфо → Пульт жюри → Адрес сервера`).

### 3. Запуск автотестов всех сценариев ТЗ
```bash
cd backend
python -m unittest discover -s tests -v
```
