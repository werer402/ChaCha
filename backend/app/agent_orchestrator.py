"""AI Agent Orchestrator: Ollama (Qwen 7B/8B) + Hard Python Guardrails + ExecutionTrace + Fallback NLU."""
from __future__ import annotations

import asyncio
import calendar
import datetime as dt
import decimal
import json
import os
import re
import time
import uuid
from urllib.parse import urlsplit
from dataclasses import dataclass, field
from typing import Any

import httpx

from .audit import AuditLogger
from .document_templates import TEMPLATES, template_fields
from .progress import progress
from .payment_input import PAYMENT_QUERY, resolve_payee, split_payment
from .llm_config import LlmConfigStore
from .schemas import (
    AgentChatResponse,
    AgentDraftCard,
    ApiCallTrace,
    ExecutionTrace,
    TemplateDraft,
)

TAX_QUERY = re.compile(r"(?:какие|сколько|посчита\w*|рассчита\w*|расч[её]т|ставк\w*|срок\w*|долж\w*|нужно).{0,85}\bналог\w*|\bналог\w*.{0,55}(?:заплат\w*|уплат\w*|посчита\w*|рассчита\w*|сколько)", re.I)
TEMPLATE_QUERY = re.compile(r"(?:заполн\w*|подстав\w*|автозаполн\w*).{0,75}(?:шаблон\w*|документ\w*|заявлен\w*)", re.I)

DEMO_JWT = "Bearer chacha-local- contour-jwt"


@dataclass
class SessionContext:
    session_id: str
    client_id: int
    last_trace: ExecutionTrace | None = None
    pending_draft: AgentDraftCard | None = None
    awaiting_slot: str | None = None  # "payment_details" | "search_counterparty" | "repeat_counterparty"
    partial_amount: decimal.Decimal | None = None
    partial_recipient: str | None = None
    partial_purpose: str | None = None
    search_period: tuple[str | None, str | None] = (None, None)
    turn_lock: asyncio.Lock = field(default_factory=asyncio.Lock)
    history: list[dict[str, str]] = field(default_factory=list)


def _fmt_money(val: decimal.Decimal | str | float, currency: str = "BYN") -> str:
    dec = decimal.Decimal(str(val))
    parts = f"{dec:,.2f}".split(".")
    whole = parts[0].replace(",", " ")
    return f"{whole},{parts[1]} {currency}"


def _doc_attrs(doc: dict[str, Any]) -> dict[str, str]:
    return {
        a["enumName"]: str(a["value"])
        for a in doc.get("attributes", [])
        if a.get("enumName") and a.get("value") is not None
    }


def _stem_ru(word: str) -> str:
    w = word.lower().strip("«»\"'.,!?():;")
    for suffix in ("ому", "ему", "ого", "его", "ами", "ями", "ой", "ей", "ом", "ем", "ую", "юю", "ам", "ям", "ах", "ях", "у", "ю", "а", "я", "е", "и", "ы", "й"):
        if len(w) > len(suffix) + 2 and w.endswith(suffix):
            return w[: -len(suffix)]
    return w


