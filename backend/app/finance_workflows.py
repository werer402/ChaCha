"""Read-only cash analysis and payroll chat intent routing."""
from __future__ import annotations

import datetime as dt
import re
from collections import defaultdict
from dataclasses import dataclass
from decimal import Decimal
from typing import TYPE_CHECKING

from .finance_data import BYN, bank_today, month_start
from .progress import PlanTracker
from .schemas import AgentChatResponse, ExecutionTrace, FinanceChart, FinanceEvent, FinanceOverview, PayrollPreview

if TYPE_CHECKING:
    from .agent_orchestrator import BankInternalClient, SessionContext


FORECAST = re.compile(
    r"прогноз|стратеги|кассов\w*\s+разрыв|до\s+конца\s+месяца|(?:ближайш|следующ)\w*\s+месяц"
    r"|хватит\s+ли|сколько\s+.{0,30}останется|когда\s+.{0,35}(?:поступ|спиш|оплат|плат)|"
    r"остат\w*\s+(?:через|к\s+концу)|(?:что\s+будет|как\s+изменится).{0,30}баланс\w*\s+через"
    r"|план\w*\s+(?:денег|платежей|расходов|на\s+месяц)|плат[её]жн\w*\s+календар", re.I)
ACCOUNT_ANALYSIS = re.compile(r"(?:анализ|проанализир|разбер)\w*.{0,35}\b(?:сч[её]т|денег|финанс)\w*", re.I)
HISTORY = re.compile(r"движени\w*\s+(?:средств|денег)|расход\w*\s+и\s+поступлен|доход\w*\s+и\s+расход"
                     r"|денежн\w*\s+поток|сколько\s+.{0,30}(?:пришл[ои]|списал|ушл[ои]|поступил|потратил)", re.I)
CATEGORIES = re.compile(r"категори|структур\w*\s+расход|на\s+что\s+(?:ушли|трачу|потрат)|крупн\w*\s+расход", re.I)
GRAPH = re.compile(r"график|диаграм", re.I)
PAYROLL = re.compile(r"зарплат|\bфот\b|\bведомост|платеж\w*\s+сотрудник|(?:выплат|оплат|заплат)\w*\s+всем\s+(?:работ|рабоч|сотруд)", re.I)
PAY_PAYROLL = re.compile(r"\b(?:выплат[иь]|оплат[иь]|заплат[иь]|отправь|перечисли|переведи|подготовь|сформируй|начисли)\w*\b", re.I)
READ_ONLY = re.compile(r"налог|взнос|рассчита|посчита|сколько|хватит|прогноз|график", re.I)
MONTHS = ("январ", "феврал", "март", "апрел", "ма", "июн", "июл", "август", "сентябр", "октябр", "ноябр", "декабр")
DAYS = re.compile(r"(\d{1,4})\s*(?:дн\w*|день|дня)\b", re.I)
COST = re.compile(r"(?<![\d-])(\d[\d \u00a0]*(?:[.,]\d{1,2})?)\s*(?:BYN|руб\w*|р\.)\b", re.I)
EXTRA_COST = re.compile(r"\bхватит\s+ли\b.{0,80}(?:\bна\s+(?!сч[её]т)|куп|закуп|оплат|потрат)", re.I)


def fmt(value: Decimal | str, currency: str = BYN) -> str:
    return f"{Decimal(value):,.2f}".replace(",", " ").replace(".", ",") + f" {currency}"


def short_day(value: str) -> str:
    return dt.date.fromisoformat(value).strftime("%d.%m")


@dataclass(frozen=True)
class AnalysisQuery:
    mode: str
    days: int = 30
    account: str | None = None
    expense: Decimal | None = None
    expense_date: dt.date | None = None
    history_month: dt.date | None = None
    focus: str | None = None


class FinanceError(Exception):
    def __init__(self, status: int, data: dict) -> None:
        self.status = status
        self.data = data


async def read(bank: BankInternalClient, path: str, *, params: dict | None = None, method: str = "GET") -> dict:
    status, data, _ = await bank.request(method, path, params=params)
    if status != 200:
        raise FinanceError(status, data)
    return data


def chart(kind: str, title: str, points: list[dict], subtitle: str) -> FinanceChart:
    return FinanceChart(kind=kind, title=title, points=points, subtitle=subtitle)


