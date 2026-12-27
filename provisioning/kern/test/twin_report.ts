// Urteil über zwei Durchgänge eines Falls. Läuft im Abbild des Kerns ohne installierte Module; bindet darum nur twin_compare.ts und Typen ein.
//   node twin_report.ts <Ordner> <Fall> <links> <rechts> [--calibration] [--expect-red <Ort>[=<Anzahl>],...] [--needs-model]
// Je Durchgang (a, b = n8n, k = Kern, r1 bis r3 = n8n mit eingebautem Fehler) eine Datei twin_<Fall>_<Durchgang>.out, ein JSON-Objekt:
//   startedAt   Zeitpunkt mit Zeitzone, auch in der Schreibweise von psql
//   side        "n8n" oder "kern"; passt sie nicht zum Durchgang, ist die Datei unbrauchbar
//   model       ganze Anfragen ans Modell, als Objekte
//   telegram, calls   rohe Protokoll-Zeilen der Telegram- und der Paperless-Attrappe
//   tables      { "schema.tabelle": [Zeilen, unsortiert] }, auch eine einzelne Zeile als Liste
//   returned    [Rückgabe]
// --calibration  n8n gegen n8n: erlaubt sind nur Lauf-Kennung und Weck-Adresse
// --expect-red   an oder unter jedem Ort muss ein Unterschied stehen, mit =<Anzahl> genau so viele; weitere sind erlaubt
// --needs-model  jeder Durchgang braucht mindestens eine Anfrage ans Modell
// Exit: 0 = wie erwartet; 1 = nicht; 2 = Datei fehlt, ist leer, kein JSON oder unvollständig, oder der Aufruf ist falsch.
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { parseArgs } from 'node:util';
import type { Json, JsonObject } from '../src/types.ts';
import { ALLOWED, compareTraces, ordered, places } from './twin_compare.ts';
import type { Difference, Trace } from './twin_compare.ts';

const MAX_PLACES = 20;
const WIDTH = 160;

const isObject = (v: unknown): v is JsonObject => typeof v === 'object' && v !== null && !Array.isArray(v);
const isRows = (v: unknown): v is JsonObject[] => Array.isArray(v) && v.every(isObject);

function load(dir: string, name: string, pass: string): Trace {
  const file = `twin_${name}_${pass}.out`;
  let text: string;
  try { text = readFileSync(join(dir, file), 'utf8').replace(/^\uFEFF/, ''); } catch { throw new Error(`${file} fehlt`); }
  if (!text.trim()) throw new Error(`${file} ist leer`);
  let raw: unknown;
  try { raw = JSON.parse(text); } catch { throw new Error(`${file} ist kein JSON`); }
  const need = (ok: boolean, part: string): void => { if (!ok) throw new Error(`${file}: ${part} fehlt oder hat die falsche Form`); };
  const t = (isObject(raw) ? raw : {}) as Record<string, unknown>;
  need(typeof t.startedAt === 'string' && !Number.isNaN(Date.parse(t.startedAt)), 'startedAt');
  need(t.side === (pass === 'k' ? 'kern' : 'n8n'), 'side');
  for (const part of ['model', 'telegram', 'calls']) need(isRows(t[part]), part);
  need(Array.isArray(t.returned), 'returned');
  need(isObject(t.tables) && Object.keys(t.tables).length > 0, 'tables');
  const tables = t.tables as Trace['tables'];
  for (const [table, rows] of Object.entries(tables)) need(isRows(rows), `tables/${table}`);
  return {
    startedAt: t.startedAt as string, side: t.side as Trace['side'], model: t.model as JsonObject[], calls: t.calls as JsonObject[], returned: t.returned as Json[], pictures: [],
    // Wie tgCalls() in helpers.ts; die Prüfsumme steht für das Bild.
    telegram: (t.telegram as JsonObject[]).filter((l) => l.method !== '__start').map(({ method, query, body, result_message_id, doc_sha }) =>
      ({ method, body, ...(query ? { query } : {}), ...(result_message_id ? { messageId: result_message_id } : {}), ...(doc_sha ? { doc_sha } : {}) })) as unknown as Trace['telegram'],
    tables: Object.fromEntries(Object.entries(tables).map(([table, rows]) => [table, ordered(table, rows)])),
  };
}

