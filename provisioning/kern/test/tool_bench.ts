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
import { secretsFor } from '../src/secrets.ts';
import { KernError } from '../src/types.ts';
import type { CallContext, CardSummary, Db, HttpClient, JsonObject, LoadedTool, PackageName, PendingWrite, Queryable, Registry, Sender, TelegramOut, ToolSchema } from '../src/types.ts';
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
interface Node { name: string; type: string; parameters: {
  query?: string; assignments?: { assignments: { name: string; value: string }[] };
  options?: { queryReplacement?: string; maxIterations?: number; maxTokensToSample?: number; effort?: string; systemMessage?: string };
  toolDescription?: string; description?: string; workflowInputs?: { value?: Record<string, string> }; tableName?: string; contextWindowLength?: number } }
export function builtNodes(pkg: PackageName, workflow: string): Node[] {
  const dir = join(PACKAGES, pkg, 'workflows');
  const files = readdirSync(dir).filter((f) => f.endsWith(`-${workflow}.json`));
  assert.equal(files.length, 1, `gebauter Ablauf ${workflow}`);
  return (json(join(dir, files[0]!)) as unknown as { nodes: Node[] }).nodes;
}
const nodeOf = (nodes: Node[], name: string): Node => nodes.find((n) => n.name === name) ?? assert.fail(`Knoten ${name} fehlt; es gibt: ${nodes.map((n) => n.name).join(', ')}`);
const fieldOf = (nodes: Node[], node: string, field: string): string =>
  nodeOf(nodes, node).parameters.assignments?.assignments.find((a) => a.name === field)?.value ?? assert.fail(`Feld ${field} fehlt in ${node}`);

// Ein Werkzeug-Knoten, wie das Modell ihn sieht. Felder stehen nur in $fromAI(Name, Beschreibung, Typ, Vorgabe); ohne Vorgabe sind sie Pflicht.
function shippedTool({ name, parameters: p }: Node): ToolSchema {
  const input_schema: ToolSchema['input_schema'] = { type: 'object', properties: {}, required: [], additionalProperties: false };
  const $fromAI = (field: string, description: string, type: string, ...fallback: unknown[]): string => {
    input_schema.properties[field] = { type, description } as ToolSchema['input_schema']['properties'][string];
    if (!fallback.length) input_schema.required.push(field);
    return '';
  };
  const $ = () => ({ item: { json: {} } });
  for (const value of [p.query, p.options?.queryReplacement, ...Object.values(p.workflowInputs?.value ?? {})]) {
    if (value?.includes('$fromAI(')) new Function('$fromAI', '$', `return (${value.replace(/^=\{\{/, '').replace(/\}\}$/, '')});`)($fromAI, $);
  }
  return { name, description: p.toolDescription ?? p.description ?? '', input_schema };
}