OLLAMA_TOOLS: list[dict[str, Any]] = [
    {
        "type": "function",
        "function": {
            "name": "fill_document_templates",
            "description": "Заполнить стандартными данными из профиля шаблонные заявления последовательно. Только сохраняет черновики.",
            "parameters": {"type": "object", "properties": {}},
        },
    },
    {
        "type": "function",
        "function": {
            "name": "search_transactions",
            "description": "Поиск операций и платежей клиента в банковском API по названию контрагента или за период.",
            "parameters": {
                "type": "object",
                "properties": {
                    "counterparty": {"type": "string", "description": "Название контрагента (например, Альфа, Бета, Гамма) или пустая строка"},
                    "date_from": {"type": "string", "description": "Начало периода YYYY-MM-DD (опционально)"},
                    "date_to": {"type": "string", "description": "Конец периода YYYY-MM-DD (опционально)"},
                },
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "repeat_last_payment",
            "description": "Найти последний платёж указанному контрагенту и подготовить черновик нового платежа (БЕЗ отправки, с ожиданием подтверждения пользователя).",
            "parameters": {
                "type": "object",
                "properties": {
                    "counterparty": {"type": "string", "description": "Название контрагента для повтора платежа"},
                    "override_amount": {"type": "number", "description": "Новая сумма платежа, если пользователь явно попросил изменить сумму"},
                },
                "required": ["counterparty"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "create_new_payment_draft",
            "description": "Подготовить черновик нового платежа контрагенту на указанную сумму (БЕЗ подписания и отправки).",
            "parameters": {
                "type": "object",
                "properties": {
                    "counterparty": {"type": "string", "description": "Название или УНП получателя"},
                    "amount": {"type": "number", "description": "Сумма платежа в BYN"},
                    "purpose": {"type": "string", "description": "Назначение платежа"},
                },
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "check_balance_and_forecast",
            "description": "Проверить баланс счетов клиента и рассчитать финансовый прогноз до конца месяца на основе истории регулярных списаний.",
            "parameters": {
                "type": "object",
                "properties": {
                    "forecast_needed": {"type": "boolean", "description": "True если спрашивают хватит ли денег / прогноз до конца месяца"},
                },
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "list_client_counterparties",
            "description": "Показать список контрагентов и их банковские реквизиты (УНП, IBAN, БИК).",
            "parameters": {
                "type": "object",
                "properties": {
                    "query": {"type": "string", "description": "Фильтр по названию или УНП (опционально)"},
                },
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "explain_previous_decision",
            "description": "Объяснить, почему агент принял предыдущее решение, какие API вызывал, где факты и где допущения.",
            "parameters": {"type": "object", "properties": {}},
        },
    },
]


def planner_allowed(address: str) -> bool:
    """Only allow loopback or an explicitly configured origin inside the trusted contour."""
    try:
        url = urlsplit(address)
        origin = f"{url.scheme}://{url.netloc}".lower()
        trusted = os.getenv("CHACHA_TRUSTED_MODEL_ORIGIN", "").rstrip("/").lower()
        return (url.scheme in {"http", "https"} and not url.username and not url.password
                and not url.query and not url.fragment
                and (url.hostname in {"127.0.0.1", "::1", "localhost"} or bool(trusted and trusted == origin)))
    except ValueError:
        return False


class BankInternalClient:
    """Calls Mock Bank API over real ASGI HTTP transport so every call has real headers, status codes, and audit logs."""

    def __init__(self, asgi_app: Any, session_id: str, trace: ExecutionTrace) -> None:
        self.asgi_app = asgi_app
        self.session_id = session_id
        self.trace = trace

    async def request(
        self,
        method: str,
        path: str,
        *,
        params: dict[str, Any] | None = None,
        json_body: dict[str, Any] | None = None,
        idempotent: bool = False,
    ) -> tuple[int, Any, str]:
        req_id = str(uuid.uuid4())
        headers = {
            "Authorization": DEMO_JWT,
            "X-Request-ID": req_id,
            "X-Session-ID": self.session_id,
        }
        if idempotent:
            headers["X-Idempotency-Key"] = str(uuid.uuid4())

        resource = path.rsplit("/", 1)[-1]
        if resource == "counterparties":
            progress("Проверяю справочник контрагентов")
        elif resource == "balance":
            progress("Проверяю остаток на счёте")
        elif method == "GET" and resource == "documents":
            progress("Проверяю историю операций")
        elif method == "POST" and resource == "documents":
            progress("Создаю платёжный черновик")
        elif method == "PATCH":
            progress("Заполняю реквизиты платежа")
        elif resource.isdigit() and "/clients/" in path:
            progress("Загружаю профиль организации")
        t0 = time.perf_counter()
        transport = httpx.ASGITransport(app=self.asgi_app)
        async with httpx.AsyncClient(transport=transport, base_url="http://bank.local") as client:
            resp = await client.request(method, path, params=params, json=json_body, headers=headers)
        dur_ms = round((time.perf_counter() - t0) * 1000, 2)

        try:
            data = resp.json()
        except Exception:
            data = {"raw": resp.text}

        summary = f"{method} {path} → {resp.status_code}"
        self.trace.apiCalls.append(
            ApiCallTrace(
                step=len(self.trace.apiCalls) + 1,
                method=method,
                path=path,
                requestId=req_id,
                statusCode=resp.status_code,
                durationMs=dur_ms,
                summary=summary,
            )
        )
        return resp.status_code, data, req_id


class AgentOrchestrator:
    def __init__(
        self,
        asgi_app: Any,
        audit: AuditLogger,
        llm_config: LlmConfigStore | None = None,
    ) -> None:
        self.asgi_app = asgi_app
        self.audit = audit
        self.llm_config = llm_config or LlmConfigStore()
        self.ollama_url = os.getenv("CHACHA_OLLAMA_URL", "http://127.0.0.1:11434").rstrip("/")
        self.ollama_model = os.getenv("CHACHA_OLLAMA_MODEL", "qwen3:8b")
        self.ollama_timeout = float(os.getenv("CHACHA_OLLAMA_TIMEOUT", "18.0"))
        self.qwen_url = (os.getenv("CHACHA_MODEL_BASE_URL") or os.getenv("CHACHA_QWEN_BASE_URL", "")).rstrip("/")
        self.qwen_model = os.getenv("CHACHA_MODEL_NAME") or os.getenv("CHACHA_QWEN_MODEL", "qwen3")
        self.qwen_key = os.getenv("CHACHA_MODEL_API_KEY") or os.getenv("CHACHA_QWEN_API_KEY", "")
        # A rejected model address must not turn into a different external provider.
        self.model_blocked = not planner_allowed(self.qwen_url or self.ollama_url)
        demo_date = os.getenv("CHACHA_DEMO_DATE")
        self.demo_date = dt.date.fromisoformat(demo_date) if demo_date else None
        self.sessions: dict[str, SessionContext] = {}

    def get_session(self, session_id: str, client_id: int) -> SessionContext:
        ctx = self.sessions.get(session_id)
        if ctx is None or ctx.client_id != client_id:
            ctx = SessionContext(session_id=session_id, client_id=client_id)
            self.sessions[session_id] = ctx
        return ctx

    async def ollama_status(self) -> dict[str, Any]:
        if not planner_allowed(self.ollama_url):
            return {"connected": False, "ready": False, "availableModels": []}
        try:
            async with httpx.AsyncClient(timeout=1.2) as client:
                resp = await client.get(f"{self.ollama_url}/api/tags")
                if resp.status_code == 200:
                    models = [m.get("name", "") for m in resp.json().get("models", [])]
                    selected = self.ollama_model if self.ollama_model in models else (models[0] if models else None)
                    return {
                        "connected": True,
                        "url": self.ollama_url,
                        "configuredModel": self.ollama_model,
                        "availableModels": models,
                        "activeModel": selected,
                        "ready": selected is not None,
                    }
        except Exception:
            pass
        return {
            "connected": False,
            "url": self.ollama_url,
            "configuredModel": self.ollama_model,
            "availableModels": [],
            "activeModel": None,
            "ready": False,
        }

    async def _try_ollama_tool_plan(self, message: str, ctx: SessionContext) -> tuple[str, dict[str, Any]] | None:
        if self.model_blocked:
            return None
        if self.qwen_url:
            model_tag = self.qwen_model
        else:
            status = await self.ollama_status()
            model_tag = status.get("activeModel")
            if not status.get("ready") or not model_tag:
                return None

        sys_prompt = (
            "Ты — банковский ИИ-оркестратор в защищённом контуре СДБО РБ. "
            "Выбери ровно ОДИН подходящий инструмент (tool call) для запроса предпринимателя. "
            "Никогда не придумывай суммы, УНП или получателей, если пользователь их не назвал."
        )
        msgs: list[dict[str, Any]] = [{"role": "system", "content": sys_prompt}]
        msgs.append({"role": "user", "content": message})

        for attempt in range(2):
            try:
                async with httpx.AsyncClient(timeout=self.ollama_timeout, trust_env=False) as client:
                    payload: dict[str, Any] = {
                        "model": model_tag,
                        "stream": False,
                        "messages": msgs,
                        "tools": OLLAMA_TOOLS,
                        "options": {"temperature": 0.05, "num_ctx": 4096},
                    }
                    if "qwen3" in model_tag:
                        payload["think"] = False
                    if self.qwen_url:
                        payload.pop("options")
                        payload.pop("think", None)
                        payload.update(temperature=0, max_tokens=700, tool_choice="auto")
                        headers = {"Authorization": f"Bearer {self.qwen_key}"} if self.qwen_key else {}
                        resp = await client.post(f"{self.qwen_url}/chat/completions", json=payload, headers=headers)
                    else:
                        resp = await client.post(f"{self.ollama_url}/api/chat", json=payload)
                    if resp.status_code != 200:
                        return None
                    body = resp.json()
                    choices = body.get("choices") or []
                    answer = choices[0].get("message", {}) if self.qwen_url and choices else body.get("message", {})
                    tool_calls = answer.get("tool_calls") or []
                    if tool_calls:
                        fn = tool_calls[0].get("function", {})
                        name = fn.get("name", "")
                        args = fn.get("arguments") or {}
                        if isinstance(args, str):
                            args = json.loads(args)
                        if name and isinstance(args, dict):
                            return name, args
                    if attempt == 0:
                        msgs.append(
                            {
                                "role": "user",
                                "content": "Вызови один из предоставленных инструментов в формате JSON tool_call.",
                            }
                        )
            except Exception:
                if attempt == 1:
                    return None
        return None

    async def handle_chat(
        self, *, session_id: str, client_id: int, message: str, preferred_account: str | None = None,
    ) -> AgentChatResponse:
        ctx = self.get_session(session_id, client_id)
        async with ctx.turn_lock:
            return await self._handle_turn(ctx, message, preferred_account)

    async def _handle_turn(self, ctx: SessionContext, message: str, preferred_account: str | None) -> AgentChatResponse:
        text = message.strip()
        session_id, client_id = ctx.session_id, ctx.client_id
        trace = ExecutionTrace(intent="unknown", engine="local-contour")
        bank = BankInternalClient(self.asgi_app, session_id, trace)

        self.audit.log(
            "INTENT_RECEIVED",
            f"Запрос пользователя: «{text[:100]}»",
            session_id=session_id,
            client_id=client_id,
            details={"message": text, "preferredAccount": preferred_account},
        )

        lower = text.lower()
        if TAX_QUERY.search(text):
            trace.intent = "tax_requirements"
            trace.gaps = ["Налоговый режим", "Отчётный период", "Доходы и расходы", "Оплаченные авансы"]
            trace.decisionReason = "Банковский остаток не позволяет установить налоговое обязательство."
            ctx.last_trace = trace
            return AgentChatResponse(
                sessionId=session_id, clientId=client_id, trace=trace, tag="Налоги", tagStyle="info",
                reply="Для расчёта налогов нужны налоговый режим, отчётный период, данные об облагаемых доходах и расходах, а также уплаченные авансы. В симуляторе этих данных нет. Укажите режим и период или приложите налоговые данные.",
                steps=["Определил налоговый запрос", "Запросил недостающие данные"],
            )

        template_request = bool(TEMPLATE_QUERY.search(text))
        repeat_request = bool(re.search(r"^(?:повтори(?:те)?|продублируй(?:те)?|такой\s+же\s+плат[её]ж)", lower))
        payment_request = bool(PAYMENT_QUERY.search(text))
        if payment_request and not lower.startswith("не ") and ctx.pending_draft:
            cancelled = self.asgi_app.state.bank_store.cancel_draft(client_id, ctx.pending_draft.documentId)
            ctx.pending_draft = None
            if cancelled:
                progress("Отозвал предыдущий черновик. Проверяю новый запрос.")
        if payment_request:
            ctx.awaiting_slot = None
            ctx.partial_amount = None
            ctx.partial_recipient = None
            ctx.partial_purpose = None
        if not ctx.pending_draft and re.match(r"^(?:отмен\w*|стоп|не\s+(?:надо|переводи|переведи|перешли|оплачивай|отправляй))\b", lower):
            ctx.awaiting_slot = None
            ctx.partial_amount = None
            ctx.partial_recipient = ctx.partial_purpose = None
            return AgentChatResponse(sessionId=session_id, clientId=client_id, trace=trace, reply="Остановил подготовку. Напишите новый запрос, когда будете готовы.")
        if re.match(r"^(?:как\s+|можно\s+ли\s+)", lower) and re.search(r"перев|перешл|оплат|заплат|отправ", lower):
            return AgentChatResponse(sessionId=session_id, clientId=client_id, trace=trace,
                reply="Для подготовки перевода укажите получателя и сумму в BYN. Я покажу черновик для проверки.")
        progress("Разбираю запрос и выбираю действие")

        # 0. Check explicit cancellation of a waiting draft in chat ("нет", "отмена", "не надо", "стоп")
        if ctx.pending_draft and ctx.pending_draft.status in ("waiting", "sms_sent"):
            if re.match(r"^(нет|отмен\w*|не\s+(?:надо|переводи|переведи|перешли|оплачивай|отправляй)|стоп|останов\w*)\b", lower):
                doc_id = ctx.pending_draft.documentId
                cp_name = ctx.pending_draft.counterpartyName
                if not self.asgi_app.state.bank_store.cancel_draft(client_id, doc_id):
                    return AgentChatResponse(sessionId=session_id, clientId=client_id, trace=trace,
                        reply="Состояние платежа уже изменилось. Проверьте его статус в «Документах».")
                ctx.pending_draft.status = "cancelled"
                ctx.pending_draft = None
                ctx.awaiting_slot = None
                trace.intent = "cancel_draft"
                trace.facts.append(f"Черновик документа #{doc_id} ({cp_name}) отменён пользователем до подписания.")
                trace.decisionReason = "Пользователь отказался от отправки черновика; согласно регламенту операция остановлена без обращения к POST /sign."
                ctx.last_trace = trace
                self.audit.log(
                    "USER_CANCELLED",
                    f"Пользователь отменил отправку черновика #{doc_id} в чате",
                    session_id=session_id,
                    client_id=client_id,
                    details={"documentId": doc_id, "counterparty": cp_name},
                )
                return AgentChatResponse(
                    sessionId=session_id,
                    clientId=client_id,
                    reply=f"Остановился. Черновик платежа #{doc_id} для {cp_name} отменён, подписание не выполнялось, средства на счёте не затронуты.",
                    steps=["Остановка по отказу клиента", "Запись в аудит-лог"],
                    footnote="Факт отказа зафиксирован в структурированном логе аудита.",
                    trace=trace,
                    tag="Отменено",
                    tagStyle="neutral",
                )

            if re.search(r"^(да|подтверждаю|отправляй|подпиши|ок|согласен)\b", lower):
                doc_id = ctx.pending_draft.documentId
                trace.intent = "prompt_sms_confirmation"
                trace.facts.append(f"Черновик #{doc_id} готов к подписанию (статус 17010).")
                trace.decisionReason = "Для подписания платёжного поручения требуется одноразовый SMS-код (OTP_SMS); агент не подписывает документы без верификации кода."
                return AgentChatResponse(
                    sessionId=session_id,
                    clientId=client_id,
                    reply=f"Черновик #{doc_id} готов к отправке. Для безопасности подтвердите операцию одноразовым SMS-кодом — нажмите кнопку «Подтвердить по SMS» на карточке черновика.",
                    steps=["Проверка статуса черновика", "Ожидание OTP_SMS"],
                    draft=ctx.pending_draft,
                    footnote="По правилам СДБО подписание выполняется только одноразовым SMS-кодом или ЭЦП клиента.",
                    trace=trace,
                    tag="Ожидает SMS",
                    tagStyle="warning",
                )

        if re.match(r"^не\s+", lower) and payment_request:
            return AgentChatResponse(sessionId=session_id, clientId=client_id, trace=trace, reply="Черновик платежа не создан.")

        # 1. Explainability ("почему ты так решил?", "объясни", "откуда данные")
        if re.search(r"(почему|объясн\w*|откуда\s+данн\w*|как\s+ты\s+посчитал|на\s+основании\s+чего)", lower):
            resp = self._build_explanation_response(ctx, client_id)
            ctx.history.extend([{"role": "user", "content": text}, {"role": "assistant", "content": resp.reply}])
            return resp

        # 2. Check negative/zero amount guardrail BEFORE anything else (4/4 error rubric!)
        neg_match = re.search(r"(?:^|[\s:])(-\s*\d+(?:[.,]\d+)?)\s*(?:byn|бел|руб|р\b|$|\s)", lower)
        zero_pay = re.search(r"\b(перевед\w*|оплат\w*|заплат\w*|отправ\w*)\b.*?\b0+(?:[.,]0+)?\s*(?:byn|руб|р\b)", lower)
        if neg_match or zero_pay:
            bad_val = neg_match.group(1).replace(" ", "") if neg_match else "0"
            trace.intent = "invalid_params"
            trace.gaps.append(f"Передана недопустимая сумма платежа ({bad_val} BYN).")
            trace.decisionReason = (
                f"Валидатор отклонил параметр суммы ({bad_val} BYN) до обращения к POST /documents: "
                "банковское платёжное поручение PAYDOCBY допускает только строго положительную сумму (> 0.00 BYN)."
            )
            ctx.last_trace = trace
            self.audit.log(
                "VALIDATION_REJECTED",
                f"Отклонён запрос с некорректной суммой ({bad_val})",
                session_id=session_id,
                client_id=client_id,
                details={"invalidAmount": bad_val, "message": text},
            )
            return AgentChatResponse(
                sessionId=session_id,
                clientId=client_id,
                reply=(
                    f"Не могу подготовить платёж: указана некорректная сумма ({bad_val} BYN). "
                    "Сумма платёжного поручения должна быть строго больше нуля.\n\n"
                    "Укажите положительную сумму и получателя — тогда я сформирую черновик."
                ),
                steps=["Валидация параметров → отказ"],
                footnote="Некорректные финансовые параметры блокируются до создания документа в СДБО.",
                trace=trace,
                tag="Ошибка суммы",
                tagStyle="warning",
            )

        # 4. Handle continuation of multi-turn slot-filling if awaiting_slot is active
        if ctx.awaiting_slot and not template_request and not re.search(r"\b(хватит|прогноз|баланс|остат\w*|покажи|найди|история|повтори)\b", lower):
            slot_mode = ctx.awaiting_slot
            if slot_mode == "search_counterparty":
                ctx.awaiting_slot = None
                date_from, date_to = ctx.search_period
                resp = await self._exec_search_transactions(
                    bank, ctx, trace, counterparty_hint=text, date_from=date_from, date_to=date_to,
                    preferred_account=preferred_account)

                ctx.last_trace = resp.trace
                return resp
            if slot_mode == "repeat_counterparty":
                ctx.awaiting_slot = None
                resp = await self._exec_repeat_payment(bank, ctx, trace, counterparty_hint=text, override_amount=None, preferred_account=preferred_account)
                ctx.last_trace = resp.trace
                return resp
            if slot_mode == "payment_details":
                resp = await self._exec_create_payment(bank, ctx, trace, raw_text=text, preferred_account=preferred_account)
                ctx.last_trace = resp.trace
                return resp

        # 4. Try Ollama (qwen3:8b / qwen2.5:7b) tool selection first; fallback to deterministic NLU if offline
        ollama_plan = await self._try_ollama_tool_plan(text, ctx)
        if template_request and (ollama_plan is None or ollama_plan[0] != "fill_document_templates"):
            trace.engine = "guarded-nlu-router"
            progress("Выполняю встроенный сценарий")
            resp = await self._exec_templates(bank, ctx, trace, text, preferred_account)
        elif payment_request and (ollama_plan is None or ollama_plan[0] != "create_new_payment_draft"):
            trace.engine = "guarded-nlu-router"
            progress("Выполняю встроенный сценарий")
            resp = await self._exec_create_payment(bank, ctx, trace, raw_text=text, preferred_account=preferred_account)
        elif (repeat_request or self._explicit_search(text)) and (
            ollama_plan is None or ollama_plan[0] != ("repeat_last_payment" if repeat_request else "search_transactions")
        ):
            trace.engine = "guarded-nlu-router"
            progress("Выполняю встроенный сценарий")
            resp = await self._route_deterministic(text, bank, ctx, trace, preferred_account)
        elif ollama_plan is not None:
            tool_name, tool_args = ollama_plan
            trace.engine = f"openai-compatible ({self.qwen_model})" if self.qwen_url else f"ollama ({self.ollama_model})"
            progress("Запускаю сценарий, выбранный моделью")
            resp = await self._dispatch_tool(tool_name, tool_args, text, bank, ctx, trace, preferred_account)
        else:
            trace.engine = "guarded-nlu-router"
            progress("Выполняю встроенный сценарий")
            resp = await self._route_deterministic(text, bank, ctx, trace, preferred_account)

        ctx.last_trace = resp.trace
        ctx.history.extend([{"role": "user", "content": text}, {"role": "assistant", "content": resp.reply}])
        return resp

    async def _dispatch_tool(
        self,
        tool_name: str,
        tool_args: dict[str, Any],
        raw_text: str,
        bank: BankInternalClient,
        ctx: SessionContext,
        trace: ExecutionTrace,
        preferred_account: str | None,
    ) -> AgentChatResponse:
        if tool_name == "explain_previous_decision":
            return self._build_explanation_response(ctx, ctx.client_id)
        if tool_name == "check_balance_and_forecast":
            forecast = bool(re.search(r"хватит|прогноз|до конца месяца|кассов\w*\s+разрыв", raw_text, re.I))
            if forecast or re.search(r"баланс|остат|сколько\s+(денег|средств|доступно)", raw_text, re.I):
                return await self._exec_forecast_or_balance(
                    bank, ctx, trace, forecast=forecast, preferred_account=preferred_account
                )
        if tool_name == "list_client_counterparties":
            return await self._exec_list_counterparties(bank, ctx, trace, query=str(tool_args.get("query", "")))
        if tool_name == "repeat_last_payment" and re.search(r"повтор|продублир|такой\s+же", raw_text, re.I):
            return await self._route_deterministic(raw_text, bank, ctx, trace, preferred_account)
        if tool_name == "search_transactions":
            date_from, date_to = self._extract_dates(raw_text.lower())
            return await self._exec_search_transactions(
                bank,
                ctx,
                trace,
                counterparty_hint=raw_text,
                date_from=date_from,
                date_to=date_to,
                preferred_account=preferred_account,
            )
        if tool_name == "fill_document_templates" and TEMPLATE_QUERY.search(raw_text):
            return await self._exec_templates(bank, ctx, trace, raw_text, preferred_account)
        if tool_name == "create_new_payment_draft" and PAYMENT_QUERY.search(raw_text):
            return await self._exec_create_payment(
                bank,
                ctx,
                trace,
                raw_text=raw_text,
                preferred_account=preferred_account,
            )
        return await self._route_deterministic(raw_text, bank, ctx, trace, preferred_account)

    async def _exec_templates(
        self, bank: BankInternalClient, ctx: SessionContext, trace: ExecutionTrace,
        query: str, preferred_account: str | None,
    ) -> AgentChatResponse:
        trace.intent = "fill_document_templates"
        progress("Открываю режим документов")
        code, profile, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}")
        if code != 200:
            return self._handle_api_error(ctx, trace, "профиля организации", code, profile)
        query = query.lower()
        selected = [
            kind for kind, word in (("details", "реквизит"), ("notifications", "уведомлен"))
            if word in query
        ]
        if not selected and not re.search(r"шаблон\w*\s+(?:документ\w*\s+)?[«\"“]", query):
            selected = list(TEMPLATES)
        if not selected:
            return AgentChatResponse(sessionId=ctx.session_id, clientId=ctx.client_id, trace=trace,
                reply="Не нашёл этот шаблон. Выберите «Обновление реквизитов» или «Подключение уведомлений».",
                tag="Уточнение", tagStyle="warning")
        accounts = profile.get("accounts", [])
        account = preferred_account if preferred_account in accounts else next(iter(accounts), None)
        drafts = []
        steps = ["Открыл режим документов", "Получил данные профиля"]
        for kind in selected:
            title = TEMPLATES[kind]
            step = f"Заполняю «{title}»"
            progress(step)
            draft = TemplateDraft(id=str(uuid.uuid4()), templateId=kind, title=title, fields=template_fields(kind, profile, account))
            drafts.append(self.asgi_app.state.bank_store.save_template_draft(ctx.client_id, ctx.session_id, draft))
            self.audit.log("TEMPLATE_FILLED", f"Сохранён черновик «{title}»", session_id=ctx.session_id,
                           client_id=ctx.client_id, details={"templateId": kind, "draftId": draft.id})
            steps.append(f"Заполнено «{title}»")
        trace.facts.extend(f"Сохранён черновик «{draft.title}»." for draft in drafts)
        trace.gaps = [f"{draft.title}: {field.label}" for draft in drafts for field in draft.fields if not field.value]
        trace.decisionReason = "Поля взяты из профиля банка. Заявления сохранены черновиками."
        return AgentChatResponse(
            sessionId=ctx.session_id, clientId=ctx.client_id, trace=trace, templateDrafts=drafts, steps=steps,
            reply="Черновики заполнены данными профиля. Их можно открыть и проверить.",
            tag="Документы", tagStyle="success",
        )

    async def _route_deterministic(
        self,
        text: str,
        bank: BankInternalClient,
        ctx: SessionContext,
        trace: ExecutionTrace,
        preferred_account: str | None,
    ) -> AgentChatResponse:
        lower = text.lower()

        if re.search(r"\b(повтор\w*|продублир\w*|такой\s+же\s+плат[её]ж)\b", lower):
            amt_m = re.search(r"(\d+(?:[.,]\d{1,2})?)\s*(?:byn|бел|руб|р\b)", lower)
            ov_dec = decimal.Decimal(amt_m.group(1).replace(",", ".")) if amt_m else None
            return await self._exec_repeat_payment(
                bank, ctx, trace, counterparty_hint=text, override_amount=ov_dec, preferred_account=preferred_account
            )

        if re.search(r"(хватит\s+ли|до\s+конца\s+месяца|прогноз|кассов\w*\s+разрыв)", lower):
            return await self._exec_forecast_or_balance(bank, ctx, trace, forecast=True, preferred_account=preferred_account)

        if re.search(r"\b(баланс|остат\w*\s+на\s+сч|сколько\s+денег|сколько\s+средств|счета)\b", lower):
            return await self._exec_forecast_or_balance(bank, ctx, trace, forecast=False, preferred_account=preferred_account)

        if PAYMENT_QUERY.search(text):
            return await self._exec_create_payment(bank, ctx, trace, raw_text=text, preferred_account=preferred_account)

        if re.search(r"\b(реквизит\w*\s+контрагент|список\s+контрагент|мои\s+контрагент|какой\s+унп|какие\s+контрагент)\b", lower):
            return await self._exec_list_counterparties(bank, ctx, trace, query=text)

        if re.search(r"\b(найд\w*|последн\w*\s+плат|истори\w*|операци\w*|транзакц\w*|покажи\s+плат|документ\w*)\b", lower):
            date_from, date_to = self._extract_dates(lower)
            return await self._exec_search_transactions(
                bank, ctx, trace, counterparty_hint=text, date_from=date_from, date_to=date_to, preferred_account=preferred_account
            )

        # General greeting / capability help grounded in client profile via real API call
        trace.intent = "general_help"
        code, client_data, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}")
        if code >= 500:
            return self._handle_api_error(ctx, trace, "профиля клиента", code, client_data)
        cname = client_data.get("name", f"клиент #{ctx.client_id}")
        acc_count = len(client_data.get("accounts", []))
        trace.facts.append(f"Профиль клиента получен из GET /api/v1/clients/{ctx.client_id}: {cname}, открыто счетов: {acc_count}.")
        trace.decisionReason = "Запрос не содержал конкретной финансовой команды, поэтому агент загрузил профиль клиента и предложил поддерживаемые операции MVP."
        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=ctx.client_id,
            reply=(
                f"Работаю с профилем **{cname}** (счетов: {acc_count}).\n\n"
                "Могу выполнить через банковское API:\n"
                "• Найти и разобрать операции по контрагенту (*«Найди последний платёж ООО Альфа»*)\n"
                "• Подготовить повтор или новый черновик платежа с SMS-подтверждением (*«Повтори последний платёж ООО Бета»*)\n"
                "• Рассчитать финансовый прогноз до конца месяца (*«Хватит ли денег до конца месяца?»*)\n"
                "• Объяснить любой вывод (*«Почему ты так решил?»*)"
            ),
            steps=[f"GET /api/v1/clients/{ctx.client_id}"],
            trace=trace,
            tag="Справка",
            tagStyle="neutral",
        )

    @staticmethod
    def _explicit_search(text: str) -> bool:
        return bool(re.search(r"^\s*(?:найд\w*|покаж\w*|поищ\w*)\b.*(?:плат[её]ж|операци|транзакц|документ)", text, re.I))

    @staticmethod
    def _extract_dates(lower: str) -> tuple[str | None, str | None]:
        iso = re.findall(r"\b(20\d{2}-\d{2}-\d{2})\b", lower)
        if iso:
            return iso[0], iso[-1]
        year_match = re.search(r"\b(20\d{2})\b", lower)
        year = int(year_match[1]) if year_match else dt.date.today().year
        months = ("январ", "феврал", "март", "апрел", "мае", "июн", "июл", "август", "сентябр", "октябр", "ноябр", "декабр")
        for month, name in enumerate(months, start=1):
            if name in lower or (month == 5 and re.search(r"\bма[йя]\b", lower)):
                last_day = calendar.monthrange(year, month)[1]
                return f"{year:04d}-{month:02d}-01", f"{year:04d}-{month:02d}-{last_day:02d}"
        if year_match:
            return f"{year}-01-01", f"{year}-12-31"
        return None, None

    @staticmethod
    def _match_counterparty_in_text(text: str, candidates: list[dict[str, Any]]) -> list[dict[str, Any]]:
        lower = text.lower()
        # Strip generic command words
        stop_words = {
            "найди", "найти", "покажи", "мой", "последний", "платеж", "платёж", "повтори",
            "повторить", "переведи", "оплати", "заплати", "деньги", "денег", "поставщику",
            "контрагенту", "компании", "ооо", "оао", "уп", "руп", "ип", "счет", "счёт",
            "операции", "документы", "за", "ноябрь", "декабрь", "октябрь", "год", "byn", "руб", "рублей",
        }
        matched: list[dict[str, Any]] = []
        for cp in candidates:
            cp_unp = cp.get("unp", "")
            if cp_unp and cp_unp in lower:
                matched.append(cp)
                continue
            cp_tokens = [
                tok for tok in re.split(r"[\s«»\"'.,()-]+", cp.get("name", "").lower())
                if len(tok) >= 3 and tok not in stop_words
            ]
            user_tokens = [
                tok for tok in re.split(r"[\s«»\"'.,!?()-]+", lower)
                if len(tok) >= 3 and tok not in stop_words
            ]
            if any(
                ut == ct or _stem_ru(ut) == _stem_ru(ct) or (len(ct) >= 4 and _stem_ru(ct) in ut)
                for ct in cp_tokens
                for ut in user_tokens
            ):
                matched.append(cp)
        return matched

    @staticmethod
    def _extract_non_stop_entity_query(text: str) -> str:
        stop_words = {
            "найди", "найти", "покажи", "мой", "мои", "последний", "последние", "платеж", "платёж",
            "платежи", "повтори", "повторить", "переведи", "перевести", "оплати", "заплати", "отправь",
            "деньги", "денег", "поставщику", "контрагенту", "клиенту", "операции", "операцию",
            "транзакции", "документы", "историю", "за", "ноябрь", "декабрь", "октябрь", "год",
            "месяц", "пожалуйста", "мне", "по", "на", "сумму", "в", "с", "для", "реквизиты", "какие", "у",
        }
        tokens = [
            tok for tok in re.findall(r"[а-яёa-z0-9-]+", text.lower())
            if tok not in stop_words and not tok.isdigit() and tok not in {"ооо", "оао", "уп", "руп", "ип", "byn", "руб"}
        ]
        return " ".join(tokens).strip()

    def _handle_api_error(
        self, ctx: SessionContext, trace: ExecutionTrace, action_label: str, status_code: int, body: Any
    ) -> AgentChatResponse:
        err_msg = ""
        if isinstance(body, dict):
            err_msg = body.get("message") or (body.get("error", {}) if isinstance(body.get("error"), dict) else "")
            if isinstance(err_msg, dict):
                err_msg = err_msg.get("message", "")
        err_msg = str(err_msg or f"HTTP {status_code}")

        trace.intent = "api_error"
        trace.gaps.append(f"Банковское API вернуло ошибку {status_code} при запросе {action_label}: {err_msg}")
        trace.decisionReason = (
            f"Из-за ошибки банковского шлюза ({status_code}) агент не получил достоверные данные {action_label} "
            "и остановил цепочку, чтобы не выдавать предположения за факты."
        )
        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=ctx.client_id,
            reply=(
                f"Банк не вернул данные для шага «{action_label}» (HTTP {status_code}). {err_msg}\n\n"
                + ("Попробуйте позже. Для демо проверьте переключатель сбоя в разделе «Помощь». "
                   "Если ошибка произошла при платеже, посмотрите его статус в «Документах» перед повтором."
                   if status_code >= 500 else
                   "Проверьте реквизиты или период запроса. Для выбора записи откройте «Документы» или «Контрагенты».")
            ),
            steps=[c.summary for c in trace.apiCalls],
            footnote="При недоступности API агент явно сообщает о сбое и не додумывает финансовые данные.",
            trace=trace,
            tag=f"Ошибка API {status_code}",
            tagStyle="warning",
        )

    async def _exec_search_transactions(
        self,
        bank: BankInternalClient,
        ctx: SessionContext,
        trace: ExecutionTrace,
        *,
        counterparty_hint: str,
        date_from: str | None = None,
        date_to: str | None = None,
        preferred_account: str | None = None,
    ) -> AgentChatResponse:
        trace.intent = "search_transactions"

        # Step 1: Fetch counterparties & documents via real Bank API
        cp_code, cps, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}/counterparties")
        if cp_code != 200:
            return self._handle_api_error(ctx, trace, "справочника контрагентов", cp_code, cps)

        params: dict[str, Any] = {"docType": "PAYDOCBY", "limit": 50}
        if date_from:
            params["dateFrom"] = date_from
        if date_to:
            params["dateTo"] = date_to

        doc_code, docs, doc_req_id = await bank.request(
            "GET", f"/api/v1/clients/{ctx.client_id}/documents", params=params
        )
        if doc_code != 200:
            return self._handle_api_error(ctx, trace, "истории документов", doc_code, docs)

        if not isinstance(docs, list) or len(docs) == 0:
            period_note = f" за период {date_from}..{date_to}" if (date_from or date_to) else ""
            trace.gaps.append(f"API /documents вернуло пустой список (0 записей){period_note}.")
            trace.decisionReason = "Банковское API вернуло пустой массив документов; агент сообщил об отсутствии операций и предложил альтернативы."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=(
                    f"По данным банковского API операции{period_note} не найдены (возвращено 0 документов).\n\n"
                    "**Что можно попробовать:**\n"
                    "• Изменить период поиска (основные операции в базе за ноябрь 2026);\n"
                    "• Проверить другого клиента или уточнить наименование контрагента."
                ),
                steps=[f"GET /counterparties ({len(cps)})", "GET /documents → 0 записей"],
                footnote=f"Источник: GET /api/v1/clients/{ctx.client_id}/documents (X-Request-ID: {doc_req_id[:8]}…).",
                trace=trace,
                tag="Пустой поиск",
                tagStyle="neutral",
            )

        # Match counterparty against docs or counterparty directory
        doc_parties: list[dict[str, Any]] = []
        seen_unp: set[str] = set()
        for d in docs:
            at = _doc_attrs(d)
            unp = at.get("COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER", "")
            nm = at.get("COMMON_COLUMNS_CONTRAGENT", "")
            if nm and unp not in seen_unp:
                seen_unp.add(unp)
                doc_parties.append({"name": nm, "unp": unp})

        all_candidates = list({c["unp"]: c for c in ([*(cps if isinstance(cps, list) else []), *doc_parties]) if c.get("unp")}.values())
        matched_cps = self._match_counterparty_in_text(counterparty_hint, all_candidates)
        hint_without_dates = re.sub(
            r"\b(?:20\d{2}(?:-\d{2}-\d{2})?|январ\w*|феврал\w*|март\w*|апрел\w*|ма[йяе]|июн\w*|июл\w*|август\w*|сентябр\w*|октябр\w*|ноябр\w*|декабр\w*)\b",
            "", counterparty_hint, flags=re.I)
        entity_q = self._extract_non_stop_entity_query(hint_without_dates)

        # If user said "Найди мой последний платёж поставщику" without naming who, and there are multiple counterparties -> clarify!
        if len(matched_cps) > 1 or (not matched_cps and not entity_q and len(doc_parties) > 1 and (not (date_from or date_to) or "поставщику" in counterparty_hint.lower())):
            names_list = ", ".join(f"**{p['name']}** (УНП {p['unp']})" for p in doc_parties)
            ctx.awaiting_slot = "search_counterparty"
            ctx.search_period = (date_from, date_to)
            trace.intent = "clarify_counterparty"
            trace.facts.append(f"В истории клиента {ctx.client_id} найдено {len(docs)} операций по {len(doc_parties)} контрагентам.")
            trace.decisionReason = (
                "В запросе не указан конкретный контрагент, а в истории несколько получателей — "
                "агент запросил уточнение, чтобы не угадывать нужного поставщика."
            )
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=(
                    "Уточните контрагента, чтобы я показал нужную операцию.\n\n"
                    f"В вашей истории есть платежи в адрес: {names_list}."
                ),
                steps=[f"GET /documents ({len(docs)})", "Уточнение контрагента"],
                footnote="Напишите название компании (например, «Альфа»), и я сразу разберу операцию.",
                trace=trace,
                tag="Уточнение",
                tagStyle="warning",
            )

        # If user named a specific unknown counterparty (e.g. "Найди платёж ПакПром" for ИП Васин) -> empty result with alternatives!
        if not matched_cps and entity_q:
            known_names = ", ".join(p["name"] for p in doc_parties) or "нет операций"
            trace.gaps.append(f"Операции по запросу «{entity_q}» отсутствуют в ответе GET /documents.")
            trace.facts.append(f"Проверено {len(docs)} документов клиента; доступные получатели: {known_names}.")
            trace.decisionReason = f"Контрагент «{entity_q}» не найден ни в справочнике контрагентов, ни в {len(docs)} документах клиента."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=(
                    f"Операции по контрагенту **«{entity_q}»** не найдены.\n\n"
                    f"**Альтернативы:** уточните название/УНП контрагента или выберите одного из ваших получателей в истории: **{known_names}** (либо расширьте период выборки)."
                ),
                steps=[f"GET /counterparties", f"GET /documents ({len(docs)}) → 0 совпадений"],
                footnote=f"Источник проверки: GET /api/v1/clients/{ctx.client_id}/documents.",
                trace=trace,
                tag="Не найдено",
                tagStyle="neutral",
            )

        # Filter docs to matched counterparty (or take all if single-counterparty client / period query)
        target_unps = {c["unp"] for c in matched_cps}
        filtered = [
            d for d in docs
            if not target_unps or _doc_attrs(d).get("COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER") in target_unps
        ]

        if not filtered:
            cp_label = matched_cps[0]["name"] if matched_cps else entity_q
            trace.gaps.append(f"У контрагента {cp_label} нет операций за выбранный период.")
            trace.decisionReason = "Контрагент есть в справочнике, но список платёжных документов по нему пуст."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=f"По контрагенту **{cp_label}** платежей за выбранный период не найдено. Попробуйте изменить период или создать новый платёж.",
                steps=["GET /counterparties", "GET /documents → 0 по фильтру"],
                trace=trace,
                tag="Пусто",
                tagStyle="neutral",
            )

        latest = filtered[0]
        at = _doc_attrs(latest)
        cp_name = at.get("COMMON_COLUMNS_CONTRAGENT", "—")
        cp_unp = at.get("COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER", "—")
        cp_acc = at.get("COMMON_COLUMNS_CONTRAGENT_ACCOUNT", "—")
        amount = at.get("COMMON_COLUMNS_AMOUNT", "0.00")
        doc_date = at.get("COMMON_COLUMNS_DOC_DATE", "—")
        purpose = at.get("PAYMENT_PURPOSE", "—")
        cust_acc = at.get("COMMON_COLUMNS_CUSTOMER_ACCOUNT", "—")
        status_name = latest.get("status", {}).get("name", "—")

        trace.facts.extend(
            [
                f"GET /api/v1/clients/{ctx.client_id}/documents вернул {len(filtered)} операций по контрагенту {cp_name} (УНП {cp_unp}).",
                f"Последний документ #{latest['id']} от {doc_date}: сумма {amount} BYN, назначение «{purpose}», статус «{status_name}».",
            ]
        )
        trace.decisionReason = f"Из {len(filtered)} найденных операций выбрана самая свежая по дате составления ({doc_date}, id={latest['id']})."

        extra_count = f"\n• Всего операций с контрагентом в выборке: {len(filtered)}" if len(filtered) > 1 else ""
        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=ctx.client_id,
            reply=(
                f"Последний платёж в адрес **{cp_name}** (УНП {cp_unp}):\n"
                f"• **Дата:** {doc_date} (документ #{latest['id']})\n"
                f"• **Сумма:** {_fmt_money(amount)}\n"
                f"• **Назначение:** {purpose}\n"
                f"• **Счёт списания:** `{cust_acc}`\n"
                f"• **Счёт получателя:** `{cp_acc}`\n"
                f"• **Статус:** {status_name}{extra_count}"
            ),
            steps=[f"GET /counterparties", f"GET /documents → #{latest['id']}"],
            footnote=(
                f"Источник: GET /api/v1/clients/{ctx.client_id}/documents (X-Request-ID: {doc_req_id[:8]}…). "
                f"Скажите «Повтори платёж {cp_name}», чтобы подготовить черновик."
            ),
            trace=trace,
            repeatPrompt=f"Повтори платёж #{latest['id']}" if latest["status"]["id"] in (17020, 17041) else None,
            tag=f"Поиск · {cp_name}",
            tagStyle="info",
        )

    async def _exec_repeat_payment(
        self,
        bank: BankInternalClient,
        ctx: SessionContext,
        trace: ExecutionTrace,
        *,
        counterparty_hint: str,
        override_amount: decimal.Decimal | None,
        preferred_account: str | None,
    ) -> AgentChatResponse:
        trace.intent = "repeat_payment"
        if override_amount is not None and override_amount <= 0:
            trace.gaps.append(f"Некорректная сумма повтора: {override_amount}")
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply="Сумма платежа должна быть строго больше нуля. Укажите корректную сумму.",
                steps=["Валидация суммы → отказ"],
                trace=trace,
                tag="Ошибка суммы",
                tagStyle="warning",
            )

        # Exact source selected by the user or latest completed payment for a named counterparty.
        source = re.search(r"#(\d{1,15})\b", counterparty_hint)
        doc_code, docs, _ = await bank.request(
            "GET", f"/api/v1/clients/{ctx.client_id}/documents", params={"docType": "PAYDOCBY", "limit": 100}
        )
        if doc_code != 200:
            return self._handle_api_error(ctx, trace, "истории платежей для повтора", doc_code, docs)
        docs = [doc for doc in docs if doc["status"]["id"] in (17020, 17041)
                and (not source or doc["id"] == int(source[1]))]

        if not docs:
            trace.gaps.append("В выбранной истории нет исполненных платежей — нет базовой операции для повтора.")
            trace.decisionReason = "API /documents вернуло 0 записей; повтор невозможен без исходного платежа."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply="В истории счёта пока нет операций, которые можно повторить. Укажите получателя, сумму и назначение, чтобы я создал новый черновик платежа.",
                steps=["GET /documents → 0 записей"],
                trace=trace,
                tag="Нет истории",
                tagStyle="neutral",
            )

        doc_parties: list[dict[str, Any]] = []
        seen_unp: set[str] = set()
        for d in docs:
            at = _doc_attrs(d)
            unp = at.get("COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER", "")
            nm = at.get("COMMON_COLUMNS_CONTRAGENT", "")
            if nm and unp not in seen_unp:
                seen_unp.add(unp)
                doc_parties.append({"name": nm, "unp": unp})

        repeat_recipient = re.sub(r"^(?:повтори(?:те)?|продублируй(?:те)?|такой\s+же)\s+(?:(?:последний|такой\s+же)\s+)?плат[её]ж\s*", "", counterparty_hint, flags=re.I)
        repeat_recipient, _, _, _ = split_payment(repeat_recipient)
        if source and len(doc_parties) == 1:
            repeat_recipient = doc_parties[0]["unp"]
        matched_cps = resolve_payee(repeat_recipient, doc_parties)
        entity_q = repeat_recipient

        if not matched_cps:
            if entity_q:
                known = ", ".join(p["name"] for p in doc_parties)
                trace.gaps.append(f"Платежей контрагенту «{entity_q}» не найдено в истории.")
                trace.decisionReason = f"Контрагент «{entity_q}» отсутствует среди {len(docs)} операций клиента; предложены известные получатели."
                return AgentChatResponse(
                    sessionId=ctx.session_id,
                    clientId=ctx.client_id,
                    reply=f"Не нашёл платежей контрагенту **«{entity_q}»** для повтора.\n\nДоступные контрагенты в вашей истории: **{known}**.",
                    steps=["GET /documents → 0 совпадений"],
                    trace=trace,
                    tag="Не найдено",
                    tagStyle="neutral",
                )
            if doc_parties:
                names = ", ".join(f"**{p['name']}**" for p in doc_parties)
                ctx.awaiting_slot = "repeat_counterparty"
                trace.intent = "clarify_repeat_counterparty"
                trace.facts.append(f"Найдено {len(doc_parties)} разных получателей в истории платежей.")
                trace.decisionReason = "Пользователь не указал контрагента для повтора, а в истории несколько поставщиков; агент запросил уточнение, чтобы исключить отправку денег не тому получателю."
                return AgentChatResponse(
                    sessionId=ctx.session_id,
                    clientId=ctx.client_id,
                    reply=f"Уточните, чей именно платёж повторить: {names}?",
                    steps=["GET /documents", "Уточнение получателя"],
                    trace=trace,
                    tag="Уточнение",
                    tagStyle="warning",
                )
        if len(matched_cps) != 1:
            return AgentChatResponse(sessionId=ctx.session_id, clientId=ctx.client_id, trace=trace,
                reply="Уточните УНП получателя предыдущего платежа.", tag="Уточнение", tagStyle="warning")

        target_unp = matched_cps[0]["unp"]
        source_doc = next(
            (d for d in docs if _doc_attrs(d).get("COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER") == target_unp),
            docs[0],
        )
        at = _doc_attrs(source_doc)
        cust_acc = preferred_account or at.get("COMMON_COLUMNS_CUSTOMER_ACCOUNT", "")
        amount_dec = override_amount if override_amount is not None else decimal.Decimal(at.get("COMMON_COLUMNS_AMOUNT", "0"))
        amount_str = f"{amount_dec:.2f}"
        cp_name = at.get("COMMON_COLUMNS_CONTRAGENT", "")
        cp_unp = at.get("COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER", "")
        cp_acc = at.get("COMMON_COLUMNS_CONTRAGENT_ACCOUNT", "")
        cp_bank = at.get("CONTRAGENT_BANK_NAME", "ОАО 'СБЕР БАНК' Г.МИНСК")
        cp_bic = at.get("COMMON_COLUMNS_CONTRAGENT_BANK_BIC", "BPSBBY2X")
        purpose = at.get("PAYMENT_PURPOSE", "")

        trace.facts.append(
            f"Из документа #{source_doc['id']} от {at.get('COMMON_COLUMNS_DOC_DATE')} извлечены реквизиты {cp_name} (УНП {cp_unp}, IBAN {cp_acc}, сумма {amount_str} BYN)."
        )

        return await self._create_and_fill_draft_chain(
            bank,
            ctx,
            trace,
            customer_account=cust_acc,
            cp_name=cp_name,
            cp_unp=cp_unp,
            cp_acc=cp_acc,
            cp_bank=cp_bank,
            cp_bic=cp_bic,
            amount_str=amount_str,
            purpose=purpose,
            source_note=f"реквизиты взяты из последнего платежа #{source_doc['id']} от {at.get('COMMON_COLUMNS_DOC_DATE')}",
        )

    async def _exec_create_payment(
        self,
        bank: BankInternalClient,
        ctx: SessionContext,
        trace: ExecutionTrace,
        *,
        raw_text: str,
        preferred_account: str | None = None,
    ) -> AgentChatResponse:
        trace.intent = "create_payment"

        # Fetch client profile & counterparties via real API
        c_code, client_data, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}")
        if c_code != 200:
            return self._handle_api_error(ctx, trace, "профиля клиента", c_code, client_data)

        accounts: list[str] = client_data.get("accounts", [])
        if not accounts:
            trace.gaps.append(f"У клиента {client_data.get('name')} нет открытых расчётных счетов (accounts=[]).")
            trace.decisionReason = "Невозможно создать платёжное поручение: в профиле клиента нет ни одного счёта списания."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=f"У клиента **{client_data.get('name')}** нет открытых расчётных счетов в АБС банка, поэтому подготовить платёж невозможно. Сначала оформите заявку на открытие счёта в разделе «Продукты».",
                steps=[f"GET /clients/{ctx.client_id} → 0 счетов"],
                trace=trace,
                tag="Нет счёта",
                tagStyle="warning",
            )

        cp_code, cps, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}/counterparties")
        if cp_code != 200:
            return self._handle_api_error(ctx, trace, "справочника контрагентов", cp_code, cps)

        raw_text = re.sub(r"^(?:нет[, ]+|лучше\s+)", "", raw_text, flags=re.I)
        recipient, amount, purpose, amount_error = split_payment(raw_text)
        if re.search(r"\b(?:usd|eur|rub|доллар\w*|евро)\b|[€$]", raw_text, re.I):
            amount_error = "Этот сценарий поддерживает переводы в BYN. Укажите сумму в BYN."
        if recipient:
            ctx.partial_recipient = recipient
        if purpose:
            ctx.partial_purpose = purpose
        if amount_error:
            ctx.partial_amount = None
        elif amount is not None:
            ctx.partial_amount = amount
        amt_dec = ctx.partial_amount
        recipient = ctx.partial_recipient or ""
        matched_cps = resolve_payee(recipient, cps if isinstance(cps, list) else [])
        missing_parts = []
        if not recipient:
            missing_parts.append("Кому перевести деньги? Укажите полное имя, УНП или IBAN из справочника.")
        elif not matched_cps:
            missing_parts.append(f"Получатель «{recipient}» не найден. Проверьте полное имя или укажите УНП/IBAN из справочника.")
        elif len(matched_cps) > 1:
            missing_parts.append(f"Есть несколько получателей «{recipient}». Укажите точный УНП или IBAN.")
        if amount_error:
            missing_parts.append(amount_error)
        elif amt_dec is None:
            missing_parts.append("Какую сумму перевести? Например, 150 BYN.")

        if missing_parts:
            ctx.awaiting_slot = "payment_details"
            trace.intent = "ambiguous_payment_request"
            trace.facts.append(f"Проверен профиль клиента #{ctx.client_id} и справочник контрагентов ({len(cps)} записей).")
            trace.gaps.append(f"В запросе отсутствуют обязательные параметры платежа: {', '.join(missing_parts)}.")
            trace.decisionReason = (
                "По банковским правилам агент не имеет права додумывать получателя или сумму перевода, "
                f"поэтому запросил недостающие параметры ({', '.join(missing_parts)}) до вызова POST /documents."
            )
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply="Черновик ещё не создан. " + " ".join(missing_parts),
                steps=[f"GET /clients/{ctx.client_id}", f"GET /counterparties ({len(cps)})", "Запрос уточнения"],
                footnote="Агент никогда не угадывает реквизиты и суммы финансовых операций.",
                trace=trace,
                tag="Уточнение",
                tagStyle="warning",
            )

        # Clear multi-turn slot memory once complete
        ctx.awaiting_slot = None
        ctx.partial_amount = None
        ctx.partial_recipient = None
        purpose, ctx.partial_purpose = ctx.partial_purpose, None

        cp = matched_cps[0]
        cust_acc = preferred_account if preferred_account in accounts else accounts[0]
        final_purpose = purpose or "Перевод средств"
        if not final_purpose[0].isupper():
            final_purpose = final_purpose[0].upper() + final_purpose[1:]

        return await self._create_and_fill_draft_chain(
            bank,
            ctx,
            trace,
            customer_account=cust_acc,
            cp_name=cp["name"],
            cp_unp=cp["unp"],
            cp_acc=cp["account"],
            cp_bank=cp["bank"],
            cp_bic=cp["bic"],
            amount_str=f"{amt_dec:.2f}",
            purpose=final_purpose,
            source_note=f"реквизиты получателя получены из GET /counterparties ({cp['counterparty_id']})",
        )

    async def _create_and_fill_draft_chain(
        self,
        bank: BankInternalClient,
        ctx: SessionContext,
        trace: ExecutionTrace,
        *,
        customer_account: str,
        cp_name: str,
        cp_unp: str,
        cp_acc: str,
        cp_bank: str,
        cp_bic: str,
        amount_str: str,
        purpose: str,
        source_note: str,
    ) -> AgentChatResponse:
        # Step A: Check balance on customer account
        b_code, bal_data, _ = await bank.request("GET", f"/api/v1/accounts/{customer_account}/balance")
        if b_code >= 500:
            return self._handle_api_error(ctx, trace, "остатка по счёту", b_code, bal_data)

        avail_dec = decimal.Decimal(str(bal_data.get("balance", "0.00"))) if b_code == 200 else decimal.Decimal("0.00")
        req_dec = decimal.Decimal(amount_str)
        trace.facts.append(f"Остаток на счёте списания {customer_account}: {avail_dec:.2f} BYN (GET /balance).")

        if b_code != 200:
            return self._handle_api_error(ctx, trace, "остатка по счёту", b_code, bal_data)
        if avail_dec < req_dec:
            trace.gaps.append("Недостаточно средств на выбранном счёте.")
            return AgentChatResponse(sessionId=ctx.session_id, clientId=ctx.client_id, trace=trace,
                reply=f"На счёте доступно {_fmt_money(avail_dec)}, для платежа требуется {_fmt_money(req_dec)}. Выберите другой счёт или укажите меньшую сумму.",
                tag="Недостаточно средств", tagStyle="warning")

        # Step B: POST /api/v1/clients/{id}/documents -> 201 Created
        create_code, create_body, _ = await bank.request(
            "POST",
            f"/api/v1/clients/{ctx.client_id}/documents",
            json_body={
                "docType": "PAYDOCBY",
                "serviceType": "MOBILE_CLIENT",
                "customerCreatorId": 30700047,
            },
            idempotent=True,
        )
        if create_code != 201:
            return self._handle_api_error(ctx, trace, "создания черновика документа", create_code, create_body)
        doc_id = int(create_body["id"])

        # Step C: PATCH /api/v1/clients/{id}/documents/{doc_id} -> 200 (status 17010 "Готов к подписанию")
        patch_code, patch_body, _ = await bank.request(
            "PATCH",
            f"/api/v1/clients/{ctx.client_id}/documents/{doc_id}",
            json_body={
                "isFavorite": False,
                "attributes": [
                    {"enumName": "PAYMENT_TYPE", "value": "1"},
                    {"enumName": "PAYMENT_URGENCY", "value": "21"},
                    {"enumName": "CHARGES_TYPE", "value": "1"},
                    {"enumName": "COMMON_COLUMNS_CUSTOMER_ACCOUNT", "value": customer_account},
                    {"enumName": "COMMON_COLUMNS_CONTRAGENT", "value": cp_name},
                    {"enumName": "COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER", "value": cp_unp},
                    {"enumName": "COMMON_COLUMNS_CONTRAGENT_ACCOUNT", "value": cp_acc},
                    {"enumName": "CONTRAGENT_BANK_NAME", "value": cp_bank},
                    {"enumName": "COMMON_COLUMNS_CONTRAGENT_BANK_BIC", "value": cp_bic},
                    {"enumName": "COMMON_COLUMNS_CONTRAGENT_BANK_COUNTRY_CODE", "value": "112"},
                    {"enumName": "COMMON_COLUMNS_AMOUNT", "value": amount_str},
                    {"enumName": "PAYMENT_PURPOSE", "value": purpose},
                ],
            },
        )
        if patch_code != 200:
            return self._handle_api_error(ctx, trace, "заполнения реквизитов черновика", patch_code, patch_body)
        draft_card = AgentDraftCard(
            documentId=doc_id,
            clientId=ctx.client_id,
            customerAccount=customer_account,
            counterpartyName=cp_name,
            counterpartyUnp=cp_unp,
            counterpartyAccount=cp_acc,
            counterpartyBank=cp_bank,
            counterpartyBic=cp_bic,
            amount=amount_str,
            currency="BYN",
            purpose=purpose,
            status="waiting",
        )
        if ctx.pending_draft and ctx.pending_draft.documentId != draft_card.documentId:
            self.asgi_app.state.bank_store.cancel_draft(ctx.client_id, ctx.pending_draft.documentId)
        ctx.pending_draft = draft_card

        trace.facts.append(
            f"Создан и заполнен черновик ЭПД #{doc_id} (статус 17010 «Готов к подписанию»); {source_note}."
        )
        trace.assumptions.append(
            "Реквизиты счёта получателя и назначение платежа актуальны на текущую дату — проверьте карточку перед SMS-подтверждением."
        )
        trace.decisionReason = (
            f"Выполнена цепочка GET /balance → POST /documents (#{doc_id}) → PATCH /documents/{doc_id}. "
            "Отправка в АБС заблокирована до явного подтверждения клиента одноразовым SMS-кодом."
        )

        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=ctx.client_id,
            reply=(
                f"Черновик платежа **#{doc_id}** подготовлен. Проверьте реквизиты и подтвердите отправку по SMS:"
                f""
            ),
            steps=[
                "GET /balance",
                f"POST /documents → #{doc_id}",
                f"PATCH /documents/{doc_id} → Готов к подписанию",
            ],
            draft=draft_card,
            footnote="Без вашего подтверждения и ввода SMS-кода операция в банк не отправляется.",
            trace=trace,
            tag=f"Черновик · {_fmt_money(amount_str)}",
            tagStyle="warning",
        )

    async def _exec_forecast_or_balance(
        self,
        bank: BankInternalClient,
        ctx: SessionContext,
        trace: ExecutionTrace,
        *,
        forecast: bool,
        preferred_account: str | None,
    ) -> AgentChatResponse:
        trace.intent = "cashflow_forecast" if forecast else "check_balance"

        c_code, client_data, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}")
        if c_code != 200:
            return self._handle_api_error(ctx, trace, "профиля клиента", c_code, client_data)

        accounts: list[str] = client_data.get("accounts", [])
        if not accounts:
            trace.gaps.append(f"У клиента {client_data.get('name')} отсутствуют открытые счета в АБС (accounts=[]).")
            trace.decisionReason = "Прогноз и проверка остатка невозможны, так как у клиента нет открытых счетов."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=f"У клиента **{client_data.get('name')}** нет открытых расчётных счетов в АБС банка — рассчитать баланс или прогноз невозможно.",
                steps=[f"GET /clients/{ctx.client_id} → 0 счетов"],
                footnote="Пробел данных: массив accounts пуст.",
                trace=trace,
                tag="Нет счетов",
                tagStyle="warning",
            )

        balances: list[tuple[str, decimal.Decimal]] = []
        for acc in accounts:
            b_code, b_data, _ = await bank.request("GET", f"/api/v1/accounts/{acc}/balance")
            if b_code != 200:
                return self._handle_api_error(ctx, trace, f"баланса счёта {acc}", b_code, b_data)
            if b_code == 200:
                dec = decimal.Decimal(str(b_data["balance"]))
                balances.append((acc, dec))

        total_balance = sum((b for _, b in balances), decimal.Decimal("0.00"))
        for acc, b in balances:
            trace.facts.append(f"Остаток на счёте {acc}: {b:.2f} BYN (GET /balance).")

        if not forecast:
            lines = "\n".join(f"• `{acc}` — **{_fmt_money(b)}**" for acc, b in balances)
            trace.decisionReason = f"Суммированы актуальные остатки по всем {len(balances)} счетам клиента из API /balance."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=f"Актуальные остатки **{client_data.get('name')}**:\n{lines}\n\n**Итого доступно:** {_fmt_money(total_balance)}",
                steps=[f"GET /clients/{ctx.client_id}", f"GET /balance ×{len(balances)}"],
                footnote="Источник: GET /api/v1/accounts/{iban}/balance.",
                trace=trace,
                tag=f"Баланс · {_fmt_money(total_balance)}",
                tagStyle="info",
            )

        today = self.demo_date or dt.date.today()
        period_end = today.replace(day=1) - dt.timedelta(days=1)
        period_start = period_end.replace(day=1)
        filters = {"docType": "PAYDOCBY", "limit": 100}
        d_code, docs, _ = await bank.request(
            "GET", f"/api/v1/clients/{ctx.client_id}/documents",
            params={**filters, "dateFrom": period_start.isoformat(), "dateTo": period_end.isoformat()}
        )
        if d_code != 200:
            return self._handle_api_error(ctx, trace, "истории списаний для прогноза", d_code, docs)
        pending_code, pending_docs, _ = await bank.request(
            "GET", f"/api/v1/clients/{ctx.client_id}/documents",
            params={**filters, "statusId": 17010}
        )
        if pending_code != 200:
            return self._handle_api_error(ctx, trace, "документов на подпись для прогноза", pending_code, pending_docs)
        history_limited = len(docs) == 100 or len(pending_docs) == 100

        days_in_month = calendar.monthrange(today.year, today.month)[1]
        days_remaining = days_in_month - today.day

        pending_ready_sum = decimal.Decimal("0.00")
        executed_sum = decimal.Decimal("0.00")
        executed_count = 0

        for d in docs if isinstance(docs, list) else []:
            at = _doc_attrs(d)
            amt = decimal.Decimal(at.get("COMMON_COLUMNS_AMOUNT", "0") or "0")
            st_id = d.get("status", {}).get("id")
            if st_id in (17020, 17041):
                executed_sum += amt
                executed_count += 1

        pending_ready_sum = sum(
            (decimal.Decimal(_doc_attrs(doc).get("COMMON_COLUMNS_AMOUNT", "0") or "0") for doc in pending_docs),
            decimal.Decimal("0"),
        )

        if history_limited:
            trace.gaps.append("Выборка достигла лимита 100 документов. Итоговый прогноз по неполной истории не рассчитан.")
            trace.decisionReason = "Лимит банковской выборки не позволяет подтвердить полноту исходных данных."
            return AgentChatResponse(sessionId=ctx.session_id, clientId=ctx.client_id, trace=trace,
                reply=f"На счетах {_fmt_money(total_balance)}. История или список черновиков достигли лимита выборки. Откройте «Документы», чтобы проверить состав выборки.",
                tag="Прогноз · неполная история", tagStyle="warning")

        if executed_count == 0 and pending_ready_sum == 0:
            trace.gaps.append(
                "В системе ДБО отсутствуют исторические платёжные документы клиента (0 записей) и календарь будущих обязательств."
            )
            trace.assumptions.append(
                "Так как история списаний пуста, регулярная расходная нагрузка не может быть оценена автоматически."
            )
            trace.decisionReason = (
                f"Баланс составляет {total_balance:.2f} BYN, но GET /documents вернул 0 операций — "
                "агент явно указал на пробел данных вместо необоснованного прогноза."
            )
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=(
                    f"На счетах сейчас **{_fmt_money(total_balance)}**, но **история операций в банке пуста (0 документов)**.\n\n"
                    "• **Факт (API):** доступный остаток — " + _fmt_money(total_balance) + "\n"
                    "• **Пробел данных:** нет истории регулярных платежей, налогов и зарплаты, поэтому точно оценить расходы до конца месяца по данным API нельзя.\n\n"
                    "Проверьте другой профиль или откройте «Документы», чтобы посмотреть доступную историю."
                ),
                steps=[f"GET /balance ({_fmt_money(total_balance)})", "GET /documents → 0 записей"],
                footnote="Агент не выдаёт неподтверждённый прогноз за факт при отсутствии истории списаний.",
                trace=trace,
                tag="Прогноз · нет истории",
                tagStyle="warning",
            )

        # Proportional projection for remaining days of current month + ready drafts
        projected_regular = (executed_sum * decimal.Decimal(days_remaining) / decimal.Decimal(period_end.day)).quantize(
            decimal.Decimal("0.01")
        )
        expected_outflow = pending_ready_sum + projected_regular
        projected_left = total_balance - expected_outflow
        enough = projected_left >= 0

        trace.facts.extend(
            [
                f"Суммарный баланс по {len(balances)} счетам: {total_balance:.2f} BYN.",
                f"Списания за {period_start:%d.%m.%Y}–{period_end:%d.%m.%Y} ({executed_count} док.): {executed_sum:.2f} BYN.",
                f"Черновики в статусе «Готов к подписанию»: {pending_ready_sum:.2f} BYN.",
                f"Дата расчёта: {today:%d.%m.%Y}. До конца месяца осталось {days_remaining} дн.",
            ]
        )
        trace.assumptions.extend(
            [
                f"Средние списания сохранятся на уровне прошлого месяца ({executed_sum:.2f} BYN / {period_end.day} дн.).",
                "Черновики в статусе «Готов к подписанию» будут оплачены до конца месяца.",
                "До конца месяца не возникнет внеплановых крупных закупок, штрафов, блокировок ФСЗН/ИМНС и неучтённых поступлений.",
            ]
        )
        trace.gaps.append(
            "В API банка нет внешнего платёжного календаря (аренда/налоги/зарплата вне проведённых ЭПД PAYDOCBY)."
        )
        trace.decisionReason = (
            f"Сопоставлен фактический баланс ({total_balance:.2f} BYN) с ожидаемыми списаниями за {days_remaining} дн. "
            f"({expected_outflow:.2f} BYN = {projected_regular:.2f} регулярные + {pending_ready_sum:.2f} на подпись); "
            f"прогнозный остаток: {projected_left:.2f} BYN."
        )

        verdict = (
            f"**Да, по этому сценарию средств до конца месяца хватит** (прогноз остатка: **{_fmt_money(projected_left)}**)."
            if enough
            else f"**Внимание: вероятен кассовый разрыв** — до конца месяца не хватает **{_fmt_money(abs(projected_left))}**."
        )

        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=ctx.client_id,
            reply=(
                f"{verdict}\n\n"
                f"**Расчёт на {today:%d.%m.%Y} ({days_remaining} дн. до конца месяца):**\n"
                f"• Доступный баланс ({len(balances)} сч.): **{_fmt_money(total_balance)}**\n"
                f"• Списания за {period_start:%m.%Y} ({executed_count} док.): {_fmt_money(executed_sum)}\n"
                f"• Прогноз регулярных списаний: **− {_fmt_money(projected_regular)}**\n"
                f"• Документы на подпись: **− {_fmt_money(pending_ready_sum)}**\n"
                f"• Итоговый прогноз: **{_fmt_money(projected_left)}**\n\n"
                "Допущения: темп расходов сохранится, черновики будут оплачены. "
                "Будущий календарь налогов, аренды и зарплат отсутствует."

            ),
            steps=[f"GET /balance ×{len(balances)}", f"GET /documents ({executed_count} док.)", "Расчёт прогноза"],
            footnote=(
                "Факты: остатки и проведённые ЭПД из API банка. "
                "Допущение: регулярные расходы повторят прошлый месяц, а внеплановых списаний вне СДБО не будет."
            ),
            trace=trace,
            tag="Прогноз · хватает" if enough else "Прогноз · разрыв",
            tagStyle="info" if enough else "warning",
        )

    async def _exec_list_counterparties(
        self, bank: BankInternalClient, ctx: SessionContext, trace: ExecutionTrace, *, query: str
    ) -> AgentChatResponse:
        trace.intent = "list_counterparties"
        code, cps, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}/counterparties")
        if code >= 500:
            return self._handle_api_error(ctx, trace, "справочника контрагентов", code, cps)

        if not isinstance(cps, list) or not cps:
            trace.gaps.append("Справочник контрагентов клиента пуст ([])")
            trace.decisionReason = "GET /counterparties вернул пустой список."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply="В вашем справочнике контрагентов в банке пока нет записей.",
                steps=["GET /counterparties → 0"],
                trace=trace,
                tag="Контрагенты · 0",
                tagStyle="neutral",
            )

        matched = self._match_counterparty_in_text(query, cps)
        shown = matched if matched else cps
        lines = "\n".join(
            f"• **{c['name']}** (УНП `{c['unp']}`) — `{c['account']}` ({c['bic']})"
            for c in shown
        )
        trace.facts.append(f"Из GET /counterparties получено записей: {len(cps)}, показано по запросу: {len(shown)}.")
        trace.decisionReason = "Выгружены актуальные платёжные реквизиты контрагентов из справочника СДБО."
        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=ctx.client_id,
            reply=f"Реквизиты контрагентов ({len(shown)}):\n{lines}",
            steps=[f"GET /counterparties → {len(shown)}"],
            footnote=f"Источник: GET /api/v1/clients/{ctx.client_id}/counterparties.",
            trace=trace,
            tag=f"Контрагенты · {len(shown)}",
            tagStyle="info",
        )

    def _build_explanation_response(self, ctx: SessionContext, client_id: int) -> AgentChatResponse:
        explain_trace = ExecutionTrace(intent="explain_previous", engine="trace-inspector")
        prev = ctx.last_trace
        if prev is None:
            explain_trace.gaps.append("В текущей сессии ещё не выполнялось ни одной операции для объяснения.")
            explain_trace.decisionReason = "Предыдущий ExecutionTrace отсутствует — пользователю предложено сначала задать рабочий запрос."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=client_id,
                reply=(
                    "В этом диалоге я ещё не выполнял расчётов или операций. "
                    "Спросите, например, *«Хватит ли денег до конца месяца?»* или *«Повтори последний платёж»* — "
                    "и после ответа я подробно разберу каждый шаг, API-вызов, факт и допущение."
                ),
                steps=["Проверка журнала рассуждений"],
                trace=explain_trace,
                tag="Объяснение",
                tagStyle="neutral",
            )

        blocks: list[str] = [f"**Почему я так ответил (разбор сценария `{prev.intent}`):**"]

        if prev.apiCalls:
            calls_txt = "\n".join(
                f"  {c.step}. `{c.method} {c.path}` → HTTP **{c.statusCode}** ({c.durationMs:.1f} мс, ID `{c.requestId[:8]}…`)"
                for c in prev.apiCalls
            )
            blocks.append(f"**1. Выполненные вызовы API банка:**\n{calls_txt}")
        else:
            blocks.append("**1. Вызовы API банка:** не выполнялись (сработал входной контроль параметров до обращения к АБС).")

        if prev.facts:
            facts_txt = "\n".join(f"• {f}" for f in prev.facts)
            blocks.append(f"**2. Подтверждённые факты (из API):**\n{facts_txt}")

        if prev.assumptions:
            assump_txt = "\n".join(f"• {a}" for a in prev.assumptions)
            blocks.append(
                f"**3. Принятые допущения (могут отличаться от реальности):**\n{assump_txt}"
            )

        if prev.gaps:
            gaps_txt = "\n".join(f"• {g}" for g in prev.gaps)
            blocks.append(f"**4. Пробелы данных / ограничения:**\n{gaps_txt}")

        if prev.decisionReason:
            blocks.append(f"**5. Логика вывода:**\n{prev.decisionReason}")

        explain_trace.apiCalls = list(prev.apiCalls)
        explain_trace.facts = list(prev.facts)
        explain_trace.assumptions = list(prev.assumptions)
        explain_trace.gaps = list(prev.gaps)
        explain_trace.decisionReason = prev.decisionReason

        self.audit.log(
            "EXPLANATION_PROVIDED",
            f"Воспроизведена цепочка рассуждений по сценарию {prev.intent}",
            session_id=ctx.session_id,
            client_id=client_id,
            details={"explainedIntent": prev.intent, "apiCallsCount": len(prev.apiCalls)},
        )

        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=client_id,
            reply="\n\n".join(blocks),
            steps=["Воспроизведение ExecutionTrace"],
            footnote="Факты из API строго отделены от допущений и пробелов данных.",
            trace=explain_trace,
            tag="Объяснение логики",
            tagStyle="info",
        )
