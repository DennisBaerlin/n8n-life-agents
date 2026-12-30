// Zusammenbau und Start des Kerns. assemble ist die einzige Stelle, die Module verbindet; die Tests benutzen dieselbe.
import { readdir, readFile } from 'node:fs/promises';
import { join } from 'node:path';
import pg from 'pg';
import { sendHandoffPicture } from '../../../packages/core/kern/lib/send_lists.ts';
import { contextFor, makeRunner } from './agent.ts';
import type { Runner } from './agent.ts';
import { makeApp } from './app.ts';
import { textAccess } from './card_text.ts';
import { loadConfig } from './config.ts';
import type { KernConfig } from './config.ts';
import { makeDb } from './db.ts';
import type { DbConfig } from './db.ts';
import { makeErrorNotifier } from './error_notify.ts';
import type { Alert } from './error_notify.ts';
import { makeHttp } from './http.ts';
import { untilAborted } from './job.ts';
import type { JobKey } from './job.ts';
import { coreRoutes } from './ingress/callbacks/routes.ts';
import { finishTurn, stickerSender } from './ingress/deliver.ts';
import { sendDuePrompt } from './ingress/due_prompt.ts';
import { sendReady } from './ready.ts';
import { makeIngress } from './ingress/ingress.ts';
import type { Ingress, IngressParts } from './ingress/ingress.ts';
import { manifestView } from './ingress/manifest_view.ts';
import { rolloutNext } from './ingress/menus/rollout.ts';
import { routerAgent } from './ingress/router.ts';
import { loadRegistry, specialistNames, withoutTools } from './loader.ts';
import { codeOf, makeLog } from './log.ts';
import { makeModel } from './model.ts';
import { makeParking } from './park.ts';
import { sendPictures } from './pictures.ts';
import type { PictureDeps } from './pictures.ts';
import { quietByClock } from './cron_expr.ts';
import { isEnabled, makeScheduler } from './scheduler.ts';
import { secretsFor } from './secrets.ts';
import { makeServer } from './server.ts';
import { makeServices } from './services.ts';
import { handleTap } from './tap.ts';
import { makeTapped } from './tapped.ts';
import { makeTelegram, makeUpdateSource, unaskedOnly } from './telegram.ts';
import { makeTelegramFiles } from './telegram_file.ts';
import { KernError } from './types.ts';
import type { CronContext, Db, DbRole, DefinitionProblem, HttpClient, Log, PackageName, Queryable, Registry, SendPictures, TelegramOut, ToolKey } from './types.ts';
import { makeUncollected } from './uncollected.ts';
import { makeToolRunner } from './write_tool.ts';

export interface KernUnderTest {
  url: string; config: KernConfig; registry: Registry; db: Db; runner: Runner;
  parking: ReturnType<typeof makeParking>; scheduler: ReturnType<typeof makeScheduler>;
  // Derselbe Weg wie SIGTERM.
  stop(o?: { waitMs?: number }): Promise<void>;
  // Wie ein Absturz: kein Aufräumen, ab sofort geht nichts mehr an Datenbank, Modell oder Telegram.
  kill(): Promise<void>;
  // Erfüllt sich nur, wenn ein zweiter Kern die Sperre übernommen hat.
  lockLost: Promise<void>;
}

// So lange wie n8n vor einem Update (UPGRADE_DRAIN_SECS in lib/upgrade_guard.sh). stop_grace_period in compose.yml muss länger sein.
export const STOP_WAIT_MS = 120_000;
// Danach für Nachrichten, die noch unterwegs sind. Abgebrochene Läufe und begonnene Schreibvorgänge wartet runner.stop ab.
export const ABORT_WAIT_MS = 5_000;
const FINISH_RIGHT = 'core.fn_run_write_finished(jsonb)';

