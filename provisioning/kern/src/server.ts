// HTTP-Rand des Kerns, nur auf Loopback. Loopback allein schützt nicht: Alle Container des Verbunds teilen sich 127.0.0.1. Darum
// verlangt jeder Weg, der etwas startet oder Inhalte zeigt, das Geheimnis. /hitl/wake kommt ohne aus, weil n8n die Adresse aus der
// Datenbank ohne eigenen Kopf aufruft; der Weckruf trägt keine Entscheidung und antwortet immer gleich.
import { createHash, timingSafeEqual } from 'node:crypto';
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import { isEnabled } from './scheduler.ts';
import { codeOf } from './log.ts';
import type { Db, Json, Log, Registry, RunOutcome, RunRequest } from './types.ts';

export interface ServerDeps {
  registry: Registry; db: Db; log: Log; secret: string; agents: '*' | readonly string[];
  run(req: RunRequest): Promise<RunOutcome>;
  wake(ref: { run_id: string }): Promise<void>;
  tap(p: { data: string; chat_id: string; chat_type: string; callback_id?: string }): Promise<{ handled: boolean }>;
  stopping(): boolean;
  alert(where: string, err: unknown): Promise<void>;
}
export interface KernServer {
  // Port 0 vergibt das Betriebssystem; Rückgabe ist der echte.
  listen(port: number, host: string): Promise<number>;
  // Laufende Antworten gehen noch raus, höchstens graceMs lang.
  close(graceMs?: number): Promise<void>;
}

const MAX_BODY = 256 * 1024;
const CHAT_ID = /^([0-9]{1,18}|test_[A-Za-z0-9_-]{1,60})$/;
const RUN_ID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

// Ins Protokoll und in die Meldung kommt nur einer dieser Wege, nie die Adresse: Sie ist fremder Text.
const WAYS = /^\/(?:agent\/run|telegram\/callback|hitl\/wake|health)(?=\?|$)/;
const wayOf = (url = ''): string => WAYS.exec(url)?.[0] ?? (url.startsWith('/runs/') ? '/runs/<id>' : 'unknown');

type Fields = Record<string, unknown>;
interface Answer { status: number; body?: Json }
class BadRequest extends Error {
  readonly answer: Answer;
  constructor(status: number, error: string) { super(error); this.answer = { status, body: { ok: false, error } }; }
}
const asFields = (v: unknown): Fields => (typeof v === 'object' && v !== null && !Array.isArray(v) ? v as Fields : {});

export function makeServer(deps: ServerDeps): KernServer {
  const { db, log, registry } = deps;
  const digest = (s: string): Buffer => createHash('sha256').update(s).digest();
  const secret = digest(deps.secret);
  let hosts = new Set<string>();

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
    const counts = { agents: registry.agents.size, tools: registry.tools.size, crons: registry.crons.size, problems: registry.problems.length };
    try {
      const row = await db.as('host').one<{ n: number }>(`SELECT count(*)::int AS n FROM agent.runs WHERE state = 'waiting'`);
      return { status: 200, body: { ok: true, ...counts, waiting: row?.n ?? 0 } };
    } catch (err) {
      return { status: 503, body: { ok: false, error: codeOf(err), ...counts } };
    }
  }

  async function runAgent(body: Fields): Promise<Answer> {
    if (deps.stopping()) return { status: 503, body: { ok: false, error: 'stopping' } };
    const { agent, task, deliver = 'poll' } = body;
    const chatId = typeof body.chat_id === 'number' ? String(body.chat_id) : body.chat_id;
    if (typeof agent !== 'string' || !registry.agents.has(agent) || !isEnabled(deps.agents, agent)) return { status: 404, body: { ok: false, error: 'unknown_agent' } };
    if (typeof task !== 'string' || !task.trim()) throw new BadRequest(400, 'invalid_task');
    if (typeof chatId !== 'string' || !CHAT_ID.test(chatId)) throw new BadRequest(400, 'invalid_chat_id');
    if (deliver !== 'telegram' && deliver !== 'poll') throw new BadRequest(400, 'invalid_deliver');
    // Nur diese vier Angaben gehen weiter. Rolle, Person und Tiefe bestimmt die Datenbank.
    const r = await deps.run({ agent, task, chat_id: chatId, deliver });
    switch (r.status) {
      case 'done': return { status: 200, body: { ok: true, run_id: r.run_id, output: r.output } };
      case 'refused': return { status: 200, body: { ok: false, error: r.error, output: r.output } };
      case 'parked': return { status: 202, body: { ok: true, run_id: r.run_id, parked: true } };
      case 'failed': return { status: 500, body: { ok: false, error: r.code, run_id: r.run_id || undefined } };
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
    const runId = req.method === 'GET' ? /^\/runs\/([^/]+)$/.exec(url.pathname)?.[1] : undefined;
    if (way !== 'POST /agent/run' && way !== 'POST /telegram/callback' && runId === undefined) return { status: 404, body: { ok: false, error: 'not_found' } };
    if (!knowsSecret(req)) return { status: 401 };
    if (runId !== undefined) {
      if (!RUN_ID.test(runId)) return { status: 404, body: { ok: false, reason: 'not_found' } };
      const r = await db.as('host').fn<{ ok: boolean; [key: string]: Json }>('agent.fn_run_get', { run_id: runId });
      return { status: r.ok ? 200 : 404, body: r };
    }
    const body = await readBody(req);
    return way === 'POST /agent/run' ? runAgent(body) : callback(body);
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
