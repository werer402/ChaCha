"""Multi-step ReAct Banking Agent powered by claude-sonnet-4-6 via OpenAI-compatible API."""
from __future__ import annotations

import datetime as dt
import decimal
import json
import re
from typing import Any

from .audit import AuditLogger
from .llm_config import LlmConfigStore
from .schemas import AgentChatResponse, AgentDraftCard, ExecutionTrace


def _extract_json_object(raw: str) -> dict[str, Any] | None:
    text = raw.strip()
    # Strip optional markdown code fences ```json ... ```
    fence_match = re.search(r"```(?:json)?\s*(\{.*?\})\s*```", text, re.S)
    if fence_match:
        text = fence_match.group(1).strip()
    else:
        start = text.find("{")
        end = text.rfind("}")
        if start != -1 and end != -1 and end > start:
            text = text[start : end + 1]
    try:
        parsed = json.loads(text)
        return parsed if isinstance(parsed, dict) else None
    except Exception:
        return None


def _compact_doc_view(doc: dict[str, Any]) -> dict[str, Any]:
    attrs = {
        a["enumName"]: a["value"]
        for a in doc.get("attributes", [])
        if a.get("enumName") and a.get("value") is not None
    }
    return {
        "documentId": doc.get("id"),
        "statusId": doc.get("status", {}).get("id"),
        "statusName": doc.get("status", {}).get("name"),
        "date": attrs.get("COMMON_COLUMNS_DOC_DATE"),
        "docNumber": attrs.get("COMMON_COLUMNS_DOC_NUMBER"),
        "customerAccount": attrs.get("COMMON_COLUMNS_CUSTOMER_ACCOUNT"),
        "counterparty": attrs.get("COMMON_COLUMNS_CONTRAGENT"),
        "counterpartyUnp": attrs.get("COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER"),
        "counterpartyAccount": attrs.get("COMMON_COLUMNS_CONTRAGENT_ACCOUNT"),
        "counterpartyBank": attrs.get("CONTRAGENT_BANK_NAME"),
        "counterpartyBic": attrs.get("COMMON_COLUMNS_CONTRAGENT_BANK_BIC"),
        "amount": attrs.get("COMMON_COLUMNS_AMOUNT"),
        "currency": "BYN",
        "purpose": attrs.get("PAYMENT_PURPOSE"),
    }


