// Weg einer Nachricht (src/ingress/{message,pairing,commands,help,pause}.ts): echte Datenbank, Telegram und Läufe nur aufgezeichnet.
import assert from 'node:assert/strict';
import { after, before, beforeEach, test } from 'node:test';
import { textAccess } from '../src/card_text.ts';
import { sendHelp, splitHelp } from '../src/ingress/help.ts';
import { handleMessage } from '../src/ingress/message.ts';
import { tellPause } from '../src/ingress/pause.ts';
import type { Claimed, IngressDeps, Transcript, TgMessage } from '../src/ingress/types.ts';
import { escapeHtml } from '../src/telegram.ts';
import { KernError } from '../src/types.ts';
import type { Db, InlineButton, JsonObject, Queryable, RunOutcome, RunRequest } from '../src/types.ts';
import { runCode } from './cron_bench.ts';
import { CHILD, collectLog, faultyDb, freshDb, household, OWNER, PARTNER, STRANGER, text, writeFamily } from './helpers.ts';
import { builtNodes, coreValues, evaluate, nodeOf, once } from './tool_bench.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
before(async () => { ({ db, admin, drop } = await freshDb()); });
const values = coreValues('ingress_message');
after(async () => { await drop?.(); values.check(); });
beforeEach(async () => {
  for (const table of ['agent.tg_updates', 'agent.runs', 'agent.hitl_pending', 'agent.dispatch_followup', 'agent.pairing_state', 'agent.reaction_log', 'core.notification_state', 'agent.llm_held_messages', 'core.llm_incidents']) {
    await admin.many(`DELETE FROM ${table}`);
  }
  await household(admin);
});

// Ein Satz, der nie im Protokoll stehen darf.
const PRIVATE = 'Meine Tante Hedwig mag Zitronenkuchen';
const HALT = new AbortController().signal;
const DONE: RunOutcome = { status: 'done', run_id: 'r', output: 'ok', steps: [] };
const ROUTER = { v: 1, mode: 'router', smalltalk: null, has_file: false, next: null, previous: null, lang: 'de' };
type Event = unknown[];

let lastId = 1000;
function bench(o: { heard?: Transcript; outcomes?: RunOutcome[]; over?: Db; failSend?: true | number } = {}) {
  const events: Event[] = [];
  const runs: RunRequest[] = [];
  const outcomes = [...(o.outcomes ?? [])];
  const { log, rows } = collectLog();
  const note = (...e: Event) => { events.push(e); };
  const menu = (name: string) => async (...args: unknown[]) => { note('menu', name, ...args); };
  const tg = {
    async sendText(chat: string, body: string, opts: { buttons?: InlineButton[][]; unasked?: true } = {}) {
      if (o.failSend === true || o.failSend === Number(chat)) throw new KernError('telegram', 'telegram_unreachable');
      note(opts.unasked ? 'still' : 'text', Number(chat), body, ...(opts.buttons ? [opts.buttons.map((row) => row.map((b) => [b.text, b.data]))] : []));
      return [1];
    },
    async react(chat: string, id: number, emoji: string) { note('react', Number(chat), id, emoji); return true; },
  };
  const used = o.over ?? db;
  const d = {
    db: used, tg, log, texts: textAccess(used.as('host')).texts, ownerChatId: String(OWNER),
    alert: async (where: string, err: unknown) => { note('alert', where, (err as KernError).code); },
    runner: { start: async (req: RunRequest) => { runs.push(req); note('run', req.agent, req.task); return outcomes.shift() ?? DONE; } },
    thinking: { open: async (chat: string, key: string) => { note('open', Number(chat), key); }, close: async (key: string) => { note('close', key); } },
    signal: HALT, voice: { transcribe: async (file: unknown, signal: AbortSignal) => { assert.equal(signal, HALT); note('voice', file); return o.heard!; } },
    menus: { onboarding: menu('onboarding'), reminders: menu('reminders'), language: menu('language'), persona: menu('persona'), cost: menu('cost') },
    manifests: { nextStepOrder: ['core:household'], planOrder: [], commands: new Map([['/alarmplan', { agent: 'muster_berater', package: 'muster', task: 'Show the plan.' }]]) },
  } as unknown as IngressDeps;
  return {
    d, events, runs, rows,
    // Wie von der Schlange beansprucht. again: zweiter Versuch derselben Nachricht nach einem Abbruch.
    async send(from: number, m: Partial<TgMessage>, language_code?: string): Promise<{ id: number; code: string | undefined; again(next: ReturnType<typeof bench>): Promise<string | undefined> }> {
      const id = ++lastId;
      // Bei einem Bündel trägt das Update eine andere Kennung als die führende Zeile.
      const update = { update_id: id + 500_000, message: { message_id: id, chat: { id: from, type: 'private' }, from: { id: from, first_name: 'Nora', ...(language_code ? { language_code } : {}) }, ...m } };
      await admin.many(`INSERT INTO agent.tg_updates (update_id, kind, burst, chat_id, from_id, message_id, state, lead_id, attempts, payload)
        VALUES ($1, 'message', 'solo', $2, $2, $1, 'working', $1, 1, $3::jsonb)`, [id, String(from), JSON.stringify(update)]);
      const work = async (deps: IngressDeps): Promise<string | undefined> => {
        const row = await admin.one<{ result: JsonObject | null }>('SELECT result FROM agent.tg_updates WHERE update_id = $1', [id]);
        return handleMessage({ updateId: id, update, attempts: 1, ...(row!.result ? { result: row!.result } : {}) } as Claimed, deps);
      };
      let code: string | undefined;
      try { code = await work(d); } catch (err) { code = (err as KernError).code; }
      await admin.many("UPDATE agent.tg_updates SET state = 'new' WHERE update_id = $1", [id]);
      return { id, code, again: async (next) => {
        await admin.many("UPDATE agent.tg_updates SET state = 'working' WHERE update_id = $1", [id]);
        try { return await work(next.d); } finally { await admin.many("UPDATE agent.tg_updates SET state = 'new' WHERE update_id = $1", [id]); }
      } };
    },
  };
}
const steps = (b: ReturnType<typeof bench>) => b.rows.filter((r) => r.event === 'ingress_step').map((r) => r.fields.step);
const card = (own = true) => admin.many("INSERT INTO agent.hitl_pending (chat_id, execution_id, own_card, expires_at) VALUES ($1, 'x', $2, now() + interval '1 hour')", [OWNER, own]);
const cardNote = async () => (await admin.one<{ note: string | null }>('SELECT note FROM agent.hitl_pending'))!.note;
const said = (key: string, chat = OWNER) => ['text', chat, text(key)];

