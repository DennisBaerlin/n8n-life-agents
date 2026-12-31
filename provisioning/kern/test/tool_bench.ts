// Werkbank für die Werkzeuge eines Pakets: echter Werkzeug-Lauf, echte Datenbank, als Maßstab feste Sollwerte (fixtures/shipped). Eine
// Nachricht, ein Bild oder ein Dokument an Telegram wird nur aufgezeichnet.
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { drawnEmoji } from '../src/card_picture.ts';
import { composeCards, textAccess } from '../src/card_text.ts';
import type { HitlTexts } from '../src/card_text.ts';
import { toolSchema } from '../src/check_input.ts';
import { makeDb } from '../src/db.ts';
import { loadRegistry } from '../src/loader.ts';
import { sendPictures } from '../src/pictures.ts';
import { REPLY_LANGUAGE_RULE } from '../src/prompt.ts';
import { secretsFor } from '../src/secrets.ts';
import { KernError } from '../src/types.ts';
import type { AgentDef, CallContext, CardSummary, Db, Fields, FnName, HttpClient, JsonObject, LoadedTool, Log, PackageName, PendingWrite, Queryable, ReadContext, Registry, Sender, TelegramOut, ToolSchema } from '../src/types.ts';
import { makeToolRunner } from '../src/write_tool.ts';
import { ALSO_ASKED } from '../../../packages/core/kern/lib/final_reply.ts';
import { collectLog, dbConfig, faultyDb, freshDb, household, OWNER, REPO } from './helpers.ts';
import type { LogRow } from './helpers.ts';

const PACKAGES = join(REPO, 'packages');
const LOCALES: Record<string, string> = { de: 'de-DE', en: 'en-GB', ko: 'ko-KR' };
const json = (file: string): JsonObject => JSON.parse(readFileSync(file, 'utf8')) as JsonObject;
const plain = (v: unknown): unknown => JSON.parse(JSON.stringify(v));

export const packageNames = (): PackageName[] => readdirSync(PACKAGES).filter((p) => existsSync(join(PACKAGES, p, 'manifest.json')));

function cardTexts(pkg: PackageName, lang: string): HitlTexts {
  const t = Object.assign({}, ...['core', pkg].map((p) => json(join(PACKAGES, p, 'locales', `${lang}.json`)))) as Record<string, string>;
  return { owner: { lang, locale: LOCALES[lang]!, t }, member: null, languages: { de: 'Deutsch', en: 'English', ko: '한국어' }, today: '2026-12-02' };
}
export const renderCard = (summary: CardSummary, pkg: PackageName, lang = 'de') =>
  composeCards(summary, cardTexts(pkg, lang), { tier: 'owner_only', maxImages: 4, emoji: drawnEmoji() }).owner!;

// ---- Angaben an eine Funktion -------------------------------------------------------------------------------------
// PostgreSQL übergeht einen Schlüssel, den die fn nie liest: Ein Tippfehler in params oder ctx.write kostete die Angabe, ohne Fehler.
// Ein Schlüssel zählt auch ohne Wert, darum genügt ein Fall je Schreib-Stelle. Gelesen gilt auch, was eine aufgerufene fn oder eine tiefere
// Ebene liest: Die Prüfung übersieht eher etwas, als dass sie falsch rot wird. Eine fn ohne Text (ein Test hat sie umbenannt) zählt nicht.
// ALSO_ASKED steuert nur die Antwort im Chat und fährt in params mit, ebenso die Schlüssel in ONLY_SAID.
type GivenKeys = ReadonlyMap<string, ReadonlySet<string>>;
// Was ein Werkzeug absichtlich mitgibt, obwohl nur seine Antwort es liest (dort steht warum).
const ONLY_SAID = new Set(['finance.fn_set_holding refresh_prices', 'finance.fn_apply_bank_statement report', 'finance.fn_apply_bank_statement collect_recurring',
  'finance.fn_void_bank_statement report', 'finance.fn_import_bundle report', 'finance.fn_replace_takeover_with_lots mismatched', 'agent.fn_record_handoff_correction domain']);
