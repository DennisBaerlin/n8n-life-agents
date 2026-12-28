// Das Urteil über zwei Spur-Dateien, aufgerufen wie im Vergleichs-Lauf: als eigener Prozess, gelesen werden Ausgabe und Exit-Code.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';

// Ein Durchgang, wie der Treiber ihn ablegt. Beginn wie von psql, Zeilen unsortiert.
const pass = (side: 'n8n' | 'kern', hour = 10): any => ({
  startedAt: `2026-12-02 ${hour}:00:00.123456+00`, side,
  model: [{ model: 'claude-test', system: 'Regeln', messages: [{ role: 'user', content: 'Merk dir die Stelle.' }], tools: [{ name: 'tool_a', input_schema: { type: 'object' } }, { name: 'tool_b', input_schema: { type: 'object' } }] }],
  telegram: [{ t: `2026-12-02T${hour}:00:00Z`, method: '__start' }, { t: `2026-12-02T${hour}:00:02Z`, method: 'sendMessage', query: '', body: { chat_id: '880055071', text: 'Firma: Beispiel GmbH' }, result_message_id: 100 + hour }],
  calls: [], returned: [{ output: 'Gemerkt.' }],
  tables: { 'agent.hitl_cards': [{ execution_id: side === 'n8n' ? '4711' : 'kern-1', resume_url: `http://${side}` }],
    'career.job_matches': [{ title: 'Töpferin', created_at: `2026-12-02T${hour}:00:03+00:00` }, { title: 'Glaserin', created_at: `2026-12-02T${hour}:00:01+00:00` }] },
});
type Change = (right: any, left: any) => void;
function report(right: string, change: Change | string, ...flags: string[]) {
  const dir = mkdtempSync(join(tmpdir(), 'twin-'));
  const [a, b] = [pass('n8n'), pass(right === 'k' ? 'kern' : 'n8n', 12)];
  b.tables['career.job_matches'].reverse();
  if (typeof change !== 'string') change(b, a);
  writeFileSync(join(dir, 'twin_cc06_a.out'), `\uFEFF${JSON.stringify(a)}`);
  if (change !== 'fehlt') writeFileSync(join(dir, `twin_cc06_${right}.out`), typeof change === 'string' ? change : JSON.stringify(b));
  const { status, stdout, stderr } = spawnSync(process.execPath, [join(import.meta.dirname, 'twin_report.ts'), dir, 'cc06', 'a', right, ...flags], { encoding: 'utf8' });
  assert.equal(stderr, '');
  return { code: status, lines: stdout.trimEnd().split('\n') };
}
const company: Change = (r) => { r.telegram[1].body.text = 'Firma: Muster GmbH'; r.tables['career.job_matches'][0].title = 'Weberin'; };
const second: Change = (r) => { r.telegram.push({ ...r.telegram[1], result_message_id: 900 }); };

