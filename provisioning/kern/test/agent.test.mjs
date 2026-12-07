// agent.test.mjs: ein Lauf des Karriere-Beraters im Kern, vom Eingang (wie agent.sub_dispatch_agent ihn ruft) bis zur Antwort:
// Gate-Kette, Werkzeug mit Karte je Stufe, atomarer Write, Gedächtnis, HTTP-Eingang und Wecken der Karte.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { makeAgentRunner, missingParts, rolesOf } from '../src/agent.mjs';
import { makeHitl } from '../src/hitl.mjs';
import { makeServer } from '../src/server.mjs';
import { custom } from '../src/tools/index.mjs';
import careerAdvisor from '../src/gen/agents/career_advisor.gen.mjs';
import { OWNER, PARTNER, lastCard, llmRequests, setup, tgCalls, until } from './helpers.mjs';

const TITLE = 'Kern-Test Data Analyst';
const job = (x, args = {}) => ({
  match: `Kern-Test ${x}: merk dir diese Stelle vor`, per_run: true,
  calls: [{ tool: 'tool_record_job_match', args: { title: `${TITLE} ${x}`, employer: 'Beispiel GmbH', location: 'Leipzig', ...args } }],
  final: `Antwort ${x} des Beraters.`,
});
const SCENARIOS = ['A', 'B', 'C', 'F', 'G'].map((x) => job(x)).concat([
  { match: 'Kern-Test Z: merk dir zwei Stellen vor', per_run: true, calls: [
    { tool: 'tool_record_job_match', args: { title: `${TITLE} Z1`, employer: 'Beispiel GmbH', location: 'Leipzig' } },
    { tool: 'tool_record_job_match', args: { title: `${TITLE} Z2`, employer: 'Beispiel GmbH', location: 'Leipzig' } }], final: 'Antwort Z des Beraters.' },
  { match: 'Kern-Test E: Stelle ohne Titel', per_run: true, calls: [{ tool: 'tool_record_job_match', args: { employer: 'Beispiel GmbH' } }], final: 'Antwort E des Beraters.' },
  { match: 'Kern-Test R: lies meine Treffer', per_run: true, calls: [{ tool: 'read_job_matches', args: {} },
    { tool: 'postgres_select', args: { query: 'SELECT core.fn_is_free_sql_session() AS free, (SELECT count(*) FROM core.fn_advisor_read_plan(\'career\', \'900501\')) AS plans' } }], final: 'Antwort R des Beraters.' },
  { match: 'Kern-Test T: nur reden', per_run: true, final: 'Antwort T des Beraters.' },
]);

let env; let hitl; let runner; let server; let base;
const matches = async (x) => Number((await env.db.one('SELECT count(*)::int AS n FROM career.job_matches WHERE title = $1', [`${TITLE} ${x}`])).n);
const ask = (x, chatId = OWNER, r = runner) => r.run(careerAdvisor, { task: `Kern-Test ${x}: merk dir diese Stelle vor, bitte.`, chat_id: String(chatId), call_depth: '1' });
const tap = (chatId, card, choice) => hitl.onTap({ data: `hitl:${card.token}:${choice}`, chatId, chatType: 'private' });
const step = (result, tool) => result.steps.find((s) => s.tool === tool);

before(async () => {
  env = await setup(SCENARIOS);
  hitl = makeHitl({ db: env.db, tg: env.tg, ownerChatId: OWNER });
  runner = makeAgentRunner({ db: env.db, llm: env.llm, tg: env.tg, hitl, custom });
  server = makeServer({ runner, hitl, agents: new Map([[careerAdvisor.name, careerAdvisor], [careerAdvisor.id, careerAdvisor]]) });
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  base = `http://127.0.0.1:${server.address().port}`;
});
after(async () => { if (server) server.close(); if (env) await env.stop(); });

