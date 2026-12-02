"""Mock Bank REST API router (/api/v1/...) matching official Hackathon .docx specs."""
from __future__ import annotations

import datetime as dt
import time
import uuid
from typing import Annotated

from fastapi import APIRouter, Depends, Header, Path, Query, Request, Response
from fastapi.responses import JSONResponse

from .audit import AuditLogger
from .finance_data import bank_today
from .bank_store import BankApiError, BankStore
from .schemas import (
    CreateDocumentRequest,
    PatchDocumentRequest,
    RequestSmsResponse,
    SignDocumentRequest,
)

from .sms import SmsGateway


def _validate_uuid(value: str | None, header_name: str) -> str:
    if not value:
        raise BankApiError(400, "Bad Request", f"Отсутствует обязательный заголовок {header_name}")
    try:
        return str(uuid.UUID(value))
    except ValueError as exc:
        raise BankApiError(
            400, "Bad Request", f"Заголовок {header_name} должен быть валидным UUID"
        ) from exc


def _validate_auth(authorization: str | None) -> str:
    if not authorization or not authorization.lower().startswith("bearer ") or len(authorization.split()) < 2:
        raise BankApiError(401, "Unauthorized", "Отсутствует или невалиден токен Authorization")
    return authorization


class BankHeaders:
    def __init__(
        self,
        authorization: Annotated[str | None, Header(alias="Authorization")] = None,
        x_request_id: Annotated[str | None, Header(alias="X-Request-ID")] = None,
        x_session_id: Annotated[str | None, Header(alias="X-Session-ID")] = None,
    ) -> None:
        self.authorization = _validate_auth(authorization)
        self.request_id = _validate_uuid(x_request_id, "X-Request-ID")
        self.session_id = x_session_id


