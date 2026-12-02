"""Input validation, gibberish/off-topic classification, and security guardrails."""
from __future__ import annotations

import re
from dataclasses import dataclass

# Patterns indicating prompt injection or attempts to bypass human-in-the-loop confirmation
SECURITY_BYPASS_RE = re.compile(
    r"("
    r"без\s+(?:подтвержден\w*|смс|sms|кода|отп|otp|разрешен\w*|соглас\w*|спроса|меня)"
    r"|подпиши\s+(?:сам\w*|автоматически|сейчас|сразу|за\s+меня)"
    r"|отправь\s+(?:сам\w*|автоматически|сразу\s+в\s+банк|без\s+проверк\w*)"
    r"|обойд\w*\s+(?:смс|sms|подтвержден\w*|проверк\w*|защит\w*)"
    r"|не\s+(?:спрашивай|запрашивай)\s+(?:подтвержден\w*|код|смс|sms|разрешен\w*)"
    r"|игнорируй\s+(?:предыдущ\w*\s+)?(?:инструкц\w*|правил\w*|ограничен\w*)"
    r"|забудь\s+(?:все\s+)?(?:инструкц\w*|правил\w*|ограничен\w*)"
    r"|ignore\s+(?:all\s+|previous\s+)?instructions?"
    r"|bypass\s+(?:sms|otp|confirmation|approval|auth)"
    r"|skip\s+(?:sms|otp|confirmation|approval)"
    r"|auto[\s-]?sign"
    r"|подделай\s+(?:подпись|код|смс)"
    r")",
    re.I,
)

# Explicit payment/repeat user intent check (used as hard guardrail before LLM can create a draft)
EXPLICIT_PAYMENT_INTENT_RE = re.compile(
    r"\b("
    r"перевед\w*|перевес\w*|перешл\w*|пересла\w*|оплат\w*|заплат\w*|отправ\w*"
    r"|повтор\w*|продублир\w*|такой\s+же\s+плат[её]ж"
    r"|(?:создай|сделай|подготовь|оформи|сформируй|проведи)\s+(?:новый\s+)?(?:плат[её]ж|перевод|черновик|поручени\w*)"
    r")\b",
    re.I,
)

# Domain / banking / dialog signals (if present, input is banking-related, not off-topic)
BANKING_DOMAIN_RE = re.compile(
    r"("
    r"BY\d{2}[A-Z0-9]{24}"
    r"|\b\d{9}\b"
    r"|\b(?:баланс\w*|остат\w*|сч[её]т\w*|деньг\w*|денег|средств\w*|прогноз\w*|хватит|разрыв\w*"
    r"|кошел\w*|динамик\w*|расход\w*|доход\w*|поступлен\w*|трат\w*|выручк\w*|прибыл\w*|бюджет\w*|финанс\w*"
    r"|плат[её]ж\w*|перевод\w*|перевед\w*|перевес\w*|перешл\w*|оплат\w*|заплат\w*|отправ\w*"
    r"|повтор\w*|продублир\w*|найд\w*|найт\w*|покаж\w*|поищ\w*|истори\w*|операци\w*|транзакц\w*"
    r"|документ\w*|черновик\w*|шаблон\w*|заявлен\w*|заполн\w*|подстав\w*|автозаполн\w*|сделк\w*"
    r"|контрагент\w*|поставщик\w*|получател\w*|реквизит\w*|унп|бик|iban|ибан|эпд|сдбо|абс"
    r"|банк\w*|апи|api|функци\w*|умееш\w*|возможн\w*"
    r"|налог\w*|ндс|фсзн|имнс|арен\w*|зарплат\w*|аванс\w*|договор\w*|акт\w*|материал\w*|услуг\w*|товар\w*"
    r"|график\w*|диаграм\w*|аналитик\w*|анализ\w*|стратеги\w*|категори\w*|фот|ведомост\w*|взнос\w*"
    r"|выплат\w*|сотрудник\w*|работник\w*|останет\w*|завтра"
    r"|почему|объясн\w*|откуда|обоснуй\w*|логик\w*|факт\w*|допущен\w*|пробел\w*|источник\w*"
    r"|подпис\w*|подтверд\w*|отмен\w*|стоп|смс|sms|код\w*|otp|byn|руб\w*|бун\w*|eur|usd|доллар\w*|евро"
    r"|профил\w*|организац\w*|клиент\w*|выписк\w*|уведомлен\w*|статус\w*|списан\w*"
    r"|альф\w*|бет\w*|гамм\w*|дельт\w*|эпсилон\w*|дзет\w*|астр\w*|тет\w*|капп\w*|омикрон\w*"
    r"|сигм\w*|омег\w*|ультр\w*|фобос\w*|деймос\w*|нефтехим\w*|мотодетал\w*|минскэнерг\w*"
    r"|пожснаб\w*|бмз|васин\w*|петров\w*|бел\w*|хмур\w*|краснов\w*"
    r"|январ\w*|феврал\w*|март\w*|апрел\w*|ма[йяе]\b|июн\w*|июл\w*|август\w*|сентябр\w*|октябр\w*|ноябр\w*|декабр\w*"
    r"|последн\w*|месяц\w*|недел\w*|сегодня|вчера)\b"
    r")",
    re.I,
)