test('Gleich ist grün, jeder Unterschied rot; Unbrauchbares ist nie „gleich“', () => {
  const rows: [title: string, right: string, change: Change | string, flags: string[], code: number, says: RegExp][] = [
    ['gleich', 'k', () => {}, ['--needs-model'], 0, /^GRÜN cc06 \(a gegen k\): gleich$/],
    ['andere Karte und Zeile', 'k', company, [], 1, /^ROT cc06 \(a gegen k\): 2 Unterschiede an 2 Orten$/],
    ['Karte nach dem Tipp mit Schutzzeichen von n8n', 'k', (r, l) => { for (const [t, text] of [[l, 'a\\_b'], [r, 'a_b']]) t.telegram.push({ method: 'editMessageText', body: { text, parse_mode: 'HTML' } }); }, [], 0, /^GRÜN/],
    ['Prüfsumme des Bilds', 'k', (r, l) => { l.telegram[1].doc_sha = 'aa'; r.telegram[1].doc_sha = 'bb'; }, [], 1, /^ROT .* 1 Unterschied an 1 Ort$/],
    ['Eich-Lauf: Lauf-Kennung, Weck-Adresse und Eingangs-Nummer', 'b', (r, l) => { r.tables['agent.hitl_cards'][0] = { execution_id: '4712', resume_url: 'http://anders' }; for (const [x, n] of [[l, 1], [r, 2]]) x.tables['agent.ingress_buffer'] = [{ update_id: n }]; }, ['--calibration'], 0, /^GRÜN/],
    ['Eich-Lauf kennt keine anderen Ausnahmen', 'b', (r) => { r.tables['agent.runs'] = [{ state: 'done' }]; }, ['--calibration'], 1, /^ROT/],
    ['dieselbe Ausnahme ohne Eich-Lauf', 'b', (r) => { r.tables['agent.runs'] = [{ state: 'done' }]; }, [], 0, /^GRÜN/],

    ['ohne Anfrage ans Modell', 'k', (r, l) => { r.model = []; l.model = []; }, ['--needs-model'], 1, /^ROT .*: ohne Anfrage ans Modell: a, k$/],
    ['ohne Anfrage ans Modell, nicht verlangt', 'k', (r, l) => { r.model = []; l.model = []; }, [], 0, /^GRÜN/],

    ['eingebauter Fehler gefunden', 'r1', company, ['--calibration', '--expect-red', 'telegram,tables/career.job_matches'], 0, /^GRÜN .*: eingebauter Fehler gefunden, 2 Unterschiede an 2 Orten$/],
    ['eingebauter Fehler nur an einem Ort', 'r1', (r) => { r.telegram[1].body.text = 'x'; }, ['--expect-red', 'telegram,tables/career.job_matches'], 1, /^ROT .*: eingebauter Fehler nicht gefunden in tables\/career\.job_matches, 1 Unterschied an 1 Ort$/],
    ['kein Unterschied', 'r1', () => {}, ['--expect-red', 'telegram'], 1, /^ROT .*nicht gefunden in telegram, gleich$/],
    ['nur der Anfang eines Namens', 'r1', company, ['--expect-red', 'tables/career.job'], 1, /^ROT .*nicht gefunden in tables\/career\.job,/],
    ['genau eine Nachricht mehr', 'r3', second, ['--expect-red', 'telegram=1'], 0, /^GRÜN/],
    ['zwei Nachrichten mehr', 'r3', (r, l) => { second(r, l); second(r, l); }, ['--expect-red', 'telegram=1'], 1, /^ROT .*nicht gefunden in telegram=1,/],
    ['Fehler gefunden, aber ohne Anfrage ans Modell', 'r1', (r, l) => { company(r, l); r.model = []; }, ['--expect-red', 'telegram', '--needs-model'], 1, /^ROT .*: ohne Anfrage ans Modell: r1$/],

    ['Datei fehlt', 'k', 'fehlt', [], 2, /^ROT .*: twin_cc06_k\.out fehlt$/],
    ['Datei leer', 'k', ' \n', [], 2, /^ROT .*: twin_cc06_k\.out ist leer$/],
    ['kein JSON', 'k', '{"model": [', [], 2, /^ROT .*: twin_cc06_k\.out ist kein JSON$/],
    ['kein Objekt', 'k', 'null', [], 2, /^ROT .*: twin_cc06_k\.out: startedAt/],
    ['Beginn unlesbar', 'k', (r) => { r.startedAt = 'heute'; }, [], 2, /startedAt/],
    ['Teil fehlt', 'k', (r) => { delete r.calls; }, [], 2, /calls/],
    // PowerShell macht aus einer Liste mit einem Eintrag leicht den Eintrag selbst.
    ['Tabelle ist keine Liste', 'k', (r) => { r.tables['agent.hitl_cards'] = r.tables['agent.hitl_cards'][0]; }, [], 2, /tables\/agent\.hitl_cards/],
    ['Anfrage ist kein Objekt', 'k', (r) => { r.model = ['{"model": ']; }, [], 2, /model/],
    ['keine Tabelle', 'k', (r) => { r.tables = {}; }, [], 2, /tables/],
    ['Durchgang der falschen Seite', 'k', (r) => { r.side = 'n8n'; }, [], 2, /side/],
    ['unbekannte Angabe', 'k', () => {}, ['--expect-rot', 'telegram'], 2, /^Aufruf: /],
    ['leerer Ort', 'k', company, ['--expect-red', ''], 2, /^Aufruf: /],
  ];
  const wrong = rows.flatMap(([title, right, change, flags, code, says]) => {
    const got = report(right, change, ...flags);
    return got.code === code && says.test(got.lines[0]!) ? [] : [`${title}: ${got.code} ${got.lines[0]}`];
  });
  assert.deepEqual(wrong, []);
});

test('Höchstens 20 Orte mit beiden Werten, lange Texte ab der Abweichung; der Rest nur mit Namen', () => {
  const { lines } = report('k', (r, l) => {
    for (const t of [r, l]) t.model[0].messages[0].content = `${'Wort '.repeat(200)}${t === r ? 'neu' : 'alt'}${' Ende'.repeat(200)}`;
    for (const t of r.model[0].tools) t.input_schema.title = 'x';
    for (let i = 0; i < 20; i++) r.tables[`agent.t${10 + i}`] = [{ id: i }];
  });
  const shown = lines.filter((line) => line.startsWith('  '));
  assert.equal(shown.length, 21, lines.join('\n'));
  assert.match(shown[0]!, /^ {2}1× model\/\*\/messages\/\*\/content\/\*\/text: links "?….{0,40}alt Ende.*…, rechts "?….{0,40}neu Ende.*…$/);
  assert.equal(shown[1], '  2× model/*/tools/*/input_schema/title, zuerst model/0/tools/tool_a/input_schema/title: links fehlt, rechts "x"');
  assert.match(shown[20]!, /^ {2}und 2 weitere Orte: tables\/agent\.t28, tables\/agent\.t29$/);
  assert.ok(lines.every((line) => line.length < 700), 'jede Zeile bleibt lesbar');
});
