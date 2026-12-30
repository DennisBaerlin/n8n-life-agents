// Abdeckung und Bau-Regeln: Was ein Paket im Kern hat, steht in seinem Manifest, die Regeln R1, R4, R6 und R8 halten, kein Agent lässt das
// Modell rechnen, die Werkzeuge eines umgezogenen Agenten bleiben unter ihrer Decke, und der Quelltext liest und sendet nur auf sichere Weise.
// Jede Prüfung steht hier neben einem Gegenbeispiel, an dem sie rot wird.
import assert from 'node:assert/strict';
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { dirname, join, relative, resolve, sep } from 'node:path';
import { test } from 'node:test';
import { toolSchema } from '../src/check_input.ts';
import { manifestView } from '../src/ingress/manifest_view.ts';
import { routerAgent } from '../src/ingress/router.ts';
import { loadRegistry } from '../src/loader.ts';
import type { Fields, LoadedAgent, ReadContext, Registry, ToolSchema } from '../src/types.ts';
import { FIXTURE_PACKAGES, REPO } from './helpers.ts';
import { once, packagesIn } from './tool_bench.ts';

const PACKAGES = join(REPO, 'packages');
const KERN_SRC = join(REPO, 'provisioning', 'kern', 'src');
const TYPES = join(KERN_SRC, 'types.ts');
const CORE_LIB = join(PACKAGES, 'core', 'kern', 'lib') + sep;

interface Source { path: string; text: string }
interface Provides { agents?: (string | { name: string; audience?: string })[]; tools?: string[]; crons?: string[]; services?: Record<string, string | { permission?: string }> }
interface KernPackage { name: string; dir: string; provides: Provides; sources: Source[]; locales: Record<string, Record<string, string>> }

function sources(dir: string, ending = '.ts'): Source[] {
  return readdirSync(dir, { recursive: true, encoding: 'utf8' }).filter((f) => f.endsWith(ending)).sort()
    .map((f) => ({ path: join(dir, f), text: readFileSync(join(dir, f), 'utf8') }));
}

function locales(dir: string): Record<string, Record<string, string>> {
  return Object.fromEntries((existsSync(dir) ? readdirSync(dir) : []).filter((f) => f.endsWith('.json'))
    .map((f) => [f.slice(0, -5), JSON.parse(readFileSync(join(dir, f), 'utf8')) as Record<string, string>]));
}

function kernPackages(root: string): KernPackage[] {
  return readdirSync(root).filter((name) => existsSync(join(root, name, 'kern'))).sort().map((name) => {
    const dir = join(root, name);
    const manifest = JSON.parse(readFileSync(join(dir, 'manifest.json'), 'utf8')) as { provides?: Provides };
    return { name, dir, provides: manifest.provides ?? {}, sources: sources(join(dir, 'kern')), locales: locales(join(dir, 'locales')) };
  });
}

// Zeilen- und Block-Kommentare; ein // hinter einem Doppelpunkt gehört zu einer Adresse.
const withoutComments = (text: string): string => text.replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[\s;,{}()[\]])\/\/.*$/gm, '$1');

// ---- R1: Schreiben nur über fn_* ----------------------------------------------------------------------------------
// Ein einzelnes Wort zählt nicht: Modell-Texte sagen wörtlich „CALL when …“. Ein eingesetzter Name (${…}) zählt als Ziel.
const TARGET = String.raw`(?:(?:IF\s+(?:NOT\s+)?EXISTS|ONLY)\s+)?(?:"?[a-z_]\w*"?\."?[a-z_$]|\$\{)`;
const WRITING_SQL = new RegExp(String.raw`\b(?:(?:INSERT\s+INTO|UPDATE|DELETE\s+FROM|MERGE\s+INTO|TRUNCATE(?:\s+TABLE)?|(?:CREATE(?:\s+OR\s+REPLACE)?|ALTER|DROP)\s+(?:TABLE|FUNCTION|VIEW|TRIGGER))\s+${TARGET}|(?:CREATE|ALTER|DROP)\s+SCHEMA\s+(?:IF\s+(?:NOT\s+)?EXISTS\s+)?["a-z_$]|CALL\s+[a-z_]\w*\.\w+\s*\()`, 'gi');
const writingSql = (text: string): string[] => (withoutComments(text).match(WRITING_SQL) ?? []).map((m) => m.replace(/\s+/g, ' '));

// ---- R4: Identität nie vom Modell ---------------------------------------------------------------------------------
const IDENTITY = ['chat_id', 'person_id', 'telegram_user_id', 'user_id'];
const identityFields = (fields: Fields): string[] => Object.keys(fields).filter((f) => IDENTITY.includes(f));

// ---- Eingabe-Felder: nichts Berechnetes, *_id nie als Zahl --------------------------------------------------------
// Das Modell rechnet nicht (CLAUDE.md *Beim Bauen immer*). Name eines abgeleiteten Felds: verboten, wo ein Werkzeug schreibt. Rechen-Auftrag in der
// Beschreibung: überall verboten. Eine *_id setzt das Modell gern in Anführungszeichen, ein Zahlen-Feld lehnte sie ab.
const DERIVED = [
  /^(reference_value|reference|peak|peak_(value|price|as_of)|running_peak|high_water.*)$/i,
  /^(alarm_value|alert_value|trigger_level)$/i,
  /^(balance|.*_balance_after|average_purchase_price|avg_price)$/i,
  /^(monthly_equivalent|.*_per_month_equivalent|annualized_.*)$/i,
  /^(remaining_debt|outstanding_.*|interest_share|principal_share)$/i,
  /^(.*_eur|eur_.*|.*_in_eur)$/i,
  /^(age|.*_age|years_since_.*|years_to_.*)$/i,
];
const COMPUTE = /\b(calculate[ds]?|calculating|compute|compute[ds]\s+(with|from|as|by\s+you)|computing|multiply|annuali[sz]e|work\s+out|sum\s+(of|up)|add\s+up|convert(ed\s+(it\s+)?(to|into))?|monthly\s+equivalent|negative\s+(if|for|when))\b/i;
// Im selben Satzteil verneint oder der Datenbank zugeschrieben: kein Auftrag.
const GUARD = /\b(never|do\s+not|don.t|not\s+yourself|the\s+database|the\s+tool\s+(derives|computes)|db\s+derives)\b/i;
interface RawValue { tool: string; field: string; rule: 'N' | 'D'; reason: string }
const RAW_VALUES: RawValue[] = [
  { tool: 'tool_publish_plan', field: 'reminders', rule: 'D',
    reason: 'Den Tag rechnet core.fn_period_reminder_date, das Modell kopiert ihn. Fällt weg, sobald fn_plan_sync die rohe Zeitangabe nimmt.' },
  { tool: 'tool_create_account', field: 'opening_balance', rule: 'D',
    reason: 'Saldo wie auf dem Kontoauszug, das Minuszeichen steht dort. Fällt weg, sobald das Werkzeug Betrag und Richtung getrennt nimmt.' },
];
const unreasoned = (allowed: Partial<RawValue>[]): string[] => allowed
  .filter((a) => !a.tool || !a.field || !/^[ND]$/.test(a.rule ?? '') || !a.reason?.trim()).map((a) => `${a.tool}.${a.field} (${a.rule}): unvollständig oder ohne Grund`);

