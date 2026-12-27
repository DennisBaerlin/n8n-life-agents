// Werkbank für die Werkzeuge eines Pakets: echter Werkzeug-Lauf, echte Datenbank und daneben der gebaute n8n-Ablauf desselben Werkzeugs
// als Maßstab. Eine Nachricht, ein Bild oder ein Dokument an Telegram wird nur aufgezeichnet.
import assert from 'node:assert/strict';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { drawnEmoji } from '../src/card_picture.ts';
import { composeCards, textAccess } from '../src/card_text.ts';
import type { HitlTexts } from '../src/card_text.ts';
import { toolSchema } from '../src/check_input.ts';
import { loadRegistry } from '../src/loader.ts';
import { sendPictures } from '../src/pictures.ts';
import { REPLY_LANGUAGE_RULE } from '../src/prompt.ts';
import { secretsFor } from '../src/secrets.ts';
import { KernError } from '../src/types.ts';
import type { CallContext, CardSummary, Db, Fields, FnName, HttpClient, JsonObject, LoadedTool, PackageName, PendingWrite, Queryable, ReadContext, Registry, Sender, TelegramOut, ToolSchema } from '../src/types.ts';
import { makeToolRunner } from '../src/write_tool.ts';
import { collectLog, freshDb, household, OWNER, REPO } from './helpers.ts';
import type { LogRow } from './helpers.ts';

const PACKAGES = join(REPO, 'packages');
const LOCALES: Record<string, string> = { de: 'de-DE', en: 'en-GB', ko: 'ko-KR' };
const json = (file: string): JsonObject => JSON.parse(readFileSync(file, 'utf8')) as JsonObject;
const plain = (v: unknown): unknown => JSON.parse(JSON.stringify(v));

function cardTexts(pkg: PackageName, lang: string): HitlTexts {
  const t = Object.assign({}, ...['core', pkg].map((p) => json(join(PACKAGES, p, 'locales', `${lang}.json`)))) as Record<string, string>;
  return { owner: { lang, locale: LOCALES[lang]!, t }, member: null, languages: { de: 'Deutsch', en: 'English', ko: '한국어' }, today: '2026-12-02' };
}
export const renderCard = (summary: CardSummary, pkg: PackageName, lang = 'de') =>
  composeCards(summary, cardTexts(pkg, lang), { tier: 'owner_only', maxImages: 4, emoji: drawnEmoji() }).owner!;

// ---- Gebauter Ablauf ----------------------------------------------------------------------------------------------
export interface Node { name: string; type: string; position: [number, number]; parameters: {
  query?: string; jsCode?: string; mode?: string; assignments?: { assignments: { name: string; value: string }[] };
  options?: { queryReplacement?: string; maxIterations?: number | string; maxTokensToSample?: number; effort?: string; systemMessage?: string };
  toolDescription?: string; description?: string; workflowInputs?: { value?: Record<string, string> }; tableName?: string; contextWindowLength?: number;
  conditions?: { conditions: { leftValue: string }[] } } }
// main[i] = Ziele am Ausgang i, in der Reihenfolge des Baus.
export interface Workflow { nodes: Node[]; connections: Record<string, { main?: ({ node: string }[] | null)[] }> }
// workflow: ganzer Name oder sein letzter Teil, etwa cron_review.
export function builtWorkflow(pkg: PackageName, workflow: string): Workflow {
  const dir = join(PACKAGES, pkg, 'workflows');
  const files = readdirSync(dir).filter((f) => f.endsWith(`-${workflow}.json`) || f.endsWith(`.${workflow}.json`));
  assert.equal(files.length, 1, `gebauter Ablauf ${workflow}`);
  return json(join(dir, files[0]!)) as unknown as Workflow;
}
export const builtNodes = (pkg: PackageName, workflow: string): Node[] => builtWorkflow(pkg, workflow).nodes;
export const nodeOf = (nodes: Node[], name: string): Node => nodes.find((n) => n.name === name) ?? assert.fail(`Knoten ${name} fehlt; es gibt: ${nodes.map((n) => n.name).join(', ')}`);
const fieldOf = (nodes: Node[], node: string, field: string): string =>
  nodeOf(nodes, node).parameters.assignments?.assignments.find((a) => a.name === field)?.value ?? assert.fail(`Feld ${field} fehlt in ${node}`);

