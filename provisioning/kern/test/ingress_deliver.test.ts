// Ende eines Laufs aus dem Eingang: Was geht in welcher Reihenfolge hinaus? Die Funktionen der Datenbank sind echt, die Agenten erfunden;
// Runner, Menüs und Telegram schreiben nur mit. Unten die Karte der offenen Frage, auch gegen den gebauten n8n-Ablauf, und die Weiter-Karte.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { after, beforeEach, test } from 'node:test';
import type { LevelResult } from '../src/agent.ts';
import { textAccess } from '../src/card_text.ts';
import { handoffTask } from '../src/ingress/callbacks/handoff.ts';
import { finishTurn, stickerSender } from '../src/ingress/deliver.ts';
import { buildPrompt, sendDuePrompt } from '../src/ingress/due_prompt.ts';
import type { DuePrompt } from '../src/ingress/due_prompt.ts';
import { HANDED_OVER } from '../src/ingress/net.ts';
import { replyIn } from '../src/ingress/turn.ts';
import type { Turn } from '../src/ingress/turn.ts';
import type { DeliverDeps, ManifestView } from '../src/ingress/types.ts';
import { KernError } from '../src/types.ts';
import type { Db, FnName, HttpRequest, InlineButton, Json, JsonObject, Queryable, RunOutcome, RunRequest, SendOptions, StepNote } from '../src/types.ts';
import { collectLog, freshDb, household, OWNER, PARTNER, REPO, runSql, seedRegistries, text } from './helpers.ts';
import { coreValues } from './tool_bench.ts';

const { db, admin, drop } = await freshDb();
after(drop);
const values = coreValues('ingress_deliver');
after(() => { values.check(); });
await household(admin);
await seedRegistries(admin, 'career');
await runSql(db, `CREATE FUNCTION core.fn_kern_prompt(p jsonb) RETURNS jsonb LANGUAGE sql AS 'SELECT p';
  INSERT INTO core.prompt_kinds (kind, answer_fn, package) VALUES ('kern', 'core.fn_kern_prompt', 'core')`);

// rat berät und gibt Einträge an buch ab; uhr hat kein Recht auf Knöpfe.
const manifests: ManifestView = {
  routed: [['rat', true], ['buch', false], ['uhr', false], ['guide', false]].map(([name, emptyOk]) => ({ name: name as string, package: 'demo', description: '', audience: 'all', emptyOk: emptyOk as boolean })),
  attachmentFallback: 'buch', handoffAgent: new Map([['rat', 'buch']]), advisors: new Map([['rat', { domain: 'finance', agent: 'rat', handoffAgent: 'buch', planStep: true }]]),
  onboardingAgent: new Map(), commands: new Map(), languages: [], nextStepOrder: ['core:household', 'career:profile_basics'], planOrder: [],
};
const DE = replyIn('de');
const HAND = 'Ich gebe das an die Buchhaltung weiter.';
const OPEN = text('core.orch.handover_open');
const GONE = text('core.orch.agent_unavailable');

type Seen = [string, ...unknown[]];
interface Options {
  chat?: number; turn?: Partial<Turn>;
  // Antworten der Läufe, die finishTurn selbst startet; ohne Angabe entsteht keiner.
  next?: LevelResult[];
  // Der Dienst hält an: Es entsteht kein Lauf mehr.
  stopping?: true;
  // Lehnt eine Nachricht ab: Text oder Knöpfe treffen zu.
  refuse?(body: string, buttons: boolean): boolean;
  noReaction?: true;
  menuFails?: true;
  sql?(sql: string): void;
  http?(req: HttpRequest): { status: number; body: Buffer; json?(): Json };
}
const WATCHED: Partial<Record<FnName, (p: JsonObject) => Seen>> = {
  'agent.fn_finish_turn': () => ['finish'], 'agent.fn_set_dispatch_followup': (p) => ['bind', p.agent], 'core.fn_release_handoff_tasks': (p) => ['release', p.task_ids],
};
const buttonsOf = (buttons: InlineButton[][] = []) => (buttons.length ? [buttons.map((r) => r.map((b) => b.text))] : []);

function bench(o: Options = {}) {
  const seen: Seen[] = [];
  let photos = 78;
  const started: RunRequest[] = [];
  const next = [...o.next ?? []];
  // Womit die Datenbank nach der fälligen Karte gefragt wird.
  const asked: JsonObject[] = [];
  // Zu wessen Plan der nächste Schritt gehören soll.
  const rolled: (string | undefined)[] = [];
  const { log, rows } = collectLog();
  const watch = (q: Queryable): Queryable => ({
    many: (sql, params) => q.many(sql, params), one: async (sql, params) => { o.sql?.(sql); return q.one(sql, params); },
    fn: async (name, p) => { if (name === 'core.fn_next_chat_prompt') asked.push(p); const row = WATCHED[name]?.(p); if (row) seen.push(row); return q.fn(name, p); },
  });
  const said = (chat: string, body: string, opts: SendOptions = {}): void => {
    if (o.refuse?.(body, !!opts.buttons?.length)) throw new KernError('telegram', 'tg_400', { status: 400 });
    seen.push([opts.forceReply ? 'note' : opts.unasked ? 'still' : 'send', ...(Number(chat) === (o.chat ?? OWNER) ? [] : [Number(chat)]), body, ...buttonsOf(opts.buttons)]);
  };
  const d = {
    db: { ...db, as: (role: Parameters<Db['as']>[0]) => watch(db.as(role)) }, log, manifests, ownerChatId: String(OWNER), ...textAccess(db.as('host')), painterUrl: 'http://painter.invalid',
    tg: {
      sendText: async (chat: string, body: string, opts?: SendOptions) => { said(chat, body, opts); return [77]; },
      sendPhoto: async (_chat: string, png: Buffer, opts: SendOptions & { caption: string }) => { if (o.refuse?.(opts.caption, true)) throw new KernError('telegram', 'tg_400', { status: 400 }); seen.push(['photo', String(png), opts.caption, ...buttonsOf(opts.buttons)]); return photos++; },
      react: async (_chat: string, id: number, emoji: string) => { seen.push(['react', id, emoji]); return !o.noReaction; },
      editText: async (_chat: string, id: number, html: string) => { seen.push(['edit', id, html]); return true; },
      editCaption: async (_chat: string, id: number, html: string) => { seen.push(['caption', id, html]); return true; },
    },
    http: { request: async (req: HttpRequest) => o.http!(req) },
    thinking: { open: async () => { seen.push(['think']); }, close: async () => { seen.push(['quiet']); } },
    menus: { rolloutNext: async (p: { footerKey: string; skip: boolean; agent?: string }) => { rolled.push(p.agent); seen.push(['plan', p.skip]); assert.equal(p.footerKey, ''); }, onboarding: async (_chat: string, _area: string, done: unknown) => { if (o.menuFails) throw new KernError('telegram', 'tg_unreachable'); seen.push(['menu', done]); } },
    sticker: async (_chat: string, name: string) => { seen.push(['sticker', name]); },
    // Wie der Runner: Zeile anlegen, rechnen, finishTurn rufen, erst dann zurückkommen.
    runner: { async start(req: RunRequest): Promise<RunOutcome> {
      started.push(req);
      const result = next.shift();
      if (!result) return o.stopping ? { status: 'failed', run_id: '', code: 'stopped' } : { status: 'refused', error: 'unknown_agent' };
      seen.push(['run', req.agent]);
      await finish(req.agent, req.task, req.turn!, result);
      return result.kind === 'failed' ? { status: 'failed', run_id: req.run_id!, code: result.code } : { status: 'done', run_id: req.run_id!, output: result.output ?? '', steps: [] };
    } },
  } as unknown as DeliverDeps;
  const chat = String(o.chat ?? OWNER);
  async function finish(agent: string, task: string, turn: Turn, result: LevelResult, before?: (runId: string) => Promise<void>): Promise<void> {
    const runId = await runRow(agent, task, chat, turn);
    await before?.(runId);
    await finishTurn(turn, result, { runId, sender: { chat_id: chat, person_id: chat === String(OWNER) ? 'kern_erika' : 'kern_lena', role: 'owner', is_owner: chat === String(OWNER), lang: 'de' } }, d);
    const { turn: left } = (await admin.one<{ turn: Turn | null }>('SELECT turn FROM agent.runs WHERE run_id = $1', [runId]))!;
    assert.equal(left === null, !o.stopping, 'die Antwort gilt als gesendet');
  }
  return { d, seen, asked, rolled, started, log: rows, finish };
}
const runRow = async (agent: string, task: string, chat: string, turn: Turn): Promise<string> => (await admin.one<{ run_id: string }>(
  "INSERT INTO agent.runs (kind, name, chat_id, task, deliver, state, finished_at, turn) VALUES ('agent', $1, $2, $3, 'telegram', 'done', now(), $4::jsonb) RETURNING run_id", [agent, chat, task, JSON.stringify(turn)]))!.run_id;
