// Die geteilten Karten-Zeilen der Finanz-Werkzeuge, gegen den letzten n8n-Ablauf (fixtures/shipped/finance_lib.json).
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, test } from 'node:test';
import { domKey, eur, interestSchedule, lines, rhythm, tpl } from '../../../packages/finance/kern/lib/card_lines.ts';
import { change, changePlanned, nextDue } from '../../../packages/finance/kern/lib/change_lines.ts';
import deferHandoffTask from '../../../packages/finance/kern/tools/defer_handoff_task.ts';
import type { CardLine } from '../src/types.ts';
import { REPO } from './helpers.ts';
import { shippedValues } from './tool_bench.ts';

const { recorded, unasked } = shippedValues('finance_lib', new Date().toISOString().slice(0, 10));
after(() => { if (!process.execArgv.some((a) => a.startsWith('--test-name-pattern'))) assert.deepEqual(unasked(), [], 'Sollwert ohne Vergleich'); });

// own = Zeilen des Dienstes.
interface Compared { what: string; own: CardLine[] }
const plain = (lines: CardLine[]): unknown => JSON.parse(JSON.stringify(lines));
// Die Karten des Ablaufs: Ein Sollwert trägt alle Fälle in ihrer Reihenfolge. Hunderte Karten bestehen aus wenigen
// Zeilen: Jede verschiedene steht einmal da, die Karte nennt nur ihre Stelle.
async function shippedCards(key: string, cases: Compared[]): Promise<CardLine[][]> {
  const { rows, cards } = await recorded<{ rows: CardLine[]; cards: number[][] }>(key);
  assert.equal(cards.length, cases.length, key);
  return cards.map((places) => places.map((i) => rows[i]!));
}
async function sameCards(key: string, cases: Compared[]): Promise<void> {
  const cards = await shippedCards(key, cases);
  for (const [i, { what, own }] of cases.entries()) assert.deepEqual(plain(own), plain(cards[i]!), what);
}

const UNITS = ['', 'day', 'week', 'month', 'year'];
const INTERVALS = [null, 1, 2, 3, 6, 12, '3'];
const DAYS = [null, -1, -2, 15, '-1', '-2', '15'];

test('Zins-Rhythmus: jede Einheit, jeder Abstand und jeder Tag wie auf der Karte aus n8n', async () => {
  const cases: Compared[] = [];
  for (const unit of UNITS) for (const interval of INTERVALS) for (const dom of DAYS) for (const pdom of [null, 5]) {
    const own = interestSchedule({ unit, interval, dom, pdom, firstCredit: '2025-12-31', conv: 'ACT/365', convReason: 'account_type' });
    cases.push({ what: JSON.stringify({ unit, interval, dom, pdom }), own });
  }
  await sameCards('Zins-Rhythmus', cases);
});

test('Zahlungs-Rhythmus und Abbuchungstag: ohne Tag nennt die Versicherung den Beginn, der Kredit nichts', async () => {
  const debitDay = (day: string | undefined, empty: string | null) => tpl('finance.label.debit_day', domKey(day, empty), { day });
  const loan: Compared[] = [];
  const insurance: Compared[] = [];
  for (const day of [undefined, '-1', '-2', '15']) {
    loan.push({ what: `Kredit, Tag ${day}`, own: [debitDay(day, null)] });
    for (const unit of UNITS) for (const interval of INTERVALS) {
      insurance.push({ what: `Versicherung, Tag ${day}, ${interval} ${unit}`, own: [rhythm('finance.label.payment_mode', interval, unit || 'year'), debitDay(day, 'finance.value.relative_to_start')] });
    }
  }
  await sameCards('Kredit: Abbuchungstag', loan);
  await sameCards('Versicherung: Rhythmus und Abbuchungstag', insurance);
});

test('Änderungs-Karte: alt -> neu, geplant -> neu und die nächste Zahlung wie auf den Karten aus n8n', async () => {
  // Abweichende Reihenfolge der Zeilen zählt hier nicht: Sie legt jedes Werkzeug selbst fest.
  const byLabel = (rows: CardLine[]) => plain([...rows].sort((a, b) => String(a.label).localeCompare(String(b.label))));
  const state = (value: string, group: string) => ({ kind: 'enum' as const, value, enum: group });
  const insurance: (Compared & { count: number })[] = [];
  const plan: Compared[] = [];
  for (const planned of [true, false]) for (const first_due of ['2026-02-01', '2026-01-01', undefined]) {
    const own = lines(
      changePlanned('finance.label.rate_per_debit', eur('10'), eur('20'), planned),
      change('core.label.status', state('paused', 'finance.enum.insurance_status'), state('active', 'finance.enum.insurance_status')),
      nextDue('finance.label.next_payment', first_due, '20', { notOn: '2026-01-01' }));
    insurance.push({ what: `Versicherung, ${planned}, ${first_due}`, own, count: first_due === '2026-02-01' ? 3 : 2 });
    plan.push({ what: `Sparplan, ${first_due}`, own: lines(nextDue('finance.label.next_execution', first_due, '50', { currency: 'USD' })) });
  }
  const cards = await shippedCards('Versicherung: Änderung', insurance);
  for (const [i, { what, own, count }] of insurance.entries()) {
    assert.equal(cards[i]!.length, count, what);
    assert.deepEqual(byLabel(own), byLabel(cards[i]!), what);
  }
  await sameCards('Sparplan: nächste Ausführung', plan);
});

test('defer_handoff_task nennt genau die Gründe, für die der Textkatalog einen Satz hat', () => {
  const texts = JSON.parse(readFileSync(join(REPO, 'packages/finance/locales/de.json'), 'utf8')) as Record<string, string>;
  const codes = Object.keys(texts).flatMap((k) => /^finance\.handoff\.blocked\.(\w+)$/.exec(k)?.[1] ?? []).sort();
  const field = deferHandoffTask.fields.blocked_code!.description;
  assert.deepEqual(field.split('one of: ')[1]!.split(', ').sort(), codes);
  for (const code of codes) assert.ok(deferHandoffTask.description.includes(code), code);
});
