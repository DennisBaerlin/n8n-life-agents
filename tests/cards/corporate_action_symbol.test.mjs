// Umtausch oder Split mit neuer ISIN: Welches Kurs-Kuerzel geht in die Buchung, und warnt die Karte? Geprueft werden die Ausdruecke des
// ausgelieferten Workflows, dazu dass die Kuerzel-Pruefung vor dem Probelauf laeuft. Werte erfunden.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';

const dir = new URL('../../packages/finance/workflows/', import.meta.url);
const wf = JSON.parse(readFileSync(new URL(readdirSync(dir).find((f) => f.endsWith('-agent.finance.tool_book_corporate_action.json')), dir), 'utf8'));
const node = (name) => wf.nodes.find((n) => n.name === name);
const evaluate = (expr, data) => new Function('$', `return (${expr.replace(/^=\{\{|\}\}$/g, '')});`)((name) => ({ item: { json: data[name] }, first: () => ({ json: data[name] }) }));
const given = (start, resolved) => ({
  Start: { kind: 'isin_change', new_isin: '', new_symbol: '', ...start },
  'Find Holding': { r: { ok: true, holding_id: 1, name: 'Muster AG', symbol: 'MUSA', isin: 'DE000TESTAA1', holding_currency: 'EUR' } },
  'Resolve Yahoo symbol': resolved, 'Dry run': { r: { ok: true, card_lines: [] } } });
const payload = (d) => { const v = evaluate(node('Dry run').parameters.options.queryReplacement, d); return JSON.parse(Array.isArray(v) ? v[0] : v); };
const warned = (d) => JSON.stringify(evaluate(node('Build Approval Summary').parameters.assignments.assignments[0].value, d)).includes('quote_symbol_unverified');
const hit = { adoptable: true, provider_symbol: 'NMUS.DE' }, miss = { adoptable: false, provider_symbol: 'MUSA' };

for (const [name, start, resolved, symbol, warn] of [
  ['gepruefter Treffer zur neuen ISIN', { new_isin: 'DE000TESTBB9' }, hit, 'NMUS.DE', false],
  ['kein sicherer Treffer', { new_isin: 'DE000TESTBB9' }, miss, '', true],
  ['genanntes Kuerzel, nicht bestaetigt', { new_isin: 'DE000TESTBB9', new_symbol: 'ALT' }, miss, 'ALT', true],
  ['Split ohne neue Kennung', { kind: 'split' }, miss, '', false],
  ['Abspaltung: der Vorschlag ist nicht das Symbol der Position', { kind: 'spin_off', new_isin: 'DE000TESTBB9' }, hit, '', false],
]) {
  test(`Kurs-Kuerzel nach einer Kapitalmassnahme: ${name}`, () => {
    const d = given(start, resolved);
    assert.equal(payload(d).new_symbol, symbol);
    assert.equal(warned(d), warn);
  });
}
test('die Pruefung laeuft vor dem Probelauf', () => {
  assert.equal(wf.connections['Holding found?'].main[0][0].node, 'Load price reference');
  assert.equal(wf.connections['Resolve Yahoo symbol'].main[0][0].node, 'Dry run');
});
