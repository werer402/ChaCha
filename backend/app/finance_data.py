"""Synthetic account activity, cash calendars and payroll inputs for the bank simulator."""
from __future__ import annotations

import datetime as dt
import json
from decimal import Decimal, ROUND_HALF_UP
from pathlib import Path
from zoneinfo import ZoneInfo

DEMO = json.loads((Path(__file__).resolve().parent.parent / "data" / "finance_demo.json").read_text(encoding="utf-8"))
BYN = "BYN"


def bank_today() -> dt.date:
    return dt.datetime.now(ZoneInfo("Europe/Minsk")).date()


def money(value: Decimal | str | int) -> Decimal:
    return Decimal(value).quantize(Decimal("0.01"), rounding=ROUND_HALF_UP)


def month_start(value: dt.date, offset: int = 0) -> dt.date:
    year, month = divmod(value.year * 12 + value.month - 1 + offset, 12)
    return dt.date(year, month + 1, 1)


def profile(client_id: int) -> dict:
    return DEMO["profiles"].get(str(client_id), {})


def payroll_registry(client: dict, period: dt.date, account: str) -> dict | None:
    data = profile(client["id"]).get("payroll")
    if not data:
        return None
    payment_day, tax_day, employees = data
    rates = {name: Decimal(value) for name, value in DEMO["payrollRates"].items()}
    rows = []
    fields = ("gross", "incomeTax", "employeeContribution", "employerContribution", "net", "taxes", "employerCost")
    for index, (name, role, gross_value) in enumerate(employees, 1):
        gross = money(gross_value)
        income_tax = money(gross * rates["incomeTax"])
        employee_contribution = money(gross * rates["employeeContribution"])
        employer_contribution = money(gross * rates["employerContribution"])
        net = gross - income_tax - employee_contribution
        taxes = income_tax + employee_contribution + employer_contribution
        row = dict(zip(fields, map(str, (gross, income_tax, employee_contribution, employer_contribution,
                                         net, taxes, gross + employer_contribution))))
        rows.append({"id": index, "name": name, "role": role, "account": f"BY00DEMO{client['id']:010d}{index:010d}",
                     "bank": "Демонстрационный банк", "bic": "DEMOBY2X", **row})
    totals = {key: str(sum(Decimal(row[key]) for row in rows)) for key in fields}
    return {
        "period": period.strftime("%Y-%m"),
        "account": account,
        "currency": BYN,
        "paymentDate": period.replace(day=payment_day).isoformat(),
        "taxDate": period.replace(day=tax_day).isoformat(),
        "purpose": f"Выплата зарплаты по ведомости за {period:%m.%Y}",
        "employees": rows,
        "rates": {key: str(value * 100) for key, value in rates.items()},
        **totals,
    }


def finance_calendar(client: dict, start: dt.date, end: dt.date, today: dt.date, paid: dict[str, dict]) -> list[dict]:
    data = profile(client["id"])
    accounts = client["accounts"]
    if not data or not accounts:
        return []
    events = []
    month = month_start(start)
    while month <= end:
        period = month.strftime("%Y-%m")
        for day, title, category, amount, account_index in data["events"]:
            date = month.replace(day=day)
            if start <= date <= end:
                actual = date < today
                variation = Decimal(95 + (month.month + day) % 11) / 100 if actual else 1
                events.append({"date": date.isoformat(), "title": title, "category": category,
                               "account": accounts[account_index], "amount": str(money(Decimal(amount) * variation)),
                               "kind": "actual" if actual else "planned"})
        registry = payroll_registry(client, month, accounts[0])
        if registry:
            paid_register = paid.get(period)
            obligations = (
                ("paymentDate", "Зарплата сотрудникам", "Зарплата", "net"),
                ("taxDate", "Налоги и взносы по зарплате", "Налоги и взносы", "taxes"),
            )
            for date_key, title, category, amount_key in obligations:
                date = dt.date.fromisoformat(registry[date_key])
                if category == "Зарплата" and paid_register:
                    continue
                # Prior months form synthetic history. An unpaid current obligation can be overdue.
                actual = month < month_start(today) and date < today
                date = date if actual else max(date, today)
                if start <= date <= end:
                    if category != "Зарплата" and paid_register:
                        registry_account = paid_register["account"]
                    else:
                        registry_account = accounts[0]
                    events.append({"date": date.isoformat(), "title": title, "category": category, "account": registry_account,
                                   "amount": str(-Decimal(registry[amount_key])), "kind": "actual" if actual else "obligation"})
        month = month_start(month, 1)
    return events
