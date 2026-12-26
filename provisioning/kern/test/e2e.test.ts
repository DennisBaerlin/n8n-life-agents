// Das Ganze im echten Zusammenbau: Anfrage, Modell-Attrappe, Karte, Tipp, Schreibvorgang, Antwort. Fälle E1 bis E4, E8 bis E10, E12 und
// E14 bis E16 des Vertrags; Neustart und Absturz stehen in restart.test.ts. Jeder Titel kommt nur in einem Fall vor: Er ist zugleich
// Szenario und Suchwort in der Datenbank.
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { after, before, test } from 'node:test';
import type { KernUnderTest } from '../src/main.ts';
import { KernError } from '../src/types.ts';
import type { Db, Json, JsonObject, Queryable } from '../src/types.ts';
import { CHILD, OWNER, PARTNER, STRANGER, breakWrite, call, freshDb, household, kern, lastCard, mocks, tap, text, until } from './helpers.ts';
import type { Mocks } from './helpers.ts';

const say = (title: string): string => `Notiz ${title}`;
const note = (title: string, tool = 'tool_note_info', args: JsonObject = {}): JsonObject => (
  { match: say(title), per_run: true, calls: [{ tool, args: { title, ...args } }], final: `Antwort zu ${title}.` });
const SCENARIOS: JsonObject[] = [
  ...['Bestätigt', 'Abgelehnt', 'Angepasst', 'Abgelaufen', 'Doppeltipp', 'Sendefehler', 'Weckruf', 'Commitriss', 'Datenbankweg', 'Fremdertipp', 'Zuspät', 'Schreibfehler'].map((t) => note(t)),
  ...[0, 1, 2, 3].map((i) => note(`Wettlauf${i}`)),
  note('Stufeinfo'), note('Stufefreigabe', 'tool_note_approval'), note('Stufeneinowner', 'tool_note_approval'), note('Stufeowner', 'tool_note_owner'), note('Stufeselbst', 'tool_note_self'),
  note('Bildkarte'), note('Stoppkarte'), note('Stoppspät', 'tool_note_self'),
  { match: say('Weckadresse'), per_run: true, calls: [{ tool: 'Call_agent_demo_agent', args: {} }, { tool: 'tool_note_info', args: { title: 'Weckadresse' } }], final: 'x', final_router: 'Antwort nach dem Wecken.' },
  note('Probelauf', 'tool_note_info', { score: 9 }),
  ...['Kontoweg', 'Kontowegja', 'Kontospät'].map((title) => ({ match: say(title), per_run: true, calls: [{ tool: 'Call_agent_demo_agent', args: {} }, { tool: 'tool_note_self', args: { title } }, { tool: 'tool_list_notes', args: {} }], final: 'x', final_router: `Antwort zu ${title}.` })),
  { match: 'Schlag nach: Erle', per_run: true, calls: [{ tool: 'tool_lookup', args: { query: 'Erle' } }], final: 'x', final_router: 'Antwort zum Nachschlagen.' },
  { match: say('Kinderweg'), per_run: true, calls: [{ tool: 'Call_agent_demo_agent', args: {} }, { tool: 'tool_note_info', args: { title: 'Kinderweg' } }], final: 'x', final_router: 'Antwort zum Kinderweg.' },
];

let m: Mocks;
let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
before(async () => {
  m = await mocks(SCENARIOS);
  ({ db, admin, drop } = await freshDb());
  await household(admin);
});
after(async () => { await m?.stop(); await drop?.(); });

