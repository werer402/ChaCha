"""Pydantic v2 models for Mock Bank API, Agent API, Audit Log, and Demo Controls."""
from __future__ import annotations

import datetime as dt

from typing import Any, Literal
from pydantic import BaseModel, Field


# --- Bank API Models (/api/v1/...) ---

class CurrencyInfo(BaseModel):
    code: str = "933"
    alphaCode: str = "BYN"


class BalanceResponse(BaseModel):
    accountNumber: str
    clientId: int
    currency: CurrencyInfo
    balance: str


class CounterpartyItem(BaseModel):
    counterparty_id: str
    name: str
    unp: str
    account: str
    bank: str
    bic: str


class DocumentAttribute(BaseModel):
    enumName: str
    value: str | None = None


class DocumentStatus(BaseModel):
    id: int
    name: str
    businessDescription: str | None = None
    iconName: str | None = None
    statusColor: str | None = None


class BankDocument(BaseModel):
    id: int
    docType: str = "PAYDOCBY"
    attributes: list[DocumentAttribute]
    status: DocumentStatus
    customerCreatorId: int = 30700047
    postClientCreatorId: int | None = 1100000025
    serviceType: str = "MOBILE_CLIENT"
    isFavorite: bool = False


class CreateDocumentRequest(BaseModel):
    docType: Literal["PAYDOCBY"] = "PAYDOCBY"
    serviceType: Literal["MOBILE_CLIENT", "INTERNET_CLIENT"] = "MOBILE_CLIENT"
    customerCreatorId: int = 30700047


class CreateDocumentResponse(BaseModel):
    id: int


class PatchDocumentRequest(BaseModel):
    isFavorite: bool | None = None
    attributes: list[DocumentAttribute] = Field(default_factory=list)


class SignDocumentRequest(BaseModel):
    signerId: int = 30700047
    postClientSignerId: int | None = 1100000025
    signType: Literal["OTP_SMS", "GOS_ECP", "MOBILE_ECP"] = "OTP_SMS"
    signature: str
    certificateSerial: str | None = None


class RequestSmsResponse(BaseModel):
    documentId: int
    maskedPhone: str
    demoSmsCode: str | None = None
    expiresInSec: int = 300
    message: str


# --- Agent & Explainability Models (/api/agent/...) ---

class ApiCallTrace(BaseModel):
    step: int
    method: str
    path: str
    requestId: str
    statusCode: int
    durationMs: float
    summary: str


class ExecutionTrace(BaseModel):
    intent: str
    engine: str
    apiCalls: list[ApiCallTrace] = Field(default_factory=list)
    facts: list[str] = Field(default_factory=list)
    assumptions: list[str] = Field(default_factory=list)
    gaps: list[str] = Field(default_factory=list)
    decisionReason: str = ""


class AgentDraftCard(BaseModel):
    documentId: int
    clientId: int
    customerAccount: str
    counterpartyName: str
    counterpartyUnp: str
    counterpartyAccount: str
    counterpartyBank: str
    counterpartyBic: str
    amount: str
    currency: str = "BYN"
    purpose: str
    status: Literal["waiting", "sms_sent", "confirmed", "cancelled"] = "waiting"


class TemplateField(BaseModel):
    label: str
    value: str | None = None


class TemplateDraft(BaseModel):
    id: str
    templateId: str
    title: str
    fields: list[TemplateField]
    status: Literal["draft"] = "draft"


class PlanStep(BaseModel):
    id: str
    title: str
    detail: str | None = None
    status: Literal["pending", "running", "done", "warning", "error"] = "done"


class FinancePoint(BaseModel):
    label: str
    series: str
    value: str
    date: str | None = None


class FinanceChart(BaseModel):
    kind: Literal["forecast", "movement", "expenses"]
    title: str
    subtitle: str
    points: list[FinancePoint]


class FinanceAccount(BaseModel):
    account: str
    balance: str
    currency: str


