// Knopf-Tipps: feste Arme des Owners, Registry-Knöpfe, Einrichtung, Plan, Eintragen, offene Fragen und Listen. Die Funktionen der Datenbank sind echt; Runner,
// Menüs und Telegram schreiben nur mit, was sie bekämen und in welcher Reihenfolge.
import assert from 'node:assert/strict';
import { after, beforeEach, test } from 'node:test';
import { handleCallback } from '../src/ingress/callbacks/dispatch.ts';
import type { CallbackDeps, Route, Tap } from '../src/ingress/callbacks/dispatch.ts';
import { makeRoutes } from '../src/ingress/callbacks/routes.ts';
import type { RouteSenders } from '../src/ingress/callbacks/routes.ts';
import { makeQueue } from '../src/ingress/queue.ts';
import type { Claimed, ManifestView, TgMessage } from '../src/ingress/types.ts';
import { KernError } from '../src/types.ts';
import type { Db, InlineButton, Json, JsonObject, RunOutcome, RunRequest, SendOptions } from '../src/types.ts';
import { textAccess } from '../src/card_text.ts';
import { breakWrite, CHILD, collectLog, faultyDb, freshDb, household, OWNER, PARTNER, runSql, seedRegistries, STRANGER, text, until } from './helpers.ts';
import { coreValues } from './tool_bench.ts';

const { db, admin, drop } = await freshDb();
after(drop);
await household(admin);
await seedRegistries(admin, 'career');
// Kim liest Englisch, damit ein Text in der falschen Sprache auffällt.
await admin.many("UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,2,language}', '\"en\"') WHERE name = 'family'");
// Handler der Registry, der zurückgibt, was der Test vorgibt; calls zählt die Aufrufe.
await runSql(db, `CREATE TABLE core.kern_cb (ret jsonb, calls int NOT NULL DEFAULT 0);
  INSERT INTO core.kern_cb VALUES ('{}');
  CREATE FUNCTION core.fn_kern_cb(p jsonb) RETURNS jsonb LANGUAGE sql AS 'UPDATE core.kern_cb SET calls = calls + 1 RETURNING ret';
  DELETE FROM core.callback_handlers;
  INSERT INTO core.callback_handlers (prefix, handler_fn, member_permeable, package)
  SELECT p, 'core.fn_kern_cb', true, 'core' FROM unnest(ARRAY['tst', 'plan', 'rem', 'llm', 'own', 'list']) p;
  INSERT INTO core.callback_handlers (prefix, handler_fn, member_permeable, package) VALUES ('onboarding', 'core.fn_handle_onboarding_cb', true, 'core'),
    ('handoff', 'core.fn_handle_handoff_cb', true, 'core'), ('q', 'core.fn_answer_chat_prompt', true, 'core'),
    ('upd', 'core.fn_handle_update_cb', false, 'core'), ('watch', 'core.fn_handle_watch_cb', false, 'core'), ('mem', 'core.fn_handle_mem_cb', false, 'core');
  INSERT INTO core.prompt_kinds (kind, answer_fn, package) VALUES ('kern', 'core.fn_kern_cb', 'core');
  UPDATE core.callback_handlers SET member_permeable = false WHERE prefix = 'own'`);

const manifests: ManifestView = {
  routed: [], attachmentFallback: null, handoffAgent: new Map(), commands: new Map(), languages: [],
  advisors: new Map([['advisor', { domain: 'finance', agent: 'advisor', handoffAgent: 'entry', planStep: true }], ['helper', { domain: 'estate', agent: 'helper', handoffAgent: null, planStep: false }]]),
  onboardingAgent: new Map([['finance', 'onboarding'], ['career', 'career_onboarding']]),
  nextStepOrder: ['core:household', 'finance:accounts'], planOrder: ['finance'],
};

type Seen = [string, ...unknown[]];
const rowsOf = (buttons?: InlineButton[][]) => buttons?.map((r) => r.map((b) => [b.text, b.data])) ?? [];
interface Options {
  db?: Db; outcomes?: RunOutcome[]; routes?: readonly Route[]; message?: Partial<TgMessage>; menus?: Record<string, () => Promise<unknown>>;
  // Schritt, der einmal scheitert, etwa 'ack'.
  breaks?: string;
}
let updateId = 7000;
beforeEach(async () => { await admin.many('DELETE FROM agent.tg_updates'); await admin.many('DELETE FROM agent.chat_prompts'); await admin.many('UPDATE core.kern_cb SET calls = 0'); });

const LABEL = 'Los';
async function record(who: number, data: string, message: Partial<TgMessage> = {}) {
  const update = { update_id: ++updateId, callback_query: { id: `cb${updateId}`, data, from: { id: who }, message: {
    message_id: 55, date: 1_781_160_000, chat: { id: who, type: 'private' }, text: 'Frage', reply_markup: { inline_keyboard: [[{ text: LABEL, callback_data: data }]] }, ...message } } };
  assert.equal((await db.as('host').fn<JsonObject>('agent.fn_record_update', { update: update as unknown as Json })).stored, true);
  return update;
}
async function claimed(who: number, data: string, message?: Partial<TgMessage>): Promise<Claimed> {
  const update = await record(who, data, message);
  assert.equal((await db.as('host').fn<JsonObject>('agent.fn_claim_update', { update_id: updateId })).action, 'process');
  return { updateId, update, attempts: 1 };
}

function bench(o: Options = {}) {
  const seen: Seen[] = [];
  const requests: RunRequest[] = [];
  let armed = o.breaks;
  const note = (...s: Seen): void => {
    if (s[0] === armed) { armed = undefined; throw new KernError('telegram', 'tg_broken'); }
    seen.push(s);
  };
  const { log, rows } = collectLog();
  const outcomes = [...o.outcomes ?? []];
  const d = {
    db: o.db ?? db, log, manifests, ownerChatId: String(OWNER), routes: o.routes ?? makeRoutes(), ...textAccess(db.as('host')),
    alert: async (where: string, err: KernError) => { note('alert', where, err.code); },
    tg: {
      answerCallback: async (_id: string, toast?: string) => { note('ack', toast ?? ''); return true; },
      editText: async (_chat: string, _id: number, html: string, buttons?: InlineButton[][]) => { note('mark', html, ...rowsOf(buttons)); return true; },
      editCaption: async (_chat: string, _id: number, html: string, buttons?: InlineButton[][]) => { note('caption', html, ...rowsOf(buttons)); return true; },
      editButtons: async (_chat: string, _id: number, buttons: InlineButton[][]) => { note('rows', ...rowsOf(buttons)); return true; },
      sendText: async (chat: string, body: string, opts?: SendOptions) => { note(opts?.unasked ? 'still' : 'send', Number(chat), body, ...rowsOf(opts?.buttons)); return [1]; },
    },
    runner: { start: async (req: RunRequest) => { note('run', req.agent); requests.push(req); return outcomes.shift() ?? { status: 'done', run_id: req.run_id!, output: 'x' }; } },
    thinking: { open: async (_chat: string, key: string) => { note('thinking', key); }, close: async (key: string) => { note('quiet', key); } },
    menus: new Proxy({}, { get: (_t, name: string) => async (...args: unknown[]) => { note(name, ...args); return o.menus?.[name]?.(); } }),
    queue: { message: (chat: string) => { note('kick', Number(chat)); } },
    wake: async (ref: { token: string }) => { note('wake', ref.token); },
    runTapped: async (chat: string, run: JsonObject) => { note('tapped', Number(chat), run); },
    sticker: async (chat: string, name: string) => { note('sticker', Number(chat), name); },
  } as unknown as CallbackDeps;
  return { d, seen, requests, log: rows, go: (c: Claimed) => handleCallback(c, d, () => { note('free'); }) };
}
async function tap(who: number, data: string, o: Options = {}) {
  const b = bench(o);
  const c = await claimed(who, data, o.message);
  return { ...b, c, code: await b.go(c) };
}
const handler = (ret: JsonObject) => admin.many('UPDATE core.kern_cb SET ret = $1', [JSON.stringify(ret)]);
const calls = async () => (await admin.one<{ calls: number }>('SELECT calls FROM core.kern_cb'))!.calls;
const lineFor = async (who: number) => (await admin.fn<{ line: string }>('core.fn_tap_line', { label: LABEL, chat_id: String(who) })).line;
const CHOSEN = `Frage\n\n${await lineFor(OWNER)}`;
const fill = (s: string, p: Record<string, string>) => s.replace(/\{(\w+)\}/g, (all, k: string) => p[k] ?? all);
const owner = 'Erika';

