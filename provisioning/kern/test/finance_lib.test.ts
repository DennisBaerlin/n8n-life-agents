// Die geteilten Karten-Zeilen der Finanz-Werkzeuge, gegen die gebauten n8n-Abläufe.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { domKey, eur, interestSchedule, lines, rhythm, text, tpl } from '../../../packages/finance/kern/lib/card_lines.ts';
import { change, changePlanned, nextDue } from '../../../packages/finance/kern/lib/change_lines.ts';
import type { CardLine, CardSummary } from '../src/types.ts';
import { builtNodes, evaluate, nodeOf } from './tool_bench.ts';
import type { Items } from './tool_bench.ts';

// Rechnet die Karte des gebauten Ablaufs und behält die Zeilen mit den Beschriftungen von own.
function shippedCard(workflow: string): (items: Items, own: CardLine[]) => CardLine[] {
  const value = nodeOf(builtNodes('finance', workflow), 'Build Approval Summary').parameters.assignments!.assignments.find((a) => a.name === 'summary')!.value;
  return (items, own) => (evaluate(value, items) as CardSummary).lines.filter((l) => own.some((o) => o.label === l.label));
}
const plain = (lines: CardLine[]): unknown => JSON.parse(JSON.stringify(lines));

const UNITS = ['', 'day', 'week', 'month', 'year'];
const INTERVALS = [null, 1, 2, 3, 6, 12, '3'];
const DAYS = [null, -1, -2, 15, '-1', '-2', '15'];

test('Zins-Rhythmus: jede Einheit, jeder Abstand und jeder Tag wie auf der gebauten Karte', () => {
  const card = shippedCard('tool_set_account_interest');
  for (const unit of UNITS) for (const interval of INTERVALS) for (const dom of DAYS) for (const pdom of [null, 5]) {
    const own = interestSchedule({ unit, interval, dom, pdom, firstCredit: '2026-12-31', conv: 'ACT/365', convReason: 'account_type' });
    const preview = { schedule_unit: unit, schedule_interval: interval, schedule_day_of_month: dom, posting_day_of_month: pdom, first_credit_date: '2026-12-31', conv: 'ACT/365', conv_reason: 'account_type' };
    const items = { Start: {}, 'Resolve Account': {}, 'Resolve interest defaults': preview, 'Dry run': { r: { effective: {} } } };
    assert.deepEqual(plain(own), plain(card(items, own)), JSON.stringify(preview));
  }
});

test('Zahlungs-Rhythmus und Abbuchungstag: ohne Tag nennt die Versicherung den Beginn, der Kredit nichts', () => {
  const [insurance, loan] = [shippedCard('tool_create_insurance'), shippedCard('tool_create_loan')];
  const none = { 'Dry run': { r: { effective: {} } }, 'Resolve Person': {}, 'Resolve Debit Account': {}, 'Resolve Disbursement Account': {}, 'Check duplicate name': {} };
  const debitDay = (day: string | undefined, empty: string | null) => tpl('finance.label.debit_day', domKey(day, empty), { day });
  for (const day of [undefined, '-1', '-2', '15']) {
    const own = [debitDay(day, null)];
    assert.deepEqual(plain(own), plain(loan({ ...none, Start: { schedule_day_of_month: day, monthly_annuity: '100' } }, own)), `Kredit, Tag ${day}`);
    for (const unit of UNITS) for (const interval of INTERVALS) {
      const lines = [rhythm('finance.label.payment_mode', interval, unit || 'year'), debitDay(day, 'finance.value.relative_to_start')];
      const items = { ...none, Start: { schedule_day_of_month: day, schedule_unit: unit, schedule_interval: interval }, 'Preview Rate': { period_amount: '10' } };
      assert.deepEqual(plain(lines), plain(insurance(items, lines)), `Versicherung, Tag ${day}, ${interval} ${unit}`);
    }
  }
});

test('Änderungs-Karte: alt -> neu, geplant -> neu und die nächste Zahlung wie auf den gebauten Karten', () => {
  const [insurance, plan] = [shippedCard('tool_set_insurance'), shippedCard('tool_set_savings_plan')];
  // Abweichende Reihenfolge der Zeilen zählt hier nicht: Sie legt jedes Werkzeug selbst fest.
  const byLabel = (rows: CardLine[]) => plain([...rows].sort((a, b) => String(a.label).localeCompare(String(b.label))));
  const state = (value: string, group: string) => ({ kind: 'enum' as const, value, enum: group });
  const none = { 'Resolve Person': {}, 'Resolve Debit Account': {}, 'Preview Rate': {} };
  for (const planned of [true, false]) for (const first_due of ['2027-02-01', '2027-01-01', undefined]) {
    const own = lines(
      changePlanned('finance.label.rate_per_debit', eur('10'), eur('20'), planned),
      change('core.label.status', state('paused', 'finance.enum.insurance_status'), state('active', 'finance.enum.insurance_status')),
      nextDue('finance.label.next_payment', first_due, '20', { notOn: '2027-01-01' }));
    const r = { premium_amount: '20', previous_premium_amount: '10', previous_planned: planned, effective_from: '2027-01-01', first_due, first_due_amount: '20' };
    const shipped = insurance({ ...none, Start: { status: 'active' }, 'Read Current': { status: 'paused' }, 'Dry run': { r } }, [...own, ...lines(text('finance.label.next_payment', 'x'))]);
    assert.equal(shipped.length, first_due === '2027-02-01' ? 3 : 2);
    assert.deepEqual(byLabel(own), byLabel(shipped), `Versicherung, ${planned}, ${first_due}`);

    const saving = lines(nextDue('finance.label.next_execution', first_due, '50', { currency: 'USD' }));
    const items = { 'Resolve Person': {}, Start: {}, 'Read Current': { currency: 'USD' }, 'Dry run': { r: { first_due, first_due_amount: '50', effective: {} } } };
    assert.deepEqual(plain(saving), plain(plan(items, lines(text('finance.label.next_execution', 'x')))), `Sparplan, ${first_due}`);
  }
});
