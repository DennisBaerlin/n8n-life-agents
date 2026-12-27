// Knopf-Reihen am Foto einer offenen Frage ('Build prompt' im gebauten core.sub_send_chat_prompt): Antworten, Berater-Knopf,
// „Als Text zeigen“, Abschalten zuletzt (wie die Kredit-Karte und docs/reference/ui.md *Frage mit Bild*). Werte erfunden.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const WF = path.join(ROOT, 'packages', 'core', 'workflows');
const wf = JSON.parse(fs.readFileSync(path.join(WF, fs.readdirSync(WF).find((f) => f.endsWith('-core.sub_send_chat_prompt.json'))), 'utf8'));
const code = wf.nodes.find((n) => n.name === 'Build prompt').parameters.jsCode;
const b = (data) => ({ text: data, data });
const pic = { template: 'progress', lang: 'de', data: { title: 'x' }, caption: 'Zeile', buttons_extra: [[b('q:1:text')]] };
const build = (rows) => {
  const r = { send: true, prompt_id: 1, card: { lines: [{ kind: 'text', text: 'Frage' }] }, buttons: rows, picture: pic };
  const nodes = { Start: { chat_id: '7601' } };
  const $ = (name) => ({ first: () => ({ json: nodes[name] }) });
  return new Function('$', '$json', code)($, { r: JSON.stringify(r) }).json;
};
const order = (j) => j.pic.rows.map((row) => row.map((x) => x.data).join(','));

test('Preis gestiegen: Abschalten steht unter „Als Text zeigen“', () => {
  const j = build([[b('q:1:take'), b('q:1:wrong'), b('cron_off:remind_price_up')]]);
  assert.deepEqual(order(j), ['q:1:take,q:1:wrong', 'q:1:text', 'cron_off:remind_price_up']);
});

test('Konto knapp: Berater-Knopf vorn, Abschalten zuletzt', () => {
  const j = build([[b('plan:ask:finance:cov:1')], [b('cron_off:drift_check')]]);
  assert.deepEqual(order(j), ['plan:ask:finance:cov:1', 'q:1:text', 'cron_off:drift_check']);
});

test('Text-Fassung behaelt die Reihenfolge der Karte', () => {
  const j = build([[b('q:1:take'), b('q:1:wrong'), b('cron_off:remind_price_up')]]);
  assert.deepEqual(j.buttons.map((x) => x.data), ['q:1:take', 'q:1:wrong', 'cron_off:remind_price_up']);
});

test('wiederholte Frage: die eigene fruehere Nachricht behaelt ihre Knoepfe, wenn Telegram das Wiederholen ablehnt', () => {
  const card = { lines: [{ kind: 'text', text: 'Frage' }] };
  const r = { send: true, prompt_id: 1, card, buttons: [[b('q:1:o1')]], stale: [{ message_id: '11', card, own: true }, { message_id: '12', card }] };
  const built = new Function('$', '$json', code)(() => ({ first: () => ({ json: { chat_id: '7601' } }) }), { r: JSON.stringify(r) }).json;
  const split = wf.nodes.find((n) => n.name === 'Split stale').parameters.jsCode;
  const cleared = (sent) => new Function('$', '$json', split)((name) => ({ isExecuted: true, first: () => ({ json: name === 'Record message' ? { message_id: sent } : built }) }), {}).map((x) => x.json.message_id);
  assert.deepEqual(cleared(''), ['12']);
  assert.deepEqual(cleared('13'), ['11', '12']);
});
