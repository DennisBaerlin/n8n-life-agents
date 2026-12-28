// Fertige Nachrichten der DB im gebauten core.sub_send_messages: Text und Knopf-Form, Bild (Auszuege, Renten, Kredit) durch den echten Maler,
// Text als Ersatz, Rueckmeldung „angekommen“. Die Bild-Daten selbst prueft die DB (test_fn_docs_due_message, test_fn_loan_runoff_message).
// Dazu core.cron_morning: ein Aufruf je Person, eine kaputte Quelle laesst den Lauf nach dem Senden scheitern. Werte erfunden.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createPainter } from '../../provisioning/card_renderer/painter.mjs';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const WF = path.join(ROOT, 'packages', 'core', 'workflows');
const load = (name) => JSON.parse(fs.readFileSync(path.join(WF, fs.readdirSync(WF).find((f) => f.endsWith(`-${name}.json`))), 'utf8'));
const send = load('core.sub_send_messages');
const morning = load('core.cron_morning');
const code = (wf, name) => wf.nodes.find((n) => n.name === name).parameters.jsCode;
const targets = (wf, name, out) => wf.connections[name].main[out].map((t) => t.node);
const expr = (value, json, nodes = {}) => new Function('$', '$json', `return (${String(value).replace(/^=\{\{/, '').replace(/\}\}$/, '')})`)(
  (name) => ({ item: { json: nodes[name] }, first: () => ({ json: nodes[name] }) }), json);
const ifOut = (wf, name, json, nodes) => (expr(wf.nodes.find((n) => n.name === name).parameters.conditions.conditions[0].leftValue, json, nodes) === true ? 0 : 1);

const split = (messages) => new Function('$input', '$', code(send, 'Split messages'))(
  { first: () => ({ json: { messages: JSON.stringify(messages) } }) }, () => ({ first: () => ({ json: { messages: JSON.stringify(messages) } }) })).map((i) => i.json);
const painter = await createPainter({ templatesDir: path.join(ROOT, 'packages', 'core', 'build', 'cards') });
const AsyncFunction = (async () => {}).constructor;
const paint = async (item, cfg = { theme: 'light', budget_ms: '4000' }, http) => {
  const calls = [];
  const helpers = { httpRequest: http || (async (o) => { calls.push(o); const r = await painter.render(JSON.parse(o.body)); return { statusCode: 200, body: r.png }; }) };
  const out = await new AsyncFunction('$', '$json', code(send, 'Paint picture')).call({ helpers }, () => ({ item: { json: item }, first: () => ({ json: item }) }), cfg);
  return { png: out.json.png, calls };
};

const row = (name, detail) => ({ symbol: '🏦', name, detail });
const list = (rows) => ({ title: 'Diese Auszüge fehlen noch', headline: `${rows.length} Auszüge`, headline_note: '', subline: 'Schick mir das PDF hier in den Chat', stamp: 'Stand 05.03.2031',
  groups: [{ label: '', sum: '', rows }], more: '' });
const one = { title: 'Dein Kontoauszug fehlt noch', headline: 'Februar', headline_note: '', subline: 'Schick mir das PDF hier in den Chat', stamp: 'Stand 05.03.2031',
  cells: 0, filled: 0, rows: [row('Girokonto', 'Auszug Februar')] };
const seven = (r) => pic('list', list(Array.from({ length: 7 }, () => r)));
const msg = (picture) => ({ chat_id: '7601', text: 'Der lange Text', buttons: [[{ text: 'Abschalten', data: 'cron_off:reconcile_accounts' }]], picture });
const pic = (template, data) => ({ template, lang: 'de', data, caption: 'Eine Zeile',
  buttons: [[{ text: 'Als Text zeigen', data: 'docs:text:statements' }], [{ text: 'Abschalten', data: 'cron_off:reconcile_accounts' }]] });

test('Bild: gemalt, eigene Zeile und Knopf-Reihen; der Text bleibt als Ersatz daneben', async () => {
  for (const p of [pic('progress', one), pic('list', list([row('Girokonto', 'Auszug Februar'), row('Tagesgeld', 'Auszug Februar')])),
seven(row('Girokonto', 'Auszug Februar'))]) {
    const [i] = split([msg(p)]);
    assert.deepEqual(i.pic.rows.map((r) => r.map((b) => b.data)), [['docs:text:statements'], ['cron_off:reconcile_accounts']]);
    assert.equal(i.pic.caption, 'Eine Zeile');
    assert.equal(i.html, 'Der lange Text');
    const r = await paint(i);
    assert.ok(r.png && r.png.length > 1000, `${p.template} mit ${(p.data.groups || [{ rows: p.data.rows }])[0].rows.length} Zeilen`);
    assert.equal(ifOut(send, 'Painted?', { png: r.png }), 0);
  }
  assert.deepEqual(targets(send, 'Painted?', 0), ['Send photo']);
});

