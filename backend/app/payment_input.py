"""Extract and verify payment details from user input, independently of the model."""
import re
from decimal import Decimal

PAYMENT_QUERY = re.compile(
    r"^(?:пожалуйста[,\s]+)?(?:не\s+)?(?:переведи(?:те)?|перевести|перешли(?:те)?|переслать|заплати(?:те)?|заплатить|оплати(?:те)?|оплатить|отправь(?:те)?|отправить|(?:создай|подготовь|сделай|проведи)\s+(?:плат[её]ж|перевод))(?=\s|[,:.!?]|$)", re.I
)
REPEAT_PAYMENT_QUERY = re.compile(
    r"^(?:пожалуйста[,\s]+)?(?:повтори(?:те)?|продублируй(?:те)?|(?:хочу\s+)?повторить"
    r"|(?:сделай\s+)?такой\s+же\s+плат[её]ж)\b", re.I
)
PURPOSE = re.compile(r"(?:\s+|^)(?:за\s+|назначение\s*:?\s*)(.+)$", re.I)
NUMBER = r"[+\-−]?\s*\d+(?:[ \u00a0\u202f]\d{3})*(?:[.,]\d+)?"
CURRENCY_AMOUNT = re.compile(rf"(?<![\w.,+-])({NUMBER})\s*(?:byn|руб(?:лей|ля)?\.?|белорусских\s+рублей)(?!\w)", re.I)
BARE_AMOUNT = re.compile(rf"(?<![\w.,+-])({NUMBER})(?![\w.,])")
IDENTIFIER = re.compile(r"\b(?:BY[A-Z0-9]{26}|\d{9})\b", re.I)
FILLERS = re.compile(r"\b(?:пожалуйста|плат[её]ж|перевод|деньги|денег|получатель|получателю|контрагенту|поставщику|в размере|на сумму|сумма|для|на|по|унп|ибан|byn|белорусских|рублей|рубля|руб|ооо|оао|зао|ип|чуп)\b", re.I)
FOREIGN_CURRENCY = re.compile(r"[₽€$]|\b(?:rub|rur|usd|eur|доллар(?:а|ы|ов)?|евро|российск\w*\s+руб\w*)\b", re.I)
CURRENCY_ERROR = "Переводы поддерживаются в BYN. Укажите сумму в белорусских рублях."
IBAN = r"BY[0-9A-Z]{26}"
SOURCE_IBAN = re.compile(
    rf"\b(?:списать\s+)?(?:с(?:о)?\s+(?:(?:расч[её]тного\s+)?сч[её]та\s+)?|из\s+сч[её]та\s+)[\s:]*({IBAN})\b", re.I
)
READ_ACCOUNT = re.compile(rf"\b(?:по\s+сч[её]ту|баланс\s+(?:сч[её]та\s+)?)[\s:]+({IBAN})\b", re.I)
NUMBERED_ACCOUNT = re.compile(
    r"\b(?:с(?:о)?|из|на|по)\s+(?:друг\w*|перв\w*|втор\w*|трет\w*|четв[её]рт\w*|"
    r"(?:[0-9]+[-–](?:го|ом|му)))\s+(?:расч[её]тн\w*\s+)?сч[её]т\w*"
    r"|\b(?:с(?:о)?|из|по)\s+сч[её]т[ауе]?\s*№?\s*[0-9]+\b", re.I
)


def unsupported_currency(text: str) -> bool:
    purpose = PURPOSE.search(text)
    return bool(FOREIGN_CURRENCY.search(text[:purpose.start()] if purpose else text))


def requests_other_account(text: str, account: str) -> bool:
    sources = SOURCE_IBAN.findall(text) + READ_ACCOUNT.findall(text)
    return bool(NUMBERED_ACCOUNT.search(text) or any(source.upper() != account for source in sources))


def split_payment(text: str) -> tuple[str, Decimal | None, str | None, str | None]:
    """Return recipient phrase, amount, purpose and a specific amount error."""
    body = PAYMENT_QUERY.sub("", SOURCE_IBAN.sub("", text).strip(), count=1).strip(" ,:!?")
    purpose = PURPOSE.search(body)
    main = body[:purpose.start()].strip() if purpose else body
    amount_source = IDENTIFIER.sub(lambda match: " " * len(match[0]), main)
    foreign_currency = FOREIGN_CURRENCY.search(amount_source)
    if foreign_currency:
        # Retain the recipient for a follow-up that supplies the amount in BYN.
        amount_source = FOREIGN_CURRENCY.sub(lambda match: " " * len(match[0]), amount_source)
        main = FOREIGN_CURRENCY.sub(lambda match: " " * len(match[0]), main)
    matches = list(CURRENCY_AMOUNT.finditer(amount_source))
    if matches:
        other = amount_source
        for match in reversed(matches):
            other = other[:match.start()] + " " + other[match.end():]
        if BARE_AMOUNT.search(other) and not foreign_currency:
            return "", None, purpose[1].strip() if purpose else None, "В запросе несколько чисел. Укажите одну сумму в BYN."
    else:
        matches = list(BARE_AMOUNT.finditer(amount_source.rstrip(".")))
    for match in reversed(matches):
        main = main[:match.start()] + " " + main[match.end():]
    recipient = " ".join(FILLERS.sub(" ", main).strip(" .,:;!?").split())
    purpose_text = purpose[1].strip() if purpose else None
    if foreign_currency:
        return recipient, None, purpose_text, CURRENCY_ERROR
    if len(matches) > 1:
        return recipient, None, purpose_text, "В запросе несколько сумм. Укажите одну сумму в BYN."
    if not matches:
        return recipient, None, purpose_text, None
    normalized = re.sub(r"\s+", "", matches[0][1]).replace(",", ".").replace("−", "-")
    value = Decimal(normalized)
    if value <= 0 or value > Decimal("999999999.99") or value.as_tuple().exponent < -2:
        return recipient, None, purpose_text, "Укажите положительную сумму в BYN с точностью до двух знаков после запятой."
    return recipient, value, purpose_text, None


def name_tokens(value: str) -> list[str]:
    return re.findall(r"[а-яa-z0-9]+", FILLERS.sub(" ", value.lower().replace("ё", "е")))


def same_name_word(query: str, canonical: str) -> bool:
    if query == canonical:
        return True
    # Inflect the canonical spelling. A match never comes from one shared word.
    if canonical.endswith("й") and len(canonical) > 3:
        return query in {canonical[:-1] + ending for ending in ("ю", "я", "ем", "е")}
    if canonical.endswith(("а", "я")) and len(canonical) > 3:
        return query in {canonical[:-1] + ending for ending in ("е", "у", "ю", "ы", "и", "ой", "ей")}
    if canonical.endswith("ь") and len(canonical) > 3:
        return query in {canonical[:-1] + ending for ending in ("ю", "я", "ем", "е")}
    return len(canonical) >= 3 and query in {canonical + ending for ending in ("у", "ю", "а", "я", "ом", "ем", "е")}


def resolve_payee(recipient: str, directory: list[dict]) -> list[dict]:
    normalized_id = re.sub(r"\s+", "", recipient.upper())
    if IDENTIFIER.fullmatch(normalized_id):
        return [party for party in directory if normalized_id in (party.get("unp"), party.get("account"))]
    query = name_tokens(recipient)
    if not query:
        return []
    matches = []
    for party in directory:
        name = name_tokens(party["name"])
        if len(query) == len(name) and all(same_name_word(word, canonical) for word, canonical in zip(query, name)):
            matches.append(party)
    return matches