test('Normaler Text geht mit allem, was die Antwort später braucht, an den Verteiler', async () => {
  await admin.fn('agent.fn_set_dispatch_followup', { chat_id: String(OWNER), agent: 'agent.guide' });
  const b = bench();
  const { id, code } = await b.send(OWNER, { text: PRIVATE });
  assert.equal(code, undefined);
  assert.deepEqual(b.events, [['open', OWNER, `kern-${id}`], ['run', 'orchestrator', PRIVATE], ['close', `kern-${id}`]]);
  const { run_id, turn, ...req } = b.runs[0]!;
  assert.match(run_id!, /^[0-9a-f-]{36}$/);
  assert.deepEqual(req, { agent: 'orchestrator', task: PRIVATE, chat_id: String(OWNER), deliver: 'telegram', update_id: id });
  const { run_at, ...rest } = turn!;
  assert.ok(Math.abs(Date.parse(run_at) - Date.now()) < 60_000, run_at);
  assert.deepEqual(rest, { ...ROUTER, update_id: id, message_id: id });
  assert.deepEqual((await admin.one('SELECT result FROM agent.tg_updates'))!, { result: { agent: 'agent.guide' } });
  assert.deepEqual(steps(b), ['kind_text']);
  assert.ok(!JSON.stringify(b.rows).includes('Hedwig'), 'kein Inhalt im Protokoll');
});

test('Offener Einrichtungs-Schritt und voriger Spezialist stehen am Lauf; ein Lesefehler lässt beides weg und hält nichts auf', async () => {
  await admin.many("UPDATE agent.guide_onboarding_state SET status = 'unknown' WHERE section_key = 'household'");
  // In n8n legt sie der Gedächtnis-Knoten an.
  await admin.many('CREATE TABLE IF NOT EXISTS agent.orchestrator_chat_memory (id serial PRIMARY KEY, session_id varchar(255) NOT NULL, message jsonb NOT NULL)');
  for (const message of [{ type: 'human', content: 'x' }, { type: 'tool', name: 'Call_agent_muster', tool_call_id: 'toolu_1', content: JSON.stringify([{ output: 'Der Plan steht.' }]) }]) {
    await admin.many('INSERT INTO agent.orchestrator_chat_memory (session_id, message) VALUES ($1, $2::jsonb)', [String(OWNER), JSON.stringify(message)]);
  }
  const b = bench();
  await b.send(OWNER, { text: 'Hallo' });
  const { next, previous, smalltalk } = b.runs[0]!.turn!;
  assert.deepEqual({ callback: next!.callback, state: next!.state, previous, smalltalk },
    { callback: 'onboarding:core:household', state: 'open', previous: { agent: 'agent.muster', agents: ['callagentmuster'], reply: 'Der Plan steht.' }, smalltalk: 'greeting' });
  await admin.many('DELETE FROM agent.orchestrator_chat_memory');

  const broken = ['core.fn_get_next_step', 'agent.fn_previous_specialist'];
  const blind = bench({ over: faultyDb(db, (real) => ({ as: (role) => {
    const q = real.as(role);
    return { ...q, fn: (name, p) => (broken.includes(name) ? Promise.reject(new KernError('db', 'db_42501')) : q.fn(name, p)) };
  } })) });
  await blind.send(OWNER, { text: 'Hallo' });
  assert.deepEqual([blind.runs[0]!.turn!.next, blind.runs[0]!.turn!.previous], [null, null]);
  assert.deepEqual(blind.rows.filter((r) => r.event === 'ingress_error').map((r) => r.fields.where), ['next_step', 'previous']);
});