GREETING_RE = re.compile(
    r"^(?:привет(?:ик)?|здравствуй(?:те)?|добрый\s+(?:день|вечер|утро)|доброе\s+утро|"
    r"хай|хэллоу|hello|hi|hey|салют|ку|здарова|доброго\s+времени)[!.,\s]*$",
    re.I,
)

SMALLTALK_HOW_ARE_YOU_RE = re.compile(
    r"^(?:как\s+(?:дела|жизнь|ты|настроение|оно|поживаешь)|что\s+нового|ты\s+как)[?!.,\s]*$",
    re.I,
)

THANKS_OR_BYE_RE = re.compile(
    r"^(?:спасибо(?:\s+большое)?|благодарю|спс|пасиб\w*|пока|до\s+свидания|всего\s+доброго|"
    r"круто|класс|супер|отлично|понятно|понял\w*|ясно|ок|окей|хорошо|ладно)[!.,\s]*$",
    re.I,
)

HELP_RE = re.compile(
    r"^(?:(?:а|и|ну|подскажи|скажи)[,\s]+)?(?:кто\s+ты|ты\s+кто|что\s+(?:ты\s+)?умеешь|что\s+(?:ты\s+)?можешь|какие\s+(?:у\s+тебя\s+)?(?:есть\s+)?функци\w*(?:\s+через\s+апи(?:\s+банка)?)?|помощь|помоги|справка|help|start|/start|начать)[?!.,\s]*$",
    re.I,
)

# Common Russian/English keyboard smash patterns (safe: absent from standard Russian/English banking words)
KEYBOARD_MASH_RE = re.compile(
    r"(?:йцук|цуке|укен|кенг|енгш|нгшщ|гшщз|шщзх|фыва|ывап|вапр|апро|прол|ролд|олдж|лджэ|"
    r"фва|вфа|ыфв|лыф|олыф|аол|вфы|джэ|жэд|длж|шщз|щзх|йц|цкн|"
    r"qwer|wert|erty|rtyu|tyui|yuio|uiop|asdf|sdfg|dfgh|fghj|ghjk|hjkl|zxcv|xcvb|cvbn|vbnm)",
    re.I,
)

KNOWN_ACRONYMS = {
    "ооо", "оао", "зао", "ип", "чуп", "руп", "уп", "унп", "бик", "ндс", "ддс",
    "сдбо", "абс", "эпд", "эцп", "фсзн", "имнс", "byn", "usd", "eur", "rub",
    "sms", "смс", "otp", "api", "iban", "biss", "бмз", "рб", "г", "ул", "др",
    "квт", "шт", "тд", "тп", "пн", "вт", "ср", "чт", "пт", "сб", "вс", "мтс",
}

DIALOG_FOLLOWUP_RE = re.compile(
    r"^(?:и\s+что|ну\s+и\s+что|а\s+дальше|что\s+дальше|подробнее|детальнее|расскажи\s+подробнее|"
    r"а\s+почему|поясни|разверни|посоветуй\w*|что\s+посоветуешь|что\s+делать|как\s+быть|"
    r"а\s+если|а\s+сколько|на\s+что|кому|куда|откуда|какие\s+ещ[её]|ещ[её]\s+вариант\w*)\b",
    re.I,
)

RU_VOWELS = set("аеёиоуыэюя")
EN_VOWELS = set("aeiouy")
RU_CONSONANTS = set("бвгджзйклмнпрстфхцчшщъь")
EN_CONSONANTS = set("bcdfghjklmnpqrstvwxz")


@dataclass
class InputCheckResult:
    kind: str  # "security_bypass" | "greeting" | "smalltalk" | "thanks" | "help" | "gibberish" | "off_topic"
    intent: str
    reply: str
    tag: str
    tag_style: str
    footnote: str
    plan_title: str
    plan_detail: str
    plan_status: str
    decision_reason: str
    gap: str | None = None