class FinanceEvent(BaseModel):
    date: str
    title: str
    category: str
    account: str
    amount: str
    kind: str
    balanceAfter: str | None = None


class FinanceOverview(BaseModel):
    asOf: dt.date
    end: dt.date
    historyStart: dt.date
    historyEnd: dt.date
    accounts: list[FinanceAccount]
    available: str
    projected: str | None = None
    stressProjected: str | None = None
    expectedIn: str | None = None
    expectedOut: str | None = None
    minimum: str | None = None
    minimumDate: str | None = None
    firstDeficit: str | None = None
    reserve: str | None = None
    freeAfterReserve: str | None = None
    historicIn: str = "0.00"
    historicOut: str = "0.00"
    historyCount: int = 0
    events: list[FinanceEvent] = Field(default_factory=list)
    charts: list[FinanceChart] = Field(default_factory=list)
    gaps: list[str] = Field(default_factory=list)
    accountRisks: list[str] = Field(default_factory=list)


class PayrollTotals(BaseModel):
    gross: str
    incomeTax: str
    employeeContribution: str
    employerContribution: str
    net: str
    taxes: str
    employerCost: str


class PayrollEmployee(PayrollTotals):
    id: int
    name: str
    role: str
    account: str
    bank: str
    bic: str
    status: str | None = None


class PayrollPreview(PayrollTotals):
    period: str
    account: str
    currency: str
    paymentDate: str
    taxDate: str
    purpose: str
    employees: list[PayrollEmployee]
    rates: dict[str, str]
    available: str
    documentId: int | None = None
    paidDocumentId: int | None = None


class AgentChatRequest(BaseModel):
    sessionId: str
    clientId: int
    message: str = Field(min_length=1, max_length=4000)
    preferredAccount: str | None = None


class AgentChatResponse(BaseModel):
    sessionId: str
    clientId: int
    reply: str
    planTitle: str | None = None
    plan: list[PlanStep] = Field(default_factory=list)
    steps: list[str] = Field(default_factory=list)
    footnote: str | None = None
    draft: AgentDraftCard | None = None
    repeatPrompt: str | None = None
    charts: list[FinanceChart] = Field(default_factory=list)
    suggestions: list[str] = Field(default_factory=list)
    payroll: PayrollPreview | None = None
    templateDrafts: list[TemplateDraft] = Field(default_factory=list)
    trace: ExecutionTrace
    tag: str = "Диалог"
    tagStyle: Literal["success", "info", "warning", "neutral"] = "neutral"


class AgentSmsRequest(BaseModel):
    sessionId: str
    clientId: int
    documentId: int


class AgentConfirmSmsRequest(BaseModel):
    sessionId: str
    clientId: int
    documentId: int
    smsCode: str


class AgentConfirmSmsResponse(BaseModel):
    sessionId: str
    documentId: int
    status: DocumentStatus
    updatedBalance: str
    accountNumber: str
    reply: str
    planTitle: str | None = None
    plan: list[PlanStep] = Field(default_factory=list)
    steps: list[str]
    trace: ExecutionTrace | None = None


class AgentCancelRequest(BaseModel):
    sessionId: str
    clientId: int
    documentId: int
    reason: str | None = None


# --- Demo Fault Injection & Audit Models ---

class FaultConfig(BaseModel):
    global500: bool = False
    clients500: bool = False
    balance500: bool = False
    counterparties500: bool = False
    documents500: bool = False
    sign500: bool = False


class LlmConfigUpdateRequest(BaseModel):
    apiKey: str | None = None
    baseUrl: str | None = None
    model: str | None = None
    temperature: float | None = None
    persistToEnv: bool = True


class AuditEntry(BaseModel):
    id: int
    timestamp: str
    sessionId: str | None = None
    clientId: int | None = None
    requestId: str | None = None
    idempotencyKey: str | None = None
    eventType: str
    method: str | None = None
    endpoint: str | None = None
    statusCode: int | None = None
    durationMs: float | None = None
    summary: str
    details: dict[str, Any] = Field(default_factory=dict)