test('Ein reines Danke bekommt nur ein Herz, auch bei offener Karte; als Antwort an den Bot oder weitergeleitet ist es normaler Text', async () => {
  await card();
  const b = bench();
  const { id } = await b.send(OWNER, { text: 'Danke!' });
  assert.deepEqual([b.events, steps(b), await cardNote()], [[['react', OWNER, id, '❤']], ['thanks'], null]);
  await admin.many('DELETE FROM agent.hitl_pending');
  for (const m of [{ reply_to_message: { from: { id: 1, is_bot: true } } }, { forward_origin: { type: 'user' } }, { forward_date: 5 }]) {
    const other = bench();
    await other.send(OWNER, { text: 'Danke!', ...m });
    assert.equal(other.runs.length, 1, JSON.stringify(m));
  }
});

test('Offene Karte: fester Hinweis statt Lauf, für jede Art von Nachricht; eigener Text wird gemerkt', async () => {
  const cases: [string, boolean, Partial<TgMessage>, string, string | null][] = [
    ['Text', true, { text: PRIVATE }, 'card_note_saved', PRIVATE],
    ['langer Text', true, { text: 'x'.repeat(1200) }, 'card_note_saved', 'x'.repeat(1000)],
    ['Emoji auf der Grenze', true, { text: `${'x'.repeat(999)}😀 und mehr` }, 'card_note_saved', `${'x'.repeat(999)}\uFFFD`],
    ['Befehl', true, { text: ' /help' }, 'card_open', null],
    ['Sprache', true, { voice: { file_id: 'v' } }, 'card_open', null],
    ['Foto', true, { photo: [{ file_id: 'p' }], caption: 'Kuchen' }, 'card_open', null],
    ['Video', true, { video: {} }, 'card_open', null],
    ['Karte bei jemand anderem', false, { text: PRIVATE }, 'card_waiting', null],
  ];
  for (const [name, own, m, key, note] of cases) {
    await admin.many('DELETE FROM agent.hitl_pending');
    await card(own);
    const b = bench();
    await b.send(OWNER, m);
    const [[, chat, body]] = b.events as [[string, number, string]];
    assert.deepEqual([b.events.length, chat, body, await cardNote(), steps(b)], [1, OWNER, text(`core.orch.${key}`).replace('{owner}', 'Erika'), note, ['card_locked']], name);
    assert.ok(!JSON.stringify(b.rows).includes('Hedwig'), name);
  }
});

test('Ist die Karten-Sperre nicht lesbar, geht die Nachricht durch', async () => {
  await card();
  const b = bench({ over: faultyDb(db, (real) => ({ as: (role) => {
    const q = real.as(role);
    return { ...q, one: (sql, p) => (sql.includes('fn_get_hitl_pending_state') ? Promise.reject(new KernError('db', 'db_57014')) : q.one(sql, p)) };
  } })) });
  await b.send(OWNER, { text: 'Hallo' });
  assert.equal(b.runs.length, 1);
});

test('Sprache: das Transkript geht an den Verteiler, auch wenn es wie ein Befehl oder ein Danke klingt', async () => {
  for (const [kind, heard] of [['voice', '/help'], ['audio', 'Danke']] as const) {
    const b = bench({ heard: { ok: true, text: heard } });
    const { id } = await b.send(OWNER, { [kind]: { file_id: 'f', mime_type: 'audio/ogg' } });
    assert.deepEqual(b.events.filter((e) => e[0] !== 'open' && e[0] !== 'close'), [['voice', { fileId: 'f', mime: 'audio/ogg' }], ['run', 'orchestrator', heard]]);
    assert.deepEqual([b.events[0], b.runs[0]!.turn!.smalltalk, steps(b)], [['open', OWNER, `kern-${id}`], null, ['voice', 'kind_voice']]);
  }
});