type Offered = Pick<ToolSchema, 'name' | 'input_schema'> & { writes: boolean };
function inputProblems({ name, input_schema, writes }: Offered, allowed: Omit<RawValue, 'reason'>[] = RAW_VALUES): string[] {
  return Object.entries(input_schema.properties).flatMap(([field, { type, description }]) => {
    const raw = (rule: 'N' | 'D') => allowed.some((a) => a.tool === name && a.field === field && a.rule === rule);
    return [
      ...(field.endsWith('_id') && type !== 'string' ? [`${name}.${field}: ${type}`] : []),
      ...(writes && !raw('N') && DERIVED.some((re) => re.test(field)) ? [`${name}.${field}: abgeleitete Größe`] : []),
      ...(!raw('D') && description.split(/[.;:!?]|\s-\s/).some((part) => COMPUTE.test(part) && !GUARD.test(part)) ? [`${name}.${field}: lässt das Modell rechnen`] : []),
    ];
  });
}
// Werkzeuge eines Agenten, wie das Modell sie sieht: ohne die Felder, die er fest setzt.
const schemasOf = ({ tools }: LoadedAgent): (ToolSchema & Offered)[] => tools.flatMap((t) => {
  if (!('tool' in t)) return [];
  const fixed = typeof t.binding.fixed === 'function' ? t.binding.fixed({ chatId: '' } as ReadContext) : t.binding.fixed;
  return [{ ...toolSchema(t.binding.as ?? `tool_${t.tool.name}`, t.tool, { ...t.binding, fixed }, false), writes: t.tool.def.kind !== 'read' }];
});

// ---- Eingabe-Zeile der Beschreibung --------------------------------------------------------------------------------
// Steht in der Beschreibung eine Zeile „Inputs: …“, nennt sie genau die Felder: Sonst ruft das Modell mit einem Feld, das es nicht gibt, oder
// lässt eines weg, das es kennen müsste. Text in Klammern zählt nicht, die Zeile endet am ersten Punkt außerhalb.
function listedInputs(description: string): string[] | null {
  const line = /(?<![A-Za-z])Inputs?:\s*(.*)/s.exec(description)?.[1];
  if (line === undefined) return null;
  let flat = '';
  for (let depth = 0, i = 0; i < line.length; i++) {
    if (line[i] === '(') depth++;
    else if (line[i] === ')') depth = Math.max(0, depth - 1);
    else if (depth === 0) { if (/^\.(\s|$)/.test(line.slice(i, i + 2))) break; flat += line[i]; }
  }
  return flat.split(/[,;]|\s+and\s+/).flatMap((part) => /^[a-z][a-z0-9_]*/.exec(part.trim().replace(/^(and|optional)\s+/i, ''))?.[0] ?? []);
}
function inputLineProblems({ name, description, input_schema }: Pick<ToolSchema, 'name' | 'description' | 'input_schema'>): string[] {
  const listed = listedInputs(description);
  const fields = Object.keys(input_schema.properties);
  return listed === null ? [] : [...listed.filter((f) => !fields.includes(f)).map((f) => `${name}: Inputs nennt ${f}, das Feld gibt es nicht`),
    ...fields.filter((f) => !listed.includes(f)).map((f) => `${name}: ${f} fehlt hinter Inputs`)];
}

// ---- Vertrauensgrenze: Paket, Bereich und Person wählt nie das Modell ----------------------------------------------
// Je Agent, nicht je Werkzeug: core:show_list trägt package zu Recht, solange jeder Agent es fest setzt.
const trustFields = (agent: LoadedAgent): string[] => schemasOf(agent).flatMap(({ name, input_schema }) =>
  Object.keys(input_schema.properties).filter((f) => /^(p_)?package$|(^|_)slug$|._person_id$/.test(f)).map((f) => `${name}.${f}`));

// ---- Werkzeug-Last ------------------------------------------------------------------------------------------------
// Was das Modell bei jedem Aufruf eines umgezogenen Agenten mitliest, gemessen und begrenzt wie in scripts/size_lint.ps1. Die Decken bleiben
// in scripts/build/size_budget.json unter ihrem Schlüssel aus n8n: Nur dort meldet ratchet_guard eine Anhebung.
interface Load { tools: number; description_chars: number; longest_description: number }
const LOAD_SIZES = ['tools', 'description_chars', 'longest_description'] as const;
interface Budget { headroom_pct: number; agents: ({ agent: string } & Load)[] }
const BUDGET = JSON.parse(readFileSync(join(REPO, 'scripts', 'build', 'size_budget.json'), 'utf8')) as Budget;
const loadLimits = (names: readonly string[], { agents }: Pick<Budget, 'agents'>): Record<string, Load> => Object.fromEntries(
  agents.map((e) => [/^agent\.(\w+)(?:\.\w+)? \/ /.exec(e.agent)?.[1] ?? '', e] as const).filter(([name]) => names.includes(name)));
const loadOf = (tools: Pick<ToolSchema, 'description'>[]): Load => {
  const chars = tools.map((t) => t.description.length);
  return { tools: chars.length, description_chars: chars.reduce((a, b) => a + b, 0), longest_description: Math.max(0, ...chars) };
};
function loadProblems(loads: Record<string, Load>, limits: Record<string, Load>, headroom: number): string[] {
  return Object.entries(loads).flatMap(([agent, load]) => {
    const limit = limits[agent];
    if (!limit) return [`${agent}: ohne Decke, jetzt ${JSON.stringify(load)}`];
    return LOAD_SIZES.flatMap((k) => {
      const highest = k === 'tools' ? load[k] : Math.floor(load[k] * (100 + headroom) / 100);
      if (!(load[k] <= limit[k])) return [`${agent}: ${k} ${load[k]} über ${limit[k]}`];
      return limit[k] > highest ? [`${agent}: ${k}-Decke ${limit[k]} auf höchstens ${highest} senken`] : [];
    });
  });
}