async function withKern(work: (k: KernUnderTest) => Promise<void>, over: Db = db): Promise<void> {
  const k = await kern({ db: over, mocks: m });
  try { await work(k); } finally { await k.stop({ waitMs: 5_000 }); }
}
async function ask(k: KernUnderTest, chat: number, task: string, agent = 'demo_agent'): Promise<string> {
  const run_id = randomUUID();
  const r = await call(k, 'POST', '/runs', { run_id, agent, task, chat_id: String(chat), deliver: 'telegram' });
  assert.deepEqual([r.status, r.body], [202, { ok: true, run_id }]);
  return run_id;
}
const rows = async (title: string): Promise<number> => (await admin.one<{ n: number }>('SELECT count(*)::int AS n FROM career.job_matches WHERE title = $1', [title]))!.n;
const cardFor = (chat: number, title: string) => until(() => { const c = lastCard(m.tgCalls(), chat); return c?.text.includes(title) ? c : null; }, `Karte zu ${title}`);
const sent = (chat: number, needle: string): number => m.tgCalls('sendMessage').filter((c) => String(c.body.chat_id) === String(chat) && String(c.body.text).includes(needle)).length;
const steps = (runId: string, kind: string) => admin.many<{ ok: boolean | null; code: string | null; content: { result?: JsonObject } | null }>(
  'SELECT ok, code, content FROM agent.run_steps WHERE run_id = $1 AND kind = $2 ORDER BY seq', [runId, kind]);
const state = async (runId: string): Promise<string> => (await admin.one<{ state: string }>('SELECT state FROM agent.runs WHERE run_id = $1', [runId]))!.state;
const finished = (runId: string) => until(async () => { const s = await state(runId); return s !== 'running' && s !== 'waiting' ? s : null; }, `Lauf ${runId} endet`);
// Endet ohne Karte: Ausgabe wie sie der Aufrufer sieht, dazu der Code einer Ablehnung.
async function answered(k: KernUnderTest, runId: string): Promise<{ output: Json; refused: string | null }> {
  assert.equal(await finished(runId), 'done');
  const { body } = await call(k, 'GET', `/runs/${runId}`);
  return { output: (body.run as JsonObject).output ?? null, refused: (await steps(runId, 'error'))[0]?.code ?? null };
}
const toolResult = async (runId: string): Promise<JsonObject> => (await steps(runId, 'tool'))[0]?.content?.result ?? {};
const pendingState = async (chat: number) => (await admin.one<{ s: string | null }>('SELECT agent.fn_get_hitl_pending_state($1) AS s', [chat]))!.s;
// Die Sperre fällt erst nach der gesendeten Antwort, der Lauf ist da schon beendet.
const unlocked = (chat: number) => until(async () => (await pendingState(chat)) === null, 'Sperre im Chat weg');
const openCards = async (): Promise<number> => (await admin.one<{ n: number }>("SELECT count(*)::int AS n FROM agent.hitl_cards WHERE status = 'open' AND stage <> 'info'"))!.n;
const expireCards = () => admin.many("UPDATE agent.hitl_cards SET expires_at = created_at + interval '1 millisecond' WHERE status = 'open'");

async function parked(k: KernUnderTest, chat: number, title: string) {
  return { runId: await ask(k, chat, say(title)), card: await cardFor(chat, title) };
}

test('E1 Owner bestätigt: eine Zeile, ein Schreibvorgang, Antwort im Chat', () => withKern(async (k) => {
  const { runId, card } = await parked(k, OWNER, 'Bestätigt');
  assert.deepEqual(card.choices, ['a', 'e', 'd']);
  assert.ok(card.text.includes('Bestätigt'));
  assert.equal(await rows('Bestätigt'), 0, 'vor dem Ja ist nichts gespeichert');
  assert.deepEqual(await tap(k, OWNER, `hitl:${card.token}:a`), { handled: true });
  assert.equal(await finished(runId), 'done');
  assert.equal(await rows('Bestätigt'), 1);
  assert.deepEqual((await steps(runId, 'write_finished')).map((s) => s.ok), [true]);
  assert.equal((await toolResult(runId)).ok, true);
  await until(() => sent(OWNER, 'Antwort zu Bestätigt.') === 1, 'Antwort im Chat');
  const shown = await call(k, 'GET', `/runs/${runId}`);
  assert.equal((shown.body.run as JsonObject).state, 'done');
  await unlocked(OWNER);
}));