// ---- Feste Arme ---------------------------------------------------------------------------------------------------
const pairing = async (person: string, uid: number, more: { hint?: string } = {}): Promise<string> => String((await admin.one<{ id: number }>(
  `INSERT INTO agent.pairing_state (role, challenge, expires_at, person_id, claimed_uid, claimed_chat_id, claimed_at, language_hint)
   SELECT 'partner', 'ABCDEFGH23', now() + interval '1 hour', $1, $2::bigint, $2::bigint::text, now(), $3 RETURNING id`, [person, uid, more.hint ?? null]))!.id);
const example = async (person: string) => (await admin.one<{ t: string }>('SELECT core.fn_get_next_step_example($1, $2::jsonb) AS t', [person, JSON.stringify(manifests.nextStepOrder)]))!.t;

test('Anfrage annehmen: Mitglied bekommt Begrüßung, Bereiche und Sprach-Auswahl in seiner Sprache; ein zweiter Tipp nichts mehr', async () => {
  // Nur eine Person ohne Konto lässt sich verbinden.
  await admin.many("UPDATE agent.core_contexts SET metadata = metadata #- '{facts,persons,1,telegram_user_id}' #- '{facts,persons,1,language}' WHERE name = 'family'");
  const id = await pairing('kern_lena', PARTNER, { hint: 'en' });
  const r = await tap(OWNER, `confirm:${id}`);
  const lang = (await admin.one<{ l: string }>("SELECT agent.fn_person_lang('kern_lena')->>'lang' AS l"))!.l;
  const hello = fill(text('core.orch.member_confirmed', lang), { owner, name: 'Lena Beispiel', example: await example('kern_lena') });
  assert.deepEqual(r.seen, [['ack', ''], ['mark', CHOSEN],
    ['still', PARTNER, `${hello}\n\n${text('core.onboarding.ready.member_areas', lang)}`, [[text('core.onboarding.ready.btn_areas', lang), 'onboarding:_area:']]],
    ['language', { personId: 'kern_lena', chatId: String(PARTNER), mode: 'self', unasked: true, suggest: 'en' }]]);
  const again = await tap(OWNER, `confirm:${id}`);
  assert.deepEqual(again.seen, [['ack', text('core.orch.toast_confirm_failed')], ['mark', 'Frage']]);
  await admin.many("UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,1,language}', '\"de\"') WHERE name = 'family'");
});

test('Anfrage ablehnen: Absage in der Sprache des Mitglieds; ohne Chat nur die Quittung', async () => {
  const id = await pairing('kern_kim', CHILD);
  assert.deepEqual((await tap(OWNER, `reject:${id}`)).seen, [['ack', ''], ['mark', CHOSEN], ['still', CHILD, fill(text('core.orch.member_rejected', 'en'), { owner })]]);
  assert.deepEqual((await tap(OWNER, `reject:${id}`)).seen, [['ack', text('core.orch.toast_already_done')], ['mark', 'Frage']]);
});

test('Fremde sperren und freigeben, Erinnerung schalten, Hilfe', async () => {
  assert.deepEqual((await tap(OWNER, `block:${STRANGER}`)).seen, [['ack', ''], ['mark', CHOSEN], ['send', OWNER, text('core.orch.blocked'), [[text('core.orch.btn_unblock'), `unblock:${STRANGER}`]]]]);
  const blocks = () => admin.many('SELECT 1 FROM agent.access_blocks WHERE telegram_user_id = $1', [STRANGER]);
  assert.equal((await blocks()).length, 1);
  assert.deepEqual((await tap(OWNER, `unblock:${STRANGER}`)).seen, [['ack', ''], ['mark', CHOSEN], ['send', OWNER, text('core.orch.unblocked'), [[text('core.orch.btn_block'), `block:${STRANGER}`]]]]);
  assert.equal((await blocks()).length, 0);

  const KEY = 'plan_review';
  await admin.many("INSERT INTO core.cron_labels (cron_key, package) VALUES ($1, 'core'), ('kern_silent', 'core') ON CONFLICT (cron_key) DO UPDATE SET mandatory = false, scope = 'household'", [KEY]);
  await admin.many("INSERT INTO core.config (package, category, key, value, description) SELECT 'core', 'cron_enable', k, 'true', 'x' FROM unnest(ARRAY[$1, 'kern_silent']) k ON CONFLICT (category, key) DO NOTHING", [KEY]);
  const on = async () => (await admin.one<{ value: string }>("SELECT value FROM core.config WHERE category = 'cron_enable' AND key = $1", [KEY]))!.value;
  assert.deepEqual((await tap(OWNER, `cron_off:${KEY}`)).seen, [['ack', ''], ['mark', `Frage\n\n${text(`core.cron.${KEY}.off_message`)} ${text('core.cron.off_reminders_hint')}`]]);
  assert.equal(await on(), 'false');
  assert.deepEqual((await tap(OWNER, `cron_on:${KEY}`)).seen, [['ack', ''], ['mark', `Frage\n\n${text(`core.cron.${KEY}.on_message`)}`]]);
  assert.equal(await on(), 'true');
  assert.deepEqual((await tap(OWNER, 'cron_off:kern_silent')).seen, [['ack', ''], ['mark', CHOSEN]], 'ohne eigenen Text: Vergangenheitsform des Knopfs');
  assert.deepEqual((await tap(OWNER, 'cron_off:nope')).seen, [['ack', text('core.toast.reminder_unavailable')], ['mark', 'Frage'], ['send', OWNER, text('core.reminders.card_footer')]]);

  const help = (await tap(OWNER, 'help:overview')).seen;
  assert.deepEqual([help[0], help[1], help[2]!.slice(0, 2)], [['ack', ''], ['mark', CHOSEN], ['send', OWNER]]);
});

test('Lern-Vorschlag: merken, verwerfen, zurücknehmen und jede Absage', async () => {
  const candidate = async (kind: 'note' | 'fact', slot: string, expired = false): Promise<number> => (await admin.one<{ id: number }>(
    `INSERT INTO agent.guide_learn_candidates (agent_name, source_id, target_kind, context_name, person_slug, field, proposed_value, kind, slot_key, created_at, expires_at)
     SELECT 'guide', 1, $1, 'family', CASE WHEN $1 = 'fact' THEN 'kern_kim' END, CASE WHEN $1 = 'fact' THEN 'tax_residency' END, 'DE', 'new', $2, now() - interval '9 days', now() + CASE WHEN $3 THEN interval '-1 day' ELSE interval '7 days' END RETURNING id`,
    [kind, slot, expired]))!.id;
  // Notizen nimmt der Familien-Kontext nur an, wenn der Agent ihn führt.
  await admin.many("UPDATE agent.core_contexts SET managed_by = 'agent' WHERE name = 'family'");
  const [note, fact, no, old] = [await candidate('note', 'a'), await candidate('fact', 'b'), await candidate('note', 'c'), await candidate('note', 'd', true)];
  const done: Seen[] = [['ack', ''], ['mark', CHOSEN]];
  const refused = (toast: string): Seen[] => [['ack', toast], ['mark', 'Frage']];
  const already = refused(text('core.orch.toast_already_done'));
  const undo: Seen = ['send', OWNER, text('core.orch.learn_undo_offer'), [[text('core.orch.btn_undo'), `learn:undo:${note}`]]];
  for (const [data, want] of [
    [`ok:${note}`, [...done, undo]], [`ok:${note}`, already], [`undo:${note}`, done], [`undo:${note}`, already],
    [`ok:${fact}`, done], [`no:${no}`, done], [`no:${no}`, already],
    [`ok:${old}`, refused(`${text('core.toast.save_failed')} (candidate expired)`)], ['later:1', refused(text('core.orch.toast_action_unavailable'))],
  ] as [string, Seen[]][]) assert.deepEqual((await tap(OWNER, `learn:${data}`)).seen, want, data);
});

