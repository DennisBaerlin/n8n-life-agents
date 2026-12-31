// Gemeinsamer Aufbau der Kern-Tests: Klon der Test-Datenbank, erfundener Haushalt, die unveränderten Attrappen des Repos
// (tests/mock_llm, tests/mock_telegram) und der Dienst im echten Zusammenbau. Aufruf nur über provisioning/kern/test.ps1.
import { spawn } from 'node:child_process';
import type { ChildProcess } from 'node:child_process';
import { randomBytes, randomUUID } from 'node:crypto';
import { cpSync, existsSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { createRequire } from 'node:module';
import { createServer } from 'node:net';
import type { AddressInfo } from 'node:net';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import pg from 'pg';
import type { KernConfig } from '../src/config.ts';
import { makeDb } from '../src/db.ts';
import type { DbConfig } from '../src/db.ts';
import type { IngressParts } from '../src/ingress/ingress.ts';
import { thinkingKey } from '../src/ingress/launch.ts';
import type { TgUpdate } from '../src/ingress/types.ts';
import type { KernUnderTest } from '../src/main.ts';
import { KernError } from '../src/types.ts';
import type { Db, HttpClient, JsonObject, Log, LogFields, ModelReply, ModelRequest, Queryable } from '../src/types.ts';

export const REPO = process.env.KERN_REPO ?? '/repo';
export const FIXTURE_PACKAGES = join(import.meta.dirname, 'fixtures', 'packages');
export const OWNER = 900501;
export const PARTNER = 900502;
export const CHILD = 900503;
export const STRANGER = 900599;
export const TIME_ZONE = 'Europe/Berlin';

export const sleep = (ms: number): Promise<void> => new Promise((resolve) => { setTimeout(resolve, ms); });

export async function until<T>(probe: () => T | Promise<T>, what: string, ms = 10_000): Promise<NonNullable<T>> {
  const end = Date.now() + ms;
  for (;;) {
    const value = await probe();
    if (value !== null && value !== undefined && value !== false) return value;
    if (Date.now() > end) throw new Error(`Zeitgrenze: ${what}`);
    await sleep(25);
  }
}

// ---- Protokoll ----------------------------------------------------------------------------------------------------
export interface LogRow { event: string; fields: LogFields }
export function collectLog(): { log: Log; rows: LogRow[] } {
  const rows: LogRow[] = [];
  return { rows, log: (event, fields = {}) => { rows.push({ event, fields }); } };
}
const quiet: Log = () => {};

// ---- Datenbank ----------------------------------------------------------------------------------------------------
const SERVER = { host: process.env.KERN_PG_HOST ?? '127.0.0.1', port: Number(process.env.KERN_PG_PORT ?? 5432), user: 'postgres' };
const TEMPLATE = process.env.KERN_PG_TEMPLATE ?? 'lifeagents_dbtest';
const RUN = process.env.KERN_TEST_RUN ?? 'local';
const CORE_DB = join(REPO, 'packages', 'core', 'db');

const configs = new WeakMap<Db, DbConfig>();
// Von faultyDb umhüllte Zugänge: kern() reicht sie durch, statt einen eigenen aufzubauen.
const wrapped = new WeakSet<Db>();
// Zugänge, die drop() zusätzlich schließt.
const derived = new WeakMap<Db, Db[]>();

// Zeitzone wie der Dienst: Sonst legt die Vorbereitung eines Falls nach Mitternacht Zeilen von gestern an.
async function withClient<T>(database: string, work: (c: pg.Client) => Promise<T>): Promise<T> {
  const client = new pg.Client({ ...SERVER, database, options: `-c TimeZone=${TIME_ZONE}` });
  await client.connect();
  try { return await work(client); } finally { await client.end(); }
}

async function runFile(client: pg.Client, file: string): Promise<void> {
  try { await client.query(readFileSync(file, 'utf8')); } catch (err) { throw new Error(`${file}: ${(err as Error).message}`); }
}

// Die Datenbank-Dateien des Kerns: Die Vorlage stammt vom letzten Aufbau und kennt sie oft noch nicht. Alle sind wiederholbar.
function kernSqlFiles(): string[] {
  const inits = ['agent.runs_init.sql', 'agent.tg_updates_init.sql', 'core.schedule_state_init.sql'].map((f) => join(CORE_DB, f)).filter((f) => existsSync(f));
  const migrations = join(CORE_DB, 'migrations');
  const ingress = 'record_update|claim_update|save_update_result|requeue_update|finish_update|recover_updates|prune_updates|finish_turn|ingress_context|previous_specialist';
  const fns = readdirSync(migrations).filter((f) => new RegExp(`^R__fn_((run|memory|schedule)_[a-z_]+|${ingress})\\.sql$`).test(f)).sort();
  return [...inits, ...fns.map((f) => join(migrations, f))];
}

const readJson = (file: string): JsonObject => JSON.parse(readFileSync(file, 'utf8')) as JsonObject;
const packageDirs = (dir: string): string[] => readdirSync(dir).filter((p) => existsSync(join(dir, p, 'manifest.json'))).sort();

// Textkatalog wie _seed_ui_texts (provisioning/lib/seed_data.sh): je Paket ersetzen, Schlüssel mit _ sind Kommentare.
async function seedTexts(client: pg.Client, dir: string): Promise<void> {
  for (const name of packageDirs(dir)) {
    await client.query('DELETE FROM core.ui_texts WHERE package = $1', [name]);
    const locales = join(dir, name, 'locales');
    for (const file of existsSync(locales) ? readdirSync(locales).filter((f) => f.endsWith('.json')) : []) {
      await client.query(`INSERT INTO core.ui_texts (key, lang, text, package)
        SELECT e.key, $1, e.value, $2 FROM jsonb_each_text($3::jsonb) e WHERE left(e.key, 1) <> '_'`,
      [file.slice(0, -5), name, readFileSync(join(locales, file), 'utf8')]);
    }
  }
}

// Einstellungen wie _seed_package_config: jede Zeile über core.fn_config_seed.
async function seedConfig(client: pg.Client, manifest: JsonObject, only?: string): Promise<void> {
  const rows: JsonObject[] = [];
  for (const [category, block] of Object.entries((manifest.config ?? {}) as JsonObject)) {
    if (category.startsWith('_') || (only && category !== only)) continue;
    for (const [key, entry] of Object.entries(block as JsonObject)) if (!key.startsWith('_')) rows.push({ category, key, package: manifest.name, ...(entry as JsonObject) });
  }
  await client.query('SELECT core.fn_config_seed(e) FROM jsonb_array_elements($1::jsonb) e', [JSON.stringify(rows)]);
}

function connect(database: string, log: Log = quiet): Db {
  const config: DbConfig = { ...SERVER, database, timeZone: TIME_ZONE, trust: true, rolePassword: () => undefined };
  const db = makeDb(config, log);
  configs.set(db, config);
  return db;
}

// Ein zurückgerollter Lauf auf der Vorlage verbraucht Nummern trotzdem. Leere Tabellen zählen im Klon wieder ab dem Anfang, sonst tragen
// aufgezeichnete Sollwerte andere Kennungen als eine frische Datenbank.
const RESTART_EMPTY = `DO $$ DECLARE s record; used boolean; BEGIN
  FOR s IN SELECT d.objid::regclass AS seq, d.refobjid::regclass AS tab FROM pg_depend d JOIN pg_class c ON c.oid = d.objid AND c.relkind = 'S'
            WHERE d.classid = 'pg_class'::regclass AND d.refclassid = 'pg_class'::regclass AND d.refobjsubid > 0 AND d.deptype IN ('a', 'i') LOOP
    EXECUTE format('SELECT EXISTS (SELECT 1 FROM %s)', s.tab) INTO used;
    IF NOT used THEN EXECUTE format('ALTER SEQUENCE %s RESTART', s.seq); END IF;
  END LOOP; END $$`;

// Eigener Klon je Aufruf. admin ist ein zweiter Zugang: Er bleibt offen, wenn ein Test den Dienst anhält oder abreißen lässt.
export async function freshDb(): Promise<{ db: Db; admin: Queryable; drop(): Promise<void> }> {
  const name = `kern_t_${RUN}_${randomBytes(4).toString('hex')}`;
  await withClient('postgres', async (c) => {
    for (let attempt = 1; ; attempt++) {
      try { await c.query(`CREATE DATABASE ${name} TEMPLATE ${TEMPLATE}`); return; } catch (err) {
        // 55006: eine andere Sitzung ist gerade mit der Vorlage verbunden.
        if ((err as { code?: string }).code !== '55006' || attempt >= 20) throw err;
        await sleep(500);
      }
    }
  });
  const dropDatabase = () => withClient('postgres', (c) => c.query(`DROP DATABASE IF EXISTS ${name} WITH (FORCE)`));
  try {
    await withClient(name, async (c) => {
      await c.query(RESTART_EMPTY);
      for (const file of kernSqlFiles()) await runFile(c, file);
      await seedConfig(c, readJson(join(REPO, 'packages', 'core', 'manifest.json')), 'runtime');
      await seedTexts(c, join(REPO, 'packages'));
    });
  } catch (err) { await dropDatabase(); throw err; }
  const db = connect(name);
  const adminDb = connect(name);
  return {
    db, admin: adminDb.as('host'),
    async drop() { for (const d of [db, adminDb, ...(derived.get(db) ?? [])]) await d.close(); await dropDatabase(); },
  };
}

export function dbConfig(db: Db): DbConfig {
  const config = configs.get(db);
  if (!config) throw new Error('Dieser Zugang stammt nicht aus freshDb()');
  return config;
}

// Zugang mit eingebauter Störung für kern({ db }): change bekommt einen frischen echten Zugang und ersetzt, was gestört sein soll.
export function faultyDb(db: Db, change: (real: Db) => Partial<Db>): Db {
  const config = dbConfig(db);
  const real = connect(config.database);
  const faulty: Db = { ...real, ...change(real) };
  configs.set(faulty, config);
  wrapped.add(faulty);
  derived.set(db, [...(derived.get(db) ?? []), real]);
  return faulty;
}

// Störung genau am Schreibvorgang der Muster-Werkzeuge: before läuft in seiner Transaktion vor der fn (ein Wurf nimmt sie zurück),
// afterCommit nach dem COMMIT und bevor der Dienst davon erfährt. fn nennt einen anderen Schreibvorgang. Solange down() gilt, ist die Datenbank nicht erreichbar.
const WRITE_FN = 'career.fn_record_job_match';
export function breakWrite(db: Db, o: { fn?: string; before?(): Promise<void>; afterCommit?(): Promise<void>; down?(): boolean }): Db {
  const up = <T>(work: () => Promise<T>): Promise<T> => (o.down?.() ? Promise.reject(new KernError('db', 'db_unreachable')) : work());
  const guard = (q: Queryable, onWrite: () => Promise<void> = async () => {}): Queryable => ({
    many: (sql, params) => up(() => q.many(sql, params)),
    one: (sql, params) => up(() => q.one(sql, params)),
    fn: (name, params) => up(async () => { if (name === (o.fn ?? WRITE_FN)) await onWrite(); return q.fn(name, params); }),
  });
  return faultyDb(db, (real) => ({
    as: (role) => guard(real.as(role)),
    ping: () => up(() => real.ping()),
    async tx(role, work) {
      let wrote = false;
      const result = await up(() => real.tx(role, (q) => work(guard(q, async () => { await o.before?.(); wrote = true; }))));
      if (wrote) await o.afterCommit?.();
      return result;
    },
  }));
}

// SQL-Datei gegen den Klon, mehrere Anweisungen erlaubt.
export async function runSql(db: Db, sql: string): Promise<void> {
  await withClient(dbConfig(db).database, async (c) => { await c.query(sql); });
}

// Pakete anmelden, wie es der Installer täte: aktiv, mit Einstellungen, Texten und Diensten aus dem Manifest.
export async function installPackages(admin: Queryable, dir: string): Promise<void> {
  const row = await admin.one<{ name: string }>('SELECT current_database() AS name');
  await withClient(row!.name, async (c) => {
    await seedTexts(c, dir);
    for (const name of packageDirs(dir)) {
      const manifest = readJson(join(dir, name, 'manifest.json'));
      await c.query(`INSERT INTO core.package_registry (package, version, status, display_name) VALUES ($1, $2, 'active', $1)
        ON CONFLICT (package) DO UPDATE SET status = 'active'`, [name, String(manifest.version ?? '0.0.0')]);
      await seedConfig(c, manifest);
      if (name === 'core') continue;   // Dienste des Kerns prüft niemand über core.fn_resolve_service
      const services = ((manifest.provides ?? {}) as JsonObject).services;
      for (const [alias, service] of Object.entries((services ?? {}) as JsonObject)) {
        await c.query(`INSERT INTO core.services (name, workflow_id, package, permission) VALUES ($1, 'kern-test', $2, $3)
          ON CONFLICT (name) DO UPDATE SET workflow_id = EXCLUDED.workflow_id, permission = EXCLUDED.permission`,
        [`${name}:${alias}`, name, (service as JsonObject).permission]);
      }
    }
  });
}

// Registrier-Zeilen und Einrichtungs-Abschnitte eines Pakets, die sonst der Installer aus seinen Dateien füllt (provisioning/lib/seed_data.sh);
// die Vorlage hat sie leer. Nach dem Haushalt: Die Abschnitte eines persönlichen Pakets gehören dem Owner.
export async function seedRegistries(admin: Queryable, pkg: string): Promise<void> {
  const m = readJson(join(REPO, 'packages', pkg, 'manifest.json')) as Record<string, JsonObject | undefined>;
  const rows = (block: JsonObject | undefined) => Object.entries(block ?? {}).filter(([k]) => k !== '_comment') as [string, JsonObject][];
  for (const [domain, a] of rows(m.advisors)) {
    await admin.many(`INSERT INTO core.advisors (domain, plan_context, review_fn, advisor_agent, plan_step, plan_validate_fn, stages, package)
      VALUES ($1, $2, $3, $4, $5, $6, $7::jsonb, $8) ON CONFLICT DO NOTHING`,
    [domain, a.plan_context, a.review_fn, a.advisor_agent, a.plan_step === true, a.plan_validate_fn ?? null, a.stages ? JSON.stringify(a.stages) : null, pkg]);
  }
  for (const [name, c] of rows(m.context_scopes)) await admin.many('INSERT INTO core.context_scopes (context_name, scope, write_permission, package) VALUES ($1, $2, $3, $4) ON CONFLICT DO NOTHING', [name, c.scope, c.write_permission, pkg]);
  for (const [name, fn] of rows(m.context_validators)) await admin.many('INSERT INTO core.context_validators (context_name, validate_fn, package) VALUES ($1, $2, $3) ON CONFLICT DO NOTHING', [name, fn, pkg]);
  const sections = join(REPO, 'packages', pkg, 'onboarding', 'sections.json');
  if (!existsSync(sections)) return;
  const personal = rows(m.context_scopes).some(([, c]) => c.scope === 'per_user');
  await admin.many(`INSERT INTO ${pkg}.onboarding_state (section_key, ord, label${personal ? ', for_roles, person_id' : ''})
    SELECT s->>'key', (s->>'ord')::int, t.text${personal ? ", ARRAY(SELECT jsonb_array_elements_text(s->'for_roles')), agent.fn_owner_person_id()" : ''}
      FROM jsonb_array_elements($1::jsonb) s JOIN core.ui_texts t ON t.lang = 'de' AND t.key = $2 || '.onboarding.' || (s->>'key') ON CONFLICT DO NOTHING`,
  [readFileSync(sections, 'utf8'), pkg]);
}

// Erinnerungen, die eine Person selbst schaltet, wie _seed_cron_labels (provisioning/lib/seed_data.sh).
export async function seedCronLabels(admin: Queryable, pkg: string): Promise<void> {
  await admin.many(`INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled, mandatory)
    SELECT k, $1, 'household', true, false FROM jsonb_array_elements_text($2::jsonb->'list') k
    UNION ALL SELECT k, $1, 'household', true, true FROM jsonb_array_elements_text($2::jsonb->'mandatory') k
    UNION ALL SELECT k, $1, 'person', (v->>'default_enabled')::boolean, false FROM jsonb_each($2::jsonb->'person') e(k, v) WHERE k <> '_comment'
    ON CONFLICT DO NOTHING`, [pkg, JSON.stringify(readJson(join(REPO, 'packages', pkg, 'manifest.json')).cron_labels)]);
}

export interface Person { person_id: string; first_name: string; last_name: string; role: 'owner' | 'partner' | 'child'; birth_date: string; telegram_user_id?: number; language?: string }
export async function writeFamily(admin: Queryable, persons: readonly Person[]): Promise<void> {
  await admin.many(`INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
    VALUES ('family', 't', NULL, 'lazy', 'f', $1::jsonb) ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata`,
  [JSON.stringify({ managed_by: 'agent', protected: true, facts: { persons: persons.map((p) => ({ as_of: '2026-06-11', ...p })) } })]);
}

// Haushalt des Vertrags: Owner und Partnerin auf Deutsch, ein Kind; alle Pakete aktiv, Haushalts-Onboarding fertig, Karten als Text.
export async function household(admin: Queryable): Promise<void> {
  await writeFamily(admin, [
    { person_id: 'kern_erika', first_name: 'Erika', last_name: 'Mustermann', role: 'owner', birth_date: '1980-05-20', telegram_user_id: OWNER, language: 'de' },
    { person_id: 'kern_lena', first_name: 'Lena', last_name: 'Beispiel', role: 'partner', birth_date: '1985-06-21', telegram_user_id: PARTNER, language: 'de' },
    { person_id: 'kern_kim', first_name: 'Kim', last_name: 'Beispiel', role: 'child', birth_date: '2012-04-03', telegram_user_id: CHILD, language: 'de' },
  ]);
  await admin.many("UPDATE agent.guide_onboarding_state SET status = 'completed' WHERE status <> 'completed'");
  await installPackages(admin, join(REPO, 'packages'));
  await installPackages(admin, FIXTURE_PACKAGES);
  await admin.many("UPDATE core.config SET value = 'false' WHERE category = 'cards' AND key = 'confirm_picture'");
}

// Gibt einer Modell-Einstellung eine Kennung, die keine andere hat. Ab Werk zeigen viele auf dasselbe Modell: Läse eine Datei die Einstellung
// einer anderen, fiele es sonst nicht auf.
export async function ownModel(admin: Queryable, key: string): Promise<string> {
  const id = `kern-test-${key}`;
  await admin.many("INSERT INTO agent.ai_models (model_key, provider, n8n_model_id, selector_index, mode) SELECT $1, 'anthropic', $1, max(selector_index) + 1, 'chat' FROM agent.ai_models", [id]);
  await admin.many("UPDATE core.config SET value = $1 WHERE category = 'model' AND key = $2", [id, key]);
  return id;
}

// Ein Modell, das nur auf den Abbruch antwortet. Kommt keiner, scheitert es mit einem Code, den kein Test für die Zeitgrenze hält.
export const hang = (req: ModelRequest): Promise<ModelReply> => new Promise((_resolve, reject) => {
  const stop = (): void => { clearTimeout(awake); reject(req.signal!.reason as Error); };
  const awake = setTimeout(() => { reject(new KernError('model', 'not_aborted')); }, 5_000);
  if (req.signal!.aborted) stop(); else req.signal!.addEventListener('abort', stop);
});

// Text des Katalogs, damit ein Test nie eine Kopie des Wortlauts trägt. packagesDir ist der Ordner, in dem das Paket des Schlüssels liegt.
export function text(key: string, lang = 'de', packagesDir = join(REPO, 'packages')): string {
  const value = readJson(join(packagesDir, key.split('.')[0]!, 'locales', `${lang}.json`))[key];
  if (typeof value !== 'string') throw new Error(`Text fehlt im Katalog: ${key} (${lang})`);
  return value;
}

// ---- Attrappen ----------------------------------------------------------------------------------------------------
// messageId: Kennung, die die Attrappe der gesendeten Nachricht gegeben hat.
export interface TgCall { method: string; body: JsonObject; messageId?: number }
export interface Mocks {
  modelUrl: string; tgUrl: string;
  tgCalls(method?: string): TgCall[];
  modelCalls(): JsonObject[];
  scenarios(list: JsonObject[]): Promise<void>;
  // Schalter der Telegram-Attrappe: /__fail bzw. /__hang mit den Angaben aus tests/mock_telegram/server.js.
  tgSwitch(kind: 'fail' | 'hang', query: Record<string, string | number>): Promise<void>;
  // Update, das der nächste Abruf bekommt.
  tgPush(update: TgUpdate): Promise<void>;
  stop(): Promise<void>;
}
let current: Mocks | null = null;

export async function freePort(): Promise<number> {
  const server = createServer();
  await new Promise<void>((resolve, reject) => { server.once('error', reject); server.listen(0, '127.0.0.1', resolve); });
  const { port } = server.address() as AddressInfo;
  await new Promise((resolve) => { server.close(resolve); });
  return port;
}

// Die Attrappen melden ihren Port nicht zurück, also wird er vorher gesucht. Nimmt ihn inzwischen ein anderer Test, endet das Kind sofort
// und der nächste Port ist dran; die Startzeile (ready) im eigenen Protokoll belegt, dass wirklich dieses Kind antwortet.
export async function startMock(script: string, env: (port: number, logFile: string) => Record<string, string>, ready = '"__start"'): Promise<{ url: string; logFile: string; child: ChildProcess }> {
  for (let attempt = 1; attempt <= 5; attempt++) {
    const port = await freePort();
    const logFile = join(mkdtempSync(join(tmpdir(), 'kern-mock-')), 'calls.jsonl');
    writeFileSync(logFile, '');
    const child = spawn(process.execPath, [resolve(REPO, script)], { stdio: 'ignore', env: { ...process.env, ...env(port, logFile) } });
    const started = await until(() => {
      if (child.exitCode !== null) return 'ended';
      return readFileSync(logFile, 'utf8').includes(ready) ? 'up' : null;
    }, `${script} startet`);
    if (started === 'up') return { url: `http://127.0.0.1:${port}`, logFile, child };
  }
  throw new Error(`${script}: kein freier Port`);
}

// Die Attrappe schreibt in einem eigenen Prozess: Eine Zeile ohne Zeilenende ist noch halb.
export function readLines(file: string): JsonObject[] {
  return readFileSync(file, 'utf8').split('\n').slice(0, -1).filter(Boolean).map((line) => JSON.parse(line) as JsonObject);
}

async function endProcess(child: ChildProcess): Promise<void> {
  if (child.exitCode !== null || child.signalCode !== null) return;
  await new Promise<void>((resolve) => { child.once('exit', () => { resolve(); }); child.kill('SIGKILL'); });
}

// scenarios ergänzen die des Repos; bei mehreren Treffern gilt der längste match.
// Datums-Platzhalter {{date:…}} löst die Attrappe des Modells auf; dieselbe Funktion hier, sonst passte ein Fall nicht zu seinem Szenario.
// Die Attrappe nähme den UTC-Tag; zwischen Mitternacht hier und dort wäre das für die Datenbank gestern.
process.env.MOCK_LLM_TODAY ??= new Date().toLocaleDateString('sv-SE', { timeZone: TIME_ZONE });
// Störungen warten auf die Morgen-Nachricht: je Eintrag „Ort Code“.
export const waitingAlarms = async (admin: Queryable): Promise<string[]> => (await admin.many<{ a: string }>(`SELECT d->'params'->>'workflow' || ' ' || split_part(d->'params'->>'error', ' ', 1) AS a
    FROM agent.morning_notes n CROSS JOIN LATERAL jsonb_array_elements(n.details) d WHERE n.grp = 'error' ORDER BY n.id`)).map((r) => r.a);

export const { resolveDatePlaceholders } = createRequire(import.meta.url)(join(REPO, 'tests/mock_llm/server.js')) as { resolveDatePlaceholders<T>(v: T): T };

// Die Attrappe von Telegram liefert ihre Dateien, wie sie liegen: Bank-Exporte mit Platzhaltern brauchen vorher echte Daten.
function telegramMock(): string {
  const dir = mkdtempSync(join(tmpdir(), 'kern-tg-'));
  cpSync(join(REPO, 'tests/mock_telegram'), dir, { recursive: true });
  for (const f of readdirSync(join(dir, 'docs')).filter((name) => name.endsWith('.csv'))) {
    writeFileSync(join(dir, 'docs', f), resolveDatePlaceholders(readFileSync(join(dir, 'docs', f), 'utf8')));
  }
  return join(dir, 'server.js');
}

export async function mocks(scenarios?: JsonObject[]): Promise<Mocks> {
  const llm = await startMock('tests/mock_llm/server.js', (port, logFile) => ({
    MOCK_LLM_PORT: String(port), MOCK_LLM_LOG: logFile, MOCK_LLM_SCENARIOS: join(REPO, 'tests/mock_llm/scenarios.json') }));
  const tg = await startMock(telegramMock(), (port, logFile) => ({ N8NTEST_MOCK_TG_PORT: String(port), N8NTEST_MOCK_TG_LOG: logFile }));
  const get = async (url: string) => { const r = await fetch(url); if (!r.ok) throw new Error(`Attrappe antwortet ${r.status}`); await r.text(); };
  const m: Mocks = {
    modelUrl: llm.url, tgUrl: tg.url,
    tgCalls: (method) => readLines(tg.logFile).filter((l) => l.method !== '__start' && (!method || l.method === method)).map((l) => ({
      method: String(l.method), body: (typeof l.body === 'object' && l.body ? l.body : {}) as JsonObject,
      ...(typeof l.result_message_id === 'number' ? { messageId: l.result_message_id } : {}) })),
    modelCalls: () => readLines(llm.logFile).filter((l) => l.dialect === 'anthropic'),
    async scenarios(list) {
      const r = await fetch(`${llm.url}/__scenarios`, { method: 'POST', body: JSON.stringify(list) });
      if (r.status !== 200) throw new Error(`Szenarien abgelehnt (${r.status})`);
    },
    tgSwitch: (kind, query) => get(`${tg.url}/__${kind}?${new URLSearchParams(Object.entries(query).map(([k, v]): [string, string] => [k, String(v)]))}`),
    async tgPush(update) {
      const r = await fetch(`${tg.url}/__push`, { method: 'POST', body: JSON.stringify(update) });
      if (r.status !== 200) throw new Error(`Update abgelehnt (${r.status})`);
    },
    async stop() {
      if (current === m) current = null;
      await Promise.all([endProcess(llm.child), endProcess(tg.child)]);
    },
  };
  if (scenarios) await m.scenarios(scenarios);
  current = m;
  return m;
}

// Letzte Karte an chatId, als Text oder als Bild: Nachricht mit Knöpfen hitl:<token>:<wahl>. Der Knopf t (Text zeigen) zählt mit.
export function lastCard(calls: TgCall[], chatId: number): { token: string; choices: string[]; text: string; messageId: number } | null {
  for (const call of calls.toReversed()) {
    if (String(call.body.chat_id) !== String(chatId) || !/^send(Message|Photo)$/.test(call.method) || !call.body.reply_markup) continue;
    const raw = call.body.reply_markup;
    const markup = (typeof raw === 'string' ? JSON.parse(raw) : raw) as { inline_keyboard?: { callback_data?: string }[][] };
    const taps = (markup.inline_keyboard ?? []).flat().map((b) => /^hitl:([^:]+):([a-z])$/.exec(b.callback_data ?? '')).filter((m) => m !== null);
    if (taps.length) return { token: taps[0]![1]!, choices: taps.map((m) => m[2]!), text: String(call.body.text ?? call.body.caption ?? ''), messageId: call.messageId ?? 0 };
  }
  return null;
}

// Tipp auf einen Knopf einer Karte, ohne den Eingang.
export const tap = (k: Pick<KernUnderTest, 'tap'>, chatId: number, data: string): Promise<{ handled: boolean }> =>
  k.tap({ data, chat_id: String(chatId), chat_type: 'private', callback_id: randomBytes(6).toString('hex') });

// Beginnt einen Lauf, dessen Antwort der Dienst selbst sendet, und kommt zurück, sobald seine Zeile steht; gerechnet wird weiter.
export async function begin(k: Pick<KernUnderTest, 'runner'>, admin: Queryable, p: { agent: string; task: string; chat: number }): Promise<string> {
  const run_id = randomUUID();
  void k.runner.start({ run_id, agent: p.agent, task: p.task, chat_id: String(p.chat), deliver: 'telegram' });
  await until(() => admin.one('SELECT 1 AS x FROM agent.runs WHERE run_id = $1', [run_id]), 'Lauf angelegt');
  return run_id;
}

export async function call(k: Pick<KernUnderTest, 'url'>, method: 'GET' | 'POST', path: string, body?: JsonObject): Promise<{ status: number; body: JsonObject }> {
  const r = await fetch(`${k.url}${path}`, { method, headers: body ? { 'content-type': 'application/json' } : {}, ...(body ? { body: JSON.stringify(body) } : {}) });
  const raw = await r.text();
  return { status: r.status, body: raw ? JSON.parse(raw) as JsonObject : {} };
}

// ---- Dienst -------------------------------------------------------------------------------------------------------
export interface KernOptions { db: Db; packagesDir?: string; crons?: string[]; http?: HttpClient; log?: Log; mocks?: Mocks; ownerChatId?: number | ''; cardUrl?: string;
  // true: KERN_INGRESS=on; mit Teilen läuft der Eingang wirklich.
  ingress?: true | IngressParts;
  // KERN_APP=on mit diesem Pfad und Port.
  app?: KernConfig['app'];
  // KERN_INGRESS=off, auch wenn Teile da sind.
  ingressOff?: true;
  googleApiKey?: string;
  // Ohne Sende-Pausen: weder die Sekunde zwischen zwei Nachrichten an denselben Chat noch die vor einem neuen Versuch (telegram.test.ts).
  unpaced?: true;
  // Zugangsdaten der Pakete (manifest.credentials.*.env); ohne Angabe ist keins eingerichtet.
  secrets?: Record<string, string> }

export function kernConfig(o: KernOptions): KernConfig {
  const m = o.mocks ?? current;
  if (!m) throw new Error('kern() braucht laufende Attrappen: zuerst mocks()');
  const packageSecrets = { packageSecret: (name: string): string | undefined => o.secrets?.[name] };
  return {
    ...packageSecrets, db: dbConfig(o.db), apiKey: 'test-fake-key', modelUrl: m.modelUrl, keepAliveHours: 0, tgToken: 'test-fake-bot', tgUrl: m.tgUrl, ownerChatId: String(o.ownerChatId ?? OWNER),
    cardUrl: o.cardUrl ?? 'http://127.0.0.1:1', timeZone: TIME_ZONE, port: 0,
    packagesDir: o.packagesDir ?? FIXTURE_PACKAGES, crons: o.crons ?? [], ingress: o.ingress !== undefined && !o.ingressOff, googleApiKey: o.googleApiKey, app: o.app ?? null,
  };
}

// Jeder Aufruf baut einen eigenen Datenbank-Zugang auf (außer bei faultyDb): So lässt sich derselbe Klon anhalten und neu starten.
const started = new Set<KernUnderTest>();
// Für afterEach: Ein gescheiterter Test ließe seinen Kern sonst weiter abholen, und die Datei endete nie.
export async function stopKerns(): Promise<void> { for (const k of started) await k.stop({ waitMs: 0 }); started.clear(); }
export async function kern(o: KernOptions): Promise<KernUnderTest> {
  // Erst hier geladen: Tests einzelner Module brauchen den Zusammenbau nicht.
  const { assemble } = await import('../src/main.ts');
  const k = await assemble(kernConfig(o), { log: o.log ?? quiet, ...(o.http ? { http: o.http } : {}), ...(typeof o.ingress === 'object' ? { ingress: o.ingress } : {}), ...(wrapped.has(o.db) ? { db: o.db } : {}), ...(o.unpaced ? { tgWait: async () => {} } : {}) });
  started.add(k);
  return k;
}

// Eingang ohne Verteiler: Jeder Befehl geht mit seinem Auftrag an demo_agent, dessen Text ist die Antwort.
export const commandIngress = (tasks: Record<string, string>, agent = 'demo_agent'): IngressParts => ({
  manifests: { routed: [], attachmentFallback: null, handoffAgent: new Map(), advisors: new Map(), onboardingAgent: new Map(), nextStepOrder: [], planOrder: [], languages: [],
    commands: new Map(Object.entries(tasks).map(([name, task]) => [name, { agent, package: 'demo', task }])) },
  routes: [], sticker: async () => {},
  async finishTurn(turn, o, { runId, sender }, d) {
    await d.thinking.close(thinkingKey(turn.update_id));
    await d.tg.sendText(sender.chat_id, o.kind === 'done' ? o.output : 'ohne Antwort');
    await d.db.as('host').fn('agent.fn_finish_turn', { run_id: runId, chat_id: sender.chat_id });
  },
});
// Wie Telegram sie schickt: geschriebene Nachricht oder Tipp auf einen Knopf.
export const messageUpdate = (id: number, chatId: number, body: string): TgUpdate =>
  ({ update_id: id, message: { message_id: id, date: 1_781_160_000, chat: { id: chatId, type: 'private' }, from: { id: chatId, first_name: 'Nora' }, text: body } });
export const tapUpdate = (id: number, chatId: number, data: string): TgUpdate =>
  ({ update_id: id, callback_query: { id: `cb${id}`, data, from: { id: chatId }, message: messageUpdate(id, chatId, 'Frage').message! } });

// Der Dienst als eigener Prozess, wie ihn ein Container startet: Einstellungen nur aus der Umgebung, Ende nur über ein Signal.
export interface KernProcess { url: string; child: ChildProcess; out(): string; code: Promise<number | null>; ready(): Promise<void> }
export async function launchKern(o: KernOptions, more: Record<string, string> = {}): Promise<KernProcess> {
  const c = kernConfig(o);
  const port = await freePort();
  const env: Record<string, string> = {
    PATH: process.env.PATH!, DB_POSTGRESDB_HOST: c.db.host, DB_POSTGRESDB_PORT: String(c.db.port), DB_POSTGRESDB_DATABASE: c.db.database, DB_POSTGRESDB_USER: c.db.user, DB_POSTGRESDB_PASSWORD: 'test-fake-p',
    ANTHROPIC_API_KEY: c.apiKey, TELEGRAM_BOT_TOKEN: c.tgToken, OWNER_CHAT_ID: c.ownerChatId, KERN_MODEL_URL: c.modelUrl, TELEGRAM_API_URL: c.tgUrl, CARD_RENDERER_URL: c.cardUrl,
    CORE_RO_PASSWORD: 'test-fake-p', CONTEXT_RO_PASSWORD: 'test-fake-p', LLM_GATEWAY_KEEPALIVE_HOURS: '0', KERN_PORT: String(port), KERN_PACKAGES_DIR: c.packagesDir, ...more,
  };
  const child = spawn(process.execPath, [join(import.meta.dirname, '..', 'src', 'main.ts')], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  let out = '';
  child.stdout.on('data', (d) => { out += d; });
  child.stderr.on('data', (d) => { out += d; });
  return {
    url: `http://127.0.0.1:${port}`, child, out: () => out,
    code: new Promise((resolve) => { child.once('exit', resolve); }),
    ready: async () => { await until(() => { if (child.exitCode !== null) throw new Error(`Dienst endete mit ${child.exitCode}: ${out}`); return out.includes('"kern_ready"'); }, 'Dienst bereit', 20_000).catch((err: Error) => { throw new Error(`${err.message}; Ausgabe: ${out || 'keine'}`); }); },
  };
}