test('Sprache nicht verstanden oder Ausfall: Anzeige aus, Text; ein Ausfall steht in der Morgen-Nachricht des Owners, eine stille Aufnahme nie', async () => {
  await admin.many('DELETE FROM agent.morning_notes');
  const noted = async () => (await admin.one<{ n: number }>("SELECT COALESCE(sum(cnt), 0)::int AS n FROM agent.morning_notes WHERE grp = 'voice' AND person_id = 'kern_erika'"))!.n;
  const cases: [string, Transcript, Event[], number][] = [
    ['still', { ok: false, error: 'voice_empty' }, [said('core.orch.voice_empty', PARTNER)], 0],
    ['Anbieter fehlt', { ok: false, error: 'voice_unavailable', reason: 'provider_missing', provider: 'muster' }, [said('core.orch.voice_unavailable', PARTNER)], 1],
    ['am selben Tag', { ok: false, error: 'voice_unavailable', reason: 'file' }, [said('core.orch.voice_unavailable', PARTNER)], 2],
  ];
  const base = (await admin.one<{ value: string }>("SELECT value FROM core.config WHERE category = 'general' AND key = 'docs_base_url'"))!.value;
  for (const [name, heard, want, notes] of cases) {
    const b = bench({ heard });
    const { id } = await b.send(PARTNER, { voice: { file_id: 'f' } });
    assert.deepEqual(b.events.slice(2), [['close', `kern-${id}`], ...want.map((e) => [e[0], e[1], String(e[2]).replace('{docs_url}', base)])], name);
    assert.deepEqual([b.runs.length, await noted()], [0, notes], name);
  }
  const { details } = (await admin.one<{ details: { params: JsonObject }[] }>("SELECT details FROM agent.morning_notes WHERE grp = 'voice'"))!;
  assert.deepEqual(details.map((x) => x.params.reason), [{ kind: 'tpl', value: 'core.orch.reason_provider_missing', params: { provider: 'muster' } }, 'file']);
});

test('Foto und Dokument: Augen, dann Anzeige, dann der Auftrag mit Marker; zu einem Video kommt ein fester Text, ein Sticker endet still', async () => {
  const b = bench();
  const { id } = await b.send(OWNER, { photo: [{ file_id: 'klein' }, { file_id: 'gross' }], caption: 'Kuchen' });
  assert.deepEqual(b.events, [['react', OWNER, id, '👀'], ['open', OWNER, `kern-${id}`], ['run', 'orchestrator', 'Kuchen [attachment file_id=gross type=photo]'], ['close', `kern-${id}`]]);
  assert.equal(b.runs[0]!.turn!.has_file, true);
  const doc = bench();
  await doc.send(OWNER, { document: { file_id: 'd', file_name: `${PRIVATE}.PDF` } });
  assert.equal(doc.runs[0]!.task, 'Der Nutzer hat ein Dokument ohne Bildunterschrift gesendet. [attachment file_id=d type=document ext=pdf]');
  const none = bench();
  assert.deepEqual([(await none.send(OWNER, { sticker: {} } as Partial<TgMessage>)).code, none.events], [undefined, []]);
  const video = bench();
  assert.deepEqual([(await video.send(PARTNER, { video: {} })).code, video.events, steps(video)], [undefined, [said('core.orch.unsupported_type', PARTNER)], ['unsupported_type']]);
});

test('Befehle: fester Weg ohne Lauf und ohne Anzeige; Groß- und Kleinschreibung und Zusätze sind egal, ein unbekannter Befehl ist Text', async () => {
  const chat = String(PARTNER);
  const cases: [string, Event, string][] = [
    ['/onboarding', ['onboarding', chat], 'menu_onboarding'],
    ['/reminders', ['reminders', chat], 'menu_reminders'], ['/Erinnerungen bitte', ['reminders', chat], 'menu_reminders'],
    ['/costs', ['cost', chat], 'menu_cost'], ['/kosten', ['cost', chat], 'menu_cost'],
    ['/persona', ['persona', 'kern_lena', chat], 'menu_persona'],
    ['/language', ['language', { personId: 'kern_lena', chatId: chat, mode: 'self', suggest: 'en' }], 'menu_language'],
    ['/sprache', ['language', { personId: 'kern_lena', chatId: chat, mode: 'self', suggest: 'en' }], 'menu_language'],
  ];
  for (const [command, want, step] of cases) {
    const b = bench();
    await b.send(PARTNER, { text: command }, 'en-GB');
    assert.deepEqual([b.events, steps(b)], [[['menu', ...want]], [step]], command);
  }
  const b = bench();
  await b.send(PARTNER, { text: '/kuchen backen' });
  assert.deepEqual(b.runs.map((r) => [r.agent, r.task]), [['orchestrator', '/kuchen backen']]);
});