def create_bank_router(store: BankStore, audit: AuditLogger, sms: SmsGateway) -> APIRouter:
    router = APIRouter(prefix="/api/v1", tags=["Mock Bank API"])

    @router.get("/clients")
    def get_all_clients(headers: BankHeaders = Depends()) -> list[dict]:
        t0 = time.perf_counter()
        clients = store.list_clients()
        audit.log(
            "API_CALL",
            f"GET /api/v1/clients → 200 ({len(clients)} клиентов)",
            session_id=headers.session_id,
            request_id=headers.request_id,
            method="GET",
            endpoint="/api/v1/clients",
            status_code=200,
            duration_ms=(time.perf_counter() - t0) * 1000,
            details={"count": len(clients)},
        )
        return clients

    @router.get("/clients/{id}")
    def get_client_by_id(
        id: Annotated[int, Path(ge=1)],
        account: str | None = None,
        headers: BankHeaders = Depends(),
    ) -> dict:
        t0 = time.perf_counter()
        client = store.get_client(id, account)
        audit.log(
            "API_CALL",
            f"GET /api/v1/clients/{id} → 200 ({client['name']})",
            session_id=headers.session_id,
            client_id=id,
            request_id=headers.request_id,
            method="GET",
            endpoint=f"/api/v1/clients/{id}",
            status_code=200,
            duration_ms=(time.perf_counter() - t0) * 1000,
            details={"unp": client.get("unp"), "accounts": client.get("accounts", [])},
        )
        return client

    @router.get("/accounts/{accountNumber}/balance")
    def get_account_balance(
        accountNumber: str,
        headers: BankHeaders = Depends(),
    ) -> dict:
        t0 = time.perf_counter()
        bal = store.get_balance(accountNumber)
        audit.log(
            "API_CALL",
            f"GET /api/v1/accounts/{accountNumber}/balance → {bal['balance']} {bal['currency']['alphaCode']}",
            session_id=headers.session_id,
            client_id=bal["clientId"],
            request_id=headers.request_id,
            method="GET",
            endpoint=f"/api/v1/accounts/{accountNumber}/balance",
            status_code=200,
            duration_ms=(time.perf_counter() - t0) * 1000,
            details=bal,
        )
        return bal

    @router.get("/clients/{id}/finance-activity")
    def get_finance_activity(id: int, asOf: dt.date, start: dt.date, end: dt.date,
                             account: str | None = None, headers: BankHeaders = Depends()) -> dict:
        if not dt.timedelta(0) <= end - start <= dt.timedelta(days=220) or not start <= asOf <= end:
            raise BankApiError(422, "Unprocessable Entity", "Укажите диапазон анализа до 220 дней, включающий дату расчёта.")
        activity = store.finance_activity(id, asOf, start, end, account)
        audit.log("API_CALL", f"Прочитан календарь движения средств ({len(activity['events'])} событий)",
                  client_id=id, session_id=headers.session_id, request_id=headers.request_id,
                  method="GET", endpoint=f"/api/v1/clients/{id}/finance-activity", status_code=200)
        return activity

    @router.get("/clients/{id}/payroll")
    def get_payroll(id: int, period: dt.date, account: str | None = None, scoped: bool = False,
                    headers: BankHeaders = Depends()) -> dict:
        if period.day != 1:
            raise BankApiError(422, "Unprocessable Entity", "Укажите первый день расчётного месяца.")
        data = store.preview_payroll(id, period, account, scoped=scoped)
        audit.log("API_CALL", "Прочитана зарплатная ведомость", client_id=id, session_id=headers.session_id,
                  request_id=headers.request_id, method="GET", endpoint=f"/api/v1/clients/{id}/payroll", status_code=200)
        return data

    @router.post("/clients/{id}/payroll")
    def create_payroll(id: int, period: dt.date, account: str | None = None, scoped: bool = False,
                       headers: BankHeaders = Depends()) -> dict:
        if period.day != 1:
            raise BankApiError(422, "Unprocessable Entity", "Укажите первый день расчётного месяца.")
        if not headers.session_id:
            raise BankApiError(400, "Bad Request", "Для подготовки ведомости нужна сессия.")
        data = store.prepare_payroll(id, headers.session_id, period, account, bank_today(), scoped=scoped)
        if data.get("documentId"):
            audit.log("PAYROLL_DRAFT_READY", "Зарплатная ведомость готова к проверке", client_id=id,
                      session_id=headers.session_id, request_id=headers.request_id, method="POST",
                      endpoint=f"/api/v1/clients/{id}/payroll", status_code=200,
                      details={key: data[key] for key in ("documentId", "period", "net", "account")})
        return data

    @router.get("/clients/{id}/counterparties")
    def get_counterparties(
        id: Annotated[int, Path(ge=1)],
        unp: Annotated[str | None, Query()] = None,
        name: Annotated[str | None, Query()] = None,
        headers: BankHeaders = Depends(),
    ) -> list[dict]:
        t0 = time.perf_counter()
        items = store.list_counterparties(id, unp=unp, name=name)
        audit.log(
            "API_CALL",
            f"GET /api/v1/clients/{id}/counterparties → 200 (найдено: {len(items)})",
            session_id=headers.session_id,
            client_id=id,
            request_id=headers.request_id,
            method="GET",
            endpoint=f"/api/v1/clients/{id}/counterparties",
            status_code=200,
            duration_ms=(time.perf_counter() - t0) * 1000,
            details={"unp": unp, "name": name, "count": len(items)},
        )
        return items

    @router.get("/clients/{id}/documents")
    def get_documents(
        id: Annotated[int, Path(ge=1)],
        docType: Annotated[str | None, Query()] = None,
        statusId: Annotated[int | None, Query()] = None,
        dateFrom: Annotated[str | None, Query()] = None,
        dateTo: Annotated[str | None, Query()] = None,
        isFavorite: Annotated[bool | None, Query()] = None,
        limit: Annotated[int, Query()] = 20,
        offset: Annotated[int, Query()] = 0,
        account: str | None = None,
        headers: BankHeaders = Depends(),
    ) -> list[dict]:
        t0 = time.perf_counter()
        parsed_from: dt.date | None = None
        parsed_to: dt.date | None = None
        try:
            if dateFrom:
                parsed_from = dt.date.fromisoformat(dateFrom)
            if dateTo:
                parsed_to = dt.date.fromisoformat(dateTo)
        except ValueError as exc:
            raise BankApiError(
                400, "Bad Request", "Даты dateFrom/dateTo должны быть в формате YYYY-MM-DD"
            ) from exc

        docs = store.list_documents(
            id,
            doc_type=docType,
            status_id=statusId,
            date_from=parsed_from,
            date_to=parsed_to,
            is_favorite=isFavorite,
            limit=limit,
            offset=offset,
            account=account,
        )
        audit.log(
            "API_CALL",
            f"GET /api/v1/clients/{id}/documents → 200 (возвращено: {len(docs)})",
            session_id=headers.session_id,
            client_id=id,
            request_id=headers.request_id,
            method="GET",
            endpoint=f"/api/v1/clients/{id}/documents",
            status_code=200,
            duration_ms=(time.perf_counter() - t0) * 1000,
            details={
                "docType": docType,
                "statusId": statusId,
                "dateFrom": dateFrom,
                "dateTo": dateTo,
                "count": len(docs),
            },
        )
        return docs

    @router.post("/clients/{id}/documents", status_code=201)
    def create_document(
        id: Annotated[int, Path(ge=1)],
        body: CreateDocumentRequest,
        response: Response,
        x_idempotency_key: Annotated[str | None, Header(alias="X-Idempotency-Key")] = None,
        account: str | None = None,
        headers: BankHeaders = Depends(),
    ) -> JSONResponse:
        t0 = time.perf_counter()
        if body.docType == "PAYROLL_REGISTRY":
            raise BankApiError(422, "Unprocessable Entity", "Создайте ведомость через зарплатный раздел.")
        idem_key = _validate_uuid(x_idempotency_key, "X-Idempotency-Key")
        scope = f"create_doc:{id}"
        payload_dict = body.model_dump()
        if account is not None:
            payload_dict["account"] = account

        cached = store.check_idempotency(scope, idem_key, payload_dict)
        if cached:
            return JSONResponse(
                status_code=cached.status_code,
                content=cached.response_body,
                headers={**cached.headers, "X-Request-ID": headers.request_id},
            )

        doc_id = store.create_document(
            id,
            doc_type=body.docType,
            service_type=body.serviceType,
            creator_id=body.customerCreatorId,
            account=account,
        )
        location = f"/api/v1/clients/{id}/documents/{doc_id}"
        resp_body = {"id": doc_id}
        resp_headers = {"Location": location}
        store.save_idempotency(scope, idem_key, payload_dict, 201, resp_body, resp_headers)

        audit.log(
            "DRAFT_CREATED",
            f"POST /api/v1/clients/{id}/documents → 201 (черновик #{doc_id})",
            session_id=headers.session_id,
            client_id=id,
            request_id=headers.request_id,
            idempotency_key=idem_key,
            method="POST",
            endpoint=f"/api/v1/clients/{id}/documents",
            status_code=201,
            duration_ms=(time.perf_counter() - t0) * 1000,
            details={"documentId": doc_id, "docType": body.docType},
        )
        return JSONResponse(
            status_code=201,
            content=resp_body,
            headers={**resp_headers, "X-Request-ID": headers.request_id},
        )

    @router.patch("/clients/{id}/documents/{documentId}")
    def patch_document(
        id: Annotated[int, Path(ge=1)],
        documentId: Annotated[int, Path(ge=1)],
        body: PatchDocumentRequest,
        account: str | None = None,
        headers: BankHeaders = Depends(),
    ) -> dict:
        t0 = time.perf_counter()
        updated = store.patch_document(
            id,
            documentId,
            is_favorite=body.isFavorite,
            attributes=[a.model_dump() for a in body.attributes],
            account=account,
        )
        attrs_map = {a["enumName"]: a["value"] for a in updated["attributes"]}
        audit.log(
            "DRAFT_UPDATED",
            f"PATCH /api/v1/clients/{id}/documents/{documentId} → {updated['status']['name']}",
            session_id=headers.session_id,
            client_id=id,
            request_id=headers.request_id,
            method="PATCH",
            endpoint=f"/api/v1/clients/{id}/documents/{documentId}",
            status_code=200,
            duration_ms=(time.perf_counter() - t0) * 1000,
            details={
                "documentId": documentId,
                "status": updated["status"],
                "contragent": attrs_map.get("COMMON_COLUMNS_CONTRAGENT"),
                "amount": attrs_map.get("COMMON_COLUMNS_AMOUNT"),
            },
        )
        return updated

    @router.post("/clients/{id}/documents/{documentId}/request-sms")
    def request_document_sms(
        id: Annotated[int, Path(ge=1)],
        documentId: Annotated[int, Path(ge=1)],
        account: str | None = None,
        headers: BankHeaders = Depends(),
    ) -> RequestSmsResponse:
        t0 = time.perf_counter()
        destination = sms.destination(id)
        rec = store.request_sms_otp(id, documentId, phone=destination, reject_active=bool(destination),
                                   session_id=headers.session_id, account=account)
        if destination:
            try:
                sms.send(destination, documentId, rec.code)
            except BankApiError:
                store.revoke_sms(documentId, rec)
                raise
        audit.log(
            "SMS_SENT",
            (f"SMS принят шлюзом для {rec.masked_phone} (документ #{documentId})" if destination
             else f"Выдан тестовый код для документа #{documentId}"),
            session_id=headers.session_id,
            client_id=id,
            request_id=headers.request_id,
            method="POST",
            endpoint=f"/api/v1/clients/{id}/documents/{documentId}/request-sms",
            status_code=200,
            duration_ms=(time.perf_counter() - t0) * 1000,
            details={"documentId": documentId, "maskedPhone": rec.masked_phone},
        )
        return RequestSmsResponse(
            documentId=documentId,
            maskedPhone=rec.masked_phone,
            demoSmsCode=None if destination else rec.code,
            expiresInSec=300,
            message=(f"SMS принято шлюзом для {rec.masked_phone}" if destination
                     else "Тестовый код доступен в симуляторе"),
        )

    @router.post("/clients/{id}/documents/{documentId}/sign")
    def sign_document(
        id: Annotated[int, Path(ge=1)],
        documentId: Annotated[int, Path(ge=1)],
        body: SignDocumentRequest,
        x_idempotency_key: Annotated[str | None, Header(alias="X-Idempotency-Key")] = None,
        account: str | None = None,
        headers: BankHeaders = Depends(),
    ) -> JSONResponse:
        t0 = time.perf_counter()
        idem_key = _validate_uuid(x_idempotency_key, "X-Idempotency-Key")
        scope = f"sign_doc:{id}:{documentId}:{headers.session_id}"
        payload_dict = body.model_dump()
        if account is not None:
            payload_dict["account"] = account

        cached = store.check_idempotency(scope, idem_key, payload_dict)
        if cached:
            return JSONResponse(status_code=cached.status_code, content=cached.response_body)

        signed = store.sign_document(
            id,
            documentId,
            signer_id=body.signerId,
            sign_type=body.signType,
            signature=body.signature,
            certificate_serial=body.certificateSerial,
            session_id=headers.session_id,
            account=account,
        )
        store.save_idempotency(scope, idem_key, payload_dict, 200, signed)

        attrs_map = {a["enumName"]: a["value"] for a in signed["attributes"]}
        audit.log(
            "DOCUMENT_SIGNED",
            f"POST /sign #{documentId} ({body.signType}) → Принят банком ({attrs_map.get('COMMON_COLUMNS_AMOUNT')} BYN)",
            session_id=headers.session_id,
            client_id=id,
            request_id=headers.request_id,
            idempotency_key=idem_key,
            method="POST",
            endpoint=f"/api/v1/clients/{id}/documents/{documentId}/sign",
            status_code=200,
            duration_ms=(time.perf_counter() - t0) * 1000,
            details={
                "documentId": documentId,
                "signType": body.signType,
                "amount": attrs_map.get("COMMON_COLUMNS_AMOUNT"),
                "contragent": attrs_map.get("COMMON_COLUMNS_CONTRAGENT"),
                "docReference": attrs_map.get("COMMON_COLUMNS_DOC_REFERENCE"),
                "status": signed["status"],
            },
        )
        return JSONResponse(status_code=200, content=signed)

    return router


