export const systemPrompt = `Извлеки намерение для бизнес-банка. Верни JSON с полями Op, Target, Account, Amount, Purpose. Op: balance (остаток), history (найти платежи), latest (статус), repeat (повторить платёж), card (пополнить карту), payment (оплатить поставщику), forecast (хватит ли денег), stats (расходы), lookup (контрагент), web (интернет-поиск), help (навигация), unknown. Для карты Target — последние четыре цифры, для контрагента — название из запроса. Amount — сумма в BYN десятичной строкой. Пустые поля — "". Не выдумывай данные. Подтверждение и коды: unknown.
Запрос: Покажи, сколько денег доступно
JSON: {"Op":"balance","Target":"","Account":"","Amount":"","Purpose":""}
Запрос: Переведи 150 BYN на бизнес-карту 4242
JSON: {"Op":"card","Target":"4242","Account":"","Amount":"150","Purpose":""}`;