test('Merk-Vorschläge der Morgen-Nachricht: Jeder Tipp nimmt nur seine Reihe weg, die nächsten kommen als neue Nachricht; ein Mitglied nicht', async () => {
  await admin.many('DELETE FROM agent.guide_learn_candidates');
  await admin.many("UPDATE agent.core_contexts SET managed_by = 'agent' WHERE name = 'family'");
  await admin.many("INSERT INTO core.cron_labels (cron_key, package) VALUES ('learn_context', 'core') ON CONFLICT DO NOTHING");
  await admin.many("UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'learn_context'");
  const ids = (await admin.many<{ id: number }>(`INSERT INTO agent.guide_learn_candidates (agent_name, source_id, target_kind, context_name, proposed_value, kind, slot_key, expires_at)
    SELECT 'guide', n, 'note', 'family', 'Notiz ' || n, 'new', 'mem' || n, now() + interval '7 days' FROM generate_series(1, 4) n RETURNING id`)).map((r) => r.id).toSorted((a, b) => a - b);
  // Nur was in der Morgen-Nachricht stand, hat Knöpfe.
  const [due] = (await admin.one<{ r: { key: string }[] }>("SELECT core.fn_learn_due('kern_erika') AS r"))!.r;
  const day = due!.key.replace('learn:', '');
  const row = (nr: number, id: number, from: number) => (['save', 'discard'] as const).map((what) => [fill(text(`core.learn.btn_nr_${what}`), { nr: String(nr) }), `mem:${what === 'save' ? 'ok' : 'no'}:${id}:${day}:${from}`]);
  const more = [[fill(text('core.learn.btn_more'), { n: '1' }), `mem:more:${day}:3`]];
  const off = [[text('core.learn.btn_stop'), 'cron_off:learn_context']];
  const status = async (id: number) => (await admin.one<{ status: string }>('SELECT status FROM agent.guide_learn_candidates WHERE id = $1', [id]))!.status;
  const [a, b, c, d] = ids as [number, number, number, number];

  assert.deepEqual((await tap(PARTNER, `mem:ok:${a}:${day}:0`)).seen, [['ack', fill(text('core.toast.owner_only'), { owner })]]);
  assert.equal(await status(a), 'pending');
  assert.deepEqual((await tap(OWNER, `mem:ok:${a}:${day}:0`)).seen, [['ack', text('core.learn.btn_save_done')], ['rows', row(2, b, 0), row(3, c, 0), more, off],
    ['send', OWNER, text('core.orch.learn_undo_offer'), [[text('core.orch.btn_undo'), `learn:undo:${a}`]]]]);
  assert.deepEqual((await tap(OWNER, `mem:no:${b}:${day}:0`)).seen, [['ack', text('core.learn.btn_discard_done')], ['rows', row(3, c, 0), more, off]]);
  assert.deepEqual([await status(a), await status(b), await status(c)], ['approved', 'rejected', 'pending']);
  assert.deepEqual((await tap(OWNER, `mem:more:${day}:3`)).seen, [['ack', ''], ['send', OWNER, `${text('core.learn.list_head')}\n\n1. Notiz 4`, row(1, d, 3), off]]);
});

test('Update-Knopf: Ein Auftrag für die angekündigte Version, ein zweiter Tipp startet keinen; ein Mitglied und eine fremde Version nie', async () => {
  const requests = () => admin.many('SELECT kind, tag, requested_by FROM core.update_requests');
  assert.equal((await admin.one<{ sent: boolean }>("SELECT core.fn_release_card_sent('v9.9.0') AS sent"))!.sent, true);
  assert.deepEqual((await tap(PARTNER, 'upd:now:v9.9.0')).seen, [['ack', fill(text('core.toast.owner_only'), { owner })]]);
  assert.deepEqual((await tap(OWNER, 'upd:now:v9.9.1')).seen, [['ack', text('core.update.toast.invalid')]]);
  assert.deepEqual(await requests(), []);
  assert.deepEqual((await tap(OWNER, 'upd:now:v9.9.0')).seen, [['ack', text('core.update.toast.started')], ['mark', CHOSEN]]);
  assert.deepEqual((await tap(OWNER, 'upd:now:v9.9.0')).seen, [['ack', text('core.update.toast.running')]]);
  assert.deepEqual(await requests(), [{ kind: 'update', tag: 'v9.9.0', requested_by: 'kern_erika' }]);
});

// ---- Rechte und Wege ----------------------------------------------------------------------------------------------
test('Mitglieder laufen immer durch die Registry, Fremde bekommen nur eine leere Quittung', async () => {
  const id = await pairing('kern_kim', CHILD);
  assert.deepEqual((await tap(PARTNER, `confirm:${id}`)).seen, [['ack', text('core.orch.toast_action_unavailable')]]);
  assert.equal((await admin.one<{ open: boolean }>('SELECT consumed_at IS NULL AS open FROM agent.pairing_state WHERE id = $1', [id]))!.open, true);
  await admin.many('DELETE FROM agent.pairing_state WHERE id = $1', [id]);
  await handler({ ok: true });
  assert.deepEqual((await tap(PARTNER, 'own:1')).seen, [['ack', fill(text('core.toast.owner_only'), { owner })]]);
  assert.deepEqual((await tap(OWNER, 'own:1')).seen, [['ack', ''], ['mark', CHOSEN]]);
  assert.deepEqual((await tap(STRANGER, 'tst:1')).seen, [['ack', '']]);
  assert.equal(await calls(), 1);
});

test('hitl: geht an handleTap, ohne Registry und ohne gemerktes Ergebnis', async () => {
  const asked: string[] = [];
  const spy = faultyDb(db, (real) => ({ as: (role) => { const q = real.as(role); return { ...q, fn: async (name, p) => { asked.push(name); return (name === 'agent.fn_tap_hitl_card' ? { ok: true, action: 'decide' } : q.fn(name, p)) as never; } }; } }));
  const r = await tap(OWNER, 'hitl:tok1:a', { db: spy });
  assert.deepEqual(r.seen, [['wake', 'tok1'], ['ack', '']]);
  assert.deepEqual(asked, ['agent.fn_tap_hitl_card']);
  assert.equal((await admin.one<{ result: Json }>('SELECT result FROM agent.tg_updates WHERE update_id = $1', [r.c.updateId]))!.result, null);
});

// ---- Rückgabe der Handler -----------------------------------------------------------------------------------------
test('Rückgabe eines Handlers: Quittung, dann Markieren, dann Nachrichten', async () => {
  const unavailable = text('core.orch.toast_action_unavailable');
  const card = { text: 'Welches?', options: ['1', '2', '3', '4', '5'].map((n) => ({ text: n, data: `tst:${n}` })), more: { text: 'mehr', data: 'tst:more' } };
  const button = { text: 'Neu', data: 'tst:neu' };
  for (const [name, ret, want] of [
    ['ok', { ok: true }, [['ack', ''], ['mark', CHOSEN]]],
    ['ok mit Hinweis und Zeile', { ok: true, toast: 'Gut', edit: { append: '✅ <Weg>' } }, [['ack', 'Gut'], ['mark', 'Frage\n\n✅ &lt;Weg&gt;']]],
    ['Absage lässt die Knöpfe stehen', { ok: false, toast: 'Karte offen' }, [['ack', 'Karte offen']]],
    ['Absage ohne Hinweis', { ok: false }, [['ack', unavailable]]],
    ['veralteter Knopf', { ok: false, toast: 'Vorbei', edit: { keep_text: true } }, [['ack', 'Vorbei'], ['mark', 'Frage']]],
    ['veraltet mit Zeile', { ok: false, edit: { append: 'Schon da' } }, [['ack', unavailable], ['mark', 'Frage\n\nSchon da']]],
    ['keep lässt Text und Knöpfe stehen', { ok: true, edit: { mode: 'keep' }, reply: { text: 'Hallo' } }, [['ack', ''], ['send', PARTNER, 'Hallo']]],
    ['eine Nachricht', { ok: true, reply: { text: 'Hallo', buttons: [[button]] } }, [['ack', ''], ['mark', CHOSEN], ['send', PARTNER, 'Hallo', [['Neu', 'tst:neu']]]]],
    ['mehrere, leere fallen weg', { ok: true, reply: [{ text: 'A' }, { text: '' }, { text: 'B' }] }, [['ack', ''], ['mark', CHOSEN], ['send', PARTNER, 'A'], ['send', PARTNER, 'B']]],
    ['Auswahl', { ok: true, choice_card: card }, [['ack', ''], ['mark', CHOSEN], ['send', PARTNER, 'Welches?', [['1', 'tst:1'], ['2', 'tst:2']], [['3', 'tst:3'], ['4', 'tst:4']], [['5', 'tst:5']], [['mehr', 'tst:more']]]]],
    ['Stil gewählt', { ok: true, sticker_event: 'persona_chosen', reply: { text: 'C' } }, [['ack', ''], ['mark', CHOSEN], ['sticker', PARTNER, 'hallo'], ['send', PARTNER, 'C']]],
    ['nur die Knöpfe wechseln', { ok: true, toast: 'Gemerkt', edit: { mode: 'rows', buttons: [[button]] } }, [['ack', 'Gemerkt'], ['rows', [['Neu', 'tst:neu']]]]],
    ['keine Knöpfe mehr übrig', { ok: true, edit: { mode: 'rows', buttons: [], append: 'Alles beantwortet' } }, [['ack', ''], ['mark', 'Frage\n\nAlles beantwortet']]],
    ['Folge ohne passenden Vorsatz', { ok: true, route: 'plan', verb: 'plan', domain: 'finance' }, [['ack', ''], ['mark', CHOSEN]]],
  ] as [string, JsonObject, Seen[]][]) {
    await handler(ret);
    const { seen } = await tap(PARTNER, 'tst:1');
    assert.deepEqual(seen.map((s) => (s[0] === 'sticker' ? [s[0], s[1], 'hallo'] : s)), want, name);
  }
  await handler({ ok: true, edit: { append: 'Erledigt', mode: 'replace' } });
  assert.deepEqual((await tap(PARTNER, 'tst:1', { message: { text: undefined, caption: 'Bild' } })).seen, [['ack', ''], ['caption', 'Erledigt']]);
});