test('kein Bild moeglich (Einstellung fehlt, Maler weg, zu hoch): Text statt Bild', async () => {
  const [tall] = split([msg(seven(row('Haushaltsgeld auf dem langen Musterkonto Nummer eins', 'Umsatz-Datei ab Monatsanfang, noch nie geschickt · Beispielbank, zweite Zeile')))]);
  assert.equal((await paint(tall)).png, null);
  const [i] = split([msg(pic('progress', one))]);
  assert.equal((await paint(i, { error: 'cards.theme fehlt' })).png, null);
  assert.equal((await paint(i, undefined, async () => { throw new Error('ECONNREFUSED'); })).png, null);
  assert.equal((await paint(i, undefined, async () => ({ statusCode: 422, body: '' }))).png, null);
  assert.deepEqual(targets(send, 'Painted?', ifOut(send, 'Painted?', { png: null })), ['Buttons']);
});

test('ohne Bild geht es ohne Datenbank und Maler zum Text (Weg der Stoerungsmeldung)', () => {
  const [i] = split([{ chat_id: '7601', text: 'a < b', buttons: [] }]);
  assert.equal(i.html, 'a &lt; b');
  assert.deepEqual([i.pic, i.note], [null, null]);
  assert.deepEqual(targets(send, 'Picture?', ifOut(send, 'Picture?', i, { 'Split messages': i })), ['Buttons']);
});

test('angekommen ist nur, was eine message_id bekam; die Notiz folgt nur dann', () => {
  const sent = (json) => expr(send.nodes.find((n) => n.name === 'Sent').parameters.assignments.assignments.find((a) => a.name === 'sent').value, json);
  assert.equal(sent({ result: { message_id: 5 } }), true);
  assert.equal(sent({ statusCode: 200, body: { ok: true, result: { message_id: 6 } } }), true);
  assert.equal(sent({ error: 'Forbidden' }), false);
  assert.equal(sent({ statusCode: 502, body: { ok: false } }), false);
  const [withNote] = split([{ chat_id: '7601', text: 'x', buttons: [], note: { agent: 'agent.finance_advisor', msg: { key: 'k' } } }]);
  const at = (ok, m) => targets(send, 'Note?', ifOut(send, 'Note?', { sent: ok }, { 'Split messages': m }));
  assert.deepEqual(at(true, withNote), ['Note turn']);
  assert.deepEqual(at(false, withNote), ['Result']);
  assert.deepEqual(at(true, split([{ chat_id: '7601', text: 'x', buttons: [] }])[0]), ['Result']);
});

const people = (r) => new Function('$input', code(morning, 'Split people'))({ first: () => ({ json: { r: JSON.stringify(r) } }) }).map((i) => i.json);
const L = [{ source: 'morning', key: 'nora:20310305' }];

test('Morgen-Ablauf: je Person ein Aufruf mit genau ihrer Nachricht; eine einzelne Frage nimmt den Frage-Weg', () => {
  const p = people({ ok: true, items: [{ person_id: 'nora', chat_id: '7601', message: { text: 'Hallo', buttons: [] }, latches: L }, { person_id: 'lars', chat_id: '7602', prompt_id: '12', latches: L }], errors: [] });
  assert.deepEqual(JSON.parse(p[0].messages), [{ chat_id: '7601', text: 'Hallo', buttons: [] }]);
  assert.deepEqual(targets(morning, 'Question?', ifOut(morning, 'Question?', p[0])), ['Plan step?']);
  assert.deepEqual(targets(morning, 'Plan step?', ifOut(morning, 'Plan step?', p[0])), ['Send message']);
  assert.deepEqual(targets(morning, 'Plan step?', ifOut(morning, 'Plan step?', { ...p[0], rollout_agent: 'agent.finance_advisor' })), ['Send plan step']);
  assert.deepEqual(targets(morning, 'Question?', ifOut(morning, 'Question?', p[1])), ['Recall question']);
  for (const n of ['Send message', 'Send question']) assert.equal(morning.nodes.find((x) => x.name === n).parameters.mode, 'each');
});

test('Morgen-Ablauf: gemeldet wird „angekommen“ nur fuer die richtige Frage', () => {
  const q = morning.nodes.find((n) => n.name === 'Settle').parameters.options.queryReplacement;
  const m = /"?sent"?\s*:\s*(\(.*?\)\))/.exec(q);
  assert.ok(m, q);
  const at = (json, prompt_id) => expr(m[1], json, { 'Split people': { prompt_id, latches: L } });
  assert.equal(at({ sent: true }, ''), true);
  assert.equal(at({ sent: false }, ''), false);
  assert.equal(at({ error: 'x' }, ''), false);
  assert.equal(at({ sent: true, prompt_id: '12' }, '12'), true);
  assert.equal(at({ sent: true, prompt_id: '13' }, '12'), false);
});

test('Morgen-Ablauf: eine kaputte Quelle laesst den Lauf scheitern, aber erst nach dem Senden', () => {
  const report = (r) => new Function('$input', code(morning, 'Report broken sources'))({ first: () => ({ json: { r: JSON.stringify(r) } }) });
  assert.deepEqual(report({ items: [], errors: [] }), []);
  assert.throws(() => report({ items: [], errors: ['finance.fn_morning_due: x'] }), /finance\.fn_morning_due/);
  const y = (name) => morning.nodes.find((n) => n.name === name).position[1];
  assert.ok(y('Report broken sources') > y('Split people'), 'n8n arbeitet Aeste von oben nach unten ab');
});
