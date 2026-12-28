// Die zwei career-Muster (lesen, schreiben mit Karte) über den echten Werkzeug-Lauf und die echte Datenbank.
import assert from 'node:assert/strict';
import { after, afterEach, before, test } from 'node:test';
import type { JsonObject } from '../src/types.ts';
import { OWNER, PARTNER, STRANGER, text } from './helpers.ts';
import { toolBench } from './tool_bench.ts';
import type { ToolBench } from './tool_bench.ts';

let b: ToolBench;
before(async () => { b = await toolBench('career', 'career_advisor'); });
after(async () => { await b?.drop(); });
afterEach(() => { assert.deepEqual(b.alerts, []); });
const park = (input: JsonObject, chat: number) => b.card('record_job_match', input, chat);

test('record_job_match: Karte mit dem, was geschrieben wird; nach dem Ja eine Zeile der fragenden Person', async () => {
  const parked = await park({ title: 'Kern-Test Gärtnerin', employer: 'Musterfirma', external_id: 'KT-1' }, PARTNER);
  const { request } = parked;
  assert.deepEqual([request.tier, request.params.source, request.params.chat_id], ['owner_info', 'forwarded', String(PARTNER)]);
  assert.deepEqual(request.summary.lines.map((l) => [l.label, l.value]), [['career.label.job_title', 'Kern-Test Gärtnerin'], ['career.label.employer', 'Musterfirma']]);
  const rows = () => b.admin.many<{ person_id: string; source: string; employer: string }>("SELECT person_id, source, employer FROM career.job_matches WHERE title = 'Kern-Test Gärtnerin'");
  assert.equal((await rows()).length, 0);
  const result = await b.commit(parked);
  assert.deepEqual([result.created, typeof result.job_match_id], [true, 'number']);
  assert.deepEqual(await rows(), [{ person_id: 'kern_lena', source: 'forwarded', employer: 'Musterfirma' }]);
});

test('record_job_match: Angebot nur, wenn der Scan der Person aus und der Notschalter an ist', async () => {
  await b.admin.many("INSERT INTO core.cron_labels (cron_key, package, scope) VALUES ('score_jobs', 'career', 'person')");
  const scan = (on: boolean) => b.admin.many("INSERT INTO agent.reminder_prefs (person_id, cron_key, enabled) VALUES ('kern_erika', 'score_jobs', $1) ON CONFLICT (person_id, cron_key) DO UPDATE SET enabled = EXCLUDED.enabled", [on]);
  const master = (on: boolean) => b.admin.many("UPDATE core.config SET value = $1 WHERE category = 'cron_enable' AND key = 'score_jobs'", [String(on)]);
  const offers = async (id: string) => { b.sent.length = 0; await b.commit(await park({ title: `Kern-Test ${id}` }, OWNER)); return [...b.sent]; };
  await master(true); await scan(true);
  assert.deepEqual(await offers('toolu_2'), []);
  await scan(false);
  assert.deepEqual(await offers('toolu_3'), [{ method: 'sendText', chat: String(OWNER), args: [text('career.offer.scan'), { buttons: [[{ text: text('career.offer.btn_scan'), data: 'rem:on:score_jobs' }]] }] }]);
  await master(false);
  assert.deepEqual(await offers('toolu_4'), []);
});

test('read_job_matches: nur die eigenen Treffer, auch über die enge Rolle', async () => {
  const titles = async (chat: number) => (await b.result('read_job_matches', {}, chat) as unknown as { title: string }[]).map((r) => r.title).sort();
  assert.deepEqual(await titles(PARTNER), ['Kern-Test Gärtnerin']);
  assert.deepEqual(await titles(OWNER), ['Kern-Test toolu_2', 'Kern-Test toolu_3', 'Kern-Test toolu_4']);
  assert.deepEqual(await titles(STRANGER), []);
});