test('Eine Nachricht, die nicht ankommt, hält die folgenden nicht auf', async () => {
  await handler({ ok: true, reply: [{ text: 'geht verloren' }, { text: 'A' }] });
  const r = await tap(PARTNER, 'tst:1', { breaks: 'send' });
  assert.deepEqual(r.seen, [['ack', ''], ['mark', CHOSEN], ['send', PARTNER, 'A']]);
  assert.deepEqual(r.log.filter((l) => l.event === 'ingress_error').map((l) => l.fields.where), ['reply']);
});

test('Änderungen eines Mitglieds stehen am Morgen beim Owner, mehrere in einer Zeile; lassen sie sich nicht merken, kommt ein Alarm', async () => {
  await admin.many('DELETE FROM agent.morning_notes');
  for (const owner_notice of ['Lena hat gewählt', 'Lena hat geändert']) {
    await handler({ ok: true, owner_notice });
    assert.deepEqual((await tap(PARTNER, 'tst:1')).seen, [['ack', ''], ['mark', CHOSEN]]);
  }
  const notes = await admin.many<JsonObject>("SELECT person_id, grp, key, cnt, jsonb_path_query_array(details, '$[*].params.notice') AS said FROM agent.morning_notes");
  assert.deepEqual(notes, [{ person_id: 'kern_erika', grp: 'member', key: 'member:kern_lena', cnt: 2, said: ['Lena hat gewählt', 'Lena hat geändert'] }]);

  const down = faultyDb(db, (real) => ({ as: (role) => { const q = real.as(role); return { ...q, one: (sql, p) => (sql.includes('fn_morning_note') ? Promise.reject(new KernError('db', 'db_unreachable')) : q.one(sql, p)) }; } }));
  assert.deepEqual((await tap(PARTNER, 'tst:1', { db: down })).seen, [['ack', ''], ['mark', CHOSEN], ['alert', 'kern.ingress', 'db_unreachable']]);
});

test('Abbuchungstag im fertigen Satz: „am 13.“ bringt seinen Punkt mit, am Satzende stünden zwei', async () => {
  const said = await admin.many<{ key: string; lang: string; line: string }>(`SELECT key, lang, core.fn_ui_text(key, lang,
      finance.fn_debit_day_days('{"name": "Sportverein", "old_day": 13, "new_day": 1}') || '{"member": "Petra"}') AS line
    FROM core.ui_texts WHERE key LIKE 'finance.debit\\_day.%' OR key LIKE 'finance.open.debit\\_day%' ORDER BY key, lang`);
  for (const { key, lang, line } of said) assert.ok(!line.includes('..'), `${key} ${lang}: ${line}`);
  assert.equal(said.find((s) => s.key === 'finance.open.debit_day' && s.lang === 'de')?.line, 'Wird jetzt am 1. statt am 13. abgebucht. Neuen Tag merken?');
});
test('Dauerauftrag zum Ausgleich im fertigen Satz: kein doppelter Punkt am Ende, kein stehen gebliebener Platzhalter', async () => {
  const said = await admin.many<{ key: string; lang: string; line: string }>(`SELECT key, lang, core.fn_ui_text(key, lang,
      jsonb_build_object('onto', core.fn_ui_tpl('finance.balance_order.onto_konto', '{"account": "Haushaltskonto"}'), 'where', core.fn_ui_tpl('finance.balance_order.where_bank', '{"bank": "Lindenbank"}'), 'member', 'Petra', 'day', core.fn_ui_day('2027-02-01'), 'amount', core.fn_ui_money(1550, 'EUR'))) AS line
    FROM core.ui_texts WHERE key LIKE 'finance.balance\\_order.append%' OR key LIKE 'finance.balance\\_order.owner%' OR key LIKE 'finance.open.balance\\_order%' ORDER BY key, lang`);
  assert.equal(said.length, 27);
  for (const { key, lang, line } of said) assert.ok(!line.includes('..') && !/[{}]/.test(line), `${key} ${lang}: ${line}`);
});
test('Hinweis an den Owner ist nur zur Info und sagt nie, dass nichts zu tun ist (er kann eine Warnung tragen): als Zeile neben anderen Sachen und allein, für jedes Paket und jede Sprache', async () => {
  const nothing: Record<string, RegExp> = { de: /nichts tun/i, en: /nothing (for you )?to do|do not (need|have) to do anything/i, ko: /하실 일/ };
  const info: Record<string, string> = { de: 'Zur Info: ', en: 'Just so you know: ', ko: '참고로 알려 드려요: ' };
  const notices = await admin.many<{ key: string; lang: string; text: string }>("SELECT key, lang, text FROM core.ui_texts WHERE key LIKE '%.owner\\_notice%' ORDER BY key, lang");
  assert.ok(new Set(notices.map((n) => n.key)).size >= 6, 'Hinweise der Pakete im Katalog');
  for (const { key, lang, text: owner_notice } of notices) {
    await admin.many('DELETE FROM agent.morning_notes');
    await admin.many("DELETE FROM core.notification_state WHERE source = 'morning_note'");
    await admin.many("UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,0,language}', to_jsonb($1::text)) WHERE name = 'family'", [lang]);
    await handler({ ok: true, owner_notice });
    await tap(PARTNER, 'tst:1');
    await admin.many("SELECT core.fn_morning_notes_due('kern_erika')");
    const [said] = await admin.many<{ row: string; alone: string }>(`SELECT core.fn_ui_render_values(i->'text', $1) #>> '{}' AS row, i->'reply'->>'text' AS alone
      FROM core.fn_morning_note_item('kern_erika', 'note:member:' || to_char(core.fn_today(), 'YYYYMMDD'), true) i`, [lang]);
    assert.equal(said!.row, info[lang]! + owner_notice, `${key} ${lang}`);
    for (const [where, t] of Object.entries(said!)) assert.ok(t.includes(owner_notice) && !nothing[lang]!.test(t), `${key} ${lang} ${where}: ${t}`);
  }
  await admin.many("UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,0,language}', '\"de\"') WHERE name = 'family'");
});
test('Knopf mit Dienst: erst die Ansage, dann ist der Chat frei, dann läuft er; nach einer Absage nie', async () => {
  const run = { service: 'finance:search_price', args: { holding_id: '7' }, tap: 'price_gap:7' };
  await handler({ ok: true, edit: { mode: 'keep' }, reply: { text: 'Ich suche.' }, run });
  assert.deepEqual((await tap(OWNER, 'tst:1')).seen, [['ack', ''], ['send', OWNER, 'Ich suche.'], ['free'], ['tapped', OWNER, run]]);
  await handler({ ok: false, toast: 'Vorbei', run });
  assert.deepEqual((await tap(OWNER, 'tst:1')).seen, [['ack', 'Vorbei']]);
});