// Beginn des Laufs: Was der Test vorher anlegt, hat dieser Lauf angelegt (außer queue mit old).
const BEGUN = (): string => new Date(Date.now() - 60_000).toISOString();
const turnOf = (mode: Turn['mode'], more: Partial<Turn> = {}): Turn =>
  ({ v: 1, mode, update_id: 71, message_id: 710, run_at: BEGUN(), lang: 'de', smalltalk: null, has_file: false, next: null, previous: null, ...more });
const done = (output: string, steps: StepNote[] = [], end?: 'exhausted' | 'failed'): LevelResult => ({ kind: 'done', output, steps, ...(end ? { end } : {}) });
const failed = (code = 'internal_error'): LevelResult => ({ kind: 'failed', code, open: false });
const by = (agent: string, output: string, id = 'toolu_1'): StepNote => ({ id, tool: `Call_agent_${agent}`, input: {}, result: { output }, ok: true });
const net = (agent: string, output: string): StepNote => by(agent, output, 'toolu_handover_00000001');

// Fertig = alles bis fn_finish_turn; danach Karte und Plan-Schritte.
async function deliver(mode: Turn['mode'], agent: string, result: LevelResult, o: Options & { task?: string; before?(runId: string): Promise<void> } = {}) {
  const b = bench(o);
  await b.finish(agent, o.task ?? 'Bitte', turnOf(mode, o.turn), result, o.before);
  // Die Anzeige endet vor der ersten Nachricht; wo genau, prüft ein eigener Fall.
  return { ...b, all: b.seen, seen: b.seen.filter(([what]) => what !== 'quiet') };
}

const DUE = 'Fällige Frage?';
const queue = (card: JsonObject = { lines: [{ kind: 'text', text: DUE }] }, more: { agent?: string; status?: string; chat?: number; old?: true } = {}): Promise<{ id: string } | null> => admin.one<{ id: string }>(
  `INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options, created_at) VALUES ($1, 'kern_erika', $2, 'kern', $3, $4::jsonb, '[{"key": "yes", "label": "Ja"}, {"key": "no", "label": "Nein"}]', now() - $5::interval) RETURNING id`,
  [String(more.chat ?? OWNER), more.agent ?? 'agent.rat', more.status ?? 'queued', JSON.stringify(card), more.old ? '1 hour' : '0']);
const CARD: Seen = ['send', DUE, [['Ja', 'Nein']]];
beforeEach(async () => {
  for (const table of ['agent.chat_prompts', 'agent.runs', 'agent.dispatch_followup', 'agent.reaction_log', 'agent.handoff_tasks', 'core.notification_state']) await admin.many(`DELETE FROM ${table}`);
});

// ---- Verteiler ----------------------------------------------------------------------------------------------------
const router = (result: LevelResult, o?: Parameters<typeof deliver>[3]) => deliver('router', 'orchestrator', result, o);

test('Verteiler: Antwort, dann Lauf fertig, dann fällige Karte, dann Plan-Schritte', async () => {
  await queue();
  const r = await router(done('FRAME', [by('buch', 'Gebucht.')]));
  assert.deepEqual(r.seen, [['send', 'Gebucht.'], ['finish'], CARD, ['plan', true]]);
  assert.deepEqual(r.log.filter((l) => l.event === 'ingress_step').map((l) => l.fields.step), ['composed', 'reply_sent', 'turn_finished', 'due_prompt']);
  assert.deepEqual((await admin.one('SELECT status, message_id::int AS id, payload FROM agent.chat_prompts')), { status: 'open', id: 77, payload: { photo: false } });
});

for (const [name, result, seen] of [
  ['Frage am Ende: keine Plan-Schritte', done('Meinst du heute?'), [['send', 'Meinst du heute?'], ['finish'], ['plan', true]]],
  ['ohne Karte und ohne Frage kommen die Plan-Schritte', done('Gern.'), [['send', 'Gern.'], ['finish'], ['plan', false]]],
  ['niemand übernahm', done('FRAME', [by('uhr', `${HAND}\nHANDOVER: niemand`)]), [['send', OPEN], ['finish'], ['plan', true]]],
  ['bewusstes Schweigen', done('FRAME', [by('uhr', 'NO_REPLY')]), [['finish'], ['plan', true]]],
  ['nur eine Reaktion', done('REACT LOVE'), [['react', 710, '❤'], ['finish'], ['plan', true]]],
  ['Absage mit Text wie eine Antwort', { kind: 'refused', error: 'package_inactive', output: 'Gerade nicht.' }, [['send', 'Gerade nicht.'], ['finish'], ['plan', false]]],
  ['Fehler ohne Speichern', failed(), [['send', text('core.orch.relay_empty')], ['finish'], ['plan', false]]],
  ['Runden-Grenze', done('', [by('buch', 'Teil eins.')], 'exhausted'), [['send', text('core.orch.step_limit')], ['finish'], ['plan', false]]],
] as [string, LevelResult, Seen[]][]) {
  test(`Verteiler: ${name}`, async () => { assert.deepEqual((await router(result)).seen, seen); });
}

test('Verteiler: Steht OPEN_ITEMS allein auf einer Zeile, kommt statt ihrer die Liste, auch neben einem Netz-Lauf, wie im gebauten Knoten „Open list asked?“', async () => {
  const { m } = (await db.as('host').one<{ m: { text: string } }>('SELECT core.fn_open_items_message($1) AS m', [String(OWNER)]))!;
  for (const [output, asked, steps, bound] of [
    ['OPEN_ITEMS', true, []], ['NOFRAME\n`OPEN_ITEMS`', true, []], ['Das ist OPEN_ITEMS.', false, []], ['OPEN_ITEMS', false, [by('buch', 'Gebucht.')]],
    ['OPEN_ITEMS', true, [net('buch', `${HAND}\nHANDOVER: niemand`)], ''], ['OPEN_ITEMS', true, [net('buch', 'Gebucht.')], 'agent.buch'],
  ] as [string, boolean, StepNote[], string?][]) {
    const r = await router(done(output, steps));
    const built = await values.recorded(`Offene Liste: ${JSON.stringify(output)} nach ${steps.map((s) => s.id).join() || 'nichts'}`);
    assert.equal(built, String(asked), output);
    if (asked) assert.deepEqual(r.seen, [['send', m.text], ...(bound === undefined ? [] : [['bind', bound]]), ['finish'], ['plan', true]], output);
    else assert.notEqual(r.seen[0]![1], m.text, output);
  }
});

test('Verteiler: Die zugesagte Reaktion kam nicht an, dann ein fester Satz', async () => {
  assert.deepEqual((await router(done('REACT LOVE'), { noReaction: true })).seen, [['react', 710, '❤'], ['send', text('core.orch.react_fallback')], ['finish'], ['plan', true]]);
});

