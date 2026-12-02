import datetime as dt
import pathlib
import tempfile
import unittest
from decimal import Decimal
from unittest.mock import AsyncMock, patch

from fastapi.testclient import TestClient

from app.audit import AuditLogger
from app.bank_store import BankStore
from app.finance_data import bank_today, month_start
from app.main import create_app
from app.sms import SmsGateway

CLIENT = 2000000020


class FinanceWorkflowTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.store = BankStore()
        with patch.object(SmsGateway, "from_env", return_value=SmsGateway()):
            self.app = create_app(self.store, AuditLogger(pathlib.Path(folder.name) / "finance.db"))
        agent = self.app.state.orchestrator
        agent.demo_date = dt.date(2026, 12, 2)
        agent.llm_config.chat_completion = AsyncMock(side_effect=RuntimeError("test"))
        agent._try_ollama_tool_plan = AsyncMock(return_value=None)
        self.client = TestClient(self.app)
        self.period = month_start(bank_today()).isoformat()

    def turn(self, text, session="finance", client_id=CLIENT):
        response = self.client.post("/api/agent/chat", json={"sessionId": session, "message": text, "clientId": client_id})
        self.assertEqual(response.status_code, 200, response.text)
        return response.json()

    def test_finance_capability_and_empty_profiles(self):
        health = self.client.get("/api/health")
        self.assertEqual(health.status_code, 200)
        self.assertEqual(health.json()["financeApiVersion"], 1)

        params = {"clientId": 2000000023}
        analysis = self.client.get("/api/agent/analysis", params=params)
        self.assertEqual(analysis.status_code, 200)
        self.assertEqual(analysis.json()["charts"], [])
        self.assertTrue(analysis.json()["gaps"])

        payroll = self.client.get("/api/agent/payroll", params={**params, "period": self.period})
        self.assertEqual(payroll.status_code, 404)
        self.assertIn("нет зарплатной ведомости", payroll.json()["detail"])

    def test_analysis_reconciles_accounts_calendar_and_chart(self):
        report = self.client.get("/api/agent/analysis", params={"clientId": CLIENT, "days": 30}).json()
        available = Decimal(report["available"])
        projected = Decimal(report["projected"])
        self.assertEqual(available, sum(Decimal(row["balance"]) for row in report["accounts"]))
        self.assertEqual(projected, available + Decimal(report["expectedIn"]) - Decimal(report["expectedOut"]))
        self.assertEqual(projected, Decimal(report["events"][-1]["balanceAfter"]))
        self.assertEqual(Decimal(report["stressProjected"]), available - Decimal(report["expectedOut"]))
        self.assertEqual({chart["kind"] for chart in report["charts"]}, {"forecast", "movement", "expenses"})
        end = [point for point in report["charts"][0]["points"] if point["date"] == report["end"]]
        self.assertEqual(Decimal(end[0]["value"]), projected)
        result = self.turn("Объясни стратегию на ближайший месяц")
        self.assertIn("резерв", result["reply"])
        selected_account = report["accounts"][0]["account"]
        scoped_report = self.client.get("/api/agent/analysis", params={
            "clientId": CLIENT, "days": 30, "account": selected_account,
        }).json()
        self.assertEqual(result["charts"][0], scoped_report["charts"][0])
        self.assertNotEqual(scoped_report["available"], report["available"])
        self.assertTrue(all(event["account"] == selected_account for event in scoped_report["events"]))
        self.assertTrue(any("finance-activity" in call["path"] for call in result["trace"]["apiCalls"]))
        self.assertIn("Принятые допущения", self.turn("Почему ты так решил?")["reply"])
        focused = self.turn("Сколько денег останется после зарплаты?")
        self.assertEqual(focused["trace"]["intent"], "cashflow_forecast")
        self.assertTrue(focused["reply"].startswith("После события «Зарплата сотрудникам»"))

    def test_chart_and_budget_clarifications_keep_context(self):
        chart = self.turn("Построй график")
        self.assertEqual(chart["trace"]["intent"], "finance_clarification")
        self.assertIn("Расходы по категориям", chart["suggestions"])
        result = self.turn("Расходы за прошлый месяц")
        self.assertEqual(result["charts"][0]["kind"], "expenses")
        self.assertIn("01.11–30.11", result["reply"])

        budget = self.turn("Хватит ли денег на закупку?", session="budget")
        self.assertIn("сумма", budget["reply"])
        date = self.turn("1500 BYN", session="budget")
        self.assertIn("дату", date["reply"])
        result = self.turn("Завтра", session="budget")
        self.assertEqual(result["trace"]["intent"], "cashflow_forecast")
        self.assertIn("Дополнительный расход", " ".join(result["trace"]["assumptions"]))
        self.assertFalse(result["draft"])

    def test_payroll_requires_code_and_debits_once(self):
        agent = self.app.state.orchestrator
        agent.demo_date = bank_today()
        question = self.turn("Оплати всем работникам зарплату")
        self.assertIn("За какой месяц", question["reply"])
        self.assertIsNone(question["payroll"])

        data = self.turn("За текущий месяц")["payroll"]
        self.assertEqual(len(data["employees"]), 5)
        self.assertEqual(Decimal(data["gross"]), sum(Decimal(row["gross"]) for row in data["employees"]))
        self.assertEqual(Decimal(data["employerCost"]), Decimal(data["net"]) + Decimal(data["taxes"]))
        account = data["account"]
        before = Decimal(self.store.get_balance(account)["balance"])
        target = {"sessionId": "finance", "clientId": CLIENT, "documentId": data["documentId"]}
        self.assertIsNotNone(self.turn("Да")["payroll"])
        self.assertEqual(self.client.post("/api/agent/confirm-sms", json={**target, "smsCode": "123456"}).status_code, 422)
        self.assertEqual(self.client.post("/api/agent/request-sms", json={**target, "sessionId": "other"}).status_code, 409)
        self.assertEqual(Decimal(self.store.get_balance(account)["balance"]), before)

        second = self.client.post("/api/agent/payroll", params={
            "clientId": CLIENT, "period": self.period, "sessionId": "other",
        }).json()
        rival = {**target, "documentId": second["documentId"], "sessionId": "other"}
        other_code = self.client.post("/api/agent/request-sms", json=rival).json()["demoSmsCode"]
        code = self.client.post("/api/agent/request-sms", json=target).json()["demoSmsCode"]
        wrong = "000000" if code != "000000" else "999999"
        self.assertEqual(self.client.post("/api/agent/confirm-sms", json={**target, "smsCode": wrong}).status_code, 422)
        self.assertEqual(self.client.post("/api/agent/confirm-sms", json={**target, "smsCode": code}).status_code, 200)
        after = Decimal(self.store.get_balance(account)["balance"])
        self.assertEqual(after, before - Decimal(data["net"]))
        self.assertEqual(self.client.post("/api/agent/confirm-sms", json={**rival, "smsCode": other_code}).status_code, 409)
        self.assertEqual(self.client.post("/api/agent/confirm-sms", json={**target, "smsCode": code}).status_code, 409)
        self.assertEqual(Decimal(self.store.get_balance(account)["balance"]), after)

        paid = self.client.get("/api/agent/payroll", params={"clientId": CLIENT, "period": self.period}).json()
        self.assertEqual(paid["paidDocumentId"], target["documentId"])
        self.assertTrue(all(row["status"] == "Принят банком" for row in paid["employees"]))
        report = self.client.get("/api/agent/analysis", params={"clientId": CLIENT, "days": 1}).json()
        self.assertFalse(any(row["category"] == "Зарплата" for row in report["events"]))

    def test_payroll_tax_is_read_only_and_missing_data_is_explicit(self):
        before = self.store.list_documents(CLIENT)
        self.assertIn("За какой месяц", self.turn("Рассчитай налоги по всем зарплатам")["reply"])
        result = self.turn("За следующий месяц")
        self.assertIsNotNone(result["payroll"])
        self.assertIn("условным", result["reply"])
        self.assertIsNone(result["payroll"]["documentId"])
        self.assertEqual(before, self.store.list_documents(CLIENT))
        missing = self.turn("Посчитай налоги по зарплате за текущий месяц", session="other-client", client_id=2000000023)
        self.assertIn("нужен список сотрудников", missing["reply"].lower())