test('A: Owner bestätigt -> genau eine Zeile, Antwort wörtlich, Karte markiert und geschlossen, Gedächtnis geschrieben', async () => {
  const sent = tgCalls('sendMessage').length;
  const run = ask('A');
  const card = await until(() => lastCard(sent, OWNER), 'Karte A');
  assert.deepEqual(card.choices, ['a', 'e', 'd'], 'Text-Fassung: Bestätigen, Anpassen, Abbrechen in einer Zeile');
  assert.match(card.text, /Kern-Test Data Analyst A/); assert.match(card.text, /Beispiel GmbH/);
  assert.equal(await matches('A'), 0, 'vor dem Tipp ist nichts gespeichert');

  const foreign = await tap(PARTNER, card, 'a');
  assert.equal(foreign.ok, false); assert.equal(foreign.reason, 'not_yours');
  assert.equal((await tap(OWNER, card, 'a')).ok, true);
  assert.equal((await tap(OWNER, card, 'd')).ok, false, 'zweiter Tipp wird abgewiesen');

  const result = await run;
  assert.equal(result.output, 'Antwort A des Beraters.');
  const row = await env.db.one('SELECT source, employer, location, person_id FROM career.job_matches WHERE title = $1', [`${TITLE} A`]);
  assert.deepEqual(row, { source: 'forwarded', employer: 'Beispiel GmbH', location: 'Leipzig', person_id: 'kern_erika' });
  const written = step(result, 'tool_record_job_match').result;
  assert.equal(written.ok, true); assert.equal(written.created, true); assert.equal(typeof written.job_match_id, 'number');
  assert.deepEqual(await env.db.one('SELECT status, choice FROM agent.hitl_cards WHERE token = $1', [card.token]), { status: 'closed', choice: 'a' });
  const edits = tgCalls('editMessageText').filter((l) => l.body.message_id === card.messageId);
  assert.equal(edits.length, 1, 'die Karte bekommt nach dem Tipp ihre Ausgangs-Zeile');
  assert.ok(edits[0].body.text.startsWith(card.text) && edits[0].body.text.length > card.text.length);
  const memory = await env.db.many("SELECT message->>'type' AS type, message->>'content' AS content FROM agent.career_advisor_chat_memory WHERE session_id = $1 ORDER BY id", [String(OWNER)]);
  assert.deepEqual(memory.map((m) => m.type), ['human', 'ai']);
  assert.equal(memory[1].content, 'Antwort A des Beraters.');
  assert.equal(hitl.openCount(), 0);
});

test('T: zweite Runde im selben Chat trägt die erste als Gedächtnis mit', async () => {
  const before = llmRequests().length;
  const result = await runner.run(careerAdvisor, { task: 'Kern-Test T: nur reden', chat_id: String(OWNER), call_depth: '1' });
  assert.equal(result.output, 'Antwort T des Beraters.');
  assert.equal(llmRequests().length, before + 1);
  const memory = await env.db.one('SELECT count(*)::int AS n FROM agent.career_advisor_chat_memory WHERE session_id = $1', [String(OWNER)]);
  assert.equal(memory.n, 4);
});

test('B: Owner bricht ab -> nichts gespeichert, das Modell bekommt die Abbruch-Meldung des n8n-Werkzeugs', async () => {
  const sent = tgCalls('sendMessage').length;
  const run = ask('B');
  const card = await until(() => lastCard(sent, OWNER), 'Karte B');
  await tap(OWNER, card, 'd');
  const result = await run;
  assert.equal(await matches('B'), 0);
  const r = step(result, 'tool_record_job_match').result;
  assert.equal(r.ok, false); assert.equal(r.cancelled, true);
  assert.match(r.message, /tapped the cancel button on the confirmation card for the record_job_match action/);
  assert.equal(result.output, 'Antwort B des Beraters.');
});

test('C: niemand tippt -> Karte läuft ab, nichts gespeichert, ein später Tipp bewirkt nichts', async () => {
  const quickHitl = makeHitl({ db: env.db, tg: env.tg, ownerChatId: OWNER, waitMs: 200 });
  const quick = makeAgentRunner({ db: env.db, llm: env.llm, tg: env.tg, hitl: quickHitl, custom });
  const sent = tgCalls('sendMessage').length;
  const result = await ask('C', OWNER, quick);
  const card = lastCard(sent, OWNER);
  assert.match(step(result, 'tool_record_job_match').result.message, /expired/);
  assert.equal((await quickHitl.onTap({ data: `hitl:${card.token}:a`, chatId: OWNER, chatType: 'private' })).ok, false);
  assert.equal(await matches('C'), 0);
});

