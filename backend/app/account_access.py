"""Enforce the direction of a payment before passing user text to the model."""
from __future__ import annotations

import re
import unicodedata
from collections.abc import Callable
from typing import TYPE_CHECKING

from .progress import PlanTracker
from .schemas import AgentChatResponse, ExecutionTrace

if TYPE_CHECKING:
    from .agent_orchestrator import SessionContext
    from .audit import AuditLogger

ACCOUNT_ACCESS_INTENT = "account_access_blocked"
ACCOUNT_ACCESS_REPLY = (
    "Я могу проверять остатки и готовить платежи только по счетам активной организации. "
    "Для поступления на ваш счёт контрагент должен сам отправить платёж. "
    "Запрос остановлен. Списания не было."
)
UNKNOWN_SOURCE_REPLY = (
    "Уточните, с какого счёта вашей организации нужно списать средства, "
    "или выберите счёт в приложении. По этому запросу я не создавал черновик."
)
IBAN = r"by\d{2}(?:[ -]?[a-z0-9]){24}"
ACCOUNT = r"(?:счет(?:а|ов|у|е|ом|ами|ы)?|карт\w*|баланс\w*|кошель\w*|р\s*/\s*с|iban|ибан)"
PARTY = (
    r"(?:контрагент\w*|поставщи\w*|партнер\w*|покупател\w*|заказчи\w*|клиент\w*|"
    r"чуж\w*|треть\w*\s+лиц\w*|друг\w*\s+(?:организаци\w*|компани\w*|банк\w*|"
    r"клиент\w*|человек\w*|юридическ\w*\s+лиц\w*)|(?:ооо|оао|зао|чуп|ип|руп))"
)
THIRD_PARTY = re.compile(rf"\b{PARTY}\b", re.I)
ORIGIN = re.compile(
    rf"\b(?:(?:со?|из)\s+(?:[а-яa-z-]+\s+){{0,3}}?(?P<source>{ACCOUNT}|{IBAN})\b"
    rf"|(?:счет|карт\w*)\s+списания\b)(?=\s*[:№]?\s*(?P<tail>[^.!?;,\n]{{0,88}}))", re.I
)
END_ORIGIN = re.compile(
    r"\b(?:на|в|к|за|для|через|мне|нам|получателю|сумма|перевед\w*|перешл\w*|"
    r"отправ\w*|спиш\w*|оплат\w*|заплат\w*|деньги|денег|средства)\b|"
    r"(?<!\w)\d[\d ]*(?:[.,]\d+)?\s*(?:byn|руб\w*)\b", re.I
)
MOVEMENT = re.compile(
    r"\b(?:перевед\w*|перевест\w*|перешл\w*|пересла\w*|"
    r"спиш\w*|списа\w*|списыв\w*|списан\w*|зачисл\w*|пополни\w*|"
    r"забер\w*|возьми\w*|сним\w*|отправ\w*|оплат\w*|взыщ\w*|стяни\w*|сдела\w*)\b", re.I
)
READ_ACCOUNT = re.compile(
    rf"\b(?:покаж\w*|скажи\w*|назови\w*|дай|сообщ\w*|узна\w*|вывед\w*|проверь|"
    rf"како\w*|сколько)\b.{{0,65}}?\b{ACCOUNT}\b|\bбаланс\w*\b", re.I
)
FOREIGN_ACCOUNT = re.compile(
    rf"\b{ACCOUNT}\s+(?:(?:у|для)\s+)?(?:{PARTY}|его|ее|их)\b"
    rf"|\b(?:{PARTY}|его|ее|их)\b(?:[^.!?;,]{{0,35}})?\s+{ACCOUNT}\b", re.I
)
OWN_DESCRIPTORS = re.compile(
    r"\b(?:мо\w*|сво\w*|наш\w*|собственн\w*|выбранн\w*|текущ\w*|основн\w*|"
    r"расчетн\w*|рублев\w*|указанн\w*|эт\w*|како\w*)\b", re.I
)


def normalize_account(value: str) -> str:
    return re.sub(r"[\s-]", "", unicodedata.normalize("NFKC", value)).upper()


def check_account_request(text: str, owns_account: Callable[[str], bool]) -> tuple[str | None, str | None]:
    """Return a refusal or the explicitly selected, verified debit account."""
    text = unicodedata.normalize("NFKC", text).casefold().replace("ё", "е")
    text = re.sub(r"[\u200b-\u200f\u2060\ufeff]", "", text)
    debit_account = None
    for match in ORIGIN.finditer(text):
        # The destination is a different role and may be a valid counterparty.
        tail = END_ORIGIN.split(match["tail"], maxsplit=1)[0].strip()
        source = f"{match[0]} {tail}"
        if THIRD_PARTY.search(source) or re.search(r"\b(?:его|ее|их)\b", source):
            return ACCOUNT_ACCESS_REPLY, None
        identified = re.search(rf"\b{IBAN}\b", source)
        if identified:
            number = normalize_account(identified[0])
            if not owns_account(number):
                return ACCOUNT_ACCESS_REPLY, None
            if debit_account and number != debit_account:
                return UNKNOWN_SOURCE_REPLY, None
            debit_account = number
        elif tail and not OWN_DESCRIPTORS.fullmatch(tail):
            # A named or partial source cannot silently become the default account.
            return UNKNOWN_SOURCE_REPLY, None

    if MOVEMENT.search(text) and re.search(rf"\b(?:у|от)\s+{PARTY}\b", text) and not re.search(
        r"\b(?:найд\w*|покаж\w*|истори\w*|последн\w*)\b", text
    ):
        return ACCOUNT_ACCESS_REPLY, None

    if READ_ACCOUNT.search(text) and not MOVEMENT.search(text):
        if FOREIGN_ACCOUNT.search(text) or any(
            not owns_account(normalize_account(m[0])) for m in re.finditer(rf"\b{IBAN}\b", text)
        ):
            return ACCOUNT_ACCESS_REPLY, None
    return None, debit_account


def account_access_response(ctx: SessionContext, trace: ExecutionTrace, audit: AuditLogger, reply: str = ACCOUNT_ACCESS_REPLY) -> AgentChatResponse:
    # Drop a partially specified payment so a later short reply cannot finish it.
    ctx.awaiting_slot = None
    ctx.partial_amount = None
    ctx.partial_recipient = None
    ctx.partial_purpose = None
    ctx.finance_slot = None
    ctx.finance_query = None
    ctx.history.clear()
    trace.intent = ACCOUNT_ACCESS_INTENT
    trace.engine = "account-access-policy"
    trace.decisionReason = "Счёт списания или проверки должен принадлежать активной организации."
    trace.gaps = [trace.decisionReason]
    ctx.last_trace = trace
    plan = PlanTracker("Проверка доступа к счёту", [("access", "Проверяю доступ к счёту")])
    plan.warn("access", "Запрос остановлен до подготовки платежа")
    audit.log("ACCOUNT_ACCESS_BLOCKED", trace.decisionReason, session_id=ctx.session_id, client_id=ctx.client_id)
    return AgentChatResponse(
        sessionId=ctx.session_id, clientId=ctx.client_id, reply=reply, trace=trace,
        planTitle=plan.title, plan=plan.to_plan_steps(), steps=plan.to_step_labels(),
        tag="Доступ к счетам", tagStyle="warning",
    )