REACT_SYSTEM_PROMPT = """Ты — ChaCha, банковский ИИ-агент управления бизнес-банком ИП и ЮЛ в системе СДБО ОАО «Сбер Банк» г. Минск (БИК BPSBBY2X).
Текущая дата: {today_iso}. Активный клиент ID: {client_id}. Предпочитаемый счёт в UI: {preferred_account}.

ЖЁСТКИЕ БАНКОВСКИЕ ПРАВИЛА И РЕГУЛЯТОРИКА:
1. НИКОГДА не выдумывай балансы, реквизиты, УНП, IBAN, суммы или историю операций. Все данные получай ТОЛЬКО через вызов инструментов API!
2. У тебя НЕТ права и НЕТ инструмента для подписания или отправки денег. Чтобы подготовить платёж или повтор платежа, вызови `create_payment_draft`: он создаст черновик в СДБО (статус 17010 «Готов к подписанию»). После этого покажи реквизиты в `reply` и напиши: «Черновик платежа подготовлен. Проверьте реквизиты и подтвердите отправку одноразовым SMS-кодом». НИКОГДА не пиши, что деньги уже переведены!
3. При неполном или двусмысленном запросе на перевод (например, «переведи денег» без получателя или суммы): НЕ вызывай `create_payment_draft`! Сначала вызови `list_counterparties`, чтобы подсказать клиенту доступных контрагентов, и задай чёткий уточняющий вопрос (получатель + сумма в BYN).
4. При запросе поиска или повтора без указания контрагента («найди последний платёж поставщику», «повтори платёж»), если в `search_documents` несколько разных контрагентов — перечисли их и попроси уточнить, кого именно выбрать.
5. При отрицательной или нулевой сумме — сразу откажи без вызова `create_payment_draft` и попроси положительную сумму (> 0.00 BYN).
6. Для финансового прогноза («хватит ли денег до конца месяца?»): обязательно вызови `get_client_profile` → `get_account_balance` (по всем счетам клиента) → `search_documents`. Приведи конкретные цифры (текущий баланс, сумма прошлых/ожидаемых регулярных списаний, черновики на подпись, прогнозный остаток или кассовый разрыв). Явно раздели ФАКТЫ (из API), ДОПУЩЕНИЯ и ПРОБЕЛЫ ДАННЫХ (если история операций пуста — 0 документов — прямо укажи, что без истории регулярные расходы оценить нельзя).
7. При ошибке API (HTTP 500): не показывай стектрейс и не выдумывай цифры — понятно объясни, какой сервис временно недоступен, и предложи альтернативу (повторить через минуту, проверить вкладку «Документы» или отключить симуляцию ошибки 500 в «Пульте жюри»).
8. При вопросе «Почему ты так решил?» / «Объясни»: опираясь на `previous_trace`, подробно воспроизведи: 1) какие эндпоинты API вызывались и их статус-коды; 2) подтверждённые факты с цифрами; 3) принятые допущения; 4) пробелы данных / ошибки и логику вывода.
9. Терминология СДБО: платёж — это электронный платёжный документ (ЭПД PAYDOCBY). Статус «Принят банком» (17020) означает приём АБС и формирование ISO 20022 MX pain.001 для BISS, а не мгновенное зачисление получателю.

ДОСТУПНЫЕ ИНСТРУМЕНТЫ (вызывай по одному за шаг):
- `get_client_profile`: args `{}` → профиль клиента и список его счетов IBAN.
- `get_account_balance`: args `{"account_number": "BY..."}` → актуальный баланс счёта в BYN.
- `list_counterparties`: args `{"name": "опционально", "unp": "опционально"}` → справочник контрагентов клиента с их УНП, IBAN и БИК.
- `search_documents`: args `{"date_from": "YYYY-MM-DD (опц.)", "date_to": "YYYY-MM-DD (опц.)", "limit": 50}` → история платёжных документов клиента.
- `create_payment_draft`: args `{"customer_account": "BY...", "counterparty_name": "...", "counterparty_unp": "9 цифр", "counterparty_account": "BY...", "counterparty_bank": "...", "counterparty_bic": "BPSBBY2X", "amount": "840.50", "purpose": "..."}` → создаёт и заполняет черновик ЭПД (POST /documents + PATCH /documents/{id}). Вызывай ТОЛЬКО когда известны точный получатель, его IBAN/УНП, счёт списания и положительная сумма!

ФОРМАТ ОТВЕТА — СТРОГО ОДИН JSON-ОБЪЕКТ БЕЗ ТЕКСТА ВОКРУГ:
Вариант А (нужен вызов инструмента API):
{"type": "tool_call", "thought": "кратко зачем вызов", "tool": "имя_инструмента", "args": {...}}

Вариант Б (готов финальный ответ пользователю):
{
  "type": "final",
  "intent": "search_transactions | repeat_payment | create_payment | cashflow_forecast | check_balance | ambiguous_payment_request | invalid_params | api_error | explain_previous | general_help",
  "reply": "Текст ответа предпринимателю на русском языке (чёткий, по делу, с конкретными цифрами из API)",
  "footnote": "Краткая сноска об источнике данных API или правиле подтверждения по SMS",
  "tag": "Короткий тег до 22 симв. (напр. Поиск · ООО Альфа / Черновик · 840 BYN / Прогноз · хватает)",
  "tag_style": "info | warning | success | neutral",
  "facts": ["Факт 1 из API с конкретными цифрами", "Факт 2"],
  "assumptions": ["Явное допущение 1 (если применимо)"],
  "gaps": ["Пробел данных или ошибка API (если есть)"],
  "decision_reason": "Краткое обоснование логики решения"
}"""