test('E: Werkzeug-Eingabe ohne Pflichtfeld -> Fehler ans Modell, keine Karte, nichts gespeichert', async () => {
  const sent = tgCalls('sendMessage').length;
  const result = await runner.run(careerAdvisor, { task: 'Kern-Test E: Stelle ohne Titel', chat_id: String(OWNER), call_depth: '1' });
  const r = step(result, 'tool_record_job_match').result;
  assert.equal(r.ok, false); assert.match(r.reason, /missing required field title/);
  assert.equal(lastCard(sent, OWNER), null);
  assert.equal(result.output, 'Antwort E des Beraters.');
});

test('F: Mitglied (Stufe owner_info) bestätigt selbst -> Zeile gehört dem Mitglied, der Owner bekommt eine Info ohne Knöpfe', async () => {
  const sent = tgCalls('sendMessage').length;
  const run = ask('F', PARTNER);
  const card = await until(() => lastCard(sent, PARTNER), 'Karte F beim Mitglied');
  assert.equal(lastCard(sent, OWNER), null, 'der Owner bekommt keine Karte zum Tippen');
  assert.equal((await tap(OWNER, card, 'a')).reason, 'not_yours');
  assert.equal(await matches('F'), 0);
  await tap(PARTNER, card, 'a');
  const result = await run;
  assert.equal(result.output, 'Antwort F des Beraters.');
  assert.equal((await env.db.one('SELECT person_id FROM career.job_matches WHERE title = $1', [`${TITLE} F`])).person_id, 'kern_lena');
  const info = tgCalls('sendMessage').slice(sent).filter((l) => String(l.body.chat_id) === String(OWNER));
  assert.equal(info.length, 1); assert.equal(info[0].body.reply_markup, undefined);
  assert.match(info[0].body.text, /Kern-Test Data Analyst F/);
  const stages = await env.db.many("SELECT stage FROM agent.hitl_cards WHERE token = $1 OR (stage = 'info' AND card_chat_id::text = $2) ORDER BY stage", [card.token, String(OWNER)]);
  assert.ok(stages.some((s) => s.stage === 'member_info'));
});

test('G: über HTTP wie aus n8n -> Lauf startet, der Tipp kommt über die Datenbank, die Weck-Adresse der Karte beendet das Warten', async () => {
  const sent = tgCalls('sendMessage').length;
  const run = fetch(`${base}/agent/run`, { method: 'POST', body: JSON.stringify({ workflow_id: 'PlIL7Ut6tQDSBzyw', task: 'Kern-Test G: merk dir diese Stelle vor, bitte.', chat_id: String(OWNER), call_depth: '1' }) });
  const card = await until(() => lastCard(sent, OWNER), 'Karte G');
  // Der Weg im Betrieb: n8n-Route hitl -> agent.fn_tap_hitl_card -> core.sub_hitl_tap ruft die resume_url der Karte per POST.
  const tapped = (await env.db.one('SELECT agent.fn_tap_hitl_card($1::jsonb) AS r', [{ data: `hitl:${card.token}:a`, chat_id: String(OWNER), chat_type: 'private' }])).r;
  assert.equal(tapped.action, 'decide');
  assert.match(tapped.resume_url, /\/hitl\/wake\?run=kern-[0-9a-f-]+&stage=owner$/);
  const woke = await (await fetch(base + new URL(tapped.resume_url.replace(/^[a-z]+:\/\/[^/]*/, 'http://x')).pathname + new URL(tapped.resume_url.replace(/^[a-z]+:\/\/[^/]*/, 'http://x')).search, { method: 'POST' })).json();
  assert.deepEqual(woke, { ok: true, woken: true });
  const res = await run; const body = await res.json();
  assert.equal(res.status, 200);
  assert.deepEqual(body, { output: 'Antwort G des Beraters.' }, 'die Antwort trägt nur output, kein Lauf-Protokoll');
  assert.equal(await matches('G'), 1);
  const again = await (await fetch(`${base}/hitl/wake?run=kern-none&stage=owner`, { method: 'POST' })).json();
  assert.deepEqual(again, { ok: true, woken: false }, 'Wecken ohne wartende Karte ist harmlos');
});

