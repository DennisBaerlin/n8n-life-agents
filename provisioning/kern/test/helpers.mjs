// helpers.mjs: gemeinsamer Aufbau der Kern-Tests. Gegenspieler sind die unveränderten Attrappen des Repos (tests/mock_llm,
// tests/mock_telegram) und die Test-Datenbank aus scripts/bootstrap_test_db.ps1. Aufruf: provisioning/kern/test.ps1.
// Alle Werte sind erfunden.
import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { readFileSync, writeFileSync } from 'node:fs';
import { makeDb } from '../src/db.mjs';
import { makeLlm } from '../src/llm.mjs';
import { makeTelegram } from '../src/telegram.mjs';

export const REPO = process.env.KERN_REPO || '/repo';
export const OWNER = 900501; export const PARTNER = 900502; export const STRANGER = 900599;
let LLM_LOG = '/tmp/kern_mock_llm.jsonl'; let TG_LOG = '/tmp/kern_mock_tg.jsonl';

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const lines = (file) => readFileSync(file, 'utf8').split('\n').filter(Boolean).map((l) => JSON.parse(l));
export const tgCalls = (method) => lines(TG_LOG).filter((l) => l.method === method);
export const llmRequests = () => lines(LLM_LOG).filter((l) => l.dialect === 'anthropic');
export async function until(fn, what, ms = 5000) {
  const end = Date.now() + ms;
  for (;;) { const v = await fn(); if (v) return v; if (Date.now() > end) throw new Error('Zeitgrenze: ' + what); await sleep(20); }
}
async function health(port) {
  for (let i = 0; i < 100; i++) { try { if ((await fetch(`http://127.0.0.1:${port}/__health`)).ok) return; } catch { /* noch nicht da */ } await sleep(50); }
  throw new Error('Attrappe auf Port ' + port + ' antwortet nicht');
}
// Die zuletzt an chatId gesendete Karte: Nachricht mit Knöpfen hitl:<token>:<wahl>.
export function lastCard(after, chatId) {
  const cards = tgCalls('sendMessage').slice(after).filter((l) => l.body && l.body.reply_markup && String(l.body.chat_id) === String(chatId));
  const c = cards[cards.length - 1];
  if (!c) return null;
  const markup = typeof c.body.reply_markup === 'string' ? JSON.parse(c.body.reply_markup) : c.body.reply_markup;
  const data = markup.inline_keyboard[0].map((b) => b.callback_data);
  if (!data[0].startsWith('hitl:')) return null;
  return { token: data[0].split(':')[1], choices: data.map((d) => d.split(':')[2]), text: c.body.text, messageId: c.result_message_id };
}

// Startet die Attrappen, legt den erfundenen Haushalt an (Owner und Partnerin) und schließt das Haushalts-Onboarding ab.
// scenarios = Antworten der KI-Attrappe für diese Datei; null = die Szenarien des Repos (tests/mock_llm/scenarios*.json).
// Jede Test-Datei nimmt eigene Ports: die Dateien laufen nacheinander im selben Netz, eine sterbende Attrappe der Vorgängerin
// darf die Bereitschafts-Prüfung nicht beantworten.
// Rückgabe {db, llm, tg, stop}; stop stellt den Stand der Datenbank wieder her.
export async function setup(scenarios, { llmPort: LLM_PORT = 8088, tgPort: TG_PORT = 8089 } = {}) {
  LLM_LOG = `/tmp/kern_mock_llm_${LLM_PORT}.jsonl`; TG_LOG = `/tmp/kern_mock_tg_${TG_PORT}.jsonl`;
  writeFileSync(LLM_LOG, ''); writeFileSync(TG_LOG, '');
  const children = [
    spawn('node', [`${REPO}/tests/mock_llm/server.js`], { stdio: 'ignore', env: { ...process.env,
      MOCK_LLM_PORT: String(LLM_PORT), MOCK_LLM_LOG: LLM_LOG, MOCK_LLM_SCENARIOS: `${REPO}/tests/mock_llm/scenarios.json` } }),
    spawn('node', [`${REPO}/tests/mock_telegram/server.js`], { stdio: 'ignore', env: { ...process.env,
      N8NTEST_MOCK_TG_PORT: String(TG_PORT), N8NTEST_MOCK_TG_LOG: TG_LOG } }),
  ];
  await health(LLM_PORT); await health(TG_PORT);
  if (scenarios) {
    const posted = await fetch(`http://127.0.0.1:${LLM_PORT}/__scenarios`, { method: 'POST', body: JSON.stringify(scenarios) });
    assert.equal(posted.status, 200);
  }

  const db = makeDb({ host: process.env.KERN_PG_HOST || '127.0.0.1', port: Number(process.env.KERN_PG_PORT || 5432),
    user: 'postgres', database: process.env.KERN_PG_DATABASE || 'lifeagents_dbtest' });
  const familyBefore = await db.one("SELECT metadata FROM agent.core_contexts WHERE name = 'family'");
  await db.one(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
    VALUES ('family', 't', NULL, 'lazy', 'f', $1::jsonb) ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata`,
  [{ managed_by: 'agent', protected: true, facts: { persons: [
    { person_id: 'kern_erika', first_name: 'Erika', last_name: 'M', role: 'owner', birth_date: '1980-05-20', language: 'de', telegram_user_id: OWNER, as_of: '2026-06-11' },
    { person_id: 'kern_lena', first_name: 'Lena', last_name: 'B', role: 'partner', birth_date: '1985-06-21', language: 'de', telegram_user_id: PARTNER, as_of: '2026-06-11' },
  ] } }]);
  const registered = await db.many("INSERT INTO core.package_registry (package, version, status) VALUES ('career', '0.1.0', 'active') ON CONFLICT DO NOTHING RETURNING package");
  const opened = await db.many("UPDATE agent.guide_onboarding_state SET status = 'completed' WHERE status = 'unknown' RETURNING section_key");

  return {
    db,
    llm: makeLlm({ baseUrl: `http://127.0.0.1:${LLM_PORT}`, apiKey: 'test' }),
    tg: makeTelegram({ baseUrl: `http://127.0.0.1:${TG_PORT}`, token: 'test' }),
    async stop() {
      await db.one("DELETE FROM career.job_matches WHERE title LIKE 'Kern-Test %'");
      await db.one("DELETE FROM agent.hitl_cards WHERE execution_id LIKE 'kern-%'");
      await db.one("DELETE FROM agent.hitl_pending WHERE execution_id LIKE 'kern-%'");
      await db.one("DELETE FROM agent.career_advisor_chat_memory WHERE session_id = ANY($1) OR session_id LIKE 'test_cc%'", [[String(OWNER), String(PARTNER)]]).catch(() => null);
      await db.one("UPDATE agent.guide_onboarding_state SET status = 'unknown' WHERE section_key = ANY($1)", [opened.map((o) => o.section_key)]);
      if (registered.length) await db.one("DELETE FROM core.package_registry WHERE package = 'career'");
      if (familyBefore) await db.one("UPDATE agent.core_contexts SET metadata = $1::jsonb WHERE name = 'family'", [familyBefore.metadata]);
      else await db.one("DELETE FROM agent.core_contexts WHERE name = 'family'");
      await db.end();
      for (const c of children) c.kill();
    },
  };
}