async def run_claude_react_turn(
    *,
    llm_config: LlmConfigStore,
    bank_client: Any,
    ctx: Any,
    trace: ExecutionTrace,
    audit: AuditLogger,
    user_message: str,
    preferred_account: str | None,
    max_steps: int = 6,
) -> AgentChatResponse | None:
    if not llm_config.has_valid_key:
        return None

    today_iso = dt.date.today().isoformat()
    sys_content = (
        REACT_SYSTEM_PROMPT.replace("{today_iso}", today_iso)
        .replace("{client_id}", str(ctx.client_id))
        .replace("{preferred_account}", preferred_account or "не выбран (возьми первый счёт клиента)")
    )

    prev_trace_json = (
        json.dumps(ctx.last_trace.model_dump(), ensure_ascii=False)
        if ctx.last_trace is not None
        else "нет предыдущего хода"
    )

    messages: list[dict[str, str]] = [
        {"role": "system", "content": sys_content},
        {
            "role": "system",
            "content": f"Контекст предыдущего хода (previous_trace для вопросов «Почему ты так решил?»): {prev_trace_json}",
        },
    ]
    for h in ctx.history[-6:]:
        messages.append(h)
    messages.append({"role": "user", "content": user_message})

    created_draft: AgentDraftCard | None = None

    for step_idx in range(max_steps):
        raw_llm = await llm_config.chat_completion(messages)
        parsed = _extract_json_object(raw_llm)
        if parsed is None:
            if step_idx == 0:
                messages.append({"role": "assistant", "content": raw_llm})
                messages.append(
                    {
                        "role": "user",
                        "content": "Верни ответ СТРОГО в виде одного валидного JSON-объекта (type='tool_call' или type='final').",
                    }
                )
                continue
            return None

        msg_type = parsed.get("type")

        if msg_type == "tool_call":
            tool_name = str(parsed.get("tool", "")).strip()
            tool_args = parsed.get("args") or {}
            if not isinstance(tool_args, dict):
                tool_args = {}

            audit.log(
                "LLM_TOOL_CALL",
                f"{llm_config.model} → {tool_name}({json.dumps(tool_args, ensure_ascii=False)[:120]})",
                session_id=ctx.session_id,
                client_id=ctx.client_id,
                details={"model": llm_config.model, "tool": tool_name, "args": tool_args, "thought": parsed.get("thought")},
            )

            obs, draft_maybe = await _execute_react_tool(
                tool_name=tool_name,
                args=tool_args,
                bank=bank_client,
                client_id=ctx.client_id,
                preferred_account=preferred_account,
            )
            if draft_maybe is not None:
                created_draft = draft_maybe
                ctx.pending_draft = draft_maybe

            messages.append({"role": "assistant", "content": json.dumps(parsed, ensure_ascii=False)})
            messages.append(
                {
                    "role": "user",
                    "content": f"[OBSERVATION {tool_name}]: {json.dumps(obs, ensure_ascii=False)}",
                }
            )
            continue

        if msg_type == "final":
            trace.intent = str(parsed.get("intent") or "general_help")
            trace.engine = f"openai-compatible ({llm_config.model})"
            trace.facts = [str(x) for x in (parsed.get("facts") or [])]
            trace.assumptions = [str(x) for x in (parsed.get("assumptions") or [])]
            trace.gaps = [str(x) for x in (parsed.get("gaps") or [])]
            trace.decisionReason = str(parsed.get("decision_reason") or "")

            tag_style = str(parsed.get("tag_style") or "neutral")
            if tag_style not in ("info", "warning", "success", "neutral"):
                tag_style = "warning" if created_draft else "info"

            steps_labels = [c.summary for c in trace.apiCalls] or [f"LLM ({llm_config.model})"]
            reply_text = str(parsed.get("reply") or "").strip()
            if not reply_text:
                return None

            audit.log(
                "LLM_FINAL_ANSWER",
                f"{llm_config.model} сформировал ответ (intent={trace.intent}, API-шагов={len(trace.apiCalls)})",
                session_id=ctx.session_id,
                client_id=ctx.client_id,
                details={
                    "model": llm_config.model,
                    "intent": trace.intent,
                    "apiSteps": len(trace.apiCalls),
                    "hasDraft": created_draft is not None,
                },
            )

            return AgentChatResponse(
                sessionId=ctx.session_id,
                clientId=ctx.client_id,
                reply=reply_text,
                steps=steps_labels,
                footnote=parsed.get("footnote"),
                draft=created_draft,
                trace=trace,
                tag=str(parsed.get("tag") or "Диалог")[:28],
                tagStyle=tag_style,  # type: ignore[arg-type]
            )

    return None


async def _execute_react_tool(
    *,
    tool_name: str,
    args: dict[str, Any],
    bank: Any,
    client_id: int,
    preferred_account: str | None,
) -> tuple[dict[str, Any], AgentDraftCard | None]:
    if tool_name == "get_client_profile":
        code, data, req_id = await bank.request("GET", f"/api/v1/clients/{client_id}")
        return {"statusCode": code, "requestId": req_id, "data": data}, None

    if tool_name == "get_account_balance":
        iban = str(args.get("account_number") or preferred_account or "").strip()
        if not iban:
            return {"statusCode": 400, "error": "Укажите account_number (сначала вызови get_client_profile)"}, None
        code, data, req_id = await bank.request("GET", f"/api/v1/accounts/{iban}/balance")
        return {"statusCode": code, "requestId": req_id, "data": data}, None

    if tool_name == "list_counterparties":
        params: dict[str, Any] = {}
        if args.get("name"):
            params["name"] = str(args["name"])
        if args.get("unp"):
            params["unp"] = str(args["unp"])
        code, data, req_id = await bank.request(
            "GET", f"/api/v1/clients/{client_id}/counterparties", params=params
        )
        return {"statusCode": code, "requestId": req_id, "counterparties": data}, None

    if tool_name == "search_documents":
        params = {"docType": "PAYDOCBY", "limit": min(int(args.get("limit", 50)), 100)}
        if args.get("date_from"):
            params["dateFrom"] = str(args["date_from"])
        if args.get("date_to"):
            params["dateTo"] = str(args["date_to"])
        if args.get("status_id") is not None:
            params["statusId"] = int(args["status_id"])
        code, data, req_id = await bank.request(
            "GET", f"/api/v1/clients/{client_id}/documents", params=params
        )
        if code == 200 and isinstance(data, list):
            return {
                "statusCode": 200,
                "requestId": req_id,
                "count": len(data),
                "documents": [_compact_doc_view(d) for d in data],
            }, None
        return {"statusCode": code, "requestId": req_id, "error": data}, None

    if tool_name == "create_payment_draft":
        return {"statusCode": 409, "error": "Для платежа нужен отдельный проверяемый банковский сценарий."}, None

    return {"statusCode": 400, "error": f"Неизвестный инструмент: {tool_name}"}, None