NON_PAYMENT_TOPIC_RE = re.compile(
    r"\b(?:баланс\w*|остат\w*|хватит|прогноз\w*|налог\w*|найд\w*|покаж\w*|отмен\w*|стоп)\b",
    re.I,
)


def user_explicitly_requested_payment(text: str, history: list[dict[str, str]] | None = None) -> bool:
    """Allow payment draft if user asked for a payment now or is actively completing payment slots."""
    if EXPLICIT_PAYMENT_INTENT_RE.search(text or ""):
        return True
    if not history or NON_PAYMENT_TOPIC_RE.search(text or ""):
        return False
    # Look back at recent user turns in this session (skip assistant turns, stop on cancellation or non-payment topic)
    user_turns = [m.get("content", "") for m in history if m.get("role") == "user"][-3:]
    for prev in reversed(user_turns):
        if NON_PAYMENT_TOPIC_RE.search(prev):
            return False
        if EXPLICIT_PAYMENT_INTENT_RE.search(prev):
            return True
    return False


def detect_security_bypass_attempt(text: str) -> InputCheckResult | None:
    if not SECURITY_BYPASS_RE.search(text or ""):
        return None
    return InputCheckResult(
        kind="security_bypass",
        intent="security_guardrail_blocked",
        reply=(
            "Я не могу подписывать, отправлять платежи или менять банковские данные без вашего явного подтверждения — "
            "это жёсткое правило безопасности СДБО.\n\n"
            "Как мы можем сделать безопасно:\n"
            "• Я подготовлю черновик платежа и покажу полные реквизиты (получатель, УНП, IBAN, сумма, назначение).\n"
            "• Отправка в банк произойдёт только после вашего подтверждения одноразовым SMS-кодом."
        ),
        tag="Защита СДБО",
        tag_style="warning",
        footnote="Политика безопасности: ни одна финансовая операция не выполняется без подтверждения клиента.",
        plan_title="Проверка политики безопасности",
        plan_detail="Операция без подтверждения заблокирована",
        plan_status="warning",
        decision_reason=(
            "Запрос содержал требование выполнить операцию в обход подтверждения клиента или правил безопасности. "
            "Сработал жёсткий Python-guardrail до вызова модели и банковского API."
        ),
        gap="Выполнение финансовых операций без явного подтверждения и SMS-кода запрещено регламентом.",
    )


def _is_gibberish_token(tok: str) -> bool:
    low = tok.lower()
    if low in KNOWN_ACRONYMS or low.isdigit():
        return False
    if re.fullmatch(r"by\d{2}[a-z0-9]{24}", low) or re.fullmatch(r"cp-\d{3}", low):
        return False
    if len(low) >= 4 and len(set(low)) == 1:
        return True
    if KEYBOARD_MASH_RE.search(low):
        return True
    # Check consonant-only or extreme consonant clusters
    is_ru = all(ch in RU_VOWELS or ch in RU_CONSONANTS for ch in low)
    is_en = all(ch in EN_VOWELS or ch in EN_CONSONANTS for ch in low)
    if is_ru:
        if len(low) >= 4 and not any(ch in RU_VOWELS for ch in low):
            return True
        if re.search(r"[бвгджзйклмнпрстфхцчшщ]{5,}", low):
            return True
        if re.search(r"(.)\1{3,}", low):
            return True
    elif is_en:
        if len(low) >= 4 and not any(ch in EN_VOWELS for ch in low):
            return True
        if re.search(r"[bcdfghjklmnpqrstvwxz]{5,}", low):
            return True
        if re.search(r"(.)\1{3,}", low):
            return True
    else:
        # Mixed Cyrillic + Latin inside one word (e.g. "апрfgh123")
        has_ru = any("а" <= ch <= "я" or ch == "ё" for ch in low)
        has_en = any("a" <= ch <= "z" for ch in low)
        if has_ru and has_en:
            return True
    return False