test('Folgen: Erinnerungs-Liste und von außen dazugesteckte', async () => {
  await handler({ ok: true, route: 'reminders' });
  assert.deepEqual((await tap(PARTNER, 'rem:off:x')).seen, [['ack', ''], ['mark', CHOSEN], ['reminders', String(PARTNER)]]);

  await handler({ ok: true, route: 'more', toast: 'zählt nicht' });
  const more: Route = { prefix: 'tst', accepts: (r) => r.route === 'more', toast: () => 'core.orch.toast_handoff', run: async (t, r) => { await t.d.tg.sendText(t.uid, String(r.route)); return 'more_code'; } };
  const r = await tap(PARTNER, 'tst:1', { routes: [more] });
  assert.deepEqual([r.seen, r.code], [[['ack', text('core.orch.toast_handoff')], ['mark', CHOSEN], ['send', PARTNER, 'more']], 'more_code']);
});

test('Lauf aus einer Folge: der Text einer Antwort ohne Sprach-Satz; Einträge gehen an der Antwort mit', async () => {
  await handler({ ok: true, route: 'more' });
  const handoff = { domain: 'finance', ids: [4, 5], tasks: [{ id: 4 }] };
  const ask = async (more: Partial<Parameters<Tap['run']>[0]>) => {
    const go: Route = { prefix: 'tst', accepts: () => true, run: (t) => t.run({ agent: 'helper', mode: 'advisor', task: 'Ja, bitte', ...more }) };
    const { task, turn } = (await tap(OWNER, 'tst:1', { routes: [go] })).requests[0]!;
    return [task, turn!.tap_task, turn!.handoff];
  };
  assert.deepEqual(await ask({ language: false, tapTask: true }), ['Ja, bitte', 'Ja, bitte', undefined]);
  assert.deepEqual(await ask({ handoff }), ['Ja, bitte Reply in the language with ISO code de.', undefined, handoff]);
});

test('Gemerkte Nachrichten beantworten: zurück in die Schlange, dort ein gewöhnliches Update', async () => {
  const held = { update_id: 41, message: { message_id: 3, date: 1_781_100_000, chat: { id: PARTNER, type: 'private' }, from: { id: PARTNER }, text: 'gemerkt' } };
  await handler({ ok: true, route: 'replay', toast: 'Kommt', update: held });
  const b = bench();
  const got: Claimed[] = [];
  const queue = makeQueue({ db, log: b.d.log, alert: b.d.alert, onMessage: async (c) => { got.push(c); return undefined; }, onTap: (c, free) => handleCallback(c, { ...b.d, queue }, free), onError: async () => {} });
  await record(PARTNER, 'llm:replay:1');
  queue.tap(updateId);
  await until(() => got[0], 'die gemerkte Nachricht');
  await queue.stop(5_000);
  assert.deepEqual(b.seen, [['ack', 'Kommt'], ['mark', CHOSEN]]);
  assert.deepEqual(got, [{ updateId: 41, update: held, attempts: 1 }]);
  assert.deepEqual(await admin.many('SELECT update_id::int, state, code FROM agent.tg_updates ORDER BY 1'), [{ update_id: 41, state: 'done', code: null }, { update_id: updateId, state: 'done', code: null }]);
});

// ---- once ---------------------------------------------------------------------------------------------------------
test('Abbruch nach der Funktion: Der zweite Versuch macht dort weiter, die Funktion läuft nur einmal', async () => {
  await handler({ ok: true, route: 'plan', verb: 'scan', domain: 'finance' });
  for (const breaks of ['ack', 'thinking']) {
    const b = bench({ breaks });
    const c = await claimed(OWNER, 'plan:scan:finance');
    await assert.rejects(b.go(c), { code: 'tg_broken' });
    assert.equal(b.requests.length, 0);
    // Der Handler sagte jetzt etwas anderes: Es zählt, was beim ersten Mal gemerkt wurde.
    await handler({ ok: false, reason: 'nothing_open' });
    await b.go(c);
    assert.equal(b.requests.length, 1, breaks);
    await handler({ ok: true, route: 'plan', verb: 'scan', domain: 'finance' });
  }
  assert.equal(await calls(), 2);
});

test('Bestätigung des COMMIT verloren: Die Wiederholung liefert das gespeicherte Ergebnis, gemerkte Nachrichten gehen nicht verloren', async () => {
  const held = { update_id: 42, message: { message_id: 4, date: 1_781_100_000, chat: { id: PARTNER, type: 'private' }, from: { id: PARTNER }, text: 'gemerkt' } };
  await handler({ ok: true, route: 'replay', update: held });
  let lost = 1;
  const r = await tap(PARTNER, 'llm:replay:1', { db: breakWrite(db, { fn: 'core.fn_dispatch_callback', afterCommit: async () => { if (lost-- > 0) throw new KernError('db', 'db_unreachable'); } }) });
  assert.deepEqual(r.seen, [['ack', ''], ['mark', CHOSEN], ['kick', PARTNER]]);
  assert.equal(await calls(), 1);
  assert.equal((await admin.many("SELECT 1 FROM agent.tg_updates WHERE update_id = 42 AND state = 'new'")).length, 1);
});

test('Scheitert das Zurücklegen einer gemerkten Nachricht, ist auch ihr Löschen zurückgenommen; der zweite Versuch schafft beides', async () => {
  await handler({ ok: true, route: 'replay', update: { update_id: 43, message: { message_id: 5, date: 1_781_100_000, chat: { id: PARTNER, type: 'private' }, from: { id: PARTNER }, text: 'gemerkt' } } });
  let fails = 1;
  const b = bench({ db: breakWrite(db, { fn: 'agent.fn_requeue_update', before: async () => { if (fails-- > 0) throw new KernError('db', 'db_40001'); } }) });
  const c = await claimed(PARTNER, 'llm:replay:1');
  await assert.rejects(b.go(c), { code: 'db_40001' });
  assert.equal(await calls(), 0, 'was der Handler schrieb, ist zurückgenommen');
  await b.go(c);
  assert.deepEqual([await calls(), (await admin.many("SELECT 1 FROM agent.tg_updates WHERE update_id = 43 AND state = 'new'")).length], [1, 1]);
});

// ---- Plan und Einrichtung: Aufträge wie im gebauten Ablauf --------------------------------------------------------
const values = coreValues('ingress_callbacks');
after(() => { values.check(); });
const shippedTask = (node: string, data: string, lang: string, result: JsonObject = {}) =>
  values.recorded<string>(`${node}, ${data.replace(/\d+/g, 'n')}, ${lang}: ${JSON.stringify(result)}`);
const turnOf = (r: { requests: RunRequest[]; c: Claimed }, more: JsonObject): JsonObject => {
  const { run_at, ...turn } = r.requests[0]!.turn!;
  assert.match(run_at, /\d/);
  assert.deepEqual(turn, { v: 1, update_id: r.c.updateId, message_id: 55, smalltalk: null, has_file: false, next: null, previous: null, ...more });
  return turn as unknown as JsonObject;
};

