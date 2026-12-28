// Naht zu n8n: starten mit eigener Kennung, abholen in Schleife, und was der Kern selbst sendet, wenn niemand abholt. Echter Zusammenbau, echte
// Datenbank; gerufen wird nur, was auch der Verteiler in n8n ruft. Grenzen in Sekunden prüft tests/db/core/test_fn_run_collect.sql.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import type { TestContext } from 'node:test';
import type { KernUnderTest } from '../src/main.ts';
import { KernError } from '../src/types.ts';
import type { Db, FnName, JsonObject, Queryable, TelegramOut } from '../src/types.ts';
import { makeUncollected } from '../src/uncollected.ts';
import { call, CHILD, collectLog, faultyDb, freshDb, household, kern, lastCard, mocks, OWNER, REPO, seedRegistries, sleep, tap, text, until } from './helpers.ts';
import type { Mocks } from './helpers.ts';

const say = (title: string): string => `Notiz ${title}`;
const answer = (title: string, final: string, more: JsonObject = {}): JsonObject => ({ match: say(title), per_run: true, calls: [], final, ...more });
const note = (title: string, more: JsonObject = {}): JsonObject => answer(title, `Antwort zu ${title}.`, { calls: [{ tool: 'tool_note_info', args: { title } }], ...more });
// Zeilen, die erst der Verteiler auswertet.
const MARKED = { Auswahl: 'Welches Konto?\nCHOICES Giro | Depot', Abgabe: 'Ich gebe das weiter.\nHANDOVER: finance', Schritt: 'Steht.\nNEXT_STEP', Stille: 'NO_REPLY' };
const mark = { tool: 'tool_set_onboarding_section', args: { section_key: 'wishes', status: 'completed' } };

let m: Mocks;
let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
before(async () => {
  m = await mocks([
    ...Object.entries(MARKED).map(([title, final]) => answer(title, final)), answer('Langsam', 'Antwort zu Langsam.', { delay_ms: 1_500 }),
    answer('Zugleich', 'x'), answer('Ueberholt', 'x'), answer('Bestaetigung', 'Antwort zu Bestaetigung.'), answer('Fertig', 'Antwort zu Fertig.'),
    note('Karte'), note('Kartenneustart'), note('Aufgegeben', { delay_ms: 1_500 }), note('Mittendrin', { delay_ms: 1_500 }),
    note('Niemand', { final: 'Die Notiz Niemand steht. Den Rest gebe ich weiter.\nHANDOVER: finance' }),
    answer('Einrichtung', 'Eingerichtet.', { calls: [mark, mark] }),
  ]);
  ({ db, admin, drop } = await freshDb());
  await household(admin);
});
after(async () => { await m?.stop(); await drop?.(); });

