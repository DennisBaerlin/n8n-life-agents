// Wege im gebauten Orchestrator (agent.orchestrator.main_route): welcher Knoten nach einer Weiche laeuft. Geprueft wird der
// ausgelieferte Graph samt seinen Bedingungen; Nachrichten und Ergebnisse sind erfunden. Den Weg durch n8n selbst pruefen die
// Faelle in tests/agent/core/real_ingress_cases*.json.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';

const dir = new URL('../../packages/core/workflows/', import.meta.url);
const wf = JSON.parse(readFileSync(new URL(readdirSync(dir).find((f) => f.endsWith('-agent.orchestrator.main_route.json')), dir), 'utf8'));
const node = (name) => wf.nodes.find((n) => n.name === name);
const targets = (name, out) => ((((wf.connections[name] || {}).main || [])[out]) || []).map((t) => t.node);
// n8n wertet ein fehlendes Zwischenfeld (message.audio.file_id ohne audio) als undefined, nicht als Fehler.
const expr = (value, data) => {
  const run = new Function('$', '$json', `return (${String(value).replace(/^=\{\{/, '').replace(/\}\}$/, '')})`);
  try {
    return run((name) => ({ item: { json: data[name] || {} }, first: () => ({ json: data[name] || {} }) }), {});
  } catch (e) { if (e instanceof TypeError) return undefined; throw e; }
};
const ifOut = (name, data) => (expr(node(name).parameters.conditions.conditions[0].leftValue, data) === true ? 0 : 1);
const switchOut = (name, data) => {
  const rules = node(name).parameters.rules.values;
  const i = rules.findIndex((r) => expr(r.conditions.conditions[0].leftValue, data) !== undefined);
  return i < 0 ? rules.length : i;   // Auffang-Ausgang liegt hinter den Regeln
};

const claim = (result) => {
  const data = { 'Run claim pairing': { result } };
  let next = targets('Claim staged?', ifOut('Claim staged?', data));
  while (next.length === 1 && node(next[0]).type === 'n8n-nodes-base.if') next = targets(next[0], ifOut(next[0], data));
  return next;
};

test('Einladung: erster Tipp fragt den Owner und sagt der Person, dass sie wartet', () => {
  assert.ok(claim({ staged: true, id: 1 }).includes('Notify owner invite'));
});
test('Einladung: zweiter Tipp auf denselben Link sagt wieder "wartet", keine Ablehnung', () => {
  assert.deepEqual(claim({ ok: false, staged: false, pending: true, person_id: 'nora', member_chat_id: '7601' }), ['Reply member waiting']);
});
test('Kein Einladungs-Code: weiter zum Verbinden der Hauptperson', () => {
  assert.deepEqual(claim({ ok: false, staged: false }), ['Resolve pairing target']);
});

const typePath = (message) => {
  const data = { 'Trigger normalize': { message } };
  let next = targets('Which type of message', switchOut('Which type of message', data));
  while (next.length === 1 && node(next[0]).type === 'n8n-nodes-base.if') next = targets(next[0], ifOut(next[0], data));
  return next;
};
const file = { file_id: 'x' };
for (const [name, message] of Object.entries({
  Video: { video: file }, 'Video-Notiz': { video_note: file }, Standort: { location: { latitude: 1, longitude: 2 } },
  Ort: { venue: { title: 'Beispiel' }, location: { latitude: 1, longitude: 2 } }, Kontakt: { contact: { phone_number: '1', first_name: 'A' } },
})) test(`${name}: feste Antwort statt Stille`, () => assert.deepEqual(typePath(message), ['Reply unsupported type']));
for (const [name, message] of Object.entries({
  Sticker: { sticker: file }, Umfrage: { poll: { id: '1' } }, Wuerfel: { dice: { value: 3 } }, Story: { story: { id: 1 } }, Leer: {},
})) test(`${name}: bleibt still`, () => assert.deepEqual(typePath(message), []));
test('Text geht weiter zu den Befehlen', () => assert.deepEqual(typePath({ text: 'Hallo' }), ['Command router']));

test('Knopf-Quittung: eine zu alte Quittung (Telegram 400) stoppt keinen Lauf', () => {
  const answers = wf.nodes.filter((n) => n.type === 'n8n-nodes-base.telegram' && n.parameters.resource === 'callback');
  assert.ok(answers.length >= 10);
  assert.deepEqual(answers.filter((n) => n.onError !== 'continueRegularOutput').map((n) => n.name), []);
});
