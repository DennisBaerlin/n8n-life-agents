// Die zwei career-Muster (lesen, schreiben mit Karte) über den echten Werkzeug-Lauf und die echte Datenbank.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { loadRegistry } from '../src/loader.ts';
import { makeToolRunner } from '../src/write_tool.ts';
import type { AfterContext, Db, JsonObject, PendingWrite, Queryable, Registry, Sender, SendOptions } from '../src/types.ts';
import { freshDb, household, OWNER, PARTNER, REPO, STRANGER, text } from './helpers.ts';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let registry: Registry;
const sent: { chat: string; text: string; opts: SendOptions | undefined }[] = [];
before(async () => {
  ({ db, admin, drop } = await freshDb());
  await household(admin);
  registry = await loadRegistry({ packagesDir: join(REPO, 'packages'), log: () => {} });
});
after(async () => { await drop?.(); });

async function context(chat: number): Promise<AfterContext> {
  const r = await admin.fn<{ run_id: string; sender: Sender }>('agent.fn_run_start', { kind: 'agent', name: 'career_advisor', chat_id: String(chat), task: 'x' });
  return { runId: r.run_id, agent: 'career_advisor', package: 'career', chatId: String(chat), sender: r.sender, task: 'x', depth: 0, db, log: () => {}, signal: new AbortController().signal,
    tg: { sendText: async (c: string, t: string, opts?: SendOptions) => { sent.push({ chat: c, text: t, opts }); return [1]; } } } as unknown as AfterContext;
}
function run() {
  const deps = { registry, db, log: () => {}, secrets: () => () => undefined, alert: async (where: string, err: unknown) => { throw new Error(`${where}: ${String(err)}`); } };
  return makeToolRunner(deps);
}
async function park(input: JsonObject, chat: number, id: string): Promise<{ request: PendingWrite; ctx: AfterContext }> {
  const ctx = await context(chat);
  const o = await run().runTool(registry.tools.get('career:record_job_match')!, input, ctx, id);
  assert.equal(o.kind, 'park', JSON.stringify(o));
  return { request: (o as { request: PendingWrite }).request, ctx };
}

test('record_job_match: Karte mit dem, was geschrieben wird; nach dem Ja eine Zeile der fragenden Person', async () => {
  const { request, ctx } = await park({ title: 'Kern-Test Gärtnerin', employer: 'Musterfirma', external_id: 'KT-1' }, PARTNER, 'toolu_1');
  assert.deepEqual([request.tier, request.params.source, request.params.chat_id], ['owner_info', 'forwarded', String(PARTNER)]);
  assert.deepEqual(request.summary.lines.map((l) => [l.label, l.value]), [['career.label.job_title', 'Kern-Test Gärtnerin'], ['career.label.employer', 'Musterfirma']]);
  const rows = () => admin.many<{ person_id: string; source: string; employer: string }>("SELECT person_id, source, employer FROM career.job_matches WHERE title = 'Kern-Test Gärtnerin'");
  assert.equal((await rows()).length, 0);
  const result = await run().commit(request, ctx) as JsonObject;
  assert.deepEqual([result.created, typeof result.job_match_id], [true, 'number']);
  assert.deepEqual(await rows(), [{ person_id: 'kern_lena', source: 'forwarded', employer: 'Musterfirma' }]);
});

test('record_job_match: Angebot nur, wenn der Scan der Person aus und der Notschalter an ist', async () => {
  await admin.many("INSERT INTO core.cron_labels (cron_key, package, scope) VALUES ('score_jobs', 'career', 'person')");
  const scan = (on: boolean) => admin.many("INSERT INTO agent.reminder_prefs (person_id, cron_key, enabled) VALUES ('kern_erika', 'score_jobs', $1) ON CONFLICT (person_id, cron_key) DO UPDATE SET enabled = EXCLUDED.enabled", [on]);
  const master = (on: boolean) => admin.many("UPDATE core.config SET value = $1 WHERE category = 'cron_enable' AND key = 'score_jobs'", [String(on)]);
  const offers = async (id: string) => { sent.length = 0; const { request, ctx } = await park({ title: `Kern-Test ${id}` }, OWNER, id); await run().commit(request, ctx); return [...sent]; };
  await master(true); await scan(true);
  assert.deepEqual(await offers('toolu_2'), []);
  await scan(false);
  assert.deepEqual(await offers('toolu_3'), [{ chat: String(OWNER), text: text('career.offer.scan'), opts: { buttons: [[{ text: text('career.offer.btn_scan'), data: 'rem:on:score_jobs' }]] } }]);
  await master(false);
  assert.deepEqual(await offers('toolu_4'), []);
});

test('read_job_matches: nur die eigenen Treffer, auch über die enge Rolle', async () => {
  const tool = registry.tools.get('career:read_job_matches')!;
  const titles = async (chat: number) => {
    const o = await run().runTool(tool, {}, await context(chat), 'toolu_r');
    assert.equal(o.kind, 'result');
    return ((o as unknown as { value: { title: string }[] }).value).map((r) => r.title).sort();
  };
  assert.deepEqual(await titles(PARTNER), ['Kern-Test Gärtnerin']);
  assert.deepEqual(await titles(OWNER), ['Kern-Test toolu_2', 'Kern-Test toolu_3', 'Kern-Test toolu_4']);
  assert.deepEqual(await titles(STRANGER), []);
});
