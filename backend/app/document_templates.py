"""Supported draft templates and their bank-profile defaults."""
from .schemas import TemplateField

TEMPLATES = {
    "details": "Обновление реквизитов",
    "notifications": "Подключение уведомлений",
}


def template_fields(template_id: str, profile: dict, account: str | None) -> list[TemplateField]:
    fields = [
        TemplateField(label="Организация", value=profile.get("name")),
        TemplateField(label="УНП", value=profile.get("unp")),
        TemplateField(label="Счёт", value=account),
    ]
    if template_id == "details":
        address = profile.get("lawAddress", {}).get("address", "").strip()
        fields.append(TemplateField(label="Юридический адрес", value=address or None))
    else:
        contact = profile.get("contacts", {})
        fields.append(TemplateField(label="Контактное лицо", value=contact.get("chiefName")))
        fields.append(TemplateField(label="Телефон", value=contact.get("chiefPhone")))
    return fields