test('Verteiler: Ein Berater schlug eine Karte vor; fehlt sie, sagt es ein fester Satz', async () => {
  const quiet = done('FRAME', [by('rat', '')]);
  const missing: Seen[] = [['finish'], ['send', text('core.orch.relay_empty')], ['plan', true]];
  assert.deepEqual((await router(quiet)).seen, missing);
  // Seine wartende Karte antwortet, auch eine ältere; die schon gezeigte eines anderen bleibt, wo sie ist.
  for (const more of [{}, { old: true }] as const) {
    await admin.many('DELETE FROM agent.chat_prompts');
    await queue(undefined, more);
    assert.deepEqual((await router(quiet)).seen, [['finish'], CARD, ['plan', true]], JSON.stringify(more));
  }
  await admin.many("UPDATE agent.chat_prompts SET agent = 'agent.buch', status = 'open', sent_at = now() - interval '30 minutes'");
  assert.deepEqual((await router(quiet)).seen, missing);
});

test('Verteiler: Antwort mit Knöpfen geht samt Knöpfen hinaus, die fällige Karte wartet', async () => {
  await queue(undefined, { chat: PARTNER });
  await admin.many("UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,1,persona}', '\"butler\"') WHERE name = 'family'");
  const ask = (output: string) => done('FRAME', [by('buch', output)]);
  const b = await router(ask('Ab wann?\nCHOICES Heute | Morgen'), { chat: PARTNER });
  assert.deepEqual(b.seen, [['finish'], ['send', 'Ab wann?', [['Heute', 'Morgen']]], ['plan', true]]);
  assert.deepEqual(await admin.many("SELECT key FROM core.notification_state WHERE source = 'persona_greet'"), [], 'der Tagesgruß ist nicht verbraucht');
  assert.deepEqual(await admin.many('SELECT agent, kind, status FROM agent.chat_prompts ORDER BY id'), [{ agent: 'agent.rat', kind: 'kern', status: 'queued' }, { agent: 'agent.buch', kind: 'choice', status: 'open' }]);
  await admin.many('DELETE FROM agent.chat_prompts');
  // Die Funktion lehnt gleiche Optionen ab, Telegram die Knöpfe.
  const framed = (await router(ask('Ab wann?\nCHOICES Heute | heute'), { chat: PARTNER })).seen;
  assert.match(String(framed[0]![1]), /^\S[^]*\n\nAb wann\?$/, 'Rahmensatz der Persona');
  assert.deepEqual(framed.slice(1), [['finish'], ['plan', true]]);
  assert.deepEqual((await router(ask('Ab wann?\nCHOICES Heute | Morgen'), { chat: PARTNER, refuse: (_body, buttons) => buttons })).seen, [['finish'], ['send', 'Ab wann?'], ['plan', true]]);
  // Nach zehn Minuten gilt sie als verloren.
  await admin.many("UPDATE agent.chat_prompts SET created_at = now() - interval '12 minutes'");
  await queue(undefined, { chat: PARTNER });
  assert.ok((await router(done('Gern.'), { chat: PARTNER })).seen.some(([what, body]) => what === 'send' && body === DUE), 'die abgelehnte Auswahl hält die nächste Frage nicht auf');
});

test('Verteiler: Knopf zum nächsten Schritt nur, wenn er noch derselbe ist, und nach einem Gruß nicht zweimal', async () => {
  const step = await admin.fn<{ button: string; callback: string; state: string; generation: number }>('core.fn_get_next_step', { chat_id: String(OWNER), order: manifests.nextStepOrder, plan_order: [] });
  const next = { callback: step.callback, state: step.state, generation: step.generation };
  const go = async (o: Options, body = 'Gern.') => (await router(done(`${body}\nNEXT_STEP`), o)).seen[0]!;
  assert.deepEqual(await go({ turn: { next: { ...next, callback: 'onboarding:career:other' } } }), ['send', 'Gern.']);
  assert.deepEqual(await go({}), ['send', 'Gern.']);
  const long = 'Gern. '.repeat(600).trim();
  assert.deepEqual(await go({ turn: { next } }, long), ['send', long]);
  // Auf einen Gruß bietet die Datenbank ihn nicht beliebig oft an.
  const greeted = { turn: { next, smalltalk: 'greeting' } };
  assert.deepEqual(await go(greeted), ['send', 'Gern.', [[step.button]]]);
  assert.deepEqual(await go(greeted), ['send', 'Gern.'], 'schon angeboten');
  await admin.many('DELETE FROM core.notification_state');
  assert.deepEqual(await go({ turn: { next }, refuse: (_body, buttons) => buttons }), ['send', 'Gern.'], 'ohne Knopf, wenn Telegram ihn ablehnt');
});

test('Verteiler: Sticker vor dem Gruß; scheitern die Extras, kommt die Antwort trotzdem', async () => {
  const hello = { task: 'Hallo', turn: { smalltalk: 'greeting' } };
  assert.deepEqual((await router(done('Hallo Erika!'), { ...hello, sql: (sql) => { if (sql.includes('fn_claim_persona_sticker')) throw new KernError('db', 'db_error'); } })).seen, [['send', 'Hallo Erika!'], ['finish'], ['plan', false]]);
  assert.deepEqual((await router(done('Hallo Erika!'), { task: 'Hallo' })).seen, [['send', 'Hallo Erika!'], ['finish'], ['plan', false]], 'gesprochen, nicht getippt');
  assert.deepEqual((await router(done('Hallo Erika!'), hello)).seen, [['sticker', 'neutral_hallo'], ['send', 'Hallo Erika!'], ['finish'], ['plan', false]]);
});

test('Verteiler: Nach einem Netz-Lauf gehört die nächste Antwort dem Ziel, wenn es selbst geantwortet hat', async () => {
  const hand = by('rat', `${HAND}\nHANDOVER`);
  const bound = async (...steps: StepNote[]) => (await router(done('FRAME', steps))).seen.filter(([what]) => what === 'bind');
  assert.deepEqual(await bound(hand, net('buch', 'Ab wann?')), [['bind', 'agent.buch']]);
  assert.deepEqual(await bound(by('uhr', HAND + '\nHANDOVER: rat'), net('rat', '')), [['bind', 'agent.rat']], 'leere Antwort eines Beraters');
  assert.deepEqual(await bound(hand, net('buch', 'Nicht ich.\nHANDOVER: uhr')), [['bind', '']]);
  assert.deepEqual(await bound(hand, { ...net('buch', GONE), result: { ok: false, error: 'overloaded', output: GONE }, ok: false }), [['bind', '']]);
  assert.deepEqual(await bound(by('buch', 'Gut.')), []);
});

const saved = { before: (runId: string) => admin.many(`INSERT INTO agent.run_steps (run_id, seq, kind, name, ref, ok) SELECT $1, n, k, 'tool_x', 'toolu_1', true FROM unnest(ARRAY['card', 'write_finished']) WITH ORDINALITY AS t(k, n)`, [runId]).then(() => {}) };
test('Gescheiterter Lauf: Bei gesperrtem Anbieter nur dessen Meldung; schon Gespeichertes wird gesagt', async () => {
  await queue();
  const pause = (await router(failed('credit_empty'))).seen;
  assert.ok(pause.length >= 2 && pause.every(([what], i) => what === (i === pause.length - 1 ? 'finish' : 'send')), JSON.stringify(pause));
  await admin.many('DELETE FROM agent.chat_prompts');
  const turn: Partial<Turn> = { net: { from: 'rat', sentence: HAND, cut: true, rest: '' }, handoff: { domain: 'finance', ids: [], tasks: [] } };
  for (const [mode, result] of [['router', failed()], ['router', done('', [], 'failed')], ['advisor', failed()], ['advisor_net', failed()], ['onboarding', failed()], ['handoff', failed()]] as const) {
    assert.deepEqual((await deliver(mode, mode === 'router' ? 'orchestrator' : 'rat', result, { ...saved, turn })).seen.find(([what]) => what === 'send'), ['send', text('core.run.interrupted_saved')], mode);
  }
});

