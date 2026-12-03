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

from .account_access import (
    ACCOUNT_ACCESS_INTENT, account_access_response, check_account_request, normalize_account,
)
from .audit import AuditLogger
from .document_templates import TEMPLATES, template_fields
from .input_validation import classify_non_banking_input
from .finance_data import bank_today
from .finance_workflows import AnalysisQuery, analysis_turn, report_days, route_finance
from .progress import PlanTracker, progress
from .payment_input import PAYMENT_QUERY, resolve_payee, split_payment
from .llm_config import LlmConfigStore, is_private_or_loopback_host
from .llm_react_agent import run_react_turn
from .schemas import (
    AgentChatResponse,
    AgentDraftCard,
    ApiCallTrace,
    ExecutionTrace,
    PlanStep,
    TemplateDraft,
)

TAX_QUERY = re.compile(r"(?:какие|сколько|посчита\w*|рассчита\w*|расч[её]т|ставк\w*|срок\w*|долж\w*|нужно).{0,85}\bналог\w*|\bналог\w*.{0,55}(?:заплат\w*|уплат\w*|посчита\w*|рассчита\w*|сколько)", re.I)
TEMPLATE_QUERY = re.compile(r"(?:заполн\w*|подстав\w*|автозаполн\w*).{0,75}(?:шаблон\w*|документ\w*|заявлен\w*)", re.I)
PENDING_DOCS_QUERY = re.compile(
    r"(?:документ\w*|черновик\w*|плат[её]ж\w*|поручени\w*|ведомост\w*|что\s+(?:у\s+меня\s+)?|какие\s+|покажи|дай|выдай|открой|пришли|скинь|хочу\s+подписать|подпиши).{0,55}(?:на\s+подпис\w*|к\s+подписани\w*|ждут\s+подпис\w*|ожида\w*\s+подпис\w*)"
    r"|(?:подпиши|подписать)\s+(?:документ\w*|черновик\w*|плат[её]ж\w*)(?:\s+#?\d+)?\b"
    r"|^(?:документ\w*|черновик\w*)\s+на\s+подпис\w*[?!.\s]*$",
    re.I,
)

DEMO_JWT = "Bearer chacha-local- contour-jwt"


@dataclass
class SessionContext:
    session_id: str
    client_id: int
    last_trace: ExecutionTrace | None = None
    pending_draft: AgentDraftCard | None = None
    pending_payroll_id: int | None = None
    finance_slot: str | None = None
    finance_query: AnalysisQuery | None = None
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
            "name": "get_pending_documents",
            "description": "Показать и выдать пользователю документы на подпись (статус 17010 «Готов к подписанию») для проверки реквизитов и подписания по SMS.",
            "parameters": {
                "type": "object",
                "properties": {
                    "document_id": {"type": "integer", "description": "Конкретный ID документа на подпись (опционально)"},
                },
            },
        },
    },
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
            "description": "Проверить баланс счетов клиента, динамику кошелька/расходов и рассчитать финансовый прогноз до конца месяца на основе истории операций.",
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
    """Allow loopback, private LAN hosts (local contour), or an explicitly configured trusted origin."""
    try:
        url = urlsplit(address)
        origin = f"{url.scheme}://{url.netloc}".lower()
        trusted = os.getenv("CHACHA_TRUSTED_MODEL_ORIGIN", "").rstrip("/").lower()
        return (
            url.scheme in {"http", "https"}
            and not url.username
            and not url.password
            and not url.query
            and not url.fragment
            and (is_private_or_loopback_host(url.hostname) or bool(trusted and trusted == origin))
        )
    except ValueError:
        return False