// ---- R6: Titel und Label aus dem Textkatalog ----------------------------------------------------------------------
// Dazu jeder ganze Text der Form <paket>.<bereich>.<name>: So holt ein Werkzeug seine übrigen Nutzer-Texte. Nach enum: steht kein
// Schlüssel, sondern eine Gruppe, ebenso bei <paket>.enum.<name>; der Renderer hängt den Wert an. Von ihr genügt je Sprache ein Schlüssel.
function textProblems(text: string, pkg: string, own: KernPackage['locales'], core: KernPackage['locales']): string[] {
  const groups: string[] = [];
  const code = withoutComments(text).replace(/\benum\s*:\s*(['"`])((?:(?!\1).)*)\1/g, (_all, _quote, group: string) => { groups.push(group); return ''; });
  const keys = [...code.matchAll(/\b(?:title|label|approve_key|keep_key)\s*:\s*(['"`])((?:(?!\1).)*)\1/g)].map((m) => m[2]!);
  for (const m of code.matchAll(/(['"`])((?:[a-z][a-z0-9_]*)(?:\.[a-z][a-z0-9_]*){2,})\1/g)) if (m[2]!.startsWith(`${pkg}.`) || m[2]!.startsWith('core.')) (/^[a-z0-9_]+\.enum\.[a-z0-9_]+$/.test(m[2]!) ? groups : keys).push(m[2]!);
  const problems = new Set<string>();
  for (const key of keys) {
    const catalog = key.startsWith('core.') ? core : own;
    const langs = Object.keys(catalog);
    if (!langs.length) problems.add(`${key}: kein Textkatalog`);
    for (const lang of langs) if (!catalog[lang]![key]) problems.add(`${key}: fehlt in ${lang}`);
  }
  for (const group of groups) {
    const catalog = group.startsWith('core.') ? core : own;
    const langs = Object.keys(catalog);
    if (!langs.length) problems.add(`${group}: kein Textkatalog`);
    for (const lang of langs) if (!Object.keys(catalog[lang]!).some((key) => key.startsWith(`${group}.`))) problems.add(`${group}.*: fehlt in ${lang}`);
  }
  return [...problems];
}

// ---- R8: Einbindungen ---------------------------------------------------------------------------------------------
// Core ist immer installiert: packages/core/kern/lib darf jedes Paket einbinden und hängt dafür selbst von nichts anderem ab.
function importProblems(file: string, text: string, packageDir: string, types = TYPES): string[] {
  const code = withoutComments(text);
  const targets = [...code.matchAll(/\b(?:from|import|require)\s*\(?\s*(['"`])((?:(?!\1).)+)\1/g)].map((m) => m[2]!);
  return targets.filter((t) => {
    if (t.startsWith('node:')) return false;
    if (!t.startsWith('.')) return true;
    const path = resolve(dirname(file), t);
    if (path === types || path.startsWith(CORE_LIB)) return false;
    return file.startsWith(CORE_LIB) || !path.startsWith(join(packageDir, 'kern') + sep);
  });
}

// ---- Vertraute Adresse im Heimnetz --------------------------------------------------------------------------------
// trustedOrigin hebt die Sperre privater Adressen auf. Die Adresse darf nie aus Modell-Hand kommen, darum gibt es genau eine Stelle.
const TRUSTED_FILE = join(PACKAGES, 'paperless', 'kern', 'lib', 'paperless.ts');
const trustedOriginProblem = (file: string, text: string): boolean => file !== TRUSTED_FILE && text.includes('trustedOrigin');

// ---- Quelltext: Aufrufe und Texte -----------------------------------------------------------------------------------
// Gleich lang wie code; Texte sind leer, der Inhalt von ${…} bleibt stehen.
function masked(code: string): string {
  let out = '';
  const open: string[] = [];
  for (let i = 0; i < code.length; i++) {
    const c = code[i]!;
    const quote = open.at(-1);
    if (quote && quote !== '{') {
      if (c === '\\') { out += '  '; i++; }
      else if (quote === '`' && c === '$' && code[i + 1] === '{') { out += '${'; i++; open.push('{'); }
      else if (c === quote) { out += c; open.pop(); }
      else out += c === '\n' ? c : ' ';
    } else if (c === '/' && /(?:^|[(,=:[!&|?{};+]|=>|\breturn)\s*$/.test(out.slice(-40))) {
      const regex = /^\/(?:\\.|\[(?:\\.|[^\]\\])*\]|[^/\\\n[])+\//.exec(code.slice(i))?.[0] ?? c;
      out += `/${' '.repeat(Math.max(0, regex.length - 2))}${regex.length > 1 ? '/' : ''}`;
      i += regex.length - 1;
    } else {
      out += c;
      if ('\'"`{'.includes(c)) open.push(c);
      else if (c === '}') open.pop();
    }
  }
  return out;
}
// Stelle hinter der Klammer, die bei at aufgeht.
function closed(mask: string, at: number): number {
  for (let depth = 0, i = at; i < mask.length; i++) {
    if ('([{'.includes(mask[i]!)) depth++;
    else if (')]}'.includes(mask[i]!) && --depth === 0) return i + 1;
  }
  return mask.length;
}
// Teilt an Kommas der obersten Ebene.
function parts(code: string): string[] {
  const mask = masked(code);
  const out: string[] = [];
  let from = 0;
  for (let i = 0; i < mask.length; i++) {
    if ('([{'.includes(mask[i]!)) i = closed(mask, i) - 1;
    else if (mask[i] === ',') { out.push(code.slice(from, i)); from = i + 1; }
  }
  return [...out, code.slice(from)].map((p) => p.trim()).filter(Boolean);
}
interface Call { args: string; next: string }
function calls(code: string, method: string): Call[] {
  const mask = masked(code);
  return [...mask.matchAll(new RegExp(String.raw`\.${method}(?=[<(])`, 'g'))].flatMap((m) => {
    let at = m.index + m[0].length;
    if (mask[at] === '<') for (let depth = 0; at < mask.length; at++) {
      if (mask[at] === '<') depth++;
      else if (mask[at] === '>' && mask[at - 1] !== '=' && --depth === 0) { at++; break; }
    }
    if (mask[at] !== '(') return [];
    const end = closed(mask, at);
    return [{ args: code.slice(at + 1, end - 1), next: mask.slice(end, end + 40) }];
  });
}
// Fester Text eines Ausdrucks oder einer Konstanten derselben Datei, sonst null.
function literal(code: string, expression: string): string | null {
  const of = (text: string): string | null => {
    const at = /^\s*(['"`])/.exec(text);
    if (!at) return null;
    const mask = masked(text);
    let end = at[0].length;
    if (at[1] === '`') while (end < mask.length && mask[end] !== '`') end = mask.startsWith('${', end) ? closed(mask, end + 1) : end + 1;
    else end = mask.indexOf(at[1]!, end);
    return text.slice(at[0].length, end);
  };
  const constant = /^[A-Z][A-Z0-9_]*$/.test(expression) ? new RegExp(String.raw`\bconst ${expression}\s*=`).exec(code) : null;
  return of(constant ? code.slice(constant.index + constant[0].length) : expression);
}

// ---- Lesen ohne Zeile ------------------------------------------------------------------------------------------------
// one() liefert null, wenn keine Zeile passt. Ein ! dahinter ist nur erlaubt, wo die Abfrage immer eine Zeile ergibt: ohne FROM, mit Aggregat,
// aus einer Funktion oder Unterabfrage mit LEFT JOIN, oder über die id eines Datensatzes, den das Werkzeug eben aufgelöst hat.
const AGGREGATE = /\b(?:count|sum|min|max|avg|bool_and|bool_or|\w+_agg)\s*\(/i;
// Eine Funktion ohne TABLE und SETOF gibt immer einen Wert; fn_resolve_* meldet auch „nicht gefunden“ in einer Zeile (hit_count).
const RETURNS = once(() => new Map(readdirSync(PACKAGES).map((name) => join(PACKAGES, name, 'db', 'migrations')).filter((dir) => existsSync(dir)).flatMap((dir) => sources(dir, '.sql')).flatMap(({ text }) =>
  [...text.matchAll(/^CREATE (?:OR REPLACE )?FUNCTION ([a-z_]+\.fn_\w+)[\s\S]*?\bRETURNS\s+(\w+)/gm)].map((m) => [m[1]!, m[2]!.toUpperCase()] as const))));
const oneRowFn = (fn: string): boolean => /\.fn_resolve_/.test(fn) || !['TABLE', 'SETOF', undefined].includes(RETURNS().get(fn));
const requiredRows = (code: string): Call[] => calls(code, 'one').filter((c) => /^\s*\)*\s*!(?!=)/.test(c.next));
// Ergibt die Abfrage sicher eine Zeile? Unterabfragen stehen als #n# in der äußeren; ein FROM in einem Aufruf (extract) ist keine Quelle.
function alwaysRow(sql: string, params: string[]): boolean {
  const nested: string[] = [];
  let outer = '';
  const open: number[] = [];
  for (const c of sql.replace(/'[^']*'/g, "''")) {
    if (c === '(') open.push(outer.length);
    if (c !== ')') { outer += c; continue; }
    const at = open.pop() ?? 0;
    const body = outer.slice(at + 1).replace(/#(\d+)#/g, (_, n: string) => `(${nested[Number(n)]})`);
    const query = /^\s*(?:SELECT|VALUES|WITH)\b/i.test(body);
    if (query) nested.push(body);
    outer = outer.slice(0, at) + (query ? `#${nested.length - 1}#` : `(${outer.slice(at + 1).replace(/\bFROM\b/gi, ',')})`);
  }
  const [, list = '', rest] = /^\s*SELECT\b(.*?)(?:\bFROM\b(.*))?$/is.exec(outer) ?? [];
  if (!list) return /^\s*VALUES\b/i.test(outer);
  if (rest === undefined) return !/\bWHERE\b/i.test(list);
  if (AGGREGATE.test(list) && !/\bOVER\b/i.test(list) && !/\b(?:GROUP BY|HAVING)\b/i.test(rest)) return true;
  const [from = '', where] = rest.split(/\bWHERE\b/i);
  const byId = /^\s*(?:\w+\.)?id = \$(\d+)(?:::\w+)?\s*$/.exec(where ?? '');
  if (byId) return /^\w+!?\.(?:id|\w+_id)$/.test(params[Number(byId[1]) - 1] ?? '');
  const tables = from.split(/\bLEFT JOIN\b/i)[0]!;
  return where === undefined && !/\bJOIN\b/i.test(tables) && parts(tables).every((s) => {
    const [, sub, fn] = /^(?:LATERAL\s+)?(?:#(\d+)#|([a-z_]+\.fn_\w+)\s*\()/i.exec(s) ?? [];
    return sub ? alwaysRow(nested[Number(sub)]!, params) : !!fn && oneRowFn(fn);
  });
}
function rowProblem(code: string, { args }: Call): string | null {
  const [query = '', params = ''] = parts(args);
  const sql = literal(code, query);
  if (sql === null) return `Abfrage nicht lesbar: ${query.slice(0, 60)}`;
  return alwaysRow(sql, parts(params.replace(/^\[|\]$/g, ''))) ? null : `kann ohne Zeile bleiben: ${sql.replace(/\s+/g, ' ').slice(0, 120)}`;
}

// ---- Kinder-Sicht ----------------------------------------------------------------------------------------------------
// Ohne die chat_id des Absenders gilt core.fn_fetch_context als Systempfad und gibt gesperrte Texte ganz heraus.
const contextCalls = (code: string): string[][] => [...code.matchAll(/\bfn_fetch_context(?=\()/g)].map((m) => {
  const from = m.index + m[0].length;
  let depth = 0, end = from;
  do { if (code[end] === '(') depth++; else if (code[end] === ')') depth--; end++; } while (depth > 0 && end < code.length);
  return parts(code.slice(from + 1, end - 1).replace(/'/g, ' '));
});

// ---- Nachrichten -----------------------------------------------------------------------------------------------------
// Fertiges HTML: Jeder eingesetzte Wert läuft durch escapeHtml, sonst zerlegt ein < aus Daten oder Modell-Text die Nachricht, und Telegram lehnt sie
// ab. Sicher ist auch, was eine Konstante der Datei so gebildet hat oder ein Name auf html.
const TAG = /<(?:b|i|u|s|a|code|pre|blockquote)(?:\s[^>]*)?>/;
const HTML_SEND = /\bhtml:\s*true\b/;
const escaped = (code: string, value: string): boolean => {
  const [, name = ''] = /^([\w.!]+)/.exec(value.trim()) ?? [];
  if (/^(?:escapeHtml|linkHtml|cardHtml)$/.test(name) || /html$/i.test(name) || /^'[^<]*'$/.test(value.trim())) return true;
  const made = new RegExp(String.raw`\bconst ${name.replace(/\W/g, '\\$&')}\b[^\n]*?(?:=|=>|\?|:)\s*escapeHtml\(`);
  const from = new RegExp(String.raw`\bconst ${name.replace(/\W/g, '\\$&')}\s*=\s*(\w+)\(`).exec(code)?.[1];
  return !!name && (made.test(code) || (!!from && from !== name && escaped(code, `${from}(`)));
};
// Werte in jedem Text mit einem HTML-Zeichen, dazu in einem Text, der gleich als HTML hinausgeht.
function htmlValues(code: string): string[] {
  const mask = masked(code);
  const sent = calls(code, 'sendText').filter((c) => HTML_SEND.test(c.args)).map((c) => parts(c.args)[1] ?? '');
  const found: string[] = [];
  // Liefert die Stelle hinter dem Text, der bei at beginnt.
  const template = (at: number): number => {
    const values: string[] = [];
    let text = '';
    let i = at + 1;
    while (i < mask.length && mask[i] !== '`') {
      if (!mask.startsWith('${', i)) { text += code[i++]; continue; }
      const end = closed(mask, i + 1);
      values.push(code.slice(i + 2, end - 1));
      for (let j = i + 2; j < end; j++) if (mask[j] === '`') j = template(j) - 1;
      i = end;
    }
    if (TAG.test(text) || sent.some((s) => s.startsWith('`') && code.startsWith(s, at))) found.push(...values);
    return i + 1;
  };
  for (let i = 0; i < mask.length; i++) if (mask[i] === '`') i = template(i) - 1;
  return found;
}
// Die Bot-API ruft nur telegram.ts, Dateien holt telegram_file.ts: Dort stehen Wiederholung, Bild-Schutz und die Prüfung auf ok:true.
const BOT_API = /\bcallBot\b|api\.telegram\.org|\/bot\$\{/;
const BOT_FILES = ['telegram.ts', 'telegram_file.ts', 'config.ts'].map((f) => join(KERN_SRC, f));
// Beträge und Tage setzt der Renderer in der Sprache des Empfängers; roh stünde „1234.5“ oder „2026-12-01“ in der Nachricht.
const RAW_FIELD = String.raw`[\w.!?[\]]*\.(?:\w*amount|\w*balance|\w*premium|principal|\w*annuity|\w*savings_rate|market_value|net_worth|price_per_share|order_fee|shortfall|\w+_date|period_start|period_end)`;
const rawValues = (code: string): string[] => [
  ...[...code.matchAll(new RegExp(String.raw`\$\{\s*(${RAW_FIELD})\s*(?:\?\?[^}]*|\|\|[^}]*)?\}`, 'g'))].map((m) => m[1]!),
  ...[...code.matchAll(new RegExp(String.raw`\bkind:\s*'(?:text|raw|body)',\s*value:\s*(${RAW_FIELD})\b`, 'g'))].map((m) => m[1]!),
  ...['fill', 'text'].flatMap((method) => calls(code, method)).flatMap((c) =>
    [...c.args.matchAll(new RegExp(String.raw`(\bkind:\s*'\w+',\s*value)?\s*:\s*(${RAW_FIELD})\s*(?=[,}])`, 'g'))].filter((m) => !m[1]).map((m) => m[2]!)),
];

function sourceProblems({ path, text }: Source): string[] {
  const code = withoutComments(text);
  return [
    ...requiredRows(code).flatMap((c) => rowProblem(code, c) ?? []),
    ...contextCalls(code).filter((args) => args.length < 2).map(() => 'fn_fetch_context ohne chat_id'),
    ...htmlValues(code).filter((v) => !escaped(code, v)).map((v) => `HTML ohne escapeHtml: ${v.slice(0, 60)}`),
    ...(BOT_API.test(code) && !BOT_FILES.includes(path) ? ['ruft die Bot-API an telegram.ts vorbei'] : []),
    ...rawValues(code).map((v) => `roher Betrag oder Tag: ${v}`),
  ];
}

// ---- Dienste nur für Erwachsene -----------------------------------------------------------------------------------
// Im eigenen Paket prüft kein Vermittler die Stufe eines Dienstes: Ein Agent für alle öffnete ihn auch Kindern.
function childAccess(provides: Provides): string[] {
  if (!Object.values(provides.services ?? {}).some((s) => typeof s === 'object' && s.permission === 'adults_only')) return [];
  return (provides.agents ?? []).flatMap((a) => (typeof a === 'object' && a.audience === 'all' ? [a.name] : []));
}

// ---- Manifest gegen Dateien ---------------------------------------------------------------------------------------
interface Coverage { missing: string[]; counted: { twinless: string[]; readOnlyExtra: string[] } }
const cronName = (name: string): string => name.replace(/^cron_/, '');

function coverage(pkg: Pick<KernPackage, 'name' | 'provides'>, registry: Pick<Registry, 'agents' | 'tools' | 'crons'>): Coverage {
  const declared = {
    agents: new Set((pkg.provides.agents ?? []).map((a) => (typeof a === 'string' ? a : a.name))),
    tools: new Set(pkg.provides.tools ?? []), crons: new Set((pkg.provides.crons ?? []).map(cronName)),
  };
  const agents = [...registry.agents].filter(([, a]) => a.package === pkg.name).map(([name]) => name);
  const tools = [...registry.tools.values()].filter((t) => t.package === pkg.name);
  const crons = [...registry.crons.values()].filter((c) => c.package === pkg.name).map((c) => c.name);
  return {
    missing: [
      ...agents.filter((n) => !declared.agents.has(n)).map((n) => `agents/${n}`),
      ...tools.filter((t) => t.def.kind !== 'read' && !declared.tools.has(t.name)).map((t) => `tools/${t.name}`),
      ...crons.filter((n) => !declared.crons.has(n)).map((n) => `crons/${n}`),
    ],
    counted: {
      twinless: [...[...declared.agents].filter((n) => !agents.includes(n)).map((n) => `agents/${n}`),
        ...[...declared.tools].filter((n) => !tools.some((t) => t.name === n)).map((n) => `tools/${n}`),
        ...[...declared.crons].filter((n) => !crons.includes(n)).map((n) => `crons/${n}`)],
      readOnlyExtra: tools.filter((t) => t.def.kind === 'read' && !declared.tools.has(t.name)).map((t) => t.name),
    },
  };
}

for (const [label, root] of [['Repo', PACKAGES], ['Muster-Pakete', FIXTURE_PACKAGES]] as const) {
  test(`${label}: Pakete laden ohne Problem, stehen im Manifest und halten die Regeln`, async (t) => {
    const registry = await loadRegistry({ packagesDir: root, log: () => {} });
    const packages = kernPackages(root);
    const core = locales(join(PACKAGES, 'core', 'locales'));
    assert.ok(packages.length > 0);
    // Ein Agent ohne sein Werkzeug steht als Problem in der Registry und wird nicht geladen.
    assert.deepEqual(registry.problems, []);
    for (const pkg of packages) {
      const { missing, counted } = coverage(pkg, registry);
      const all = (pkg.provides.agents?.length ?? 0) + (pkg.provides.tools?.length ?? 0) + (pkg.provides.crons?.length ?? 0);
      t.diagnostic(`${pkg.name}: ${all - counted.twinless.length} von ${all} im Kern, Lese-Werkzeuge ohne Manifest-Eintrag: ${counted.readOnlyExtra.join(', ') || 'keine'}`);
      assert.deepEqual(missing, [], `${pkg.name}: fehlt in provides`);
      assert.deepEqual(JSON.parse(readFileSync(join(pkg.dir, 'kern', 'package.json'), 'utf8')), { private: true, type: 'module' });
      for (const s of pkg.sources) {
        const where = relative(root, s.path);
        assert.deepEqual(writingSql(s.text), [], `R1 ${where}`);
        assert.deepEqual(textProblems(s.text, pkg.name, pkg.locales, core), [], `R6 ${where}`);
        assert.deepEqual(importProblems(s.path, s.text, pkg.dir), [], `R8 ${where}`);
        assert.equal(trustedOriginProblem(s.path, s.text), false, `trustedOrigin ${where}`);
      }
    }
    assert.deepEqual(packages.flatMap((p) => p.sources).flatMap((s) => sourceProblems(s).map((x) => `${relative(root, s.path)}: ${x}`)), []);
    // Auch Pakete, die noch nichts im Kern haben: Die Angabe steht vor dem ersten Agenten im Manifest.
    for (const name of readdirSync(root).filter((n) => existsSync(join(root, n, 'manifest.json')))) {
      const { provides = {} } = JSON.parse(readFileSync(join(root, name, 'manifest.json'), 'utf8')) as { provides?: Provides };
      assert.deepEqual(childAccess(provides), [], `${name}: Dienst adults_only neben einem Agenten für alle`);
    }
    for (const tool of registry.tools.values()) assert.deepEqual(identityFields(tool.def.fields as Fields), [], `R4 ${tool.key}`);
    // Beschreibung und Felder eines fremden Dienstes kommen aus dem Manifest des Anbieters, nicht aus der Datei.
    for (const agent of registry.agents.values()) {
      for (const b of agent.tools) if ('tool' in b) assert.deepEqual(identityFields(b.tool.def.fields as Fields).filter((f) => !Object.hasOwn(typeof b.binding.fixed === 'object' ? b.binding.fixed : {}, f)), [], `R4 ${agent.def.name}: ${b.tool.key}`);
      assert.deepEqual(schemasOf(agent).flatMap((s) => inputProblems(s)), [], agent.def.name);
      assert.deepEqual(schemasOf(agent).flatMap(inputLineProblems), [], agent.def.name);
      assert.deepEqual(trustFields(agent), [], `${agent.def.name}: vom Modell gefüllt`);
    }
  });
}

test('Repo: Jeder Agent eines umgezogenen Pakets bleibt unter seiner Werkzeug-Decke', async () => {
  const { agents } = await loadRegistry({ packagesDir: PACKAGES, log: () => {} });
  const moved = [...agents.values()].filter((a) => packagesIn('kern').includes(a.package));
  assert.deepEqual(loadProblems(Object.fromEntries(moved.map((a) => [a.def.name, loadOf(schemasOf(a))])), loadLimits(moved.map((a) => a.def.name), BUDGET), BUDGET.headroom_pct), []);
});

// Der Verteiler steht in keiner Datei unter kern/agents: Er entsteht aus den Manifesten, am größten mit allen Paketen.
test('Repo: Auch der Verteiler bleibt unter seiner Werkzeug-Decke', () => {
  const { name, tools } = routerAgent(manifestView({ packagesDir: PACKAGES, installed: new Set(packagesIn('kern')) }));
  const now = loadOf(tools.map((t) => ({ description: t.description ?? '' })));
  assert.deepEqual(loadProblems({ [name]: now }, loadLimits([name], BUDGET), BUDGET.headroom_pct), []);
  assert.equal(loadProblems({ [name]: { ...now, description_chars: now.description_chars * 2 } }, loadLimits([name], BUDGET), BUDGET.headroom_pct).length, 1, 'doppelt so lang fällt auf');
});

// Eine Ausnahme, die keinen Fund mehr deckt, ließe einen späteren an derselben Stelle still durch.
const idle = (allowed: Omit<RawValue, 'reason'>[], schemas: Offered[]): string[] => allowed
  .filter((a) => !schemas.some((s) => s.name === a.tool && inputProblems(s, allowed.filter((b) => b !== a)).length > inputProblems(s, allowed).length))
  .map((a) => `${a.tool}.${a.field} (${a.rule}): deckt nichts`);
test('Repo: Jede begründete Ausnahme der Eingabe-Felder wird gebraucht', async () => {
  const { agents } = await loadRegistry({ packagesDir: PACKAGES, log: () => {} });
  const schemas = [...agents.values()].flatMap(schemasOf);
  assert.deepEqual([...unreasoned(RAW_VALUES), ...idle(RAW_VALUES, schemas)], []);
  assert.deepEqual(idle([...RAW_VALUES, { tool: 'tool_create_account', field: 'notes', rule: 'D' }], schemas), ['tool_create_account.notes (D): deckt nichts']);
});

test('Der Kern selbst: R1 und die Regeln für Lesen und Senden', () => {
  const own = sources(KERN_SRC);
  assert.ok(own.length > 0, 'keine Quellen gefunden');
  for (const s of own) {
    assert.deepEqual(writingSql(s.text), [], relative(KERN_SRC, s.path));
    assert.deepEqual(sourceProblems(s), [], relative(KERN_SRC, s.path));
  }
});

// Findet eine Regel ihre Stellen nicht mehr, bliebe sie still grün.
test('Repo: Jede Regel über den Quelltext findet Stellen, die sie prüft', async () => {
  const all = [...kernPackages(PACKAGES).flatMap((p) => p.sources), ...sources(KERN_SRC)].map((s) => withoutComments(s.text));
  const { agents } = await loadRegistry({ packagesDir: PACKAGES, log: () => {} });
  const seen = { rows: 0, contexts: 0, html: 0, htmlSends: 0, bot: 0, fill: 0, text: 0, rawFields: 0, inputs: [...agents.values()].flatMap(schemasOf).filter((s) => listedInputs(s.description)).length };
  for (const code of all) {
    seen.rows += requiredRows(code).length;
    seen.contexts += contextCalls(code).length;
    seen.html += htmlValues(code).length;
    seen.htmlSends += calls(code, 'sendText').filter((c) => HTML_SEND.test(c.args)).length;
    seen.bot += BOT_API.test(code) ? 1 : 0;
    seen.fill += calls(code, 'fill').length;
    seen.text += calls(code, 'text').length;
    seen.rawFields += code.match(new RegExp(RAW_FIELD, 'g'))?.length ?? 0;
  }
  assert.deepEqual(Object.entries(seen).filter(([, n]) => n === 0), [], JSON.stringify(seen));
});

test('Gegenprobe R1', () => {
  for (const sql of ['insert into agent.runs (a)', 'UPDATE  agent.runs SET x = 1', 'DELETE\n  FROM core.config', 'MERGE INTO a.b USING c', 'TRUNCATE a.b', 'truncate table a.b',
    'CREATE TABLE IF NOT EXISTS a.b (x int)', 'CREATE OR REPLACE FUNCTION a.fn_b()', 'ALTER TABLE ONLY a.b', 'DROP VIEW a.b', 'DROP SCHEMA IF EXISTS a', 'CALL a.do_it(1)', 'UPDATE "a"."b" SET x = 1', 'DELETE FROM ${table}']) {
    assert.equal(writingSql(`db.many(\`${sql}\`)`).length, 1, sql);
  }
  for (const fine of ['CALL when the user shares a job', "'Update the entry'", 'SELECT x FROM a.b FOR UPDATE', '// UPDATE agent.runs hier nie', '/* INSERT INTO a.b */', 'SELECT core.fn_update_x($1)', 'ON CONFLICT DO UPDATE SET x = 1']) {
    assert.deepEqual(writingSql(fine), [], fine);
  }
  assert.equal(writingSql("fetch('https://x.example/a', 'DELETE FROM a.b')").length, 1, 'eine Adresse ist kein Kommentar');
});

test('Gegenprobe R4', () => {
  assert.deepEqual(identityFields({ title: { type: 'string', description: 'x' }, person_id: { type: 'string', description: 'x' } }), ['person_id']);
});

test('Gegenprobe Vertrauensgrenze: rot ohne festes Feld, still mit festem', () => {
  const fields = Object.fromEntries(['package', 'p_package', 'slug', 'context_slug', 'beneficiary_person_id', 'person_name', 'packages'].map((f) => [f, { type: 'string', description: 'x' }]));
  const agent = (fixed?: object) => ({ tools: [{ tool: { name: 'show_list', def: { description: 'x', fields } }, binding: { use: 'core:show_list', ...(fixed ? { fixed } : {}) } }] }) as unknown as LoadedAgent;
  const found = ['package', 'p_package', 'slug', 'context_slug', 'beneficiary_person_id'].map((f) => `tool_show_list.${f}`);
  assert.deepEqual(trustFields(agent()), found);
  assert.deepEqual(trustFields(agent({ package: 'demo' })), found.slice(1));
  assert.deepEqual(trustFields(agent(() => ({ package: 'demo', p_package: '', slug: '', context_slug: '', beneficiary_person_id: '' }))), []);
});

test('Gegenprobe Eingabe-Felder: je Regel des Wächters ein Name, Rechen-Auftrag, Zahl als *_id', () => {
  const schema = (name: string, field: string, type = 'string', description = 'As stated by the user', writes = true) =>
    ({ name, writes, input_schema: { type: 'object' as const, properties: { [field]: { type, description } }, required: [], additionalProperties: false as const } });
  const check = (...a: Parameters<typeof schema>) => inputProblems(schema(...a)).length;
  const derived = ['peak_value', 'alarm_value', 'balance', 'monthly_equivalent', 'remaining_debt', 'salary_eur', 'years_since_start'];
  assert.deepEqual(derived.map((field) => DERIVED.findIndex((re) => re.test(field))), DERIVED.map((_, i) => i), 'zu jeder Regel ein Beispiel');
  for (const field of derived) assert.deepEqual([check('tool_a', field), check('tool_a', field, 'string', 'As stated', false)], [1, 0], field);
  for (const [description, found] of [
    ['Calculate the yearly salary', 1], ['The sum of both offers', 1], ['Calculate it from both offers; never negative', 1], ['Computed by you from both offers', 1], ['Convert to euros', 1],
    ['Work out the monthly share', 1], ['Multiply by twelve', 1], ['Annualize the rate', 1], ['Negative if you owe it', 1],
    ['Raw value, never compute a year yourself', 0], ['Leave empty to book the DB-computed interest', 0], ['The database calculates the rest', 0],
  ] as const) for (const writes of [true, false]) assert.equal(check('tool_a', 'facts', 'string', description, writes), found, description);
  assert.deepEqual([check('tool_a', 'document_id', 'integer'), check('tool_a', 'document_id', 'number'), check('tool_a', 'document_id')], [1, 1, 0]);
  const known = (rule: 'N' | 'D') => [{ tool: 'tool_a', field: 'balance', rule, reason: 'steht so auf dem Auszug' }];
  assert.deepEqual([inputProblems(schema('tool_a', 'balance'), known('N')), inputProblems(schema('tool_a', 'balance'), known('D')).length, inputProblems(schema('tool_b', 'balance'), known('N')).length], [[], 1, 1], 'Ausnahme nur für ihr Feld und ihre Regel');
  assert.equal(unreasoned([...known('N'), { ...known('D')[0]!, reason: ' ' }, { tool: 'tool_a', field: 'x', rule: 'D' }, { tool: 'tool_a', rule: 'N', reason: 'x' }]).length, 3);
});

test('Gegenprobe Werkzeug-Decke: mehr Werkzeuge, längere Texte, Agent ohne Decke, Decke mit Luft oder ohne Angabe', () => {
  const tools = ['kurz', 'etwas länger'].map((description) => ({ description }));
  const limit = { tools: 2, description_chars: 16, longest_description: 12 };
  const problems = (now: typeof tools, change: Partial<Load> = {}) => loadProblems({ a: loadOf(now) }, { a: { ...limit, ...change } }, 10);
  assert.deepEqual(loadOf(tools), limit);
  assert.deepEqual([problems(tools), problems(tools, { description_chars: 17 })], [[], []]);
  assert.deepEqual(problems([...tools, { description: 'noch länger als vorher' }]), ['a: tools 3 über 2', 'a: description_chars 38 über 16', 'a: longest_description 22 über 12']);
  assert.deepEqual(problems(tools, { tools: 3, description_chars: 18 }), ['a: tools-Decke 3 auf höchstens 2 senken', 'a: description_chars-Decke 18 auf höchstens 17 senken']);
  assert.deepEqual(problems(tools, { tools: undefined }), ['a: tools 2 über undefined']);
  assert.deepEqual(loadProblems({ b: limit }, loadLimits(['b'], { agents: [{ agent: 'agent.a / A', ...limit }] }), 10), [`b: ohne Decke, jetzt ${JSON.stringify(limit)}`]);
  assert.deepEqual(Object.keys(loadLimits(['a'], { agents: [{ agent: 'agent.a / A', ...limit }, { agent: 'agent.ab / A', ...limit }] })), ['a']);
});

test('Gegenprobe R6', () => {
  const own = { de: { 'demo.a.b': 'x' }, en: {} as Record<string, string> };
  const core = { de: { 'core.x.y': 'x' } };
  assert.deepEqual(textProblems("card: () => ({ title: 'demo.a.b' })", 'demo', own, core), ['demo.a.b: fehlt in en']);
  assert.deepEqual(textProblems("{ label: 'Betrag' }", 'demo', { de: {} }, core), ['Betrag: fehlt in de']);
  assert.deepEqual(textProblems("t(['core.x.y', 'core.x.z'])", 'demo', own, core), ['core.x.z: fehlt in de']);
  assert.deepEqual(textProblems("{ title: { type: 'string', description: 'The title' }, fn: 'career.fn_x', matrix: 'agent.demo.tool_x' }", 'demo', own, core), []);
  assert.deepEqual(textProblems("{ title: 'demo.a.b' }", 'demo', {}, core), ['demo.a.b: kein Textkatalog']);
});

test('Gegenprobe R6: eine Aufzählung braucht in jeder Sprache einen Schlüssel ihrer Gruppe', () => {
  const own = { de: { 'demo.enum.role.heir': 'x' }, en: { 'demo.enum.role.heir': 'x', 'demo.enum.roles.a': 'x' } };
  const core = { de: { 'core.enum.role.owner': 'x' } };
  assert.deepEqual(textProblems("{ kind: 'enum', enum: 'demo.enum.role', value: x }, { enum: \"core.enum.role\" }", 'demo', own, core), []);
  assert.deepEqual(textProblems("{ enum: 'demo.enum.roles' }", 'demo', own, core), ['demo.enum.roles.*: fehlt in de']);
  assert.deepEqual(textProblems("{ enum: 'demo.enum.rol' }", 'demo', own, core), ['demo.enum.rol.*: fehlt in de', 'demo.enum.rol.*: fehlt in en']);
  assert.deepEqual(textProblems("{ label: 'demo.enum.role' }", 'demo', own, core), ['demo.enum.role: fehlt in de', 'demo.enum.role: fehlt in en'], 'als Label gilt nur ein ganzer Schlüssel');
  assert.deepEqual(textProblems("enumLine('demo.enum.role', x); enumLine('demo.enum.rolle', x)", 'demo', own, core), ['demo.enum.rolle.*: fehlt in de', 'demo.enum.rolle.*: fehlt in en'], 'auch als Angabe für eine Hilfsfunktion');
  assert.deepEqual(textProblems("{ type: 'string', enum: ['a', 'b'] }", 'demo', own, core), [], 'die Werte eines Eingabe-Felds sind keine Texte');
});

test('Gegenprobe R8', () => {
  const dir = join(PACKAGES, 'demo');
  const file = join(dir, 'kern', 'tools', 'x.ts');
  const check = (text: string) => importProblems(file, text, dir);
  assert.deepEqual(check("import { defineReadTool } from '../../../../provisioning/kern/src/types.ts';\nimport { x } from '../lib/x.ts';\nimport { createHash } from 'node:crypto';"), []);
  for (const bad of ['../../../../provisioning/kern/src/db.ts', '../../../finance/kern/lib/x.ts', '../../build/x.ts', 'pg']) {
    assert.deepEqual(check(`import x from '${bad}';`), [bad]);
    assert.deepEqual(check(`const x = await import('${bad}');`), [bad]);
    assert.deepEqual(check(`import '${bad}';`), [bad]);
  }
  assert.deepEqual(check("import { x } from '../../../core/kern/lib/x.ts';"), []);
  for (const bad of ['../../../core/kern/tools/x.ts', '../../../core/kern/library/x.ts']) assert.deepEqual(check(`import x from '${bad}';`), [bad]);
});

test('Gegenprobe R8: die gemeinsamen Hilfsdateien hängen nur voneinander ab', () => {
  const core = join(PACKAGES, 'core');
  const check = (text: string) => importProblems(join(core, 'kern', 'lib', 'x.ts'), text, core);
  assert.deepEqual(check("import type { Json } from '../../../../provisioning/kern/src/types.ts';\nimport { y } from './y.ts';\nimport { readFileSync } from 'node:fs';"), []);
  for (const bad of ['../tools/x.ts', '../../../career/kern/lib/x.ts', '../../../../provisioning/kern/src/db.ts']) assert.deepEqual(check(`import x from '${bad}';`), [bad]);
  assert.deepEqual(importProblems(join(core, 'kern', 'tools', 'x.ts'), "import { y } from '../lib/y.ts';\nimport { z } from './z.ts';", core), []);
});

test('Gegenprobe trustedOrigin: nur der Paperless-Zugang darf es nennen', () => {
  const use = "ctx.http.request({ url, trustedOrigin: origin })";
  assert.equal(trustedOriginProblem(TRUSTED_FILE, use), false);
  for (const file of [join(PACKAGES, 'paperless', 'kern', 'tools', 'get_document.ts'), join(PACKAGES, 'career', 'kern', 'lib', 'paperless.ts')]) {
    assert.equal(trustedOriginProblem(file, use), true, file);
    assert.equal(trustedOriginProblem(file, 'ctx.http.request({ url })'), false, file);
  }
});

test('Gegenprobe Kinder-Schutz: ein Dienst adults_only verträgt keinen Agenten für alle', () => {
  const agents = [{ name: 'a1', audience: 'all' }, { name: 'a2', audience: 'adults' }, { name: 'a3' }, 'a4'];
  assert.deepEqual(childAccess({ agents, services: { x: { permission: 'adults_only' } } }), ['a1']);
  assert.deepEqual(childAccess({ agents: agents.slice(1), services: { x: { permission: 'adults_only' } } }), []);
  assert.deepEqual(childAccess({ agents, services: { x: 'agent.tool_x', y: { permission: 'household' } } }), []);
});

test('Gegenprobe Manifest: Agent, Schreib-Werkzeug und Zeitplan ohne Eintrag sind rot, ein Lese-Werkzeug wird gezählt', () => {
  const tool = (name: string, kind: string) => ({ package: 'p', name, def: { kind } });
  const registry = {
    agents: new Map([['a1', { package: 'p' }], ['fremd', { package: 'q' }]]),
    tools: new Map([['p:w', tool('w', 'write')], ['p:act', tool('act', 'action')], ['p:r', tool('r', 'read')], ['p:known', tool('known', 'write')]]),
    crons: new Map([['p.c1', { package: 'p', name: 'c1' }], ['p.c2', { package: 'p', name: 'c2' }]]),
  } as unknown as Registry;
  const { missing, counted } = coverage({ name: 'p', provides: { agents: [{ name: 'a2' }], tools: ['known'], crons: ['cron_c1'] } }, registry);
  assert.deepEqual(missing, ['agents/a1', 'tools/w', 'tools/act', 'crons/c2']);
  assert.deepEqual(counted, { twinless: ['agents/a2'], readOnlyExtra: ['r'] });
});

test('Gegenprobe Eingabe-Zeile: Die Beschreibung nennt genau die Felder', () => {
  for (const [what, description, fields, found] of [
    ['gleich', 'Do x. Input: depot_name, position.', ['depot_name', 'position'], 0], ['falsches Feld', 'Do x. Input: holding_id.', ['depot_name', 'position'], 3],
    ['Feld fehlt', 'Do x. Inputs: account_name.', ['account_name', 'notes'], 1], ['ohne Zeile', 'Do x. Identify it by name.', ['a', 'b'], 0],
    ['Klammer-Text', 'Inputs: amount (positive, e.g. 0.82. ok), optional purpose (free text).', ['amount', 'purpose'], 0],
    ['and-Feld', 'Inputs: a; optional b (empty = today) and notes (reason). Only for X.', ['a', 'b', 'notes'], 0],
  ] as const) {
    const properties = Object.fromEntries(fields.map((f) => [f, { type: 'string', description: '' }]));
    assert.equal(inputLineProblems({ name: 'tool_a', description, input_schema: { type: 'object', properties, required: [], additionalProperties: false } }).length, found, what);
  }
});

const problemsOf = (text: string, path = 'x.ts'): string[] => sourceProblems({ path, text });
test('Gegenprobe Lesen ohne Zeile: Ein ! hinter one() braucht eine Abfrage, die immer eine Zeile ergibt', () => {
  const one = (sql: string, params = '[p.name]') => problemsOf(`const x = (await db.one<{ a: Map<string, () => number> }>(\`${sql}\`, ${params}))!;`).length;
  for (const sql of ['SELECT 1 AS x', 'SELECT EXISTS (SELECT 1 FROM a.t WHERE id = $1) AS x', 'SELECT count(*) AS n FROM a.t WHERE b = $1', 'SELECT extract(day FROM now()) AS d',
    'SELECT r.id FROM finance.fn_resolve_account($1) r LEFT JOIN a.t t ON t.id = r.id', 'SELECT x.n FROM (SELECT max(n) AS n FROM a.t) x', 'SELECT r FROM agent.fn_monitor_probe($1) r, LATERAL (SELECT 1 AS y) d',
  ]) assert.equal(one(sql), 0, sql);
  for (const sql of ['SELECT id FROM a.t', 'SELECT id FROM a.t WHERE name = $1', 'SELECT id FROM a.t WHERE id = $1', 'SELECT max(n) FROM a.t GROUP BY b', 'SELECT count(*) FROM a.t HAVING count(*) > 1', 'SELECT 1 WHERE $1', 'SELECT count(*) OVER () AS n FROM a.t',
    'SELECT x.n FROM (SELECT n FROM a.t LIMIT 1) x', 'SELECT r.id FROM finance.fn_resolve_account($1) r JOIN a.t t ON t.id = r.id', 'SELECT r.id FROM finance.fn_resolve_account($1) r WHERE r.id > 0',
    'SELECT x FROM finance.fn_ohne_eintrag($1) x', '${other}',
  ]) assert.equal(one(sql), 1, sql);
  assert.deepEqual([one('SELECT id FROM a.t t WHERE t.id = $2', '[p.name, goal.id]'), one('SELECT id FROM a.t WHERE id = $1 AND NOT done', '[goal.id]')], [0, 1]);
  assert.deepEqual([problemsOf('const Q = `SELECT 1`; const x = (await db.one(Q))!.x;'), problemsOf('const x = (await db.one(sql, []))!.x;').length, problemsOf('const x = await db.one("SELECT id FROM a.t"); if (x !== null) y();')], [[], 1, []]);
});

test('Gegenprobe Kinder-Sicht: core.fn_fetch_context nur mit der chat_id des Absenders', () => {
  assert.deepEqual([problemsOf("db.one('SELECT core.fn_fetch_context($1, $2) AS r', [slug, chat])"), problemsOf("db.one('SELECT core.fn_fetch_context(lower($1)) AS r', [slug])")], [[], ['fn_fetch_context ohne chat_id']]);
  assert.deepEqual(problemsOf("// core.fn_fetch_context(slug)\nconst x = 1;"), []);
});

test('Gegenprobe Nachrichten: HTML nur escapt, Bot-API nur in telegram.ts, Beträge und Tage nur über den Renderer', () => {
  const html = 'HTML ohne escapeHtml: ';
  for (const [code, found] of [
    ['const a = `<b>${escapeHtml(x)}</b> ${linkHtml(u, t)} ${\'·\'}`;', []], ['const a = `<b>${name}</b>`;', [`${html}name`]], ['const a = `<i>${ok ? `<b>${name}</b>` : \'\'}</i>`;', [`${html}name`, `${html}ok ? \`<b>\${name}</b>\` : ''`]],
    ['const t = (k) => escapeHtml(r.text(k)); const a = `<b>${t(\'x\')}</b>`;', []], ['const t = (k) => r.text(k); const a = `<b>${t(\'x\')}</b>`;', [`${html}t('x')`]],
    ['await d.tg.sendText(id, `Hallo ${name}`, { html: true });', [`${html}name`]], ['await d.tg.sendText(id, `Hallo ${name}`);', []], ['const a = `x < ${n} > y`;', []],
  ] as const) assert.deepEqual(problemsOf(code).sort(), [...found].sort(), code);
  const bot = 'await callBot(token, "sendMessage", {});';
  assert.deepEqual([problemsOf(bot).length, problemsOf('fetch(`https://api.telegram.org/bot${token}/getMe`)').length, problemsOf(bot, join(KERN_SRC, 'telegram.ts'))], [1, 1, []]);
  for (const code of ['const a = `Es fehlen ${p.amount}`;', 'const a = `bis ${row!.due_date ?? \'\'}`;', "r.fill('finance.x', { value: p.opening_balance })", "line({ kind: 'text', value: plan.monthly_annuity })"]) assert.equal(problemsOf(code).length, 1, code);
  for (const code of ["r.fill('finance.x', { value: { kind: 'money', value: p.amount } })", "r.fill('core.x', { date: r.date(f.due_date) })", 'const a = `${r.money(p.amount)}`;', "line({ kind: 'money', value: p.amount })"]) assert.deepEqual(problemsOf(code), [], code);
});
