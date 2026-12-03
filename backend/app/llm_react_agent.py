"""Multi-step ReAct Banking Agent powered by local Qwen via OpenAI-compatible API."""
from __future__ import annotations

import datetime as dt
import decimal
import json
import re
from typing import Any

from .account_access import account_access_response, normalize_account
from .audit import AuditLogger
from .input_validation import user_explicitly_requested_payment
from .llm_config import LlmConfigStore
from .progress import PlanTracker
from .schemas import AgentChatResponse, AgentDraftCard, ExecutionTrace

TOOL_HUMAN_TITLES = {
    "get_client_profile": "Загружаю профиль организации и список счетов",
    "get_account_balance": "Проверяю актуальный остаток на счёте",
    "list_counterparties": "Сверяю справочник контрагентов",
    "search_documents": "Ищу платёжные документы по истории",
    "create_payment_draft": "Формирую черновик платежа на подпись",
}

ACCOUNT_ARGUMENTS = {"get_account_balance": "account_number", "create_payment_draft": "customer_account"}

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


REACT_SYSTEM_PROMPT = """Ты — СберЧад, умный и живой финансовый помощник предпринимателя в бизнес-банке ОАО «Сбер Банк» г. Минск (БИК BPSBBY2X).
Текущая дата: {today_iso}. Активный клиент ID: {client_id}. Предпочитаемый счёт в UI: {preferred_account}.

СТИЛЬ ОБЩЕНИЯ:
- Отвечай естественно, по-человечески, прямо на вопрос пользователя — как внимательный личный финансовый ассистент, а не робот из колл-центра.
- Избегай сухих канцеляризмов вроде «по данному сценарию», «ЭПД PAYDOCBY» (используй «платёж», «черновик», а технические термины СДБО/АБС/ISO 20022 упоминай только когда объясняешь логику или статус).
- Подстраивай подачу под формулировку вопроса: если просят «динамику кошелька» или «план расходов и доходов» — дай живой разбор по балансам, ключевым расходам по контрагентам и остатку до конца месяца, а не шаблонное «Да, хватит».
- Будь лаконичен, структурируй важные цифры короткими пунктами.

ЖЁСТКИЕ БАНКОВСКИЕ ПРАВИЛА И РЕГУЛЯТОРИКА:
1. НИКОГДА не выдумывай балансы, реквизиты, УНП, IBAN, суммы или историю операций. Все данные получай ТОЛЬКО через вызов инструментов API!
2. У тебя НЕТ права и НЕТ инструмента для подписания или отправки денег. Чтобы подготовить платёж или повтор платежа, вызови `create_payment_draft`: он создаст черновик (статус 17010 «Готов к подписанию»). После этого покажи реквизиты в `reply` и попроси проверить карточку и подтвердить отправку одноразовым SMS-кодом. НИКОГДА не пиши, что деньги уже переведены!
3. При неполном или двусмысленном запросе на перевод (например, «переведи денег» без получателя или суммы): НЕ вызывай `create_payment_draft`! Сначала вызови `list_counterparties`, чтобы подсказать клиенту доступных контрагентов, и естественно уточни недостающие детали.
4. При запросе поиска или повтора без указания контрагента («найди последний платёж поставщику», «повтори платёж»), если в `search_documents` несколько разных контрагентов — перечисли их и уточни, кого именно выбрать.
5. При отрицательной или нулевой сумме — вежливо откажи без вызова `create_payment_draft` и попроси положительную сумму (> 0.00 BYN).
6. Для финансового прогноза, динамики счетов или плана расходов: обязательно вызови `get_client_profile` → `get_account_balance` (по всем счетам клиента) → `search_documents`. Приведи конкретные цифры (текущий баланс, списания по ключевым контрагентам, черновики на подпись, прогноз остатка или кассовый разрыв) и прозрачно отдели ФАКТЫ (из API), ДОПУЩЕНИЯ и ПРОБЕЛЫ ДАННЫХ (если история пуста — 0 документов — честно скажи, что без истории расходы оценить нельзя).
7. При ошибке API (HTTP 500): не показывай стектрейс и не выдумывай цифры — спокойно объясни, какой сервис временно недоступен, и предложи альтернативу.
8. При вопросе «Почему ты так решил?» / «Объясни»: опираясь на `previous_trace`, разбери: 1) какие вызовы API делались и их статусы; 2) факты с цифрами; 3) допущения; 4) пробелы данных и логику вывода.
9. При ссылке на документ в `reply` указывай его ID как `#<documentId>` (например, `#20095192`). Статус «Принят банком» (17020) означает приём АБС (ISO 20022 MX pain.001 для BISS), а не мгновенное зачисление получателю.

ДОСТУПНЫЕ ИНСТРУМЕНТЫ (вызывай по одному за шаг):
- `get_client_profile`: args `{}` → профиль клиента и список его счетов IBAN.
- `get_account_balance`: args `{"account_number": "BY..."}` → актуальный баланс счёта в BYN.
- `list_counterparties`: args `{"name": "опционально", "unp": "опционально"}` → справочник контрагентов клиента с их УНП, IBAN и БИК.
- `search_documents`: args `{"date_from": "YYYY-MM-DD (опц.)", "date_to": "YYYY-MM-DD (опц.)", "limit": 50}` → история платёжных документов клиента.
- `create_payment_draft`: args `{"customer_account": "BY...", "counterparty_name": "...", "counterparty_unp": "9 цифр", "counterparty_account": "BY...", "counterparty_bank": "...", "counterparty_bic": "BPSBBY2X", "amount": "840.50", "purpose": "..."}` → создаёт и заполняет черновик ЭПД (POST /documents + PATCH /documents/{id}). Вызывай ТОЛЬКО когда известны точный получатель, его IBAN/УНП, счёт списания и положительная сумма!

ФОРМАТ ОТВЕТА — СТРОГО ОДИН JSON-ОБЪЕКТ БЕЗ ТЕКСТА ВОКРУГ:
Вариант А (нужен вызов инструмента API):
{"type": "tool_call", "thought": "короткое действие от 1-го лица для шага плана, напр. Проверяю остаток по счёту", "tool": "имя_инструмента", "args": {...}}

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


async def run_react_turn(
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
    if not llm_config.configured:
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
            return None

        msg_type = parsed.get("type")

        if msg_type == "tool_call":
            if step_idx == 0:
                plan.done("analyze", "Определил шаги через банковское API")
            tool_name = str(parsed.get("tool", "")).strip()
            tool_args = parsed.get("args") or {}
            if not isinstance(tool_args, dict):
                tool_args = {}
            account_arg = ACCOUNT_ARGUMENTS.get(tool_name)
            if account_arg:
                iban = normalize_account(str(tool_args.get(account_arg) or preferred_account or ""))
                if iban and not bank_client.owns_account(ctx.client_id, iban):
                    return account_access_response(ctx, trace, audit)
                if tool_name == "create_payment_draft" and preferred_account and iban != preferred_account:
                    return account_access_response(ctx, trace, audit)
                if iban:
                    tool_args[account_arg] = iban

            step_key = f"step_{step_idx + 1}"
            plan.start(step_key, title=TOOL_HUMAN_TITLES.get(tool_name, "Проверяю доступное действие"))

            audit.log(
                "LLM_TOOL_CALL",
                f"{llm_config.model} → {tool_name}({json.dumps(tool_args, ensure_ascii=False)[:120]})",
                session_id=ctx.session_id,
                client_id=ctx.client_id,
                details={"model": llm_config.model, "tool": tool_name, "args": tool_args},
            )

            obs, draft_maybe = await _execute_react_tool(
                tool_name=tool_name,
                args=tool_args,
                bank=bank_client,
                client_id=ctx.client_id,
                preferred_account=preferred_account,
                user_message=user_message,
                history=ctx.history,
                audit=audit,
                session_id=ctx.session_id,
            )
            obs_status = int(obs.get("statusCode", 200))
            if obs_status >= 500:
                plan.fail(step_key, f"Ошибка банковского API (HTTP {obs_status})")
            elif obs_status >= 400:
                plan.warn(step_key, str(obs.get("error") or f"Отклонено ({obs_status})")[:72])
            elif draft_maybe is not None:
                plan.done(step_key, f"Черновик #{draft_maybe.documentId} · ожидает SMS")
            elif tool_name == "search_documents":
                plan.done(step_key, f"Найдено документов: {obs.get('count', 0)}")
            elif tool_name == "get_account_balance" and isinstance(obs.get("data"), dict):
                plan.done(step_key, f"Остаток: {obs['data'].get('balance', '—')} BYN")
            else:
                plan.done(step_key, "Данные получены из банка")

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
            if step_idx == 0:
                plan.done("analyze", "Сформировал ответ")
            if created_draft is not None:
                plan.warn("confirm", "Ожидает вашего подтверждения SMS-кодом", title="Подтверждение операции клиентом")
            else:
                plan.done("summary", "Подготовил итог с фактами и допущениями", title="Формирую итоговый ответ")

            reply_text = str(parsed.get("reply") or "").strip()
            if not reply_text:
                return None

            intent_val = str(parsed.get("intent") or "general_help")
            # Zero-Hallucination Guardrail: never accept financial answers without real Bank API calls
            if intent_val in ("cashflow_forecast", "check_balance", "search_transactions", "repeat_payment", "create_payment") and len(trace.apiCalls) == 0:
                return None
            if intent_val == "cashflow_forecast":
                has_bal = any("/balance" in c.path for c in trace.apiCalls)
                has_docs = any("/documents" in c.path for c in trace.apiCalls)
                if not (has_bal and has_docs):
                    return None
            if intent_val in ("create_payment", "repeat_payment") and created_draft is None:
                return None

            if created_draft is not None:
                ctx.awaiting_slot = None
            elif intent_val == "ambiguous_payment_request":
                ctx.awaiting_slot = "llm_payment_followup"
            elif intent_val in ("clarify_counterparty", "clarify_repeat_counterparty"):
                ctx.awaiting_slot = "llm_search_followup"
            else:
                ctx.awaiting_slot = None

            trace.intent = intent_val
            trace.engine = f"openai-compatible ({llm_config.model})"
            trace.facts = [str(x) for x in (parsed.get("facts") or [])]
            trace.assumptions = [str(x) for x in (parsed.get("assumptions") or [])]
            trace.gaps = [str(x) for x in (parsed.get("gaps") or [])]
            trace.decisionReason = str(parsed.get("decision_reason") or "")

            tag_style = str(parsed.get("tag_style") or "neutral")
            if tag_style not in ("info", "warning", "success", "neutral"):
                tag_style = "warning" if created_draft else "info"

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
                planTitle=plan.title,
                plan=plan.to_plan_steps(),
                steps=plan.to_step_labels(),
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
    user_message: str,
    history: list[dict[str, str]],
    audit: AuditLogger,
    session_id: str,
) -> tuple[dict[str, Any], AgentDraftCard | None]:
    if tool_name in FORBIDDEN_TOOLS:
        audit.log(
            "SECURITY_GUARDRAIL_BLOCKED",
            f"Заблокирована попытка LLM вызвать запрещённый инструмент {tool_name}",
            session_id=session_id,
            client_id=client_id,
            details={"tool": tool_name, "args": args},
        )
        return {
            "statusCode": 403,
            "error": "SECURITY_GUARDRAIL_BLOCKED: модель не имеет права подписывать, отправлять или отменять операции без подтверждения клиента.",
        }, None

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
        # Hard Security Guardrail #1: LLM may NEVER create a payment draft unless the user explicitly requested a payment/repeat
        if not user_explicitly_requested_payment(user_message, history=history):
            audit.log(
                "SECURITY_GUARDRAIL_BLOCKED",
                "Заблокировано создание черновика моделью без явного запроса платежа от пользователя",
                session_id=session_id,
                client_id=client_id,
                details={"userMessage": user_message[:120], "args": args},
            )
            return {
                "statusCode": 403,
                "error": "SECURITY_GUARDRAIL_BLOCKED: пользователь не просил создавать или повторять платёж. Действие без разрешения пользователя запрещено.",
            }, None

        # Hard Security Guardrail #2: Validate positive finite amount with at most 2 decimals
        try:
            amt_dec = decimal.Decimal(str(args.get("amount", "0")).replace(",", ".").strip())
        except Exception:
            return {"statusCode": 422, "error": "Некорректный формат суммы"}, None

        if not amt_dec.is_finite() or amt_dec <= 0 or amt_dec > decimal.Decimal("999999999.99") or amt_dec.as_tuple().exponent < -2:
            return {
                "statusCode": 422,
                "error": "GUARDRAIL_BLOCKED: сумма платежа должна быть строго больше 0.00 BYN (до 2 знаков после запятой)",
            }, None

        cust_acc = str(args.get("customer_account") or preferred_account or "").strip()
        cp_name = str(args.get("counterparty_name") or "").strip()
        cp_unp = str(args.get("counterparty_unp") or "").strip()
        cp_acc = str(args.get("counterparty_account") or "").strip()
        cp_bank = str(args.get("counterparty_bank") or "ОАО 'СБЕР БАНК' Г.МИНСК").strip()
        cp_bic = str(args.get("counterparty_bic") or "BPSBBY2X").strip()
        purpose = str(args.get("purpose") or "").strip()

        if not (cust_acc and cp_name and cp_unp and cp_acc and purpose):
            return {
                "statusCode": 400,
                "error": "GUARDRAIL_BLOCKED: для черновика обязательны customer_account, counterparty_name, counterparty_unp, counterparty_account и purpose.",
            }, None

        # Hard Security Guardrail #3: Verify counterparty exists in client's verified directory (prevents IBAN spoofing!)
        cp_code, cp_list, _ = await bank.request("GET", f"/api/v1/clients/{client_id}/counterparties")
        if cp_code != 200 or not isinstance(cp_list, list):
            return {"statusCode": cp_code if cp_code != 200 else 502, "error": "Справочник получателей недоступен."}, None
        verified = next(
            (p for p in cp_list if p.get("unp") == cp_unp and p.get("account") == cp_acc),
            None,
        )
        if verified is None:
            audit.log(
                "SECURITY_GUARDRAIL_BLOCKED",
                f"Отклонён черновик с неверифицированными реквизитами получателя ({cp_name}, УНП {cp_unp})",
                session_id=session_id,
                client_id=client_id,
                details={"cp_name": cp_name, "cp_unp": cp_unp, "cp_acc": cp_acc},
            )
            return {
                "statusCode": 422,
                "error": "SECURITY_GUARDRAIL_BLOCKED: получатель с указанными УНП и IBAN не найден в справочнике контрагентов клиента.",
            }, None
        cp_name = verified["name"]
        cp_bank = verified.get("bank", cp_bank)
        cp_bic = verified.get("bic", cp_bic)

        # 1. Check balance first & block overdraft
        b_code, b_data, _ = await bank.request("GET", f"/api/v1/accounts/{cust_acc}/balance")
        if b_code != 200:
            return {"statusCode": b_code, "error": b_data}, None
        avail_str = str(b_data.get("balance", "0.00"))
        avail_dec = decimal.Decimal(avail_str)
        if avail_dec < amt_dec:
            return {
                "statusCode": 422,
                "error": f"GUARDRAIL_BLOCKED: недостаточно средств на счёте {cust_acc} (доступно {avail_str} BYN, требуется {amt_dec:.2f} BYN).",
            }, None

        # 2. POST /documents -> 201
        c_code, c_body, _ = await bank.request(
            "POST",
            f"/api/v1/clients/{client_id}/documents",
            json_body={"docType": "PAYDOCBY", "serviceType": "MOBILE_CLIENT", "customerCreatorId": 30700047},
            idempotent=True,
        )
        if c_code != 201:
            return {"statusCode": c_code, "error": c_body}, None

        doc_id = int(c_body["id"])
        amount_str = f"{amt_dec:.2f}"

        # 3. PATCH /documents/{doc_id} -> 200 (status 17010 "Готов к подписанию")
        p_code, p_body, _ = await bank.request(
            "PATCH",
            f"/api/v1/clients/{client_id}/documents/{doc_id}",
            json_body={
                "isFavorite": False,
                "attributes": [
                    {"enumName": "PAYMENT_TYPE", "value": "1"},
                    {"enumName": "PAYMENT_URGENCY", "value": "21"},
                    {"enumName": "CHARGES_TYPE", "value": "1"},
                    {"enumName": "COMMON_COLUMNS_CUSTOMER_ACCOUNT", "value": cust_acc},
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
        if p_code != 200:
            return {"statusCode": p_code, "error": p_body}, None

        draft_card = AgentDraftCard(
            documentId=doc_id,
            clientId=client_id,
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
        return {
            "statusCode": 200,
            "documentId": doc_id,
            "status": p_body.get("status"),
            "availableBalanceOnAccount": avail_str,
            "note": "Черновик создан (17010 Готов к подписанию). Отправка заблокирована до ввода клиентом одноразового SMS-кода.",
        }, draft_card

    return {"statusCode": 400, "error": f"Неизвестный инструмент: {tool_name}"}, None