test('E2 Ablehnen, Anpassen, Ablauf: keine Zeile, der passende Satz ans Modell', () => withKern(async (k) => {
  for (const [title, choice, sentence, outcome] of [['Abgelehnt', 'd', 'tapped the cancel button', 'declined'], ['Angepasst', 'e', 'tapped the adjust button', 'adjust'],
    ['Abgelaufen', '', 'nobody tapped a button within the time limit', 'expired']] as const) {
    const { runId, card } = await parked(k, OWNER, title);
    if (choice) await tap(k, OWNER, `hitl:${card.token}:${choice}`);
    else { await expireCards(); await k.scheduler.tick(); }
    assert.equal(await finished(runId), 'done', title);
    const result = await toolResult(runId);
    assert.ok(String(result.message).includes(sentence), `${title}: ${result.message}`);
    assert.equal(result.outcome, outcome);
    assert.equal(await rows(title), 0);
    assert.equal((await steps(runId, 'write_started')).length, 0);
  }
}));

test('E3 Mitglied: jede Stufe geht ihren Weg', () => withKern(async (k) => {
  const info = await parked(k, PARTNER, 'Stufeinfo');
  assert.equal(sent(OWNER, 'Stufeinfo'), 0, 'der Owner erfährt erst nach dem Ja davon');
  await tap(k, PARTNER, `hitl:${info.card.token}:a`);
  assert.equal(await finished(info.runId), 'done');
  assert.equal(await rows('Stufeinfo'), 1);
  assert.equal(sent(OWNER, 'Stufeinfo'), 1);

  const both = await parked(k, PARTNER, 'Stufefreigabe');
  await tap(k, OWNER, `hitl:${both.card.token}:a`);
  assert.equal(await state(both.runId), 'waiting', 'die Karte des Mitglieds entscheidet nur das Mitglied');
  await tap(k, PARTNER, `hitl:${both.card.token}:a`);
  const co = await cardFor(OWNER, 'Stufefreigabe');
  assert.deepEqual(co.choices, ['a', 'd']);
  assert.equal(await rows('Stufefreigabe'), 0, 'ein Ja von zweien genügt nicht');
  await tap(k, OWNER, `hitl:${co.token}:a`);
  assert.equal(await finished(both.runId), 'done');
  assert.equal(await rows('Stufefreigabe'), 1);

  const no = await parked(k, PARTNER, 'Stufeneinowner');
  await tap(k, PARTNER, `hitl:${no.card.token}:a`);
  await tap(k, OWNER, `hitl:${(await cardFor(OWNER, 'Stufeneinowner')).token}:d`);
  assert.equal(await finished(no.runId), 'done');
  assert.equal((await toolResult(no.runId)).outcome, 'owner_declined');
  assert.equal(await rows('Stufeneinowner'), 0);

  const only = await ask(k, PARTNER, say('Stufeowner'));
  assert.equal(await finished(only), 'done');
  assert.match(String((await toolResult(only)).message), /^Only the household owner may do/);
  assert.equal(sent(PARTNER, 'Titel: Stufeowner') + sent(OWNER, 'Stufeowner'), 0);
  assert.equal(await rows('Stufeowner'), 0);

  const self = await parked(k, PARTNER, 'Stufeselbst');
  await tap(k, PARTNER, `hitl:${self.card.token}:a`);
  assert.equal(await finished(self.runId), 'done');
  assert.equal(await rows('Stufeselbst'), 1);
  assert.equal(sent(OWNER, 'Stufeselbst'), 0);
}));

test('E4 Doppel-Tipp und Tipp gleichzeitig mit dem Ablauf: höchstens eine Zeile', () => withKern(async (k) => {
  const twice = await parked(k, OWNER, 'Doppeltipp');
  await Promise.all([1, 2, 3].map(() => tap(k, OWNER, `hitl:${twice.card.token}:a`)));
  assert.equal(await finished(twice.runId), 'done');
  assert.equal(await rows('Doppeltipp'), 1);
  assert.equal((await steps(twice.runId, 'write_finished')).length, 1);
  for (const i of [0, 1, 2, 3]) {
    const title = `Wettlauf${i}`;
    const race = await parked(k, OWNER, title);
    await Promise.all([tap(k, OWNER, `hitl:${race.card.token}:a`), expireCards().then(() => k.scheduler.tick())]);
    await k.scheduler.tick();
    assert.equal(await finished(race.runId), 'done');
    const saved = (await toolResult(race.runId)).outcome === undefined;
    assert.equal(await rows(title), saved ? 1 : 0, 'die Antwort ans Modell und die Datenbank sagen dasselbe');
  }
}));

