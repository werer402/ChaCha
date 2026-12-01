"""User-facing events emitted by executed steps, independent of model output."""
from collections.abc import Callable
from contextvars import ContextVar

receiver: ContextVar[Callable[[str], None] | None] = ContextVar("agent_progress", default=None)


def progress(label: str) -> None:
    callback = receiver.get()
    if callback is not None:
        callback(label)
