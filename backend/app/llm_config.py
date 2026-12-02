"""OpenAI-compatible LLM configuration (.env loader + live runtime updates + health check)."""
from __future__ import annotations

import ipaddress
import os
import pathlib
import re
import threading
from urllib.parse import urlsplit
from dotenv import dotenv_values
from tempfile import NamedTemporaryFile
from typing import Any

import httpx

ENV_FILE_PATH = pathlib.Path(__file__).resolve().parent.parent / ".env"
PLACEHOLDER_KEYS = {"", "paste_your_api_key_here", "ключ", "your_api_key", "none", "null"}


def is_private_or_loopback_host(hostname: str | None) -> bool:
    """Return True for loopback, RFC1918/private LAN IPs, and mDNS .local hosts (no external internet)."""
    if not hostname:
        return False
    host = hostname.strip().lower().rstrip(".")
    if host in {"localhost", "127.0.0.1", "::1"} or host.endswith(".local"):
        return True
    try:
        ip = ipaddress.ip_address(host)
        return bool(ip.is_loopback or ip.is_private)
    except ValueError:
        return False


def _parse_dotenv(path: pathlib.Path) -> dict[str, str]:
    return {key: value for key, value in dotenv_values(path).items() if value is not None}


class LlmConfigStore:
    def __init__(self, env_path: pathlib.Path = ENV_FILE_PATH) -> None:
        self.env_path = env_path
        self._lock = threading.RLock()
        dotenv_vals = _parse_dotenv(self.env_path)

        def setting(keys: tuple[str, ...], default: str) -> str:
            return next((os.environ[key] for key in keys if key in os.environ),
                        next((dotenv_vals[key] for key in keys if key in dotenv_vals), default))
        self.api_key = setting(("CHACHA_MODEL_API_KEY", "CHACHA_QWEN_API_KEY", "CHACHA_LLM_API_KEY"), "")
        self.base_url = setting(("CHACHA_MODEL_BASE_URL", "CHACHA_QWEN_BASE_URL", "CHACHA_LLM_BASE_URL"),
                                "http://127.0.0.1:8081/v1").rstrip("/")
        self.model = setting(("CHACHA_MODEL_NAME", "CHACHA_QWEN_MODEL", "CHACHA_LLM_MODEL"), "qwen3")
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
    def is_local(self) -> bool:
        address = urlsplit(self.base_url)
        return (
            address.scheme in {"http", "https"}
            and is_private_or_loopback_host(address.hostname)
            and not address.username
            and not address.password
        )

    @property
    def prefers_react_loop(self) -> bool:
        """Use full ReAct loop for frontier models or larger local Qwen models (>=7B), or when explicitly enabled."""
        mode = os.getenv("CHACHA_LLM_REACT", "auto").strip().lower()
        if mode in {"1", "true", "on", "yes"}:
            return True
        if mode in {"0", "false", "off", "no"}:
            return False
        if not self.is_local:
            return self.has_valid_key
        m = self.model.lower()
        size_match = re.search(r"(?:^|[:\-_/])(\d+(?:\.\d+)?)b\b", m)
        if size_match:
            try:
                return float(size_match.group(1)) >= 7.0
            except ValueError:
                return False
        return False

    @property
    def configured(self) -> bool:
        return self.is_local or self.has_valid_key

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
            "configured": self.configured,
            "maskedKey": "не требуется" if self.is_local and not self.has_valid_key else self.masked_key,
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
            if api_key is not None:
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
        # Replace model fields atomically while retaining SMS, Whisper and demo settings.
        values = {
            "CHACHA_MODEL_API_KEY": self.api_key,
            "CHACHA_MODEL_BASE_URL": self.base_url,
            "CHACHA_MODEL_NAME": self.model,
            "CHACHA_LLM_TEMPERATURE": str(self.temperature),
        }
        old = self.env_path.read_text(encoding="utf-8").splitlines() if self.env_path.exists() else []
        model_keys = set(values) | {"CHACHA_QWEN_BASE_URL", "CHACHA_QWEN_MODEL", "CHACHA_QWEN_API_KEY",
                                   "CHACHA_LLM_BASE_URL", "CHACHA_LLM_MODEL", "CHACHA_LLM_API_KEY"}
        lines = [line for line in old if line.partition("=")[0].strip() not in model_keys]
        lines.extend(f"{key}={value!r}" for key, value in values.items())
        self.env_path.parent.mkdir(parents=True, exist_ok=True)
        with NamedTemporaryFile("w", dir=self.env_path.parent, delete=False, encoding="utf-8") as file:
            file.write("\n".join(lines) + "\n")
            temporary = pathlib.Path(file.name)
        try:
            temporary.replace(self.env_path)
        finally:
            temporary.unlink(missing_ok=True)

    async def chat_completion(
        self,
        messages: list[dict[str, str]],
        *,
        temperature: float | None = None,
        timeout: float = 35.0,
    ) -> str:
        if not self.configured:
            raise RuntimeError("API-ключ не задан (укажите CHACHA_LLM_API_KEY в backend/.env или в Пульте жюри)")

        temp = self.temperature if temperature is None else temperature

        # 1. Prefer official openai AsyncOpenAI client (exact match with user's snippet)
        try:
            from openai import AsyncOpenAI  # type: ignore

            client = AsyncOpenAI(
                api_key=self.api_key if self.has_valid_key else "local-qwen",
                base_url=self.base_url,
                timeout=timeout,
                http_client=httpx.AsyncClient(trust_env=False),
            )
            async with client:
                response = await client.chat.completions.create(
                    model=self.model,
                    messages=messages,  # type: ignore[arg-type]
                    temperature=temp,
                    max_tokens=900,
                )
            content = response.choices[0].message.content or ""
            return content.strip()
        except ImportError:
            pass

        # 2. Direct httpx fallback if openai SDK is not installed in venv
        async with httpx.AsyncClient(timeout=timeout, trust_env=False) as http:
            resp = await http.post(
                f"{self.base_url}/chat/completions",
                headers={
                    "Authorization": f"Bearer {self.api_key if self.has_valid_key else 'local-qwen'}",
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