// Lange Texte sind oft nur in der Mitte verschieden: gezeigt wird ab kurz vor der ersten Abweichung.
function values({ left, right }: Difference): string {
  const [a, b] = [left, right].map((v) => JSON.stringify(v) ?? '');
  let i = 0;
  while (i < a!.length && a![i] === b![i]) i++;
  const from = i < WIDTH / 2 ? 0 : i - 20;
  const cut = (s: string): string => (s ? `${from ? '…' : ''}${s.slice(from, from + WIDTH)}${s.length > from + WIDTH ? '…' : ''}` : 'fehlt');
  return `links ${cut(a!)}, rechts ${cut(b!)}`;
}
const many = (n: number, one: string, more: string): string => `${n} ${n === 1 ? one : more}`;

function report(argv: string[]): { code: 0 | 1 | 2; lines: string[] } {
  let args;
  try {
    args = parseArgs({ args: argv, allowPositionals: true, options: { calibration: { type: 'boolean' }, 'expect-red': { type: 'string' }, 'needs-model': { type: 'boolean' } } });
  } catch { /* unten */ }
  const [dir, name, left, right, ...rest] = args?.positionals ?? [];
  const wanted = args?.values['expect-red']?.split(',').map((item) => /^([^=]+)(?:=(\d+))?$/.exec(item));
  if (!args || !dir || !name || !left || !right || rest.length || wanted?.includes(null)) {
    return { code: 2, lines: ['Aufruf: node twin_report.ts <Ordner> <Fall> <links> <rechts> [--calibration] [--expect-red <Ort>[=<Anzahl>],...] [--needs-model]'] };
  }
  const verdict = (ok: boolean, text: string): string => `${ok ? 'GRÜN' : 'ROT'} ${name} (${left} gegen ${right}): ${text}`;
  let traces: [Trace, Trace];
  try { traces = [load(dir, name, left), load(dir, name, right)]; } catch (err) { return { code: 2, lines: [verdict(false, (err as Error).message)] }; }

  const { differences, unused } = compareTraces(...traces, args.values.calibration ? ALLOWED.filter((r) => /\/(execution_id|resume_url)$/.test(r.at)) : ALLOWED);
  const found = places(differences);
  const silent = args.values['needs-model'] ? [left, right].filter((_, i) => !traces[i]!.model.length) : [];
  const missed = (wanted ?? []).filter((w) => {
    const hits = differences.filter(({ at }) => at === w![1] || at.startsWith(`${w![1]}/`)).length;
    return w![2] === undefined ? hits === 0 : hits !== Number(w![2]);
  }).map((w) => w![0]);
  const ok = !silent.length && (wanted ? !missed.length : !differences.length);

  const total = differences.length ? `${many(differences.length, 'Unterschied', 'Unterschiede')} an ${many(found.length, 'Ort', 'Orten')}` : 'gleich';
  const text = silent.length ? `ohne Anfrage ans Modell: ${silent.join(', ')}`
    : wanted ? `eingebauter Fehler ${missed.length ? `nicht gefunden in ${missed.join(', ')}` : 'gefunden'}, ${total}` : total;
  const more = found.slice(MAX_PLACES);
  return { code: ok ? 0 : 1, lines: [verdict(ok, text),
    ...found.slice(0, MAX_PLACES).map((p) => `  ${p.count}× ${p.at}${p.count > 1 ? `, zuerst ${p.first.at}` : ''}: ${values(p.first)}`),
    ...(more.length ? [`  und ${many(more.length, 'weiterer Ort', 'weitere Orte')}: ${more.map((p) => p.at).join(', ')}`] : []),
    ...(unused.length ? [`  nie genutzte Erlaubnis: ${unused.map((r) => r.at).join(', ')}`] : [])] };
}

if (import.meta.main) {
  const { code, lines } = report(process.argv.slice(2));
  console.log(lines.join('\n'));
  process.exitCode = code;
}
