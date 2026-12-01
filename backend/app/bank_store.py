"""In-memory transactional store for Mock Bank API (СДБО/АБС), OTP, Idempotency, and Faults."""
from __future__ import annotations

import copy
import datetime as dt
import decimal
import hashlib
import json
import pathlib
import secrets
import re
import threading
import time
from dataclasses import dataclass
from typing import Any

from .schemas import FaultConfig, TemplateDraft

SEED_PATH = pathlib.Path(__file__).resolve().parent.parent / "data" / "seed_data.json"
IBAN_RE = re.compile(r"^BY\d{2}[A-Z0-9]{4}\d{4}[A-Z0-9]{16}$")

DEMO_PAYMENT_CLIENT = 2000000020
DEMO_PAYEE = {
    "counterparty_id": "CP-DEMO-NP",
    "name": "Николай Петрович",
    "unp": "000000190",
    "account": "BY00DEMO30120000000000000090",
    "bank": "Демонстрационный банк",
    "bic": "DEMOBY2X",
}

READONLY_DOC_ATTRS = {
    "COMMON_COLUMNS_DATE_RECEIVED",
    "COMMON_COLUMNS_DATE_EXECUTION",
    "COMMON_COLUMNS_DOC_REFERENCE",
}

REQUIRED_READY_ATTRS = {
    "COMMON_COLUMNS_CUSTOMER_ACCOUNT",
    "COMMON_COLUMNS_CONTRAGENT",
    "COMMON_COLUMNS_CONTRAGENT_IDENTIFICATION_NUMBER",
    "COMMON_COLUMNS_CONTRAGENT_ACCOUNT",
    "COMMON_COLUMNS_CONTRAGENT_BANK_BIC",
    "COMMON_COLUMNS_AMOUNT",
    "PAYMENT_PURPOSE",
}


class BankApiError(Exception):
    def __init__(self, status_code: int, error: str, message: str, code: str | None = None) -> None:
        super().__init__(message)
        self.status_code = status_code
        self.error = error
        self.message = message
        self.code = code


@dataclass
class OtpRecord:
    code: str
    expires_at: float
    masked_phone: str
    attempts_left: int = 5


@dataclass
class IdempotencyRecord:
    payload_hash: str
    status_code: int
    response_body: dict[str, Any]
    headers: dict[str, str]


