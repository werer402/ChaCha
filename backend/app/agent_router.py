"""Agent, SMS Confirmation, Audit Log, and Jury Fault Injection routers."""
from __future__ import annotations

import asyncio
import datetime as dt
import json
import logging
import uuid
from typing import Annotated, Any

import httpx
from fastapi import APIRouter, HTTPException, Query
from fastapi.responses import StreamingResponse

from .agent_orchestrator import DEMO_JWT, AgentOrchestrator, BankInternalClient
from .finance_data import bank_today
from .finance_workflows import AnalysisQuery, FinanceError, overview, read
from .audit import AuditLogger
from .bank_store import BankStore
from .progress import event_receiver
from .schemas import (
    AgentCancelRequest,
    AgentChatRequest,
    AgentChatResponse,
    AgentConfirmSmsRequest,
    AgentConfirmSmsResponse,
    AgentSmsRequest,
    ApiCallTrace,
    ExecutionTrace,
    AuditEntry,
    DocumentStatus,
    FaultConfig,
    FinanceOverview,
    PayrollPreview,
    LlmConfigUpdateRequest,
    PlanStep,
    RequestSmsResponse,
)


def create_agent_and_demo_router(
    asgi_app: Any,
    store: BankStore,
    audit: AuditLogger,
    orchestrator: AgentOrchestrator,
) -> APIRouter:
    router = APIRouter(tags=["AI Agent & Jury Controls"])

    @router.get("/api/agent/workspace")
    async def agent_workspace(clientId: int, sessionId: str, account: str | None = None) -> dict:
        ctx = orchestrator.get_session(sessionId, clientId, account)
        profile = store.get_client(clientId, ctx.account)
        if ctx.account is None:
            return {"name": profile["name"], "accounts": [], "documents": [], "counterparties": [], "templates": []}
        documents = []
        for doc in store.list_documents(clientId, limit=30, account=ctx.account):
            fields = {a["enumName"]: a["value"] or "" for a in doc["attributes"]}
            documents.append({
                "id": doc["id"], "status": doc["status"]["name"],
                "name": fields.get("COMMON_COLUMNS_CONTRAGENT") or "Платёжное поручение",
                "amount": fields.get("COMMON_COLUMNS_AMOUNT", ""),
                "date": fields.get("COMMON_COLUMNS_DOC_DATE", ""),
                "purpose": fields.get("PAYMENT_PURPOSE", ""),
            })
        return {
            "name": profile["name"],
            "accounts": [store.get_balance(number) for number in profile.get("accounts", [])],
            "documents": documents,
            "counterparties": store.list_counterparties(clientId),
            "templates": store.list_template_drafts(clientId, sessionId),
        }

    @router.get("/api/agent/analysis", response_model=FinanceOverview)
    async def agent_analysis(clientId: int, days: Annotated[int, Query(ge=1, le=90)] = 30,
                             account: str | None = None) -> FinanceOverview:
        trace = ExecutionTrace(intent="analysis_dashboard", engine="bank-api")
        bank = BankInternalClient(asgi_app, str(uuid.uuid4()), trace)
        try:
            return await overview(bank, clientId, orchestrator.demo_date or bank_today(), AnalysisQuery("accounts", days, account))
        except FinanceError as error:
            raise HTTPException(error.status, detail=error.data.get("message", "Не удалось получить данные для анализа.")) from error

    async def payroll_summary(client_id: int, period: dt.date, account: str | None, session_id: str | None = None) -> dict:
        trace = ExecutionTrace(intent="payroll_screen", engine="bank-api")
        ctx = orchestrator.get_session(session_id, client_id, account) if session_id else None
        if ctx is not None and ctx.account is None:
            raise HTTPException(422, detail="Откройте расчётный счёт для выплаты зарплаты.")
        bank = BankInternalClient(asgi_app, session_id or str(uuid.uuid4()), trace, scope=ctx)
        params = {"period": period.isoformat(), **({"account": account} if account else {})}
        try:
            return await read(bank, f"/api/v1/clients/{client_id}/payroll", params=params, method="POST" if session_id else "GET")
        except FinanceError as error:
            raise HTTPException(error.status, detail=error.data.get("message", "Не удалось получить данные ведомости.")) from error

    @router.get("/api/agent/payroll", response_model=PayrollPreview)
    async def agent_payroll(clientId: int, period: dt.date, account: str | None = None) -> dict:
        return await payroll_summary(clientId, period, account)

    @router.post("/api/agent/payroll", response_model=PayrollPreview)
    async def agent_prepare_payroll(clientId: int, period: dt.date, sessionId: Annotated[str, Query(min_length=1, max_length=120)],
                                    account: str | None = None) -> dict:
        return await payroll_summary(clientId, period, account, sessionId)

    @router.post("/api/agent/chat", response_model=AgentChatResponse)
    async def agent_chat(body: AgentChatRequest) -> AgentChatResponse:
        return await orchestrator.handle_chat(
            session_id=body.sessionId,
            client_id=body.clientId,
            message=body.message,
            preferred_account=body.preferredAccount,
        )

    @router.post("/api/agent/chat/stream")
    async def stream_chat(body: AgentChatRequest) -> StreamingResponse:
        orchestrator.get_session(body.sessionId, body.clientId, body.preferredAccount)

        async def events():
            queue: asyncio.Queue[dict] = asyncio.Queue()

            async def run() -> None:
                token = event_receiver.set(lambda payload: queue.put_nowait(payload))
                try:
                    result = await agent_chat(body)
                    queue.put_nowait({"type": "result", "response": result.model_dump()})
                except Exception:
                    logging.getLogger(__name__).exception("Agent run failed")
                    queue.put_nowait({"type": "error", "label": "Не удалось выполнить сценарий. Проверьте сервер."})
                finally:
                    event_receiver.reset(token)

            task = asyncio.create_task(run())
            try:
                while True:
                    event = await queue.get()
                    yield json.dumps(event, ensure_ascii=False) + "\n"
                    if event["type"] not in ("plan", "step"):
                        break
            finally:
                task.cancel()

        return StreamingResponse(events(), media_type="application/x-ndjson",
                                 headers={"Cache-Control": "no-store", "X-Accel-Buffering": "no"})

    def require_pending(body: AgentSmsRequest | AgentConfirmSmsRequest | AgentCancelRequest, statuses: tuple[str, ...]):
        ctx = orchestrator.get_session(body.sessionId, body.clientId, create=False)
        if ctx.account is None:
            raise HTTPException(409, detail="Для подтверждения нужен открытый счёт.")
        payroll = store.payroll_view(body.clientId, body.documentId, body.sessionId, ctx.account)
        if payroll:
            if payroll["statusId"] != 17010:
                raise HTTPException(status_code=409, detail="Статус ведомости изменился. Откройте расчёт, чтобы его обновить.")
            return ctx
        if not ctx.pending_draft or ctx.pending_draft.documentId != body.documentId or ctx.pending_draft.status not in statuses:
            raise HTTPException(status_code=409, detail="Платёжный черновик не ожидает этого действия в текущем чате.")
        return ctx

    @router.post("/api/agent/request-sms", response_model=RequestSmsResponse)
    async def agent_request_sms(body: AgentSmsRequest) -> RequestSmsResponse:
        ctx = require_pending(body, ("waiting", "sms_sent"))
        req_id = str(uuid.uuid4())
        transport = httpx.ASGITransport(app=asgi_app)
        async with httpx.AsyncClient(transport=transport, base_url="http://bank.local") as client:
            resp = await client.post(
                f"/api/v1/clients/{body.clientId}/documents/{body.documentId}/request-sms",
                params={"account": ctx.account},
                headers={
                    "Authorization": DEMO_JWT,
                    "X-Request-ID": req_id,
                    "X-Session-ID": body.sessionId,
                },
            )
        if resp.status_code != 200:
            detail = resp.json().get("message", "Не удалось запросить SMS-код")
            raise HTTPException(status_code=resp.status_code, detail=detail)

        payroll = store.payroll_view(body.clientId, body.documentId, body.sessionId, ctx.account)
        if payroll and payroll["statusId"] == 17010:
            pass
        elif ctx.pending_draft and ctx.pending_draft.documentId == body.documentId:
            ctx.pending_draft.status = "sms_sent"
        else:
            store.revoke_sms(body.documentId)
            raise HTTPException(status_code=409, detail="Подтверждение платежа отменено.")
        return RequestSmsResponse(**resp.json())

    @router.post("/api/agent/confirm-sms", response_model=AgentConfirmSmsResponse)
    async def agent_confirm_sms(body: AgentConfirmSmsRequest) -> AgentConfirmSmsResponse:
        ctx = require_pending(body, ("sms_sent",))
        payroll = store.payroll_view(body.clientId, body.documentId, body.sessionId, ctx.account)
        audit.log(
            "USER_SUBMITTED_OTP",
            f"Отправлена попытка проверки кода для документа #{body.documentId}",
            session_id=body.sessionId,
            client_id=body.clientId,
            details={"documentId": body.documentId, "signType": "OTP_SMS"},
        )

        req_id = str(uuid.uuid4())
        idem_key = str(uuid.uuid4())
        transport = httpx.ASGITransport(app=asgi_app)
        async with httpx.AsyncClient(transport=transport, base_url="http://bank.local") as client:
            sign_resp = await client.post(
                f"/api/v1/clients/{body.clientId}/documents/{body.documentId}/sign",
                params={"account": ctx.account},
                headers={
                    "Authorization": DEMO_JWT,
                    "X-Request-ID": req_id,
                    "X-Session-ID": body.sessionId,
                    "X-Idempotency-Key": idem_key,
                },
                json={
                    "signerId": 30700047,
                    "postClientSignerId": 1100000025,
                    "signType": "OTP_SMS",
                    "signature": body.smsCode.strip(),
                },
            )
            if sign_resp.status_code != 200:
                detail = sign_resp.json().get("message", "Ошибка проверки SMS-кода или подписания")
                raise HTTPException(status_code=sign_resp.status_code, detail=detail)

            audit.log("USER_CONFIRMED", f"Подтверждён документ #{body.documentId}",
                      session_id=body.sessionId, client_id=body.clientId,
                      details={"documentId": body.documentId, "signType": "OTP_SMS"})
            signed_doc = sign_resp.json()
            attrs = {a["enumName"]: a["value"] for a in signed_doc.get("attributes", [])}
            acc_num = attrs.get("COMMON_COLUMNS_CUSTOMER_ACCOUNT", "")
            amount = attrs.get("COMMON_COLUMNS_AMOUNT", "0.00")
            cp_name = attrs.get("COMMON_COLUMNS_CONTRAGENT", "")

            balance_request_id = str(uuid.uuid4())
            bal_resp = await client.get(
                f"/api/v1/accounts/{acc_num}/balance",
                headers={
                    "Authorization": DEMO_JWT,
                    "X-Request-ID": balance_request_id,
                    "X-Session-ID": body.sessionId,
                },
            )
            updated_balance = bal_resp.json().get("balance") if bal_resp.status_code == 200 else None

        if ctx.pending_draft and ctx.pending_draft.documentId == body.documentId:
            ctx.pending_draft.status = "confirmed"
            ctx.pending_draft = None

        if payroll and ctx.pending_payroll_id == body.documentId:
            ctx.pending_payroll_id = None
        status_obj = DocumentStatus(**signed_doc["status"])
        balance_note = (f"Остаток по данным банка: {updated_balance} BYN."
                        if updated_balance is not None else "Платёж принят в симуляторе. Остаток сейчас недоступен, проверьте его позже в разделе «Счета».")
        sign_path = f"/api/v1/clients/{body.clientId}/documents/{body.documentId}/sign"
        balance_path = f"/api/v1/accounts/{acc_num}/balance"
        ctx.last_trace = ExecutionTrace(
            intent="payment_confirmed", engine="bank-api",
            facts=[f"Документ #{body.documentId}, {cp_name}, {amount} BYN. Статус API: «{status_obj.name}»."] +
                  ([balance_note] if updated_balance is not None else []),
            gaps=[balance_note] if updated_balance is None else [],
            decisionReason="Банк принял платёж в симуляторе после проверки одноразового кода.",
            apiCalls=[
                ApiCallTrace(step=1, method="POST", path=sign_path, requestId=req_id, statusCode=200,
                             durationMs=sign_resp.elapsed.total_seconds() * 1000, summary=f"POST /sign → HTTP 200"),
                ApiCallTrace(step=2, method="GET", path=balance_path, requestId=balance_request_id, statusCode=bal_resp.status_code,
                             durationMs=bal_resp.elapsed.total_seconds() * 1000, summary=f"GET /balance → HTTP {bal_resp.status_code}"),
            ],
        )
        confirm_plan = [
            PlanStep(id="otp", title="Проверил одноразовый SMS-код", detail=f"Документ #{body.documentId} подписан", status="done"),
            PlanStep(id="abs", title="Передал платёж в банк", detail=f"Статус «{status_obj.name}»", status="done"),
            PlanStep(
                id="bal",
                title="Обновил остаток по счёту",
                detail=f"{updated_balance} BYN" if updated_balance is not None else "Остаток временно недоступен",
                status="done" if updated_balance is not None else "warning",
            ),
        ]
        return AgentConfirmSmsResponse(
            sessionId=body.sessionId,
            documentId=body.documentId,
            status=status_obj,
            updatedBalance=updated_balance if updated_balance is not None else "—",
            accountNumber=acc_num,
            reply=(
                (f"Зарплатная ведомость #{body.documentId} на {len(payroll['employees'])} сотрудников ({amount} BYN) подтверждена SMS-кодом. "
                 if payroll else f"Документ #{body.documentId} ({cp_name}, {amount} BYN) подтверждён SMS-кодом. ") +
                f"Статус в банке: «{status_obj.name}» (принят АБС в обработку, не мгновенное зачисление).\n\n{balance_note}"
            ),
            planTitle="Подтверждение и отправка платежа",
            plan=confirm_plan,
            steps=[f"{s.title}: {s.detail}" if s.detail else s.title for s in confirm_plan],
            trace=ctx.last_trace,
        )

    @router.post("/api/agent/cancel")
    async def agent_cancel_draft(body: AgentCancelRequest) -> dict[str, Any]:
        ctx = require_pending(body, ("waiting", "sms_sent"))
        if not store.cancel_draft(body.clientId, body.documentId, ctx.account):
            raise HTTPException(status_code=409, detail="Статус изменился. Проверьте документ в списке.")
        if ctx.pending_draft and ctx.pending_draft.documentId == body.documentId:
            ctx.pending_draft.status = "cancelled"
            ctx.pending_draft = None
        if ctx.pending_payroll_id == body.documentId:
            ctx.pending_payroll_id = None

        audit.log(
            "USER_CANCELLED",
            f"Отправка документа #{body.documentId} отменена пользователем",
            session_id=body.sessionId,
            client_id=body.clientId,
            details={"documentId": body.documentId, "reason": body.reason or "Отмена пользователем"},
        )
        return {
            "status": "cancelled",
            "documentId": body.documentId,
            "reply": f"Остановился. Отправка документа #{body.documentId} отменена, средства на счёте не списывались. Факт отмены зафиксирован в аудит-логе.",
        }

    @router.get("/api/audit/logs", response_model=list[AuditEntry])
    def get_audit_logs(
        clientId: Annotated[int | None, Query()] = None,
        sessionId: Annotated[str | None, Query()] = None,
        limit: Annotated[int, Query(ge=1, le=500)] = 100,
    ) -> list[AuditEntry]:
        return audit.list_events(client_id=clientId, session_id=sessionId, limit=limit)

    @router.get("/api/demo/faults", response_model=FaultConfig)
    def get_faults() -> FaultConfig:
        return store.faults

    @router.post("/api/demo/faults", response_model=FaultConfig)
    def set_faults(config: FaultConfig) -> FaultConfig:
        store.faults = config
        audit.log(
            "DEMO_FAULTS_UPDATED",
            f"Обновлены настройки симуляции ошибок API 500: {config.model_dump()}",
            details=config.model_dump(),
        )
        return store.faults

    @router.post("/api/demo/reset")
    def reset_demo_state(clearAudit: Annotated[bool, Query()] = False) -> dict[str, Any]:
        store.reset()
        orchestrator.sessions.clear()
        if clearAudit:
            audit.clear()
        audit.log("DEMO_RESET", "Состояние счетов, документов и сбоев сброшено к эталонному набору Хакатона")
        return {"status": "ok", "clients": len(store.clients), "accounts": len(store.accounts)}

    @router.get("/api/demo/llm-config")
    def get_llm_config() -> dict[str, Any]:
        return orchestrator.llm_config.public_summary()

    @router.post("/api/demo/llm-config")
    def update_llm_config(body: LlmConfigUpdateRequest) -> dict[str, Any]:
        summary = orchestrator.llm_config.update(
            api_key=body.apiKey,
            base_url=body.baseUrl,
            model=body.model,
            temperature=body.temperature,
            persist_to_env=body.persistToEnv,
        )
        audit.log(
            "LLM_CONFIG_UPDATED",
            f"Обновлена конфигурация LLM: model={summary['model']}, baseUrl={summary['baseUrl']}, key={summary['maskedKey']}",
            details={k: v for k, v in summary.items() if k != "envPath"},
        )
        return summary

    @router.post("/api/demo/llm-config/test")
    async def test_llm_config() -> dict[str, Any]:
        try:
            res = await orchestrator.llm_config.test_connection()
            audit.log(
                "LLM_CONNECTION_VERIFIED",
                f"Успешная проверка LLM {res['model']} ({res['baseUrl']}): «{res['sampleReply']}»",
                details=res,
            )
            return res
        except Exception as exc:
            raise HTTPException(status_code=502, detail=str(exc)) from exc

    return router