// ---- Nur ein Kern je Datenbank ------------------------------------------------------------------------------------
// Die Sperre hängt an einer eigenen Verbindung. Reißt sie ab, ist die Sperre frei; ensure holt sie zurück.
async function holdLock(cfg: DbConfig, log: Log) {
  let client: pg.Client | null = null;
  async function take(): Promise<boolean> {
    const c = new pg.Client({ host: cfg.host, port: cfg.port, database: cfg.database, user: cfg.user, password: cfg.password, application_name: 'kern_lock', keepAlive: true, connectionTimeoutMillis: 10_000 });
    c.on('error', () => { if (client === c) client = null; log('db_error', { where: 'lock', code: 'db_unreachable' }); });
    try {
      await c.connect();
      const { rows } = await c.query<{ held: boolean }>(`SELECT pg_try_advisory_lock(hashtext('lifeagents.kern')) AS held`);
      if (rows[0]?.held) { client = c; return true; }
    } catch (cause) {
      await c.end().catch(() => {});
      throw new KernError('db', 'db_unreachable', { cause });
    }
    await c.end();
    return false;
  }
  if (!(await take())) throw new KernError('config', 'already_running');
  return {
    ensure: async (): Promise<boolean> => client !== null || take(),
    release: async (): Promise<void> => { const c = client; client = null; await c?.end().catch(() => {}); },
  };
}

// ---- Abreißbare Verbindungen --------------------------------------------------------------------------------------
// Nach kill darf weder ein neuer Aufruf hinaus noch ein altes Ergebnis zurück, sonst liefe der „abgestürzte“ Kern im Test weiter.
function severable(isDead: () => boolean) {
  const live = async <T>(work: () => Promise<T>): Promise<T> => {
    if (isDead()) throw new KernError('run', 'stopped');
    const value = await work();
    if (isDead()) throw new KernError('run', 'stopped');
    return value;
  };
  const queryable = (q: Queryable): Queryable => ({
    many: (sql, params) => live(() => q.many(sql, params)),
    one: (sql, params) => live(() => q.one(sql, params)),
    fn: (name, params) => live(() => q.fn(name, params)),
  });
  return {
    db: (db: Db): Db => ({
      as: (role) => queryable(db.as(role)),
      tx: (role, work) => live(() => db.tx(role, (q) => work(queryable(q)))),
      freeSql: (role, sql, opts) => live(() => db.freeSql(role, sql, opts)),
      hasRole: (role) => db.hasRole(role), ping: () => live(() => db.ping()), close: () => db.close(),
    }),
    // Für Schnittstellen, deren Methoden alle ein Promise liefern.
    all: <T extends object>(target: T): T => new Proxy(target, {
      get(obj, key) {
        const value: unknown = Reflect.get(obj, key);
        return typeof value === 'function' ? (...args: unknown[]) => live(() => Reflect.apply(value, obj, args) as Promise<unknown>) : value;
      },
    }),
  };
}

type Installed = ReadonlySet<PackageName>;

// Werkzeuge, deren Karte oder Schreibvorgang an einem fehlenden Zugang oder Recht scheiterte: Der Nutzer erführe es erst nach seiner Bitte.
// Die Rollen eines nicht installierten Pakets gibt es nicht; seine Werkzeuge lehnt core.fn_resolve_service bei jedem Aufruf ab.
async function brokenTools(registry: Registry, db: Db, installed: Installed): Promise<Map<ToolKey, string>> {
  const broken = new Map<ToolKey, string>();
  const byRole = new Map<string, string | null>();
  for (const tool of registry.tools.values()) {
    if (tool.def.kind === 'read' || tool.def.kind === 'send_now' || !installed.has(tool.package)) continue;
    // Die Texte jeder Karte liest park.ts unter core_ro.
    if (tool.def.kind !== 'action' && !db.hasRole('core_ro')) { broken.set(tool.key, 'card_role_login_missing'); continue; }
    // Den Abschluss eines gesendeten Inhalts schreibt der Haupt-Zugang.
    if (tool.def.kind === 'send' || tool.def.write.role === 'host') continue;
    const { role } = tool.def.write;
    if (!byRole.has(role)) {
      let problem: string | null = null;
      if (!db.hasRole(role)) problem = 'role_login_missing';
      else {
        const row = await db.as('host').one<{ may: boolean }>(
          'SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = $1 AND has_function_privilege(rolname, $2, \'EXECUTE\')) AS may', [role, FINISH_RIGHT]);
        if (row?.may !== true) problem = 'role_may_not_finish_write';
      }
      byRole.set(role, problem);
    }
    const problem = byRole.get(role);
    if (problem) broken.set(tool.key, problem);
  }
  return broken;
}

