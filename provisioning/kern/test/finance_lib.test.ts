// Finanz-Werkzeuge, was alle gemeinsam haben: die geteilten Karten-Zeilen und der Modell-Text, beides gegen die gebauten n8n-Abläufe.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { test } from 'node:test';
import { domKey, interestSchedule, rhythm, tpl } from '../../../packages/finance/kern/lib/card_lines.ts';
import { toolSchema } from '../src/check_input.ts';
import { loadRegistry } from '../src/loader.ts';
import type { CardLine, CardSummary } from '../src/types.ts';
import { REPO } from './helpers.ts';
import { builtNodes, evaluate, nodeOf, shippedTool } from './tool_bench.ts';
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

// Solange der Agent fehlt, hält das die Texte wörtlich; danach prüft es sameAgent.
test('Jedes geladene Finanz-Werkzeug zeigt dem Modell Text und Felder des gebauten Agenten', async (t) => {
  const { tools } = await loadRegistry({ packagesDir: join(REPO, 'packages'), log: () => {} });
  const nodes = builtNodes('finance', 'agent.finance');
  const own = [...tools.values()].filter((x) => x.package === 'finance');
  const bound = own.filter((x) => nodes.some((n) => n.name === `tool_${x.name}`));
  // Diesen Leser ruft der Agent selbst, vor dem Modell.
  assert.deepEqual(own.filter((x) => !bound.includes(x)).map((x) => x.name), ['get_bank_export_facts']);
  t.diagnostic(`${bound.length} Werkzeuge`);
  for (const tool of bound) assert.deepEqual(toolSchema(`tool_${tool.name}`, tool, { use: tool.key }, false), shippedTool(nodeOf(nodes, `tool_${tool.name}`)), tool.key);
});