test('„Was ist offen?“: Befehl und feste Sätze jeder Sprache bringen die Liste ohne Lauf, wie der gebaute Knoten „Command router“; alles andere ist Text', async () => {
  const { m } = (await db.as('host').one<{ m: { text: string } }>('SELECT core.fn_open_items_message($1) AS m', [String(PARTNER)]))!;
  const rule = once(() => {
    const { rules } = nodeOf(builtNodes('core', 'agent.orchestrator.main_route'), 'Command router').parameters as unknown as { rules: { values: { outputKey: string; conditions: { conditions: { leftValue: string }[] } }[] } };
    return rules.values.find((r) => r.outputKey === 'open')!.conditions.conditions[0]!.leftValue;
  });
  for (const [said, opens] of [
    ['/open', true], ['/Offen bitte', true], ['Was ist offen?', true], ['  was   IST noch offen ?!', true], ['What’s open?', true], ["what's still open", true], ['남은 일이 뭐야?', true],
    ['/offene', false], ['Was ist offen im Plan?', false], ['offen', false], ['?', false],
  ] as const) {
    const b = bench();
    await b.send(PARTNER, { text: said });
    const built = await values.recorded(`Offene Liste: ${said}`, () => String(evaluate(rule(), { 'Trigger normalize': { message: { text: said } } })));
    assert.deepEqual([built, steps(b)[0], b.runs.length], [String(opens), opens ? 'open_list' : 'kind_text', opens ? 0 : 1], said);
    if (opens) assert.deepEqual(b.events.map((e) => e.slice(0, 2)), [['text', PARTNER]], said);
  }
  const b = bench();
  await b.send(PARTNER, { text: '/open' });
  assert.equal(b.events[0]![2], escapeHtml(m.text));
  const blind = bench({ over: faultyDb(db, (real) => ({ as: (role) => {
    const q = real.as(role);
    return { ...q, one: async (sql, params) => { if (sql.includes('core.open.phrases')) throw new KernError('db', 'db_error'); return q.one(sql, params); } };
  } })) });
  await blind.send(PARTNER, { text: 'Was ist offen?' });
  assert.equal(blind.runs[0]!.task, 'Was ist offen?', 'unlesbare Sätze: Der Verteiler versteht die Frage auch');
});

test('Befehl eines Pakets: sein Agent mit dem festen Auftrag; kommt kein Lauf zustande, sagt es der Eingang', async () => {
  const b = bench();
  const { id } = await b.send(CHILD, { text: '/Alarmplan jetzt' });
  assert.deepEqual(b.events, [['open', CHILD, `kern-${id}`], ['run', 'muster_berater', 'Show the plan.'], ['close', `kern-${id}`]]);
  assert.deepEqual([b.runs[0]!.turn!.mode, b.runs[0]!.update_id, (await admin.one('SELECT result FROM agent.tg_updates'))!], ['command', id, { result: null }]);
  const failed = bench({ outcomes: [{ status: 'refused', error: 'unknown_agent' }] });
  const second = await failed.send(CHILD, { text: '/alarmplan' });
  assert.deepEqual([second.code, failed.events.slice(2)], ['unknown_agent', [['close', `kern-${second.id}`], ['alert', 'kern.ingress', 'unknown_agent'], said('core.orch.agent_unavailable', CHILD)]]);
});

test('/start: Owner vor und nach der Einrichtung, Mitglied, unlesbare Begrüßung; mit Zusatz ist es Text', async () => {
  const start = async (from: number, body = '/start', over?: Db) => { const b = bench({ over }); await b.send(from, { text: body }); return b; };
  const shown = async () => (await admin.one<{ t: string }>("SELECT core.fn_render_welcome('de')->>'text' AS t"))!.t;
  const buttons = [[[text('core.welcome.btn_household'), 'onboarding:core:household'], [text('core.welcome.btn_help'), 'help:overview']]];
  const back = await start(OWNER);
  assert.deepEqual([back.events, steps(back)], [[['text', OWNER, await shown()]], ['welcome_back']]);
  await admin.many("UPDATE agent.guide_onboarding_state SET status = 'unknown' WHERE section_key = 'household'");
  const fresh = await start(OWNER);
  assert.deepEqual([fresh.events, steps(fresh)], [[['text', OWNER, await shown(), buttons]], ['welcome_new']]);
  const broken = await start(OWNER, '/start', faultyDb(db, (real) => ({ as: (role) => {
    const q = real.as(role);
    return { ...q, one: (sql, p) => (sql.includes('fn_render_welcome') ? Promise.reject(new KernError('db', 'db_42501')) : q.one(sql, p)) };
  } })));
  assert.deepEqual(broken.events, [['text', OWNER, '👋 /help', buttons]]);
  await admin.many("UPDATE agent.guide_onboarding_state SET status = 'completed'");
  const example = (await admin.fn<{ example: string | null }>('core.fn_get_next_step', { chat_id: String(PARTNER), order: ['core:household'], plan_order: [], with_example: true })).example ?? text('core.next_step.example_neutral');
  const member = await start(PARTNER);
  assert.deepEqual([member.events, steps(member)], [[['text', PARTNER, text('core.welcome.member').replace('{example}', example)]], ['welcome_member']]);
  assert.equal((await start(OWNER, '/start abc')).runs[0]!.task, '/start abc');
});