// Ohne eigene Anmeldung scheitert ein solches Lese-Werkzeug bei jedem Aufruf. Es bleibt trotzdem da: Sein Agent kann auch ohne.
function readsWithoutLogin(registry: Registry, db: Db, installed: Installed): DefinitionProblem[] {
  return [...registry.tools.values()].flatMap(({ key, package: pkg, def }) => (def.kind === 'read' && def.role && installed.has(pkg) && !db.hasRole(def.role) ? [{ where: key, problem: 'role_login_missing' }] : []));
}

// Agenten der Pakete, die es im Baum gibt, hier aber nicht installiert sind.
async function agentsElsewhere(packagesDir: string, installed: Installed): Promise<Set<string>> {
  const names = new Set<string>();
  for (const pkg of (await readdir(packagesDir)).filter((name) => !installed.has(name))) {
    try {
      const manifest = JSON.parse(await readFile(join(packagesDir, pkg, 'manifest.json'), 'utf8')) as { provides?: { agents?: { name: string }[] } };
      for (const agent of manifest.provides?.agents ?? []) names.add(agent.name);
    } catch { /* unlesbar: meldet loadRegistry */ }
  }
  return names;
}

// Ein Tippfehler in KERN_AGENTS oder KERN_CRONS schaltete sonst still nichts ein. KERN_AGENTS ist auf jedem Gerät gleich, KERN_CRONS grenzt
// schon KERN_CRONS_READY auf die installierten Pakete ein.
async function unknownNames(config: KernConfig, registry: Registry, installed: Installed): Promise<DefinitionProblem[]> {
  const check = (where: string, names: '*' | readonly string[], known: { has(name: string): boolean }): DefinitionProblem[] =>
    (names === '*' ? [] : names.filter((n) => !known.has(n)).map((n) => ({ where, problem: `not_loaded: ${n}` })));
  const agents = new Set([...registry.agents.keys(), ...await agentsElsewhere(config.packagesDir, installed)]);
  return [...check('KERN_AGENTS', config.agents, agents), ...check('KERN_CRONS', config.crons, registry.crons)];
}