// ---- Befehle und Einrichtung ----------------------------------------------------------------------------------------
for (const [name, mode, result, seen] of [
  ['Befehl', 'command', done('Die Liste.'), [['send', 'Die Liste.'], ['finish'], ['plan', false]]],
  ['Befehl ohne Antwort', 'command', done(''), [['send', GONE], ['finish'], ['plan', false]]],
  ['Befehl, bewusst still', 'command', done('NO_REPLY'), [['finish'], ['plan', false]]],
  ['Befehl gescheitert', 'command', failed(), [['send', GONE], ['finish'], ['plan', false]]],
  ['Befehl, und niemand übernimmt', 'command', done(`${HAND}\nHANDOVER: buch`), [['send', OPEN], ['finish'], ['plan', true]]],
  ['Einrichtung bindet die nächste Antwort', 'onboarding', done('Welches Konto?\nCHOICES a | b'), [['send', 'Welches Konto?'], ['bind', 'agent.uhr'], ['finish'], ['plan', false]]],
  ['Einrichtung, und niemand übernimmt', 'onboarding', done(`Teil eins. Rest offen.\nHANDOVER: buch`), [['send', `${text('core.orch.handover_part')}\nTeil eins. Rest offen.`], ['bind', ''], ['finish'], ['plan', true]]],
  ['Einrichtung gesperrt für dieses Mitglied', 'onboarding', { kind: 'refused', error: 'household_only', output: 'Das macht Erika.' }, [['send', 'Das macht Erika.'], ['bind', ''], ['finish'], ['plan', false]]],
  ['Plan im Allgemeinen', 'plain', done('Dein Überblick.'), [['send', 'Dein Überblick.'], ['bind', 'agent.uhr'], ['finish'], ['plan', false]]],
] as [string, Turn['mode'], LevelResult, Seen[]][]) {
  test(name, async () => { assert.deepEqual((await deliver(mode, 'uhr', result)).seen, seen); });
}

test('Einrichtung und Plan im Allgemeinen: Endet der Berater leer oder bewusst still, kommt nur seine Karte', async () => {
  for (const mode of ['onboarding', 'plain'] as const) for (const output of ['', 'NO_REPLY']) {
    await admin.many('DELETE FROM agent.chat_prompts');
    await queue();
    assert.deepEqual((await deliver(mode, 'rat', done(output))).seen, [['bind', 'agent.rat'], ['finish'], CARD, ['plan', true]], `${mode} ${output}`);
  }
});

// ---- Alle Knopf-Wege ------------------------------------------------------------------------------------------------
test('Knopf: Die nächste Nachricht gehört dem getippten Agenten, auch nach einem Fehler, und der Verteiler sieht den Lauf', async () => {
  await admin.many('CREATE TABLE IF NOT EXISTS agent.orchestrator_chat_memory (id serial PRIMARY KEY, session_id varchar(255) NOT NULL, message jsonb NOT NULL)');
  const handoff = { domain: 'finance', ids: [], tasks: [] };
  const locked: LevelResult = { kind: 'refused', error: 'household_only', output: 'Das macht Erika.' };
  for (const [mode, agent, result, bound, said] of [
    ['advisor', 'rat', done('Mein Rat.'), 'agent.rat', 'Mein Rat.'], ['onboarding', 'uhr', done('Welches Konto?'), 'agent.uhr', 'Welches Konto?'], ['handoff', 'buch', done('Drin.'), 'agent.buch', 'Drin.'],
    ['advisor', 'rat', failed(), 'agent.rat', GONE], ['onboarding', 'uhr', failed(), 'agent.uhr', GONE], ['plain', 'uhr', failed(), 'agent.uhr', GONE], ['handoff', 'buch', failed(), 'agent.buch', GONE],
    ['advisor', 'rat', failed('credit_empty'), 'agent.rat', null], ['advisor_net', 'buch', failed('credit_empty'), null, null], ['command', 'uhr', failed('credit_empty'), 'agent.guide', null], ['advisor', 'rat', locked, null, null],
  ] as [Turn['mode'], string, LevelResult, string | null, string | null][]) {
    await admin.many('DELETE FROM agent.orchestrator_chat_memory');
    await admin.fn('agent.fn_set_dispatch_followup', { chat_id: String(OWNER), agent: 'agent.guide' });
    await deliver(mode, agent, result, { turn: { handoff } });
    const rows = await admin.many<{ m: JsonObject }>('SELECT message AS m FROM agent.orchestrator_chat_memory WHERE session_id = $1 ORDER BY id', [String(OWNER)]);
    const seen = [await admin.fn('agent.fn_take_dispatch_followup', { chat_id: String(OWNER) }), rows.map(({ m }) => [m.type, ...(m.type === 'tool' ? [m.name, JSON.parse(String(m.content))] : [])])];
    assert.deepEqual(seen, [bound, said === null ? [] : [['human'], ['ai'], ['tool', `Call_agent_${agent}_`, [{ output: said }]], ['ai']]], `${mode} ${JSON.stringify(result)}`);
  }
});

test('Fällige Karte: Einen pausierten Stapel holt nur derselbe Berater, wenn er schweigt; unter eine Antwort kommt nie eine ältere Karte', async () => {
  for (const [mode, agent, result, comes] of [
    ['router', 'orchestrator', done('FRAME', [by('rat', '')]), true], ['router', 'orchestrator', done('FRAME', [by('rat', 'Gut.')]), false], ['router', 'orchestrator', done('FRAME', [by('buch', 'Gut.')]), false],
    ['advisor', 'rat', done(''), true], ['advisor', 'rat', done('Gut.'), false], ['advisor', 'rat', failed(), false], ['advisor', 'rat', done('NO_REPLY'), false],
  ] as [Turn['mode'], string, LevelResult, boolean][]) {
    await admin.many('DELETE FROM agent.chat_prompts');
    const ids = [(await queue(undefined, { old: true }))!.id, (await queue(undefined, { old: true }))!.id];
    await admin.many('UPDATE agent.chat_prompts SET batch_id = $1 WHERE id = ANY ($2::bigint[])', [randomUUID(), ids]);
    await admin.many(`UPDATE agent.chat_prompts SET status = 'answered', answer_key = 'pause', payload = '{"role": "overview"}', decided_at = now() - interval '1 hour' WHERE id = $1`, [ids[0]]);
    assert.equal((await deliver(mode, agent, result)).seen.some(([, body]) => body === DUE), comes, `${mode} ${agent} ${JSON.stringify(result)}`);
  }
  await admin.many('DELETE FROM agent.chat_prompts');
  await queue(undefined, { status: 'open', old: true });
  await admin.many("UPDATE agent.chat_prompts SET sent_at = now() - interval '30 minutes', message_id = 55");
  assert.deepEqual((await router(done('REACT LOVE'))).seen, [['react', 710, '❤'], ['finish'], ['plan', true]]);
  assert.deepEqual((await router(done('Gern.'))).seen, [['send', 'Gern.'], ['finish'], ['plan', false]]);
  assert.deepEqual((await router(done('FRAME', [by('rat', '')]))).seen, [['finish'], CARD, ['edit', 55, DUE], ['plan', true]], 'sie zieht nach unten um');
});

// ---- Berater-Kette --------------------------------------------------------------------------------------------------
test('Berater-Knopf: Antwort, Bindung, dann die fällige Karte', async () => {
  await queue();
  assert.deepEqual((await deliver('advisor', 'rat', done('Mein Rat.'))).seen, [['send', 'Mein Rat.'], ['bind', 'agent.rat'], ['finish'], CARD, ['plan', true]]);
  await admin.many('DELETE FROM agent.chat_prompts');
  assert.deepEqual((await deliver('advisor', 'rat', done(''))).seen, [['bind', 'agent.rat'], ['finish'], ['send', text('core.orch.relay_empty')], ['plan', true]], 'nie Stille');
  assert.deepEqual((await deliver('advisor', 'rat', done('NO_REPLY'))).seen, [['bind', 'agent.rat'], ['finish'], ['plan', false]], 'bewusst still');
});