def point(label: str, series: str, amount: Decimal, date: str | None = None) -> dict:
    return {"label": label, "series": series, "value": str(amount), "date": date}


async def overview(bank: BankInternalClient, client_id: int, today: dt.date, query: AnalysisQuery,
                   plan: PlanTracker | None = None) -> FinanceOverview:
    if plan:
        plan.start("balance")
    client = await read(bank, f"/api/v1/clients/{client_id}")
    account_numbers = client["accounts"]
    if query.account:
        if query.account not in account_numbers:
            raise FinanceError(422, {"message": "Выберите расчётный счёт этой организации."})
        account_numbers = [query.account]
    balances = [await read(bank, f"/api/v1/accounts/{iban}/balance") for iban in account_numbers]
    active = {row["accountNumber"]: Decimal(row["balance"]) for row in balances if row["currency"]["alphaCode"] == BYN}
    accounts = [{"account": row["accountNumber"], "balance": row["balance"],
                 "currency": row["currency"]["alphaCode"]} for row in balances]
    total = sum(active.values(), Decimal("0.00"))
    end = today + dt.timedelta(days=query.days - 1)
    history_start = query.history_month or (today - dt.timedelta(days=query.days - 1))
    history_end = min(today, month_start(history_start, 1) - dt.timedelta(days=1)) if query.history_month else today
    report = FinanceOverview(asOf=today, end=end, historyStart=history_start, historyEnd=history_end,
                             accounts=accounts, available=str(total))
    if plan:
        plan.done("balance", f"{len(accounts)} счёт(а) · {fmt(total)}")
        plan.start("events")
    if not active:
        report.gaps.append("У клиента нет расчётных счетов в BYN. Для анализа откройте счёт или выберите другую организацию.")
        if plan:
            plan.warn("events", "Нет счетов в BYN")
            plan.warn("calc", "Нет исходных остатков")
        return report

    params = {"asOf": today.isoformat(), "start": min(history_start, today).isoformat(), "end": end.isoformat()}
    if query.account:
        params["account"] = query.account
    dataset = await read(bank, f"/api/v1/clients/{client_id}/finance-activity", params=params)
    events = [event for event in dataset["events"] if event["account"] in active]
    past = [event for event in events if event["kind"] == "actual" and history_start.isoformat() <= event["date"] <= history_end.isoformat()]
    upcoming = [event for event in events if event["kind"] != "actual"]
    if plan:
        plan.done("events", f"{len(past)} операций · {len(upcoming)} событий календаря")
        plan.start("calc")
    if len(active) != len(accounts):
        report.gaps.append("Общий остаток и графики рассчитаны в BYN. Остальные валюты отображены отдельно в списке счетов.")
    if dataset["unsigned"]:
        report.gaps.append(f"Без даты отправки остаются неподписанные платежи организации ({dataset['unsigned']}). Они не включены в прогноз.")
    if not past:
        report.gaps.append("История за выбранный период пуста. Укажите другой период или добавьте выписку.")
    if not any(event["kind"] != "actual" for event in events):
        report.gaps.append("В выбранных счетах и датах нет будущих событий календаря. Для прогноза нужны даты и суммы поступлений и списаний.")
    if dataset["reserve"] is not None and not query.account:
        report.reserve = str(Decimal(dataset["reserve"]).quantize(Decimal("0.01")))
    if query.expense is not None and query.expense_date is not None:
        upcoming.append({"date": query.expense_date.isoformat(), "title": "Дополнительный расход из чата",
                         "category": "Сценарий", "amount": str(-query.expense), "kind": "hypothetical",
                         "account": query.account or ""})
    report.events = [FinanceEvent(**event) for event in sorted(upcoming, key=lambda event: (event["date"], Decimal(event["amount"]) > 0, event["title"]))]
    forecast(report, active)
    history(report, past, history_start, history_end)
    if plan:
        if report.charts:
            plan.done("calc", "Суммы сверены, графики построены")
        else:
            plan.warn("calc", "Попросил указать недостающие данные")
    return report