test('Konto getrennt, während eine Karte offen ist: kein weiterer Modell-Aufruf, nichts an den alten Chat, der Owner erfährt es', async () => {
  for (const title of ['Kontoweg', 'Kontowegja']) await withKern(async (k) => {
    const runId = await ask(k, PARTNER, say(title), 'demo_router');
    const card = await cardFor(PARTNER, title);
    if (title === 'Kontowegja') await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${card.token}:a`, chat_id: String(PARTNER), chat_type: 'private' });
    else await expireCards();
    const before = [m.modelCalls().length, sent(PARTNER, ''), sent(OWNER, 'sender_unlinked')] as const;
    assert.equal((await admin.fn('agent.fn_unlink_member_identity', { person_id: 'kern_lena' })).ok, true);
    try {
      await k.scheduler.tick();
      assert.equal(await finished(runId), 'failed');
      assert.deepEqual(await admin.many('SELECT state, error_code FROM agent.runs WHERE run_id = $1 OR parent_run_id = $1', [runId]), [1, 2].map(() => ({ state: 'failed', error_code: 'sender_unlinked' })));
      await k.stop({ waitMs: 5_000 });
      assert.deepEqual([m.modelCalls().length, sent(PARTNER, ''), sent(OWNER, 'sender_unlinked')], [before[0], before[1], before[2] + 1]);
      assert.equal(await rows(title), 0);
      assert.equal(await pendingState(PARTNER), null);
    } finally { await household(admin); }
  });
});

test('Konto erst nach dem Speichern getrennt: die Eingabe bleibt, die Kette endet still, der Owner erfährt es genau einmal', async () => {
  try {
    await withKern(async (k) => {
      const runId = await ask(k, PARTNER, say('Kontospät'), 'demo_router');
      const card = await cardFor(PARTNER, 'Kontospät');
      const before = [m.modelCalls().length, sent(PARTNER, ''), sent(OWNER, 'sender_unlinked')] as const;
      await tap(k, PARTNER, `hitl:${card.token}:a`);
      assert.equal(await finished(runId), 'failed');
      assert.deepEqual(await admin.many('SELECT state, error_code FROM agent.runs WHERE run_id = $1 OR parent_run_id = $1', [runId]), [1, 2].map(() => ({ state: 'failed', error_code: 'sender_unlinked' })));
      await k.stop({ waitMs: 5_000 });
      assert.deepEqual([m.modelCalls().length, sent(PARTNER, ''), sent(OWNER, 'sender_unlinked')], [before[0], before[1], before[2] + 1]);
      assert.equal(await rows('Kontospät'), 1);
    }, breakWrite(db, { afterCommit: async () => { await admin.fn('agent.fn_unlink_member_identity', { person_id: 'kern_lena' }); } }));
  } finally { await household(admin); }
});

test('Fremder Tipp und Tipp nach dem Ablauf: Hinweis am Knopf, entschieden wird nichts', () => withKern(async (k) => {
  const { runId, card } = await parked(k, OWNER, 'Fremdertipp');
  const answers = () => m.tgCalls('answerCallbackQuery');
  for (const chat of [PARTNER, CHILD, STRANGER]) {
    const before = answers().length;
    assert.deepEqual(await tap(k, chat, `hitl:${card.token}:a`), { handled: true });
    assert.deepEqual([answers().length, Boolean(answers().at(-1)!.body.text)], [before + 1, true], String(chat));
  }
  await k.scheduler.tick();
  assert.equal(await state(runId), 'waiting');
  assert.equal(await rows('Fremdertipp'), 0);
  await tap(k, OWNER, `hitl:${card.token}:a`);
  assert.equal(await finished(runId), 'done');
  assert.equal(await rows('Fremdertipp'), 1);

  const late = await parked(k, OWNER, 'Zuspät');
  await expireCards();
  await tap(k, OWNER, `hitl:${late.card.token}:a`);
  assert.ok(answers().at(-1)!.body.text);
  await k.scheduler.tick();
  assert.equal(await finished(late.runId), 'done');
  assert.equal((await toolResult(late.runId)).outcome, 'expired');
  assert.equal(await rows('Zuspät'), 0);
}));

test('Schreiben scheitert nach dem Ja: nichts gespeichert, das Modell erfährt es, der Owner auch', () => withKern(async (k) => {
  const { runId, card } = await parked(k, OWNER, 'Schreibfehler');
  await tap(k, OWNER, `hitl:${card.token}:a`);
  assert.equal(await finished(runId), 'done');
  assert.deepEqual(await toolResult(runId), { ok: false, error: 'write_failed' });
  assert.equal(await rows('Schreibfehler'), 0);
  assert.deepEqual([(await steps(runId, 'write_finished')).length, (await steps(runId, 'error')).map((s) => s.code)], [0, ['write_void']]);
  await until(() => sent(OWNER, 'db_53100') === 1, 'Meldung an den Owner');
  await unlocked(OWNER);
}, breakWrite(db, { before: () => Promise.reject(new KernError('db', 'db_53100')) })));

test('E8 Karte lässt sich nicht senden: nichts gespeichert, keine offene Karte, keine Sperre', () => withKern(async (k) => {
  await m.tgSwitch('fail', { method: 'sendMessage', code: 400, markup: 1, times: 20 });
  try {
    const runId = await ask(k, OWNER, say('Sendefehler'));
    assert.equal(await finished(runId), 'done');
    const result = await toolResult(runId);
    assert.equal(result.outcome, 'card_failed', JSON.stringify(result));
    assert.equal(await rows('Sendefehler'), 0);
    assert.equal(await openCards(), 0);
    assert.equal(await pendingState(OWNER), null);
  } finally { await m.tgSwitch('fail', { method: 'sendMessage', off: 1 }); }
}));

test('E9 verlorener Weckruf: der Minuten-Lauf macht weiter', () => withKern(async (k) => {
  const { runId, card } = await parked(k, OWNER, 'Weckruf');
  const r = await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${card.token}:a`, chat_id: String(OWNER), chat_type: 'private' });
  assert.equal(r.ok, true);
  assert.equal(await state(runId), 'waiting');
  await k.scheduler.tick();
  assert.equal(await finished(runId), 'done');
  assert.equal(await rows('Weckruf'), 1);
}));

