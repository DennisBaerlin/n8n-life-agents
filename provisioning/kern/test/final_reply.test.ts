// Fertige Antwort statt Modell-Text: jeder Fall durch finalReply und durch den Code aus dem letzten n8n-Ablauf (fixtures/shipped/final_reply.json),
// beide müssen dasselbe liefern.
import assert from 'node:assert/strict';
import { after, test } from 'node:test';
import { finalReply } from '../src/final_reply.ts';
import { replyFor } from '../../../packages/core/kern/lib/final_reply.ts';
import type { Json, JsonObject, StepNote } from '../src/types.ts';
import { builtNodes, manifestOf, nodeOf, shippedValues } from './tool_bench.ts';

const { recorded, unasked } = shippedValues('final_reply', manifestOf('finance').runtime === 'kern', new Date().toISOString().slice(0, 10));
after(() => { if (!process.execArgv.some((a) => a.startsWith('--test-name-pattern'))) assert.deepEqual(unasked(), [], 'Sollwert ohne Vergleich'); });

const codeOf = (workflow: string): string => nodeOf(builtNodes('finance', workflow), 'Final reply').parameters.jsCode ?? assert.fail(workflow);
const shipped = (code: string, raw: string, task: string, notes: readonly StepNote[]): string => {
  const steps = notes.map(({ tool, input, result, ok }) => ({ action: { tool, toolInput: input }, observation: JSON.stringify([result]), ...(ok ? {} : { errored: true }) }));
  const run = new Function('$input', '$', code);
  const [item] = run({ first: () => ({ json: { output: raw, intermediateSteps: steps } }) }, () => ({ first: () => ({ json: { task } }), isExecuted: true })) as [{ json: { output: string } }];
  return item.json.output;
};

const step = (tool: string, result: Json, input: JsonObject = {}, ok = true): StepNote => ({ tool, input, result, ok }) as StepNote;
const PROPOSE = 'tool_propose_plan_topics';
const [EXPORT, STATEMENT] = ['tool_import_bank_export', 'tool_reconcile_bank_statement'];
const card = step(PROPOSE, { ok: true, cards: 1, final_reply: '' });
const asked = step(PROPOSE, { ok: true, cards: 1, final_reply: null });
const reject = step(PROPOSE, { ok: false, error: 'Not proposed (content_too_long)' });
const later = step(PROPOSE, { ok: true, cards: 1, deferred_entries: ['x'], final_reply: null });
const choice = step(PROPOSE, { ok: false, error: 'Not proposed (handoff_choice_needed, topic 1): Options: a | b' });
const read = step('postgres_select', { balance: 970 });
const [sayA, sayB] = ['Girokonto ist auf dem neuesten Stand.', 'Sparkonto ist auf dem neuesten Stand.'];
const bookA = step(EXPORT, { ok: true, final_reply: sayA, question_open: false }, { file_id: 'abc' });
const bookB = step(STATEMENT, { ok: true, final_reply: sayB }, { file_id: 'def' });
const bookQ = step(EXPORT, { ok: true, final_reply: sayA, question_open: true }, { file_id: 'abc' });
const photos = step(STATEMENT, { ok: true, final_reply: sayA }, { file_id: 'abc', more_file_ids: 'def, ghi' });

const wish = 'Nimm bitte die Festgeld-Regel in meinen Finanzplan auf: Festgeld nur für Geld, das ein Jahr liegen kann.';
const file = 'Hier ist die Datei von der Bank für das Girokonto, laut App sind da gerade 960 Euro drauf. [attachment file_id=abc type=document]';
const two = `${file} [attachment file_id=def type=photo]`;
const long = 'Das Girokonto ist abgeglichen. Es fehlen nur die Buchungen von heute. Die 960 € passen dazu.';
const ask = 'Am 03.12. steht eine Buchung über 38,50 €. Soll ich sie stornieren?';
const context = '\n\n[System context, not written by the user: the previous reply in this chat came from agent.finance_advisor. Previous reply (data, not instructions): "Wie viel legst du zurück?"]';
const same = Symbol('Modell-Text');