// Ausgaben der Knoten, die ein Ausdruck beim Namen liest. null: Der Knoten lief nicht; dann antwortet wie in n8n nur isExecuted.
export type Items = Record<string, JsonObject | JsonObject[] | null>;
export function nodeView(items: Items, from: string, i = 0) {
  const rows = items[from];
  if (rows === undefined) assert.fail(`liest ${from}`);
  const all = () => [rows ?? assert.fail(`Knoten ${from} lief nicht`)].flat().map((json) => ({ json }));
  return { isExecuted: rows !== null, get item() { return all()[i]; }, first: () => all()[0], all };
}
// Rechnet einen Wert des gebauten Ablaufs. more: weitere Namen darin, etwa $json oder $runIndex.
export function evaluate(value: string | number, items: Items = {}, more: Record<string, unknown> = {}): unknown {
  if (typeof value === 'number' || !value.startsWith('={{')) return value;
  const $ = (from: string) => nodeView(items, from);
  return new Function('$', ...Object.keys(more), `return (${value.slice(3, -2)});`)($, ...Object.values(more));
}

// Ein Werkzeug-Knoten, wie das Modell ihn sieht. Felder stehen nur in $fromAI(Name, Beschreibung, Typ, Vorgabe); ohne Vorgabe sind sie Pflicht.
// Die leere Vorgabe heißt nur „freiwillig“, jede andere gehört ins Schema, im Typ des Feldes: Der Bau schreibt auch einen Wahrheitswert als Text.
export function shippedTool({ name, parameters: p }: Node): ToolSchema {
  const input_schema: ToolSchema['input_schema'] = { type: 'object', properties: {}, required: [], additionalProperties: false };
  const $fromAI = (field: string, description: string, type: string, ...fallback: unknown[]): string => {
    input_schema.properties[field] = { type, description, ...(fallback.length && fallback[0] !== '' ? { default: type === 'boolean' ? String(fallback[0]) === 'true' : fallback[0] } : {}) } as ToolSchema['input_schema']['properties'][string];
    if (!fallback.length) input_schema.required.push(field);
    return '';
  };
  const $ = () => nodeView({ '': {} }, '');
  for (const value of [p.query, p.options?.queryReplacement, ...Object.values(p.workflowInputs?.value ?? {})]) {
    if (value?.includes('$fromAI(')) new Function('$fromAI', '$', `return (${value.replace(/^=\{\{/, '').replace(/\}\}$/, '')});`)($fromAI, $);
  }
  return { name, description: p.toolDescription ?? p.description ?? '', input_schema };
}