test('Gates: Aufruf-Tiefe, unbekannter Agent, offenes Haushalts-Onboarding antworten ohne Modell-Aufruf', async () => {
  const before = llmRequests().length;
  assert.deepEqual(await runner.run(careerAdvisor, { task: 'x', chat_id: String(OWNER), call_depth: '2' }), { ok: false, error: 'max_call_depth' });
  assert.equal((await fetch(`${base}/agent/run`, { method: 'POST', body: JSON.stringify({ agent: 'nobody', task: 'x' }) })).status, 404);
  const open = await env.db.many("UPDATE agent.guide_onboarding_state SET status = 'unknown' WHERE section_key = 'household' RETURNING section_key");
  try {
    const owner = await runner.run(careerAdvisor, { task: 'x', chat_id: String(OWNER), call_depth: '1' });
    assert.equal(owner.ok, false); assert.ok(owner.output, 'der Hinweis-Text kommt aus dem Textkatalog');
    const member = await runner.run(careerAdvisor, { task: 'x', chat_id: String(PARTNER), call_depth: '1' });
    assert.equal(member.ok, false); assert.notEqual(member.output, owner.output);
  } finally {
    if (open.length) await env.db.one("UPDATE agent.guide_onboarding_state SET status = 'completed' WHERE section_key = 'household'");
  }
  assert.equal(llmRequests().length, before);
});

test('R: Lese-Werkzeuge laufen unter ihrer Rolle; Frei-SQL erkennt die Datenbank als solche und gibt keinen Plan heraus', async () => {
  const result = await runner.run(careerAdvisor, { task: 'Kern-Test R: lies meine Treffer', chat_id: String(OWNER), call_depth: '1' });
  const own = step(result, 'read_job_matches').result;
  assert.ok(Array.isArray(own) && own.some((m) => m.title === `${TITLE} A`), 'eigene Treffer sind lesbar');
  assert.deepEqual(step(result, 'postgres_select').result, [{ free: true, plans: '0' }]);
});

test('Karte ohne Wartenden (Kern neu gestartet): der Tipp wird vermerkt, aber niemand schreibt', async () => {
  const opened = (await env.db.one('SELECT agent.fn_open_hitl_card($1::jsonb) AS r', [{ execution_id: 'kern-lost', stage: 'owner', approver_uid: String(OWNER),
    card_chat_id: String(OWNER), origin_chat_id: String(OWNER), ttl_minutes: 10, resume_url: 'kern://in-process/hitl/wake?run=kern-lost&stage=owner',
    choices: ['a', 'd'], buttons: [[{ choice: 'a', text: 'Ja' }]], card_parts: ['x'], caption: 'x', lang: 'de' }])).r;
  const r = await hitl.onTap({ data: `hitl:${opened.token}:a`, chatId: OWNER, chatType: 'private' });
  assert.equal(r.ok, true);
  assert.equal(hitl.wake('kern-lost', 'owner'), false);
});

test('Z: zwei Karten in einem Lauf -> jede Karte hat ihre eigene Kennung, beide Zeilen werden geschrieben', async () => {
  const sent = tgCalls('sendMessage').length;
  const run = runner.run(careerAdvisor, { task: 'Kern-Test Z: merk dir zwei Stellen vor, bitte.', chat_id: String(OWNER), call_depth: '1' });
  const first = await until(() => lastCard(sent, OWNER), 'Karte Z1');
  assert.equal((await tap(OWNER, first, 'a')).ok, true);
  const second = await until(() => { const c = lastCard(sent, OWNER); return c && c.token !== first.token ? c : null; }, 'Karte Z2');
  assert.equal((await tap(OWNER, second, 'a')).ok, true);
  const result = await run;
  assert.equal(result.output, 'Antwort Z des Beraters.');
  assert.equal(await matches('Z1'), 1); assert.equal(await matches('Z2'), 1);
});

test('Zeitgrenze: nach Ablauf der Laufzeit startet kein Werkzeug mehr, also auch keine Karte', async () => {
  const sent = tgCalls('sendMessage').length;
  const late = makeAgentRunner({ db: env.db, llm: env.llm, tg: env.tg, hitl, custom, runMs: -1 });
  const result = await ask('C', OWNER, late);
  assert.equal(step(result, 'tool_record_job_match').result.error, 'time_over');
  assert.equal(lastCard(sent, OWNER), null);
});

test('Rollen: der Berater nennt jede enge Rolle, unter der er liest', () => {
  const roles = rolesOf(careerAdvisor);
  for (const r of ['career_ro', 'context_ro']) assert.ok(roles.includes(r), r);
  assert.ok(roles.every((r) => /^[a-z][a-z0-9_]*$/.test(r)));
});

test('Vollständigkeit: dem Kern fehlt für den Berater kein Baustein', () => {
  assert.deepEqual(missingParts(careerAdvisor, { custom }), []);
});
