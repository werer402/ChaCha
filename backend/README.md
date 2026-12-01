# ChaCha Backend (FastAPI + Claude Sonnet 4.6 / Ollama + Whisper + Mock СДБО API)

## 1. Куда вставить API-ключ (`https://xerosharc.site/v1`)

Открой файл **`backend/.env`** (или на новом ноутбуке скопируй `cp .env.example .env`) и вставь свой ключ в первую строку:

```env
CHACHA_LLM_API_KEY=твой_реальный_ключ_здесь
CHACHA_LLM_BASE_URL=https://xerosharc.site/v1
CHACHA_LLM_MODEL=claude-sonnet-4-6
CHACHA_LLM_TEMPERATURE=0.2
```

> `backend/.env` уже добавлен в `.gitignore`, поэтому секретный ключ **не попадёт** в публичный репозиторий на GitHub!
>
> **Альтернатива прямо на iPhone (даже без ноутбука):** в приложении нажми кнопку с ползунками `🛠` справа сверху → вставь ключ в раздел **«API нейросети (OpenAI / Claude)»** → нажми **«Сохранить ключ и проверить модель»**.

---

## 2. Запуск сервера FastAPI + Whisper

```bash
cd backend
python -m venv .venv
# Windows: .venv\Scripts\activate
# Linux/macOS: source .venv/bin/activate
pip install -r requirements.txt

python run_server.py --host 0.0.0.0 --port 8000
```

Сервер выведет свой локальный IP вида `http://192.168.x.x:8000` — при необходимости впиши его в iOS-приложении (`Пульт жюри → Сервер ноутбука`).

### 3. Запуск автотестов всех сценариев ТЗ
```bash
cd backend
python -m unittest discover -s tests -v
```