def forecast(report: FinanceOverview, balances: dict[str, Decimal]) -> None:
    if not report.events:
        return
    by_day: dict[str, list] = defaultdict(list)
    for event in report.events:
        by_day[event.date].append(event)
    initial = Decimal(report.available)
    base = stress = low = initial
    low_date = report.asOf.isoformat()
    first_deficit = low_date if base < 0 else None
    inflows = outflows = Decimal("0.00")
    series = []
    account_first_deficit = {}
    for iban, balance in balances.items():
        if balance < 0:
            account_first_deficit[iban] = (report.asOf.isoformat(), balance)
    for offset in range((report.end - report.asOf).days + 1):
        day = (report.asOf + dt.timedelta(days=offset)).isoformat()
        for event in by_day[day]:
            amount = Decimal(event.amount)
            base += amount
            event.balanceAfter = str(base)
            if event.account:
                balances[event.account] += amount
            if amount < 0:
                outflows -= amount
                stress += amount
            else:
                inflows += amount
        if base < low:
            low, low_date = base, day
        if base < 0 and not first_deficit:
            first_deficit = day
        for iban, balance in balances.items():
            if balance < 0:
                account_first_deficit.setdefault(iban, (day, balance))
        series.extend([point(short_day(day), "По календарю", base, day), point(short_day(day), "Без ожидаемых поступлений", stress, day)])

    report.expectedIn = str(inflows)
    report.expectedOut = str(outflows)
    report.projected = str(base)
    report.stressProjected = str(stress)
    report.minimum = str(low)
    report.minimumDate = low_date
    report.firstDeficit = first_deficit
    report.accountRisks = [f"Счёт …{account[-4:]} · {short_day(day)} · {fmt(balance)}"
                           for account, (day, balance) in account_first_deficit.items()]
    if report.reserve is not None:
        report.freeAfterReserve = str(base - Decimal(report.reserve))
    report.charts.append(chart("forecast", "Прогноз остатков", series, "Остаток на конец дня · BYN"))


def history(report: FinanceOverview, past: list[dict], start: dt.date, today: dt.date) -> None:
    if not past:
        return
    incoming = outgoing = Decimal("0.00")
    weeks = defaultdict(lambda: [Decimal("0.00"), Decimal("0.00")])
    categories = defaultdict(Decimal)
    for event in past:
        amount = Decimal(event["amount"])
        date = dt.date.fromisoformat(event["date"])
        week = date - dt.timedelta(days=date.weekday())
        if amount > 0:
            weeks[week][0] += amount
            incoming += amount
        else:
            weeks[week][1] -= amount
            outgoing -= amount
            categories[event["category"]] -= amount
    report.historicIn, report.historicOut = str(incoming), str(outgoing)
    report.historyCount = len(past)
    movements = [point(week.strftime("%d.%m"), label, amount)
                 for week, totals in sorted(weeks.items()) for label, amount in zip(("Поступления", "Списания"), totals)]
    report.charts.append(chart("movement", "Движение денег", movements, f"{start:%d.%m}–{today:%d.%m} · по неделям · BYN"))
    if categories:
        costs = [point(name, "Расходы", amount) for name, amount in sorted(categories.items(), key=lambda item: -item[1])]
        report.charts.append(chart("expenses", "Структура расходов", costs, "Проведённые списания · BYN"))


def requested_period(text: str, today: dt.date) -> dt.date | None:
    if re.search(r"текущ|этот\s+месяц", text, re.I):
        return month_start(today)
    if re.search(r"прошл|предыдущ", text, re.I):
        return month_start(today, -1)
    if re.search(r"следующ", text, re.I):
        return month_start(today, 1)
    iso = re.search(r"\b(20\d\d)-(0[1-9]|1[0-2])(?:-01)?\b", text)
    if iso:
        return dt.date(int(iso[1]), int(iso[2]), 1)
    for month, word in enumerate(MONTHS, 1):
        pattern = r"\bма[йяе]\b" if month == 5 else rf"\b{word}\w*\b"
        if re.search(pattern, text, re.I):
            year = re.search(r"\b20\d\d\b", text)
            return dt.date(int(year[0]) if year else today.year, month, 1)
    return None


def requested_date(text: str, today: dt.date) -> dt.date | None:
    if re.search(r"\bсегодня\b", text, re.I):
        return today
    if re.search(r"\bзавтра\b", text, re.I):
        return today + dt.timedelta(days=1)
    iso = re.search(r"\b20\d\d-\d\d-\d\d\b", text)
    local = re.search(r"\b(\d{1,2})\.(\d{1,2})(?:\.(20\d\d))?\b", text)
    try:
        if iso:
            return dt.date.fromisoformat(iso[0])
        if local:
            return dt.date(int(local[3] or today.year), int(local[2]), int(local[1]))
    except ValueError:
        pass
    return None


