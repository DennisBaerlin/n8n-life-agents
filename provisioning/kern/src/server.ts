// HTTP-Rand des Kerns, nur auf Loopback. Loopback allein schützt nicht: Alle Container des Verbunds teilen sich 127.0.0.1. Darum
// verlangt jeder Weg, der etwas startet oder Inhalte zeigt, das Geheimnis. /hitl/wake kommt ohne aus, weil ihr Aufrufer nur die Adresse aus der
// Datenbank kennt; der Weckruf trägt keine Entscheidung und antwortet immer gleich.
import { createHash, timingSafeEqual } from 'node:crypto';
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import { setTimeout as sleep } from 'node:timers/promises';
import type { PollStatus } from './ingress/types.ts';
import { isPlainObject } from './check_input.ts';
import { isEnabled } from './scheduler.ts';
import { codeOf } from './log.ts';
import type { Db, Json, JsonObject, Log, Opened, Registry, RunRequest } from './types.ts';

export interface ServerDeps {
  registry: Registry; db: Db; log: Log; secret: string; agents: '*' | readonly string[];
  open(req: RunRequest & { run_id: string }): Promise<Opened>;
  wake(ref: { run_id: string }): Promise<void>;
  service(p: { run_id: string; service: string; args: JsonObject; chat_id: string }): Promise<JsonObject>;
  tap(p: { data: string; chat_id: string; chat_type: string; callback_id?: string }): Promise<{ handled: boolean }>;
  stopping(): boolean;
  // Eingeschaltete Zeitpläne und der Beginn des letzten Durchgangs, für /health. enable_key = Name des Schalters in cron_enable, null = keiner;
  // core.fn_kern_status nimmt die Liste unverändert.
  cronKeys: readonly { key: string; enable_key: string | null }[]; lastTickAt(): Date | null;
  // Stand des Abholens bei Telegram, für /health.
  ingress(): PollStatus;
  // Ob die Übersicht ausgeliefert wird; null = nicht eingeschaltet. Fehlt sie, bleibt der Zustand gut: Der Chat geht.
  app(): { listening: boolean } | null;
  alert(where: string, err: unknown): Promise<void>;
}
export interface KernServer {
  // Port 0 vergibt das Betriebssystem; Rückgabe ist der echte.
  listen(port: number, host: string): Promise<number>;
  // Laufende Antworten gehen noch raus, höchstens graceMs lang.
  close(graceMs?: number): Promise<void>;
}

const MAX_BODY = 256 * 1024;
const COLLECT_MAX_S = 25;
const COLLECT_STEP_MS = 500;
const STALLED_MS = 180_000;
const CHAT_ID = /^([0-9]{1,18}|test_[A-Za-z0-9_-]{1,60})$/;
const RUN_ID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

// Ins Protokoll und in die Meldung kommt nur einer dieser Wege, nie die Adresse: Sie ist fremder Text.
const WAYS = /^\/(?:runs|services|telegram\/callback|hitl\/wake|health)(?=\?|$)/;
const RUN_WAY = /^\/runs\/[^/?]+(\/collect)?(?=\?|$)/;
const wayOf = (url = ''): string => {
  const run = RUN_WAY.exec(url);
  return run ? `/runs/<id>${run[1] ?? ''}` : WAYS.exec(url)?.[0] ?? 'unknown';
};

type Fields = Record<string, unknown>;
interface Answer { status: number; body?: Json }
const STOPPING: Answer = { status: 503, body: { ok: false, error: 'stopping' } };
// Liest niemand mehr; irgendein Ende braucht die Anfrage.
const GONE: Answer = { status: 408 };
class BadRequest extends Error {
  readonly answer: Answer;
  constructor(status: number, error: string) { super(error); this.answer = { status, body: { ok: false, error } }; }
}
const chatIdOf = ({ chat_id }: Fields): string => {
  const id = typeof chat_id === 'number' ? String(chat_id) : chat_id;
  if (typeof id !== 'string' || !CHAT_ID.test(id)) throw new BadRequest(400, 'invalid_chat_id');
  return id;
};
const asFields = (v: unknown): Fields => (typeof v === 'object' && v !== null && !Array.isArray(v) ? v as Fields : {});