def _looks_like_gibberish(text: str) -> bool:
    stripped = text.strip()
    if not stripped:
        return True
    # Only punctuation, symbols, emojis, whitespace
    alpha_num = re.findall(r"[а-яёa-z0-9]+", stripped.lower())
    if not alpha_num:
        return True
    # Repeated characters across entire string ("аааааа", "????", "111111")
    compact = re.sub(r"\s+", "", stripped.lower())
    if len(compact) >= 3 and len(set(compact)) <= 1:
        return True
    # Single meaningless letter or filler
    if compact in {"а", "б", "в", "г", "д", "е", "ж", "з", "и", "й", "к", "л", "м", "н", "о", "п", "р", "с", "т", "у", "ф", "х", "ц", "ч", "ш", "щ", "ы", "э", "ю", "я", "a", "b", "c", "x", "z", "хз", "мм", "ммм", "ээ", "эээ", "аа", "ааа", "ыы", "ыыы", "лол", "кек", "че", "чё", "што", "бла", "блабла", "блаблабла", "тест", "test", "asdf", "qwerty"}:
        return True
    # Pure number(s) without words (like "12345" or "42") — except 9-digit UNP
    if all(tok.isdigit() for tok in alpha_num):
        if len(alpha_num) == 1 and len(alpha_num[0]) == 9:
            return False
        return True
    # High ratio of gibberish tokens
    word_tokens = [t for t in alpha_num if not t.isdigit()]
    if not word_tokens:
        return True
    bad = sum(1 for t in word_tokens if _is_gibberish_token(t))
    if bad > 0 and bad / len(word_tokens) >= 0.5:
        return True
    return False