test('Weckruf an die Adresse der Karte: weckt die Kette über zwei Ebenen, ohne Minuten-Lauf', () => withKern(async (k) => {
  const runId = await ask(k, OWNER, say('Weckadresse'), 'demo_router');
  const card = await cardFor(OWNER, 'Weckadresse');
  const { resume_url: url } = (await admin.one<{ resume_url: string }>('SELECT resume_url FROM agent.hitl_cards WHERE token = $1', [card.token]))!;
  assert.ok(url.startsWith(k.url), url);
  await admin.fn('agent.fn_tap_hitl_card', { data: `hitl:${card.token}:a`, chat_id: String(OWNER), chat_type: 'private' });
  // Wie n8n: nur die Adresse, ohne Geheimnis.
  assert.equal((await fetch(url, { method: 'POST' })).status, 202);
  assert.equal(await finished(runId), 'done');
  assert.equal(await rows('Weckadresse'), 1);
  await unlocked(OWNER);
}));

test('Karte als Bild im echten Zusammenbau: der eingestellte Maler malt, Telegram bekommt ein Foto mit Knöpfen', async () => {
  const asked: JsonObject[] = [];
  const painter = createServer((req, res) => {
    let raw = '';
    req.on('data', (d) => { raw += d; });
    req.on('end', () => { asked.push({ url: req.url ?? '', ...JSON.parse(raw) as JsonObject }); res.writeHead(200, { 'content-type': 'image/png' }); res.end(Buffer.from('89504e470d0a1a0a', 'hex')); });
  });
  await new Promise<void>((r) => { painter.listen(0, '127.0.0.1', r); });
  await admin.many("UPDATE core.config SET value = 'true' WHERE category = 'cards' AND key = 'confirm_picture'");
  const k = await kern({ db, mocks: m, cardUrl: `http://127.0.0.1:${(painter.address() as AddressInfo).port}` });
  try {
    const photos = m.tgCalls('sendPhoto').length;
    const runId = await ask(k, OWNER, say('Bildkarte'));
    await until(() => m.tgCalls('sendPhoto').length > photos, 'Karte als Foto');
    assert.deepEqual(asked.map((a) => [a.url, a.template]), [['/render', 'object']]);
    assert.equal(m.tgCalls('sendPhoto').length, photos + 1);
    await tap(k, OWNER, `hitl:${lastCard(m.tgCalls(), OWNER)!.token}:d`);
    assert.equal(await finished(runId), 'done');
  } finally {
    await k.stop({ waitMs: 5_000 });
    await admin.many("UPDATE core.config SET value = 'false' WHERE category = 'cards' AND key = 'confirm_picture'");
    painter.closeAllConnections();
    painter.close();
  }
});

