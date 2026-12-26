import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { after, before, test } from 'node:test';
import { openRun, senderLeft, startRun } from '../src/runlog.ts';
import type { JsonObject } from '../src/types.ts';
import { emptyUsage } from '../src/usage.ts';
import { CHILD, freshDb, household, OWNER, PARTNER, STRANGER, writeFamily } from './helpers.ts';

let t: Awaited<ReturnType<typeof freshDb>>;
before(async () => { t = await freshDb(); await household(t.admin); });
after(() => t.drop());

test('Lauf anlegen, Schritte, Ende', async () => {
  const s = await startRun(t.db, { kind: 'agent', name: 'demo_agent', chat_id: String(OWNER), task: 'Frage', deliver: 'telegram' });
  assert.ok('log' in s);
  assert.equal(s.depth, 0);
  assert.deepEqual([s.sender?.chat_id, s.sender?.role, s.sender?.is_owner, s.sender?.lang], [String(OWNER), 'owner', true, 'de']);
  const usage = { ...emptyUsage(), input_tokens: 5, cache_creation_input_tokens: 100, ephemeral_1h_input_tokens: 80, cache_read_input_tokens: 50, output_tokens: 7 };
  assert.equal(await s.log.step({ kind: 'model', name: 'claude-test', ok: true, ms: 12, usage }), 1);
  assert.equal(await openRun(t.db, s.log.runId).step({ kind: 'tool', name: 'tool_x', ref: 'toolu_1', ok: false, code: 'tool_failed', content: { input: {}, result: { ok: false } } }), 2);
  const steps = await t.admin.many<JsonObject>('SELECT kind, input_tokens, cache_write_tokens, cache_read_tokens, output_tokens, code, content FROM agent.run_steps WHERE run_id = $1 ORDER BY seq', [s.log.runId]);
  assert.deepEqual(steps, [
    { kind: 'model', input_tokens: 5, cache_write_tokens: 100, cache_read_tokens: 50, output_tokens: 7, code: null, content: null },
    { kind: 'tool', input_tokens: null, cache_write_tokens: null, cache_read_tokens: null, output_tokens: null, code: 'tool_failed', content: { input: {}, result: { ok: false } } }]);
  await s.log.finish('done', { output: 'Antwort' });
  await s.log.finish('failed', { code: 'interrupted' });
  assert.deepEqual(await t.admin.one('SELECT state, output, error_code, deliver, task FROM agent.runs WHERE run_id = $1', [s.log.runId]), { state: 'done', output: 'Antwort', error_code: null, deliver: 'telegram', task: 'Frage' });
});

test('Eigene Kennung: derselbe Auftrag legt keine zweite Zeile an und gilt nur ohne Schritt als frisch; ein anderer ist ein Konflikt', async () => {
  const run_id = randomUUID();
  const start = async (task = 'Frage') => {
    const s = await startRun(t.db, { kind: 'agent', name: 'demo_agent', chat_id: String(OWNER), task, run_id });
    return 'log' in s ? [s.log.runId, s.existing, s.fresh, s.depth, s.sender?.role] : s;
  };
  assert.deepEqual(await start(), [run_id, false, true, 0, 'owner']);
  assert.deepEqual(await start(), [run_id, true, true, 0, 'owner']);
  await openRun(t.db, run_id).step({ kind: 'model', ok: true });
  assert.deepEqual(await start(), [run_id, true, false, 0, 'owner']);
  assert.deepEqual(await start('andere Frage'), { ok: false, error: 'run_id_conflict' });
});

test('Unter-Lauf: Tiefe 1, darunter abgelehnt', async () => {
  const chat_id = String(CHILD);
  const root = await startRun(t.db, { kind: 'agent', name: 'demo_router', chat_id });
  assert.ok('log' in root);
  const child = await startRun(t.db, { kind: 'agent', name: 'demo_agent', chat_id, parent_run_id: root.log.runId });
  assert.ok('log' in child);
  assert.deepEqual([child.depth, child.sender?.role], [1, 'child']);
  assert.deepEqual(await startRun(t.db, { kind: 'agent', name: 'demo_agent', chat_id, parent_run_id: child.log.runId }), { ok: false, error: 'max_call_depth' });
});

test('senderLeft: nur wenn der Chat nicht mehr der Person gehört, die den Lauf begann', async () => {
  const start = async (chat: number | string): Promise<string> => {
    const s = await startRun(t.db, { kind: 'agent', name: 'demo_agent', chat_id: String(chat) });
    assert.ok('log' in s);
    return s.log.runId;
  };
  const runs = [await start(PARTNER), await start(STRANGER), await start('test_kern')];
  const left = () => Promise.all(runs.map((id) => senderLeft(t.db, id)));
  assert.deepEqual(await left(), [false, false, false]);
  const lena = { person_id: 'kern_lena', first_name: 'Lena', last_name: 'Beispiel', role: 'partner', birth_date: '1985-06-21' } as const;
  try {
    await writeFamily(t.admin, [{ ...lena, telegram_user_id: STRANGER }]);
    assert.deepEqual(await left(), [true, false, false], 'neues Konto: der alte Chat zählt nicht mehr, der neue darf weitermachen');
    await writeFamily(t.admin, [lena, { ...lena, person_id: 'kern_andere', first_name: 'Ada', telegram_user_id: PARTNER }]);
    assert.deepEqual(await left(), [true, false, false], 'eine andere Person am selben Konto erbt den Lauf nicht');
  } finally { await household(t.admin); }
});

test('Zeitplan: kein Absender', async () => {
  const s = await startRun(t.db, { kind: 'cron', name: 'demo.job' });
  assert.ok('log' in s);
  assert.equal(s.sender, null);
});
