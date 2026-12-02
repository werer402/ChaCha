"""FastAPI application wiring Mock Bank API, Agent Orchestrator, Whisper STT, and Audit Log."""
from __future__ import annotations

from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware

from .agent_orchestrator import AgentOrchestrator
from .agent_router import create_agent_and_demo_router
from .audit import AuditLogger
from .bank_router import create_bank_router, register_bank_exception_handler
from .bank_store import BankStore
from .speech import SpeechTranscriber
from .sms import SmsGateway


def create_app(store: BankStore | None = None, audit: AuditLogger | None = None) -> FastAPI:
    app = FastAPI(
        title="ChaCha — AI Business Banking Agent & Mock СДБО API",
        version="1.0.0",
        description="Space Hackathon with VADAROD — локальный защищённый контур (FastAPI + Ollama Qwen + Whisper + СДБО Mock API)",
    )
    app.add_middleware(
        CORSMiddleware,
        allow_origins=["*"],
        allow_credentials=False,
        allow_methods=["*"],
        allow_headers=["*"],
    )

    bank_store = store or BankStore()
    audit_logger = audit or AuditLogger()
    orchestrator = AgentOrchestrator(app, audit_logger)
    speech = SpeechTranscriber()

    register_bank_exception_handler(app, audit_logger)
    app.include_router(create_bank_router(bank_store, audit_logger, SmsGateway.from_env()))
    app.include_router(
        create_agent_and_demo_router(app, bank_store, audit_logger, orchestrator, speech)
    )

    @app.get("/api/health")
    async def health() -> dict:
        model_config = orchestrator.llm_config
        model_ready = False
        if model_config.is_local:
            try:
                import httpx
                async with httpx.AsyncClient(timeout=2, trust_env=False) as client:
                    result = await client.get(f"{model_config.base_url}/models")
                    model_ready = result.status_code == 200 and any(
                        item.get("id") == model_config.model for item in result.json().get("data", [])
                    )
            except (httpx.HTTPError, ValueError, TypeError):
                pass
        ollama = {"connected": model_ready, "ready": model_ready,
                  "configuredModel": model_config.model,
                  "activeModel": model_config.model if model_ready else None,
                  "availableModels": [model_config.model] if model_ready else [],
                  "url": model_config.base_url}
        whisper = await speech.status()
        return {
            "status": "ok",
            "financeApiVersion": 1,
            "clientsLoaded": len(bank_store.clients),
            "accountsLoaded": len(bank_store.accounts),
            "faults": bank_store.faults.model_dump(),
            "llm": orchestrator.llm_config.public_summary(),
            "ollama": ollama,
            "whisper": whisper,
        }

    app.state.bank_store = bank_store
    app.state.audit_logger = audit_logger
    app.state.orchestrator = orchestrator
    app.state.speech = speech
    return app


app = create_app()