test('Stopp wartet auf ein begonnenes Ja; ein Tipp danach wird vermerkt, und erst der nächste Start macht weiter', async () => {
  let writing = false;
  const slow = breakWrite(db, { before: async () => { writing = true; await new Promise((r) => { setTimeout(r, 1_500); }); } });
  const k = await kern({ db: slow, mocks: m });
  const first = await parked(k, OWNER, 'Stoppkarte');
  const late = await parked(k, PARTNER, 'Stoppspät');
  await tap(k, OWNER, `hitl:${first.card.token}:a`);
  await until(() => writing, 'Schreibvorgang läuft');
  const stopped = k.stop({ waitMs: 10_000 });
  assert.deepEqual(await tap(k, PARTNER, `hitl:${late.card.token}:a`), { handled: true });
  await stopped;
  assert.deepEqual([await state(first.runId), await rows('Stoppkarte'), sent(OWNER, 'Antwort zu Stoppkarte.')], ['done', 1, 1]);
  assert.deepEqual([await state(late.runId), await rows('Stoppspät')], ['waiting', 0]);
  await withKern(async (next) => {
    await next.scheduler.tick();
    assert.equal(await finished(late.runId), 'done');
    assert.equal(await rows('Stoppspät'), 1);
  });
});

test('E10 Probelauf lehnt ab: keine Karte, der Grund geht ans Modell', () => withKern(async (k) => {
  const runId = await ask(k, OWNER, say('Probelauf'));
  assert.equal(await finished(runId), 'done');
  const result = await toolResult(runId);
  assert.deepEqual([result.ok, result.card_sent], [false, false]);
  assert.match(String(result.error), /score/);
  assert.equal(m.tgCalls().filter((c) => c.body.reply_markup && String(c.body.text ?? '').includes('Probelauf')).length, 0);
  assert.equal((await steps(runId, 'card')).length, 0);
}));

test('E12 Verbindung reißt nach dem COMMIT: eine Zeile, Erfolg gemeldet', () => withKern(async (k) => {
  const { runId, card } = await parked(k, OWNER, 'Commitriss');
  await tap(k, OWNER, `hitl:${card.token}:a`);
  assert.equal(await finished(runId), 'done');
  assert.equal(await rows('Commitriss'), 1);
  assert.equal((await toolResult(runId)).created, true);
  await until(() => sent(OWNER, 'Antwort zu Commitriss.') === 1, 'Antwort im Chat');
}, breakWrite(db, { afterCommit: () => Promise.reject(new Error('Verbindung weg')) })));