async function withKern(work: (k: KernUnderTest) => Promise<void>, o: Partial<Parameters<typeof kern>[0]> = {}): Promise<void> {
  const k = await kern({ db, mocks: m, ...o });
  try { await work(k); } finally { await k.stop({ waitMs: 5_000 }); }
}
const post = (k: KernUnderTest, title: string, run_id: string, more: JsonObject = {}) => call(k, 'POST', '/runs', { run_id, agent: 'demo_agent', task: say(title), chat_id: String(OWNER), ...more });
async function start(k: KernUnderTest, title: string, more: JsonObject = {}): Promise<string> {
  const run_id = randomUUID();
  const r = await post(k, title, run_id, more);
  assert.deepEqual([r.status, r.body], [202, { ok: true, run_id }]);
  return run_id;
}
const collect = async (k: KernUnderTest, id: string, wait = 0): Promise<JsonObject> => {
  const r = await call(k, 'POST', `/runs/${id}/collect?wait=${wait}`);
  assert.equal(r.status, 200, JSON.stringify(r.body));
  return r.body;
};
const done = (output: string, more: JsonObject = {}): JsonObject => ({ ok: true, final: true, state: 'done', output, error: null, events: [], ...more });
const open = (state: string): JsonObject => ({ ok: true, final: false, state });
const cardFor = (title: string) => until(() => { const c = lastCard(m.tgCalls(), OWNER); return c?.text.includes(title) ? c : null; }, `Karte zu ${title}`);
const ended = (id: string) => until(async () => (await admin.one<{ x: boolean }>('SELECT finished_at IS NOT NULL AS x FROM agent.runs WHERE run_id = $1', [id]))!.x, 'Lauf endet');
const asked = (title: string): number => m.modelCalls().filter((c) => String(c.task).includes(say(title))).length;
const locks = async (): Promise<number> => (await admin.many('SELECT 1 AS x FROM agent.hitl_pending WHERE chat_id = $1', [OWNER])).length;
const saved = async (title: string): Promise<number> => (await admin.many('SELECT 1 AS x FROM career.job_matches WHERE title = $1', [title])).length;
// Alles an den Owner außer Karten.
const messages = (): string[] => m.tgCalls('sendMessage').filter((c) => String(c.body.chat_id) === String(OWNER) && !c.body.reply_markup).map((c) => String(c.body.text));
const age = (id: string) => admin.many("UPDATE agent.runs SET finished_at = finished_at - interval '2 minutes' WHERE run_id = $1", [id]);
// Uhr des Dienstes vorstellen: Selbst sendet er frühestens 90 s nach seinem Start.
const later = (t: TestContext): void => { const real = Date.now.bind(Date); t.mock.method(Date, 'now', () => real() + 91_000); };
// Zugang, bei dem nach dem ersten Anlegen eines Laufs etwas passiert, bevor der Dienst die Antwort bekommt.
function afterFirstStart(what: () => Promise<void>): Db {
  let first = true;
  return faultyDb(db, (real) => ({ as: (role) => {
    const q = real.as(role);
    return { ...q, fn: async <T>(name: FnName, p: JsonObject): Promise<T> => {
      const r = await q.fn<T>(name, p);
      if (name === 'agent.fn_run_start' && first) { first = false; await what(); }
      return r;
    } };
  } }));
}

test('Start antwortet sofort; die zweite Abholung bringt die Antwort, jede weitere dieselbe; Marken-Zeilen wörtlich, eine Ablehnung mit Code', () => withKern(async (k) => {
  const id = await start(k, 'Langsam');
  assert.deepEqual(await collect(k, id), open('running'));
  assert.deepEqual(await collect(k, id, 25), done('Antwort zu Langsam.'));
  assert.deepEqual(await collect(k, id), done('Antwort zu Langsam.'));
  for (const [title, output] of Object.entries(MARKED)) assert.deepEqual(await collect(k, await start(k, title), 25), done(output), title);
  assert.deepEqual(await collect(k, await start(k, 'Langsam', { chat_id: String(CHILD) }), 25), done(text('core.dispatch.household_only'), { error: 'household_only' }));
  assert.deepEqual(messages(), [], 'senden muss, wer abholt');
}));

test('Karte: warten, tippen, abholen; die Sperre im Chat bleibt für den, der die Antwort sendet', () => withKern(async (k) => {
  const id = await start(k, 'Karte');
  const card = await cardFor('Karte');
  assert.deepEqual(await collect(k, id), open('waiting'));
  await tap(k, OWNER, `hitl:${card.token}:a`);
  assert.deepEqual(await collect(k, id, 25), done('Antwort zu Karte.'));
  assert.deepEqual([await saved('Karte'), await locks(), messages()], [1, 1, []]);
  await admin.many('DELETE FROM agent.hitl_pending');
}));

test('Doppelter Start, zugleich und nachher: ein Lauf, ein Modell-Aufruf; ein anderer Auftrag unter derselben Kennung ist ein Konflikt', () => withKern(async (k) => {
  const id = randomUUID();
  const all = await Promise.all([1, 2, 3, 4].map(() => post(k, 'Zugleich', id)));
  assert.deepEqual(all.map((r) => [r.status, r.body]), all.map(() => [202, { ok: true, run_id: id }]));
  assert.deepEqual(await collect(k, id, 25), done('x'));
  assert.equal((await post(k, 'Zugleich', id)).status, 202);
  assert.equal((await post(k, 'Karte', id)).status, 409);
  await k.stop({ waitMs: 5_000 });
  assert.equal(asked('Zugleich'), 1);
}));