export function makeServer(deps: ServerDeps): KernServer {
  const { db, log, registry } = deps;
  const digest = (s: string): Buffer => createHash('sha256').update(s).digest();
  const secret = digest(deps.secret);
  let hosts = new Set<string>();
  const startedAt = Date.now();

  const knowsSecret = (req: http.IncomingMessage): boolean => {
    const given = req.headers['x-kern-secret'];
    return typeof given === 'string' && timingSafeEqual(digest(given), secret);
  };

  async function readBody(req: http.IncomingMessage): Promise<Fields> {
    if (Number(req.headers['content-length'] ?? 0) > MAX_BODY) throw new BadRequest(413, 'body_too_large');
    const chunks: Buffer[] = [];
    let size = 0;
    for await (const chunk of req as AsyncIterable<Buffer>) {
      size += chunk.length;
      if (size > MAX_BODY) throw new BadRequest(413, 'body_too_large');
      chunks.push(chunk);
    }
    try { return asFields(JSON.parse(Buffer.concat(chunks).toString('utf8'))); } catch { throw new BadRequest(400, 'invalid_json'); }
  }

  async function health(): Promise<Answer> {
    const tick = deps.lastTickAt();
    const app = deps.app();
    const counts = {
      agents: registry.agents.size, tools: registry.tools.size, crons: registry.crons.size, problems: registry.problems.length,
      cron_keys: [...deps.cronKeys], last_tick_at: tick?.toISOString() ?? null, ingress: { ...deps.ingress() }, ...(app ? { app } : {}),
    };
    try {
      const row = await db.as('host').one<{ n: number }>(`SELECT count(*)::int AS n FROM agent.runs WHERE state = 'waiting'`);
      const waiting = row?.n ?? 0;
      if (Date.now() - (tick?.getTime() ?? startedAt) > STALLED_MS) return { status: 503, body: { ok: false, error: 'scheduler_stalled', ...counts, waiting } };
      return { status: 200, body: { ok: true, ...counts, waiting } };
    } catch (err) {
      return { status: 503, body: { ok: false, error: codeOf(err), ...counts } };
    }
  }

  // Antwortet, sobald die Lauf-Zeile steht. Das Ergebnis holt der Aufrufer über collect ab.
  async function startAgent(req: http.IncomingMessage): Promise<Answer> {
    const body = await readBody(req);
    if (deps.stopping()) return STOPPING;
    const { run_id, agent, task, deliver = 'poll' } = body;
    if (typeof agent !== 'string' || !registry.agents.has(agent) || !isEnabled(deps.agents, agent)) return { status: 404, body: { ok: false, error: 'unknown_agent' } };
    if (typeof run_id !== 'string' || !RUN_ID.test(run_id)) throw new BadRequest(400, 'invalid_run_id');
    if (typeof task !== 'string' || !task.trim()) throw new BadRequest(400, 'invalid_task');
    const chatId = chatIdOf(body);
    if (deliver !== 'telegram' && deliver !== 'poll') throw new BadRequest(400, 'invalid_deliver');
    // Der Aufrufer hat schon aufgegeben: Er fragte nie nach dem Ergebnis.
    if (req.socket.destroyed) return GONE;
    // Nur diese fünf Angaben gehen weiter. Rolle, Person und Tiefe bestimmt die Datenbank.
    const r = await deps.open({ run_id, agent, task, chat_id: chatId, deliver });
    if (r.ok) return { status: 202, body: { ok: true, run_id: r.run_id } };
    return { status: r.error === 'unknown_agent' ? 404 : r.error === 'run_id_conflict' ? 409 : 500, body: { ok: false, error: r.error } };
  }

  async function collect(req: http.IncomingMessage, runId: string, waitS: number): Promise<Answer> {
    const until = Date.now() + waitS * 1000;
    for (;;) {
      // Vor jeder Abfrage: Die Datenbank vermerkt eine fertige Antwort als abgeholt, auch wenn sie niemand mehr bekommt.
      if (req.socket.destroyed) return GONE;
      const r = await db.as('host').fn<{ ok: boolean; final?: boolean; [key: string]: Json | undefined }>('agent.fn_run_collect', { run_id: runId });
      if (!r.ok) return { status: 404, body: r as Json };
      if (r.final) return { status: 200, body: r as Json };
      if (deps.stopping()) return STOPPING;
      const left = until - Date.now();
      if (left <= 0) return { status: 200, body: r as Json };
      await sleep(Math.min(COLLECT_STEP_MS, left));
    }
  }

  // Ein Dienst hinter einem Knopf. Die Antwort wartet auf sein Ende: So sendet nur der Aufrufer, und niemand bekommt zwei Antworten oder keine.
  async function runService(req: http.IncomingMessage): Promise<Answer> {
    const body = await readBody(req);
    if (deps.stopping()) return STOPPING;
    const { run_id, service, args } = body;
    if (typeof run_id !== 'string' || !RUN_ID.test(run_id)) throw new BadRequest(400, 'invalid_run_id');
    if (typeof service !== 'string') throw new BadRequest(400, 'invalid_service');
    if (!isPlainObject(args)) throw new BadRequest(400, 'invalid_args');
    const chat_id = chatIdOf(body);
    if (req.socket.destroyed) return GONE;
    try { return { status: 200, body: await deps.service({ run_id, service, args, chat_id }) }; } catch (err) {
      if (codeOf(err) === 'stopped') return STOPPING;
      throw err;
    }
  }

  async function callback(body: Fields): Promise<Answer> {
    const chat = asFields(asFields(body.message).chat);
    const { data, id } = body;
    if (typeof data !== 'string' || !data.startsWith('hitl:') || !['string', 'number'].includes(typeof chat.id)) return { status: 200, body: { handled: false } };
    const { handled } = await deps.tap({ data, chat_id: String(chat.id), chat_type: String(chat.type ?? ''), callback_id: typeof id === 'string' ? id : undefined });
    return { status: 200, body: { handled } };
  }

  async function route(req: http.IncomingMessage): Promise<Answer> {
    // Eine Webseite im Browser auf demselben Rechner schickt Origin; ein umgebogener Name (DNS-Rebinding) steht im Host.
    if (req.headers.origin !== undefined || !hosts.has((req.headers.host ?? '').toLowerCase())) return { status: 403, body: { ok: false, error: 'forbidden' } };
    // „//“ und „//[x“ lassen sich nicht lesen und dürfen vor dem Geheimnis keinen Alarm auslösen.
    const url = URL.parse(req.url ?? '/', 'http://kern');
    if (!url) return { status: 404, body: { ok: false, error: 'not_found' } };
    const way = `${req.method} ${url.pathname}`;
    if (way === 'GET /health') return health();
    if (way === 'POST /hitl/wake') {
      const run_id = url.searchParams.get('run') ?? '';
      if (RUN_ID.test(run_id) && !deps.stopping()) deps.wake({ run_id }).catch((err) => { log('run_failed', { where: 'wake', run_id, code: codeOf(err) }); });
      return { status: 202, body: { ok: true } };
    }
    const [, runId, collecting] = /^\/runs\/([^/]+)(\/collect)?$/.exec(url.pathname) ?? [];
    const known = runId === undefined ? ['POST /runs', 'POST /services', 'POST /telegram/callback'].includes(way) : req.method === (collecting ? 'POST' : 'GET');
    if (!known) return { status: 404, body: { ok: false, error: 'not_found' } };
    if (!knowsSecret(req)) return { status: 401 };
    if (runId !== undefined) {
      if (!RUN_ID.test(runId)) return { status: 404, body: { ok: false, reason: 'not_found' } };
      if (collecting) return collect(req, runId, Math.min(COLLECT_MAX_S, Math.max(0, Number(url.searchParams.get('wait')) || 0)));
      const r = await db.as('host').fn<{ ok: boolean; [key: string]: Json }>('agent.fn_run_get', { run_id: runId });
      return { status: r.ok ? 200 : 404, body: r };
    }
    if (way === 'POST /services') return runService(req);
    return way === 'POST /runs' ? startAgent(req) : callback(await readBody(req));
  }

  const server = http.createServer((req, res) => {
    const answer = ({ status, body }: Answer): void => {
      // Ungelesener Inhalt (401, 413) darf nicht als nächste Anfrage derselben Verbindung gelten.
      if (!req.complete) res.setHeader('connection', 'close');
      const text = body === undefined ? '' : JSON.stringify(body);
      res.writeHead(status, body === undefined ? { 'content-length': 0 } : { 'content-type': 'application/json; charset=utf-8', 'content-length': Buffer.byteLength(text) });
      res.end(text);
    };
    route(req).then(answer, (err) => {
      if (err instanceof BadRequest) { answer(err.answer); return; }
      // Ein gescheiterter Lauf kommt als Ergebnis zurück und ist schon gemeldet. Hier landet nur, was keinen Lauf hat.
      const path = wayOf(req.url);
      const code = codeOf(err);
      log('run_failed', { where: 'server', path, code });
      answer({ status: 500, body: { ok: false, error: code } });
      void deps.alert(`kern ${path}`, err);
    });
  });

  return {
    listen: (port, host) => new Promise((resolve, reject) => {
      server.once('error', reject);
      server.listen(port, host, () => {
        server.off('error', reject);
        const real = (server.address() as AddressInfo).port;
        hosts = new Set([host.includes(':') ? `[${host}]` : host, '127.0.0.1', 'localhost'].map((h) => `${h}:${real}`.toLowerCase()));
        resolve(real);
      });
    }),
    close: (graceMs = 1000) => new Promise((resolve) => {
      if (!server.listening) { resolve(); return; }
      const cut = setTimeout(() => server.closeAllConnections(), graceMs);
      server.close(() => { clearTimeout(cut); resolve(); });
      server.closeIdleConnections();
    }),
  };
}
