"""User-facing task plan and live step progress events streamed to clients."""
from __future__ import annotations

from collections.abc import Callable
from contextvars import ContextVar
from typing import Any, Literal

from .schemas import PlanStep

EventCallback = Callable[[dict[str, Any]], None]
event_receiver: ContextVar[EventCallback | None] = ContextVar("agent_event_receiver", default=None)
# Backward-compatible string callback receiver
receiver: ContextVar[Callable[[str], None] | None] = ContextVar("agent_progress", default=None)


def emit_event(payload: dict[str, Any]) -> None:
    cb = event_receiver.get()
    if cb is not None:
        cb(payload)
        return
    legacy = receiver.get()
    if legacy is not None and payload.get("type") == "step" and payload.get("label"):
        legacy(str(payload["label"]))


def progress(label: str, *, step_id: str | None = None, detail: str | None = None, status: str = "running") -> None:
    payload: dict[str, Any] = {"type": "step", "label": label, "status": status}
    if step_id:
        payload["stepId"] = step_id
    if detail:
        payload["detail"] = detail
    emit_event(payload)


class PlanTracker:
    """Builds a human-friendly AI execution plan upfront and streams live status updates."""

    def __init__(self, title: str, step_defs: list[tuple[str, str]]) -> None:
        self.title = title
        self._steps: list[PlanStep] = [
            PlanStep(id=sid, title=stitle, status="pending")
            for sid, stitle in step_defs
        ]
        self._index: dict[str, int] = {s.id: idx for idx, s in enumerate(self._steps)}
        emit_event(
            {
                "type": "plan",
                "title": self.title,
                "steps": [s.model_dump() for s in self._steps],
            }
        )

    def _update(
        self,
        step_id: str,
        status: Literal["pending", "running", "done", "warning", "error"],
        detail: str | None = None,
        title: str | None = None,
    ) -> None:
        idx = self._index.get(step_id)
        if idx is None:
            step = PlanStep(id=step_id, title=title or step_id, detail=detail, status=status)
            self._index[step_id] = len(self._steps)
            self._steps.append(step)
        else:
            step = self._steps[idx]
            if title is not None:
                step.title = title
            if detail is not None:
                step.detail = detail
            step.status = status
        emit_event(
            {
                "type": "step",
                "stepId": step.id,
                "label": step.title,
                "detail": step.detail,
                "status": step.status,
            }
        )

    def start(self, step_id: str, detail: str | None = None, *, title: str | None = None) -> None:
        self._update(step_id, "running", detail=detail, title=title)

    def done(self, step_id: str, detail: str | None = None, *, title: str | None = None) -> None:
        self._update(step_id, "done", detail=detail, title=title)

    def warn(self, step_id: str, detail: str | None = None, *, title: str | None = None) -> None:
        self._update(step_id, "warning", detail=detail, title=title)

    def fail(self, step_id: str, detail: str | None = None, *, title: str | None = None) -> None:
        self._update(step_id, "error", detail=detail, title=title)

    def to_plan_steps(self) -> list[PlanStep]:
        return [s.model_copy(deep=True) for s in self._steps if s.status != "pending"]

    def to_step_labels(self) -> list[str]:
        labels: list[str] = []
        for s in self._steps:
            if s.status == "pending":
                continue
            labels.append(f"{s.title}: {s.detail}" if s.detail else s.title)
        return labels
