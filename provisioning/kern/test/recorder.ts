// Gegenstellen, die mitschreiben, was wirklich hinausgeht: ein Mitschreiber für Modell oder Bild-Maler und der Zugang zur Attrappe der
// Job-Börsen (tests/mock_jobs/server.js).
import { createServer } from 'node:http';
import type { AddressInfo } from 'node:net';
import { createRequire } from 'node:module';
import { join } from 'node:path';
import { text } from 'node:stream/consumers';
import { makeHttp } from '../src/http.ts';
import type { HttpClient, JsonObject } from '../src/types.ts';
import { readLines, REPO, startMock } from './helpers.ts';

export interface Recorded { method: string; path: string; body: JsonObject }
export interface Recorder { url: string; calls: Recorded[]; stop(): Promise<void> }

const PNG = Buffer.from('89504e470d0a1a0a', 'hex');

// Schreibt jede Anfrage ganz mit (die Attrappe des Modells nur einen Teil) und reicht sie an forwardTo weiter; ohne Adresse kommt ein festes PNG.
// rewrite ändert die Antwort auf dem Rückweg.
export async function startRecorder(forwardTo?: string, rewrite?: (reply: string, request: string) => string): Promise<Recorder> {
  const calls: Recorded[] = [];
  const server = createServer(async (req, res) => {
    try {
      const [method, path, body] = [req.method!, req.url!, await text(req)];
      calls.push({ method, path, body: body ? JSON.parse(body) as JsonObject : {} });
      if (!forwardTo) { res.writeHead(200, { 'content-type': 'image/png' }).end(PNG); return; }
      const reply = await fetch(`${forwardTo}${path}`, { method, ...(body ? { body } : {}) });
      const content = rewrite ? rewrite(await reply.text(), body) : Buffer.from(await reply.arrayBuffer());
      res.writeHead(reply.status, { 'content-type': reply.headers.get('content-type') ?? 'application/octet-stream' }).end(content);
    } catch (err) { res.writeHead(502, { 'content-type': 'text/plain' }).end(String(err)); }
  });
  await new Promise<void>((resolve) => { server.listen(0, '127.0.0.1', resolve); });
  // Ein Test, der vor stop() scheitert, hielte sonst seine Datei endlos offen.
  server.unref();
  return {
    url: `http://127.0.0.1:${(server.address() as AddressInfo).port}`, calls,
    stop: () => new Promise((resolve) => { server.close(() => { resolve(); }); server.closeAllConnections(); }),
  };
}

// ---- Job-Börsen ---------------------------------------------------------------------------------------------------
export type Board = 'bundesagentur' | 'adzuna' | 'jsearch';
export const { BOARDS } = createRequire(import.meta.url)(join(REPO, 'tests/mock_jobs/server.js')) as { BOARDS: Record<Board, { host: string; path: string; reply: JsonObject }> };

export interface JobBoards {
  // Der echte Zugang des Kerns; nur die festen Adressen der drei Börsen zeigen auf die Attrappe, jede andere ist ein Fehler.
  http: HttpClient;
  calls(): JsonObject[];
  // Die nächsten times Anfragen an diese Börse scheitern; status 0: Verbindung endet ohne Antwort.
  fail(source: Board, status: number, times: number): Promise<void>;
  stop(): void;
}
export async function startJobBoards(): Promise<JobBoards> {
  const { url, logFile, child } = await startMock('tests/mock_jobs/server.js', (port, file) => ({ N8NTEST_MOCK_JOBS_PORT: String(port), N8NTEST_MOCK_JOBS_LOG: file }));
  const real = makeHttp({ allow: [] }, { log: () => {} });
  return {
    http: { async request(req) {
      const { protocol, host, pathname, search } = new URL(req.url);
      if (!Object.values(BOARDS).some((b) => protocol === 'https:' && b.host === host && b.path === pathname)) throw new Error(`Keine Job-Börse: ${host}${pathname}`);
      return real.request({ ...req, url: `${url}${pathname}${search}`, trustedOrigin: url });
    } },
    calls: () => readLines(logFile).filter((l) => l.method !== '__start'),
    async fail(source, status, times) {
      const r = await fetch(`${url}/__fail?source=${source}&status=${status}&times=${times}`);
      if (!r.ok) throw new Error(`Attrappe antwortet ${r.status}`);
    },
    stop() { child.kill('SIGKILL'); },
  };
}