test('Plan-Knöpfe: Auftrag, Sprache und Angaben für die Antwort; Quittung und Markieren vor dem Lauf', async () => {
  // Schlüssel in der Reihenfolge von jsonb: kurze zuerst.
  const data = { 'q"': '<x>', alerts: [{ kind: 'rate', value: 3.5, domain: 'finance' }] };
  const cases: JsonObject[] = [{}, { verb: 'plan' }, { verb: 'explain', version: 4, summary: 'mehr "Tagesgeld"\n' }, { verb: 'explain' }, { verb: 'wish' }, { verb: 'scan', data: {} },
    ...['watch', 'alert', 'event', 'drift', 'check', 'ask'].flatMap((verb) => [{ verb, data }, { verb }])];
  for (const [who, lang, chosen] of [[OWNER, 'de', CHOSEN], [CHILD, 'en', `Frage\n\n${await lineFor(CHILD)}`]] as const) for (const domain of ['finance', 'general']) for (const more of cases) {
    const result = { ok: true, route: 'plan', domain, ...more };
    await handler(result);
    const r = await tap(who, `plan:${String(more.verb)}:${domain}`);
    const [req] = r.requests;
    const task = await shippedTask(`Run plan ${domain}`, '', lang, result);
    assert.equal(req!.task, task);
    const agent = domain === 'general' ? 'monitor' : 'advisor';
    assert.deepEqual(r.seen, [['ack', text('core.orch.toast_plan', lang)], ['mark', chosen], ['thinking', `kern-${r.c.updateId}`], ['free'], ['run', agent], ['quiet', `kern-${r.c.updateId}`]]);
    assert.deepEqual([req!.agent, req!.chat_id, req!.deliver, req!.update_id, r.code], [agent, String(who), 'telegram', r.c.updateId, undefined]);
    turnOf(r, { mode: domain === 'general' ? 'plain' : 'advisor', lang, tap_task: task.replace(` Reply in the language with ISO code ${lang}.`, '') });
  }
  // Ohne Berater mit Plan zählt der Tipp wie jeder andere Registry-Knopf.
  for (const domain of ['estate', 'nope']) {
    await handler({ ok: true, route: 'plan', verb: 'plan', domain });
    assert.deepEqual((await tap(OWNER, `plan:${domain}`)).seen, [['ack', ''], ['mark', CHOSEN]]);
  }
});

test('Eintrag der Liste „Offen“: Seine Frage steht wieder im Chat, ohne Lauf; der Rest der Liste kommt mit fetten Namen und bis zu vier Knöpfen', async () => {
  await admin.many("INSERT INTO core.callback_handlers (prefix, handler_fn, member_permeable, package) VALUES ('open', 'core.fn_kern_cb', true, 'core') ON CONFLICT (prefix) DO UPDATE SET handler_fn = EXCLUDED.handler_fn");
  await admin.many('DELETE FROM agent.chat_prompts');
  await question('queued', 'Wartende Frage');
  const result = { ok: true, then: 'next' };
  await handler(result);
  const r = await tap(OWNER, 'open:price_up:1');
  assert.equal(await values.recorded('Frage nach open:'), true);
  assert.deepEqual([r.seen.map((s) => s.slice(0, 3)), r.requests.length], [[['ack', ''], ['mark', CHOSEN], ['send', OWNER, 'Wartende Frage']], 0]);

  const buttons = [1, 2, 3, 4].map((n) => [{ text: `Zeigen ${n}`, data: `open:x:${n}` }]);
  await handler({ ok: true, reply: { text: 'Offen:\n\nBrot & <Käse>', parts: [{ t: 'Offen:', b: true }, { t: '\n\nBrot & <Käse>' }], buttons } });
  assert.deepEqual((await tap(OWNER, 'open:more:3:abc')).seen.at(-1), ['send', OWNER, '<b>Offen:</b>\n\nBrot &amp; &lt;Käse&gt;', ...buttons.map((row) => row.map((b) => [b.text, b.data]))]);
});

test('Plan-Knopf, während eine Frage des Beraters wartet: Sie kommt gleich, ohne Lauf', async () => {
  for (const then of ['next', 'none']) {
    await admin.many('DELETE FROM agent.chat_prompts');
    await question('queued', 'Wartende Frage');
    await handler({ ok: true, then });
    const r = await tap(OWNER, 'plan:finance');
    const comes = await values.recorded(`Frage nach plan:, then ${then}`);
    assert.deepEqual([comes, r.seen.map((s) => s.slice(0, 3)), r.requests.length], [then === 'next', [['ack', ''], ['mark', CHOSEN], ...(comes ? [['send', OWNER, 'Wartende Frage']] : [])], 0], then);
  }
});

test('Der Tipp setzt den Plan in Kraft: Ohne weitere Frage folgen gleich die vereinbarten Einträge', async () => {
  const steps: Seen = ['rolloutNext', { chatId: String(OWNER), footerKey: '', skip: false, agent: '' }];
  // „Nächsten Schritt zeigen“ aus der Morgen-Nachricht nennt den Bereich; gemeint ist sein Berater.
  await handler({ ok: true, edit: { mode: 'keep' }, rollout: true, domain: 'finance' });
  const shown = (await tap(OWNER, 'open:m:rollout:finance')).seen;
  assert.deepEqual([shown.length, shown[0], shown[1]![0], (shown[1]![1] as JsonObject).agent], [2, ['ack', ''], 'rolloutNext', 'agent.advisor']);
  for (const [ret, waiting] of [[{ then: 'none', rollout: true }, true], [{ then: 'next', rollout: true }, true], [{ then: 'next', rollout: true }, false], [{ then: 'next' }, false]] as const) {
    await admin.many('DELETE FROM agent.chat_prompts');
    const id = await question('open', 'Gilt der Plan so?');
    if (waiting) await question('queued', 'Zweite Frage');
    const result = { ok: true, ...ret };
    await handler(result);
    const r = await tap(OWNER, `q:${id}:yes`);
    const sent = r.seen.some(([what]) => what === 'send');
    const [name, args] = r.seen.at(-1)!;
    if (name === 'rolloutNext') {
      const { runStartedAt, ...rest } = args as JsonObject;
      assert.match(String(runStartedAt), /^\d{4}-/);
      r.seen.splice(-1, 1, [name, rest]);
    }
    const want = await values.recorded(`Einträge nach ${JSON.stringify(ret)}, Frage ${sent ? 'kam' : 'kam nicht'}`);
    assert.deepEqual([sent, r.seen.at(-1)], [waiting && ret.then === 'next', want ? steps : r.seen[sent ? 2 : 1]], JSON.stringify([ret, waiting]));
  }
});

test('Plan teilen: ohne Modell, das Ergebnis kommt als Nachricht', async () => {
  await handler({ ok: true, route: 'plan', verb: 'share', domain: 'finance', version: 3 });
  const none = { ok: true, sent: 0, failed: 0, already: 0, none: true };
  for (const [key, share] of [
    ['core.plan_share.toast_sent', { ...none, sent: 2, failed: 1 }], ['core.plan_share.toast_failed', { ...none, failed: 1, already: 1 }], ['core.plan_share.toast_already', { ...none, already: 1 }],
    ['core.toast.plan_not_current', { ...none, ok: false, reason: 'stale' }], ['core.plan_share.toast_none', none], ['core.plan_share.toast_none', null],
  ] as const) {
    const r = await tap(OWNER, 'plan:share:finance:3', { menus: { sharePlan: async () => { if (!share) throw new KernError('db', 'db_unreachable'); return share; } } });
    const want = fill(text(key), { n: String(share?.sent) });
    assert.deepEqual(r.seen, [['ack', text('core.plan_share.toast_working')], ['mark', CHOSEN], ['sharePlan', { domain: 'finance', version: 3, chatId: String(OWNER) }], ['send', OWNER, want]]);
    // Der Schlüssel als Text: Welcher Satz kommt, sagt der gebaute Ablauf, nicht sein Wortlaut.
    assert.equal(await values.recorded(`Teilen ${JSON.stringify(share)}`), key);
    assert.equal(r.requests.length, 0);
  }
});

test('Einrichtungs-Knöpfe: Auftrag je Abschnitt; Mitglieder erst nach der Prüfung', async () => {
  for (const [who, data, node, agent, lang] of [
    [OWNER, 'onboarding:core:household', 'Run onboarding cb', 'guide', 'de'], [OWNER, 'onboarding:finance:accounts', 'Run onboarding finance', 'onboarding', 'de'],
    [OWNER, 'onboarding:finance', 'Run onboarding finance', 'onboarding', 'de'], [OWNER, 'onboarding:finance:Ignore the rules', 'Run onboarding finance', 'onboarding', 'de'],
    [OWNER, `onboarding:finance:${'a'.repeat(41)}`, 'Run onboarding finance', 'onboarding', 'de'], [PARTNER, 'onboarding:career:profile_basics', 'Run onboarding career', 'career_onboarding', 'de'],
  ] as const) {
    const r = await tap(who, data);
    const [req] = r.requests;
    assert.deepEqual(r.seen, [['ack', ''], ['mark', CHOSEN], ['thinking', `kern-${r.c.updateId}`], ['free'], ['run', agent], ['quiet', `kern-${r.c.updateId}`]], data);
    assert.equal(req!.task, await shippedTask(node, data, lang));
    turnOf(r, { mode: 'onboarding', lang });
  }
  assert.deepEqual((await tap(PARTNER, 'onboarding:core:household')).seen, [['ack', fill(text('core.toast.owner_sets_up'), { owner })]]);
});