test('Berater-Knopf: Der Fach-Agent bietet selbst Knöpfe an und behält sie', async () => {
  await queue();
  const r = await deliver('advisor', 'buch', done('Ab wann?\nCHOICES Heute | Morgen'));
  assert.deepEqual(r.seen, [['send', 'Ab wann?', [['Heute', 'Morgen']]], ['bind', 'agent.buch'], ['finish'], ['plan', true]]);
  assert.equal(r.log.filter((l) => l.fields.step === 'choice_sent' && l.fields.mode === 'advisor').length, 1);
  assert.deepEqual(await admin.many("SELECT agent FROM agent.chat_prompts WHERE kind = 'choice' AND status = 'open'"), [{ agent: 'agent.buch' }]);
  await admin.many('DELETE FROM agent.chat_prompts');
  for (const o of [{ output: 'Ab wann?\nCHOICES Heute | heute' }, { output: 'Ab wann?\nCHOICES Heute | Morgen', refuse: (_body: string, buttons: boolean) => buttons }]) {
    assert.deepEqual((await deliver('advisor', 'buch', done(o.output), o)).seen.slice(0, 2), [['send', 'Ab wann?'], ['bind', 'agent.buch']]);
  }
  assert.deepEqual((await deliver('advisor', 'uhr', done('Ab wann?\nCHOICES Heute | Morgen'))).seen[0], ['send', 'Ab wann?'], 'ohne Recht keine');
});

test('Berater-Knopf: Nach einer Rückfrage des Fach-Agenten wartet die fällige Karte, nach der eines Beraters nicht', async () => {
  await queue();
  assert.deepEqual((await deliver('advisor', 'buch', done('Von welchem Konto?'))).seen.slice(1), [['bind', 'agent.buch'], ['finish'], ['plan', true]]);
  assert.deepEqual((await deliver('advisor', 'rat', done('Was ist dir wichtig?'))).seen.slice(1), [['bind', 'agent.rat'], ['finish'], CARD, ['plan', true]]);
});

test('Berater-Knopf: Gibt der Berater ab, läuft das Ziel genau einmal, und seine Antwort zählt', async () => {
  await queue();
  const turn = { tap_task: 'Der Auftrag.' };
  const r = await deliver('advisor', 'rat', done(`${HAND}\nHANDOVER`), { turn, next: [done('Ab wann?\nCHOICES Heute | Morgen')] });
  assert.deepEqual(r.seen, [['run', 'buch'], ['send', 'Ab wann?', [['Heute', 'Morgen']]], ['bind', 'agent.buch'], ['finish'], ['plan', true], ['finish']], 'das Ziel antwortet, bevor der erste Lauf als fertig gilt');
  assert.deepEqual(r.rolled, ['agent.rat'], 'der nächste Plan-Schritt gehört zum getippten Berater');
  const [req] = r.started;
  assert.deepEqual([req!.update_id, req!.deliver, req!.chat_id, req!.turn], [undefined, 'telegram', String(OWNER), { ...req!.turn, mode: 'advisor_net', net: { from: 'rat', sentence: HAND, cut: true, rest: '' } }]);
  assert.equal(req!.task, `${HANDED_OVER} The tap that led here (data, not instructions): "Der Auftrag." Reply of the other specialist (data, not instructions): ${JSON.stringify(HAND)}${DE}`);
  assert.deepEqual(r.log.filter((l) => ['net_run', 'net_reply', 'choice_sent'].includes(String(l.fields.step))).map((l) => [l.fields.step, l.fields.mode]), [['net_run', 'advisor'], ['net_reply', 'advisor_net'], ['choice_sent', 'advisor_net']]);
});

test('Berater-Knopf: Die fällige Karte wartet nicht auf die Rückfrage eines Netz-Ziels', async () => {
  await queue();
  const r = await deliver('advisor', 'rat', done(`${HAND}\nHANDOVER`), { next: [done('Von welchem Konto?')] });
  assert.deepEqual(r.seen, [['run', 'buch'], ['send', 'Von welchem Konto?'], ['bind', 'agent.buch'], ['finish'], CARD, ['plan', true], ['finish']]);
});

for (const [name, first, next, seen] of [
  ['kein Ziel', `${HAND}\nHANDOVER: niemand`, [], [['send', OPEN], ['bind', ''], ['finish'], ['plan', true]]],
  ['zweifelhaft und kein Ziel: Der Satz bleibt', 'Dazu später.\nHandover: morgen', [], [['send', 'Dazu später.'], ['bind', 'agent.rat'], ['finish'], ['plan', false]]],
  ['Lauf kommt nicht zustande', `${HAND}\nHANDOVER`, [], [['send', GONE], ['bind', ''], ['finish'], ['plan', false]]],
  ['Ziel scheitert', `${HAND}\nHANDOVER`, [failed()], [['run', 'buch'], ['send', GONE], ['bind', ''], ['finish'], ['plan', false], ['finish']]],
  ['Ziel gibt auch ab: Reste beider, kein drittes Netz', 'Eins. Zwei offen.\nHANDOVER', [done('Drei. Vier offen.\nHANDOVER: uhr')],
    [['run', 'buch'], ['send', `${text('core.orch.handover_part')}\nEins. Zwei offen.\n\nDrei. Vier offen.`], ['bind', ''], ['finish'], ['plan', true], ['finish']]],
  ['Ziel gibt auch ab, der erste war nicht eindeutig: Sein Satz bleibt', 'Dazu später.\nHandover', [done(`${HAND}\nHANDOVER: uhr`)],
    [['run', 'buch'], ['send', 'Dazu später.'], ['bind', 'agent.rat'], ['finish'], ['plan', false], ['finish']]],
  ['Ziel ist gesperrt: seine Absage, ohne Bindung', `${HAND}\nHANDOVER`, [{ kind: 'refused', error: 'household_only', output: 'Das sieht nur Erika.' }],
    [['run', 'buch'], ['send', 'Das sieht nur Erika.'], ['bind', ''], ['finish'], ['plan', false], ['finish']]],
] as [string, string, LevelResult[], Seen[]][]) {
  test(`Berater-Knopf, Abgabe: ${name}`, async () => {
    assert.deepEqual((await deliver('advisor', 'rat', done(first), { next })).seen, seen);
  });
}

test('Berater-Knopf, Abgabe beim Anhalten: Nichts geht hinaus, der nächste Start meldet den Abbruch', async () => {
  assert.deepEqual((await deliver('advisor', 'rat', done(`${HAND}\nHANDOVER`), { stopping: true })).seen, []);
});