test('Der zweite Start überholt die Antwort des ersten: trotzdem ein Modell-Aufruf', () => withKern(async (k) => {
  const id = randomUUID();
  const both = await Promise.all([post(k, 'Ueberholt', id), sleep(100).then(() => post(k, 'Ueberholt', id))]);
  assert.deepEqual(both.map((r) => r.status), [202, 202]);
  assert.deepEqual(await collect(k, id, 25), done('x'));
  await k.stop({ waitMs: 5_000 });
  assert.equal(asked('Ueberholt'), 1);
}, { db: afterFirstStart(() => sleep(600)) }));

test('Zeile angelegt, Bestätigung verloren: Der zweite Start rechnet den Lauf, der dritte nicht noch einmal', () => withKern(async (k) => {
  const id = randomUUID();
  assert.equal((await post(k, 'Bestaetigung', id)).status, 500);
  assert.deepEqual(await collect(k, id), open('running'));
  for (const _ of [2, 3]) assert.equal((await post(k, 'Bestaetigung', id)).status, 202);
  assert.deepEqual(await collect(k, id, 25), done('Antwort zu Bestaetigung.'));
  await k.stop({ waitMs: 5_000 });
  assert.equal(asked('Bestaetigung'), 1);
}, { db: afterFirstStart(() => Promise.reject(new KernError('db', 'db_unreachable'))) }));

test('Antwort fertig, dann Neustart nach mehr als 90 s: n8n bekommt sie, auch nach einem zweiten Start ohne neue Rechnung; der Kern schweigt', async (t) => {
  let id = '';
  await withKern(async (k) => { id = await start(k, 'Fertig'); await ended(id); });
  await age(id);
  const before = messages();
  await withKern(async (k) => {
    assert.equal((await post(k, 'Fertig', id)).status, 202);
    await k.scheduler.tick();
    // Der Durchgang wartet nicht auf das eigene Senden.
    await sleep(300);
    assert.deepEqual(await collect(k, id), done('Antwort zu Fertig.'));
    later(t);
    await k.scheduler.tick();
  });
  assert.deepEqual([messages(), asked('Fertig')], [before, 1]);
});

test('Neustart mitten im Lauf: n8n liest „unterbrochen“, der Kern meldet nichts selbst', async () => {
  const first = await kern({ db, mocks: m });
  let id = '';
  try {
    id = await start(first, 'Mittendrin');
    await until(() => asked('Mittendrin') === 1, 'Modell gefragt');
  } finally { await first.kill(); }
  const before = messages();
  await withKern(async (k) => {
    assert.deepEqual(await collect(k, id), done(text('core.run.interrupted'), { state: 'failed', error: 'interrupted' }));
  });
  assert.deepEqual(messages(), before);
});

test('Neustart bei offener Karte: n8n startet noch einmal und fragt weiter, der Tipp gilt, gerechnet wird nur einmal', async () => {
  let id = '';
  await withKern(async (k) => { id = await start(k, 'Kartenneustart'); await cardFor('Kartenneustart'); });
  await withKern(async (k) => {
    assert.equal((await post(k, 'Kartenneustart', id)).status, 202);
    assert.deepEqual(await collect(k, id), open('waiting'));
    await tap(k, OWNER, `hitl:${(await cardFor('Kartenneustart')).token}:a`);
    assert.deepEqual(await collect(k, id, 25), done('Antwort zu Kartenneustart.'));
    assert.equal(await saved('Kartenneustart'), 1);
  });
  assert.equal(asked('Kartenneustart'), 2, 'vor der Karte und nach dem Tipp');
  await admin.many('DELETE FROM agent.hitl_pending');
});

test('Niemand holt ab: nach 90 s genau eine Nachricht vom Kern, ohne Marken-Zeile; die Sperre fällt, spätes Abholen schweigt', async (t) => {
  const before = messages().length;
  let id = '';
  await withKern(async (k) => {
    id = await start(k, 'Niemand');
    await tap(k, OWNER, `hitl:${(await cardFor('Niemand')).token}:a`);
    await ended(id);
    assert.equal(await locks(), 1);
    await age(id);
    later(t);
    await k.scheduler.tick();
    await until(() => messages().length > before, 'Nachricht vom Kern');
    await k.scheduler.tick();
    assert.deepEqual(await collect(k, id), done('NO_REPLY'));
  });
  assert.deepEqual(messages().slice(before), [`${text('core.orch.handover_part')}\nDie Notiz Niemand steht. Den Rest gebe ich weiter.`]);
  assert.equal(await locks(), 0);
});

