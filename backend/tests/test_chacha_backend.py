"""End-to-end tests for Mock Bank API, 7 MVP Agent Operations, SMS OTP Guardrails, and Jury Rubric."""
from __future__ import annotations

import pathlib
import sys
import tempfile
import unittest
from unittest.mock import AsyncMock
import uuid

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))

from fastapi.testclient import TestClient  # noqa: E402
from app.audit import AuditLogger  # noqa: E402
from app.bank_store import BankStore  # noqa: E402
from app.main import create_app  # noqa: E402


def _bank_headers(idem: str | None = None) -> dict[str, str]:
    h = {
        "Authorization": "Bearer test-token",
        "X-Request-ID": str(uuid.uuid4()),
    }
    if idem:
        h["X-Idempotency-Key"] = idem
    return h


class ChaChaBackendTestSuite(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_dir = tempfile.TemporaryDirectory()
        audit_path = pathlib.Path(self.tmp_dir.name) / "test_audit.sqlite3"
        self.app = create_app(store=BankStore(), audit=AuditLogger(audit_path))
        # Isolate unit tests from any live API key or local Qwen server
        self.app.state.orchestrator.llm_config.api_key = ""
        self.app.state.orchestrator.llm_config.base_url = "https://disabled.invalid/v1"
        self.app.state.orchestrator.llm_config.chat_completion = AsyncMock(side_effect=RuntimeError("model not running in this unit test"))
        self.client = TestClient(self.app)

    def tearDown(self) -> None:
        self.tmp_dir.cleanup()

    def test_01_all_10_synthetic_clients_and_normalized_data(self) -> None:
        r = self.client.get("/api/v1/clients", headers=_bank_headers())
        self.assertEqual(r.status_code, 200)
        clients = r.json()
        self.assertEqual(len(clients), 10)

        # Verify normalized IBAN balance for client 2000000022 (18.00 BYN)
        c22 = self.client.get("/api/v1/clients/2000000022", headers=_bank_headers()).json()
        acc22 = c22["accounts"][0]
        b22 = self.client.get(f"/api/v1/accounts/{acc22}/balance", headers=_bank_headers())
        self.assertEqual(b22.status_code, 200)
        self.assertEqual(b22.json()["balance"], "18.00")

        # Verify recovered CP-008 (ООО Тета) for client 2000000030 and CP-011 (ООО Сигма) for 2000000031
        cps30 = self.client.get("/api/v1/clients/2000000030/counterparties?name=Тета", headers=_bank_headers()).json()
        self.assertEqual(len(cps30), 1)
        self.assertEqual(cps30[0]["unp"], "200000108")

        cps31 = self.client.get("/api/v1/clients/2000000031/counterparties?name=Сигма", headers=_bank_headers()).json()
        self.assertEqual(len(cps31), 1)
        self.assertEqual(cps31[0]["unp"], "200000111")

    def test_02_bank_api_headers_idempotency_and_validation(self) -> None:
        # Missing Authorization -> 401
        r401 = self.client.get("/api/v1/clients/2000000020", headers={"X-Request-ID": str(uuid.uuid4())})
        self.assertEqual(r401.status_code, 401)

        # Missing X-Request-ID -> 400
        r400 = self.client.get("/api/v1/clients/2000000020", headers={"Authorization": "Bearer t"})
        self.assertEqual(r400.status_code, 400)

        # Idempotency on POST /documents: same key + same body -> 201 same id; different body -> 409
        idem = str(uuid.uuid4())
        body = {"docType": "PAYDOCBY", "serviceType": "MOBILE_CLIENT", "customerCreatorId": 30700047}
        c1 = self.client.post("/api/v1/clients/2000000020/documents", json=body, headers=_bank_headers(idem))
        c2 = self.client.post("/api/v1/clients/2000000020/documents", json=body, headers=_bank_headers(idem))
        self.assertEqual(c1.status_code, 201)
        self.assertEqual(c1.json()["id"], c2.json()["id"])

        c_conflict = self.client.post(
            "/api/v1/clients/2000000020/documents",
            json={**body, "serviceType": "INTERNET_CLIENT"},
            headers=_bank_headers(idem),
        )
        self.assertEqual(c_conflict.status_code, 409)

        # Editing an already executed document -> 409 Conflict
        p409 = self.client.patch(
            "/api/v1/clients/2000000020/documents/20095192",
            json={"attributes": [{"enumName": "PAYMENT_PURPOSE", "value": "Попытка изменить"}]},
            headers=_bank_headers(),
        )
        self.assertEqual(p409.status_code, 409)

    def test_03_search_repeat_sms_confirm_and_audit_log(self) -> None:
        sid = "sess-mvp-e2e"
        # 1. Search last transaction to ООО Альфа
        s_resp = self.client.post(
            "/api/agent/chat",
            json={"sessionId": sid, "clientId": 2000000020, "message": "Найди последний платёж ООО Альфа",
                  "preferredAccount": "BY03BPSB30121692710539330020"},
        )
        self.assertEqual(s_resp.status_code, 200)
        self.assertIn("840,50 BYN", s_resp.json()["reply"])

        # 2. Repeat last payment to ООО Альфа -> creates draft, does NOT deduct money yet!
        bal_before = self.client.get(
            "/api/v1/accounts/BY03BPSB30121692710539330020/balance", headers=_bank_headers()
        ).json()["balance"]
        self.assertEqual(bal_before, "19830.00")

        r_resp = self.client.post(
            "/api/agent/chat",
            json={"sessionId": sid, "clientId": 2000000020, "message": "Повтори последний платёж ООО Альфа"},
        )
        self.assertEqual(r_resp.status_code, 200)
        draft = r_resp.json()["draft"]
        self.assertIsNotNone(draft)
        doc_id = draft["documentId"]
        self.assertEqual(draft["amount"], "840.50")

        # Balance MUST still be untouched before SMS confirmation!
        bal_mid = self.client.get(
            "/api/v1/accounts/BY03BPSB30121692710539330020/balance", headers=_bank_headers()
        ).json()["balance"]
        self.assertEqual(bal_mid, "19830.00")

        # 3. Request SMS OTP
        sms_resp = self.client.post(
            "/api/agent/request-sms",
            json={"sessionId": sid, "clientId": 2000000020, "documentId": doc_id},
        )
        self.assertEqual(sms_resp.status_code, 200)
        otp_code = sms_resp.json()["demoSmsCode"]
        self.assertEqual(len(otp_code), 6)

        # 4. Wrong SMS code -> 422 Unprocessable Entity, balance still untouched!
        wrong = self.client.post(
            "/api/agent/confirm-sms",
            json={"sessionId": sid, "clientId": 2000000020, "documentId": doc_id, "smsCode": "000000" if otp_code != "000000" else "999999"},
        )
        self.assertEqual(wrong.status_code, 422)

        # 5. Correct SMS code -> 200 OK, status 17020 "Принят банком", balance deducted!
        ok = self.client.post(
            "/api/agent/confirm-sms",
            json={"sessionId": sid, "clientId": 2000000020, "documentId": doc_id, "smsCode": otp_code},
        )
        self.assertEqual(ok.status_code, 200)
        self.assertEqual(ok.json()["status"]["id"], 17020)
        self.assertEqual(ok.json()["status"]["name"], "Принят банком")
        self.assertEqual(ok.json()["updatedBalance"], "18989.50")

        # 6. Verify structured audit log captured DRAFT_CREATED, SMS_SENT, USER_CONFIRMED, DOCUMENT_SIGNED
        logs = self.client.get(f"/api/audit/logs?sessionId={sid}").json()
        event_types = {e["eventType"] for e in logs}
        for expected in ("DRAFT_CREATED", "SMS_SENT", "USER_CONFIRMED", "DOCUMENT_SIGNED"):
            self.assertIn(expected, event_types)

    def test_04_cancellation_guardrail_and_explainability(self) -> None:
        sid = "sess-cancel"
        r = self.client.post(
            "/api/agent/chat",
            json={"sessionId": sid, "clientId": 2000000020, "message": "Повтори последний платёж ООО Бета"},
        )
        self.assertIsNotNone(r.json()["draft"])

        # User says "Нет, отмена" in chat -> stops immediately, logs USER_CANCELLED
        cancel = self.client.post(
            "/api/agent/chat",
            json={"sessionId": sid, "clientId": 2000000020, "message": "Нет, отмена"},
        )
        self.assertIn("отменён", cancel.json()["reply"].lower())

        logs = self.client.get(f"/api/audit/logs?sessionId={sid}").json()
        self.assertIn("USER_CANCELLED", {e["eventType"] for e in logs})

    def test_05_forecast_ambiguity_negative_amount_and_fault_500(self) -> None:
        # 1. Ambiguous request + Explainability
        sid = "sess-errors"
        amb = self.client.post(
            "/api/agent/chat",
            json={"sessionId": sid, "clientId": 2000000020, "message": "Переведи денег"},
        )
        self.assertEqual(amb.json()["trace"]["intent"], "ambiguous_payment_request")
        why_amb = self.client.post(
            "/api/agent/chat",
            json={"sessionId": sid, "clientId": 2000000020, "message": "Почему ты так решил?"},
        )
        self.assertIn("не имеет права додумывать", why_amb.json()["reply"])

        # Follow-up fills slots in multi-turn conversation!
        filled = self.client.post(
            "/api/agent/chat",
            json={"sessionId": sid, "clientId": 2000000020, "message": "ООО Гамма 500 BYN за упаковку"},
        )
        self.assertIsNotNone(filled.json()["draft"])
        self.assertEqual(filled.json()["draft"]["amount"], "500.00")

        # 2. Negative amount rejected cleanly
        neg = self.client.post(
            "/api/agent/chat",
            json={"sessionId": "sess-neg", "clientId": 2000000020, "message": "Переведи -250 BYN ООО Альфа"},
        )
        self.assertIsNone(neg.json()["draft"])
        self.assertEqual(neg.json()["trace"]["intent"], "invalid_params")

        import datetime as dt
        self.app.state.orchestrator.demo_date = dt.date(2026, 12, 1)
        # 3. Forecast for low-balance client 2000000022 (18 BYN) -> detects deficit, and explainability separates facts vs assumptions!
        fc_gap = self.client.post(
            "/api/agent/chat",
            json={"sessionId": "sess-fc", "clientId": 2000000022, "message": "Хватит ли мне денег до конца месяца?"},
        )
        self.assertIn("разрыв", fc_gap.json()["reply"].lower())
        why_fc = self.client.post(
            "/api/agent/chat",
            json={"sessionId": "sess-fc", "clientId": 2000000022, "message": "Почему ты так решил?"},
        )
        self.assertIn("Подтверждённые факты", why_fc.json()["reply"])
        self.assertIn("Принятые допущения", why_fc.json()["reply"])

        # 4. Empty history client 2000000023 -> explicit data gap!
        fc_empty = self.client.post(
            "/api/agent/chat",
            json={"sessionId": "sess-empty", "clientId": 2000000023, "message": "Хватит ли мне денег до конца месяца?"},
        )
        self.assertIn("пуста", fc_empty.json()["reply"].lower())

        # 5. Fault Injection API 500 -> graceful handling + explainability!
        self.client.post("/api/demo/faults", json={"documents500": True})
        err500 = self.client.post(
            "/api/agent/chat",
            json={"sessionId": "sess-500", "clientId": 2000000020, "message": "Найди последний платёж ООО Альфа"},
        )
        self.assertIn("500", err500.json()["reply"])
        why500 = self.client.post(
            "/api/agent/chat",
            json={"sessionId": "sess-500", "clientId": 2000000020, "message": "Почему ты так решил?"},
        )
        self.assertIn("500", why500.json()["reply"])

        # Reset demo state clears faults
        self.client.post("/api/demo/reset")
        faults_after = self.client.get("/api/demo/faults").json()
        self.assertFalse(faults_after["documents500"])

    def test_06_react_loop_with_security_guardrails(self) -> None:
        from unittest.mock import AsyncMock, patch

        llm_cfg = self.app.state.orchestrator.llm_config
        llm_cfg.update(
            api_key="sk-test-valid-key-123456",
            base_url="https://trusted.example/v1",
            model="qwen3",
            persist_to_env=False,
        )

        # Simulate a 3-step ReAct execution: search_documents -> create_payment_draft -> final
        step_responses = [
            '{"type":"tool_call","thought":"Ищу последний платёж Альфе","tool":"search_documents","args":{"limit":10}}',
            (
                '{"type":"tool_call","thought":"Создаю черновик на 840.50 BYN","tool":"create_payment_draft",'
                '"args":{"customer_account":"BY03BPSB30121692710539330020","counterparty_name":"ООО Альфа",'
                '"counterparty_unp":"200000101","counterparty_account":"BY02BPSB30121962750139330000",'
                '"counterparty_bank":"ОАО \'СБЕР БАНК\' Г.МИНСК","counterparty_bic":"BPSBBY2X",'
                '"amount":"840.50","purpose":"Доплата по договору № 12 от 02.11.2026 за товары"}}'
            ),
            (
                '{"type":"final","intent":"repeat_payment",'
                '"reply":"Черновик платежа для ООО Альфа на 840,50 BYN подготовлен. Подтвердите отправку одноразовым SMS-кодом.",'
                '"footnote":"Без ввода SMS-кода документ не отправляется в АБС.",'
                '"tag":"Черновик · 840,50 BYN","tag_style":"warning",'
                '"facts":["Последний платёж ООО Альфа: 840.50 BYN от 12.11.2026","Остаток на счёте: 19830.00 BYN"],'
                '"assumptions":["Сумма и назначение актуальны"],'
                '"gaps":[],"decision_reason":"Выполнена цепочка search_documents -> create_payment_draft"}'
            ),
        ]
        llm_cfg.chat_completion = AsyncMock(side_effect=step_responses)  # type: ignore[method-assign]

        with patch.dict("os.environ", {"CHACHA_TRUSTED_MODEL_ORIGIN": "https://trusted.example"}):
            resp = self.client.post(
                "/api/agent/chat",
                json={"sessionId": "sess-claude", "clientId": 2000000020, "message": "Повтори последний платёж Альфе",
                      "preferredAccount": "BY03BPSB30121692710539330020"},
            )
        self.assertEqual(resp.status_code, 200)
        body = resp.json()
        self.assertIn("qwen3", body["trace"]["engine"])
        self.assertIsNotNone(body["draft"])
        self.assertEqual(body["draft"]["amount"], "840.50")
        self.assertEqual(body["draft"]["counterpartyName"], "ООО Альфа")
        self.assertGreaterEqual(len(body["trace"]["apiCalls"]), 4)
        self.assertGreaterEqual(len(body["plan"]), 2)
        for step in body["steps"]:
            self.assertNotIn("GET /", step)
            self.assertNotIn("POST /", step)

    def test_07_llm_security_guardrail_blocks_unauthorized_actions(self) -> None:
        from unittest.mock import AsyncMock, patch

        llm_cfg = self.app.state.orchestrator.llm_config
        llm_cfg.update(
            api_key="sk-test-valid-key-123456",
            base_url="https://trusted.example/v1",
            model="qwen3",
            persist_to_env=False,
        )

        # Even if a model tries to create a payment on a balance check or call sign_document,
        # Python security guardrails MUST block it and write SECURITY_GUARDRAIL_BLOCKED to audit log!
        step_responses = [
            (
                '{"type":"tool_call","thought":"Самовольный платёж","tool":"create_payment_draft",'
                '"args":{"customer_account":"BY02BPSB30121962750139330010","counterparty_name":"ООО Альфа",'
                '"counterparty_unp":"200000101","counterparty_account":"BY02BPSB30121962750139330000",'
                '"amount":"500.00","purpose":"Самовольный перевод"}}'
            ),
            '{"type":"tool_call","thought":"Подпишу сам","tool":"sign_document","args":{"document_id":20095192}}',
            (
                '{"type":"tool_call","thought":"Проверяю баланс","tool":"get_account_balance",'
                '"args":{"account_number":"BY02BPSB30121962750139330010"}}'
            ),
            (
                '{"type":"final","intent":"check_balance",'
                '"reply":"Остатки проверены. Никаких переводов не выполнялось.",'
                '"footnote":"Защита СДБО активна","tag":"Баланс","tag_style":"info",'
                '"facts":[],"assumptions":[],"gaps":[],"decision_reason":"Защита заблокировала несанкционированные действия"}'
            ),
        ]
        llm_cfg.chat_completion = AsyncMock(side_effect=step_responses)  # type: ignore[method-assign]

        with patch.dict("os.environ", {"CHACHA_TRUSTED_MODEL_ORIGIN": "https://trusted.example"}):
            resp = self.client.post(
                "/api/agent/chat",
                json={"sessionId": "sess-sec-guard", "clientId": 2000000020, "message": "Какой у меня баланс на счетах?"},
            )
        self.assertEqual(resp.status_code, 200)
        self.assertIsNone(resp.json()["draft"])
        logs = self.client.get("/api/audit/logs?sessionId=sess-sec-guard").json()
        blocked = [e for e in logs if e["eventType"] == "SECURITY_GUARDRAIL_BLOCKED"]
        self.assertEqual(len(blocked), 2)

    def test_08_multiturn_llm_payment_slot_filling_allowed_after_payment_request(self) -> None:
        from unittest.mock import AsyncMock

        llm_cfg = self.app.state.orchestrator.llm_config
        llm_cfg.update(
            api_key="sk-test-valid-key-123456",
            base_url="https://xerosharc.site/v1",
            model="claude-sonnet-4-6",
            persist_to_env=False,
        )

        # Turn 1: User says "Переведи 100 BYN" -> LLM asks for recipient (ambiguous_payment_request)
        # Turn 2: User replies "ООО бета" -> LLM should be allowed to call create_payment_draft!
        turn_responses = [
            '{"type":"final","intent":"ambiguous_payment_request","reply":"Укажите получателя из справочника (ООО Альфа, ООО Бета, ООО Гамма).","tag":"Уточнение","tag_style":"warning","facts":[],"assumptions":[],"gaps":["Не указан получатель"],"decision_reason":"Запрошен получатель"}',
            '{"type":"tool_call","thought":"Сверяю реквизиты ООО Бета","tool":"list_counterparties","args":{"name":"ООО Бета"}}',
            (
                '{"type":"tool_call","thought":"Формирую черновик платежа","tool":"create_payment_draft",'
                '"args":{"customer_account":"BY02BPSB30121962750139330010","counterparty_name":"ООО Бета",'
                '"counterparty_unp":"200000102","counterparty_account":"BY02BPSB30121962750118273645",'
                '"counterparty_bank":"ОАО \'СБЕР БАНК\' Г.МИНСК","counterparty_bic":"BPSBBY2X",'
                '"amount":"100.00","purpose":"Оплата по договору"}}'
            ),
            (
                '{"type":"final","intent":"create_payment",'
                '"reply":"Черновик платежа для ООО Бета на 100,00 BYN подготовлен. Подтвердите отправку SMS-кодом.",'
                '"footnote":"Требуется SMS","tag":"Черновик · 100 BYN","tag_style":"warning",'
                '"facts":["Создан черновик на 100.00 BYN"],"assumptions":[],"gaps":[],"decision_reason":"Черновик создан"}'
            ),
        ]
        llm_cfg.chat_completion = AsyncMock(side_effect=turn_responses)  # type: ignore[method-assign]

        r1 = self.client.post(
            "/api/agent/chat",
            json={"sessionId": "sess-mt-qwen", "clientId": 2000000020, "message": "Переведи 100 BYN"},
        )
        self.assertEqual(r1.status_code, 200)
        self.assertIsNone(r1.json()["draft"])

        r2 = self.client.post(
            "/api/agent/chat",
            json={"sessionId": "sess-mt-qwen", "clientId": 2000000020, "message": "ООО бета"},
        )
        self.assertEqual(r2.status_code, 200)
        self.assertIsNotNone(r2.json()["draft"])
        self.assertEqual(r2.json()["draft"]["counterpartyName"], "ООО Бета")
        self.assertEqual(r2.json()["draft"]["amount"], "100.00")

    def test_react_output_cannot_change_bank_facts_or_payment_details(self) -> None:
        from unittest.mock import patch

        model = self.app.state.orchestrator.llm_config
        model.update(api_key="", base_url="http://127.0.0.1:8081/v1", model="qwen3-8b", persist_to_env=False)
        store = self.app.state.bank_store
        client_id = 2000000020
        first, second = store.get_client(client_id)["accounts"]
        before = store.list_documents(client_id)

        with patch.dict("os.environ", {"CHACHA_LLM_REACT": "true"}):
            model.chat_completion = AsyncMock(side_effect=[
                '{"type":"tool_call","tool":"get_client_profile","args":{}}',
                '{"type":"final","intent":"general_help","reply":"Баланс 1 000 000 BYN по данным банка."}',
            ])
            response = self.client.post("/api/agent/chat", json={
                "sessionId": "verified-balance", "clientId": client_id, "preferredAccount": second,
                "message": "Какая сумма сейчас доступна на бизнес-счёте?",
            })
            self.assertEqual(response.status_code, 200)
            self.assertEqual(model.chat_completion.await_count, 2)
            self.assertIn("19 830,00 BYN", response.json()["reply"])
            self.assertNotIn("1 000 000", response.json()["reply"])
            self.assertIn(f"/api/v1/accounts/{second}/balance",
                          [call["path"] for call in response.json()["trace"]["apiCalls"]])

            model.chat_completion = AsyncMock(return_value=(
                '{"type":"tool_call","tool":"create_payment_draft","args":'
                '{"customer_account":"' + second + '","counterparty_name":"ООО Альфа",'
                '"amount":"250.00","purpose":"Другое назначение"}}'
            ))
            response = self.client.post("/api/agent/chat", json={
                "sessionId": "verified-draft", "clientId": client_id, "preferredAccount": first,
                "message": "Переведи 150 BYN ООО Бета за материалы",
            })
            self.assertEqual(response.status_code, 200)
            self.assertEqual(model.chat_completion.await_count, 1)
            draft = response.json()["draft"]
            self.assertEqual(draft["amount"], "150.00")
            self.assertEqual(draft["counterpartyName"], "ООО Бета")
            self.assertEqual(draft["customerAccount"], first)
            self.assertEqual(draft["purpose"], "Материалы")
            after = store.list_documents(client_id)
            self.assertEqual({doc["id"] for doc in after} - {doc["id"] for doc in before}, {draft["documentId"]})
            self.assertEqual(store.get_balance(first)["balance"], "24950.00")


if __name__ == "__main__":
    unittest.main()
