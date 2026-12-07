// Knopf-Ausgang ('Build mark' im gebauten core.sub_mark_tapped): was nach einem Tipp an der alten Nachricht steht.
// Geprueft wird der ausgelieferte Code, nicht die Build-Quelle; die Telegram-Nachricht ist erfunden.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';

const ROOT = path.resolve(import.meta.dirname, '..', '..');
const WF = path.join(ROOT, 'packages', 'core', 'workflows');
const wf = JSON.parse(fs.readFileSync(path.join(WF, fs.readdirSync(WF).find((f) => f.endsWith('-core.sub_mark_tapped.json'))), 'utf8'));
const code = wf.nodes.find((n) => n.name === 'Build mark').parameters.jsCode;
const kb = { inline_keyboard: [[{ text: 'Ja, Betrag ändern', callback_data: 'q:7:take' }], [{ text: 'Als Text zeigen', callback_data: 'q:7:text' }]] };
const photo = { message_id: 41, chat: { id: 7601 }, caption: 'Beispiel-Fitness ist teurer geworden. Soll ich den Betrag ändern?', reply_markup: kb };
const text = { message_id: 42, chat: { id: 7601 }, text: 'Soll ich den Betrag ändern?', reply_markup: kb };
const mark = (message, append, mode) => {
  const nodes = { Start: { message_json: JSON.stringify(message), data: 'q:7:text', append, mode }, 'Tap line': { r: { line: '' } } };
  return new Function('$', code)((name) => ({ first: () => ({ json: nodes[name] }) })).json;
};
const LINE = 'Als Text gezeigt, unten im Chat. Dort kannst du antworten.';

test('replace am Foto: nur die Zeile, die Frage verschwindet aus der Bildunterschrift', () => {
  const r = mark(photo, LINE, 'replace');
  assert.equal(r.kind, 'caption');
  assert.equal(r.due, true);
  assert.equal(r.html, LINE);
});

test('choice am Foto: Bildunterschrift bleibt, Zeile darunter', () => {
  const r = mark(photo, LINE, 'choice');
  assert.ok(r.html.startsWith('Beispiel-Fitness ist teurer geworden.'));
  assert.ok(r.html.endsWith('\n\n' + LINE));
});

test('replace an einer Text-Nachricht wirkt wie choice', () => {
  const r = mark(text, LINE, 'replace');
  assert.equal(r.kind, 'text');
  assert.ok(r.html.startsWith('Soll ich den Betrag ändern?'));
  assert.ok(r.html.endsWith('\n\n' + LINE));
});

test('replace ohne Zeile ersetzt nichts', () => {
  const r = mark(photo, '', 'replace');
  assert.ok(r.html.startsWith('Beispiel-Fitness ist teurer geworden.'));
});