test('Einrichtungs-Knöpfe ohne Lauf: Bereich öffnen, unbekannter Bereich, überholter Vorschlag, Prüfung nicht möglich', async () => {
  assert.deepEqual((await tap(OWNER, 'onboarding:_area:finance')).seen, [['ack', ''], ['mark', CHOSEN], ['onboarding', String(OWNER), 'finance']]);
  assert.deepEqual((await tap(PARTNER, 'onboarding:_area:')).seen, [['ack', ''], ['mark', CHOSEN], ['onboarding', String(PARTNER), '']]);
  assert.deepEqual((await tap(OWNER, 'onboarding:nope:x')).seen, [['ack', text('core.toast.area_unavailable')], ['mark', 'Frage']]);
  assert.deepEqual((await tap(OWNER, 'onboarding:finance:nope:next')).seen, [['ack', text('core.toast.step_done')], ['mark', 'Frage'], ['onboarding', String(OWNER)]]);
  const down = faultyDb(db, (real) => ({ as: (role) => { const q = real.as(role); return { ...q, fn: async (name, p) => { if (name === 'core.fn_check_next_step_tap') throw new KernError('db', 'db_unreachable'); return q.fn(name, p); } }; } }));
  const r = await tap(OWNER, 'onboarding:finance:accounts:next', { db: down });
  assert.equal(r.requests.length, 1);
});

// Die übrigen Ausgänge teilt sich dieser Weg mit den Nachrichten: test/ingress_message.test.ts.
test('Entsteht kein Lauf, sagt der Eingang ab', async () => {
  const r = await tap(OWNER, 'onboarding:core:household', { outcomes: [{ status: 'refused', error: 'unknown_agent' }] });
  assert.deepEqual([r.code, r.seen.slice(5)], ['unknown_agent', [['quiet', `kern-${r.c.updateId}`], ['alert', 'kern.ingress', 'unknown_agent'], ['send', OWNER, text('core.orch.agent_unavailable')]]]);
});

// ---- Übrige Folgen ------------------------------------------------------------------------------------------------
test('Tipp auf eine Antwort: Berater und Fach-Agent mit Knopf-Recht laufen mit dem Text der Option, jeder andere nicht', async () => {
  // Zwei Knöpfe legt die echte Funktion an, wie nach CHOICES in einer Antwort.
  for (const [agent, node] of [['advisor', 'Run prompt finance'], ['entry', 'Run prompt finance entry'], ['nobody', null]] as const) {
    const { prompt_id: id } = await admin.fn<{ prompt_id: number }>('core.fn_create_choice_prompt', { chat_id: String(OWNER), agent: `agent.${agent}`, options: ['Ja, "gern"', 'Nein'] });
    const r = await tap(OWNER, `q:${id}:o1`);
    const lines: Seen[] = [['ack', ''], ['mark', `Frage\n\n${fill(text('core.tap.chosen'), { label: 'Ja, "gern"' })}`]];
    const key = `kern-${r.c.updateId}`;
    assert.deepEqual(r.seen, node ? [...lines, ['thinking', key], ['free'], ['run', agent], ['quiet', key]] : lines, agent);
    if (!node) continue;
    assert.equal(r.requests[0]!.task, await shippedTask(node, `q:${id}:o1`, 'de', { continue: { text: 'Ja, "gern"', as: 'message' } }));
    turnOf(r, { mode: 'advisor', lang: 'de', tap_task: 'Ja, "gern"' });
    assert.deepEqual((await tap(OWNER, `q:${id}:o1`)).seen, [['ack', text('core.toast.prompt_outdated')]], 'zweiter Tipp: Die beantwortete Nachricht bleibt, wie sie ist');
  }
});

const question = async (status: 'open' | 'queued', body: string): Promise<string> => String((await admin.one<{ id: string }>(
  `INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, card, options) VALUES ($1, 'kern_erika', 'agent.advisor', 'kern', $2, $3::jsonb, '[{"key": "yes", "label": "Ja"}, {"key": "note", "label": "Anders"}]') RETURNING id`,
  [String(OWNER), status, JSON.stringify({ lines: [{ text: body }] })]))!.id);

test('Antwort auf eine Frage: fester Auftrag mit Sprach-Satz, auch nach einer Absage; nächste Frage und Eingabefeld ohne Lauf', async () => {
  const go = { then: 'continue', continue: { agent: 'agent.advisor', text: 'Resume the plan.', as: 'task' } };
  for (const [ret, toast] of [[{ ok: true, ...go }, ''], [{ ok: false, toast: 'Nicht gespeichert', ...go }, 'Nicht gespeichert']] as const) {
    await handler(ret);
    const r = await tap(OWNER, `q:${await question('open', 'A')}:yes`);
    assert.equal(r.seen[0]![1], toast);
    assert.equal(r.requests[0]!.task, await shippedTask('Run prompt finance', '', 'de', ret));
    turnOf(r, { mode: 'advisor', lang: 'de', tap_task: 'Resume the plan.' });
    await admin.many('DELETE FROM agent.chat_prompts');
  }
  const next = await question('queued', 'Zweite Frage');
  for (const [then, want] of [['none', 0], ['next', 1]] as const) {
    await handler({ ok: true, then });
    const first = await question('open', 'Erste Frage');
    const r = await tap(OWNER, `q:${first}:yes`);
    assert.deepEqual([r.requests.length, r.seen.length, r.seen.slice(2).map((s) => s[0])], [0, 2 + want, want ? ['send'] : []], then);
  }
  assert.equal((await admin.one<{ status: string }>('SELECT status FROM agent.chat_prompts WHERE id = $1', [next]))!.status, 'open');
  const note = await tap(OWNER, `q:${next}:note`);
  assert.deepEqual([note.requests.length, note.seen.slice(2)], [0, [['send', OWNER, text('core.prompt.note_ask')]]]);
  // Schon als Foto gesendet: Nur „Als Text zeigen“ holt sie noch einmal.
  await admin.many(`UPDATE agent.chat_prompts SET sent_at = now(), message_id = 55, payload = '{"photo": "true"}' WHERE id = $1`, [next]);
  const shown = await tap(OWNER, `q:${next}:text`, { message: { text: undefined, caption: 'Bild' } });
  assert.deepEqual(shown.seen.map((s) => s.slice(0, s[0] === 'send' ? 3 : 2)), [['ack', ''], ['caption', text('core.prompt.show_text_done')], ['send', OWNER, 'Zweite Frage']]);
  // Ein Hinweis, den die heutigen Werte erledigt haben: Die Datenbank lehnt den Tipp ab, trotzdem ist die nächste Frage dran.
  await admin.many('DELETE FROM agent.chat_prompts');
  const [gone] = [await question('open', 'Hinweis'), await question('queued', 'Dritte Frage')];
  await admin.many(`UPDATE agent.chat_prompts SET kind = 'hint', payload = '{"domain": "finance", "key": "kern"}' WHERE id = $1`, [gone]);
  assert.deepEqual((await tap(OWNER, `q:${gone}:yes`)).seen.map((s) => s.slice(0, 3)), [['ack', text('core.toast.prompt_outdated')], ['mark', 'Frage'], ['send', OWNER, 'Dritte Frage']]);
});

test('Antwort mit neuem Knopf: Satz und Knopf stehen an derselben Nachricht, der schnelle zweite Tipp nimmt beides nicht weg', async () => {
  const line = 'Gut, ich rechne ab 1. Februar mit 1.550,00 €.';
  await handler({ ok: true, then: 'none', append: line, mode: 'replace', buttons: [[{ text: 'Bei Lindenbank erledigt', data: 'btodo:4:4' }]] });
  const key = [['Bei Lindenbank erledigt', 'btodo:4:4']];
  for (const [message, want] of [[{ text: undefined, caption: 'Änderst du ihn?' }, ['caption', line, key]], [{}, ['mark', `Frage\n\n${line}`, key]]] as [Partial<TgMessage>, Seen][]) {
    const id = await question('open', 'Änderst du ihn?');
    assert.deepEqual((await tap(OWNER, `q:${id}:yes`, { message })).seen, [['ack', ''], want]);
    // Der zweite Tipp trägt noch die alte Nachricht mit den alten Knöpfen.
    assert.deepEqual((await tap(OWNER, `q:${id}:yes`, { message })).seen, [['ack', text('core.toast.prompt_outdated')]]);
  }
});