// Rechnet Felder des Ablaufs mit seinen eigenen Ausdrücken. Liest ein Ausdruck eine Abfrage, die noch nicht lief, wird sie geholt und der
// Ausdruck beginnt von vorn: So laufen genau die Abfragen, die das Feld braucht.
function shippedFlow(nodes: Node[], start: JsonObject, admin: Queryable): (node: string, field: string) => Promise<unknown> {
  const rows: Record<string, JsonObject> = { Start: start };
  async function evaluate(code: string): Promise<unknown> {
    for (;;) {
      let missing: string | undefined;
      const $ = (from: string) => {
        const row = rows[from];
        if (!row) { missing ??= from; throw new Error(`Knoten ${from} lief noch nicht`); }
        return { item: { json: row }, first: () => ({ json: row }) };
      };
      try { return new Function('$', `return (${code});`)($); } catch (err) { if (!missing) throw err; }
      rows[missing] = await query(missing);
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
  async function query(name: string): Promise<JsonObject> {
    const { query: sql, options } = nodeOf(nodes, name).parameters;
    assert.ok(sql && !name.includes('(atomic)'), `${name} ist keine Abfrage vor der Karte`);
    return await admin.one(sql.replace(/^=/, ''), [await expand(options?.queryReplacement ?? '')]) ?? assert.fail(`${name}: keine Zeile`);
  }
  return (node, field) => expand(fieldOf(nodes, node, field));
}

// ---- Werkbank -----------------------------------------------------------------------------------------------------
export interface Parked { request: PendingWrite; ctx: CallContext }
export interface Sent { method: string; chat: string; args: unknown[] }
type Who = number | CallContext;
export interface ToolBench {
  readonly db: Db; readonly admin: Queryable; readonly registry: Registry;
  // Werden nur gefüllt, nie geleert: Ein Test setzt .length = 0.
  readonly alerts: string[]; readonly sent: Sent[]; readonly log: LogRow[];
  tool(name: string): LoadedTool;
  // Ein neuer Lauf dieses Chats; change ersetzt einzelne Zugänge.
  context(chat?: number, change?: Partial<CallContext>): Promise<CallContext>;
  // Antwort ans Modell; eine Karte ist hier ein Fehler.
  result(name: string, input: JsonObject, who?: Who): Promise<JsonObject>;
  // Bis zur Karte; eine Antwort ohne Karte ist hier ein Fehler.
  card(name: string, input: JsonObject, who?: Who): Promise<Parked>;
  // Das Ja.
  commit(parked: Parked): Promise<JsonObject>;
  // Feld eines Knotens im gebauten Ablauf, mit derselben Eingabe gerechnet. Fehlende Felder sind dort ''.
  shipped(name: string, input: JsonObject, chat?: number): (node: string, field: string) => Promise<unknown>;
  // Karte wie card, dazu verglichen mit der des gebauten Ablaufs: Text und Knöpfe in de, en und ko, und der Satz der Aktion.
  sameCard(name: string, input: JsonObject, chat?: number): Promise<Parked>;
  // Ablehnung vor der Karte, wörtlich wie der Fehler-Knoten node des gebauten Ablaufs.
  sameRefusal(name: string, input: JsonObject, node: string, chat?: number): Promise<void>;
  // Der Agent wie der gebaute: Werkzeuge in Reihenfolge samt Texten und Feldern, Kontext, Tore, Kostenname, leere Antwort, Runden, Gedächtnis, Denk-Tiefe.
  sameAgent(): void;
  // Freigabe-Stufe im gebauten Ablauf.
  shippedTier(name: string): string | undefined;
  drop(): Promise<void>;
}

export async function toolBench(pkg: PackageName, agent: string, o: { secrets?: Record<string, string>; http?: HttpClient } = {}): Promise<ToolBench> {
  const { db, admin, drop } = await freshDb();
  await household(admin);
  const registry = await loadRegistry({ packagesDir: PACKAGES, log: () => {} });
  const { log, rows } = collectLog();
  const alerts: string[] = [];
  const sent: Sent[] = [];
  const runner = makeToolRunner({ registry, db, log, secrets: secretsFor(registry, (name) => o.secrets?.[name]), settlePausesMs: [0],
    alert: async (where, err) => { alerts.push(`${where}: ${err instanceof KernError ? err.code : String(err)}`); } });
  const tg = new Proxy({}, { get: (_target, method: string) => async (chat: string, ...args: unknown[]) => { sent.push({ method, chat, args }); return method === 'sendText' ? [1] : 1; } }) as TelegramOut;
  const unexpected = (what: string) => async (): Promise<never> => assert.fail(`unerwartet: ${what}`);

  const tool = (name: string): LoadedTool => registry.tools.get(`${pkg}:${name}`) ?? assert.fail(`${pkg}:${name} nicht geladen: ${JSON.stringify(registry.problems)}`);
  async function context(chat = OWNER, change: Partial<CallContext> = {}): Promise<CallContext> {
    const r = await admin.fn<{ run_id: string; sender: Sender }>('agent.fn_run_start', { kind: 'agent', name: agent, chat_id: String(chat), task: 'x' });
    return { runId: r.run_id, agent, package: pkg, chatId: String(chat), sender: r.sender, task: 'x', depth: 0, household: true, db, log, tg, signal: new AbortController().signal,
      http: o.http ?? { request: unexpected('HTTP-Aufruf') }, model: { create: unexpected('Modell-Aufruf'), close: async () => {} }, files: { fetch: unexpected('Datei') },
      secret: () => undefined, ...textAccess(db.as('host')), ...change };
  }
  async function call(name: string, input: JsonObject, who: Who = OWNER) {
    const ctx = typeof who === 'number' ? await context(who) : who;
    return { ctx, outcome: await runner.runTool(tool(name), input, ctx, 'toolu_1') };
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
  const shipped: ToolBench['shipped'] = (name, input, chat = OWNER) =>
    shippedFlow(built(name), { ...Object.fromEntries(Object.keys(tool(name).def.fields).map((f) => [f, ''])), ...input, chat_id: String(chat) }, admin);

  return {
    db, admin, registry, alerts, sent, log: rows, tool, context, result, card, shipped, drop,
    shippedTier: (name) => built(name).map((n) => n.parameters.workflowInputs?.value?.approval_tier).find(Boolean),
    sameAgent() {
      const { def, tools } = registry.agents.get(agent) ?? assert.fail(`${agent} nicht geladen: ${JSON.stringify(registry.problems)}`);
      const nodes = builtNodes(pkg, `agent.${agent}`);
      const one = (type: string) => nodes.find((n) => n.type.endsWith(type))?.parameters ?? assert.fail(`${type} fehlt`);
      const own = tools.map((t) => ('tool' in t ? toolSchema(t.binding.as ?? `tool_${t.tool.name}`, t.tool, t.binding, false) : assert.fail(`Agent ${t.agent} als Werkzeug`)));
      assert.deepEqual(own, nodes.filter((n) => /\.(postgresTool|toolWorkflow)$/.test(n.type)).map(shippedTool));
      const context = nodeOf(nodes, 'Load Agent Context').parameters.workflowInputs!.value!;
      assert.deepEqual({ agent_name: def.context.agentName, include_manifest: String(def.context.manifest), ...(def.context.audience ? { audience: def.context.audience } : {}) }, context);
      const gate = (name: string): boolean => nodes.some((n) => n.name === name);
      assert.deepEqual(def.gates, { packageActive: gate('Package active gate'), coreOnboarding: gate('Core onboarding gate') });
      assert.equal(def.usageName, /<<la-wf:(.+?)>>/.exec(one('.agent').options!.systemMessage!)?.[1]);
      const call = nodeOf(builtNodes('core', 'agent.orchestrator.main_route'), `Call 'agent.${agent}'`);
      assert.equal(String(def.emptyOk === true), call.parameters.workflowInputs!.value!.empty_ok, 'emptyOk');
      const model = one('.lmChatAnthropic').options!;
      const memory = one('.memoryPostgresChat');
      assert.deepEqual([def.maxIterations, def.model.maxTokens, def.model.effort, `agent.${def.memory?.name}_chat_memory`, def.memory?.turns],
        [one('.agent').options!.maxIterations, model.maxTokensToSample, model.effort, memory.tableName, memory.contextWindowLength]);
    },
    commit: async ({ request, ctx }) => await runner.commit(request, ctx) as JsonObject,
    async sameCard(name, input, chat) {
      const parked = await card(name, input, chat);
      const want = await shipped(name, input, chat)('Build Approval Summary', 'summary') as CardSummary;
      for (const lang of Object.keys(LOCALES)) assert.deepEqual(plain(renderCard(parked.request.summary, pkg, lang)), plain(renderCard(want, pkg, lang)), `${name} (${lang})`);
      const { def } = tool(name);
      assert.ok('action' in def && fieldOf(built(name), 'Return cancelled', 'message').includes(`The same confirmation card for ${def.action} was already`), `${name}: Satz der Aktion`);
      return parked;
    },
    async sameRefusal(name, input, node, chat) {
      assert.deepEqual(await result(name, input, chat), { ok: false, error: await shipped(name, input, chat)(node, 'error') }, name);
    },
  };
}
