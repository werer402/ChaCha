"""Send test-bank approval codes either through a demo banner or Twilio."""
from __future__ import annotations

import os
import re
import threading
import time
from dataclasses import dataclass, field

import httpx

from .bank_store import BankApiError

E164 = re.compile(r"\+[1-9]\d{7,14}\Z")


@dataclass
class SmsGateway:
    recipient: str | None = None
    client_id: int = 2000000020
    account_sid: str = ""
    api_key: str = ""
    api_secret: str = ""
    sender: str = ""
    _lock: threading.Lock = field(default_factory=threading.Lock, init=False, repr=False)
    _next_send: float = field(default=0, init=False, repr=False)

    @classmethod
    def from_env(cls) -> SmsGateway:
        mode = os.getenv("CHACHA_SMS_MODE", "demo")
        if mode == "demo":
            return cls()
        if mode != "twilio":
            raise ValueError("CHACHA_SMS_MODE must be demo or twilio")
        gateway = cls(
            recipient=os.environ["CHACHA_SMS_RECIPIENT"],
            client_id=int(os.getenv("CHACHA_SMS_CLIENT_ID", "2000000020")),
            account_sid=os.environ["TWILIO_ACCOUNT_SID"],
            api_key=os.environ["TWILIO_API_KEY_SID"],
            api_secret=os.environ["TWILIO_API_KEY_SECRET"],
            sender=os.environ["TWILIO_FROM_NUMBER"],
        )
        if (not E164.fullmatch(gateway.recipient or "") or not E164.fullmatch(gateway.sender)
                or not re.fullmatch(r"AC[0-9a-fA-F]{32}", gateway.account_sid)
                or not gateway.api_key or not gateway.api_secret):
            raise ValueError("Check Twilio credentials and E.164 numbers in the backend environment")
        return gateway

    def destination(self, client_id: int) -> str | None:
        if self.recipient and client_id != self.client_id:
            raise BankApiError(403, "Forbidden", "Реальные SMS разрешены только для настроенного демо-клиента.")
        return self.recipient

    def send(self, destination: str, document_id: int, code: str) -> None:
        with self._lock:
            now = time.monotonic()
            if now < self._next_send:
                raise BankApiError(429, "Too Many Requests", "Новый SMS-код можно запросить через минуту.")
            self._next_send = now + 60
        try:
            response = httpx.post(
                f"https://api.twilio.com/2010-04-01/Accounts/{self.account_sid}/Messages.json",
                auth=(self.api_key, self.api_secret),
                data={"From": self.sender, "To": destination, "Body": f"СберЧад: код для черновика #{document_id} — {code}. Действует 5 минут."},
                timeout=8,
            )
            response.raise_for_status()
            if response.json().get("status") not in {"accepted", "queued", "sending", "sent", "delivered"}:
                raise ValueError("message not accepted")
        except (httpx.HTTPError, ValueError, AttributeError) as exc:
            raise BankApiError(502, "Bad Gateway", "SMS-сервис не принял сообщение. Попробуйте позже.") from exc