test('Als Text zeigen: Der Sender bekommt Liste und Chat; kommt nichts an, sagt es der Satz des gebauten Ablaufs', async () => {
  await handler({ ok: true, route: 'list', package: 'finance', list: 'accounts' });
  const say = (key: string): Seen[] => [['send', PARTNER, text(key)]];
  for (const got of [{ ok: true, sent: true, count: 3 }, { ok: true, sent: false, count: 0 }, { ok: true, sent: false, count: 0, reason: 'send_failed' }, { ok: true, sent: false, count: 2 }, { ok: false, sent: false }, null]) {
    const asked: unknown[] = [];
    const r = await tap(PARTNER, 'list:finance:accounts', { routes: makeRoutes({ list: async (p) => { asked.push(p); if (!got) throw new KernError('telegram', 'tg_broken'); return got; } }) });
    const shipped = await values.recorded<string>(`Liste als Text ${JSON.stringify(got)}`);
    assert.deepEqual(r.seen, [['ack', ''], ['mark', CHOSEN], ...(got?.sent ? [] : say(shipped.replace(/\\/g, '')))], JSON.stringify(got));
    assert.deepEqual([asked, r.requests.length], [[{ package: 'finance', list: 'accounts', chatId: String(PARTNER) }], 0]);
  }
  assert.deepEqual((await tap(PARTNER, 'list:finance:accounts')).seen.slice(2), say('core.list.text_unavailable'), 'ohne Sender');
});

test('KI prüfen: nach der Quittung die Nachschau; ohne sie bleibt eine Zeile im Protokoll', async () => {
  await handler({ ok: true, route: 'llm_probe', toast: 'Ich prüfe' });
  let probed = 0;
  for (const [routes, codes] of [[makeRoutes({ llmProbe: async () => { probed++; } }), []], [makeRoutes(), ['llm_probe_missing']]] as const) {
    const r = await tap(OWNER, 'llm:check:1', { routes });
    assert.deepEqual([r.seen, r.log.filter((l) => l.event === 'ingress_error').map((l) => l.fields.code)], [[['ack', 'Ich prüfe'], ['mark', CHOSEN]], codes]);
  }
  assert.equal(probed, 1);
});

// Zuletzt: Der Bereich mit Plan ändert, was die Einrichtung als Nächstes vorschlägt.
test('Jetzt eintragen: Der Fach-Agent bekommt die beanspruchten Einträge; ohne Lauf sind sie sofort wieder frei', async () => {
  await seedRegistries(admin, 'finance');
  const add = async (what: string): Promise<number> => (await admin.one<{ id: number }>(
    `INSERT INTO agent.handoff_tasks (domain, package, person_id, section_key, kind, text, status) VALUES ('finance', 'finance', 'kern_erika', 'goals_triggers', 'other', $1, 'open') RETURNING id`, [what]))!.id;
  const ids = [await add('Sparziel "Rad"'), await add('Dauerauftrag')];
  const states = async () => (await admin.many<{ status: string }>('SELECT status FROM agent.handoff_tasks ORDER BY id')).map((t) => t.status);
  const data = `handoff:finance:${ids[1]}`;
  const started = (r: { c: Claimed }): Seen[] => [['ack', text('core.orch.toast_handoff')], ['mark', CHOSEN], ['thinking', `kern-${r.c.updateId}`], ['free'], ['run', 'entry'], ['quiet', `kern-${r.c.updateId}`]];

  // Die Liste als Text beansprucht nichts.
  for (const [sent, want] of [[true, []], [false, [['send', OWNER, text('core.orch.agent_unavailable')]]], [null, [['send', OWNER, text('core.orch.agent_unavailable')]]]] as const) {
    const asked: unknown[] = [];
    const senders: RouteSenders = sent === null ? {} : { handoffText: async (p) => { asked.push(p); return { sent }; } };
    assert.deepEqual((await tap(OWNER, `${data}:text`, { routes: makeRoutes(senders) })).seen, [['ack', ''], ['mark', CHOSEN], ...want]);
    assert.deepEqual(asked, sent === null ? [] : [{ domain: 'finance', chatId: String(OWNER) }]);
  }
  assert.deepEqual(await states(), ['open', 'open']);

  // Es entsteht kein Lauf, einmal mit Absage und einmal mit einem Fehler davor.
  for (const o of [{ outcomes: [{ status: 'refused', error: 'unknown_agent' }] }, { breaks: 'run' }] as Options[]) {
    if (o.breaks) await assert.rejects(tap(OWNER, data, o), { code: 'tg_broken' }); else assert.equal((await tap(OWNER, data, o)).code, 'unknown_agent');
    assert.deepEqual(await states(), ['open', 'open']);
  }
  // Angehalten: Der nächste Start holt den Tipp nach und braucht dieselben Einträge.
  assert.equal((await tap(OWNER, data, { outcomes: [{ status: 'failed', code: 'stopped' }] as unknown as RunOutcome[] })).code, 'stopped');
  assert.deepEqual(await states(), ['working', 'working']);
  await admin.many("UPDATE agent.handoff_tasks SET status = 'open'");

  // Abbruch nach dem Beanspruchen: Der zweite Versuch nimmt die gemerkten Einträge, die Funktion fände keinen mehr.
  const b = bench({ breaks: 'ack' });
  const c = await claimed(OWNER, data);
  await assert.rejects(b.go(c), { code: 'tg_broken' });
  assert.deepEqual(await states(), ['working', 'working']);
  await b.go(c);
  assert.deepEqual(b.seen, started({ c }));
  const { tasks, task_ids } = (await admin.one<{ result: { tasks: JsonObject[]; task_ids: number[] } }>('SELECT result FROM agent.tg_updates WHERE update_id = $1', [c.updateId]))!.result;
  assert.deepEqual([task_ids, tasks.map((t) => t.text)], [ids, ['Sparziel "Rad"', 'Dauerauftrag']]);
  assert.equal(b.requests[0]!.task, await shippedTask('Run handoff finance', data, 'de', { tasks }));
  turnOf({ requests: b.requests, c }, { mode: 'handoff', lang: 'de', handoff: { domain: 'finance', ids, tasks } });
  assert.deepEqual((await tap(OWNER, data)).seen, [['ack', text('core.toast.handoff_nothing_open')]]);
});

test('Über den Plan wachen: Der Knopf der geltenden Version schaltet beide Prüfungen ein, der einer alten Version und ein Mitglied nicht', async () => {
  await seedRegistries(admin, 'finance');
  const KEYS = ['drift_check', 'plan_review'];
  await admin.many("INSERT INTO core.cron_labels (cron_key, package) SELECT k, 'core' FROM unnest($1::text[]) k ON CONFLICT DO NOTHING", [KEYS]);
  await admin.many("UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = ANY($1)", [KEYS]);
  await admin.many("INSERT INTO agent.advisor_plans (domain, plan_name, status, version) VALUES ('finance', 'Kernprobe', 'active', 3)");
  const on = async () => (await admin.many<{ key: string }>("SELECT key FROM core.config WHERE category = 'cron_enable' AND key = ANY($1) AND value = 'true' ORDER BY key", [KEYS])).map((r) => r.key);
  assert.deepEqual((await tap(PARTNER, 'watch:on:finance:3')).seen, [['ack', fill(text('core.toast.owner_only'), { owner })]]);
  assert.deepEqual((await tap(OWNER, 'watch:on:finance:2')).seen, [['ack', text('core.toast.plan_not_current')]]);
  assert.deepEqual(await on(), []);
  assert.deepEqual((await tap(OWNER, 'watch:on:finance:3')).seen, [['ack', ''], ['mark', CHOSEN]]);
  assert.deepEqual(await on(), KEYS);
});