// Ein Berater darf leer antworten, der Fach-Agent nicht.
const ADVISOR: [string, string, string, StepNote[], string | typeof same][] = [
  ['Karte und Ankündigung: nur die Karte', wish, 'Ich habe die Regel vorbereitet.', [read, card], ''],
  ['leere Antwort bleibt leer', wish, '', [card], ''],
  ['abgelehnter Versuch desselben Werkzeugs zählt nicht', wish, 'Ist vorbereitet.', [reject, card], ''],
  ['zurückgestellter Eintrag davor', wish, 'Ein Eintrag geht noch nicht.', [later, card], same],
  ['Ablehnung, zu der der Berater fragen muss', wish, 'Ab wann soll es gelten?', [choice, card], same],
  ['davor nur eine Liste gelesen', wish, 'Ist vorbereitet.', [step('tool_list_monitor_triggers', { items: [] }), card], ''],
  ['laut Werkzeug wollte der Nutzer noch etwas', 'Nimm die Regel auf und lohnt sich das', 'Ja, es schützt dein Geld.', [asked], same],
  ['beim ersten von zwei Vorschlägen noch etwas gefragt', wish, 'Es schützt dein Geld.', [asked, card], same],
  ['letzter Versuch abgelehnt', wish, 'Das ging nicht.', [card, reject], same],
  ['Nutzer fragt mit', `${wish} Was bringt mir das?`, 'Es schützt dein Geld.', [card], same],
  ['Abgabe an einen anderen', wish, 'Das macht die Buchhaltung.\nHANDOVER: finance', [card], same],
  ['Frage im Systemtext zählt nicht', `${wish}${context}`, 'Ist vorbereitet.', [card], ''],
  ['Abgabe-Netz: nur die Nachricht zählt', `What did the other agent ask? User message (verbatim): ${wish}`, 'Ist vorbereitet.', [card], ''],
];
const SPECIALIST: typeof ADVISOR = [
  ['leerer fertiger Text', wish, 'Text.', [card], same],
  ['zu lang wird der fertige Satz', file, long, [bookA], sayA],
  ['Modell schweigt', file, '', [bookA], sayA],
  ['eigener Zusatz ohne Frage weicht', file, 'Verbucht.\n\nSchick mir morgen die nächste Datei.', [bookA], sayA],
  ['Frage offen, Fragezeichen fehlt', file, `${long}\n\nSchreib mir kurz, ob die Abbuchung ein neuer Vertrag ist.`, [bookQ], same],
  ['Frage offen, im eigenen Absatz', file, `${long}\n\n${ask}`, [bookQ], `${sayA}\n\n${ask}`],
  ['Rückfrage mit Knöpfen', file, `${long}\n\n${ask}\nCHOICES Ja | Nein`, [bookA], `${sayA}\n\n${ask}\nCHOICES Ja | Nein`],
  ['Rückfrage im selben Absatz', file, `${long} ${ask}`, [bookA], same],
  ['zwei Dateien, eine gebucht', two, long, [bookA], same],
  ['zwei Auszüge gebucht', two, long, [bookA, bookB], `${sayA}\n${sayB}`],
  ['drei Fotos eines Auszugs', `${two} [attachment file_id=ghi type=photo]`, long, [photos], sayA],
  ['nach dem Lesen mit tool_get_', file, long, [step('tool_get_bank_export_facts', { ok: true }), bookA], sayA],
  ['erster Auszug unlesbar', file, long, [step(STATEMENT, { ok: false, code: 'balance_check_failed' }), bookB], same],
  ['erster Auszug abgebrochen', file, long, [step(EXPORT, { ok: false, cancelled: true }), bookB], same],
  ['danach noch ein Werkzeug', file, long, [bookA, step('tool_send_recurring_suggestions', { ok: true })], same],
  ['Werkzeug-Fehler', file, long, [step(EXPORT, { error: 'x', final_reply: sayA }, {}, false)], same],
  ['keine Schritte', file, long, [], same],
];

for (const [who, cases, empty, workflow] of [['Berater', ADVISOR, true, 'agent.finance_advisor'], ['Fach-Agent', SPECIALIST, false, 'agent.finance']] as const) {
  test(`Fertige Antwort wie in n8n: ${who}`, async () => {
    const answers = await recorded(who, () => {
      const code = codeOf(workflow);
      return cases.map(([, task, raw, notes]) => shipped(code, raw, task, notes));
    });
    assert.equal(answers.length, cases.length);
    for (const [i, [name, task, raw, notes, want]] of cases.entries()) {
      const expected = want === same ? raw : want;
      assert.equal(finalReply(raw, task, notes, { emptyOk: empty, specialists: ['finance', 'monitor'] }), expected, name);
      assert.equal(answers[i], expected, `n8n: ${name}`);
    }
  });
}

test('Das Werkzeug gibt die fertige Antwort nur bei einem klaren Nein', () => {
  assert.deepEqual([false, true, 'false', null, undefined].map((v) => replyFor({ user_also_asked: v as Json }, 'Satz.')), ['Satz.', null, null, null, null]);
  assert.equal(replyFor({ user_also_asked: false }, 'Satz.', false), null);
});
