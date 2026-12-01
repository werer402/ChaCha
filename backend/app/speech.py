"""Whisper speech-to-text service (faster-whisper in-process or voice_server.py bridge)."""
from __future__ import annotations

import io
import os
import threading
import time
from typing import Any

import httpx


class SpeechTranscriber:
    def __init__(self) -> None:
        self.model_name = os.getenv("CHACHA_WHISPER_MODEL", "small")
        self.device = os.getenv("CHACHA_WHISPER_DEVICE", "cpu")
        self.compute_type = os.getenv("CHACHA_WHISPER_COMPUTE", "int8")
        self.cache_dir = os.getenv("CHACHA_WHISPER_CACHE", None)
        self.bridge_url = os.getenv("CHACHA_VOICE_BRIDGE_URL", "http://127.0.0.1:8765")
        self._lock = threading.Lock()
        self._model: Any = None
        self._load_attempted = False
        self._load_error: str | None = None

    def _ensure_model(self) -> Any:
        if self._model is not None:
            return self._model
        if self._load_attempted:
            return None
        with self._lock:
            if self._model is not None:
                return self._model
            self._load_attempted = True
            try:
                from faster_whisper import WhisperModel  # type: ignore

                self._model = WhisperModel(
                    self.model_name,
                    device=self.device,
                    compute_type=self.compute_type,
                    download_root=self.cache_dir,
                )
            except Exception as exc:
                self._load_error = str(exc)
                self._model = None
        return self._model

    async def status(self) -> dict[str, Any]:
        try:
            import faster_whisper  # type: ignore # noqa: F401

            fw_installed = True
        except ImportError:
            fw_installed = False

        bridge_ok = False
        try:
            async with httpx.AsyncClient(timeout=0.8) as client:
                resp = await client.get(f"{self.bridge_url}/health")
                bridge_ok = resp.status_code == 200
        except Exception:
            bridge_ok = False

        return {
            "fasterWhisperInstalled": fw_installed,
            "model": self.model_name,
            "device": self.device,
            "voiceBridgeConnected": bridge_ok,
            "ready": fw_installed or bridge_ok,
        }

    async def transcribe(self, audio_bytes: bytes) -> dict[str, Any]:
        t0 = time.perf_counter()
        if not audio_bytes:
            raise ValueError("Пустой аудиофайл")

        # 1. Prefer in-process faster-whisper if installed
        model = self._ensure_model()
        if model is not None:
            with self._lock:
                segments, _ = model.transcribe(
                    io.BytesIO(audio_bytes),
                    language="ru",
                    beam_size=3,
                    vad_filter=True,
                )
                text = " ".join(seg.text.strip() for seg in segments).strip()
            return {
                "text": text,
                "language": "ru",
                "durationMs": round((time.perf_counter() - t0) * 1000, 1),
                "engine": f"faster-whisper ({self.model_name}, {self.device})",
            }

        # 2. Fallback to external voice_server.py bridge if running
        try:
            async with httpx.AsyncClient(timeout=20.0) as client:
                resp = await client.post(
                    f"{self.bridge_url}/transcribe",
                    content=audio_bytes,
                    headers={"Content-Type": "application/octet-stream"},
                )
                if resp.status_code == 200:
                    data = resp.json()
                    return {
                        "text": data.get("text", "").strip(),
                        "language": "ru",
                        "durationMs": round((time.perf_counter() - t0) * 1000, 1),
                        "engine": "voice_server.py (faster-whisper)",
                    }
        except Exception:
            pass

        raise RuntimeError(
            "Локальный сервис faster-whisper не запущен. Установите faster-whisper или запустите voice_server.py."
        )