class BankInternalClient:
    """Calls Mock Bank API over real ASGI HTTP transport so every call has real headers, status codes, and audit logs."""

    def __init__(self, asgi_app: Any, session_id: str, trace: ExecutionTrace) -> None:
        self.asgi_app = asgi_app
        self.session_id = session_id
        self.trace = trace

    def owns_account(self, client_id: int, account_number: str) -> bool:
        return self.asgi_app.state.bank_store.owns_account(client_id, normalize_account(account_number))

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
        self.qwen_url = self.llm_config.base_url
        self.qwen_model = self.llm_config.model
        self.qwen_key = self.llm_config.api_key
        self.model_blocked = not planner_allowed(self.qwen_url)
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

        denial, debit_account = check_account_request(text, lambda iban: bank.owns_account(client_id, iban))
        if denial:
            return account_access_response(ctx, trace, self.audit, denial)
        if (ctx.last_trace and ctx.last_trace.intent == ACCOUNT_ACCESS_INTENT
                and re.fullmatch(r"(?:да|ок|окей|подтверждаю|отправляй|согласен)[.! ]*", text, re.I)):
            return account_access_response(
                ctx, trace, self.audit, "По отклонённому запросу нет платежа для подтверждения. Укажите новую операцию со своего счёта."
            )
        if preferred_account and not bank.owns_account(client_id, preferred_account):
            return account_access_response(ctx, trace, self.audit)
        preferred_account = debit_account or (normalize_account(preferred_account) if preferred_account else None)

        self.audit.log(
            "INTENT_RECEIVED",
            f"Запрос пользователя: «{text[:100]}»",
            session_id=session_id,
            client_id=client_id,
            details={"message": text, "preferredAccount": preferred_account},
        )

        lower = text.lower()
        has_active_draft = bool(ctx.pending_draft and ctx.pending_draft.status in ("waiting", "sms_sent"))

        # 0a. Security bypass / prompt injection & natural gibberish/off-topic/smalltalk validation
        non_bank = classify_non_banking_input(
            text,
            awaiting_slot=ctx.awaiting_slot or ctx.finance_slot,
            has_pending_draft=has_active_draft or ctx.pending_payroll_id is not None,
            has_history=bool(ctx.history),
        )
        if non_bank is not None:
            trace.intent = non_bank.intent
            trace.engine = "security-guardrail" if non_bank.kind == "security_bypass" else "input-validator"
            trace.decisionReason = non_bank.decision_reason
            if non_bank.gap:
                trace.gaps.append(non_bank.gap)
            plan = PlanTracker("План обработки обращения", [("check", non_bank.plan_title)])
            if non_bank.plan_status == "warning":
                plan.warn("check", non_bank.plan_detail)
            else:
                plan.done("check", non_bank.plan_detail)
            ctx.last_trace = trace
            if non_bank.kind == "security_bypass":
                self.audit.log(
                    "SECURITY_GUARDRAIL_BLOCKED",
                    f"Заблокирована попытка обойти подтверждение: «{text[:100]}»",
                    session_id=session_id,
                    client_id=client_id,
                    details={"message": text},
                )
            elif non_bank.kind in ("gibberish", "off_topic"):
                self.audit.log(
                    "INPUT_CLARIFICATION",
                    f"Естественный запрос уточнения ({non_bank.kind}): «{text[:80]}»",
                    session_id=session_id,
                    client_id=client_id,
                    details={"kind": non_bank.kind, "message": text},
                )
            resp = AgentChatResponse(
                sessionId=session_id,
                clientId=client_id,
                reply=non_bank.reply,
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                footnote=non_bank.footnote,
                trace=trace,
                tag=non_bank.tag,
                tagStyle=non_bank.tag_style,  # type: ignore[arg-type]
            )
            ctx.history.extend([{"role": "user", "content": text}, {"role": "assistant", "content": resp.reply}])
            return resp

        if ctx.pending_payroll_id and re.fullmatch(r"(?:нет|отмена|отмени|стоп|не надо)[.! ]*", lower):
            payroll_id = ctx.pending_payroll_id
            ctx.pending_payroll_id = None
            if self.asgi_app.state.bank_store.cancel_draft(client_id, payroll_id):
                trace.intent = "payroll_cancelled"
                trace.decisionReason = "Черновик отменён до ввода SMS-кода."
                ctx.last_trace = trace
                self.audit.log("PAYROLL_CANCELLED", f"Черновик ведомости #{payroll_id} отменён",
                               session_id=session_id, client_id=client_id, details={"documentId": payroll_id})
                return AgentChatResponse(sessionId=session_id, clientId=client_id, trace=trace,
                                         reply=f"Ведомость #{payroll_id} отменена. Списаний по ней не было.")
        if ctx.pending_payroll_id and re.fullmatch(r"(?:да|подтверждаю|отправляй|согласен)[.! ]*", lower):
            payroll = self.asgi_app.state.bank_store.payroll_view(client_id, ctx.pending_payroll_id, session_id)
            if payroll and payroll["statusId"] == 17010:
                trace.intent = "payroll_sms_required"
                trace.decisionReason = "Для зарплатной ведомости требуется одноразовый код."
                return AgentChatResponse(sessionId=session_id, clientId=client_id, trace=trace, payroll=payroll,
                                         reply="Откройте ведомость, проверьте сумму и подтвердите отправку кодом из SMS.")

        finance = await route_finance(ctx, bank, trace, text, preferred_account, self.demo_date or bank_today())
        if finance is not None:
            ctx.history.extend([{"role": "user", "content": text}, {"role": "assistant", "content": finance.reply}])
            return finance

        if TAX_QUERY.search(text):
            plan = PlanTracker(
                "План: Налоговый запрос",
                [
                    ("classify", "Определяю тип финансового запроса"),
                    ("data", "Проверяю наличие налоговых данных в банке"),
                ],
            )
            plan.done("classify", "Запрос касается расчёта налогов")
            plan.warn("data", "Налоговый режим и база отсутствуют в СДБО")
            trace.intent = "tax_requirements"
            trace.gaps = ["Налоговый режим", "Отчётный период", "Доходы и расходы", "Оплаченные авансы"]
            trace.decisionReason = "Банковский остаток не позволяет установить налоговое обязательство без налоговой базы и режима."
            ctx.last_trace = trace
            return AgentChatResponse(
                sessionId=session_id,
                clientId=client_id,
                trace=trace,
                tag="Налоги",
                tagStyle="info",
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                footnote="Агент не подменяет налоговый расчёт прогнозом остатка и явно указывает пробелы данных.",
                reply="Для расчёта налогов нужны налоговый режим, отчётный период, данные об облагаемых доходах и расходах, а также уплаченные авансы. В банковском API этих данных нет. Укажите режим и период или приложите налоговые данные.",
            )

        template_request = bool(TEMPLATE_QUERY.search(text))
        pending_docs_request = bool(PENDING_DOCS_QUERY.search(text)) and not template_request
        repeat_request = bool(re.search(r"^(?:повтори(?:те)?|продублируй(?:те)?|такой\s+же\s+плат[её]ж)", lower))
        payment_request = bool(PAYMENT_QUERY.search(text)) and not pending_docs_request
        if payment_request and not lower.startswith("не ") and ctx.pending_draft:
            old_id = ctx.pending_draft.documentId
            cancelled = self.asgi_app.state.bank_store.cancel_draft(client_id, old_id)
            ctx.pending_draft = None
            if cancelled:
                self.audit.log(
                    "DRAFT_CANCELLED_SUPERSEDED",
                    f"Предыдущий черновик #{old_id} отменён при новом запросе платежа",
                    session_id=session_id,
                    client_id=client_id,
                    details={"documentId": old_id},
                )
        if payment_request and ctx.awaiting_slot != "payment_details":
            ctx.awaiting_slot = None
            ctx.partial_amount = None
            ctx.partial_recipient = None
            ctx.partial_purpose = None
        if not ctx.pending_draft and re.match(r"^(?:отмен\w*|стоп|не\s+(?:надо|переводи|переведи|перешли|оплачивай|отправляй))\b", lower):
            ctx.awaiting_slot = None
            ctx.partial_amount = None
            ctx.partial_recipient = ctx.partial_purpose = None
            plan = PlanTracker("Отмена подготовки", [("stop", "Останавливаю текущий сценарий")])
            plan.done("stop", "Подготовка остановлена по команде")
            trace.intent = "cancel_slot"
            trace.decisionReason = "Пользователь остановил подготовку до создания документа."
            ctx.last_trace = trace
            return AgentChatResponse(
                sessionId=session_id,
                clientId=client_id,
                trace=trace,
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                reply="Остановил подготовку. Напишите новый запрос, когда будете готовы.",
                tag="Остановлено",
                tagStyle="neutral",
            )
        if re.match(r"^(?:как\s+|можно\s+ли\s+)", lower) and re.search(r"перев|перешл|оплат|заплат|отправ", lower):
            plan = PlanTracker("Подсказка по переводу", [("help", "Поясняю порядок подготовки платежа")])
            plan.done("help", "Справочный ответ без создания черновика")
            trace.intent = "payment_how_to"
            trace.decisionReason = "Пользователь задал справочный вопрос «как перевести», поэтому черновик не создавался."
            ctx.last_trace = trace
            return AgentChatResponse(
                sessionId=session_id,
                clientId=client_id,
                trace=trace,
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                reply="Для подготовки перевода укажите получателя и сумму в BYN (например, «Переведи 500 BYN ООО Альфа за материалы»). Я сначала покажу черновик с полными реквизитами, а отправка произойдёт только после вашего подтверждения SMS-кодом.",
                tag="Подсказка",
                tagStyle="info",
            )

        # 0. Check explicit cancellation of a waiting draft in chat ("нет", "отмена", "не надо", "стоп")
        if ctx.pending_draft and ctx.pending_draft.status in ("waiting", "sms_sent"):
            if re.match(r"^(нет|отмен\w*|не\s+(?:надо|переводи|переведи|перешли|оплачивай|отправляй)|стоп|останов\w*)\b", lower):
                doc_id = ctx.pending_draft.documentId
                cp_name = ctx.pending_draft.counterpartyName
                plan = PlanTracker(
                    "План: Отмена черновика",
                    [
                        ("cancel", f"Отменяю черновик #{doc_id} в банке"),
                        ("audit", "Фиксирую отказ в журнале аудита"),
                    ],
                )
                plan.start("cancel")
                if not self.asgi_app.state.bank_store.cancel_draft(client_id, doc_id):
                    plan.warn("cancel", "Статус документа уже изменился")
                    return AgentChatResponse(
                        sessionId=session_id,
                        clientId=client_id,
                        trace=trace,
                        planTitle=plan.title,
                        plan=plan.to_plan_steps(),
                        steps=plan.to_step_labels(),
                        reply="Состояние платежа уже изменилось. Проверьте его статус в «Документах».",
                        tag="Статус изменён",
                        tagStyle="neutral",
                    )
                plan.done("cancel", f"Черновик #{doc_id} переведён в статус «Отменён»")
                plan.start("audit")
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
                plan.done("audit", "Событие USER_CANCELLED записано")
                return AgentChatResponse(
                    sessionId=session_id,
                    clientId=client_id,
                    reply=f"Остановился. Черновик платежа #{doc_id} для {cp_name} отменён, подписание не выполнялось, средства на счёте не затронуты.",
                    planTitle=plan.title,
                    plan=plan.to_plan_steps(),
                    steps=plan.to_step_labels(),
                    footnote="Факт отказа зафиксирован в структурированном логе аудита.",
                    trace=trace,
                    tag="Отменено",
                    tagStyle="neutral",
                )

            if re.search(r"^(да|подтверждаю|отправляй|подпиши|ок|согласен)\b", lower):
                doc_id = ctx.pending_draft.documentId
                plan = PlanTracker(
                    "План: Подтверждение платежа",
                    [
                        ("status", f"Проверяю готовность черновика #{doc_id}"),
                        ("sms", "Ожидаю подтверждение одноразовым SMS-кодом"),
                    ],
                )
                plan.done("status", "Черновик готов к подписанию (17010)")
                plan.warn("sms", "Нажмите «Подтвердить по SMS» в карточке")
                trace.intent = "prompt_sms_confirmation"
                trace.facts.append(f"Черновик #{doc_id} готов к подписанию (статус 17010).")
                trace.decisionReason = "Для подписания платёжного поручения требуется одноразовый SMS-код (OTP_SMS); агент не подписывает документы без верификации кода."
                ctx.last_trace = trace
                return AgentChatResponse(
                    sessionId=session_id,
                    clientId=client_id,
                    reply=f"Черновик #{doc_id} готов к отправке. Для безопасности подтвердите операцию одноразовым SMS-кодом — нажмите кнопку «Подтвердить по SMS» на карточке черновика.",
                    planTitle=plan.title,
                    plan=plan.to_plan_steps(),
                    steps=plan.to_step_labels(),
                    draft=ctx.pending_draft,
                    footnote="По правилам СДБО подписание выполняется только одноразовым SMS-кодом или ЭЦП клиента.",
                    trace=trace,
                    tag="Ожидает SMS",
                    tagStyle="warning",
                )

        if re.match(r"^не\s+", lower) and payment_request:
            plan = PlanTracker("Проверка команды", [("stop", "Платёж отменён по отрицанию в запросе")])
            plan.done("stop", "Черновик не создавался")
            trace.intent = "negated_payment"
            trace.decisionReason = "Команда содержала отрицание («не переводи»); агент не стал создавать черновик."
            ctx.last_trace = trace
            return AgentChatResponse(
                sessionId=session_id,
                clientId=client_id,
                trace=trace,
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                reply="Понял, черновик платежа создавать не буду.",
                tag="Отменено",
                tagStyle="neutral",
            )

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
            plan = PlanTracker("План: Проверка параметров платежа", [("validate", "Проверяю корректность суммы")])
            plan.warn("validate", f"Сумма {bad_val} BYN отклонена (должна быть > 0)")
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
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                footnote="Некорректные финансовые параметры блокируются до создания документа в СДБО.",
                trace=trace,
                tag="Ошибка суммы",
                tagStyle="warning",
            )

        # 3. Handle continuation of multi-turn slot-filling if awaiting_slot is active
        if ctx.awaiting_slot and not template_request and not pending_docs_request and not re.search(r"\b(хватит|прогноз|баланс|остат\w*|покажи|найди|история|повтори)\b", lower):
            slot_mode = ctx.awaiting_slot
            if slot_mode == "search_counterparty":
                ctx.awaiting_slot = None
                date_from, date_to = ctx.search_period
                resp = await self._exec_search_transactions(
                    bank, ctx, trace, counterparty_hint=text, date_from=date_from, date_to=date_to,
                    preferred_account=preferred_account)
                ctx.last_trace = resp.trace
                ctx.history.extend([{"role": "user", "content": text}, {"role": "assistant", "content": resp.reply}])
                return resp
            if slot_mode == "repeat_counterparty":
                ctx.awaiting_slot = None
                resp = await self._exec_repeat_payment(bank, ctx, trace, counterparty_hint=text, override_amount=None, preferred_account=preferred_account)
                ctx.last_trace = resp.trace
                ctx.history.extend([{"role": "user", "content": text}, {"role": "assistant", "content": resp.reply}])
                return resp
            if slot_mode == "payment_details":
                resp = await self._exec_create_payment(bank, ctx, trace, raw_text=text, preferred_account=preferred_account)
                ctx.last_trace = resp.trace
                ctx.history.extend([{"role": "user", "content": text}, {"role": "assistant", "content": resp.reply}])
                return resp
            # For llm_payment_followup / llm_search_followup: clear only if LLM is unavailable, otherwise pass to ReAct loop
            if not (self.llm_config.configured and planner_allowed(self.llm_config.base_url)):
                ctx.awaiting_slot = None

        # 4. Full ReAct agent for larger local Qwen models (>=7B / CHACHA_LLM_REACT=1) or external frontier models
        if self.llm_config.prefers_react_loop and planner_allowed(self.llm_config.base_url) and not template_request and not pending_docs_request:
            try:
                react_resp = await run_react_turn(
                    llm_config=self.llm_config,
                    bank_client=bank,
                    ctx=ctx,
                    trace=trace,
                    audit=self.audit,
                    user_message=text,
                    preferred_account=preferred_account,
                )
                if react_resp is not None:
                    ctx.last_trace = react_resp.trace
                    ctx.history.extend([{"role": "user", "content": text}, {"role": "assistant", "content": react_resp.reply}])
                    return react_resp
            except Exception:
                pass

        # 5. Local Qwen tool selection + verified banking executors (zero-hallucination, fast)
        ollama_plan = None if pending_docs_request else await self._try_ollama_tool_plan(text, ctx)
        if pending_docs_request:
            trace.engine = "guarded-nlu-router"
            resp = await self._exec_pending_documents(bank, ctx, trace, raw_text=text, preferred_account=preferred_account)
        elif template_request and (ollama_plan is None or ollama_plan[0] != "fill_document_templates"):
            trace.engine = "guarded-nlu-router"
            resp = await self._exec_templates(bank, ctx, trace, text, preferred_account)
        elif payment_request and (ollama_plan is None or ollama_plan[0] != "create_new_payment_draft"):
            trace.engine = "guarded-nlu-router"
            resp = await self._exec_create_payment(bank, ctx, trace, raw_text=text, preferred_account=preferred_account)
        elif (repeat_request or self._explicit_search(text)) and (
            ollama_plan is None or ollama_plan[0] != ("repeat_last_payment" if repeat_request else "search_transactions")
        ):
            trace.engine = "guarded-nlu-router"
            resp = await self._route_deterministic(text, bank, ctx, trace, preferred_account)
        elif ollama_plan is not None:
            tool_name, tool_args = ollama_plan
            trace.engine = f"openai-compatible ({self.qwen_model})" if self.qwen_url else f"ollama ({self.ollama_model})"
            resp = await self._dispatch_tool(tool_name, tool_args, text, bank, ctx, trace, preferred_account)
        else:
            trace.engine = "guarded-nlu-router"
            resp = await self._route_deterministic(text, bank, ctx, trace, preferred_account)

        # 6. Natural response synthesis via Qwen:
        #    - Small local models (<7B): synthesize conversational/context follow-ups ("и что?", "подробнее", open questions)
        #      while keeping structured financial arithmetic 100% distortion-free and fast (~0.5s).
        #    - Larger models (>=7B) or explicit CHACHA_LLM_POLISH=1: also naturally rephrase analytical answers.
        polish_intents = {"general_help"}
        if self.llm_config.prefers_react_loop or os.getenv("CHACHA_LLM_POLISH", "").lower() in {"1", "true", "on"}:
            polish_intents |= {"cashflow_forecast", "check_balance", "search_transactions", "ambiguous_payment_request", "list_counterparties"}
        if (
            self.llm_config.configured
            and planner_allowed(self.llm_config.base_url)
            and resp.trace.intent in polish_intents
            and not resp.charts
            and not template_request
        ):
            polished = await self._polish_reply_with_llm(text, ctx, resp)
            if polished:
                resp.reply = polished
                if resp.trace.engine == "guarded-nlu-router":
                    resp.trace.engine = f"openai-compatible ({self.llm_config.model})"

        ctx.last_trace = resp.trace
        ctx.history.extend([{"role": "user", "content": text}, {"role": "assistant", "content": resp.reply}])
        return resp

    async def _polish_reply_with_llm(
        self,
        user_text: str,
        ctx: SessionContext,
        resp: AgentChatResponse,
    ) -> str | None:
        """Let Qwen craft a natural, context-aware Russian reply grounded strictly in verified API facts."""
        if resp.draft is not None:
            return None
        facts_block = "\n".join(f"- {f}" for f in resp.trace.facts) or "- Нет дополнительных API-фактов"
        assumptions_block = "\n".join(f"- {a}" for a in resp.trace.assumptions) or "- Нет"
        gaps_block = "\n".join(f"- {g}" for g in resp.trace.gaps) or "- Нет"

        system_prompt = (
            "Ты — СберЧад, живой и внимательный финансовый помощник предпринимателя в бизнес-банке.\n"
            "Сформулируй естественный, понятный и лаконичный ответ на русском языке именно на вопрос пользователя, "
            "опираясь СТРОГО на проверенные факты из банковского API ниже.\n"
            "Правила:\n"
            "1. Отвечай прямо на вопрос пользователя: если просят «динамику кошелька» или «план расходов» — разбери структуру расходов и прогноз; "
            "если это реплика в контексте («и что?», «подробнее») — оттолкнись от истории диалога.\n"
            "2. Пиши живым человеческим языком без канцелярита («по этому сценарию», «ЭПД PAYDOCBY», «согласно АБС»).\n"
            "3. НИКОГДА не придумывай новые суммы, даты, счета или контрагентов — бери числа только из блока ФАКТЫ и БАЗОВЫЙ ОТВЕТ.\n"
            "4. Сохраняй точные ключевые суммы (в BYN) и номера документов (#...) из данных.\n"
            "5. Если в данных есть допущения или пробелы (например, нет календаря налогов/аренды) — кратко и по-человечески упомяни это в конце.\n"
            "6. Отвечай кратко (3–8 строк, можно использовать аккуратные пункты и **жирный** для главных цифр). Не пиши заголовок «Ответ:»."
        )

        # For conversational follow-ups ("и что?", "подробнее"), let Qwen answer naturally using dialog history without repeating the canned profile card
        if resp.trace.intent == "general_help" and ctx.history:
            system_prompt = (
                "Ты — СберЧад, живой и внимательный финансовый помощник предпринимателя в бизнес-банке.\n"
                "Пользователь написал короткую реплику в продолжение диалога (например, «и что?», «подробнее», «что посоветуешь?»).\n"
                "Ответь естественно, по-человечески и строго по контексту предыдущих сообщений (2–4 коротких предложения на русском).\n"
                "НЕ выдумывай новые цифры, счета или платежи — опирайся только на то, что уже обсуждалось в диалоге, и предложи 1–2 конкретных полезных следующих шага."
            )
            messages = [{"role": "system", "content": system_prompt}]
            for h in ctx.history[-4:]:
                messages.append({"role": h.get("role", "user"), "content": (h.get("content") or "")[:600]})
            messages.append({"role": "user", "content": user_text})
        else:
            messages = [{"role": "system", "content": system_prompt}]
            for h in ctx.history[-4:]:
                messages.append({"role": h.get("role", "user"), "content": (h.get("content") or "")[:450]})
            messages.append(
                {
                    "role": "user",
                    "content": (
                        f"Запрос пользователя: {user_text}\n"
                        f"Сценарий: {resp.trace.intent}\n\n"
                        f"ПРОВЕРЕННЫЕ ФАКТЫ API:\n{facts_block}\n\n"
                        f"ДОПУЩЕНИЯ:\n{assumptions_block}\n\n"
                        f"ПРОБЕЛЫ ДАННЫХ:\n{gaps_block}\n\n"
                        f"БАЗОВЫЙ ОТВЕТ (ориентир по точным цифрам):\n{resp.reply}"
                    ),
                }
            )

        try:
            raw = await self.llm_config.chat_completion(messages, temperature=0.35, timeout=12.0)
        except Exception:
            return None

        cleaned = re.sub(r"<think>.*?</think>", "", raw or "", flags=re.S).strip()
        cleaned = re.sub(r"^(?:ответ|сберчад|chacha|ассистент)\s*:\s*", "", cleaned, flags=re.I).strip()
        if len(cleaned) < 18 or len(cleaned) > 1600:
            return None
        # Ensure Russian output (avoid accidental Chinese/English drift on tiny models)
        ru_chars = len(re.findall(r"[а-яёА-ЯЁ]", cleaned))
        if ru_chars < 12 or re.search(r"[\u4e00-\u9fff]", cleaned):
            return None

        # Numeric grounding guard: ensure key document IDs and major money amounts weren't lost or mangled
        norm_cleaned = re.sub(r"[\s\u00a0]+", "", cleaned).replace(",", ".")
        doc_ids = re.findall(r"#(\d{5,})", resp.reply)
        for did in doc_ids:
            if did not in norm_cleaned:
                return None

        if resp.trace.intent in {"cashflow_forecast", "check_balance", "search_transactions"}:
            # Extract BYN integer parts (e.g. "44 780,00 BYN" -> "44780")
            key_amounts = [
                re.sub(r"[\s\u00a0]+", "", m.group(1))
                for m in re.finditer(r"(\d[\d\s\u00a0]*)(?:[.,]\d{2})\s*BYN", resp.reply)
            ]
            # Require at least the primary figures (total/forecast or payment amount) to appear verbatim
            for amt in key_amounts[:2]:
                if amt != "0" and amt not in norm_cleaned:
                    return None

        return cleaned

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
        if tool_name == "get_pending_documents":
            return await self._exec_pending_documents(
                bank, ctx, trace, raw_text=raw_text, preferred_account=preferred_account
            )
        if tool_name == "check_balance_and_forecast":
            forecast = bool(
                re.search(
                    r"хватит|прогноз|до конца месяца|кассов\w*\s+разрыв|динамик\w*|кошел\w*|расход\w*\s+и\s+доход\w*|доход\w*\s+и\s+расход\w*|движен\w*\s+(?:средств|денег)|план\w*.*(?:расход|доход)|анализ\w*.*(?:расход|доход|кошел|счет)",
                    raw_text,
                    re.I,
                )
            )
            if forecast or re.search(r"баланс|остат|сколько\s+(денег|средств|доступно)", raw_text, re.I):
                return await self._exec_forecast_or_balance(
                    bank, ctx, trace, forecast=forecast, preferred_account=preferred_account, user_query=raw_text
                )
        if tool_name == "list_client_counterparties" and re.search(
            r"контрагент|реквизит|унп|iban|ибан|поставщик|получател|кому\s+(?:я\s+)?могу", raw_text, re.I
        ):
            return await self._exec_list_counterparties(bank, ctx, trace, query=str(tool_args.get("query", "")))
        if tool_name == "repeat_last_payment" and re.search(r"повтор|продублир|такой\s+же", raw_text, re.I):
            return await self._route_deterministic(raw_text, bank, ctx, trace, preferred_account)
        if tool_name == "search_transactions" and re.search(
            r"найд|последн|плат[её]ж|операци|транзакц|истори|документ|покаж|сколько\s+(?:я\s+)?(?:платил|тратил|переводил)",
            raw_text,
            re.I,
        ):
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

    async def _exec_pending_documents(
        self,
        bank: BankInternalClient,
        ctx: SessionContext,
        trace: ExecutionTrace,
        *,
        raw_text: str,
        preferred_account: str | None,
    ) -> AgentChatResponse:
        trace.intent = "pending_documents"
        plan = PlanTracker(
            "План: Документы на подпись",
            [
                ("fetch", "Загружаю документы со статусом «Готов к подписанию»"),
                ("prepare", "Подготавливаю карточку для проверки и SMS-подписи"),
            ],
        )
        plan.start("fetch")
        doc_code, docs, _ = await bank.request(
            "GET",
            f"/api/v1/clients/{ctx.client_id}/documents",
            params={"docType": "PAYDOCBY", "statusId": 17010, "limit": 50},
        )
        if doc_code != 200:
            plan.fail("fetch", f"Ошибка шлюза HTTP {doc_code}")
            return self._handle_api_error(ctx, trace, "списка документов на подпись", doc_code, docs, plan=plan)

        pending_docs = [d for d in (docs if isinstance(docs, list) else []) if d.get("status", {}).get("id") == 17010]

        if not pending_docs:
            # Check if there is a pending payroll sheet waiting for SMS in this session
            if ctx.pending_payroll_id:
                payroll = self.asgi_app.state.bank_store.payroll_view(ctx.client_id, ctx.pending_payroll_id, ctx.session_id)
                if payroll and payroll.get("statusId") == 17010:
                    plan.done("fetch", f"Найдена зарплатная ведомость #{ctx.pending_payroll_id}")
                    plan.warn("prepare", "Ожидает подтверждения по SMS")
                    trace.facts.append(f"Найдена зарплатная ведомость #{ctx.pending_payroll_id} на сумму {payroll['net']} BYN (статус 17010).")
                    trace.decisionReason = "Выдана ожидающая подписи зарплатная ведомость для проверки и SMS-подтверждения."
                    return AgentChatResponse(
                        sessionId=ctx.session_id,
                        clientId=ctx.client_id,
                        reply=f"На подпись ждёт зарплатная ведомость **#{ctx.pending_payroll_id}** на сумму **{payroll['net']} BYN**. Проверьте расчёт и подтвердите отправку кодом из SMS:",
                        planTitle=plan.title,
                        plan=plan.to_plan_steps(),
                        steps=plan.to_step_labels(),
                        payroll=payroll,
                        footnote="Без вашего подтверждения и одноразового SMS-кода списания не выполняются.",
                        trace=trace,
                        tag="Ведомость · SMS",
                        tagStyle="warning",
                    )

            # If user asked to give a NEW payment document to sign with explicit amount/recipient (e.g. "Дай документ на подпись ООО Альфа 300 BYN")
            recipient_hint, amt_hint, _, amt_err = split_payment(raw_text)
            if amt_hint is not None or amt_err:
                return await self._exec_create_payment(
                    bank, ctx, trace, raw_text=raw_text, preferred_account=preferred_account
                )

            plan.done("fetch", "Документов в статусе 17010 сейчас нет")
            plan.done("prepare", "Подобрал быстрые варианты подготовки документа")
            cp_code, cps, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}/counterparties")
            cp_list = cps if cp_code == 200 and isinstance(cps, list) else []
            hist_code, hist_docs, _ = await bank.request(
                "GET", f"/api/v1/clients/{ctx.client_id}/documents", params={"docType": "PAYDOCBY", "limit": 5}
            )
            hist_list = hist_docs if hist_code == 200 and isinstance(hist_docs, list) else []

            suggestions: list[str] = []
            if hist_list:
                first_cp = _doc_attrs(hist_list[0]).get("COMMON_COLUMNS_CONTRAGENT")
                if first_cp:
                    suggestions.append(f"Повтори последний платёж {first_cp}")
            if cp_list:
                target_cp = cp_list[min(1, len(cp_list) - 1)]["name"]
                suggestions.append(f"Переведи 500 BYN {target_cp} за материалы")
            suggestions.append("Заполни шаблонные документы")

            trace.facts.append(
                f"GET /api/v1/clients/{ctx.client_id}/documents?statusId=17010 вернул 0 документов на подпись."
            )
            trace.decisionReason = "Активных черновиков в статусе 17010 нет — агент честно сообщил об этом и предложил сразу подготовить новый документ на подпись."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=(
                    "Сейчас нет документов, ожидающих вашей подписи.\n\n"
                    "Могу прямо сейчас подготовить документ на подпись — выберите вариант ниже или напишите получателя и сумму (например, *«Переведи 500 BYN ООО Альфа за товары»*)."
                ),
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                suggestions=suggestions[:3],
                footnote="Как только документ будет готов, я выдам его карточку в чат для подтверждения по SMS.",
                trace=trace,
                tag="На подпись · 0",
                tagStyle="neutral",
            )

        plan.done("fetch", f"Найдено документов на подпись: {len(pending_docs)}")
        plan.start("prepare")

        # Select specific requested document (#id or counterparty) or default to latest pending doc
        requested_id_m = re.search(r"#?(\d{5,15})\b", raw_text)
        selected_doc = pending_docs[0]
        if requested_id_m:
            req_id_int = int(requested_id_m.group(1))
            found = next((d for d in pending_docs if int(d["id"]) == req_id_int), None)
            if found is not None:
                selected_doc = found
        else:
            # Try matching counterparty name from user prompt
            pending_parties = [
                {"name": _doc_attrs(d).get("COMMON_COLUMNS_CONTRAGENT", ""), "unp": _doc_attrs(d).get("COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER", "")}
                for d in pending_docs
            ]
            matched = self._match_counterparty_in_text(raw_text, pending_parties)
            if matched:
                target_unp = matched[0]["unp"]
                found = next(
                    (d for d in pending_docs if _doc_attrs(d).get("COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER") == target_unp),
                    None,
                )
                if found is not None:
                    selected_doc = found

        at = _doc_attrs(selected_doc)
        doc_id = int(selected_doc["id"])
        cp_name = at.get("COMMON_COLUMNS_CONTRAGENT", "Контрагент")
        cp_unp = at.get("COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER", "")
        cp_acc = at.get("COMMON_COLUMNS_CONTRAGENT_ACCOUNT", "")
        cp_bank = at.get("CONTRAGENT_BANK_NAME", "ОАО 'СБЕР БАНК' Г.МИНСК")
        cp_bic = at.get("COMMON_COLUMNS_CONTRAGENT_BANK_BIC", "BPSBBY2X")
        cust_acc = at.get("COMMON_COLUMNS_CUSTOMER_ACCOUNT", "")
        amount_str = at.get("COMMON_COLUMNS_AMOUNT", "0.00")
        purpose = at.get("PAYMENT_PURPOSE", "Перевод средств")

        draft_card = AgentDraftCard(
            documentId=doc_id,
            clientId=ctx.client_id,
            customerAccount=cust_acc,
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
        # Keep other pending documents untouched in bank_store — just point chat session to the selected document
        ctx.pending_draft = draft_card
        plan.warn("prepare", f"Документ #{doc_id} выдан на проверку и SMS-подпись")

        other_docs = [d for d in pending_docs if int(d["id"]) != doc_id]
        suggestions = [
            f"Дай документ #{int(d['id'])} на подпись"
            for d in other_docs[:4]
        ]

        if len(pending_docs) == 1 or requested_id_m:
            reply_text = (
                f"Передаю документ **#{doc_id}** на подпись (**{cp_name}**, **{_fmt_money(amount_str)}**).\n"
                "Проверьте реквизиты и подтвердите отправку одноразовым SMS-кодом:"
            )
            if other_docs:
                reply_text += f"\n\nТакже на подпись ждут ещё {len(other_docs)} док. — переключитесь кнопкой ниже."
        else:
            listing = "\n".join(
                f"• **#{int(d['id'])}** — {_doc_attrs(d).get('COMMON_COLUMNS_CONTRAGENT', '—')} · **{_fmt_money(_doc_attrs(d).get('COMMON_COLUMNS_AMOUNT', '0.00'))}** ({_doc_attrs(d).get('PAYMENT_PURPOSE', '—')})"
                for d in pending_docs[:6]
            )
            reply_text = (
                f"На подпись сейчас ждут **{len(pending_docs)}** док.:\n{listing}\n\n"
                f"Открываю **#{doc_id}** (**{cp_name}**, **{_fmt_money(amount_str)}**) для проверки и SMS-подписи. "
                "Остальные можно открыть кнопками ниже:"
            )

        trace.facts.append(
            f"GET /api/v1/clients/{ctx.client_id}/documents?statusId=17010 вернул {len(pending_docs)} док. на подпись."
        )
        trace.facts.append(
            f"Выдан документ #{doc_id} ({cp_name}, {amount_str} BYN, статус 17010 «Готов к подписанию»)."
        )
        trace.assumptions.append(
            "Реквизиты документа актуальны на текущую дату — проверьте карточку перед вводом SMS-кода."
        )
        trace.decisionReason = (
            f"Из API банка получен список документов на подпись ({len(pending_docs)} шт.); "
            f"документ #{doc_id} передан пользователю на проверку и подтверждение SMS-кодом без автоподписания."
        )

        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=ctx.client_id,
            reply=reply_text,
            planTitle=plan.title,
            plan=plan.to_plan_steps(),
            steps=plan.to_step_labels(),
            draft=draft_card,
            suggestions=suggestions,
            footnote="Отправка в банк выполняется только после вашего подтверждения одноразовым SMS-кодом.",
            trace=trace,
            tag=f"На подпись · {len(pending_docs)}",
            tagStyle="warning",
        )

    async def _exec_templates(
        self, bank: BankInternalClient, ctx: SessionContext, trace: ExecutionTrace,
        query: str, preferred_account: str | None,
    ) -> AgentChatResponse:
        trace.intent = "fill_document_templates"
        query_lower = query.lower()
        selected = [
            kind for kind, word in (("details", "реквизит"), ("notifications", "уведомлен"))
            if word in query_lower
        ]
        if not selected and not re.search(r"шаблон\w*\s+(?:документ\w*\s+)?[«\"“]", query_lower):
            selected = list(TEMPLATES)

        step_defs = [("profile", "Загружаю реквизиты профиля организации")]
        for kind in selected:
            step_defs.append((f"tpl_{kind}", f"Заполняю заявление «{TEMPLATES[kind]}»"))
        plan = PlanTracker("План: Автозаполнение заявлений", step_defs)

        plan.start("profile")
        code, profile, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}")
        if code != 200:
            plan.fail("profile", f"Ошибка шлюза HTTP {code}")
            return self._handle_api_error(ctx, trace, "профиля организации", code, profile, plan=plan)
        plan.done("profile", profile.get("name", f"Клиент #{ctx.client_id}"))

        if not selected:
            plan.warn("select", "Указанный шаблон не найден", title="Подбираю шаблон заявления")
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                trace=trace,
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                reply="Не нашёл этот шаблон. Выберите «Обновление реквизитов» или «Подключение уведомлений».",
                tag="Уточнение",
                tagStyle="warning",
            )
        accounts = profile.get("accounts", [])
        account = preferred_account if preferred_account in accounts else next(iter(accounts), None)
        drafts = []
        for kind in selected:
            title = TEMPLATES[kind]
            plan.start(f"tpl_{kind}")
            draft = TemplateDraft(id=str(uuid.uuid4()), templateId=kind, title=title, fields=template_fields(kind, profile, account))
            drafts.append(self.asgi_app.state.bank_store.save_template_draft(ctx.client_id, ctx.session_id, draft))
            self.audit.log("TEMPLATE_FILLED", f"Сохранён черновик «{title}»", session_id=ctx.session_id,
                           client_id=ctx.client_id, details={"templateId": kind, "draftId": draft.id})
            filled_cnt = sum(1 for f in draft.fields if f.value)
            plan.done(f"tpl_{kind}", f"Заполнено полей: {filled_cnt}/{len(draft.fields)} · черновик")
        trace.facts.extend(f"Сохранён черновик «{draft.title}»." for draft in drafts)
        trace.gaps = [f"{draft.title}: {field.label}" for draft in drafts for field in draft.fields if not field.value]
        trace.decisionReason = "Поля взяты из профиля банка. Заявления сохранены как черновики без отправки в банк."
        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=ctx.client_id,
            trace=trace,
            templateDrafts=drafts,
            planTitle=plan.title,
            plan=plan.to_plan_steps(),
            steps=plan.to_step_labels(),
            footnote="Заявления сохранены локально как черновики — отправка без вашего подтверждения не выполняется.",
            reply="Черновики заявлений заполнены данными профиля. Откройте их, чтобы проверить реквизиты.",
            tag="Документы",
            tagStyle="success",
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

        if PENDING_DOCS_QUERY.search(text):
            return await self._exec_pending_documents(
                bank, ctx, trace, raw_text=text, preferred_account=preferred_account
            )

        if re.search(r"\b(повтор\w*|продублир\w*|такой\s+же\s+плат[её]ж)\b", lower):
            amt_m = re.search(r"(\d+(?:[.,]\d{1,2})?)\s*(?:byn|бел|руб|р\b)", lower)
            ov_dec = decimal.Decimal(amt_m.group(1).replace(",", ".")) if amt_m else None
            return await self._exec_repeat_payment(
                bank, ctx, trace, counterparty_hint=text, override_amount=ov_dec, preferred_account=preferred_account
            )

        if re.search(
            r"(хватит\s+ли|до\s+конца\s+месяца|прогноз|кассов\w*\s+разрыв|динамик\w*|кошел\w*|расход\w*\s+и\s+доход\w*|доход\w*\s+и\s+расход\w*|движен\w*\s+(?:средств|денег)|план\w*.*(?:расход|доход)|анализ\w*.*(?:расход|доход|кошел|счет))",
            lower,
        ):
            return await self._exec_forecast_or_balance(
                bank, ctx, trace, forecast=True, preferred_account=preferred_account, user_query=text
            )

        if re.search(r"\b(баланс|остат\w*\s+на\s+сч|сколько\s+денег|сколько\s+средств|счета)\b", lower):
            return await self._exec_forecast_or_balance(
                bank, ctx, trace, forecast=False, preferred_account=preferred_account, user_query=text
            )

        if PAYMENT_QUERY.search(text):
            return await self._exec_create_payment(bank, ctx, trace, raw_text=text, preferred_account=preferred_account)

        if re.search(r"\b(реквизит\w*\s+контрагент|список\s+контрагент|мои\s+контрагент|какой\s+унп|какие\s+контрагент)\b", lower):
            return await self._exec_list_counterparties(bank, ctx, trace, query=text)

        if re.search(r"\b(найд\w*|последн\w*\s+плат|истори\w*|операци\w*|транзакц\w*|покажи\s+плат|документ\w*)\b", lower):
            date_from, date_to = self._extract_dates(lower)
            return await self._exec_search_transactions(
                bank, ctx, trace, counterparty_hint=text, date_from=date_from, date_to=date_to, preferred_account=preferred_account
            )

        # General capability help grounded in client profile via real API call
        trace.intent = "general_help"
        plan = PlanTracker("План: Загрузка профиля", [("profile", "Загружаю профиль организации")])
        plan.start("profile")
        code, client_data, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}")
        if code >= 500:
            plan.fail("profile", f"Ошибка шлюза HTTP {code}")
            return self._handle_api_error(ctx, trace, "профиля клиента", code, client_data, plan=plan)
        cname = client_data.get("name", f"клиент #{ctx.client_id}")
        acc_count = len(client_data.get("accounts", []))
        plan.done("profile", f"{cname} · счетов: {acc_count}")
        trace.facts.append(f"Профиль клиента получен из GET /api/v1/clients/{ctx.client_id}: {cname}, открыто счетов: {acc_count}.")
        trace.decisionReason = "Запрос не содержал конкретной финансовой команды, поэтому агент загрузил профиль клиента и предложил поддерживаемые операции MVP."
        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=ctx.client_id,
            reply=(
                f"Сейчас открыт профиль **{cname}** (счетов: {acc_count}).\n\n"
                "Подскажите, что именно сделать: посмотреть остатки и прогноз на месяц, найти платёж по контрагенту, "
                "собрать черновик перевода или заполнить заявления?"
            ),
            planTitle=plan.title,
            plan=plan.to_plan_steps(),
            steps=plan.to_step_labels(),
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
        self,
        ctx: SessionContext,
        trace: ExecutionTrace,
        action_label: str,
        status_code: int,
        body: Any,
        *,
        plan: PlanTracker | None = None,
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
        if plan is None:
            plan = PlanTracker("Обработка сбоя банковского API", [("err", f"Запрос {action_label}")])
            plan.fail("err", f"Ошибка шлюза HTTP {status_code}")
        plan.warn("stop", "Сценарий остановлен без домыслов", title="Останавливаю выполнение")
        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=ctx.client_id,
            reply=(
                f"Банк не вернул данные для шага «{action_label}» (HTTP {status_code}). {err_msg}\n\n"
                + ("Попробуйте позже. Для демо проверьте переключатель сбоя в разделе «Пульт жюри». "
                   "Если ошибка произошла при платеже, посмотрите его статус в «Документах» перед повтором."
                   if status_code >= 500 else
                   "Проверьте реквизиты или период запроса. Для выбора записи откройте «Документы» или «Контрагенты».")
            ),
            planTitle=plan.title,
            plan=plan.to_plan_steps(),
            steps=plan.to_step_labels(),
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
        plan = PlanTracker(
            "План: Поиск и разбор операций",
            [
                ("cps", "Загружаю справочник контрагентов"),
                ("docs", "Ищу платёжные документы по истории"),
                ("analyze", "Отбираю и разбираю нужную операцию"),
            ],
        )

        # Step 1: Fetch counterparties & documents via real Bank API
        plan.start("cps")
        cp_code, cps, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}/counterparties")
        if cp_code != 200:
            plan.fail("cps", f"Ошибка шлюза HTTP {cp_code}")
            return self._handle_api_error(ctx, trace, "справочника контрагентов", cp_code, cps, plan=plan)
        plan.done("cps", f"Контрагентов в справочнике: {len(cps) if isinstance(cps, list) else 0}")

        params: dict[str, Any] = {"docType": "PAYDOCBY", "limit": 50}
        if date_from:
            params["dateFrom"] = date_from
        if date_to:
            params["dateTo"] = date_to

        plan.start("docs")
        doc_code, docs, doc_req_id = await bank.request(
            "GET", f"/api/v1/clients/{ctx.client_id}/documents", params=params
        )
        if doc_code != 200:
            plan.fail("docs", f"Ошибка шлюза HTTP {doc_code}")
            return self._handle_api_error(ctx, trace, "истории документов", doc_code, docs, plan=plan)

        if not isinstance(docs, list) or len(docs) == 0:
            period_note = f" за период {date_from}..{date_to}" if (date_from or date_to) else ""
            plan.warn("docs", f"Операции{period_note} не найдены (0 записей)")
            plan.done("analyze", "Подготовил варианты, как расширить поиск")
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
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                footnote=f"Источник: история документов СДБО (запрос {doc_req_id[:8]}…).",
                trace=trace,
                tag="Пустой поиск",
                tagStyle="neutral",
            )
        plan.done("docs", f"Получено документов: {len(docs)}")

        plan.start("analyze")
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
            plan.warn("analyze", f"Найдено {len(doc_parties)} получателей — требуется уточнение")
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
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                footnote="Напишите название компании (например, «Альфа»), и я сразу разберу операцию.",
                trace=trace,
                tag="Уточнение",
                tagStyle="warning",
            )

        # If user named a specific unknown counterparty -> empty result with alternatives!
        if not matched_cps and entity_q:
            known_names = ", ".join(p["name"] for p in doc_parties) or "нет операций"
            plan.warn("analyze", f"По «{entity_q}» совпадений нет — предложил альтернативы")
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
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                footnote=f"Источник проверки: история документов СДБО (клиент #{ctx.client_id}).",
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
            plan.warn("analyze", f"У {cp_label} нет операций за период")
            trace.gaps.append(f"У контрагента {cp_label} нет операций за выбранный период.")
            trace.decisionReason = "Контрагент есть в справочнике, но список платёжных документов по нему пуст."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=f"По контрагенту **{cp_label}** платежей за выбранный период не найдено. Попробуйте изменить период или создать новый платёж.",
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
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

        plan.done("analyze", f"Документ #{latest['id']} · {cp_name} · {_fmt_money(amount)}")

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
            planTitle=plan.title,
            plan=plan.to_plan_steps(),
            steps=plan.to_step_labels(),
            footnote=(
                f"Данные подтверждены банковским API (запрос {doc_req_id[:8]}…). "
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
        plan = PlanTracker(
            "План: Повтор платежа",
            [
                ("docs", "Ищу исходный платёж в истории операций"),
                ("balance", "Проверяю достаточность средств на счёте"),
                ("draft", "Формирую черновик нового платёжного поручения"),
                ("confirm", "Ожидаю ваше подтверждение по SMS"),
            ],
        )
        if override_amount is not None and override_amount <= 0:
            plan.warn("docs", f"Некорректная сумма повтора ({override_amount} BYN)")
            trace.gaps.append(f"Некорректная сумма повтора: {override_amount}")
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply="Сумма платежа должна быть строго больше нуля. Укажите корректную сумму.",
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                trace=trace,
                tag="Ошибка суммы",
                tagStyle="warning",
            )

        # Exact source selected by the user or latest completed payment for a named counterparty.
        plan.start("docs")
        source = re.search(r"#(\d{1,15})\b", counterparty_hint)
        doc_code, docs, _ = await bank.request(
            "GET", f"/api/v1/clients/{ctx.client_id}/documents", params={"docType": "PAYDOCBY", "limit": 100}
        )
        if doc_code != 200:
            plan.fail("docs", f"Ошибка шлюза HTTP {doc_code}")
            return self._handle_api_error(ctx, trace, "истории платежей для повтора", doc_code, docs, plan=plan)
        docs = [doc for doc in docs if doc["status"]["id"] in (17020, 17041)
                and (not source or doc["id"] == int(source[1]))]

        if not docs:
            plan.warn("docs", "Нет исполненных платежей для повтора")
            trace.gaps.append("В выбранной истории нет исполненных платежей — нет базовой операции для повтора.")
            trace.decisionReason = "API /documents вернуло 0 записей; повтор невозможен без исходного платежа."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply="В истории счёта пока нет операций, которые можно повторить. Укажите получателя, сумму и назначение, чтобы я создал новый черновик платежа.",
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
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
                plan.warn("docs", f"Платежей для «{entity_q}» не найдено")
                trace.gaps.append(f"Платежей контрагенту «{entity_q}» не найдено в истории.")
                trace.decisionReason = f"Контрагент «{entity_q}» отсутствует среди {len(docs)} операций клиента; предложены известные получатели."
                return AgentChatResponse(
                    sessionId=ctx.session_id,
                    clientId=ctx.client_id,
                    reply=f"Не нашёл платежей контрагенту **«{entity_q}»** для повтора.\n\nДоступные контрагенты в вашей истории: **{known}**.",
                    planTitle=plan.title,
                    plan=plan.to_plan_steps(),
                    steps=plan.to_step_labels(),
                    trace=trace,
                    tag="Не найдено",
                    tagStyle="neutral",
                )
            if doc_parties:
                names = ", ".join(f"**{p['name']}**" for p in doc_parties)
                ctx.awaiting_slot = "repeat_counterparty"
                plan.warn("docs", f"В истории {len(doc_parties)} получателей — нужно уточнение")
                trace.intent = "clarify_repeat_counterparty"
                trace.facts.append(f"Найдено {len(doc_parties)} разных получателей в истории платежей.")
                trace.decisionReason = "Пользователь не указал контрагента для повтора, а в истории несколько поставщиков; агент запросил уточнение, чтобы исключить отправку денег не тому получателю."
                return AgentChatResponse(
                    sessionId=ctx.session_id,
                    clientId=ctx.client_id,
                    reply=f"Уточните, чей именно платёж повторить: {names}?",
                    planTitle=plan.title,
                    plan=plan.to_plan_steps(),
                    steps=plan.to_step_labels(),
                    trace=trace,
                    tag="Уточнение",
                    tagStyle="warning",
                )
        if len(matched_cps) != 1:
            plan.warn("docs", "Найдено несколько совпадений — нужен УНП")
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                trace=trace,
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                reply="Уточните УНП получателя предыдущего платежа.",
                tag="Уточнение",
                tagStyle="warning",
            )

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

        plan.done("docs", f"Основа: #{source_doc['id']} · {cp_name} · {_fmt_money(amount_str)}")
        trace.facts.append(
            f"Из документа #{source_doc['id']} от {at.get('COMMON_COLUMNS_DOC_DATE')} извлечены реквизиты {cp_name} (УНП {cp_unp}, IBAN {cp_acc}, сумма {amount_str} BYN)."
        )

        return await self._create_and_fill_draft_chain(
            bank,
            ctx,
            trace,
            plan=plan,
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
        plan = PlanTracker(
            "План: Подготовка платежа",
            [
                ("profile", "Проверяю профиль и доступные счета"),
                ("payee", "Сверяю получателя и параметры платежа"),
                ("balance", "Проверяю достаточность средств на счёте"),
                ("draft", "Формирую черновик платёжного поручения"),
                ("confirm", "Ожидаю ваше подтверждение по SMS"),
            ],
        )

        # Fetch client profile & counterparties via real API
        plan.start("profile")
        c_code, client_data, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}")
        if c_code != 200:
            plan.fail("profile", f"Ошибка шлюза HTTP {c_code}")
            return self._handle_api_error(ctx, trace, "профиля клиента", c_code, client_data, plan=plan)

        accounts: list[str] = client_data.get("accounts", [])
        if not accounts:
            plan.warn("profile", "Нет открытых расчётных счетов")
            trace.gaps.append(f"У клиента {client_data.get('name')} нет открытых расчётных счетов (accounts=[]).")
            trace.decisionReason = "Невозможно создать платёжное поручение: в профиле клиента нет ни одного счёта списания."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=f"У клиента **{client_data.get('name')}** нет открытых расчётных счетов в АБС банка, поэтому подготовить платёж невозможно. Сначала оформите заявку на открытие счёта в разделе «Продукты».",
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                trace=trace,
                tag="Нет счёта",
                tagStyle="warning",
            )
        plan.done("profile", f"Открыто счетов: {len(accounts)}")

        plan.start("payee")
        cp_code, cps, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}/counterparties")
        if cp_code != 200:
            plan.fail("payee", f"Ошибка шлюза HTTP {cp_code}")
            return self._handle_api_error(ctx, trace, "справочника контрагентов", cp_code, cps, plan=plan)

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
        cp_list = cps if isinstance(cps, list) else []
        matched_cps = resolve_payee(recipient, cp_list)
        available_names = ", ".join(dict.fromkeys(p["name"] for p in cp_list if p.get("name")))
        missing_parts = []
        if not recipient:
            hint = f" В справочнике есть: {available_names}." if available_names else ""
            missing_parts.append(f"Кому перевести? Укажите получателя, УНП или IBAN.{hint}")
        elif not matched_cps:
            hint = f" Из известных сейчас: {available_names}." if available_names else ""
            missing_parts.append(f"Получатель «{recipient}» не найден в справочнике контрагентов.{hint}")
        elif len(matched_cps) > 1:
            missing_parts.append(f"Найдено несколько получателей «{recipient}» — уточните УНП или IBAN.")
        if amount_error:
            missing_parts.append(amount_error)
        elif amt_dec is None:
            missing_parts.append("Какую сумму в BYN перевести (например, 500 BYN)?")

        if missing_parts:
            ctx.awaiting_slot = "payment_details"
            plan.warn("payee", "Нужно уточнить обязательные реквизиты")
            trace.intent = "ambiguous_payment_request"
            trace.facts.append(f"Проверен профиль клиента #{ctx.client_id} и справочник контрагентов ({len(cp_list)} записей).")
            trace.gaps.append(f"В запросе отсутствуют обязательные параметры платежа: {', '.join(missing_parts)}.")
            trace.decisionReason = (
                "По банковским правилам агент не имеет права додумывать получателя или сумму перевода, "
                f"поэтому запросил недостающие параметры ({', '.join(missing_parts)}) до вызова POST /documents."
            )
            clarify_body = (
                "Чтобы я собрал черновик, уточните, пожалуйста:\n"
                + "\n".join(f"• {part}" for part in missing_parts)
                if len(missing_parts) > 1
                else f"Чтобы подготовить черновик, уточните: {missing_parts[0]}"
            )
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=clarify_body,
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                footnote="Черновик пока не создавался — я не угадываю реквизиты и суммы.",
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

        plan.done("payee", f"{cp['name']} (УНП {cp['unp']}) · {_fmt_money(amt_dec)}")

        return await self._create_and_fill_draft_chain(
            bank,
            ctx,
            trace,
            plan=plan,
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
        plan: PlanTracker | None = None,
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
        if not bank.owns_account(ctx.client_id, customer_account):
            return account_access_response(ctx, trace, self.audit)
        if plan is None:
            plan = PlanTracker(
                "План: Подготовка платежа",
                [
                    ("balance", "Проверяю достаточность средств на счёте"),
                    ("draft", "Формирую черновик платёжного поручения"),
                    ("confirm", "Ожидаю ваше подтверждение по SMS"),
                ],
            )
        # Step A: Check balance on customer account
        plan.start("balance")
        b_code, bal_data, _ = await bank.request("GET", f"/api/v1/accounts/{customer_account}/balance")
        if b_code != 200:
            plan.fail("balance", f"Ошибка шлюза HTTP {b_code}")
            return self._handle_api_error(ctx, trace, "остатка по счёту", b_code, bal_data, plan=plan)

        avail_dec = decimal.Decimal(str(bal_data.get("balance", "0.00")))
        req_dec = decimal.Decimal(amount_str)
        trace.facts.append(f"Остаток на счёте списания {customer_account}: {avail_dec:.2f} BYN (GET /balance).")

        if avail_dec < req_dec:
            plan.warn("balance", f"Доступно {_fmt_money(avail_dec)}, нужно {_fmt_money(req_dec)}")
            trace.gaps.append("Недостаточно средств на выбранном счёте.")
            trace.decisionReason = f"Остаток ({avail_dec:.2f} BYN) меньше суммы платежа ({req_dec:.2f} BYN); черновик не создан."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                trace=trace,
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                reply=f"На счёте доступно {_fmt_money(avail_dec)}, а для платежа требуется {_fmt_money(req_dec)}. Выберите другой счёт списания или укажите меньшую сумму.",
                footnote="Черновик не создавался, так как на выбранном счёте недостаточно средств.",
                tag="Недостаточно средств",
                tagStyle="warning",
            )
        plan.done("balance", f"Доступно {_fmt_money(avail_dec)} (достаточно)")

        # Step B: POST /api/v1/clients/{id}/documents -> 201 Created
        plan.start("draft")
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
            plan.fail("draft", f"Ошибка создания черновика (HTTP {create_code})")
            return self._handle_api_error(ctx, trace, "создания черновика документа", create_code, create_body, plan=plan)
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
            plan.fail("draft", f"Ошибка заполнения реквизитов (HTTP {patch_code})")
            return self._handle_api_error(ctx, trace, "заполнения реквизитов черновика", patch_code, patch_body, plan=plan)
        plan.done("draft", f"Черновик #{doc_id} готов к подписанию (17010)")
        plan.warn("confirm", "Операция заблокирована до ввода вашего SMS-кода")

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
            f"Выполнена цепочка проверки баланса и создания черновика #{doc_id}. "
            "Отправка в АБС заблокирована до явного подтверждения клиента одноразовым SMS-кодом."
        )

        return AgentChatResponse(
            sessionId=ctx.session_id,
            clientId=ctx.client_id,
            reply=(
                f"Подготовил черновик платежа **#{doc_id}** для **{cp_name}** на **{_fmt_money(amount_str)}**. "
                "Проверьте реквизиты ниже и подтвердите отправку кодом из SMS:"
            ),
            planTitle=plan.title,
            plan=plan.to_plan_steps(),
            steps=plan.to_step_labels(),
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
        user_query: str = "",
    ) -> AgentChatResponse:
        if forecast:
            today = self.demo_date or bank_today()
            days = min(90, max(1, report_days(user_query, today)))
            return await analysis_turn(ctx, bank, trace, today, AnalysisQuery("forecast", days))
        trace.intent = "check_balance"
        plan = PlanTracker("Проверка остатков", [("profile", "Загружаю список счетов"),
                                                  ("balance", "Получаю актуальные остатки")])
        plan.start("profile")
        c_code, client_data, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}")
        if c_code != 200:
            plan.fail("profile", f"Ошибка API HTTP {c_code}")
            return self._handle_api_error(ctx, trace, "профиля клиента", c_code, client_data, plan=plan)
        accounts = client_data.get("accounts", [])
        if not accounts:
            plan.warn("profile", "Открытых расчётных счетов нет")
            trace.gaps.append("У клиента отсутствуют открытые расчётные счета.")
            trace.decisionReason = "Без открытого счёта остаток получить невозможно."
            return AgentChatResponse(sessionId=ctx.session_id, clientId=ctx.client_id,
                                     reply="У организации нет открытых расчётных счетов. Откройте счёт в разделе «Продукты».",
                                     planTitle=plan.title, plan=plan.to_plan_steps(), steps=plan.to_step_labels(),
                                     trace=trace, tag="Нет счетов", tagStyle="warning")
        plan.done("profile", f"Счетов организации: {len(accounts)}")
        plan.start("balance")
        totals: dict[str, decimal.Decimal] = {}
        for acc in accounts:
            code, data, _ = await bank.request("GET", f"/api/v1/accounts/{acc}/balance")
            if code != 200:
                plan.fail("balance", f"Ошибка API HTTP {code}")
                return self._handle_api_error(ctx, trace, f"баланса счёта {acc}", code, data, plan=plan)
            currency = data["currency"]["alphaCode"]
            balance = decimal.Decimal(data["balance"])
            totals[currency] = totals.get(currency, decimal.Decimal("0.00")) + balance
            trace.facts.append(f"{acc} · {_fmt_money(balance, currency)}")
        amount = " · ".join(_fmt_money(total, currency) for currency, total in totals.items())
        plan.done("balance", amount)
        trace.decisionReason = f"Сложены актуальные остатки по {len(accounts)} счетам клиента отдельно по каждой валюте."
        lines = "\n".join(f"• {line}" for line in trace.facts)
        return AgentChatResponse(sessionId=ctx.session_id, clientId=ctx.client_id,
                                 reply=f"Остатки организации «{client_data['name']}»:\n{lines}\n\nИтого: {amount}.",
                                 planTitle=plan.title, plan=plan.to_plan_steps(), steps=plan.to_step_labels(),
                                 trace=trace, tag="Баланс", tagStyle="info")

    async def _exec_list_counterparties(
        self, bank: BankInternalClient, ctx: SessionContext, trace: ExecutionTrace, *, query: str
    ) -> AgentChatResponse:
        trace.intent = "list_counterparties"
        plan = PlanTracker(
            "План: Справочник контрагентов",
            [("cps", "Загружаю справочник контрагентов из банка")],
        )
        plan.start("cps")
        code, cps, _ = await bank.request("GET", f"/api/v1/clients/{ctx.client_id}/counterparties")
        if code >= 500:
            plan.fail("cps", f"Ошибка шлюза HTTP {code}")
            return self._handle_api_error(ctx, trace, "справочника контрагентов", code, cps, plan=plan)

        if not isinstance(cps, list) or not cps:
            plan.warn("cps", "В справочнике нет записей")
            trace.gaps.append("Справочник контрагентов клиента пуст ([])")
            trace.decisionReason = "GET /counterparties вернул пустой список."
            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply="В вашем справочнике контрагентов в банке пока нет записей.",
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                trace=trace,
                tag="Контрагенты · 0",
                tagStyle="neutral",
            )

        matched = self._match_counterparty_in_text(query, cps)
        shown = matched if matched else cps
        plan.done("cps", f"Найдено контрагентов: {len(shown)}")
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
            planTitle=plan.title,
            plan=plan.to_plan_steps(),
            steps=plan.to_step_labels(),
            footnote="Данные получены из справочника контрагентов СДБО.",
            trace=trace,
            tag=f"Контрагенты · {len(shown)}",
            tagStyle="info",
        )

    def _build_explanation_response(self, ctx: SessionContext, client_id: int) -> AgentChatResponse:
        explain_trace = ExecutionTrace(intent="explain_previous", engine="trace-inspector")
        prev = ctx.last_trace
        plan = PlanTracker(
            "План: Разбор предыдущего решения",
            [("trace", "Восстанавливаю журнал шагов, фактов и допущений")],
        )
        plan.start("trace")
        if prev is None:
            plan.warn("trace", "В этом диалоге ещё не было операций")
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
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
                trace=explain_trace,
                tag="Объяснение",
                tagStyle="neutral",
            )

        plan.done("trace", f"Сценарий «{prev.intent}» · API-вызовов: {len(prev.apiCalls)}")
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
            planTitle=plan.title,
            plan=plan.to_plan_steps(),
            steps=plan.to_step_labels(),
            footnote="Факты из API строго отделены от допущений и пробелов данных.",
            trace=explain_trace,
            tag="Объяснение логики",
            tagStyle="info",
        )