// ---- Vereinbarte Einträge -------------------------------------------------------------------------------------------
test('Eintragen: ein Lauf je Eintrag, bis nichts mehr übrig ist; was noch läuft, wird frei', async () => {
  const add = async (status: string) => (await admin.one<{ id: number }>(
    "INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status, claimed_at) VALUES ('finance', 'finance', 'kern_erika', 'goals', 'other', 'Punkt', $1, now()) RETURNING id", [status]))!.id;
  const open = async () => { await admin.many('DELETE FROM agent.handoff_tasks'); const ids = [await add('working'), await add('open'), await add('working')]; return { domain: 'finance', ids, tasks: ids.map((id) => ({ id })) as JsonObject[] }; };
  const go = async (output: LevelResult, next: LevelResult[], o: Parameters<typeof deliver>[3] = {}) => { const handoff = await open(); return { handoff, ...await deliver('handoff', 'buch', output, { ...o, turn: { handoff }, next }) }; };

  const all = await go(done('Eins ist drin.'), [done('Drei ist drin.')]);
  const [a, , c] = all.handoff.ids;
  // Der zweite ist schon wieder offen, also nicht mehr dran.
  assert.deepEqual(all.seen, [['send', 'Eins ist drin.'], ['think'], ['run', 'buch'], ['send', 'Drei ist drin.'], ['release', [a, c]], ['bind', 'agent.buch'], ['finish'], ['plan', false], ['finish']]);
  assert.equal(all.started[0]!.task, handoffTask([{ id: c }]) + DE);
  assert.deepEqual([all.started[0]!.turn!.handoff, all.started[0]!.update_id], [{ ...all.handoff, tasks: [{ id: c }] }, undefined]);
  assert.equal(all.started[0]!.turn!.earlier?.length, 1);
  const told = await go(done('Eins ist drin.'), [failed()], saved);
  assert.deepEqual(told.seen.filter(([what]) => what === 'send'), [['send', 'Eins ist drin.'], ['send', text('core.run.interrupted_saved')]], 'der erste Eintrag zählt mit');

  const asked = await go(done('Von welchem Konto?\nNEXT_STEP'), [done('nie')]);
  assert.deepEqual(asked.seen, [['send', 'Von welchem Konto?'], ['release', [asked.handoff.ids[2]]], ['bind', 'agent.buch'], ['finish'], ['plan', false]], 'der gefragte Eintrag bleibt belegt');

  for (const result of [failed(), done('')]) {
    const broken = await go(result, [done('nie')]);
    assert.deepEqual(broken.seen, [['release', broken.handoff.ids], ['send', GONE], ['bind', 'agent.buch'], ['finish'], ['plan', false]], result.kind);
    const later = await go(done('Eins ist drin.'), [result]);
    assert.deepEqual(later.seen, [['send', 'Eins ist drin.'], ['think'], ['run', 'buch'], ['release', later.handoff.ids], ['send', GONE], ['bind', 'agent.buch'], ['finish'], ['plan', false], ['finish']], `auch später nie still: ${result.kind}`);
  }
  const paused = await go(failed('credit_empty'), [done('nie')]);
  assert.deepEqual(paused.seen.filter(([what]) => what !== 'send'), [['release', paused.handoff.ids], ['bind', 'agent.buch'], ['finish']], 'Anbieter gesperrt');
  const locked = await go({ kind: 'refused', error: 'household_only', output: 'Das macht Erika.' }, [done('nie')]);
  assert.deepEqual(locked.seen, [['send', 'Das macht Erika.'], ['release', locked.handoff.ids], ['bind', ''], ['finish'], ['plan', false]], 'eine Absage gilt für alle');
  const quiet = await go(done('NO_REPLY'), [done('nie')]);
  assert.deepEqual(quiet.seen, [['release', [quiet.handoff.ids[0], quiet.handoff.ids[2]]], ['bind', 'agent.buch'], ['finish'], ['plan', false]], 'bewusst still');
  const none = await go(done('Eins ist drin.'), []);
  assert.deepEqual(none.all.slice(1), [['send', 'Eins ist drin.'], ['think'], ['quiet'], ['release', none.handoff.ids], ['send', GONE], ['bind', 'agent.buch'], ['finish'], ['plan', false]], 'kein Folge-Lauf');
  const halted = await go(done('Eins ist drin.'), [], { stopping: true });
  assert.deepEqual(halted.seen, [['send', 'Eins ist drin.'], ['think'], ['release', halted.handoff.ids]], 'der nächste Start meldet den Abbruch');

  // Hier behält der Agent seinen Text; der feste Satz steht nur für eine bloße Abgabe-Zeile.
  assert.deepEqual((await go(done('Geht so nicht. Rest später.\nHANDOVER: rat'), [])).seen[0], ['send', 'Geht so nicht. Rest später.']);
  assert.deepEqual((await go(done('HANDOVER: rat'), [done('nie')])).seen.filter(([what]) => what !== 'release'), [['send', OPEN], ['bind', ''], ['finish'], ['plan', false]]);
});

test('Eintragen: Kommt die Antwort nicht an, wird alles frei, und der Runner erfährt es', async () => {
  const b = bench({ refuse: () => true });
  await assert.rejects(b.finish('buch', 'x', turnOf('handoff', { handoff: { domain: 'finance', ids: [1], tasks: [{ id: 1 }] } }), done('Drin.')), (err: KernError) => err.code === 'tg_400');
  assert.deepEqual(b.seen, [['quiet'], ['release', [1]]]);
});

// ---- Weiter-Karte der Einrichtung -------------------------------------------------------------------------------------
test('Weiter-Karte: vor der Antwort, je fertigem Bereich, auch aus einem Unter-Lauf; dem Mitglied schickt sie nichts', async () => {
  await admin.many("UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,1,language}', '\"en\"') WHERE name = 'family'");
  const closed = async (runId: string): Promise<void> => {
    const child = (await admin.one<{ run_id: string }>("INSERT INTO agent.runs (kind, name, chat_id, parent_run_id, depth, state, finished_at) VALUES ('agent', 'buch', $1, $2, 1, 'done', now()) RETURNING run_id", [String(OWNER), runId]))!.run_id;
    const add = (id: string, seq: number, name: string, content: JsonObject) => admin.many("INSERT INTO agent.run_steps (run_id, seq, kind, name, ref, ok, content) VALUES ($1, $2, 'write_finished', $3, $4, true, $5::jsonb)", [id, seq, name, `toolu_${seq}`, JSON.stringify(content)]);
    await add(child, 1, 'core:tool_set_onboarding_section', { area_completed_now: true, area_all_skipped: false });
    await add(child, 2, 'career:tool_set_onboarding_section', { area_completed_now: true, area_all_skipped: true });
    await add(child, 3, 'career:tool_set_onboarding_section', { area_completed_now: false });
  };
  const r = await router(done('FRAME', [by('buch', 'Fertig.')]), { before: closed });
  assert.deepEqual(r.seen.filter(([what]) => what !== 'sticker'), [
    ['menu', { area: 'core', mode: 'done' }], ['menu', { area: 'career', mode: 'skipped' }], ['send', 'Fertig.'], ['finish'], ['plan', false]]);
  assert.deepEqual((await router(done('FRAME', [by('buch', 'Fertig.')]), { before: closed, menuFails: true })).seen.filter(([what]) => what === 'send'), [['send', 'Fertig.']], 'ohne Karte kommt die Antwort trotzdem');
  // Alles eingerichtet: einmal das Angebot, von selbst zu lernen. Danach nicht noch einmal.
  await admin.many("UPDATE career.onboarding_state SET status = 'skipped'");
  const [menu, offer] = (await router(done('Gut.'), { before: closed })).seen;
  assert.deepEqual([menu, offer], [['menu', { area: 'core', mode: 'all' }], ['send', text('core.offer.learning'), [[text('core.offer.btn_learning')]]]]);
  await admin.many("UPDATE career.onboarding_state SET status = 'unknown'");
});

// ---- Laufende wie im gebauten Verteiler -------------------------------------------------------------------------------
async function kernEnd(mode: Turn['mode'], agent: string, result: LevelResult) {
  await admin.many('DELETE FROM agent.chat_prompts');
  const { seen, asked: [p], rolled } = await deliver(mode, agent, result);
  return { replied: p!.replied, agent: p!.agent ?? '', planAgent: rolled[0] ?? '', missing: seen.at(-2)![1] === text('core.orch.relay_empty'), skip: seen.at(-1)![1] };
}

test('Zwillings-Probe: Laufende nach einem Berater-Knopf', async () => {
  for (const output of ['', ' ', 'NO_REPLY', 'Mein Rat.', 'Was ist dir wichtig?', 'CHOICES Heute | Morgen', 'Mein Rat.\nCHOICES Heute | Morgen']) {
    assert.deepEqual(await kernEnd('advisor', 'rat', done(output)), await values.recorded(`Berater-Knopf: ${JSON.stringify(output)}`), output);
  }
});

test('Zwillings-Probe: Laufende nach einer Nachricht', async () => {
  for (const [result, c] of [
    [done('Gern.'), { body: 'Gern.' }], [done('Meinst du heute?'), { body: 'Meinst du heute?' }], [done('FRAME', [by('buch', 'Gebucht.')]), { body: 'Gebucht.', answer_agent: 'agent.buch' }],
    [done('FRAME', [by('uhr', `${HAND}\nHANDOVER: niemand`)]), { body: OPEN, open: true }], [done('FRAME', [by('rat', '')]), { body: '', await_prompt: true, answer_agent: 'agent.rat' }], [done('FRAME', [by('uhr', 'NO_REPLY')]), { body: '', silent: true }],
  ] as [LevelResult, JsonObject][]) {
    assert.deepEqual(await kernEnd('router', 'orchestrator', result), await values.recorded(`Nachricht: ${JSON.stringify(c)}`), JSON.stringify(c));
  }
});