def reply(ctx: SessionContext, trace: ExecutionTrace, text: str, plan: PlanTracker | None = None, **extra) -> AgentChatResponse:
    ctx.last_trace = trace
    return AgentChatResponse(sessionId=ctx.session_id, clientId=ctx.client_id, reply=text, trace=trace,
                             planTitle=plan.title if plan else None, plan=plan.to_plan_steps() if plan else [],
                             steps=plan.to_step_labels() if plan else [], **extra)


def clarify(ctx: SessionContext, trace: ExecutionTrace, message: str, suggestions: list[str], gap: str) -> AgentChatResponse:
    trace.intent = "finance_clarification"
    trace.gaps.append(gap)
    trace.decisionReason = "Нужно уточнение, чтобы рассчитать именно тот сценарий, который имел в виду пользователь."
    plan = PlanTracker("Уточняю запрос", [("missing", "Определяю недостающие данные")])
    plan.warn("missing", gap)
    return reply(ctx, trace, message, plan, tag="Уточнение", tagStyle="warning", suggestions=suggestions)


def explain_overview(report: FinanceOverview, trace: ExecutionTrace, mode: str, focus: str | None) -> str:
    trace.intent = {"forecast": "cashflow_forecast", "accounts": "account_analysis",
                    "expenses": "expense_analysis", "movement": "cashflow_history"}[mode]
    trace.facts.extend(f"Счёт {row.account} · {fmt(row.balance, row.currency)}." for row in report.accounts)
    trace.gaps.extend(report.gaps)
    if report.historyCount:
        trace.facts.append(f"За {report.historyStart:%d.%m}–{report.historyEnd:%d.%m}: {report.historyCount} проведённых операций, "
                           f"поступления {fmt(report.historicIn)}, списания {fmt(report.historicOut)}.")
    sections = []
    if any(row.currency == BYN for row in report.accounts):
        sections.append(f"На {report.asOf:%d.%m} доступно {fmt(report.available)}.")
    if mode in ("accounts", "movement", "expenses") and report.historyCount:
        sections.append(f"За {report.historyStart:%d.%m}–{report.historyEnd:%d.%m} поступило {fmt(report.historicIn)}, "
                        f"списано {fmt(report.historicOut)}. Чистый поток {fmt(Decimal(report.historicIn) - Decimal(report.historicOut))}.")
    if mode == "expenses":
        expenses = next((item.points for item in report.charts if item.kind == "expenses"), [])
        if expenses:
            sections.append("Крупнейшие статьи:\n" + "\n".join(f"• {item.label} · {fmt(item.value)}" for item in expenses[:3]))
    if mode == "accounts" and report.accounts:
        sections.append("\n".join(f"• Счёт …{row.account[-4:]} · {fmt(row.balance, row.currency)}" for row in report.accounts))
    if mode in ("forecast", "accounts") and report.projected is not None:
        trace.assumptions.extend(["Ожидаемые поступления и обязательства взяты из демонстрационного календаря.",
                                  "Сценарий без поступлений сохраняет все расходы и исключает ожидаемую выручку."])
        trace.facts.append(f"В календаре на {report.asOf:%d.%m}–{report.end:%d.%m} {len(report.events)} событий.")
        trace.facts.extend(f"{short_day(item.date)} · {item.title} · {fmt(item.amount)}."
                           for item in report.events if item.kind != "hypothetical")
        trace.assumptions.extend(f"Дополнительный расход из чата {short_day(item.date)} · {fmt(item.amount)}."
                                 for item in report.events if item.kind == "hypothetical")
        trace.decisionReason = f"{fmt(report.available)} + {fmt(report.expectedIn)} поступлений − " \
                               f"{fmt(report.expectedOut)} расходов = {fmt(report.projected)} к {report.end:%d.%m}."
        sections.append(f"К {report.end:%d.%m} по календарю останется {fmt(report.projected)}. "
                        f"Ждём {fmt(report.expectedIn)} поступлений и {fmt(report.expectedOut)} расходов. "
                        f"Без ожидаемых поступлений остаток составит {fmt(report.stressProjected)}.")
        if report.minimumDate and report.minimum:
            sections.append(f"Минимум по календарю · {short_day(report.minimumDate)} · {fmt(report.minimum)}.")
        if report.firstDeficit:
            sections.append(f"Возможен кассовый разрыв с {short_day(report.firstDeficit)}. "
                            "Ускорьте ближайшие поступления или проверьте, какие необязательные расходы можно перенести.")
        if report.accountRisks:
            sections.append("Проверьте счёт списания перед оплатой. В прогнозе возможен дефицит на отдельных счетах:\n"
                            + "\n".join(f"• {risk}" for risk in report.accountRisks))
        if focus:
            event = next((item for item in report.events if item.category == focus), None)
            if event:
                sections.insert(0, f"После события «{event.title}» {short_day(event.date)} по календарю "
                                   f"останется {fmt(event.balanceAfter)}.")
            else:
                sections.append(f"В календаре на этот период нет будущего списания по категории «{focus}». "
                                "За какой период его проверить?")
        nearest = report.events[:5]
        if nearest:
            sections.append("Ближайшие события и остаток после них:\n" + "\n".join(
                f"• {short_day(event.date)} · {event.title} · {fmt(event.amount)} → {fmt(event.balanceAfter)}"
                for event in nearest))
        obligations = [event for event in report.events if event.kind == "obligation"]
        if obligations:
            mandatory = sum(-Decimal(event.amount) for event in obligations)
            sections.append(f"Зарезервируйте {fmt(mandatory)} на зарплату, налоги и взносы по календарю. "
                            f"Ближайшее из этих списаний · {short_day(obligations[0].date)}.")
        if report.reserve and report.freeAfterReserve:
            free = Decimal(report.freeAfterReserve)
            if free >= 0:
                sections.append(f"После целевого резерва {fmt(report.reserve)} к концу периода останется {fmt(free)} "
                                "на гибкие расходы. До ближайших поступлений сверяйтесь с минимальным остатком.")
            else:
                sections.append(f"Чтобы сохранить целевой резерв {fmt(report.reserve)}, к концу периода нужно "
                                f"сократить расходы или привлечь ещё {fmt(-free)}.")
    else:
        trace.decisionReason = "Суммы рассчитаны в BYN по актуальным остаткам и проведённым операциям за выбранные даты."
    sections.extend(report.gaps)
    return "\n\n".join(sections)


