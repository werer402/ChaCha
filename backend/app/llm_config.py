"""OpenAI-compatible LLM configuration (.env loader + live runtime updates + health check)."""
from __future__ import annotations

import os
import pathlib
import threading
from typing import Any

import httpx

ENV_FILE_PATH = pathlib.Path(__file__).resolve().parent.parent / ".env"
PLACEHOLDER_KEYS = {"", "paste_your_api_key_here", "ключ", "your_api_key", "none", "null"}


def _parse_dotenv(path: pathlib.Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.exists():
        return values
    for raw_line in path.read_text(encoding="utf-8").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip().strip('"').strip("'")
        values[k] = v
    return values


class LlmConfigStore:
    def __init__(self, env_path: pathlib.Path = ENV_FILE_PATH) -> None:
        self.env_path = env_path
        self._lock = threading.RLock()
        dotenv_vals = _parse_dotenv(self.env_path)

        self.api_key: str = os.getenv("CHACHA_LLM_API_KEY") or dotenv_vals.get("CHACHA_LLM_API_KEY", "")
        self.base_url: str = (
            os.getenv("CHACHA_LLM_BASE_URL")
            or dotenv_vals.get("CHACHA_LLM_BASE_URL")
            or "https://xerosharc.site/v1"
        ).rstrip("/")
        self.model: str = (
            os.getenv("CHACHA_LLM_MODEL")
            or dotenv_vals.get("CHACHA_LLM_MODEL")
            or "claude-sonnet-4-6"
        )
        try:
            self.temperature: float = float(
                os.getenv("CHACHA_LLM_TEMPERATURE")
                or dotenv_vals.get("CHACHA_LLM_TEMPERATURE")
                or "0.2"
            )
        except ValueError:
            self.temperature = 0.2

    @property
    def has_valid_key(self) -> bool:
        cleaned = self.api_key.strip()
        return bool(cleaned) and cleaned.lower() not in PLACEHOLDER_KEYS

    @property
    def masked_key(self) -> str:
        if not self.has_valid_key:
            return "не задан"
        k = self.api_key.strip()
        if len(k) <= 8:
            return "***" + k[-2:]
        return f"{k[:5]}…{k[-4:]}"

    def public_summary(self) -> dict[str, Any]:
        return {
            "configured": self.has_valid_key,
            "maskedKey": self.masked_key,
            "baseUrl": self.base_url,
            "model": self.model,
            "temperature": self.temperature,
            "envPath": str(self.env_path),
        }

    def update(
        self,
        *,
        api_key: str | None = None,
        base_url: str | None = None,
        model: str | None = None,
        temperature: float | None = None,
        persist_to_env: bool = True,
    ) -> dict[str, Any]:
        with self._lock:
            if api_key is not None and api_key.strip():
                self.api_key = api_key.strip()
            if base_url is not None and base_url.strip():
                self.base_url = base_url.strip().rstrip("/")
            if model is not None and model.strip():
                self.model = model.strip()
            if temperature is not None:
                self.temperature = max(0.0, min(1.5, float(temperature)))

            if persist_to_env:
                self._write_env_file()
            return self.public_summary()

    def _write_env_file(self) -> None:
        content = (
            "# Конфигурация OpenAI-совместимого API для ИИ-агента ChaCha (.env в .gitignore)\n"
            f"CHACHA_LLM_API_KEY={self.api_key}\n"
            f"CHACHA_LLM_BASE_URL={self.base_url}\n"
            f"CHACHA_LLM_MODEL={self.model}\n"
            f"CHACHA_LLM_TEMPERATURE={self.temperature}\n"
        )
        self.env_path.write_text(content, encoding="utf-8")

    async def chat_completion(
        self,
        messages: list[dict[str, str]],
        *,
        temperature: float | None = None,
        timeout: float = 35.0,
    ) -> str:
        if not self.has_valid_key:
            raise RuntimeError("API-ключ не задан (укажите CHACHA_LLM_API_KEY в backend/.env или в Пульте жюри)")

        temp = self.temperature if temperature is None else temperature

        # 1. Prefer official openai AsyncOpenAI client (exact match with user's snippet)
        try:
            from openai import AsyncOpenAI  # type: ignore

            client = AsyncOpenAI(
                api_key=self.api_key,
                base_url=self.base_url,
                timeout=timeout,
            )
            response = await client.chat.completions.create(
                model=self.model,
                messages=messages,  # type: ignore[arg-type]
                temperature=temp,
            )
            content = response.choices[0].message.content or ""
            return content.strip()
        except ImportError:
            pass

        # 2. Direct httpx fallback if openai SDK is not installed in venv
        async with httpx.AsyncClient(timeout=timeout) as http:
            resp = await http.post(
                f"{self.base_url}/chat/completions",
                headers={
                    "Authorization": f"Bearer {self.api_key}",
                    "Content-Type": "application/json",
                },
                json={
                    "model": self.model,
                    "messages": messages,
                    "temperature": temp,
                },
            )
            if resp.status_code != 200:
                raise RuntimeError(f"LLM HTTP {resp.status_code}: {resp.text[:240]}")
            data = resp.json()
            return (data["choices"][0]["message"]["content"] or "").strip()

    async def test_connection(self) -> dict[str, Any]:
        reply = await self.chat_completion(
            [
                {"role": "system", "content": "Отвечай кратко на русском языке."},
                {"role": "user", "content": "Напиши одно слово: ГОТОВО"},
            ],
            temperature=0.1,
            timeout=15.0,
        )
        return {
            "ok": True,
            "model": self.model,
            "baseUrl": self.base_url,
            "sampleReply": reply[:120],
        }