test('n8n hat aufgegeben, danach kommt die Karte und das Ja: eine Nachricht vom Kern', async (t) => {
  const before = messages().length;
  await withKern(async (k) => {
    const id = await start(k, 'Aufgegeben');
    assert.deepEqual(await admin.fn('agent.fn_run_collect', { run_id: id, lost: true }), done(text('core.dispatch.no_answer'), { state: 'running', error: 'kern_unreachable' }));
    await tap(k, OWNER, `hitl:${(await cardFor('Aufgegeben')).token}:a`);
    await ended(id);
    await age(id);
    later(t);
    await k.scheduler.tick();
    await until(() => messages().length > before, 'Nachricht vom Kern');
    await k.scheduler.tick();
  });
  assert.deepEqual([messages().slice(before), await saved('Aufgegeben')], [['Antwort zu Aufgegeben.'], 1]);
});

test('Letzter Abschnitt der Einrichtung: genau ein Ereignis, auch wenn das Modell ihn zweimal setzt', async () => {
  await seedRegistries(admin, 'estate');
  await admin.many("UPDATE estate.onboarding_state SET status = CASE section_key WHEN 'wishes' THEN 'unknown' ELSE 'completed' END");
  await withKern(async (k) => {
    const id = await start(k, 'Einrichtung', { agent: 'estate_advisor' });
    const expected = done('Eingerichtet.', { events: [{ package: 'estate', area_all_skipped: false }] });
    assert.deepEqual([await collect(k, id, 25), await collect(k, id)], [expected, expected]);
  }, { packagesDir: join(REPO, 'packages'), agents: ['estate_advisor'] });
});

test('Selbst senden wirft nie: ein Fehler trifft nur diese Antwort, der Owner erfährt ihn, die Sperre fällt trotzdem', async () => {
  const { log } = collectLog();
  const sent: string[][] = [];
  const alerts: unknown[] = [];
  const unlocked: unknown[] = [];
  const row = (chat_id: string, output: string, failed = false) => ({ run_id: `lauf-${chat_id}`, chat_id, lang: 'de', output, failed });
  const make = (take: () => Promise<unknown>, notBefore = 0) => makeUncollected({
    db: { as: () => ({ fn: (name: string, p: JsonObject) => { if (name === 'agent.fn_run_take_uncollected') return take(); unlocked.push(p.chat_id); return Promise.reject(new KernError('db', 'db_57014')); } }) } as unknown as Db,
    tg: { sendText: (chat: string, s: string) => { if (chat === '1') return Promise.reject(new KernError('telegram', 'tg_403')); sent.push([chat, s]); return Promise.resolve([1]); } } as unknown as TelegramOut,
    log, alert: (where, err, run) => { alerts.push([where, (err as KernError).code, run]); return Promise.reject(new Error('Meldung scheitert')); }, specialists: ['finance'], text: (key, lang) => Promise.resolve(`${key} ${lang}`), notBefore });
  // Der Text eines gescheiterten Laufs kommt fertig aus der Datenbank; NO_REPLY heißt bewusst nichts.
  const rows = [row('1', 'verloren'), row('2', 'HANDOVER: finance'), row('3', 'NO_REPLY'), row('4', 'Unterbrochen.\nNEXT_STEP', true)];
  assert.equal(await make(() => Promise.resolve({ ok: true, runs: rows })).send(), 2);
  assert.deepEqual(sent, [['2', 'core.orch.handover_open de'], ['4', 'Unterbrochen.\nNEXT_STEP']]);
  assert.deepEqual([alerts, unlocked], [[['kern.uncollected', 'tg_403', 'lauf-1']], ['1', '2', '3', '4']]);
  assert.equal(await make(() => Promise.reject(new KernError('db', 'db_unreachable'))).send(), 0);
  assert.deepEqual(alerts.at(-1), ['kern.uncollected', 'db_unreachable', undefined]);
  assert.equal(await make(() => Promise.reject(new Error('zu früh gefragt')), Date.now() + 60_000).send(), 0);
  assert.equal(alerts.length, 2);
});