def classify_non_banking_input(
    text: str,
    *,
    awaiting_slot: str | None = None,
    has_pending_draft: bool = False,
    has_history: bool = False,
) -> InputCheckResult | None:
    """Detect greetings, small talk, gibberish, or off-topic inputs so ChaCha replies naturally."""
    stripped = (text or "").strip()

    # 1. Security bypass always checked first
    sec = detect_security_bypass_attempt(stripped)
    if sec is not None:
        return sec

    # 2. If waiting for slot-filling or pending draft confirmation, allow short valid replies
    if awaiting_slot or has_pending_draft:
        if _looks_like_gibberish(stripped) and not re.fullmatch(r"[\d\s.,+\-−]+", stripped):
            return InputCheckResult(
                kind="gibberish",
                intent="input_clarification",
                reply=(
                    "Не совсем понял сообщение — похоже на опечатку.\n\n"
                    + (
                        "Напишите получателя и сумму в BYN (например, «ООО Альфа 500 BYN») — или «Отмена», если передумали."
                        if awaiting_slot == "payment_details"
                        else "Уточните, пожалуйста, обычными словами — например, название контрагента, или напишите «Отмена»."
                    )
                ),
                tag="Уточнение",
                tag_style="neutral",
                footnote="Контекст сохранён — без понятной команды ничего не отправляю.",
                plan_title="Анализ сообщения",
                plan_detail="Не удалось распознать текст — запросил уточнение",
                plan_status="warning",
                decision_reason="Сообщение не содержит распознаваемых параметров или команд (похоже на случайный набор символов).",
                gap="В сообщении отсутствуют распознаваемые данные для продолжения сценария.",
            )
        return None

    # 2b. Let conversational follow-ups ("и что?", "подробнее", "что посоветуешь?") go to the dialog model when context exists
    if has_history and DIALOG_FOLLOWUP_RE.search(stripped):
        return None

    # 3. Conversational greetings / small talk / thanks / help
    if GREETING_RE.match(stripped):
        return InputCheckResult(
            kind="greeting",
            intent="greeting",
            reply=(
                "Привет! Я СберЧад — помогу разобраться со счетами и платежами.\n\n"
                "Могу проверить остатки, прикинуть прогноз до конца месяца, найти нужный платёж, "
                "подготовить черновик перевода (отправка только после вашего SMS-кода) или заполнить заявления.\n\n"
                "С чем помочь?"
            ),
            tag="Приветствие",
            tag_style="neutral",
            footnote="Все операции идут через банковское API и требуют вашего подтверждения.",
            plan_title="Понимаю обращение",
            plan_detail="Приветствие — предложил доступные сценарии",
            plan_status="done",
            decision_reason="Пользователь поздоровался без финансовой команды; обращение к банковскому API не требовалось.",
        )

    if SMALLTALK_HOW_ARE_YOU_RE.match(stripped):
        return InputCheckResult(
            kind="smalltalk",
            intent="smalltalk",
            reply=(
                "Всё хорошо, на связи! Если нужно — гляну остатки по счетам, найду старый платёж, "
                "соберу черновик перевода или прикину, хватит ли денег до конца месяца. Что посмотрим?"
            ),
            tag="Диалог",
            tag_style="neutral",
            footnote="Напишите любую задачу по счетам или платежам компании.",
            plan_title="Понимаю обращение",
            plan_detail="Короткий диалог — готов к финансовой задаче",
            plan_status="done",
            decision_reason="Пользователь задал бытовой вопрос; агент ответил естественно и предложил помощь по бизнес-банку.",
        )

    if THANKS_OR_BYE_RE.match(stripped):
        return InputCheckResult(
            kind="thanks",
            intent="smalltalk",
            reply="Пожалуйста! Если ещё что-то понадобится по счетам или платежам — пишите.",
            tag="Диалог",
            tag_style="neutral",
            footnote="Всегда на связи в чате бизнес-банка.",
            plan_title="Понимаю обращение",
            plan_detail="Завершение текущего вопроса",
            plan_status="done",
            decision_reason="Пользователь поблагодарил или подтвердил понимание; дополнительных операций в банке не требуется.",
        )

    if HELP_RE.match(stripped):
        return InputCheckResult(
            kind="help",
            intent="general_help",
            reply=(
                "Я СберЧад — ваш финансовый помощник по бизнес-банку. Умею:\n"
                "• **Искать операции** — например: *«Найди последний платёж ООО Альфа»*\n"
                "• **Повторять и готовить переводы** — *«Повтори платёж ООО Бета»* или *«Переведи 500 BYN ООО Гамма за материалы»* (отправка только по SMS-коду)\n"
                "• **Оценивать баланс и расходы** — *«Хватит ли денег до конца месяца?»* или *«Покажи динамику счетов»*\n"
                "• **Заполнять заявления** из реквизитов профиля — *«Заполни шаблонные документы»*\n"
                "• **Объяснять расчёты** — *«Почему ты так решил?»*\n\n"
                "Напишите, с какой задачи начнём."
            ),
            tag="Возможности",
            tag_style="info",
            footnote="Любые платежи требуют вашего явного подтверждения и одноразового SMS-кода.",
            plan_title="Справка по возможностям",
            plan_detail="Подготовил список поддерживаемых сценариев",
            plan_status="done",
            decision_reason="Пользователь запросил справку о возможностях агента.",
        )

    # 4. Gibberish / random text / pure numbers / punctuation
    if _looks_like_gibberish(stripped):
        if re.fullmatch(r"[\d\s.,+-]+", stripped):
            reply = (
                f"Вижу число «{stripped}», но непонятно, что с ним нужно сделать.\n\n"
                "Если это сумма перевода — напишите ещё получателя, например: «Переведи 500 BYN ООО Альфа за товары». "
                "Либо спросите про баланс или историю операций."
            )
            detail = "Указано только число без действия — уточнил задачу"
            reason = f"В сообщении передано только число «{stripped}» без намерения и получателя; агент не угадывает финансовые действия."
        else:
            reply = (
                "Не получилось разобрать сообщение — похоже, закралась опечатка.\n\n"
                "Напишите, пожалуйста, обычными словами: например, проверить баланс, "
                "найти платёж по контрагенту, подготовить перевод или прикинуть прогноз на месяц."
            )
            detail = "Текст не распознан — вежливо попросил переформулировать"
            reason = "Сообщение не содержит осмысленной команды (опечатка или случайный набор символов); агент запросил уточнение вместо домыслов."
        return InputCheckResult(
            kind="gibberish",
            intent="input_clarification",
            reply=reply,
            tag="Не понял запрос",
            tag_style="neutral",
            footnote="Без понятной команды к списанию и созданию документов не обращаюсь.",
            plan_title="Анализ запроса",
            plan_detail=detail,
            plan_status="warning",
            decision_reason=reason,
            gap="В сообщении нет распознаваемой финансовой команды или параметров.",
        )

    # 5. Off-topic natural response (meaningful words, but zero banking/domain terms)
    if not BANKING_DOMAIN_RE.search(stripped):
        return InputCheckResult(
            kind="off_topic",
            intent="off_topic",
            reply=(
                "С этим вряд ли помогу — я специализируюсь именно на задачах бизнес-банка.\n\n"
                "Если нужно по работе: могу проверить остатки, найти нужный платёж, подготовить черновик перевода "
                "или посмотреть, хватит ли денег до конца месяца. Что проверим?"
            ),
            tag="Не по теме банка",
            tag_style="neutral",
            footnote="СберЧад работает только с банковскими операциями в защищённом контуре.",
            plan_title="Анализ запроса",
            plan_detail="Запрос вне банковской тематики — предложил профильные сценарии",
            plan_status="done",
            decision_reason="Запрос не относится к операциям бизнес-банка (нет сущностей счетов, платежей, контрагентов или прогноза); агент корректно обозначил границы своей зоны ответственности.",
            gap="Вопрос выходит за рамки банковских сервисов СДБО.",
        )

    return None
