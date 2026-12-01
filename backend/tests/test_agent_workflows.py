import json
import pathlib
import tempfile
import unittest
from unittest.mock import AsyncMock, patch

import httpx
from fastapi.testclient import TestClient

from app.audit import AuditLogger
from app.bank_store import BankStore
from app.main import create_app
from app.sms import SmsGateway

CLIENT = 2000000020
PAYMENT = "Переведи 150 BYN Николаю Петровичу за материалы"
DOCUMENTS = "Заполни дефолтные данные в шаблонных документах"


class WorkflowTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.store = BankStore()
        self.audit = AuditLogger(pathlib.Path(folder.name) / "audit.db")

    def start(self, gateway=None):
        with patch.object(SmsGateway, "from_env", return_value=gateway or SmsGateway()):
            self.app = create_app(self.store, self.audit)
        self.app.state.orchestrator._try_ollama_tool_plan = AsyncMock(return_value=None)
        return TestClient(self.app)

    def workflow(self, client, message, session="workflow"):
        reply = client.post("/api/agent/chat/stream", json={"sessionId": session, "clientId": CLIENT, "message": message})
        self.assertEqual(reply.status_code, 200)
        events = [json.loads(line) for line in reply.iter_lines()]
        self.assertEqual(events[-1]["type"], "result", events)
        return [event["label"] for event in events[:-1]], events[-1]["response"]

    def test_payment_uses_directory_and_waits_for_sms(self):
        with self.start() as client:
            # Even a conflicting Qwen tool payload cannot supply the actual amount or recipient.
            self.app.state.orchestrator._try_ollama_tool_plan.return_value = (
                "create_new_payment_draft", {"counterparty": "ООО Альфа", "amount": 1000}
            )
            steps, result = self.workflow(client, PAYMENT)
            self.assertEqual(steps, ["Разбираю запрос и выбираю действие", "Запускаю сценарий, выбранный моделью",
                                     "Загружаю профиль организации",
                                     "Проверяю справочник контрагентов", "Проверяю остаток на счёте",
                                     "Создаю платёжный черновик", "Заполняю реквизиты платежа"])
            draft = result["draft"]
            self.assertEqual(draft["counterpartyName"], "Николай Петрович")
            self.assertEqual(draft["amount"], "150.00")
            acc = draft["customerAccount"]
            before = self.store.get_balance(acc)["balance"]
            params = {"sessionId": "workflow", "clientId": CLIENT, "documentId": draft["documentId"]}
            code = client.post("/api/agent/request-sms", json=params).json()["demoSmsCode"]
            self.assertEqual(self.store.get_balance(acc)["balance"], before)
            wrong = "000000"
            self.assertEqual(client.post("/api/agent/confirm-sms", json={**params, "smsCode": wrong}).status_code, 422)
            self.assertEqual(self.store.get_balance(acc)["balance"], before)
            self.assertEqual(client.post("/api/agent/confirm-sms", json={**params, "smsCode": code}).status_code, 200)
            balance = self.store.get_balance(acc)["balance"]
            self.assertNotEqual(balance, before)
            self.assertEqual(client.post("/api/agent/confirm-sms", json={**params, "smsCode": code}).status_code, 409)
            self.assertEqual(self.store.get_balance(acc)["balance"], balance)

    def test_templates_are_filled_in_order_and_have_no_action_for_sms(self):
        with self.start() as client:
            before = self.store.list_documents(CLIENT)
            self.app.state.orchestrator._try_ollama_tool_plan.return_value = ("fill_document_templates", {})
            steps, result = self.workflow(client, DOCUMENTS)
            self.assertEqual(steps[-2:], ["Заполняю «Обновление реквизитов»", "Заполняю «Подключение уведомлений»"])
            drafts = result["templateDrafts"]
            self.assertEqual([draft["templateId"] for draft in drafts], ["details", "notifications"])
            self.assertEqual(drafts[0]["fields"][1]["value"], self.store.get_client(CLIENT)["unp"])
            self.assertTrue(all(draft["status"] == "draft" for draft in drafts))
            self.assertIsNone(result["draft"])
            self.assertEqual(self.store.list_documents(CLIENT), before)
            _, again = self.workflow(client, DOCUMENTS)
            self.assertEqual([draft["id"] for draft in drafts], [draft["id"] for draft in again["templateDrafts"]])

    def test_taxes_do_not_use_the_forecast(self):
        with self.start() as client:
            _, result = self.workflow(client, "Посчитай какие налоги мне нужно заплатить")
            self.assertEqual(result["trace"]["intent"], "tax_requirements")
            self.assertEqual(result["trace"]["apiCalls"], [])
            self.assertIn("налоговый режим", result["reply"])
            self.app.state.orchestrator._try_ollama_tool_plan.assert_not_called()

    def test_live_sms_api_hides_the_code_and_uses_configured_recipient(self):
        gateway = SmsGateway(recipient="+12025550123", account_sid="AC" + "0" * 32,
                             api_key="test-key", api_secret="test-secret", sender="+12025550124")
        with self.start(gateway) as client:
            _, result = self.workflow(client, PAYMENT)
            doc = result["draft"]["documentId"]
            params = {"sessionId": "workflow", "clientId": CLIENT, "documentId": doc}
            with patch("app.sms.httpx.post", return_value=httpx.Response(
                201, json={"status": "queued"}, request=httpx.Request("POST", "https://example.test")
            )) as send:
                response = client.post("/api/agent/request-sms", json=params)
                self.assertEqual(response.status_code, 200)
                self.assertIsNone(response.json()["demoSmsCode"])
                self.assertEqual(send.call_args.kwargs["data"]["To"], gateway.recipient)
                self.assertIn(self.store.otp_codes[doc].code, send.call_args.kwargs["data"]["Body"])
            code = self.store.otp_codes[doc].code
            self.assertEqual(client.post("/api/agent/cancel", json=params).status_code, 200)
            self.assertEqual(client.post("/api/agent/confirm-sms", json={**params, "smsCode": code}).status_code, 409)
            self.assertNotIn(doc, self.store.otp_codes)

    def test_unknown_payee_does_not_inherit_previous_payee_or_accept_one_common_word(self):
        with self.start() as client:
            _, first = self.workflow(client, "Переведи 150 BYN Николаю Петровичу")
            old = first["draft"]
            self.assertIsNotNone(old)
            params = {"sessionId": "workflow", "clientId": CLIENT, "documentId": old["documentId"]}
            code = client.post("/api/agent/request-sms", json=params).json()["demoSmsCode"]
            self.app.state.orchestrator._try_ollama_tool_plan.return_value = (
                "create_new_payment_draft", {"counterparty": "Николай Петрович", "amount": 1500}
            )
            for query in ("Перешли Анне Николавне 1500 BYN", "150 BYN", "Петровичу"):
                _, result = self.workflow(client, query)
                self.assertIsNone(result["draft"], query)
                self.assertIn("не найден", result["reply"])
            self.assertEqual(client.post("/api/agent/confirm-sms", json={**params, "smsCode": code}).status_code, 409)
            workspace = client.get("/api/agent/workspace", params={"sessionId": "workflow", "clientId": CLIENT}).json()
            old_document = next(item for item in workspace["documents"] if item["id"] == old["documentId"])
            self.assertEqual(old_document["status"], "Отменён")

    def test_fill_slots_and_reject_ambiguous_payments(self):
        with self.start() as client:
            _, first = self.workflow(client, "Перешли Николаю Петровичу")
            self.assertIn("Какую сумму", first["reply"])
            _, completed = self.workflow(client, "1 500,50 BYN за доставку")
            self.assertEqual(completed["draft"]["amount"], "1500.50")
            self.assertEqual(completed["draft"]["purpose"], "Доставку")
            for query in ("Переведи 150 BYN Николаю Петровичу или ООО Альфа",
                          "Переведи 10.321 BYN Николаю Петровичу",
                          "Переведи 120 или 150 BYN Николаю Петровичу",
                          "Переведи 150 EUR Николаю Петровичу",
                          "Как перевести 150 BYN Николаю Петровичу?",
                          "Переведи 100 000 000 BYN Николаю Петровичу"):
                _, result = self.workflow(client, query)
                self.assertIsNone(result["draft"], query)

    def test_search_result_can_repeat_exact_document_and_trace_confirmed_payment(self):
        with self.start() as client:
            _, found = self.workflow(client, "Найди последний платёж ООО Альфа")
            self.assertIn("840", found["reply"])
            self.assertTrue(found["repeatPrompt"].startswith("Повтори платёж #"))
            _, draft_result = self.workflow(client, found["repeatPrompt"])
            draft = draft_result["draft"]
            self.assertEqual(draft["amount"], "840.50")
            self.assertEqual(draft["counterpartyName"], "ООО Альфа")
            params = {"sessionId": "workflow", "clientId": CLIENT, "documentId": draft["documentId"]}
            code = client.post("/api/agent/request-sms", json=params).json()["demoSmsCode"]
            client.post("/api/demo/faults", json={"balance500": True})
            confirmed = client.post("/api/agent/confirm-sms", json={**params, "smsCode": code}).json()
            self.assertEqual(confirmed["updatedBalance"], "—")
            self.assertIn("Остаток сейчас недоступен", confirmed["reply"])
            _, why = self.workflow(client, "Почему ты так решил?")
            self.assertIn("500", why["reply"])
            self.assertIn("после проверки одноразового кода", why["reply"])
            events = client.get("/api/audit/logs", params={"sessionId": "workflow"}).json()
            self.assertTrue(any(event["eventType"] == "USER_CONFIRMED" for event in events))

    def test_demo_model_policy_uses_loopback_or_explicit_origin(self):
        from app.agent_orchestrator import planner_allowed
        with patch.dict("os.environ", {"CHACHA_TRUSTED_MODEL_ORIGIN": "https://trusted.example:8443"}):
            self.assertTrue(planner_allowed("http://127.0.0.1:8081/v1"))
            self.assertTrue(planner_allowed("https://trusted.example:8443/v1"))
            self.assertFalse(planner_allowed("https://public.example/v1"))
            self.assertFalse(planner_allowed("https://trusted.example:443/v1"))
            self.assertFalse(planner_allowed("http://localhost@public.example/v1"))
