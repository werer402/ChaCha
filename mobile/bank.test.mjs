import assert from 'node:assert/strict';
import test from 'node:test';
import { confirm, evaluate, initialBank, demoIntent } from './bank.ts';

const input = 'Переведи 150 BYN на бизнес-карту 4242';
test('mobile bank debits only after a separate current SMS challenge', () => {
  const { draft } = evaluate(initialBank, demoIntent(input), input);
  assert.equal(draft.amount, 15000);
  assert.equal(initialBank.available, 265000);
  const challenge = { code: '123456', expires: 100 };
  assert.throws(() => confirm(initialBank, draft, challenge, '654321', 50));
  assert.throws(() => confirm(initialBank, draft, challenge, '123456', 100));
  const after = confirm(initialBank, draft, challenge, '123456', 99);
  assert.equal(after.available, 250000);
  assert.equal(after.cards['4242'], 105000);
});
test('the card and amount must occur unambiguously in the request', () => {
  for (const invalid of ['Переведи -150 BYN на карту 4242', 'Переведи 150.555 BYN на карту 4242', 'Переведи 120 BYN или 240 BYN на карту 4242', 'Переведи 150 BYN на карту 9999']) {
    assert.equal(evaluate(initialBank, 'card', invalid).draft, undefined);
  }
});
