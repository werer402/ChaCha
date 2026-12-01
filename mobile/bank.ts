export const operations = ['balance', 'history', 'latest', 'repeat', 'card', 'payment', 'forecast', 'stats', 'lookup', 'web', 'help', 'unknown'] as const;
export type Operation = typeof operations[number];
const parties = ['ПакПром', 'ПакСервис', 'Офис Сервис'];
const cards = ['4242', '7210'];
const amounts = /(?<![\d.,+−-])([+−-]?\d+(?:[ \u00a0\u202f]\d{3})*(?:[.,]\d{1,2})?)\s*(?:byn|руб(?:лей|ля)?|белорусских рублей)/giu;
const cardNumbers = /\b\d{4}\b/g;
export type Draft = { amount: number; target: string; kind: 'card' | 'payment'; purpose: string };
export type Bank = { available: number; payments: (Draft & { id: string })[]; cards: Record<string, number> };
export type Challenge = { code: string; expires: number };
export type Reply = { text: string; draft?: Draft };
export const initialBank: Bank = {
  available: 265000,
  cards: { '4242': 90000, '7210': 50000 },
  payments: [
    { id: 'ПП-1042', target: 'ПакПром', amount: 48000, purpose: 'Оплата упаковки', kind: 'payment' },
    { id: 'ПП-1040', target: 'Офис Сервис', amount: 92000, purpose: 'Аренда офиса', kind: 'payment' },
    { id: 'ПП-1035', target: 'ПакПром', amount: 31000, purpose: 'Оплата упаковки', kind: 'payment' },
  ],
};
export const money = (cents: number) => `${(cents / 100).toFixed(2).replace('.', ',')} BYN`;

export function demoIntent(query: string): Operation {
  const text = query.toLowerCase();
  if (/в интернете|в сети|веб-поиск|bitax/.test(text)) return 'web';
  if (/хватит|прогноз|до конца месяца/.test(text)) return 'forecast';
  if (/повтори|повторить/.test(text)) return 'repeat';
  if (/перевед|перевес|пополни/.test(text) && /карт/.test(text)) return 'card';
  if (/оплати|подготовь плат[её]ж/.test(text)) return 'payment';
  if (/баланс|остат|сколько денег|сколько доступно/.test(text)) return 'balance';
  if (/статистик|расход|потратили/.test(text)) return 'stats';
  if (/контрагент|проверь компанию/.test(text)) return 'lookup';
  if (/плат[её]ж|операци|выписк/.test(text)) return 'history';
  return 'unknown';
}

export function evaluate(bank: Bank, op: Operation, query: string): Reply {
  if (/(какие|сколько|посчитай|рассчитай|расч[её]т|ставк|срок|нужно).{0,85}налог|налог.{0,55}(заплат|уплат|посчита|рассчита|сколько)/iu.test(query)) {
    return { text: 'Для расчёта налогов нужны налоговый режим, отчётный период, данные об облагаемых доходах и расходах, а также уплаченные авансы. В симуляторе этих данных нет.' };
  }
  const party = parties.find((item) => query.toLowerCase().includes(item.toLowerCase()));
  switch (op) {
    case 'balance': return { text: `Основной счёт •• 8042 — ${money(bank.available)}. Источник — симулятор банка.` };
    case 'forecast': {
      const remaining = bank.available - 170000;
      return { text: `Доступно ${money(bank.available)}. Аренда — 1700,00 BYN. ${remaining >= 0 ? `Остаток после аренды ${money(remaining)}.` : `На аренду не хватит ${money(-remaining)}.`}` };
    }
    case 'stats': return { text: `${bank.payments.length} исходящих операций в симуляторе на ${money(bank.payments.reduce((sum, item) => sum + item.amount, 0))}.` };
    case 'lookup': return { text: party ? `${party} есть в локальном справочнике симулятора.` : `Контрагенты: ${parties.join(', ')}.` };
    case 'history':
    case 'latest':
    case 'repeat': {
      const id = query.match(/ПП-[\w-]+/iu)?.[0].toUpperCase();
      const payment = bank.payments.find((item) => (!id || item.id === id) && (!party || item.target === party) && (op !== 'repeat' || item.kind === 'payment'));
      if (!payment) return { text: 'Подходящего платежа нет.' };
      if (op === 'repeat') {
        if (!/повтор|заново|ещ[её] раз/iu.test(query)) return { text: 'Уточните, нужно ли повторить платёж.' };
        return prepare(bank, { amount: payment.amount, target: payment.target, kind: payment.kind, purpose: payment.purpose });
      }
      return { text: `${payment.id} · ${payment.target} · ${money(payment.amount)} · ${payment.purpose} · Исполнен в симуляторе.` };
    }
    case 'card':
    case 'payment': {
      const matches = [...query.matchAll(amounts)];
      const amount = Math.round(Number(matches[0]?.[1].replace(/[ \u00a0\u202f]/g, '').replace(',', '.')) * 100);
      if (matches.length !== 1 || !Number.isSafeInteger(amount) || amount <= 0) return { text: 'Укажите одну положительную сумму. Например, 150 BYN.' };
      if (op === 'card') {
        const targets = query.replace(amounts, '').match(cardNumbers) ?? [];
        if (targets.length !== 1 || !cards.includes(targets[0])) return { text: `Укажите последние четыре цифры карты организации: ${cards.join(' или ')}.` };
        return prepare(bank, { amount, target: targets[0], kind: 'card', purpose: 'Пополнение карты' });
      }
      const purpose = query.match(/\sза\s([^\n]+)/i)?.[1].trim();
      if (!party || !purpose) return { text: 'Укажите получателя и назначение. Например, «Оплати ПакПрому 150 BYN за упаковку».' };
      return prepare(bank, { amount, target: party, kind: 'payment', purpose });
    }
    case 'web': return { text: 'Интернет-поиск и BiTax требуют подключения. Локальный справочник доступен.' };
    default: return { text: 'Спросите про баланс, последний платёж или аренду. Можно подготовить перевод на карту.' };
  }
}

function prepare(bank: Bank, draft: Draft): Reply {
  if (bank.available < draft.amount) return { text: 'На основном счёте недостаточно средств.' };
  return { text: `Черновик на ${money(draft.amount)}. Проверьте сумму и получателя, затем запросите тестовый SMS-код.`, draft };
}

export function confirm(bank: Bank, draft: Draft, challenge: Challenge, typed: string, now: number): Bank {
  if (now >= challenge.expires) throw new Error('Срок действия кода истёк. Запросите новый.');
  if (typed !== challenge.code) throw new Error('Проверьте тестовый SMS-код.');
  if (bank.available < draft.amount) throw new Error('На счёте недостаточно средств.');
  const cards = draft.kind === 'card' ? { ...bank.cards, [draft.target]: bank.cards[draft.target] + draft.amount } : bank.cards;
  return { available: bank.available - draft.amount, cards, payments: [{ ...draft, id: `ПП-${1040 + bank.payments.length}` }, ...bank.payments] };
}
