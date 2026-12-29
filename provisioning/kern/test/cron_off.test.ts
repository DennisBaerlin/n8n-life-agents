// Schutz im Umzug: n8n führt dieselben Zeitpläne aus und kennt core.schedule_state nicht. Ohne Eintrag in KERN_CRONS darf der Kern deshalb
// keinen einzigen ausführen, auch wenn Datei, Schalter und Paket da sind. Neue Dateien in packages/*/kern/crons sind von selbst erfasst.
import assert from 'node:assert/strict';
import { join } from 'node:path';
import { after, before, test } from 'node:test';
import { loadConfig } from '../src/config.ts';
import { nextAfter, parseCron } from '../src/cron_expr.ts';
import { loadRegistry } from '../src/loader.ts';
import { KernError } from '../src/types.ts';
import type { Db, HttpClient, JsonObject, Queryable } from '../src/types.ts';
import { faultyDb, freshDb, household, kern, launchKern, mocks, REPO, sleep, TIME_ZONE, until } from './helpers.ts';
import type { Mocks } from './helpers.ts';
import { builtNodes, packagesIn } from './tool_bench.ts';

const PACKAGES = join(REPO, 'packages');
const ONE = 'career.refresh_market_signals';

let db: Db;
let admin: Queryable;
let drop: () => Promise<void>;
let m: Mocks;
before(async () => {
  ({ db, admin, drop } = await freshDb());
  await household(admin);
  m = await mocks();
  await admin.many("UPDATE core.config SET value = 'true' WHERE category = 'cron_enable'");
  // Ohne ein Paar aus Rolle und Ort riefe der Zeitplan der Gegenprobe nichts ab.
  await admin.many(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, metadata) VALUES ('career_planning__kern_erika', 't', NULL, 'lazy', 'x', 'agent', $1::jsonb)`,
    [JSON.stringify({ facts: { target_roles: [{ title: 'Kern-Test Gärtnerin' }], target_locations: ['Musterstadt'] } })]);
});
after(async () => { await m?.stop(); await drop?.(); });

const cronRuns = async (): Promise<string[]> => (await admin.many<{ name: string }>("SELECT name FROM agent.runs WHERE kind = 'cron' ORDER BY name")).map((r) => r.name);

// Taktet den Zeitplaner zum nächsten Termin jedes geladenen Zeitplans. Die Termine liegen in der Zukunft, und core.fn_schedule_claim prüft
// gegen die Uhr der Datenbank: Hier vergibt sie eine Attrappe mit derselben Regel (angemeldet, nur vorwärts). Alles andere ist echt.
async function tickEveryTerm(crons: string[]) {
  const claims: string[] = [];
  const urls: string[] = [];
  const last = new Map<string, number>();
  const clock = faultyDb(db, (real) => ({ as: (role) => {
    const q = real.as(role);
    return { many: q.many, one: q.one, fn: async (name, p) => {
      if (name !== 'core.fn_schedule_claim') return q.fn(name, p);
      const [key, at] = [String(p.key), Date.parse(String(p.due_at))];
      claims.push(key);
      if (!(await q.one('SELECT 1 AS x FROM core.schedule_state WHERE key = $1', [key]))) return { claimed: false, reason: 'unknown_key' } as never;
      if (at <= (last.get(key) ?? 0)) return { claimed: false, reason: 'already' } as never;
      last.set(key, at);
      return { claimed: true } as never;
    } };
  } }));
  const http: HttpClient = { request: async (req) => { urls.push(req.url); return { status: 200, contentType: 'application/json', body: Buffer.from(''), json: <T>() => ({ maxErgebnisse: 1 }) as T }; } };
  const [messages, models] = [m.tgCalls().length, m.modelCalls().length];
  const k = await kern({ db: clock, packagesDir: PACKAGES, agents: [], crons, http, mocks: m });
  const loaded = [...k.registry.crons.values()];
  try {
    const terms = new Set<number>();
    for (const c of loaded) {
      const row = await admin.one<{ expr: string }>("SELECT core.fn_config_require($1, 'schedule', $2) AS expr", [c.package, c.def.scheduleKey]);
      terms.add(nextAfter(parseCron(row!.expr), TIME_ZONE, new Date()).getTime());
    }
    for (const at of [...terms].sort((a, b) => a - b)) await k.scheduler.tick(new Date(at));
  } finally { await k.stop({ waitMs: 0 }); }
  const state = await admin.many<{ key: string }>('SELECT key FROM core.schedule_state');
  return { loaded: loaded.map((c) => c.key), claims, urls: urls.length, state: state.map((r) => r.key), runs: await cronRuns(), messages: m.tgCalls().length - messages, models: m.modelCalls().length - models };
}

test('Ohne Eintrag läuft kein Zeitplan, obwohl alle geladen, eingeschaltet und fällig sind', async () => {
  const { loaded, ...seen } = await tickEveryTerm([]);
  assert.ok(loaded.length > 0, 'kein Zeitplan geladen: der Test bewiese nichts');
  assert.ok(loaded.includes(ONE));
  assert.deepEqual(seen, { claims: [], urls: 0, state: [], runs: [], messages: 0, models: 0 });
});

test('Gegenprobe: derselbe Ablauf mit einem Eintrag führt genau diesen aus', async () => {
  const seen = await tickEveryTerm([ONE]);
  assert.deepEqual([[...new Set(seen.claims)], seen.urls, seen.state, seen.runs], [[ONE], 1, [ONE], [ONE]]);
});

// Uhrzeit und Schalter jedes Zeitplans aus seinem letzten gebauten Ablauf, Platzhalter __CFG_SCHEDULE_<X>__ und 'cron_enable','<x>'. null: Er
// fragt keinen oder mehrere Schalter, beides tut der Zeitplan selbst.
const SHIPPED: Record<string, [string, string | null]> = {
  'core.check_triggers': ['monitor_triggers', null],
  'core.heartbeat_watch': ['heartbeat_watch', null],
  'core.learn_context': ['learn_scan', 'learn_context'],
  'core.llm_probe': ['llm_probe', null],
  'core.morning': ['morning', null],
  'core.review': ['plan_review', 'plan_review'],
  'career.refresh_market_signals': ['refresh_market_signals', 'refresh_market_signals'],
  'career.score_jobs': ['job_scan', 'score_jobs'],
  'estate.remind_case_tasks': ['remind_case_tasks', 'remind_case_tasks'],
  // In n8n der zweite Auslöser von refresh_fx_rates und refresh_market_prices, hier ein eigener Zeitplan. Er fragt deren Schalter selbst.
  'finance.refresh_catchup': ['refresh_catchup', null],
  'finance.networth_snapshot': ['networth_snapshot', 'networth_snapshot'],
  'finance.refresh_fx_rates': ['refresh_fx_rates', 'refresh_fx_rates'],
  'finance.refresh_market_prices': ['refresh_market_prices', 'refresh_market_prices'],
  'finance.remind_account_short': ['remind_account_short', 'remind_account_short'],
  'finance.remind_interest': ['remind_interest', 'remind_interest'],
  'finance.remind_tax_objection': ['remind_tax_objection', 'remind_tax_objection'],
};

test('Jeder Zeitplan nimmt Uhrzeit und Schalter seines gebauten Ablaufs, ein umgezogener die seines letzten', async () => {
  const { crons } = await loadRegistry({ packagesDir: PACKAGES, log: () => {} });
  assert.deepEqual(Object.fromEntries([...crons.values()].map(({ key, def }) => [key, [def.scheduleKey, def.enableKey]])), SHIPPED);
  for (const { key, package: pkg, name, def } of [...crons.values()].filter((c) => packagesIn('n8n').includes(c.package))) {
    const built = JSON.stringify(builtNodes(pkg, `cron_${name}`));
    // Läuft der Ablauf bei einem von zwei Schaltern (Owner, Mitglieder), fragt der Zeitplan beide selbst.
    const switches = [...new Set([...built.matchAll(/'cron_enable','(\w+)'/g)].map((m) => m[1]!))];
    // Nur der erste Auslöser: Ein zweiter holt in n8n Verpasstes nach.
    assert.deepEqual([/__CFG_SCHEDULE_(\w+?)__/.exec(built)?.[1]?.toLowerCase(), switches.length === 1 ? switches[0] : null], [def.scheduleKey, def.enableKey], key);
  }
});

test('KERN_CRONS: fehlt oder leer heißt keiner, ein Stern wird abgelehnt', () => {
  const env = {
    DB_POSTGRESDB_DATABASE: 'd', DB_POSTGRESDB_USER: 'u', DB_POSTGRESDB_PASSWORD: 'test-fake-p', ANTHROPIC_API_KEY: 'test-fake-k',
    TELEGRAM_BOT_TOKEN: 'test-fake-b', OWNER_CHAT_ID: '900501', KERN_SECRET: 'test-fake-secret-with-32-characters',
  };
  assert.deepEqual(loadConfig(env).crons, []);
  assert.deepEqual(loadConfig({ ...env, KERN_CRONS: ' ' }).crons, []);
  assert.deepEqual(loadConfig({ ...env, KERN_CRONS: ONE }).crons, [ONE]);
  for (const value of ['*', 'x.y,*']) {
    assert.throws(() => loadConfig({ ...env, KERN_CRONS: value }), (e) => e instanceof KernError && e.kind === 'config' && e.code === 'invalid_kern_crons', value);
  }
});

// Hier tickt der Dienst selbst und nach der echten Uhr: jeder Zeitplan jede Minute fällig und seit einer Stunde angemeldet.
test('Eigener Prozess ohne KERN_CRONS oder ohne Freigabe: wird bereit und führt nichts aus; mit einem Eintrag nur diesen', async () => {
  await admin.many("DELETE FROM agent.runs WHERE kind = 'cron'");
  await admin.many("UPDATE core.config SET value = '* * * * *' WHERE category = 'schedule'");
  // Kein Paar mehr: Der Zeitplan der Gegenprobe liefe hier sonst mit dem echten Zugang ins Netz.
  await admin.many("DELETE FROM agent.core_contexts WHERE name = 'career_planning__kern_erika'");
  const overdue = async () => {
    await admin.many('DELETE FROM core.schedule_state');
    await admin.many("INSERT INTO core.schedule_state (key, last_due_at) SELECT package || '.' || key, now() - interval '1 hour' FROM core.config WHERE category = 'schedule' ON CONFLICT DO NOTHING");
  };
  const touched = async () => (await admin.many<{ key: string }>('SELECT key FROM core.schedule_state WHERE claimed_at IS NOT NULL')).map((r) => r.key);
  const start = async (more: Record<string, string>) => {
    await overdue();
    const p = await launchKern({ db, packagesDir: PACKAGES, agents: [], mocks: m }, more);
    try { await p.ready(); } catch (err) { p.child.kill('SIGKILL'); throw err; }
    const ready = p.out().split('\n').filter(Boolean).map((l) => JSON.parse(l) as JsonObject).find((l) => l.event === 'kern_ready')!;
    return { crons: ready.crons, end: async () => { p.child.kill('SIGTERM'); await p.code; } };
  };

  // Der zweite Fall: Der Verbund nennt den Zeitplan schon, dieses Gerät hat ihn noch nicht freigegeben.
  for (const env of [{}, { KERN_CRONS: ONE, KERN_CRONS_READY: '' }] as Record<string, string>[]) {
    const off = await start(env);
    try {
      // Der erste Durchgang beginnt sofort nach dem Start; die Gegenprobe unten zeigt, dass er in dieser Zeit fertig wäre.
      await sleep(3000);
      assert.deepEqual([off.crons, await cronRuns(), await touched()], [0, [], []], JSON.stringify(env));
    } finally { await off.end(); }
  }

  const on = await start({ KERN_CRONS: ONE });
  const began = performance.now();
  try {
    await until(async () => (await cronRuns()).length > 0, 'Zeitplan läuft');
    assert.ok(performance.now() - began < 3000);
    assert.deepEqual([on.crons, await cronRuns(), await touched()], [1, [ONE], [ONE]]);
  } finally { await on.end(); }
});