test('/help: Übersicht in der Sprache der Person, sonst englisch, sonst ein Satz; geteilt wie im gebauten Ablauf', async () => {
  const block = (n: number, size: number) => `## Bereich ${n} <b>\n${'Zeile & mehr\n'.repeat(size)}`;
  const content = `# Hilfe\r\nEinleitung\r\n\r\n${[block(1, 60), block(2, 300), block(3, 40), block(4, 306)].join('\n')}`;
  // Zusammen genau 4000 Zeichen in der gesendeten Form, und zwei mehr.
  const full = (n: number) => `# Hilfe\n## a\n${'x'.repeat(n)}\n## b\n${'x'.repeat(n)}`;
  const t = { unavailable: text('core.help.unavailable'), index: text('core.help.index') };
  const own = { unavailable: 'Keine Hilfe da.', index: 'Mehr dazu:' };
  for (const c of [content, '', '  ', '# Nur Einleitung', block(1, 2), full(1995), full(1996)]) {
    const compared = values.group(`Hilfe: ${c.length} Zeichen, ${JSON.stringify(c.slice(0, 20))}`);
    await compared.same(splitHelp(c, own), () => runCode(builtNodes('core', 'main_route'), 'Split help', [{ content: c, t: { 'core.help.unavailable': own.unavailable, 'core.help.index': own.index } }]).map((r) => r.chunk), c.slice(0, 20));
    compared.end();
  }
  await admin.many('DELETE FROM core.help_catalog');
  const none = bench();
  await none.send(OWNER, { text: '/hilfe' });
  assert.deepEqual([none.events, steps(none)], [[said('core.help.unavailable')], ['help']]);
  for (const [lang, body] of [['en', 'English'], ['de', content]]) {
    await admin.many('INSERT INTO core.help_catalog (lang, content) VALUES ($1, $2)', [lang, body]);
    const b = bench();
    await sendHelp(String(OWNER), b.d);
    assert.deepEqual(b.events.map((e) => e[2]), splitHelp(body!, t).map(escapeHtml), lang);
  }
});

test('Fremder: hört nie etwas, auch nicht auf ein Danke; der Owner hört davon einmal je Stunde', async () => {
  const b = bench();
  await b.send(STRANGER, { text: 'Danke' });
  assert.deepEqual(b.events, [['still', OWNER, text('core.orch.unknown_user').replace('{name}', 'Nora').replace('{uid}', String(STRANGER)), [[[text('core.orch.btn_block'), `block:${STRANGER}`]]]]]);
  await b.send(STRANGER, { photo: [{ file_id: 'p' }] });
  await b.send(STRANGER, { text: '/start' });
  assert.deepEqual([b.events.length, steps(b)], [1, ['knock', 'knock', 'knock']]);
});

const invite = async (challenge: string, person: { person_id: string | null; role: string }) =>
  (await admin.one<{ id: number }>("INSERT INTO agent.pairing_state (role, person_id, challenge, expires_at) VALUES ($1, $2, $3, now() + interval '1 hour') RETURNING id", [person.role, person.person_id, challenge]))!.id;
const family = async (...persons: [string, 'owner' | 'partner', number?][]) => writeFamily(admin, persons.map(([person_id, role, telegram_user_id]) =>
  ({ person_id, first_name: 'Nora', last_name: 'Muster', role, birth_date: '1990-01-02', language: role === 'owner' ? 'de' : 'en', ...(telegram_user_id ? { telegram_user_id } : {}) })));

test('Einladung: Der Owner entscheidet, das Mitglied wartet; nach einem Abbruch kommt beides noch einmal gleich, eingelöst wird einmal; ein weiterer Tipp auf den Link sagt nur wieder „wartet“', async () => {
  await family(['kern_erika', 'owner', OWNER], ['kern_nora', 'partner']);
  const id = await invite('ErfundeneEinladung1', { person_id: 'kern_nora', role: 'partner' });
  const cut = bench({ failSend: true });
  const first = await cut.send(STRANGER, { text: '/start ErfundeneEinladung1' }, 'en-GB');
  assert.equal(first.code, 'telegram_unreachable');
  const b = bench();
  assert.equal(await first.again(b), undefined);
  const row = await admin.one('SELECT claimed_uid::text AS uid, language_hint AS lang, consumed_at FROM agent.pairing_state');
  assert.deepEqual(row, { uid: String(STRANGER), lang: 'en', consumed_at: null });
  const waiting = ['text', STRANGER, text('core.orch.member_waiting', 'en').replace('{owner}', 'Nora')];
  assert.deepEqual(b.events, [
    ['still', OWNER, text('core.orch.invite_request').replace('{name}', 'Nora Muster').replace('{role}', text('core.enum.role.partner')),
      [[[text('core.orch.btn_confirm'), `confirm:${id}`], [text('core.orch.btn_reject'), `reject:${id}`]]]],
    waiting,
  ]);
  assert.deepEqual([steps(cut), steps(b)], [['pairing_staged'], ['pairing_staged']]);

  // Ein offener Code des Owners: Jeder falsche Versuch zählte an ihm.
  await invite('ErfundenerCode5', { person_id: null, role: 'owner' });
  const second = await bench({ failSend: true }).send(STRANGER, { text: '/start ErfundeneEinladung1' });
  const again = bench();
  assert.deepEqual([second.code, await second.again(again)], ['telegram_unreachable', undefined]);
  assert.deepEqual([again.events, steps(again)], [[waiting], ['pairing_pending']]);
  assert.deepEqual(await admin.many('SELECT consumed_at, fail_count FROM agent.pairing_state'), Array(2).fill({ consumed_at: null, fail_count: 0 }));
});