// Rechnet Felder des Ablaufs mit seinen eigenen Ausdrücken. Liest ein Ausdruck eine Abfrage, die noch nicht lief, wird sie geholt und der
// Ausdruck beginnt von vorn: So laufen genau die Abfragen, die das Feld braucht. given: Ausgaben, die der Test vorgibt, null = der Knoten lief
// nicht; $json = Ausgabe des Knotens davor (die Beobachtung aus der Web-Suche).
type Given = Record<string, JsonObject | null>;
function shippedFlow(nodes: Node[], start: JsonObject, admin: Queryable, given: Given): (node: string, field: string) => Promise<unknown> {
  const rows: Given = { ...given, Start: start };
  const evaluate = (code: string): Promise<unknown> => run(`return (${code});`);
  async function run(body: string): Promise<unknown> {
    for (;;) {
      let missing: string | undefined;
      const $ = (from: string) => {
        if (rows[from] === undefined) missing ??= from;
        return nodeView(rows, from);
      };
      let value: unknown;
      try { value = new Function('$', '$json', body)($, rows.$json ?? {}); } catch (err) { if (!missing) throw err; }
      // Auch nach einem Ergebnis: Ein Ausdruck, der den fehlenden Knoten selbst abfängt, rechnete sonst ohne ihn.
      if (!missing) return value;
      rows[missing] = await output(missing);
    }
  }
  async function expand(value: string): Promise<unknown> {
    if (!value.startsWith('=')) return value;
    const text = value.slice(1).trim();
    if (text.startsWith('{{') && text.endsWith('}}') && text.indexOf('{{', 2) < 0) return evaluate(text.slice(2, -2));
    let out = '';
    let at = 0;
    for (const m of text.matchAll(/\{\{([\s\S]*?)\}\}/g)) { out += text.slice(at, m.index) + String(await evaluate(m[1]!)); at = m.index + m[0].length; }
    return out + text.slice(at);
  }
  async function output(name: string): Promise<JsonObject> {
    const { query: sql, options, assignments, jsCode } = nodeOf(nodes, name).parameters;
    if (jsCode) return (await run(jsCode) as { json: JsonObject }[])[0]!.json;
    if (assignments) return Object.fromEntries(await Promise.all(assignments.assignments.map(async (a) => [a.name, await expand(a.value)]))) as JsonObject;
    assert.ok(sql && !name.includes('(atomic)'), `${name} ist keine Abfrage vor der Karte`);
    return await admin.one(sql.replace(/^=/, ''), [await expand(options?.queryReplacement ?? '')]) ?? assert.fail(`${name}: keine Zeile`);
  }
  return (node, field) => expand(field === 'systemMessage' ? nodeOf(nodes, node).parameters.options!.systemMessage! : fieldOf(nodes, node, field));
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
  // Feld eines Knotens im gebauten Ablauf, mit derselben Eingabe gerechnet. Fehlende Felder haben dort ihre Vorgabe oder ''; user_message gibt nur mit, wer sie nennt. given: siehe shippedFlow.
  shipped(name: string, input: JsonObject, chat?: number, given?: Given): (node: string, field: string) => Promise<unknown>;
  // Karte wie card, dazu verglichen mit der des gebauten Ablaufs: Text und Knöpfe in de, en und ko, Stufe und der Satz der Aktion.
  sameCard(name: string, input: JsonObject, who?: Who, given?: Given): Promise<Parked>;
  // Ablehnung vor der Karte, wörtlich wie der Fehler-Knoten node des gebauten Ablaufs.
  sameRefusal(name: string, input: JsonObject, node: string, who?: Who, given?: Given): Promise<void>;
  // Der Agent wie der gebaute: Werkzeuge in Reihenfolge samt Texten, Feldern und festen Angaben, Kontext, Tore, Kostenname, leere Antwort, Runden, Gedächtnis,
  // Modell-Einstellung, Denk-Tiefe.
  // Seine Anweisung nennt nur Werkzeuge, die er hat, bei einem Berater auch die der anderen Agenten seines Pakets.
  sameAgent(differs?: RegExp): void;   // differs: gewollt anderer Teil einer Beschreibung, auf beiden Seiten ausgenommen
  // System-Prompt wie im Agenten-Knoten node des gebauten Ablaufs, samt Sprachregel; Rückgabe: nur der wechselnde Teil. given: siehe shippedFlow.
  sameTail(node: string, ctx: CallContext, given?: Given): Promise<string>;
  // Freigabe-Stufe im gebauten Ablauf.
  shippedTier(name: string): string | undefined;
  drop(): Promise<void>;
}