// Der Kern wartet zwischen seinen drei Versuchen 1, 5 und 15 Sekunden.
test('E12 Datenbank bleibt weg: keine Aussage ans Modell, Meldung über den Minuten-Lauf', async () => {
  let down = false;
  const broken = breakWrite(db, { afterCommit: async () => { down = true; throw new Error('Verbindung weg'); }, down: () => down });
  await withKern(async (k) => {
    const { runId, card } = await parked(k, OWNER, 'Datenbankweg');
    const asked = m.modelCalls().length;
    await tap(k, OWNER, `hitl:${card.token}:a`);
    await until(() => down, 'Datenbank fällt weg');
    await new Promise((r) => { setTimeout(r, 23_000); });
    assert.equal(m.modelCalls().length, asked, 'das Modell erfährt nichts');
    assert.equal(await state(runId), 'running');
    assert.equal(sent(OWNER, text('core.run.interrupted_saved')), 0);
    down = false;
    await until(async () => { await k.scheduler.tick(); return sent(OWNER, text('core.run.interrupted_saved')) === 1; }, 'Meldung nach der Rückkehr');
    assert.equal(await state(runId), 'failed');
    assert.equal(await rows('Datenbankweg'), 1);
    assert.equal(await pendingState(OWNER), null);
  }, broken);
});

test('E14 fremder Dienst nur für Erwachsene: läuft beim Kind nicht', () => withKern(async (k) => {
  const adult = await ask(k, OWNER, 'Schlag nach: Erle', 'demo_router');
  assert.equal((await answered(k, adult)).output, 'Antwort zum Nachschlagen.');
  assert.equal((await toolResult(adult)).entry, 'demo entry for Erle');
  const child = await ask(k, CHILD, 'Schlag nach: Erle', 'demo_router');
  assert.equal(await finished(child), 'done');
  const refused = await toolResult(child);
  assert.deepEqual([refused.error, refused.reason, refused.entry], ['not_permitted', 'adults_only', undefined]);
}));

test('E15 Kind und ein Agent für Erwachsene: direkt und über den Verteiler gesperrt, ohne Modell-Aufruf', () => withKern(async (k) => {
  const before = m.modelCalls().length;
  const direct = await ask(k, CHILD, say('Kinderweg'));
  assert.deepEqual(await answered(k, direct), { refused: 'household_only', output: text('core.dispatch.household_only') });
  assert.equal(m.modelCalls().length, before);
  const routed = await ask(k, CHILD, say('Kinderweg'), 'demo_router');
  assert.equal((await answered(k, routed)).output, 'Antwort zum Kinderweg.');
  assert.equal((await toolResult(routed)).error, 'household_only');
  const offered = m.modelCalls().slice(before).map((c) => c.offered as string[]);
  assert.ok(offered.length > 0 && offered.every((names) => names.includes('Call_agent_demo_agent') && !names.includes('tool_note_info')), JSON.stringify(offered));
  assert.equal(await rows('Kinderweg'), 0);
}));

test('E16 ohne oder mit falschem Geheimnis: 401 und kein Lauf', () => withKern(async (k) => {
  const runs = async () => (await admin.one<{ n: number }>('SELECT count(*)::int AS n FROM agent.runs'))!.n;
  const before = await runs();
  const body = { run_id: randomUUID(), agent: 'demo_agent', task: say('Bestätigt'), chat_id: String(OWNER) };
  for (const headers of [{}, { 'x-kern-secret': 'falsch' }] as Record<string, string>[]) {
    assert.deepEqual(await call(k, 'POST', '/runs', body, headers), { status: 401, body: {} });
    assert.equal((await call(k, 'GET', '/runs/00000000-0000-4000-8000-000000000000', undefined, headers)).status, 401);
    assert.equal((await call(k, 'POST', '/telegram/callback', { data: 'hitl:x:a' }, headers)).status, 401);
  }
  assert.equal(await runs(), before);
  assert.equal((await call(k, 'GET', '/health', undefined, {})).status, 200);
}));
