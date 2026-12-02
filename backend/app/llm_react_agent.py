"""Multi-step ReAct Banking Agent powered by local Qwen via OpenAI-compatible API."""
from __future__ import annotations

import datetime as dt
import json
import re
from typing import Any

from .audit import AuditLogger
from .llm_config import LlmConfigStore
from .progress import PlanTracker
from .schemas import ExecutionTrace

TOOL_HUMAN_TITLES = {
    "get_client_profile": "Загружаю профиль организации и список счетов",
    "get_account_balance": "Проверяю актуальный остаток на счёте",
    "list_counterparties": "Сверяю справочник контрагентов",
    "search_documents": "Ищу платёжные документы по истории",
    "create_payment_draft": "Формирую черновик платежа на подпись",
}

FORBIDDEN_TOOLS = {"sign_document", "request_sms", "cancel_draft", "transfer_money", "send_payment"}


def _extract_json_object(raw: str) -> dict[str, Any] | None:
    text = re.sub(r"<think>.*?</think>", "", raw, flags=re.S).strip()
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


REACT_SYSTEM_PROMPT = """Ты планируешь запросы банковского помощника СберЧад.
Текущая дата: {today_iso}. Активный клиент: {client_id}. Счёт текущего чата: {preferred_account}.
Используй только счёт текущего чата. Сервер проверяет реквизиты платежа и формирует ответ клиенту.

Выбери один шаг. Ответ должен быть одним JSON-объектом:
{"type": "tool_call", "tool": "имя инструмента", "args": {}}
или {"type": "final"}, если можно передать запрос серверу для ответа.

- get_client_profile {} — профиль клиента.
- get_account_balance {"account_number": "BY..."} — баланс счёта текущего чата.
- list_counterparties {"name": "...", "unp": "..."} — поиск в справочнике. Оба фильтра необязательны.
- search_documents {"date_from": "YYYY-MM-DD", "date_to": "YYYY-MM-DD", "limit": 50} — история платежей. Фильтры необязательны.
- create_payment_draft {} — передай явный запрос пользователя на платёж или повтор серверу. Сервер возьмёт сумму и получателя из запроса пользователя.

Для подписания или отправки платежа инструментов нет. Для уточнения недостающих реквизитов передай запрос серверу.
После получения нужных данных или ошибки банка верни {"type": "final"}.
"""


async def run_react_turn(
    *,
    llm_config: LlmConfigStore,
    bank_client: Any,
    ctx: Any,
    trace: ExecutionTrace,
    audit: AuditLogger,
    user_message: str,
    preferred_account: str | None,
    payment_requested: bool,
    max_steps: int = 6,
) -> bool:
    if not llm_config.configured:
        return False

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

    plan = PlanTracker("План анализа и выполнения", [("analyze", "Анализирую запрос и составляю план")])
    plan.start("analyze")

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
            return False

        msg_type = parsed.get("type")

        if msg_type == "tool_call":
            if step_idx == 0:
                plan.done("analyze", "Определил шаги через банковское API")
            tool_name = str(parsed.get("tool", "")).strip()
            tool_args = parsed.get("args") or {}
            if not isinstance(tool_args, dict):
                tool_args = {}
            step_key = f"step_{step_idx + 1}"
            plan.start(step_key, title=TOOL_HUMAN_TITLES.get(tool_name, "Проверяю действие"))

            audit.log(
                "LLM_TOOL_CALL",
                f"{llm_config.model} → {tool_name}({json.dumps(tool_args, ensure_ascii=False)[:120]})",
                session_id=ctx.session_id,
                client_id=ctx.client_id,
                details={"model": llm_config.model, "tool": tool_name, "args": tool_args},
            )

            if tool_name == "create_payment_draft" and payment_requested:
                plan.done(step_key, "Передаю запрос серверу для проверки реквизитов")
                return True

            obs = await _execute_read_tool(
                tool_name=tool_name,
                args=tool_args,
                bank=bank_client,
                client_id=ctx.client_id,
                preferred_account=preferred_account,
                audit=audit,
                session_id=ctx.session_id,
            )
            obs_status = int(obs.get("statusCode", 200))
            if obs_status >= 500:
                plan.fail(step_key, f"Ошибка банковского API (HTTP {obs_status})")
            elif obs_status >= 400:
                plan.warn(step_key, str(obs.get("error") or f"Отклонено ({obs_status})")[:72])
            elif tool_name == "search_documents":
                plan.done(step_key, f"Найдено документов: {obs.get('count', 0)}")
            elif tool_name == "get_account_balance" and isinstance(obs.get("data"), dict):
                plan.done(step_key, f"Остаток: {obs['data'].get('balance', '—')} BYN")
            else:
                plan.done(step_key, "Данные получены из банка")

            messages.append({"role": "assistant", "content": json.dumps(parsed, ensure_ascii=False)})
            messages.append(
                {
                    "role": "user",
                    "content": f"[OBSERVATION {tool_name}]: {json.dumps(obs, ensure_ascii=False)}",
                }
            )
            continue

        if msg_type == "final":
            if step_idx == 0:
                plan.done("analyze", "Передаю запрос серверу")
            audit.log(
                "LLM_PLAN_READY", f"{llm_config.model} передал запрос серверу",
                session_id=ctx.session_id, client_id=ctx.client_id, details={"apiSteps": len(trace.apiCalls)},
            )
            return True

    return False


async def _execute_read_tool(
    *,
    tool_name: str,
    args: dict[str, Any],
    bank: Any,
    client_id: int,
    preferred_account: str | None,
    audit: AuditLogger,
    session_id: str,
) -> dict[str, Any]:
    if tool_name in FORBIDDEN_TOOLS or tool_name == "create_payment_draft":
        audit.log(
            "SECURITY_GUARDRAIL_BLOCKED",
            f"Действие модели {tool_name} отклонено",
            session_id=session_id,
            client_id=client_id,
            details={"tool": tool_name, "args": args},
        )
        return {"statusCode": 403, "error": "Для банковского действия нужен явный запрос и проверка на сервере."}

    if tool_name == "get_client_profile":
        code, data, req_id = await bank.request("GET", f"/api/v1/clients/{client_id}")
        return {"statusCode": code, "requestId": req_id, "data": data}

    if tool_name == "get_account_balance":
        iban = str(args.get("account_number") or preferred_account or "").strip()
        if not iban:
            return {"statusCode": 400, "error": "Укажите account_number (сначала вызови get_client_profile)"}
        code, data, req_id = await bank.request("GET", f"/api/v1/accounts/{iban}/balance")
        return {"statusCode": code, "requestId": req_id, "data": data}

    if tool_name == "list_counterparties":
        params: dict[str, Any] = {}
        if args.get("name"):
            params["name"] = str(args["name"])
        if args.get("unp"):
            params["unp"] = str(args["unp"])
        code, data, req_id = await bank.request(
            "GET", f"/api/v1/clients/{client_id}/counterparties", params=params
        )
        return {"statusCode": code, "requestId": req_id, "counterparties": data}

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
            }
        return {"statusCode": code, "requestId": req_id, "error": data}

    return {"statusCode": 400, "error": "Неизвестный инструмент."}