async def payroll_turn(ctx: SessionContext, bank: BankInternalClient, trace: ExecutionTrace,
                       period: dt.date, prepare: bool, account: str | None) -> AgentChatResponse:
    trace.intent = "payroll_prepare" if prepare else "payroll_calculation"
    plan = PlanTracker("Зарплатная ведомость", [
        ("roster", "Загружаю начисления и счёт списания"),
        ("tax", "Считаю удержания и взносы"),
        ("action", "Проверяю статус ведомости" if prepare else "Суммирую начисления по сотрудникам"),
    ])
    plan.start("roster")
    path = f"/api/v1/clients/{ctx.client_id}/payroll"
    params = {"period": period.isoformat()}
    if account:
        params["account"] = account
    try:
        result = PayrollPreview(**await read(bank, path, params=params))
        plan.done("roster", f"Сотрудников: {len(result.employees)} · …{result.account[-4:]}")
        plan.done("tax", f"Налоги и взносы · {fmt(result.taxes)}")
        plan.start("action")
        if prepare and not result.paidDocumentId:
            result = PayrollPreview(**await read(bank, path, params=params, method="POST"))
    except FinanceError as error:
        failed = "roster" if len(trace.apiCalls) == 1 else "action"
        plan.warn(failed, f"Данные недоступны · HTTP {error.status}")
        gap = error.data.get("message", "Банковский API недоступен. Повторите запрос.")
        if error.status == 404:
            gap += " Можете выбрать организацию с готовой ведомостью, например ИП Васин?"
        trace.gaps.append(gap)
        trace.decisionReason = f"API ведомости вернул HTTP {error.status}: {gap}"
        return reply(ctx, trace, gap, plan, tag="Зарплата", tagStyle="warning")

    trace.facts.extend([f"Ведомость за {result.period}, {len(result.employees)} сотрудников, начислено {fmt(result.gross)}.",
                        f"На счёте …{result.account[-4:]} доступно {fmt(result.available)}."])
    trace.assumptions.append("Использованы условные ставки демонстрационного зарплатного проекта.")
    trace.decisionReason = (f"Начислено {fmt(result.gross)} − подоходный {fmt(result.incomeTax)} "
                            f"− взнос сотрудника {fmt(result.employeeContribution)} = к выплате {fmt(result.net)}. "
                            f"Взносы работодателя {fmt(result.employerContribution)} добавлены к затратам работодателя.")
    summary = (f"Зарплата за {period:%m.%Y} · {len(result.employees)} сотрудников.\n\n"
               f"Начислено {fmt(result.gross)}. На руки {fmt(result.net)}. "
               f"Налоги и взносы {fmt(result.taxes)}, из них подоходный {fmt(result.incomeTax)}, "
               f"взносы сотрудников {fmt(result.employeeContribution)} и работодателя {fmt(result.employerContribution)}. "
               f"Всего работодателю нужно {fmt(result.employerCost)}.\n\n"
               "Расчёт сделан по условным демо-ставкам. Налоги и взносы показаны отдельной суммой.")
    if result.paidDocumentId:
        ctx.pending_payroll_id = None
        plan.done("action", f"Ведомость #{result.paidDocumentId} уже принята")
        summary += f"\n\nВедомость #{result.paidDocumentId} уже принята банком."
    elif result.documentId:
        ctx.pending_payroll_id = result.documentId
        plan.done("action", f"Черновик #{result.documentId} ожидает SMS")
        summary += "\n\nПроверьте суммы, получателей и счёт списания. Зарплата уйдёт в банк после SMS-кода."
    else:
        plan.done("action", "Расчёт готов")
    return reply(ctx, trace, summary, plan, tag="Зарплата", tagStyle="info", payroll=result)