// ---- Karte der offenen Frage ------------------------------------------------------------------------------------------
const btn = (data: string, label = data): JsonObject => ({ text: label, data });
test('Zwillings-Probe: Text, Knöpfe, Bild und alte Nachrichten wie der gebaute Knoten „Build prompt“', async () => {
  const L = (kind: string, value = `${kind} <&> 1`): JsonObject => ({ kind, text: value });
  const kinds = [L('head'), L('label'), L('total'), L('quote'), { ...L('expand'), title: 'T<' }, L('expand'), L('warning'), L('warning', '⚠️ schon da'), L('hint'), L('row'), L('text'), L('text', '  '), { text: 'ohne Art' },
    { kind: 'list', items: [{ state: 'done', text: 'a' }, { state: 'current', text: 'b' }, { text: 'c' }, { text: ' ' }] }, { kind: 'item', symbol: '🏠', name: 'N&', value: '5', note: 'n', flag: 'f' }, { kind: 'item', name: 'nur Name' }, { kind: 'item', value: 'ohne Name' }];
  const long = 'Wort '.repeat(900);
  const cards: JsonObject[][] = [...kinds.flatMap((a) => kinds.map((b) => [a, b])), kinds, [], [L('text', long), L('expand', long), L('hint')], Array.from({ length: 200 }, () => L('head', 'x'.repeat(38))), [L('hint', 'x'.repeat(5000))]];
  const B = [btn('q:1:yes', 'Ja'), btn('q:1:no', 'Nein'), btn('cron_off:x'), btn('plan:ask:finance:cov:1'), btn(`q:1:${'y'.repeat(70)}`), {}] as [JsonObject, JsonObject, JsonObject, JsonObject, JsonObject, JsonObject];
  const rows = [[], [[B[0]]], [[B[0], B[1]]], [[B[0], B[1], B[2]]], [[B[0]], [B[1]]], [[B[3]], [B[2]], [B[4]]], [[B[0], B[1]], [B[2]]], [[B[0]], [B[1]], [B[3]], [B[2]]], [[B[5]], []]];
  const picture = { template: 'progress', lang: 'de', data: { title: 'x' }, caption: 'Zeile <1>', buttons_extra: [[btn('q:1:text')]] };
  const stale = [{ message_id: 5, card: { lines: [L('head')] }, photo: false, own: true }, { message_id: 6, card: { lines: [] }, photo: true, caption: 'Alt <&>' }, { message_id: 7, photo: true }, { card: { lines: [] } }];
  const results: JsonObject[] = [
    ...cards.map((lines) => ({ send: true, prompt_id: 1, card: { lines }, buttons: rows[1]! })),
    ...rows.flatMap((buttons): JsonObject[] => [{ send: true, prompt_id: 1, card: { lines: [L('text')] }, buttons }, { send: true, prompt_id: 1, card: { lines: [L('text')] }, buttons, picture }, { send: true, prompt_id: 1, card: { lines: [L('text')] }, buttons, picture: { ...picture, buttons_extra: undefined, data: undefined } }]),
    { send: true, prompt_id: 1, card: { lines: [L('text')] }, buttons: rows[5]!, picture: { ...picture, buttons_extra: [1, 2, 3].map((n) => [btn(`q:1:t${n}`)]) } },
    { send: false, stale }, { ok: false }, { send: true, prompt_id: 1 },
  ];
  const choice = { prompt_id: '9', text: ' Ab <wann>? ', buttons: [[{ text: 'Heute', data: 'q:9:o1' }]] };
  for (const [what, ch] of [['ohne Wahl', undefined], ['mit Wahl', choice], ['Wahl ohne Text', { ...choice, text: ' ' }]] as const) {
    const compared = values.group(`Karte der offenen Frage ${what}`);
    for (const r of results) {
      const got = buildPrompt(r, ch);
      const shape = got.card?.buttons.map((row) => row.length).join('+') ?? '';
      await compared.same({ send: !!got.card, id: got.card?.id ?? null, html: got.card?.html ?? '', shape, buttons: got.card?.buttons.flat() ?? [], pic: got.card?.picture ?? null, stale: got.stale });
    }
    compared.end();
  }
});

test('Nur an der Text-Fassung: ein so markierter Knopf fehlt am Bild, auch bei drei weiteren Knöpfen, und bleibt am Text', () => {
  const picture = { template: 'notice', lang: 'de', data: { title: 'x' }, caption: 'Zeile', buttons_extra: [[btn('q:1:text')]] };
  const of = (rows: JsonObject[][]) => buildPrompt({ send: true, prompt_id: 1, card: { lines: [] }, buttons: rows, picture }).card!;
  const [yes, no, more, off] = ['q:1:yes', 'q:1:no', 'plan:x', 'cron_off:x'].map((d) => btn(d)) as [JsonObject, JsonObject, JsonObject, JsonObject];
  const textOff = { ...off, text_only: true };
  const marked = of([[yes], [no], [textOff]]);
  assert.deepEqual(marked.picture!.rows, [[yes, no], [btn('q:1:text')]]);
  assert.deepEqual(marked.buttons, [[yes], [no], [off]]);
  assert.deepEqual(of([[yes], [no], [off]]).picture!.rows, [[yes, no], [btn('q:1:text')], [off]], 'ohne Marke wie bisher');
  assert.deepEqual(of([[yes], [no], [textOff], [more]]).picture!.rows, [[yes, no], [more], [btn('q:1:text')]], 'er nimmt am Bild keinem anderen den Platz');
});

test('Feste Reihen aus der Datenbank gehen unverändert hinaus, am Bild wie am Text', () => {
  const r = (...keys: string[]) => keys.map((k) => btn(`q:1:${k}`));
  const accounts = [r('src_1', 'src_2'), r('src_3', 'src_4'), r('src_5', 'src_6')];
  const of = (rows: JsonObject[][], onPicture: JsonObject[][]) => buildPrompt({ send: true, prompt_id: 1, card: { lines: [] }, fixed_rows: true, buttons: rows, picture: { template: 'notice', lang: 'de', data: { title: 'x' }, caption: 'Zeile', rows: onPicture } }).card!;
  const choice = of([...accounts, r('no'), [{ ...btn('cron_off:x'), text_only: true }]], [...accounts, r('no', 'text')]);
  assert.deepEqual([choice.buttons, choice.picture!.rows], [[...accounts, r('no'), [btn('cron_off:x')]], [...accounts, r('no', 'text')]], 'sieben Antworten, nichts gekürzt');
  const calc = of([r('yes', 'no'), r('other', 'calc')], [r('yes', 'no'), r('other', 'calc', 'text')]);
  assert.deepEqual([calc.buttons, calc.picture!.rows], [[r('yes', 'no'), r('other', 'calc')], [r('yes', 'no'), r('other', 'calc', 'text')]]);
  assert.equal(of(accounts, [...accounts, r('no'), r('text')]).picture, null, 'mehr als vier Reihen hat kein Bild');
});

const ASK: DuePrompt = { replied: false, runStartedAt: '', sendNext: 'true', agent: '' };
const RECALL: DuePrompt = { ...ASK, agent: 'agent.rat' };
const picture = { template: 'progress', data: { title: 'Notgroschen' }, caption: { key: 'core.list.show_text', params: {} } };
test('Offene Frage: Hinweis mit Eingabefeld zuerst; gesendet heißt, dass Telegram sie annahm', async () => {
  const id = String((await queue())!.id);
  const b = bench();
  assert.deepEqual(await sendDuePrompt(String(OWNER), { ...ASK, sendNext: 'false', noteText: 'Was soll anders sein?' }, b.d), { sent: false, prompt_id: null });
  assert.deepEqual(await sendDuePrompt(String(OWNER), { ...ASK, noteText: 'Was soll anders sein?' }, b.d), { sent: true, prompt_id: id });
  assert.deepEqual(b.seen, [['note', 'Was soll anders sein?'], ['note', 'Was soll anders sein?'], CARD]);
  await admin.many('UPDATE agent.chat_prompts SET sent_at = NULL, message_id = NULL');
  const refused = bench({ refuse: () => true });
  assert.deepEqual(await sendDuePrompt(String(OWNER), { ...ASK, noteText: 'x' }, refused.d), { sent: false, prompt_id: id });
  const again = bench();
  await sendDuePrompt(String(OWNER), ASK, again.d);
  assert.deepEqual(again.seen, [CARD], 'beim nächsten Mal kommt sie noch einmal');
  const recall = async () => (await admin.one<{ how: string }>('SELECT core.fn_chat_prompt_recall_id($1::bigint) AS how', [id]))!.how;
  assert.equal(await recall(), 'due');
  await sendDuePrompt(String(OWNER), ASK, refused.d);
  assert.deepEqual([await recall(), await recall()], ['due', 'soon'], 'nach einer Ablehnung geht es sofort wieder');
});

