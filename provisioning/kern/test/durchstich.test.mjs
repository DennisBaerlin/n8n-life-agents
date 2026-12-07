// durchstich.test.mjs: der Pfad Telegram-Nachricht -> Router -> Spezialist -> Werkzeug -> Karte -> fn_* -> Antwort, ohne n8n.
// Gegenspieler sind die unveränderten Attrappen des Repos (tests/mock_llm, tests/mock_telegram) und die Test-Datenbank
// aus scripts/bootstrap_test_db.ps1. Aufruf: provisioning/kern/test.ps1. Alle Werte sind erfunden.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { makeDb } from '../src/db.mjs';
import { makeLlm } from '../src/llm.mjs';
import { makeTelegram } from '../src/telegram.mjs';
import { makeKern } from '../src/kern.mjs';

const REPO = process.env.KERN_REPO || '/repo';
const LLM_PORT = 8088; const TG_PORT = 8089;
const LLM_LOG = '/tmp/kern_mock_llm.jsonl'; const TG_LOG = '/tmp/kern_mock_tg.jsonl';
const OWNER = 900501; const PARTNER = 900502; const STRANGER = 900599;
const TITLE = 'Durchstich Data Analyst';

const SCENARIOS = ['A', 'B', 'C'].map((x) => ({
  match: `Durchstich ${x}: merk dir diese Stelle vor`, per_run: true,
  calls: [
    { tool: 'Call_agent_career_advisor_', args: { task: 'weiter' } },
    { tool: 'tool_record_job_match', args: { title: `${TITLE} ${x}`, employer: 'Beispiel GmbH', location: 'Leipzig' } },
  ],
  final: `Antwort ${x} des Spezialisten.`,
})).concat([{
  match: 'Durchstich E: Stelle ohne Titel', per_run: true,
  calls: [{ tool: 'Call_agent_career_advisor_', args: { task: 'weiter' } }, { tool: 'tool_record_job_match', args: { employer: 'Beispiel GmbH' } }],
  final: 'Antwort E des Spezialisten.',
}]);

let db; let kern; let llm; let tg; const children = []; let familyBefore;

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const lines = (file) => readFileSync(file, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l));
const tgCalls = (method) => lines(TG_LOG).filter((l) => l.method === method);
const llmCalls = () => lines(LLM_LOG).filter((l) => l.dialect === 'anthropic').length;
async function until(fn, what, ms = 5000) {
  const end = Date.now() + ms;
  for (;;) { const v = fn(); if (v) return v; if (Date.now() > end) throw new Error('Zeitgrenze: ' + what); await sleep(20); }
}
async function health(port) {
  await until(() => true, 'start');
  for (let i = 0; i < 100; i++) { try { if ((await fetch(`http://127.0.0.1:${port}/__health`)).ok) return; } catch { /* noch nicht da */ } await sleep(50); }
  throw new Error('Attrappe auf Port ' + port + ' antwortet nicht');
}
const message = (from, text) => ({ message: { message_id: 1, from: { id: from }, chat: { id: from, type: 'private' }, text } });
const tap = (from, data, messageId) => ({ callback_query: { id: 'cb' + Math.random(), from: { id: from }, data, message: { message_id: messageId, chat: { id: from, type: 'private' } } } });
// Die zuletzt gesendete Karte: Nachricht mit Knöpfen hitl:<token>:<wahl>.
function lastCard(after) {
  const cards = tgCalls('sendMessage').slice(after).filter((l) => l.body && l.body.reply_markup);
  const c = cards[cards.length - 1];
  if (!c) return null;
  const markup = typeof c.body.reply_markup === 'string' ? JSON.parse(c.body.reply_markup) : c.body.reply_markup;
  return { token: markup.inline_keyboard[0][0].callback_data.split(':')[1], messageId: c.result_message_id };
}
const matches = async (x) => Number((await db.one('SELECT count(*)::int AS n FROM career.job_matches WHERE title = $1', [`${TITLE} ${x}`])).n);