def report_mode(text: str) -> str | None:
    if CATEGORIES.search(text):
        return "expenses"
    if ACCOUNT_ANALYSIS.search(text) or re.search(r"динамик\w*\s+кошел|анализ\w*\s+кошел", text, re.I):
        return "accounts"
    if FORECAST.search(text) or re.search(r"график\w*\s+(?:баланс|остат)", text, re.I):
        return "forecast"
    if HISTORY.search(text) or (GRAPH.search(text) and re.search(r"поступлен|доход|списан", text, re.I)):
        return "movement"
    if GRAPH.search(text) and re.search(r"расход|трат", text, re.I):
        return "expenses"
    return None


def report_days(text: str, today: dt.date, default: int = 30) -> int:
    if re.search(r"до\s+конца\s+месяца", text, re.I):
        return (month_start(today, 1) - today).days
    if re.search(r"(?:следующ|будущ)\w*\s+месяц", text, re.I):
        return (month_start(today, 2) - today).days
    specified = DAYS.search(text)
    if specified:
        return int(specified[1])
    if re.search(r"недел", text, re.I):
        return 7
    if re.search(r"квартал|три\s+месяц|3\s+месяц", text, re.I):
        return 90
    return default


async def analysis_turn(ctx: SessionContext, bank: BankInternalClient, trace: ExecutionTrace, today: dt.date,
                        query: AnalysisQuery) -> AgentChatResponse:
    plan = PlanTracker("Анализ движения денег", [
        ("balance", "Получаю остатки по счетам"),
        ("events", "Загружаю историю и платёжный календарь"),
        ("calc", "Сверяю суммы и строю графики"),
    ])
    try:
        report = await overview(bank, ctx.client_id, today, query, plan)
    except FinanceError as error:
        failed = "balance" if "finance-activity" not in trace.apiCalls[-1].path else "events"
        plan.fail(failed, f"Банковский API · HTTP {error.status}")
        detail = error.data.get("message", "Не удалось получить данные банка.")
        trace.intent = "finance_api_error"
        trace.gaps.append(detail)
        trace.decisionReason = f"Запрос к банковскому API завершился ошибкой HTTP {error.status}."
        return reply(ctx, trace, f"Не удалось построить анализ (HTTP {error.status}). {detail} Проверьте подключение и повторите запрос.",
                     plan, tag="Данные недоступны", tagStyle="warning")
    response = explain_overview(report, trace, query.mode, query.focus)
    chart_type = "forecast" if query.mode == "accounts" else query.mode
    visuals = [item for item in report.charts if item.kind == chart_type]
    if not visuals and query.mode == "accounts":
        visuals = [item for item in report.charts if item.kind == "movement"]
    return reply(ctx, trace, response, plan, charts=visuals, tag="Анализ", tagStyle="info" if visuals else "warning",
                 suggestions=["Почему ты так решил?"] if visuals else (
                     ["График движения денег за 90 дней"] if report.accounts and query.days < 90 else []))