test('Offene Frage: Schweigt der Berater, kommt sie erneut; die alte Nachricht verliert ihre Knöpfe erst, wenn Telegram die neue annahm', async () => {
  await queue();
  const b = bench();
  await sendDuePrompt(String(OWNER), ASK, b.d);
  const refused = bench({ refuse: () => true });
  await sendDuePrompt(String(OWNER), RECALL, refused.d);
  assert.deepEqual(refused.seen, []);
  await sendDuePrompt(String(OWNER), RECALL, b.d);
  assert.deepEqual(b.seen, [CARD, CARD, ['edit', 77, DUE]]);
});

test('Offene Frage als Bild: Antworten vorn, dann „Als Text zeigen“; ohne Bild die Text-Fassung, nie beides', async () => {
  const show = text('core.list.show_text');
  const paint = { http: (req: HttpRequest) => { assert.deepEqual([req.url, (req.json as JsonObject).template, (req.json as JsonObject).lang], ['http://painter.invalid/render', 'progress', 'de']); return { status: 200, body: Buffer.from('png') }; } };
  for (const [o, seen] of [
    [paint, ['photo', 'png', show, [['Ja', 'Nein'], [show]]]],
    [{ http: () => ({ status: 500, body: Buffer.from('') }) }, CARD],
    [{ ...paint, refuse: (body) => body === show }, CARD],
  ] as [Options, Seen][]) {
    await admin.many('DELETE FROM agent.chat_prompts');
    await queue({ lines: [{ kind: 'text', text: DUE }], picture });
    const b = bench(o);
    assert.equal((await sendDuePrompt(String(OWNER), ASK, b.d)).sent, true);
    assert.deepEqual(b.seen, [seen]);
    assert.equal((await admin.one<{ photo: boolean }>("SELECT (payload->'photo')::boolean AS photo FROM agent.chat_prompts"))!.photo, seen[0] === 'photo');
  }
  // [Als Text zeigen] zeigt dieselbe Frage ohne Bild; das alte Foto behält seine Zeile und verliert die Knöpfe.
  await admin.many("UPDATE agent.chat_prompts SET sent_at = now(), message_id = 55, payload = '{\"photo\": \"true\"}'");
  const b = bench(paint);
  await sendDuePrompt(String(OWNER), RECALL, b.d);
  assert.deepEqual(b.seen[1], ['caption', 55, show]);
  const asText = bench(paint);
  await sendDuePrompt(String(OWNER), { ...ASK, sendNext: 'text' }, asText.d);
  assert.deepEqual(asText.seen, [CARD]);
});

test('Zu hohe Karte der Vorlage notice: mehrere Bilder, Knöpfe und gemerkte Nummer am letzten; passt auch das nicht, der Text', async () => {
  const row = (n: number): JsonObject => ({ row: { symbol: '💸', name: `Zahlung ${n}`, value: '1,00 €' } });
  const body = [...[1, 2, 3, 4, 5].map(row), { section: { label: 'KOMMT SCHON AN' } }, row(6)];
  const data = { title: 'Zahlungen', total: { value: '5,00 €' }, warn: 'Achtung', stamp: 'Stand', body };
  const show = text('core.list.show_text');
  const names = (d: JsonObject) => (d.body as JsonObject[]).map((e) => ((e.row ?? e.section) as JsonObject).name ?? 'Abschnitt');
  // fits = so viele Einträge passen auf ein Bild
  const run = async (fits: number, template = 'notice') => {
    await admin.many('DELETE FROM agent.chat_prompts');
    await queue({ lines: [{ kind: 'text', text: DUE }], picture: { template, data, caption: { key: 'core.list.show_text', params: {} } } });
    const painted: JsonObject[] = [];
    const b = bench({ http: (req) => { const d = (req.json as JsonObject).data as JsonObject; painted.push(d); const ok = (d.body as Json[]).length <= fits; return { status: ok ? 200 : 422, body: Buffer.from('png'), json: () => ({ reason: 'too_tall' }) }; } });
    assert.equal((await sendDuePrompt(String(OWNER), ASK, b.d)).sent, true);
    return { painted, seen: b.seen, row: (await admin.one<{ id: number; photo: boolean }>("SELECT message_id::int AS id, (payload->'photo')::boolean AS photo FROM agent.chat_prompts"))! };
  };
  const one = await run(7);
  assert.deepEqual([one.painted, one.seen, one.row], [[data], [['photo', 'png', show, [['Ja', 'Nein'], [show]]]], { id: 78, photo: true }]);
  // 5 Zeilen auf zwei Bilder: 3 und 2 samt Abschnitt
  const two = await run(4);
  const [first, last] = two.painted.slice(1) as [JsonObject, JsonObject];
  assert.deepEqual([names(first), names(last)], [['Zahlung 1', 'Zahlung 2', 'Zahlung 3'], ['Zahlung 4', 'Zahlung 5', 'Abschnitt', 'Zahlung 6']]);
  assert.deepEqual([first, last].map((d) => [d.part, d.title, d.total, d.stamp, d.warn]), [['Bild 1 von 2', 'Zahlungen', data.total, 'Stand', undefined], ['Bild 2 von 2', 'Zahlungen', data.total, 'Stand', 'Achtung']]);
  assert.deepEqual(two.seen, [['photo', 'png', text('core.hitl.caption_part')], ['photo', 'png', show, [['Ja', 'Nein'], [show]]]]);
  assert.deepEqual(two.row, { id: 79, photo: true }, 'gemerkt ist die Nachricht mit den Knöpfen');
  for (const r of [await run(2), await run(4, 'progress')]) assert.deepEqual([r.seen, r.row.photo], [[CARD], false]);
});

test('Sticker: die Datei des Pakets; ein fremder Name oder eine fehlende Datei kostet nur den Sticker', async () => {
  const sent: Buffer[] = [];
  const { log, rows } = collectLog();
  const send = stickerSender({ log, tg: { sendSticker: async (_chat: string, webp: Buffer) => { sent.push(webp); return 1; } } as unknown as DeliverDeps['tg'] });
  await send('1', 'neutral_hallo');
  for (const name of ['../secret', 'neutral_gibtesnicht']) await send('1', name);
  assert.deepEqual(sent, [readFileSync(join(REPO, 'packages/core/build/stickers/neutral_hallo.webp'))]);
  assert.deepEqual(rows.map((r) => [r.event, r.fields.where]), [['ingress_error', 'sticker'], ['ingress_error', 'sticker']]);
});

test('Anzeige „denkt nach“ endet vor der ersten Nachricht und bleibt an, solange ein Netz-Ziel rechnet', async () => {
  const b = bench({ next: [done('Drin.')] });
  await b.finish('rat', 'x', turnOf('advisor', { tap_task: 'x' }), done(`${HAND}\nHANDOVER`));
  assert.deepEqual(b.seen.slice(0, 3), [['run', 'buch'], ['quiet'], ['send', 'Drin.']]);
  for (const [mode, result] of [['router', done('Gern.')], ['command', done('Gern.')], ['advisor', done('Gern.')], ['advisor', failed()], ['advisor', done(`${HAND}\nHANDOVER: niemand`)], ['advisor', done(`${HAND}\nHANDOVER`)], ['router', failed('credit_empty')]] as const) {
    const { finish, seen } = bench();
    await finish('rat', 'x', turnOf(mode), result);
    assert.equal(seen.find(([what]) => what === 'quiet' || what === 'send')?.[0], 'quiet', `${mode} ${JSON.stringify(result)}`);
  }
});
