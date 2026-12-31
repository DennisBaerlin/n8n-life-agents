// HTTP-Rand des Kerns, nur auf Loopback: der Zustand für Docker, doctor und den Installer. Nachrichten und Tipps holt der Eingang selbst ab.
// Alle Container des Verbunds teilen sich 127.0.0.1, darum steht in der Antwort nie ein Inhalt, nur Zahlen, Namen und feste Codes.
import http from 'node:http';
import type { AddressInfo } from 'node:net';
import type { PollStatus } from './ingress/types.ts';
import { codeOf } from './log.ts';
import type { Db, Json, Log, Registry } from './types.ts';

export interface ServerDeps {
  registry: Registry; db: Db; log: Log;
  // Eingeschaltete Zeitpläne und der Beginn des letzten Durchgangs. enable_key = Name des Schalters in cron_enable, null = keiner;
  // core.fn_kern_status nimmt die Liste unverändert.
  cronKeys: readonly { key: string; enable_key: string | null }[]; lastTickAt(): Date | null;
  // Stand des Abholens bei Telegram.
  ingress(): PollStatus;
  // Ob die Übersicht ausgeliefert wird; null = nicht eingeschaltet. Fehlt sie, bleibt der Zustand gut: Der Chat geht.
  app(): { listening: boolean } | null;
  alert(where: string, err: unknown): Promise<void>;
}
export interface KernServer {
  // Port 0 vergibt das Betriebssystem; Rückgabe ist der echte.
  listen(port: number): Promise<number>;
  // Laufende Antworten gehen noch raus, höchstens graceMs lang.
  close(graceMs?: number): Promise<void>;
}

const HOST = '127.0.0.1';
const STALLED_MS = 180_000;

interface Answer { status: number; body: Json }

export function makeServer(deps: ServerDeps): KernServer {
  const { db, log, registry } = deps;
  let hosts = new Set<string>();
  const startedAt = Date.now();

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

  async function route(req: http.IncomingMessage): Promise<Answer> {
    // Eine Webseite im Browser auf demselben Rechner schickt Origin; ein umgebogener Name (DNS-Rebinding) steht im Host.
    if (req.headers.origin !== undefined || !hosts.has((req.headers.host ?? '').toLowerCase())) return { status: 403, body: { ok: false, error: 'forbidden' } };
    // „//“ und „//[x“ lassen sich nicht lesen und dürfen keinen Alarm auslösen.
    const url = URL.parse(req.url ?? '/', 'http://kern');
    return req.method === 'GET' && url?.pathname === '/health' ? health() : { status: 404, body: { ok: false, error: 'not_found' } };
  }

  const server = http.createServer((req, res) => {
    const answer = ({ status, body }: Answer): void => {
      // Ungelesener Inhalt darf nicht als nächste Anfrage derselben Verbindung gelten.
      if (!req.complete) res.setHeader('connection', 'close');
      const text = JSON.stringify(body);
      res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'content-length': Buffer.byteLength(text) });
      res.end(text);
    };
    route(req).then(answer, (err) => {
      const code = codeOf(err);
      log('run_failed', { where: 'server', code });
      answer({ status: 500, body: { ok: false, error: code } });
      void deps.alert('kern /health', err);
    });
  });

  return {
    listen: (port) => new Promise((resolve, reject) => {
      server.once('error', reject);
      server.listen(port, HOST, () => {
        server.off('error', reject);
        const real = (server.address() as AddressInfo).port;
        hosts = new Set([`${HOST}:${real}`, `localhost:${real}`]);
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