test('Erster Owner: sofort verbunden, auch wenn die Antwort erst im zweiten Versuch ankommt; falscher Code, fehlender Platzhalter und der Code von jemandem, der nicht mehr Owner ist, sind ungültig', async () => {
  await family(['kern_erika', 'owner']);
  await invite('ErfundenerCode2', { person_id: null, role: 'owner' });
  const wrong = bench();
  await wrong.send(STRANGER, { text: '/start falsch' });
  assert.deepEqual(wrong.events, [said('core.orch.pairing_invalid', STRANGER)]);
  const first = await bench({ failSend: true }).send(STRANGER, { text: '/start ErfundenerCode2' });
  // Beim zweiten Versuch ist der Absender schon bekannt.
  const b = bench();
  await first.again(b);
  assert.deepEqual([b.events, b.runs.length], [[said('core.orch.pairing_ok', STRANGER)], 0]);
  await invite('ErfundenerCode3', { person_id: null, role: 'owner' });
  const taken = bench();
  await taken.send(PARTNER, { text: '/start ErfundenerCode3' });
  assert.deepEqual([taken.events, (await admin.one("SELECT consumed_at FROM agent.pairing_state WHERE challenge = 'ErfundenerCode3'"))!], [[said('core.orch.pairing_invalid', PARTNER)], { consumed_at: null }]);
  await family(['kern_erika', 'owner', OWNER], ['kern_nora', 'partner']);
  await admin.many('DELETE FROM agent.pairing_state');
  await invite('ErfundenerCode6', { person_id: 'kern_nora', role: 'owner' });
  const former = bench();
  await former.send(STRANGER, { text: '/start ErfundenerCode6' });
  assert.deepEqual([former.events, await admin.one('SELECT consumed_at IS NOT NULL AS used FROM agent.pairing_state')], [[said('core.orch.pairing_invalid', STRANGER)], { used: true }]);
});

test('Abbruch nach dem Merken an der Karte: Der zweite Versuch sagt dasselbe, auch wenn die Karte inzwischen weg ist, und merkt nichts doppelt', async () => {
  await card();
  const first = await bench({ failSend: true }).send(OWNER, { text: 'Lieber Mai' });
  const b = bench();
  await first.again(b);
  assert.deepEqual([await cardNote(), b.events], ['Lieber Mai', [said('core.orch.card_note_saved')]]);
  await admin.many('DELETE FROM agent.hitl_pending');
  const late = bench();
  await first.again(late);
  assert.deepEqual([late.events, late.runs.length], [[said('core.orch.card_note_saved')], 0]);
});

test('Abbruch erst nach der Bindung: Der zweite Versuch startet den Lauf, trifft auf eine Karte oder kennt das Konto nicht mehr; das alte Ergebnis stört nicht', async () => {
  const stopped = () => bench({ outcomes: [{ status: 'failed', run_id: '', code: 'stopped' }] });
  const first = await stopped().send(OWNER, { text: 'Hallo' });
  const plain = bench();
  await first.again(plain);
  assert.deepEqual([plain.runs.map((r) => r.task), plain.events.filter((e) => e[0] === 'text')], [['Hallo'], []]);
  await card();
  const b = bench();
  await first.again(b);
  assert.deepEqual([b.events, await cardNote()], [[said('core.orch.card_open')], null]);

  const other = await stopped().send(PARTNER, { text: 'Hallo' });
  const invited = await stopped().send(PARTNER, { text: '/start ErfundeneEinladung4' });
  await family(['kern_erika', 'owner', OWNER], ['kern_nora', 'partner']);
  const gone = bench();
  await other.again(gone);
  assert.deepEqual([gone.events, steps(gone)], [[], ['knock']]);
  await invite('ErfundeneEinladung4', { person_id: 'kern_nora', role: 'partner' });
  const back = bench();
  await invited.again(back);
  assert.deepEqual([steps(back), back.events.map((e) => e[1]), (await admin.one('SELECT claimed_uid::text AS uid FROM agent.pairing_state'))!], [['pairing_staged'], [OWNER, PARTNER], { uid: String(PARTNER) }]);
});