before(async () => {
  writeFileSync(LLM_LOG, ''); writeFileSync(TG_LOG, '');
  children.push(spawn('node', [`${REPO}/tests/mock_llm/server.js`], { stdio: 'ignore', env: { ...process.env,
    MOCK_LLM_PORT: String(LLM_PORT), MOCK_LLM_LOG: LLM_LOG, MOCK_LLM_SCENARIOS: `${REPO}/tests/mock_llm/scenarios.json` } }));
  children.push(spawn('node', [`${REPO}/tests/mock_telegram/server.js`], { stdio: 'ignore', env: { ...process.env,
    N8NTEST_MOCK_TG_PORT: String(TG_PORT), N8NTEST_MOCK_TG_LOG: TG_LOG } }));
  await health(LLM_PORT); await health(TG_PORT);
  const posted = await fetch(`http://127.0.0.1:${LLM_PORT}/__scenarios`, { method: 'POST', body: JSON.stringify(SCENARIOS) });
  assert.equal(posted.status, 200);

  db = makeDb({ host: process.env.KERN_PG_HOST || '127.0.0.1', port: Number(process.env.KERN_PG_PORT || 5432),
    user: 'postgres', database: process.env.KERN_PG_DATABASE || 'lifeagents_dbtest' });
  // Haushalt: Owner und Partnerin (erfunden), wie in tests/db/career/test_fn_record_job_match.sql.
  familyBefore = await db.one("SELECT metadata FROM agent.core_contexts WHERE name = 'family'");
  await db.one(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
    VALUES ('family', 't', NULL, 'lazy', 'f', $1::jsonb) ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata`,
  [{ managed_by: 'agent', protected: true, facts: { persons: [
    { person_id: 'kern_erika', first_name: 'Erika', last_name: 'M', role: 'owner', birth_date: '1980-05-20', language: 'de', telegram_user_id: OWNER, as_of: '2026-06-11' },
    { person_id: 'kern_lena', first_name: 'Lena', last_name: 'B', role: 'partner', birth_date: '1985-06-21', language: 'de', telegram_user_id: PARTNER, as_of: '2026-06-11' },
  ] } }]);
  llm = makeLlm({ baseUrl: `http://127.0.0.1:${LLM_PORT}`, apiKey: 'test' });
  tg = makeTelegram({ baseUrl: `http://127.0.0.1:${TG_PORT}`, token: 'test' });
  kern = makeKern({ db, llm, tg, repoRoot: REPO });
});

after(async () => {
  if (db) {
    await db.one('DELETE FROM career.job_matches WHERE title LIKE $1', [`${TITLE}%`]);
    await db.one("DELETE FROM agent.hitl_cards WHERE execution_id LIKE 'kern-%'");
    if (familyBefore) await db.one("UPDATE agent.core_contexts SET metadata = $1::jsonb WHERE name = 'family'", [familyBefore.metadata]);
    else await db.one("DELETE FROM agent.core_contexts WHERE name = 'family'");
    await db.end();
  }
  for (const c of children) c.kill();
});

test('A: bestätigt -> genau eine Zeile, Antwort des Spezialisten wörtlich; Fremd-Tipp und Doppel-Tipp ohne Wirkung', async () => {
  const sentBefore = tgCalls('sendMessage').length;
  const run = kern.handleUpdate(message(OWNER, 'Durchstich A: merk dir diese Stelle vor, bitte.'));
  const card = await until(() => lastCard(sentBefore), 'Karte A');
  assert.equal(await matches('A'), 0, 'vor dem Tipp darf nichts gespeichert sein');

  const foreign = await kern.handleUpdate(tap(PARTNER, `hitl:${card.token}:a`, card.messageId));
  assert.equal(foreign.tap.ok, false); assert.equal(foreign.tap.reason, 'not_yours');
  assert.equal(await matches('A'), 0, 'Tipp einer anderen Person bucht nicht');

  const ok = await kern.handleUpdate(tap(OWNER, `hitl:${card.token}:a`, card.messageId));
  assert.equal(ok.tap.ok, true);
  const second = await kern.handleUpdate(tap(OWNER, `hitl:${card.token}:d`, card.messageId));
  assert.equal(second.tap.ok, false, 'zweiter Tipp wird abgewiesen');

  const result = await run;
  assert.equal(result.answer, 'Antwort A des Spezialisten.');
  assert.equal(await matches('A'), 1);
  const row = await db.one('SELECT source, employer, location, person_id FROM career.job_matches WHERE title = $1', [`${TITLE} A`]);
  assert.deepEqual(row, { source: 'forwarded', employer: 'Beispiel GmbH', location: 'Leipzig', person_id: 'kern_erika' });
  const texts = tgCalls('sendMessage').slice(sentBefore).map((l) => l.body.text);
  assert.equal(texts[texts.length - 1], 'Antwort A des Spezialisten.');
  const state = await db.one('SELECT status, choice FROM agent.hitl_cards WHERE token = $1', [card.token]);
  assert.deepEqual(state, { status: 'closed', choice: 'a' });
  assert.equal(kern.openCards(), 0);
});

test('B: abgebrochen -> nichts gespeichert, das Modell bekommt den Abbruch, der Nutzer eine Antwort', async () => {
  const sentBefore = tgCalls('sendMessage').length;
  const run = kern.handleUpdate(message(OWNER, 'Durchstich B: merk dir diese Stelle vor, bitte.'));
  const card = await until(() => lastCard(sentBefore), 'Karte B');
  await kern.handleUpdate(tap(OWNER, `hitl:${card.token}:d`, card.messageId));
  const result = await run;
  assert.equal(await matches('B'), 0);
  const step = result.steps.find((s) => s.tool === 'tool_record_job_match');
  assert.equal(step.result.cancelled, true); assert.equal(step.result.outcome, 'declined');
  assert.equal(result.answer, 'Antwort B des Spezialisten.');
});

test('C: niemand tippt -> Karte läuft ab, nichts gespeichert, ein später Tipp bewirkt nichts', async () => {
  const quick = makeKern({ db, llm, tg, repoRoot: REPO, hitlWaitMs: 200 });
  const sentBefore = tgCalls('sendMessage').length;
  const result = await quick.handleUpdate(message(OWNER, 'Durchstich C: merk dir diese Stelle vor, bitte.'));
  const card = lastCard(sentBefore);
  assert.equal(result.steps.find((s) => s.tool === 'tool_record_job_match').result.outcome, 'expired');
  const late = await quick.handleUpdate(tap(OWNER, `hitl:${card.token}:a`, card.messageId));
  assert.equal(late.tap.ok, false);
  assert.equal(await matches('C'), 0);
});

test('D: unbekannter Absender -> kein Modell-Aufruf, keine Nachricht', async () => {
  const llmBefore = llmCalls(); const sentBefore = tgCalls('sendMessage').length;
  const result = await kern.handleUpdate(message(STRANGER, 'Durchstich A: merk dir diese Stelle vor, bitte.'));
  assert.equal(result.ignored, 'unknown_sender');
  assert.equal(llmCalls(), llmBefore); assert.equal(tgCalls('sendMessage').length, sentBefore);
});

test('E: Werkzeug-Eingabe ohne Pflichtfeld -> Fehler ans Modell, keine Karte, nichts gespeichert', async () => {
  const sentBefore = tgCalls('sendMessage').length;
  const result = await kern.handleUpdate(message(OWNER, 'Durchstich E: Stelle ohne Titel'));
  const step = result.steps.find((s) => s.tool === 'tool_record_job_match');
  assert.equal(step.result.ok, false); assert.match(step.result.reason, /missing required field title/);
  assert.equal(lastCard(sentBefore), null);
  assert.equal(result.answer, 'Antwort E des Spezialisten.');
});