class BankStore:
    def __init__(self, seed_path: pathlib.Path = SEED_PATH) -> None:
        self.seed_path = seed_path
        self._lock = threading.RLock()
        self._raw_seed = json.loads(self.seed_path.read_text(encoding="utf-8"))
        self.faults = FaultConfig()
        self.clients: dict[int, dict[str, Any]] = {}
        self.accounts: dict[str, dict[str, Any]] = {}
        self.counterparties: dict[int, list[dict[str, Any]]] = {}
        self.documents: dict[int, list[dict[str, Any]]] = {}
        self.idempotency: dict[str, IdempotencyRecord] = {}
        self.otp_codes: dict[int, OtpRecord] = {}
        self.template_drafts: dict[tuple[int, str, str], TemplateDraft] = {}
        self._next_doc_id = 20096000
        self._next_doc_num = 2026500
        self.reset()

    def reset(self) -> None:
        with self._lock:
            seed = copy.deepcopy(self._raw_seed)
            self.faults = FaultConfig()
            self.clients = {int(c["id"]): c for c in seed["clients"]}
            self.accounts = {a["accountNumber"]: a for a in seed["accounts"]}
            self.counterparties = {
                int(cid): items for cid, items in seed["counterpartiesByClient"].items()
            }
            if DEMO_PAYMENT_CLIENT in self.clients:
                self.counterparties.setdefault(DEMO_PAYMENT_CLIENT, []).append(DEMO_PAYEE.copy())
            self.documents = {
                int(cid): docs for cid, docs in seed["documentsByClient"].items()
            }
            self.idempotency.clear()
            self.otp_codes.clear()
            self.template_drafts.clear()
            max_id = max(
                (int(d["id"]) for docs in self.documents.values() for d in docs),
                default=20095999,
            )
            self._next_doc_id = max_id + 1
            self._next_doc_num = 2026500

    def check_fault(self, bucket: str) -> None:
        if self.faults.global500 or getattr(self.faults, f"{bucket}500", False):
            raise BankApiError(
                500,
                "Internal Server Error",
                f"Внутренняя ошибка шлюза АБС / сервиса ДБО ({bucket}). Повторите запрос позже.",
                code="ABS_GATEWAY_ERROR",
            )

    @staticmethod
    def _hash_payload(scope: str, payload: Any) -> str:
        raw = json.dumps({"scope": scope, "payload": payload}, sort_keys=True, ensure_ascii=False)
        return hashlib.sha256(raw.encode("utf-8")).hexdigest()

    def check_idempotency(self, scope: str, key: str, payload: Any) -> IdempotencyRecord | None:
        with self._lock:
            composite = f"{scope}:{key}"
            digest = self._hash_payload(scope, payload)
            existing = self.idempotency.get(composite)
            if existing is None:
                return None
            if existing.payload_hash != digest:
                raise BankApiError(
                    409,
                    "Conflict",
                    "Повторный запрос с тем же X-Idempotency-Key, но изменёнными параметрами тела запроса.",
                )
            return existing

    def save_idempotency(
        self,
        scope: str,
        key: str,
        payload: Any,
        status_code: int,
        response_body: dict[str, Any],
        headers: dict[str, str] | None = None,
    ) -> None:
        with self._lock:
            composite = f"{scope}:{key}"
            self.idempotency[composite] = IdempotencyRecord(
                payload_hash=self._hash_payload(scope, payload),
                status_code=status_code,
                response_body=copy.deepcopy(response_body),
                headers=dict(headers or {}),
            )

    def list_clients(self) -> list[dict[str, Any]]:
        self.check_fault("clients")
        with self._lock:
            return copy.deepcopy(list(self.clients.values()))

    def get_client(self, client_id: int) -> dict[str, Any]:
        self.check_fault("clients")
        with self._lock:
            client = self.clients.get(client_id)
            if not client:
                raise BankApiError(404, "Not Found", f"Клиент с id={client_id} не найден")
            return copy.deepcopy(client)

    def get_balance(self, account_number: str) -> dict[str, Any]:
        self.check_fault("balance")
        acc_clean = account_number.strip()
        if not IBAN_RE.match(acc_clean):
            raise BankApiError(
                400,
                "Bad Request",
                f"Некорректный формат IBAN: {account_number} (ожидается 28 символов с префиксом BY)",
                code="INVALID_IBAN",
            )
        with self._lock:
            acc = self.accounts.get(acc_clean)
            if not acc:
                raise BankApiError(
                    404,
                    "Not Found",
                    f"Счет {acc_clean} не найден",
                    code="ACCOUNT_NOT_FOUND",
                )
            return {
                "accountNumber": acc["accountNumber"],
                "clientId": acc["clientId"],
                "currency": copy.deepcopy(acc["currency"]),
                "balance": acc["balance"],
            }

    def list_counterparties(
        self, client_id: int, *, unp: str | None = None, name: str | None = None
    ) -> list[dict[str, Any]]:
        self.check_fault("counterparties")
        with self._lock:
            if client_id not in self.clients:
                raise BankApiError(404, "Not Found", f"Клиент с id={client_id} не найден")
            items = copy.deepcopy(self.counterparties.get(client_id, []))
        if unp:
            unp_q = unp.strip()
            items = [x for x in items if x.get("unp") == unp_q]
        if name:
            name_q = name.strip().lower()
            items = [x for x in items if name_q in x.get("name", "").lower()]
        return items

    @staticmethod
    def _parse_doc_date(doc: dict[str, Any]) -> dt.date:
        for attr in doc.get("attributes", []):
            if attr.get("enumName") == "COMMON_COLUMNS_DOC_DATE" and attr.get("value"):
                try:
                    return dt.datetime.strptime(attr["value"], "%d.%m.%Y").date()
                except ValueError:
                    pass
        return dt.date(2026, 11, 1)

    def list_documents(
        self,
        client_id: int,
        *,
        doc_type: str | None = None,
        status_id: int | None = None,
        date_from: dt.date | None = None,
        date_to: dt.date | None = None,
        is_favorite: bool | None = None,
        limit: int = 20,
        offset: int = 0,
    ) -> list[dict[str, Any]]:
        self.check_fault("documents")
        if date_from and date_to and date_from > date_to:
            raise BankApiError(400, "Bad Request", "Параметр dateFrom не может быть позже dateTo")
        if not (1 <= limit <= 100) or offset < 0:
            raise BankApiError(400, "Bad Request", "Некорректные параметры пагинации limit/offset")

        with self._lock:
            if client_id not in self.clients:
                raise BankApiError(404, "Not Found", f"Клиент с id={client_id} не найден")
            docs = copy.deepcopy(self.documents.get(client_id, []))

        if doc_type:
            docs = [d for d in docs if d.get("docType") == doc_type]
        if status_id is not None:
            docs = [d for d in docs if d.get("status", {}).get("id") == status_id]
        if is_favorite is not None:
            docs = [d for d in docs if bool(d.get("isFavorite")) is is_favorite]
        if date_from:
            docs = [d for d in docs if self._parse_doc_date(d) >= date_from]
        if date_to:
            docs = [d for d in docs if self._parse_doc_date(d) <= date_to]

        docs.sort(key=lambda d: (self._parse_doc_date(d), int(d.get("id", 0))), reverse=True)
        return docs[offset : offset + limit]

    def create_document(
        self, client_id: int, *, doc_type: str, service_type: str, creator_id: int
    ) -> int:
        self.check_fault("documents")
        with self._lock:
            client = self.clients.get(client_id)
            if not client:
                raise BankApiError(404, "Not Found", f"Клиент с id={client_id} не найден")
            doc_id = self._next_doc_id
            self._next_doc_id += 1
            doc_num = str(self._next_doc_num)
            self._next_doc_num += 1
            today_str = dt.datetime.now().strftime("%d.%m.%Y")
            default_acc = client["accounts"][0] if client.get("accounts") else ""

            new_doc = {
                "id": doc_id,
                "docType": doc_type,
                "attributes": [
                    {"enumName": "PAYMENT_TYPE", "value": "1"},
                    {"enumName": "PAYMENT_URGENCY", "value": "21"},
                    {"enumName": "CHARGES_TYPE", "value": "1"},
                    {"enumName": "COMMON_COLUMNS_DOC_DATE", "value": today_str},
                    {"enumName": "COMMON_COLUMNS_DOC_NUMBER", "value": doc_num},
                    {"enumName": "COMMON_COLUMNS_CUSTOMER_UNP", "value": client.get("unp", "")},
                    {"enumName": "COMMON_COLUMNS_CUSTOMER_ACCOUNT", "value": default_acc},
                    {"enumName": "COMMON_COLUMNS_CUSTOMER_CURRENCY_CODE", "value": "933"},
                    {"enumName": "COMMON_COLUMNS_CONTRAGENT_BANK_COUNTRY_CODE", "value": "112"},
                ],
                "status": {
                    "id": 17001,
                    "name": "Черновик",
                    "businessDescription": "Заполните обязательные реквизиты получателя и сумму",
                    "iconName": "InProgress",
                    "statusColor": "#8E8E93",
                },
                "customerCreatorId": creator_id,
                "postClientCreatorId": 1100000025,
                "serviceType": service_type,
                "isFavorite": False,
            }
            self.documents.setdefault(client_id, []).insert(0, new_doc)
            return doc_id

    def patch_document(
        self,
        client_id: int,
        document_id: int,
        *,
        is_favorite: bool | None,
        attributes: list[dict[str, Any]],
    ) -> dict[str, Any]:
        self.check_fault("documents")
        seen_names: set[str] = set()
        for item in attributes:
            ename = item["enumName"]
            if ename in seen_names:
                raise BankApiError(400, "Bad Request", f"Дублирование атрибута {ename} в запросе")
            if ename in READONLY_DOC_ATTRS:
                raise BankApiError(400, "Bad Request", f"Системный атрибут {ename} доступен только для чтения")
            seen_names.add(ename)

        with self._lock:
            if client_id not in self.clients:
                raise BankApiError(404, "Not Found", f"Клиент с id={client_id} не найден")
            docs = self.documents.get(client_id, [])
            doc = next((d for d in docs if int(d["id"]) == document_id), None)
            if not doc:
                raise BankApiError(
                    404, "Not Found", f"Документ id={document_id} у клиента {client_id} не найден"
                )

            cur_status_id = doc["status"]["id"]
            cur_status_name = doc["status"]["name"]
            if attributes and cur_status_id not in (17001, 17010):
                raise BankApiError(
                    409,
                    "Conflict",
                    f"Редактирование запрещено: документ id={document_id} находится в статусе '{cur_status_name}' ({cur_status_id})",
                )

            attr_dict = {a["enumName"]: a["value"] for a in doc["attributes"]}
            for item in attributes:
                val = item.get("value")
                attr_dict[item["enumName"]] = None if val == "" else val

            # Business & format validations -> 422 Unprocessable Entity
            amt_raw = attr_dict.get("COMMON_COLUMNS_AMOUNT")
            if amt_raw is not None:
                try:
                    amt_dec = decimal.Decimal(str(amt_raw))
                except decimal.InvalidOperation as exc:
                    raise BankApiError(
                        422, "Unprocessable Entity", f"Некорректный формат суммы: {amt_raw}"
                    ) from exc
                if not amt_dec.is_finite() or amt_dec <= 0:
                    raise BankApiError(
                        422, "Unprocessable Entity", "Сумма платежа должна быть строго больше 0"
                    )
                attr_dict["COMMON_COLUMNS_AMOUNT"] = f"{amt_dec:.2f}"

            for iban_field in ("COMMON_COLUMNS_CUSTOMER_ACCOUNT", "COMMON_COLUMNS_CONTRAGENT_ACCOUNT"):
                iban_val = attr_dict.get(iban_field)
                if iban_val and not IBAN_RE.match(str(iban_val)):
                    raise BankApiError(
                        422,
                        "Unprocessable Entity",
                        f"Некорректный формат счёта IBAN в поле {iban_field}: {iban_val}",
                    )

            cust_acc = attr_dict.get("COMMON_COLUMNS_CUSTOMER_ACCOUNT")
            if cust_acc and cust_acc not in self.clients[client_id].get("accounts", []):
                raise BankApiError(
                    422,
                    "Unprocessable Entity",
                    f"Счёт списания {cust_acc} не принадлежит клиенту {client_id}",
                )

            if attributes:
                self.otp_codes.pop(document_id, None)
            doc["attributes"] = [{"enumName": k, "value": v} for k, v in attr_dict.items()]
            if is_favorite is not None:
                doc["isFavorite"] = is_favorite

            if cur_status_id in (17001, 17010):
                missing = [f for f in REQUIRED_READY_ATTRS if not attr_dict.get(f)]
                if not missing:
                    doc["status"] = {
                        "id": 17010,
                        "name": "Готов к подписанию",
                        "businessDescription": "Все обязательные реквизиты проверены. Ожидает подписи клиента.",
                        "iconName": "InProgress",
                        "statusColor": "#F5A623",
                    }
                else:
                    doc["status"] = {
                        "id": 17001,
                        "name": "Черновик",
                        "businessDescription": f"Не заполнены поля: {', '.join(sorted(missing))}",
                        "iconName": "InProgress",
                        "statusColor": "#8E8E93",
                    }

            return copy.deepcopy(doc)

    @staticmethod
    def _mask_phone(phone: str) -> str:
        digits = "".join(ch for ch in phone if ch.isdigit())
        if digits.startswith("375") and len(digits) == 12:
            return f"+{digits[:3]} ({digits[3:5]}) ***-{digits[-4:-2]}-{digits[-2:]}"
        return f"*** {digits[-4:]}" if len(digits) >= 8 else "****"

    def request_sms_otp(self, client_id: int, document_id: int, *, phone: str | None = None, reject_active: bool = False) -> OtpRecord:
        self.check_fault("sign")
        with self._lock:
            client = self.clients.get(client_id)
            if not client:
                raise BankApiError(404, "Not Found", f"Клиент с id={client_id} не найден")
            docs = self.documents.get(client_id, [])
            doc = next((d for d in docs if int(d["id"]) == document_id), None)
            if not doc:
                raise BankApiError(
                    404, "Not Found", f"Документ id={document_id} у клиента {client_id} не найден"
                )
            if doc["status"]["id"] != 17010:
                raise BankApiError(
                    409,
                    "Conflict",
                    f"Запрос SMS невозможен: документ id={document_id} имеет статус '{doc['status']['name']}'",
                )
            active = self.otp_codes.get(document_id)
            if reject_active and active and time.time() < active.expires_at:
                raise BankApiError(409, "Conflict", "Код уже запрошен. Используйте текущий код или дождитесь истечения срока.")
            code = f"{secrets.randbelow(900000) + 100000}"
            phone = phone or client.get("contacts", {}).get("chiefPhone", "375290000000")
            rec = OtpRecord(
                code=code,
                expires_at=time.time() + 300.0,
                masked_phone=self._mask_phone(phone),
            )
            self.otp_codes[document_id] = rec
            return rec

    def revoke_sms(self, document_id: int, issued: OtpRecord | None = None) -> None:
        with self._lock:
            if issued is None or self.otp_codes.get(document_id) is issued:
                self.otp_codes.pop(document_id, None)

    def cancel_draft(self, client_id: int, document_id: int) -> bool:
        with self._lock:
            doc = next((item for item in self.documents.get(client_id, []) if item["id"] == document_id), None)
            if not doc or doc["status"]["id"] not in (17001, 17010):
                return False
            self.otp_codes.pop(document_id, None)
            doc["status"] = {"id": 17060, "name": "Отменён", "businessDescription": "Черновик отозван клиентом."}
            return True

    def save_template_draft(self, client_id: int, session_id: str, draft: TemplateDraft) -> TemplateDraft:
        with self._lock:
            key = (client_id, session_id, draft.templateId)
            if previous := self.template_drafts.get(key):
                draft.id = previous.id
            self.template_drafts[key] = draft
            return draft

    def list_template_drafts(self, client_id: int, session_id: str) -> list[TemplateDraft]:
        with self._lock:
            return [draft.model_copy(deep=True) for (cid, sid, _), draft in self.template_drafts.items()
                    if cid == client_id and sid == session_id]

    def sign_document(
        self,
        client_id: int,
        document_id: int,
        *,
        signer_id: int,
        sign_type: str,
        signature: str,
        certificate_serial: str | None = None,
    ) -> dict[str, Any]:
        self.check_fault("sign")
        with self._lock:
            if client_id not in self.clients:
                raise BankApiError(404, "Not Found", f"Клиент с id={client_id} не найден")
            docs = self.documents.get(client_id, [])
            doc = next((d for d in docs if int(d["id"]) == document_id), None)
            if not doc:
                raise BankApiError(
                    404, "Not Found", f"Документ id={document_id} у клиента {client_id} не найден"
                )

            cur_status_id = doc["status"]["id"]
            if cur_status_id != 17010:
                raise BankApiError(
                    409,
                    "Conflict",
                    f"Подписание невозможно: документ id={document_id} находится в статусе '{doc['status']['name']}' ({cur_status_id})",
                )

            if sign_type == "OTP_SMS":
                otp = self.otp_codes.get(document_id)
                if not otp or time.time() > otp.expires_at:
                    raise BankApiError(
                        422,
                        "Unprocessable Entity",
                        "Одноразовый SMS-код не запрашивался или истёк срок его действия.",
                    )
                if not secrets.compare_digest(signature.strip().encode(), otp.code.encode()):
                    otp.attempts_left -= 1
                    if otp.attempts_left == 0:
                        self.otp_codes.pop(document_id, None)
                    raise BankApiError(
                        422,
                        "Unprocessable Entity",
                        "Неверный одноразовый SMS-код подтверждения. Проверьте код и повторите.",
                    )
            else:
                if not certificate_serial or len(signature.strip()) < 8:
                    raise BankApiError(
                        422,
                        "Unprocessable Entity",
                        "Ошибка проверки ЭЦП: отсутствует серийный номер сертификата или подпись повреждена.",
                    )

            attrs = {a["enumName"]: a["value"] for a in doc["attributes"]}
            cust_acc = attrs.get("COMMON_COLUMNS_CUSTOMER_ACCOUNT") or ""
            acc_obj = self.accounts.get(cust_acc)
            if not acc_obj or acc_obj["clientId"] != client_id:
                raise BankApiError(
                    422, "Unprocessable Entity", f"Счёт списания {cust_acc} недоступен"
                )

            amount_dec = decimal.Decimal(str(attrs.get("COMMON_COLUMNS_AMOUNT", "0")))
            balance_dec = decimal.Decimal(str(acc_obj["balance"]))
            if balance_dec < amount_dec:
                raise BankApiError(
                    422,
                    "Unprocessable Entity",
                    f"Недостаточно средств на счёте {cust_acc}: доступно {balance_dec:.2f} BYN, требуется {amount_dec:.2f} BYN.",
                )

            new_balance = balance_dec - amount_dec
            acc_obj["balance"] = f"{new_balance:.2f}"
            self.otp_codes.pop(document_id, None)

            now_str = dt.datetime.now().strftime("%d.%m.%Y %H:%M:%S")
            attrs["COMMON_COLUMNS_DATE_RECEIVED"] = now_str
            attrs["COMMON_COLUMNS_DOC_REFERENCE"] = f"ABS{document_id}"
            doc["attributes"] = [{"enumName": k, "value": v} for k, v in attrs.items()]
            doc["status"] = {
                "id": 17020,
                "name": "Принят банком",
                "businessDescription": "ЭПД подписан и принят АБС банка, сформировано MX pain.001 для BISS",
                "iconName": "InProgress",
                "statusColor": "#2B7DE9",
            }
            return copy.deepcopy(doc)