export function unreadKeys(given: GivenKeys, bodies: ReadonlyMap<string, string>): string[] {
  const reads = (fn: string, seen: Set<string>): string => {
    if (seen.has(fn)) return '';
    seen.add(fn);
    const body = (bodies.get(fn) ?? '').replace(/--.*$/gm, '');
    return [body, ...[...body.matchAll(/\b[a-z_]+\.fn_\w+/g)].map(([name]) => reads(name, seen))].join('\n');
  };
  return [...given].filter(([fn]) => bodies.has(fn)).flatMap(([fn, keys]) => {
    const text = reads(fn, new Set());
    return [...keys].filter((key) => !(key in ALSO_ASKED) && !ONLY_SAID.has(`${fn} ${key}`) && !new RegExp(`(?:->>?|\\?|\\bfn_parse_numeric_or_null\\(\\w+,)\\s*'${key}'`).test(text)).map((key) => `${fn} liest ${key} nie`);
  });
}
// Für kern({ db }): schreibt mit, was jeder Schreibvorgang eines Pakets seiner fn gibt, auch über ein geliehenes Werkzeug (use: 'core:…').
// Eigener Zugang mit dem Protokoll des Laufs, den der Aufrufer schließt (db.close); kern() tut es bei einem übergebenen nicht.
export function keyWatch(db: Db, log: Log = () => {}): { db: Db; given: GivenKeys; unread(): Promise<string[]> } {
  const packages = packageNames();
  const lent = new Set(packages.flatMap((p) => readdirSync(join(PACKAGES, p, 'kern', 'agents')).flatMap((f) =>
    [...readFileSync(join(PACKAGES, p, 'kern', 'agents', f), 'utf8').matchAll(/use: '([^']+)'/g)].map((m) => m[1]!))));
  const counts = (writer = ''): boolean => lent.has(writer) || (packages as string[]).includes(writer.split(/[:.]/)[0]!);
  const writers = new Map<string, string>();
  const given = new Map<string, Set<string>>();
  // Kein Tippfehler: Diese Werte hat die fn beim Probelauf selbst genannt (preview.effective), der Kern mischt sie in die Schreib-Werte.
  const own = new Set<string>();
  const real = makeDb(dbConfig(db), log);
  return {
    given,
    db: faultyDb(db, () => ({
      ...real,
      as: (role) => { const q = real.as(role); return { ...q, fn: (name, p) => {
        // Der Name ist der Schlüssel des Werkzeugs (paket:name) oder des Zeitplans (paket.name).
        if (p.kind === 'write_started') writers.set(`${p.run_id} ${p.ref}`, String(p.name));
        return q.fn(name, p);
      }, one: async <T extends object = JsonObject>(sql: string, values?: readonly unknown[]): Promise<T | null> => {
        const row = await q.one<T>(sql, values);
        if (sql.startsWith('SELECT core.fn_dry_run(')) {
          const [fn, asked] = [String(values![0]).replace('(jsonb)', ''), JSON.parse(String(values![1])) as JsonObject];
          for (const key of Object.keys((row as { r?: { effective?: JsonObject } } | null)?.r?.effective ?? {})) if (!(key in asked)) own.add(`${fn} ${key}`);
        }
        return row;
      } }; },
      tx: (role, work) => real.tx(role, (q) => {
        let last: [string, JsonObject] | undefined;
        return work({ ...q, fn: (name, p) => {
          if (name !== 'core.fn_run_write_finished') last = [name, p];
          else if (last && counts(writers.get(`${p.run_id} ${p.ref}`))) {
            const [fn, keys] = [last[0], Object.keys(last[1])];
            given.set(fn, new Set([...given.get(fn) ?? [], ...keys.filter((key) => !own.has(`${fn} ${key}`))]));
          }
          return q.fn(name, p);
        } });
      }),
    })),
    async unread() {
      const rows = await db.as('host').many<{ name: string; body: string }>(
        "SELECT n.nspname || '.' || p.proname AS name, p.prosrc AS body FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE p.proname LIKE 'fn\\_%'");
      return unreadKeys(given, new Map(rows.map((r) => [r.name, r.body])));
    },
  };
}

// ---- Agent --------------------------------------------------------------------------------------------------------
const CHATS = [String(OWNER), 'test_e2e_1', 'test_cc01'];
const ATTACHMENTS = [0, 1, 4, 30];
// Wessen leere Antwort im letzten n8n-Eingang kein Fehler war: Ein Berater fragt oft nur über Karten.
const MAY_BE_EMPTY = ['career_advisor', 'estate_advisor', 'finance_advisor'];
const taskWith = (attachments: number): string => '[attachment file_id=x type=photo] '.repeat(attachments);
// fixed: feste Angaben je Chat und Werkzeug, ohne '': Das versteckt nur ein Feld, und das zeigt schon tools. rounds: Runden je Zahl der Anhänge.
export interface AgentFacts {
  tools: ToolSchema[]; fixed: Record<string, JsonObject[]>; context: Record<string, string>; gates: AgentDef['gates']; usageName: string; configKeys: string[];
  rounds: number[]; maxTokens: number; effort: string; memory: { table: string; turns: number };
}

// ---- Sollwerte ----------------------------------------------------------------------------------------------------
// fixtures/shipped/<name>.json: je Vergleich, was der letzte gebaute n8n-Ablauf ergab; nie aus dem Kern abgeschrieben. Wer einen Text
// bewusst ändert, ändert ihn dort von Hand mit.
// Ein Tag steht als Abstand zu heute ({{heute-1}}, mit |de die Schreibweise), sonst wäre der Wert morgen falsch. Ein festes Beispiel-Datum
// eines Tests liegt darum weit weg von heute (2035).
// Gleiche Vergleiche zählt die Reihenfolge der Datei, auch laufende Nummern stehen im Wert: Solche Dateien ganz laufen lassen, nicht mit -Name.
const DAY = 86_400_000;
const DAY_FORMS: Record<string, [find: RegExp, write: string]> = {
  '': [/\b(?<y>20\d\d)-(?<m>\d\d)-(?<d>\d\d)\b/g, 'y-m-d'], '|de': [/\b(?<d>\d\d)\.(?<m>\d\d)\.(?<y>20\d\d)\b/g, 'd.m.y'],
  '|en': [/\b(?<d>\d\d)\/(?<m>\d\d)\/(?<y>20\d\d)\b/g, 'd/m/y'], '|ko': [/\b(?<y>20\d\d)\. (?<m>\d\d)\. (?<d>\d\d)\./g, 'y. m. d.'],
};
export const relativeDays = (text: string, today: string): string => Object.entries(DAY_FORMS).reduce((out, [form, [find]]) => out.replace(find, (...m) => {
  const { y, m: month, d } = m.at(-1) as Record<string, string>;
  const shift = (Date.parse(`${y}-${month}-${d}`) - Date.parse(today)) / DAY;
  return Math.abs(shift) > 60 ? m[0] as string : `{{heute${shift < 0 ? '' : '+'}${shift}${form}}}`;
}), text);
export const absoluteDays = (text: string, today: string): string => text.replace(/\{\{heute([+-]\d+)(\|\w\w)?\}\}/g, (_all, shift: string, form = '') => {
  const [y, m, d] = new Date(Date.parse(today) + Number(shift) * DAY).toISOString().slice(0, 10).split('-') as [string, string, string];
  return DAY_FORMS[form as string]![1].replace(/[ymd]/g, (part) => ({ y, m, d })[part]!);
});

type Recorded = <T = JsonObject>(what: string) => Promise<T>;
// Viele Vergleiche, ein Sollwert: same sammelt, end vergleicht alle zusammen.
export interface Group { same(got: unknown): void; end(): void }
export interface ShippedValues { recorded: Recorded; group(what: string): Group; unasked(): string[] }
const sorted = (v: unknown): unknown => (Array.isArray(v) ? v.map(sorted) : v && typeof v === 'object' ? Object.fromEntries(Object.entries(v).sort(([x], [y]) => (x < y ? -1 : 1)).map(([k, x]) => [k, sorted(x)])) : v);
export function shippedValues(name: string, today: string): ShippedValues {
  const file = join(import.meta.dirname, 'fixtures', 'shipped', `${name}.json`);
  const known: JsonObject = existsSync(file) ? json(file) : {};
  const seen = new Map<string, number>();
  const asked = new Set<string>();
  const open = new Set<string>();
  const keyOf = (what: string): string => {
    const count = (seen.get(what) ?? 0) + 1;
    seen.set(what, count);
    const key = relativeDays(count > 1 ? `${what} (${count})` : what, today);
    asked.add(key);
    return key;
  };
  const stored = (key: string): unknown => JSON.parse(absoluteDays(JSON.stringify(known[key] ?? assert.fail(`${file}: kein Sollwert „${key}“`)), today));
  const recorded: Recorded = async <T>(what: string): Promise<T> => stored(keyOf(what)) as T;
  const pack = (values: unknown[]): unknown => {
    const text = relativeDays(JSON.stringify(sorted(plain(values))), today);
    return text.length > 2000 ? `${values.length} Vergleiche, sha256 ${createHash('sha256').update(text).digest('hex')}` : JSON.parse(absoluteDays(text, today));
  };
  const group = (what: string): Group => {
    const values: unknown[] = [];
    open.add(what);
    return {
      same(got) { values.push(got ?? null); },
      end() {
        open.delete(what);
        const key = keyOf(what);
        assert.deepEqual(pack(values), stored(key), `${what}: nicht wie im letzten gebauten Ablauf`);
      },
    };
  };
  return { recorded, group, unasked: () => [...Object.keys(known).filter((key) => !asked.has(key)), ...open] };
}
// Für Tests ohne Werkbank. today nur, wo ein Wert mit dem Tag wandert: Ohne die Angabe bleibt jedes Datum
// stehen, wie es ist. check gehört in after(); ein Lauf mit -Name fragt nie alle ab.
const NAMED_RUN = process.execArgv.some((a) => a.startsWith('--test-name-pattern'));
export function coreValues(name: string, today = '1970-01-01'): ShippedValues & { check(): void } {
  const values = shippedValues(name, today);
  return { ...values, check() { if (!NAMED_RUN) assert.deepEqual(values.unasked(), [], `fixtures/shipped/${name}.json: Sollwert ohne Vergleich`); } };
}
export function once<T>(make: () => T): () => T {
  let made: { value: T } | undefined;
  return () => (made ??= { value: make() }).value;
}

// ---- Werkbank -----------------------------------------------------------------------------------------------------
export interface Parked { request: PendingWrite; ctx: CallContext }
export interface Sent { method: string; chat: string; args: unknown[] }
type Who = number | CallContext;
export interface ToolBench {
  readonly db: Db; readonly admin: Queryable; readonly registry: Registry;
  // Werden nur gefüllt, nie geleert: Ein Test setzt .length = 0.
  readonly alerts: string[]; readonly sent: Sent[]; readonly painted: JsonObject[]; readonly log: LogRow[];
  tool(name: string): LoadedTool;
  // Ein neuer Lauf dieses Chats; change ersetzt einzelne Zugänge.
  context(chat?: number, change?: Partial<CallContext>): Promise<CallContext>;
  // Antwort ans Modell; eine Karte ist hier ein Fehler.
  result(name: string, input: JsonObject, who?: Who): Promise<JsonObject>;
  // Bis zur Karte; eine Antwort ohne Karte ist hier ein Fehler.
  card(name: string, input: JsonObject, who?: Who): Promise<Parked>;
  // Das Ja.
  commit(parked: Parked): Promise<JsonObject>;
  // Jeder andere Ausgang der Karte, samt Aufräumen des Werkzeugs.
  cancelled(parked: Parked, outcome: string): Promise<JsonObject>;
  // Ausgang (approved = Ja) samt der zweiten Karte desselben Aufrufs; kommt keine, das Ergebnis fürs Modell.
  decide(parked: Parked, outcome: string): Promise<{ card: Parked } | { result: JsonObject }>;
  // Volle Rückgaben der Schreib-Funktionen dieses Laufs der Reihe nach; bei confidential fehlen sie in den Schritten.
  written(runId: string): JsonObject[];
  // Karte wie card, dazu verglichen mit ihrem Sollwert: Text und Knöpfe in de, en und ko, Stufe und der Satz der Aktion.
  sameCard(name: string, input: JsonObject, who?: Who): Promise<Parked>;
  // Ablehnung vor der Karte, wörtlich wie ihr Sollwert; node = Teil seines Namens.
  sameRefusal(name: string, input: JsonObject, node: string, who?: Who): Promise<void>;
  // Der Agent wie sein Sollwert want: Werkzeuge in Reihenfolge samt Texten, Feldern und festen Angaben, Kontext, Tore, Kostenname, leere Antwort, Runden, Gedächtnis,
  // Modell-Einstellung, Denk-Tiefe.
  // Seine Anweisung nennt nur Werkzeuge, die er hat, bei einem Berater auch die der anderen Agenten seines Pakets.
  // differs: gewollt anderer Teil einer Beschreibung, auf beiden Seiten ausgenommen.
  sameAgent(differs: RegExp | undefined, want: AgentFacts): void;
  // System-Prompt wie sein Sollwert, samt Sprachregel; node = Teil seines Namens. Rückgabe: nur der wechselnde Teil.
  sameTail(node: string, ctx: CallContext): Promise<string>;
  // Sollwert der Freigabe-Stufe.
  shippedTier(name: string): Promise<string | undefined>;
  // Sollwert aus der Datei shipped.
  recorded<T = JsonObject>(what: string): Promise<T>;
  drop(): Promise<void>;
}

// pictures: Der Bild-Maler antwortet; jeder Auftrag steht in painted, jedes Bild als sendPhoto in sent. Ohne die Angabe kommt immer der Text.
// shipped: Datei der Sollwerte, nötig für same…, shippedTier und recorded.
export async function toolBench(pkg: PackageName, agent: string, o: { secrets?: Record<string, string>; http?: HttpClient; pictures?: true; shipped?: string } = {}): Promise<ToolBench> {
  const { db, admin, drop } = await freshDb();
  await household(admin);
  const registry = await loadRegistry({ packagesDir: PACKAGES, log: () => {} });
  const { log, rows } = collectLog();
  const alerts: string[] = [];
  const sent: Sent[] = [];
  const painted: JsonObject[] = [];
  const painter: HttpClient = { async request(req) {
    if (!o.pictures) throw new KernError('http', 'http_unreachable');
    painted.push(req.json as JsonObject);
    return { status: 200, contentType: 'image/png', body: Buffer.from('png'), json: () => assert.fail('ein Bild') };
  } };
  const writes: { runId: unknown; r: JsonObject }[] = [];
  const watched: Db = { ...db, tx: (role, work) => db.tx(role, (q) => {
    let last: JsonObject = {};
    return work({ ...q, fn: async <T>(fn: FnName, p: JsonObject): Promise<T> => {
      const r = await q.fn<T>(fn, p);
      if (fn === 'core.fn_run_write_finished') writes.push({ runId: p.run_id, r: last });
      else last = r as JsonObject;
      return r;
    } });
  }) };
  const runner = makeToolRunner({ registry, db: watched, log, secrets: secretsFor(registry, (name) => o.secrets?.[name]), settlePausesMs: [0],
    alert: async (where, err) => { alerts.push(`${where}: ${err instanceof KernError ? err.code : String(err)}`); } });
  const tg = new Proxy({}, { get: (_target, method: string) => async (chat: string, ...args: unknown[]) => { sent.push({ method, chat, args }); return method === 'sendText' ? [1] : 1; } }) as TelegramOut;
  const unexpected = (what: string) => async (): Promise<never> => assert.fail(`unerwartet: ${what}`);

  const tool = (name: string): LoadedTool => registry.tools.get(`${pkg}:${name}`) ?? assert.fail(`${pkg}:${name} nicht geladen: ${JSON.stringify(registry.problems)}`);
  async function context(chat = OWNER, change: Partial<CallContext> = {}): Promise<CallContext> {
    const r = await admin.fn<{ run_id: string; sender: Sender }>('agent.fn_run_start', { kind: 'agent', name: agent, chat_id: String(chat), task: 'x' });
    return { runId: r.run_id, agent, package: pkg, chatId: String(chat), sender: r.sender, task: 'x', depth: 0, household: true, db, log, tg, pictures: (order) => sendPictures({ db, tg, http: painter, log, painterUrl: 'http://painter.invalid' }, order), signal: new AbortController().signal,
      http: o.http ?? { request: unexpected('HTTP-Aufruf') }, model: { create: unexpected('Modell-Aufruf'), close: async () => {} }, files: { fetch: unexpected('Datei') },
      secret: () => undefined, ...textAccess(db.as('host')), ...change };
  }
  async function call(name: string, input: JsonObject, who: Who = OWNER) {
    const ctx = typeof who === 'number' ? await context(who) : who;
    // Ohne checkInput, damit ein Test auch die Prüfungen des Werkzeugs selbst erreicht; nur die Vorgaben kommen dazu.
    const defaults = Object.entries(tool(name).def.fields as Fields).flatMap(([f, d]) => (d.default === undefined ? [] : [[f, d.default]]));
    return { ctx, outcome: await runner.runTool(tool(name), { ...Object.fromEntries(defaults), ...input }, ctx, 'toolu_1') };
  }
  async function result(name: string, input: JsonObject, who?: Who): Promise<JsonObject> {
    const { outcome } = await call(name, input, who);
    assert.ok(outcome.kind === 'result', `${name}: unerwartete Karte`);
    return outcome.value as JsonObject;
  }
  async function card(name: string, input: JsonObject, who?: Who): Promise<Parked> {
    const { ctx, outcome } = await call(name, input, who);
    assert.ok(outcome.kind === 'park', `${name}: keine Karte, sondern ${JSON.stringify(outcome)}`);
    return { ctx, request: outcome.request };
  }
  const { today } = (await admin.one<{ today: string }>('SELECT core.fn_today()::text AS today'))!;
  const { recorded, unasked } = o.shipped ? shippedValues(o.shipped, today) : { recorded: (async (what) => assert.fail(`${what}: ohne Datei der Sollwerte`)) as Recorded, unasked: (): string[] => [] };
  const shippedTier = (name: string) => recorded<string | undefined>(`${name}: Stufe`);
  // Laufende Nummern hängen am Verlauf des Tests, nicht am Vergleich.
  const asked = (name: string, input: JsonObject, ctx: CallContext): string => `${name} ${JSON.stringify(input).replace(/(_id":)"\d+"/g, '$1"#"')}${ctx.chatId === String(OWNER) ? '' : ` von ${ctx.chatId}`}`;

  return {
    db, admin, registry, alerts, sent, painted, log: rows, tool, context, result, card, shippedTier, recorded,
    async drop() {
      await drop();
      // Ein Sollwert, den kein Vergleich mehr abfragt, prüft still nichts. Ein Lauf mit -Name fragt nie alle ab.
      if (!NAMED_RUN) assert.deepEqual(unasked(), [], `fixtures/shipped/${o.shipped}.json: Sollwert ohne Vergleich`);
    },
    sameAgent(differs, want) {
      const { def, tools } = registry.agents.get(agent) ?? assert.fail(`${agent} nicht geladen: ${JSON.stringify(registry.problems)}`);
      const bound = (chatId: string) => tools.map((t) => {
        assert.ok('tool' in t, 'Agent als Werkzeug');
        return { ...t, fixed: typeof t.binding.fixed === 'function' ? t.binding.fixed({ chatId } as ReadContext) : t.binding.fixed ?? {} };
      });
      const own = bound(String(OWNER)).map((t) => toolSchema(t.binding.as ?? `tool_${t.tool.name}`, t.tool, { ...t.binding, fixed: t.fixed }, false));
      const common = (list: unknown[]) => list.map((s) => differs ? JSON.stringify(s).replace(differs, '') : s);
      assert.deepEqual(common(own), common(want.tools));
      const got: Omit<AgentFacts, 'tools'> = {
        fixed: Object.fromEntries(CHATS.map((chatId) => [chatId, bound(chatId).map((t) => Object.fromEntries(Object.entries(t.fixed).filter(([, v]) => v !== '')))])),
        context: { agent_name: def.context.agentName, include_manifest: String(def.context.manifest), ...(def.context.audience ? { audience: def.context.audience } : {}) },
        gates: def.gates, usageName: def.usageName, configKeys: [def.model.configKey],
        rounds: ATTACHMENTS.map((n) => (typeof def.maxIterations === 'function' ? def.maxIterations(taskWith(n)) : def.maxIterations)),
        maxTokens: def.model.maxTokens, effort: def.model.effort, memory: { table: `agent.${def.memory?.name}_chat_memory`, turns: def.memory?.turns ?? 0 },
      };
      const { tools: _tools, ...rest } = want;
      assert.deepEqual(got, rest);
      assert.equal(def.emptyOk === true, MAY_BE_EMPTY.includes(agent), 'emptyOk');
      const contexts = join(PACKAGES, pkg, 'contexts');
      const file = readdirSync(contexts).find((f) => [`${agent}_instructions.md`, `${agent}_agent_instructions.md`].includes(f)) ?? assert.fail('Anweisung fehlt');
      const named = [...readFileSync(join(contexts, file), 'utf8').matchAll(/`(tool_\w+|postgres_select|load_context|web_search|expert_panel|read_plan|read_job_matches)`/g)].map((m) => m[1]!);
      assert.ok(named.length > 0, file);
      // Ein Berater verweist auch auf Werkzeuge, die ein anderer Agent seines Pakets hat.
      const others = def.context.audience === 'advisor' ? [...registry.agents.values()].filter((a) => a.package === pkg).flatMap((a) => a.tools) : [];
      const known = [...own.map((t) => t.name), ...others.map((t) => ('tool' in t ? t.binding.as ?? `tool_${t.tool.name}` : t.agent))];
      assert.deepEqual(named.filter((n) => !known.includes(n)), [], file);
    },
    async sameTail(node, ctx) {
      const want = await recorded<string>(`${node} von ${ctx.chatId}: ${ctx.task}`);
      const { def } = registry.agents.get(agent)!;
      const tail = await def.promptTail!(ctx);
      assert.equal(`<<la-wf:${def.usageName}>>\nBASE${tail ? `\n\n${tail}` : ''}\n\n${REPLY_LANGUAGE_RULE}`, want);
      return tail;
    },
    written: (runId) => writes.filter((w) => w.runId === runId).map((w) => w.r),
    commit: async ({ request, ctx }) => await runner.commit(request, ctx) as JsonObject,
    cancelled: ({ request, ctx }, outcome) => runner.cancelled(request, outcome, undefined, ctx),
    async decide({ request, ctx }, outcome) {
      const first = outcome === 'approved' ? await runner.commit(request, ctx) : await runner.cancelled(request, outcome, undefined, ctx);
      const o = await runner.follow(request, outcome, first, ctx);
      return o.kind === 'park' ? { card: { request: o.request, ctx } } : { result: o.value as JsonObject };
    },
    async sameCard(name, input, who) {
      const parked = await card(name, input, who);
      const want = await recorded<CardSummary>(asked(name, input, parked.ctx));
      for (const lang of Object.keys(LOCALES)) assert.deepEqual(plain(renderCard(parked.request.summary, pkg, lang)), plain(renderCard(want, pkg, lang)), `${name} (${lang})`);
      assert.equal(parked.request.tier, await shippedTier(name), `${name}: Stufe`);
      const { def } = tool(name);
      const action = await recorded<string>(`${name}: Aktion`);
      assert.equal('action' in def && def.action, action, `${name}: Satz der Aktion`);
      return parked;
    },
    async sameRefusal(name, input, node, who = OWNER) {
      const ctx = typeof who === 'number' ? await context(who) : who;
      const got = await result(name, input, ctx);
      const error = await recorded<string>(`${asked(name, input, ctx)}: ${node}`);
      assert.deepEqual(got, { ok: false, error }, name);
    },
  };
}