// overrides.ingress: Tests bringen eigene Teile mit; dann baut der Dienst keinen Verteiler. tgWait: Sende-Pausen, nur Tests.
export async function assemble(config: KernConfig, overrides: { db?: Db; http?: HttpClient; log?: Log; ingress?: IngressParts; tgWait?: (ms: number) => Promise<unknown> } = {}): Promise<KernUnderTest> {
  const log = overrides.log ?? makeLog();
  let dead = false;
  let stopping = false;
  const cut = severable(() => dead);
  const ownDb = overrides.db ? null : makeDb(config.db, log);
  const db = cut.db(overrides.db ?? ownDb!);
  let lock: Awaited<ReturnType<typeof holdLock>> | null = null;
  const undo: (() => Promise<unknown>)[] = [];
  try {
    await db.ping();
    lock = await holdLock(config.db, log);

    // Was neben dem Runner läuft (Tipps, Weckrufe, Durchgänge) und beim Stopp noch fertig werden soll.
    const background = new Set<Promise<unknown>>();
    const track = <T>(p: Promise<T>): Promise<T> => {
      background.add(p);
      const done = (): void => { background.delete(p); };
      p.then(done, done);
      return p;
    };

    const bot = { baseUrl: config.tgUrl, token: config.tgToken };
    const quiet = async (): Promise<boolean> => {
      try { return (await db.as('host').one<{ ok: boolean }>('SELECT core.fn_in_reminder_window() AS ok'))?.ok !== true; } catch { return quietByClock(Date.now(), config.timeZone); }
    };
    const tg = cut.all(makeTelegram(bot, { log, quiet, ...(overrides.tgWait ? { wait: overrides.tgWait } : {}) }));
    const unasked = unaskedOnly(tg);
    const files = cut.all(makeTelegramFiles(bot, { log }));
    const notify = makeErrorNotifier({ db, tg: unasked, log, ownerChatId: config.ownerChatId, timeZone: config.timeZone });
    const alert: Alert = async (where, err, runId) => { if (!dead) await track(notify(where, err, runId)); };
    const http = overrides.http ?? makeHttp({ allow: [config.cardUrl] }, { log });
    const rawModel = makeModel({ baseUrl: config.modelUrl, apiKey: config.apiKey, keepAliveHours: config.keepAliveHours }, { db, log });
    const model = cut.all(rawModel);
    undo.push(() => rawModel.close());

    // 'installing' fehlt: Ein abgebrochener Einbau hat seine Rollen und Einstellungen vielleicht noch nicht.
    const rows = await db.as('host').many<{ package: string }>("SELECT package FROM core.package_registry WHERE status IN ('active', 'inactive')");
    const installed: Installed = new Set(rows.map((r) => r.package));
    const view = config.ingress && !overrides.ingress ? manifestView({ packagesDir: config.packagesDir, installed }) : null;
    let registry = await loadRegistry({ packagesDir: config.packagesDir, installed, log, ...(view ? { built: [{ package: 'core', audience: 'all', def: routerAgent(view) }] } : {}) });
    registry = withoutTools(registry, await brokenTools(registry, db, installed), log);
    // Fehlt ein Agent, holt der Kern auch eingeschaltet nichts ab: Eine abgeholte Nachricht für ihn wäre weg, ohne dass jemand antwortet.
    const missing = view ? ['orchestrator', ...view.routed.map((a) => a.name)].filter((name) => !registry.agents.has(name)) : [];
    if (missing.length) registry = { ...registry, agents: new Map([...registry.agents].filter(([name]) => name !== 'orchestrator')) };
    const early = missing.length ? [{ where: 'KERN_INGRESS', problem: `ingress_agents_missing: ${missing.join(', ')}` }] : [];
    const hints = [...readsWithoutLogin(registry, db, installed), ...await unknownNames(config, registry, installed), ...early];
    for (const { where, problem } of hints) log('definition_problem', { where, problem });
    registry = { ...registry, problems: [...registry.problems, ...hints] };

    let port = config.port;
    const services = makeServices({ registry, db, log });
    const secrets = secretsFor(registry, config.packageSecret);
    const tools = makeToolRunner({ registry, db, log, alert, secrets });
    const picturesOver = (d: Pick<PictureDeps, 'db' | 'tg'>): SendPictures => (order) => sendPictures({ ...d, http, log, painterUrl: config.cardUrl }, order);
    const reach = { registry, db, model, http, files, secrets, tg, pictures: (to: TelegramOut) => picturesOver({ db, tg: to }), log };
    const parking = makeParking({
      db, log, tg, http, ownerChatId: config.ownerChatId, painterUrl: config.cardUrl, tools, alert,
      wakeUrl: (runId) => `http://127.0.0.1:${port}/hitl/wake?run=${runId}`,
      runner: () => runner,
      context: (frame, sender) => contextFor(reach, frame, sender, new AbortController().signal),
    });
    const specialists = await specialistNames(config.packagesDir);
    const sending = { db, tg, log, ...textAccess(db.as('host')) };
    const parts: IngressParts | undefined = !config.ingress || missing.length ? undefined : overrides.ingress ?? { manifests: view!, routes: coreRoutes({ ...sending, model }), sticker: stickerSender({ tg, log }), finishTurn };
    let ingress: Ingress | null = null;
    const runner = makeRunner({ ...reach, services, alert, specialists, runTool: tools.runTool, parkAndSend: parking.parkAndSend, settleLater: parking.settleLater,
      ...(parts ? { finishTurn: (turn, o, x) => ingress!.finishTurn(turn, o, x) } : {}) });

    function cronContext(cron: JobKey, runId: string, dueAt: Date, signal: AbortSignal): CronContext {
      let writes = 0;
      // Zwischen zwei Bildern kann die Zeitgrenze kommen: Auch hier geht danach nichts mehr hinaus.
      const own = { db: { as: (role: DbRole) => untilAborted(db.as(role), signal) }, tg: untilAborted(unasked, signal) };
      const sender = { ...sending, ...own };
      return {
        runId, key: cron.key, package: cron.package, dueAt, ownerChatId: config.ownerChatId, db: { as: (role) => db.as(role) }, http, model, tg: unasked, log, signal,
        secret: secrets(cron.package), ...textAccess(db.as('host')), pictures: picturesOver(own),
        duePrompt: (chatId, kind = 'notice') => sendDuePrompt(chatId, { replied: false, runStartedAt: '', sendNext: kind, agent: '' }, { ...own, http, log, painterUrl: config.cardUrl }),
        // telegram_error steht schon im Protokoll.
        sendReady: (chatId, m) => sendReady(chatId, m, { ...own, http, log, painterUrl: config.cardUrl }).then(() => true, () => false),
        rolloutNext: (chatId, agent) => rolloutNext({ ...sender, handoffPicture: (p) => sendHandoffPicture(p, { ...sender, pictures: picturesOver(own) }) },
          { chatId, footerKey: 'core.morning.footer', skip: false, agent, runStartedAt: '' }),
        async write(call, params) {
          if (call.role !== 'host' && call.role !== `${cron.package}_rw`) throw new KernError('definition', 'write_role_of_other_package');
          try {
            return await tools.write({ runId, ref: `w${++writes}`, name: cron.key, call, params, quiet: true });
          } catch (err) {
            if (err instanceof KernError && err.code === 'write_unknown') parking.settleLater(runId);
            throw err;
          }
        },
      };
    }

    let reportLost: () => void = () => {};
    const lockLost = new Promise<void>((resolve) => { reportLost = resolve; });
    const held = lock;
    let uncollected: ReturnType<typeof makeUncollected> | null = null;
    const scheduler = makeScheduler({
      registry, db, log, enabled: config.crons, context: cronContext, alert, timeZone: config.timeZone,
      sweep: async () => {
        if (!(await held.ensure())) { reportLost(); return 0; }
        if (stopping) return 0;
        // Nebenher: parking.sweep kann viele Sekunden dauern.
        if (uncollected) void track(uncollected.send());
        return track(parking.sweep());
      },
    });
    // Nur eingeschaltete Zeitpläne: Ein Schlüssel beginnt an dem Tag, an dem der Kern ihn übernimmt.
    const keys = [...registry.crons.keys()].filter((key) => isEnabled(config.crons, key));
    // Beim Stopp wird ein Tipp noch vermerkt, aber nicht mehr fortgesetzt: Den Lauf findet der nächste Start.
    const wake = async (ref: { token?: string; run_id?: string }): Promise<void> => { if (!stopping) await track(parking.wake(ref)); };
    const tapped = makeTapped({ registry, services, db, tg, log, alert, http, painterUrl: config.cardUrl, context: cronContext });
    const halt = new AbortController();
    if (parts) {
      ingress = makeIngress({
        db, tg, log, alert, services, texts: sending.texts, runner, registry, ownerChatId: config.ownerChatId, wake, http, painterUrl: config.cardUrl, files,
        runTapped: tapped.runTapped,
        googleApiKey: config.googleApiKey, source: cut.all(makeUpdateSource(bot)),
        handoffPicture: (p) => sendHandoffPicture(p, { ...sending, tg: unasked, pictures: picturesOver({ db, tg: unasked }) }),
      }, parts);
    }
    const app = config.app && makeApp({ ...config.app, pageDir: join(config.packagesDir, 'core', 'build', 'app'), db, log, alert, sender: { db, tg, http, log, painterUrl: config.cardUrl } });
    const server = makeServer({
      registry, db, log, secret: config.secret, agents: config.agents, alert,
      open: (req) => runner.open(req), cronKeys: keys.map((key) => ({ key, enable_key: registry.crons.get(key)!.def.enableKey })), lastTickAt: scheduler.lastTickAt,
      ingress: () => ingress?.status() ?? { on: false, last_ok_at: null, failures: 0, blocked: null, ...(missing.length ? { agents_missing: missing } : {}) }, app: () => app && { listening: app.listening() }, wake, service: (p) => track(tapped.runService(p, halt.signal)), tap: (p) => track(handleTap(p, { db, tg, log, wake })), stopping: () => stopping,
    });

    type Lost = { messages: { chat_id: string; text: string }[] };
    const recovered = await db.as('host').fn<Lost & { failed: number }>('agent.fn_run_recover', {});
    // Danach: Sie entscheidet nach dem Ende der Läufe, was noch einmal bearbeitet wird.
    const unanswered = await db.as('host').fn<Lost & { chats: string[]; taps: number[] }>('agent.fn_recover_updates', {});
    const lost = [...recovered.messages, ...unanswered.messages];
    if (recovered.failed || lost.length) log('run_recovered', { failed: recovered.failed, messages: lost.length });
    for (const m of lost) {
      try { await tg.sendText(m.chat_id, m.text); } catch (err) {
        log('telegram_error', { where: 'recover', code: codeOf(err) });
        void alert('kern recover', err);
      }
    }
    if (keys.length) await db.as('host').fn('core.fn_schedule_sync', { keys });
    // So lange nach dem Start bleibt eine nicht abgeholte Antwort liegen: n8n fragt nach einem Neustart des Kerns noch danach.
    const wait = await db.as('host').one<{ s: number }>("SELECT core.fn_config_require('core', 'runtime', 'uncollected_after_s')::int AS s");

    port = await server.listen(config.port, config.host);
    undo.push(() => server.close(0));
    if (app) undo.push(() => app.close(0));
    await app?.start();
    if (registry.problems.length) void alert('kern start', new KernError('definition', 'definition_problem'));
    log('kern_ready', { port, agents: registry.agents.size, tools: registry.tools.size, crons: keys.length, problems: registry.problems.length });
    uncollected = makeUncollected({
      db, tg, log, alert, specialists, notBefore: Date.now() + wait!.s * 1000,
      text: async (key, lang) => (await db.as('host').one<{ t: string }>('SELECT core.fn_ui_text($1, $2) AS t', [key, lang]))?.t ?? '',
    });
    await ingress?.start(unanswered);

    let ending: Promise<void> | null = null;
    async function shutDown(waitMs: number): Promise<void> {
      stopping = true;
      log('kern_stop', { background: background.size });
      const until = Date.now() + waitMs;
      const crons = scheduler.stop({ waitMs });
      // Zuerst der Eingang: Was er begonnen hat, startet vielleicht gleich noch einen Lauf.
      await ingress?.stop(waitMs);
      await runner.stop(Math.max(0, until - Date.now()));
      await crons;
      // Ein Tipp oder Durchgang kann danach noch einen Lauf beginnen. Nach der Frist wird auch der abgebrochen.
      while (background.size && Date.now() < until + ABORT_WAIT_MS) {
        if (Date.now() >= until) {
          halt.abort(new KernError('run', 'stopped'));
          await runner.stop(0);
        }
        await Promise.race([Promise.allSettled([...background]), new Promise((r) => { setTimeout(r, 50); })]);
      }
      await server.close();
      // Zuletzt, aber vor der Datenbank: So fehlt die Übersicht nicht, solange Antworten auslaufen.
      await app?.close(1_000, Math.max(ABORT_WAIT_MS, until + ABORT_WAIT_MS - Date.now()));
      await rawModel.close();
      await held.release();
      await ownDb?.close();
    }

    return {
      url: `http://127.0.0.1:${port}`, config, registry, db, runner, parking, scheduler, lockLost,
      stop: (o = {}) => (ending ??= shutDown(o.waitMs ?? STOP_WAIT_MS)),
      kill: () => (ending ??= (async () => {
        dead = stopping = true;
        halt.abort(new KernError('run', 'stopped'));
        void scheduler.stop({ waitMs: 0 });
        void ingress?.stop(0);
        void runner.stop(0);
        await Promise.all([server.close(0), app?.close(0)]);
        void rawModel.close().catch(() => {});
        await held.release();
        void ownDb?.close();
      })()),
    };
  } catch (err) {
    for (const step of undo.reverse()) await step().catch(() => {});
    await lock?.release();
    await ownDb?.close();
    throw err;
  }
}

async function main(): Promise<void> {
  const log = makeLog();
  log('kern_start', { node: process.version });
  let kern: KernUnderTest;
  try {
    kern = await assemble(loadConfig(process.env), { log });
  } catch (err) {
    log('kern_config_error', { code: codeOf(err) });
    process.exit(1);
  }
  // Ein vergessenes Promise in einem Paket soll nicht die Läufe aller anderen abbrechen.
  process.on('unhandledRejection', (err) => { log('run_failed', { where: 'unhandled', code: codeOf(err) }); });
  let signalled = false;
  const end = (code: number): void => {
    if (signalled) return;
    signalled = true;
    kern.stop().then(() => process.exit(code), (err) => { log('kern_stop', { code: codeOf(err) }); process.exit(1); });
  };
  process.on('SIGTERM', () => end(0));
  process.on('SIGINT', () => end(0));
  void kern.lockLost.then(() => { log('kern_config_error', { code: 'already_running' }); end(1); });
  kern.scheduler.start();
}

if (import.meta.main) await main();