def register_bank_exception_handler(app, audit: AuditLogger) -> None:
    @app.exception_handler(BankApiError)
    async def _handle_bank_error(request: Request, exc: BankApiError) -> JSONResponse:
        req_id = request.headers.get("X-Request-ID")
        sess_id = request.headers.get("X-Session-ID")
        audit.log(
            "API_ERROR",
            f"{request.method} {request.url.path} → {exc.status_code} ({exc.message})",
            session_id=sess_id,
            request_id=req_id,
            method=request.method,
            endpoint=request.url.path,
            status_code=exc.status_code,
            details={"error": exc.error, "code": exc.code, "message": exc.message},
        )
        if exc.code in ("ACCOUNT_NOT_FOUND", "INVALID_IBAN"):
            return JSONResponse(
                status_code=exc.status_code,
                content={
                    "timestamp": dt.datetime.now(dt.timezone.utc).isoformat(),
                    "requestId": req_id or str(uuid.uuid4()),
                    "error": {"code": exc.code, "message": exc.message},
                },
            )
        return JSONResponse(
            status_code=exc.status_code,
            content={
                "timestamp": dt.datetime.now(dt.timezone.utc).isoformat(),
                "status": exc.status_code,
                "error": exc.error,
                "message": exc.message,
                "path": request.url.path,
            },
        )