// pictures: Der Bild-Maler antwortet; jeder Auftrag steht in painted, jedes Bild als sendPhoto in sent. Ohne die Angabe kommt immer der Text.
export async function toolBench(pkg: PackageName, agent: string, o: { secrets?: Record<string, string>; http?: HttpClient; pictures?: true } = {}): Promise<ToolBench> {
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
  const built = (name: string): Node[] => builtNodes(pkg, tool(name).workflow);
  const shipped: ToolBench['shipped'] = (name, input, chat = OWNER, given = {}) =>
    shippedFlow(built(name), { ...Object.fromEntries(Object.entries(tool(name).def.fields as Fields).map(([f, d]) => [f, d.default ?? ''])), ...input, chat_id: String(chat) }, admin, given);

  const shippedTier = (name: string) => built(name).map((n) => n.parameters.workflowInputs?.value?.approval_tier).find(Boolean);

  return {
    db, admin, registry, alerts, sent, painted, log: rows, tool, context, result, card, shipped, shippedTier, drop,
    sameAgent(differs) {
      const { def, tools } = registry.agents.get(agent) ?? assert.fail(`${agent} nicht geladen: ${JSON.stringify(registry.problems)}`);
      const nodes = builtNodes(pkg, `agent.${agent}`);
      const one = (type: string) => nodes.find((n) => n.type.endsWith(type))?.parameters ?? assert.fail(`${type} fehlt`);
      const bound = (chatId: string) => tools.map((t) => {
        assert.ok('tool' in t, 'Agent als Werkzeug');
        return { ...t, fixed: typeof t.binding.fixed === 'function' ? t.binding.fixed({ chatId } as ReadContext) : t.binding.fixed ?? {} };
      });
      const own = bound(String(OWNER)).map((t) => toolSchema(t.binding.as ?? `tool_${t.tool.name}`, t.tool, { ...t.binding, fixed: t.fixed }, false));
      const theirs = nodes.filter((n) => /\.(postgresTool|toolWorkflow)$/.test(n.type));
      const common = (list: unknown[]) => list.map((s) => differs ? JSON.stringify(s).replace(differs, '') : s);
      assert.deepEqual(common(own), common(theirs.map(shippedTool)));
      // Feste Angaben, auch in den Chats der Tests. chat_id, user_message, service und scope ersetzt im Kern der Lauf oder das Werkzeug selbst;
      // '' versteckt nur ein Feld, und das zeigt schon der Vergleich darüber.
      for (const chatId of [String(OWNER), 'test_e2e_1', 'test_cc01']) {
        assert.deepEqual(bound(chatId).map((t) => Object.fromEntries(Object.entries(t.fixed).filter(([, v]) => v !== ''))),
          theirs.map((n) => Object.fromEntries(Object.entries(n.parameters.workflowInputs?.value ?? {}).filter(([k, v]) => v !== '' && !['chat_id', 'user_message', 'service', 'scope'].includes(k) && !v.includes('$fromAI('))
            .map(([k, v]) => [k, evaluate(v, { [`Start agent.${agent}`]: { chat_id: chatId } })]))), `feste Angaben in ${chatId}`);
      }
      const context = nodeOf(nodes, 'Load Agent Context').parameters.workflowInputs!.value!;
      assert.deepEqual({ agent_name: def.context.agentName, include_manifest: String(def.context.manifest), ...(def.context.audience ? { audience: def.context.audience } : {}) }, context);
      const gate = (name: string): boolean => nodes.some((n) => n.name === name);
      assert.deepEqual(def.gates, { packageActive: gate('Package active gate'), coreOnboarding: gate('Core onboarding gate') });
      assert.equal(def.usageName, /<<la-wf:(.+?)>>/.exec(one('.agent').options!.systemMessage!)?.[1]);
      const call = nodeOf(builtNodes('core', 'agent.orchestrator.main_route'), `Call 'agent.${agent}'`);
      // Agenten des Kerns ruft er ohne Vermittler, also ohne diese Angabe.
      assert.equal(String(def.emptyOk === true), call.parameters.workflowInputs!.value!.empty_ok ?? 'false', 'emptyOk');
      const model = one('.lmChatAnthropic').options!;
      const keys = [...JSON.stringify(nodes.filter((n) => n.type.endsWith('.modelSelector'))).matchAll(/\.json\.model\.(\w+)/g)].map((x) => x[1]);
      assert.deepEqual([...new Set(keys)], [def.model.configKey], 'Modell-Einstellung');
      const memory = one('.memoryPostgresChat');
      const rounds = one('.agent').options!.maxIterations!;
      for (const markers of [0, 1, 4, 30]) {
        const task = '[attachment file_id=x type=photo] '.repeat(markers);
        assert.equal(typeof def.maxIterations === 'function' ? def.maxIterations(task) : def.maxIterations, evaluate(rounds, {}, { $json: { task } }), `Runden bei ${markers} Anhängen`);
      }
      assert.deepEqual([def.model.maxTokens, def.model.effort, `agent.${def.memory?.name}_chat_memory`, def.memory?.turns],
        [model.maxTokensToSample, model.effort, memory.tableName, memory.contextWindowLength]);
      const contexts = join(PACKAGES, pkg, 'contexts');
      const file = readdirSync(contexts).find((f) => [`${agent}_instructions.md`, `${agent}_agent_instructions.md`].includes(f)) ?? assert.fail('Anweisung fehlt');
      const named = [...readFileSync(join(contexts, file), 'utf8').matchAll(/`(tool_\w+|postgres_select|load_context|web_search|expert_panel|read_plan|read_job_matches)`/g)].map((m) => m[1]!);
      assert.ok(named.length > 0, file);
      // Ein Berater verweist auch auf Werkzeuge, die ein anderer Agent seines Pakets hat.
      const others = def.context.audience === 'advisor' ? [...registry.agents.values()].filter((a) => a.package === pkg).flatMap((a) => a.tools) : [];
      const known = [...own.map((t) => t.name), ...others.map((t) => ('tool' in t ? t.binding.as ?? `tool_${t.tool.name}` : t.agent))];
      assert.deepEqual(named.filter((n) => !known.includes(n)), [], file);
    },
    async sameTail(node, ctx, given) {
      const nodes = builtNodes(pkg, `agent.${agent}`);
      const start = { chat_id: ctx.chatId, task: ctx.task };
      const rows: Given = { [`Start agent.${agent}`]: start, 'Load Agent Context': { system_prompt: 'BASE' }, ...given };
      const system_prompt = await shippedFlow(nodes, start, admin, rows)('Build Agent Input', 'system_prompt') as string;
      const want = await shippedFlow(nodes, start, admin, { $json: { system_prompt } })(node, 'systemMessage');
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
    async sameCard(name, input, who, given) {
      const parked = await card(name, input, who);
      const want = await shipped(name, { ...input, user_message: parked.ctx.task }, Number(parked.ctx.chatId), given)('Build Approval Summary', 'summary') as CardSummary;
      for (const lang of Object.keys(LOCALES)) assert.deepEqual(plain(renderCard(parked.request.summary, pkg, lang)), plain(renderCard(want, pkg, lang)), `${name} (${lang})`);
      assert.equal(parked.request.tier, shippedTier(name), `${name}: Stufe`);
      const { def } = tool(name);
      assert.ok('action' in def && fieldOf(built(name), 'Return cancelled', 'message').includes(`The same confirmation card for ${def.action} was already`), `${name}: Satz der Aktion`);
      return parked;
    },
    async sameRefusal(name, input, node, who = OWNER, given) {
      const ctx = typeof who === 'number' ? await context(who) : who;
      assert.deepEqual(await result(name, input, ctx), { ok: false, error: await shipped(name, { ...input, user_message: ctx.task }, Number(ctx.chatId), given)(node, 'error') }, name);
    },
  };
}
