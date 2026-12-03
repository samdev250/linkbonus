import assert from 'node:assert/strict';
import test from 'node:test';
import { amount, minor, parseAmountMinor, sumMinor } from '../src/financial.ts';

test('parseAmountMinor accepts positive amounts with at most two decimals', () => {
  assert.equal(parseAmountMinor('12'), 1200n);
  assert.equal(parseAmountMinor('12.5'), 1250n);
  assert.equal(parseAmountMinor('12.50'), 1250n);
  assert.equal(parseAmountMinor('12.500'), null);
  assert.equal(parseAmountMinor('-1'), null);
  assert.equal(parseAmountMinor('0'), null);
  assert.equal(parseAmountMinor('0', true), 0n);
});

test('amount and minor round-trip negative and positive balances', () => {
  assert.equal(amount(1250n), '12.50');
  assert.equal(amount(-1250n), '-12.50');
  assert.equal(minor('1250'), 1250n);
});

test('available balance plus invested principal equals portfolio', () => {
  const available = sumMinor(['25000', '-10000']);
  const invested = sumMinor(['10000']);
  assert.equal(amount(available + invested), '250.00');
});

test('sumMinor does not introduce double counting for independent values', () => {
  assert.equal(sumMinor(['10000', '-4000', '500']), 6500n);
});