test('Ausgang des Laufs: Was er selbst gesagt hat, wiederholt der Eingang nicht; ohne Lauf-Zeile antwortet er', async () => {
  const cases: [string, RunOutcome, string | undefined, 'still' | 'alarm' | 'text'][] = [
    ['Karte offen', { status: 'parked', run_id: 'r', token: 't' }, undefined, 'still'],
    ['Tor hat abgelehnt', { status: 'refused', error: 'household_only', output: 'Nein.' }, undefined, 'still'],
    ['läuft schon', { status: 'refused', error: 'run_exists' }, undefined, 'still'],
    ['gescheitert', { status: 'failed', run_id: 'r', code: 'overloaded' }, 'overloaded', 'still'],
    ['Dienst hält an, ohne Lauf-Zeile', { status: 'failed', run_id: '', code: 'stopped' }, 'stopped', 'still'],
    ['Agent fehlt', { status: 'refused', error: 'unknown_agent' }, 'unknown_agent', 'alarm'],
    ['ohne Lauf-Zeile', { status: 'failed', run_id: '', code: 'finish_turn_missing' }, 'finish_turn_missing', 'text'],
  ];
  for (const [name, outcome, want, after] of cases) {
    const b = bench({ outcomes: [outcome] });
    const { id, code } = await b.send(OWNER, { text: 'Hallo' });
    const expected = [
      ...(outcome.status === 'parked' ? [] : [['close', `kern-${id}`]]), ...(after === 'alarm' ? [['alert', 'kern.ingress', want]] : []),
      ...(after === 'still' ? [] : [said('core.orch.relay_empty')]),
    ];
    assert.deepEqual([code, b.events.slice(2)], [want, expected], name);
  }
  // Nur die Bestätigung ging verloren: derselbe Auftrag noch einmal, mit derselben Kennung.
  for (const code of ['db_unreachable', 'db_57p01', 'db_57p03']) {
    const b = bench({ outcomes: [{ status: 'failed', run_id: '', code }] });
    assert.equal((await b.send(OWNER, { text: 'Hallo' })).code, undefined, code);
    assert.equal(b.runs.length, 2, code);
    assert.deepEqual(b.runs[1], b.runs[0]);
    assert.ok(!b.events.some((e) => e[0] === 'text'), code);
  }
});

test('KI-Pause: Die Nachricht wird gemerkt und beantwortet; ein anderer Fehler bleibt dem Aufrufer', async () => {
  const b = bench();
  const { id } = await b.send(PARTNER, { text: 'Hallo' });
  await admin.many("UPDATE agent.tg_updates SET state = 'working' WHERE update_id = $1", [id]);
  const pause = { chatId: String(PARTNER), updateId: id };
  b.events.length = 0;
  assert.equal(await tellPause({ ...pause, code: 'rate_limited' }, b.d), false);
  assert.deepEqual(b.events, []);
  assert.equal(await tellPause({ ...pause, code: 'spend_limit', resumeAt: '2027-02-01T00:00:00Z' }, b.d), true);
  const held = await admin.many<{ id: string }>('SELECT update_id::text AS id FROM agent.llm_held_messages');
  assert.deepEqual(held, [{ id: String(id + 500_000) }]);
  assert.deepEqual(b.events.map((e) => e[1]).sort(), [OWNER, PARTNER]);
  assert.ok(String(b.events.find((e) => e[1] === PARTNER)![2]).includes(text('core.llm_pause.member_held')));
  assert.match(JSON.stringify(b.events.find((e) => e[1] === OWNER)![3]), /llm:guide:.*llm:wait:/, 'Karte an den Owner, auch mit dem Knopf bis zum Datum');
  // Nach einer Karte ist der Inhalt weg: Die Antwort kommt trotzdem, gemerkt wird nichts Neues.
  await admin.fn('agent.fn_finish_update', { update_id: id });
  b.events.length = 0;
  assert.equal(await tellPause({ ...pause, code: 'spend_limit' }, b.d), true);
  assert.deepEqual(b.events.map((e) => e[1]), [PARTNER]);
  // Wer schrieb, ist nicht erreichbar: Die Karte kommt je Vorfall nur einmal und geht trotzdem hinaus.
  await admin.many('DELETE FROM core.llm_incidents');
  const mute = bench({ failSend: PARTNER });
  assert.equal(await tellPause({ ...pause, code: 'spend_limit' }, mute.d), true);
  assert.deepEqual([mute.events.map((e) => e[1]), mute.rows.map((r) => r.fields.code)], [[OWNER], ['telegram_unreachable']]);
});