async def route_finance(ctx: SessionContext, bank: BankInternalClient, trace: ExecutionTrace,
                        text: str, preferred_account: str | None, today: dt.date) -> AgentChatResponse | None:
    if re.match(r"^(?:почему|объясни\s+(?:это|расч[её]т)|откуда\s+данные|на основании чего)", text, re.I):
        return None
    if re.match(r"^(?:нет[. !]*$|отмен|стоп|не\s+(?:надо|оплачивай|плати|выплачивай))", text, re.I) and ctx.finance_slot:
        ctx.finance_slot = None
        ctx.finance_query = None
        trace.intent = "cancel_finance_clarification"
        trace.decisionReason = "Пользователь остановил уточнение."
        return reply(ctx, trace, "Остановил подготовку. Напишите новый запрос, когда будете готовы.")
    query_mode = report_mode(text)
    period = requested_period(text, today)
    is_payroll = PAYROLL.search(text)
    financial_question = bool(query_mode or GRAPH.search(text))
    if previous := ctx.finance_query:
        if re.fullmatch(r"\s*(?:а\s+)?когда\s+(?:именно|это)(?:[?! .]*)", text, re.I):
            return await analysis_turn(ctx, bank, trace, today, previous)
    batch_words = re.search(r"всем|сотрудник\w*|работник\w*|рабочим|ведомост|зарплатн\w*\s+проект", text, re.I)
    explicitly_forecast = re.search(r"прогноз|хватит|стратеги|разрыв|останется|график|плат[её]жн\w*\s+календар", text, re.I)
    full_iban = re.search(r"\bBY[0-9A-Z]{26}\b", text, re.I)
    ordinary_payment = PAY_PAYROLL.search(text) and COST.search(text) and not batch_words and not READ_ONLY.search(text)
    if is_payroll and ordinary_payment:
        return None
    paying = bool(PAY_PAYROLL.search(text) and not READ_ONLY.search(text)
                  and not re.search(r"^(?:не\s|как\s|можно\s+ли)", text, re.I))
    period_only = re.fullmatch(r"[ .]*(?:за\s+)?(?:текущ\w*|этот|прошл\w*|предыдущ\w*|следующ\w*)\s+месяц[.?! ]*", text, re.I)
    payroll_followup = period and ctx.finance_slot in ("payroll", "payroll_prepare") and not is_payroll and (
        period_only or not financial_question
    )
    if is_payroll and paying and not batch_words and not re.search(r"(?:оплат|выплат|перечисл)\w*\s+зарплат\w*(?:\s+за\s+.*)?[.?! ]*$", text, re.I):
        return clarify(ctx, trace, "Вы хотите выплатить зарплату всем сотрудникам или сделать перевод конкретному человеку? Для перевода укажите получателя и сумму.",
                       ["Выплати зарплату всем сотрудникам"], "Получатели зарплаты")
    if payroll_followup or (is_payroll and not explicitly_forecast and (paying or not financial_question or
                                                                        READ_ONLY.search(text) or "ведомост" in text.lower())):
        prepare = ctx.finance_slot == "payroll_prepare" if payroll_followup else paying
        if not period:
            ctx.finance_slot = "payroll_prepare" if prepare else "payroll"
            ctx.finance_query = None
            return clarify(ctx, trace, "За какой месяц открыть зарплатную ведомость? Укажите месяц и год или выберите период.",
                           ["За текущий месяц", "За прошлый месяц"], "Расчётный месяц")
        ctx.finance_slot = None
        return await payroll_turn(ctx, bank, trace, period, prepare, full_iban[0].upper() if full_iban else preferred_account)

    previous = ctx.finance_query
    active_followup = ctx.finance_slot in ("chart", "expense_amount", "expense_date", "analysis_days")
    if ctx.finance_slot == "chart":
        if re.search(r"^\s*(?:расход\w*|трат\w*|категори\w*)", text, re.I):
            query_mode = query_mode or "expenses"
        if re.search(r"^\s*(?:движени\w*|поступлен\w*|доход\w*)", text, re.I):
            query_mode = query_mode or "movement"

    if not (financial_question or query_mode or active_followup):
        # A date or a scenario modifier can refer back to the most recent report.
        if not (previous and re.match(r"^(?:а\s+)?(?:за\s+|на\s+|через\s+)", text, re.I)
                and (DAYS.search(text) or re.search(r"месяц|недел|квартал", text, re.I))):
            return None
        query_mode = previous.mode

    if active_followup and re.search(r"^\s*(?:переведи|перешли|оплати|найди|повтори|заполни)\b", text, re.I) and not financial_question:
        ctx.finance_slot = None
        ctx.finance_query = None
        return None

    mode = query_mode or (previous.mode if previous else None)
    if mode is None:
        ctx.finance_slot = "chart"
        return clarify(ctx, trace, "Какой график построить: прогноз остатка, движение денег или расходы по категориям?",
                       ["Прогноз остатка", "Движение денег", "Расходы по категориям"], "Показатель для графика")

    account = full_iban[0].upper() if full_iban else preferred_account
    continuing = active_followup and previous is not None
    days = report_days(text, today, previous.days if continuing else 30)
    if not 1 <= days <= 90:
        ctx.finance_slot = "analysis_days"
        ctx.finance_query = AnalysisQuery(mode, account=account)
        return clarify(ctx, trace, "На сколько дней построить анализ? Доступен период от 1 до 90 дней.",
                       ["На 7 дней", "На 30 дней", "На 90 дней"], "Период от 1 до 90 дней")
    if continuing:
        account = account or previous.account
    wants_expense = bool(EXTRA_COST.search(text)) or (query_mode is None and ctx.finance_slot in ("expense_amount", "expense_date"))
    expense = expense_date = None
    if wants_expense:
        cost_match = COST.search(text)
        if not cost_match and ctx.finance_slot == "expense_amount":
            cost_match = re.fullmatch(r"\s*(\d[\d \u00a0]*(?:[.,]\d{1,2})?)\s*", text)
        expense = Decimal(re.sub(r"\s", "", cost_match[1]).replace(",", ".")) if cost_match else (previous.expense if continuing else None)
        if not expense or expense <= 0 or expense > 1_000_000_000 or re.search(r"-\s*\d+(?:[.,]\d{1,2})?\s*(?:byn|руб)", text, re.I):
            ctx.finance_slot = "expense_amount"
            ctx.finance_query = AnalysisQuery("forecast", days, account)
            return clarify(ctx, trace, "Какова сумма дополнительного расхода в BYN? Например, 1500 BYN.",
                           [], "Сумма дополнительного расхода")
        expense_date = requested_date(text, today)
        if not expense_date or not today <= expense_date < today + dt.timedelta(days=90):
            ctx.finance_slot = "expense_date"
            ctx.finance_query = AnalysisQuery("forecast", days, account, expense)
            return clarify(ctx, trace, "На какую дату запланирован расход? Выберите дату в ближайшие 90 дней.",
                           ["Сегодня", "Завтра"], "Дата дополнительного расхода")
        days = max(days, (expense_date - today).days + 1)

    history_month = period if mode in ("expenses", "movement") and not DAYS.search(text) else None
    if history_month and (history_month > today or history_month < month_start(today, -3)):
        ctx.finance_slot = "analysis_days"
        ctx.finance_query = AnalysisQuery(mode, account=account)
        return clarify(ctx, trace, "Для истории выберите текущий месяц или один из трёх предыдущих.",
                       ["За текущий месяц", "За прошлый месяц", "За 30 дней"], "Доступный период истории")
    focus = None
    if mode == "forecast":
        if re.search(r"после\s+(?:выплат\w*\s+)?зарплат", text, re.I):
            focus = "Зарплата"
        elif re.search(r"после\s+(?:оплат\w*\s+)?аренд", text, re.I):
            focus = "Аренда"
        elif re.search(r"после\s+(?:уплат\w*\s+)?(?:налог|взнос)", text, re.I):
            focus = "Налоги и взносы"
    ctx.finance_slot = None
    ctx.finance_query = AnalysisQuery(mode, days, account, expense, expense_date, history_month, focus)
    return await analysis_turn(ctx, bank, trace, today, ctx.finance_query)
