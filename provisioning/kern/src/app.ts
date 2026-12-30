// Eingang der Übersicht: GET liefert die Seite, POST die Daten aus core.fn_app_screen. Als einziger Weg des Dienstes aus dem Internet
// erreichbar, darum ein eigener Server neben server.ts: Jede Anfrage gilt als feindlich, keine löst eine Meldung an den Owner aus, und mit den
// Schranken in LIMITS kann keine den Bot bremsen. Wer die Übersicht sehen darf, prüft bei jedem Abruf allein die Datenbank.
import { readFile } from 'node:fs/promises';
import http from 'node:http';
import type { Socket } from 'node:net';
import { join } from 'node:path';
import { promisify } from 'node:util';
import { brotliCompress, constants, gzip } from 'node:zlib';
import { sendDuePrompt } from './ingress/due_prompt.ts';
import type { PromptDeps } from './ingress/due_prompt.ts';
import { codeOf } from './log.ts';
import { sendReady } from './ready.ts';
import { KernError } from './types.ts';
import type { Db, JsonObject, Log, ReadyMessage } from './types.ts';

export const LIMITS = {
  // Die Seite schickt nur Anmeldung und kurze Angaben.
  bodyBytes: 64 * 1024,
  // Der Dienst hat zehn Verbindungen; die übrigen bleiben dem Bot.
  queries: 4, waiting: 20, databaseMs: 10_000,
  connections: 200, openPerConnection: 10, headersMs: 5_000, requestMs: 10_000, answerMs: 30_000,
  retryMs: 2_000, busyLogMs: 60_000,
};
export interface AppDeps {
  // null = kein brauchbarer Pfad in kern.env; dann lauscht nichts.
  path: string | null; port: number; pageDir: string;
  db: Pick<Db, 'tx'>; sender: PromptDeps; log: Log;
  alert(where: string, err: unknown): Promise<void>;
  // Nur Tests.
  limits?: typeof LIMITS;
}
export interface App {
  // Kehrt nach dem ersten Versuch zurück, auch wenn er scheitert; weitere folgen von selbst.
  start(): Promise<void>;
  listening(): boolean;
  // Kappt die Leitungen nach graceMs und wartet dann höchstens workMs auf Begonnenes: Eine gespeicherte Aktion schickt ihre Nachricht noch.
  close(graceMs?: number, workMs?: number): Promise<void>;
}

type Encoding = 'br' | 'gzip' | null;
interface Answer { status: number; body: Buffer; headers: http.OutgoingHttpHeaders }

// Wörtlich, wie n8n ihn setzte: Links und das Schließen in Telegram hängen an einzelnen Erlaubnissen. Die Seite hat damit den Ursprung „null“;
// ohne gespiegeltes Access-Control-Allow-Origin bekäme sie ihre eigenen Daten nicht. X-Frame-Options darf nie dazu: Telegram Web zeigt sie im Rahmen.
const SANDBOX = 'sandbox allow-downloads allow-forms allow-modals allow-orientation-lock allow-pointer-lock allow-popups allow-popups-to-escape-sandbox allow-presentation allow-scripts allow-top-navigation-by-user-activation allow-top-navigation-to-custom-protocols';
const JSON_TYPE = { 'content-type': 'application/json; charset=utf-8', 'cache-control': 'no-store' };
const PAGE_TYPE = { 'content-type': 'text/html; charset=utf-8', 'cache-control': 'no-store', 'referrer-policy': 'no-referrer' };
const VARY = { vary: 'Accept-Encoding' };
const RENDERER_MARK = '/*__UI_RENDER_LIB__*/';
const COMPRESS_FROM = 1024;
// Die Seite zeigt bei jedem anderen Status einen Netzfehler; auch dieser Inhalt führt sie zu „Neu laden“.
const FAILED: JsonObject = { ok: false, code: 'error' };
const refusal = (status: number, code: string): Answer => ({ status, body: Buffer.from(JSON.stringify({ ok: false, code })), headers: JSON_TYPE });
// Nennt nie den gefragten Pfad und unterscheidet sich vom „Not Found“ des Rands: Die Erreichbarkeits-Prüfung vergleicht Antworten.
const NOT_FOUND = refusal(404, 'not_found');
const TOO_LARGE = refusal(413, 'too_large');

const brotli = promisify(brotliCompress);
const gzipped = promisify(gzip);
const pack = (body: Buffer, how: 'br' | 'gzip', best: boolean): Promise<Buffer> =>
  (how === 'br' ? brotli(body, { params: { [constants.BROTLI_PARAM_QUALITY]: best ? 11 : 4 } }) : gzipped(body, { level: best ? 9 : 6 }));

export function encodingFor(accept: string | undefined): Encoding {
  const wanted = new Set((accept ?? '').toLowerCase().split(',').map((part) => part.split(';').map((s) => s.trim()))
    .filter(([, ...params]) => !params.some((p) => /^q=0(\.0*)?$/.test(p))).map(([name]) => name));
  return wanted.has('br') ? 'br' : wanted.has('gzip') ? 'gzip' : null;
}

export async function loadPage(dir: string): Promise<string> {
  let html: string;
  let renderer: string;
  try { [html, renderer] = await Promise.all([readFile(join(dir, 'index.html'), 'utf8'), readFile(join(dir, 'ui_render.js'), 'utf8')]); }
  catch (cause) { throw new KernError('config', 'app_page_missing', { cause }); }
  if (!html.includes(RENDERER_MARK)) throw new KernError('config', 'app_page_invalid');
  // Als Funktion: In einem Text wären $& und $' im Renderer Platzhalter. Ohne das Zeilenende der Datei wie Get-UiRenderLibJs (scripts/build/lib/build_helpers.ps1).
  return html.replaceAll(RENDERER_MARK, () => renderer.replace(/\n$/, ''));
}

// Höchstens max zugleich, höchstens maxWaiting dahinter; leave gibt den Platz an den Nächsten weiter.
function places(max: number, maxWaiting: number) {
  let taken = 0;
  const waiting: (() => void)[] = [];
  return {
    async enter(): Promise<void> {
      if (taken < max) { taken++; return; }
      if (waiting.length >= maxWaiting) throw new KernError('run', 'app_busy');
      await new Promise<void>((resolve) => { waiting.push(resolve); });
    },
    leave(): void { const next = waiting.shift(); if (next) next(); else taken--; },
  };
}

// Was core.fn_app_action verschickt haben will, bevor die Seite Bescheid bekommt. Trägt eine Chat-Kennung und geht darum nie an die Seite.
interface Outgoing { kind?: string; chat_id?: string; messages?: (ReadyMessage & { chat_id: string })[]; failed_toast?: string }

export function makeApp(d: AppDeps): App {
  const limits = d.limits ?? LIMITS;
  const { enter, leave } = places(limits.queries, limits.waiting);
  const working = new Set<Promise<unknown>>();
  const open = new WeakMap<Socket, number>();
  let page: Record<'plain' | 'br' | 'gzip', Buffer> | null = null;
  // Unter Last kommen Zehntausende Abweisungen je Minute; einzeln protokolliert füllten sie die Platte.
  let busy = 0;
  let busyTimer: NodeJS.Timeout | undefined;
  const logBusy = (): void => {
    clearTimeout(busyTimer);
    busyTimer = undefined;
    if (busy) d.log('ingress_error', { where: 'app', code: 'app_busy', count: busy });
    busy = 0;
  };
  const failed = (err: unknown): void => {
    const code = codeOf(err);
    if (code !== 'app_busy') { d.log('ingress_error', { where: 'app', code }); return; }
    busy++;
    busyTimer ??= setTimeout(logBusy, limits.busyLogMs).unref();
  };

  // null = zu groß. Wirft, wenn die Leitung vorher abreißt.
  async function readBody(req: http.IncomingMessage): Promise<string | null> {
    if (Number(req.headers['content-length'] ?? 0) > limits.bodyBytes) return null;
    const chunks: Buffer[] = [];
    let size = 0;
    // Ohne destroyOnReturn: false risse der Abbruch der Schleife die Leitung ab, bevor die 413 hinausgeht.
    for await (const chunk of req.iterator({ destroyOnReturn: false }) as AsyncIterable<Buffer>) {
      size += chunk.length;
      if (size > limits.bodyBytes) return null;
      chunks.push(chunk);
    }
    return Buffer.concat(chunks).toString('utf8');
  }

  // Die Zeitgrenze gilt samt Warten auf einen Platz. Wer schon eine Absage hat, für den passiert auch nichts mehr: weder eine Abfrage noch das
  // COMMIT einer Aktion. Den Platz gibt erst das wirkliche Ende der Abfrage frei.
  async function askDatabase(body: string): Promise<unknown> {
    let late = false;
    const inTime = (): void => { if (late) throw new KernError('run', 'app_timeout'); };
    const work = async (): Promise<unknown> => {
      await enter();
      try {
        inTime();
        return await d.db.tx('host', async (q) => {
          await q.many(`SET LOCAL statement_timeout = ${limits.databaseMs}`);
          const row = await q.one<{ r: unknown }>('SELECT core.fn_app_screen($1) AS r', [body]);
          inTime();
          return row?.r;
        });
      } finally { leave(); }
    };
    let timer: NodeJS.Timeout | undefined;
    const limit = new Promise<never>((_, reject) => { timer = setTimeout(() => { late = true; reject(new KernError('run', 'app_timeout')); }, limits.databaseMs); });
    try { return await Promise.race([work(), limit]); } finally { clearTimeout(timer); }
  }

  // true = Telegram hat die erste Nachricht angenommen. Dann steht im Chat etwas, und die Seite darf sich schließen.
  async function deliver(out: Outgoing): Promise<boolean> {
    if (out.kind === 'prompt') return (await sendDuePrompt(String(out.chat_id), { replied: false, runStartedAt: '', sendNext: 'true', agent: '' }, d.sender)).sent;
    const [first, ...rest] = out.kind === 'message' ? out.messages ?? [] : [];
    if (!first) return false;
    try { await sendReady(first.chat_id, first, d.sender); } catch (err) { failed(err); return false; }
    for (const m of rest) await sendReady(m.chat_id, m, d.sender).catch((err: unknown) => d.alert('kern app', err));
    return true;
  }

  async function dataFor(body: string): Promise<JsonObject> {
    const r = await askDatabase(body);
    if (typeof r !== 'object' || r === null || Array.isArray(r)) return FAILED;
    const { send, ...rest } = r as JsonObject & { send?: Outgoing };
    if (!send) return rest;
    return await deliver(send) ? { ok: true, toast: rest.toast, close: true } : { ok: false, toast: send.failed_toast };
  }

  async function answerTo(req: http.IncomingMessage): Promise<Answer | null> {
    const at = (req.url ?? '').split('?', 1)[0]!.replace(/(?<=[^/])\/$/, '');
    if (!page || at !== `/webhook/${d.path}` || !['GET', 'POST'].includes(req.method ?? '')) return NOT_FOUND;
    const how = encodingFor(req.headers['accept-encoding']);
    const packed = how && { 'content-encoding': how };
    if (req.method === 'GET') return { status: 200, body: page[how ?? 'plain'], headers: { ...PAGE_TYPE, ...VARY, ...packed } };
    let body: string | null;
    try { body = await readBody(req); } catch { return null; }
    if (body === null) return TOO_LARGE;
    const work = dataFor(body).catch((err: unknown) => { failed(err); return FAILED; });
    working.add(work);
    const data = await work.finally(() => { working.delete(work); });
    const plain = Buffer.from(JSON.stringify(data));
    if (!how || plain.length < COMPRESS_FROM) return { status: 200, body: plain, headers: { ...JSON_TYPE, ...VARY } };
    return { status: 200, body: await pack(plain, how, false), headers: { ...JSON_TYPE, ...VARY, ...packed } };
  }

  // connectionsCheckingInterval: Node prüft die Zeitgrenzen für Kopf und Inhalt sonst nur alle 30 Sekunden.
  const server = http.createServer({ headersTimeout: limits.headersMs, requestTimeout: limits.requestMs, connectionsCheckingInterval: Math.min(1_000, limits.headersMs / 4) }, (req, res) => {
    // Node nimmt alle Anfragen eines gelesenen Blocks auf einmal an; ohne diese Grenze füllen wenige Leitungen den Speicher. Rand und Browser
    // schicken die nächste erst nach der Antwort.
    const { socket } = req;
    const count = (open.get(socket) ?? 0) + 1;
    if (count > limits.openPerConnection) { socket.destroy(); return; }
    open.set(socket, count);
    res.once('close', () => { open.set(socket, (open.get(socket) ?? 1) - 1); });
    answerTo(req).then((a) => {
      if (!a) { res.destroy(); return; }
      const { origin } = req.headers;
      // Ein nicht zu Ende gelesener Inhalt darf nicht als nächste Anfrage derselben Leitung gelten.
      if (!req.complete) res.setHeader('connection', 'close');
      res.writeHead(a.status, { 'content-security-policy': SANDBOX, ...a.headers, ...(origin === undefined ? {} : { 'access-control-allow-origin': origin }), 'content-length': a.body.length });
      // Wer die Antwort nicht abholt, hält sonst Leitung und Speicher fest.
      const cut = setTimeout(() => { res.destroy(); }, limits.answerMs);
      res.once('close', () => { clearTimeout(cut); });
      res.end(a.body);
    }).catch((err: unknown) => { failed(err); res.destroy(); });
  });
  server.maxConnections = limits.connections;
  // Ein Fehler ohne Empfänger beendete den Prozess und damit den Bot.
  let refused: ((err: Error) => void) | null = null;
  server.on('error', (err) => { if (refused) refused(err); else failed(err); });

  let closed = false;
  let retry: NodeJS.Timeout | undefined;
  let attempt = Promise.resolve();
  let lastCode = '';
  const listen = (): Promise<void> => new Promise<void>((resolve, reject) => {
    const ready = (): void => { refused = null; resolve(); };
    refused = (err) => {
      refused = null;
      server.off('listening', ready);
      reject(new KernError('config', (err as NodeJS.ErrnoException).code === 'EADDRINUSE' ? 'app_port_busy' : 'app_listen_failed', { cause: err }));
    };
    server.once('listening', ready);
    // Ohne Adresse, also auf allen: Der Rand läuft in einem anderen Container.
    server.listen(d.port);
  });
  async function begin(): Promise<void> {
    try {
      if (!d.path) throw new KernError('config', 'app_path_missing');
      if (!page) {
        const plain = Buffer.from(await loadPage(d.pageDir));
        page = { plain, br: await pack(plain, 'br', true), gzip: await pack(plain, 'gzip', true) };
      }
      await listen();
      d.log('ingress_step', { where: 'app', step: 'listening' });
    } catch (err) {
      const code = codeOf(err);
      if (code !== lastCode) failed(err);
      lastCode = code;
      // Der Pfad kommt aus der Umgebung und ändert sich erst mit einem Neustart.
      if (!closed && d.path) retry = setTimeout(() => { attempt = begin(); }, limits.retryMs);
    }
  }

  return {
    start: () => (attempt = begin()),
    listening: () => server.listening,
    async close(graceMs = 1_000, workMs = 0) {
      closed = true;
      clearTimeout(retry);
      await attempt;
      if (!server.listening) return;
      await new Promise<void>((resolve) => {
        const cut = setTimeout(() => { server.closeAllConnections(); }, graceMs);
        server.close(() => { clearTimeout(cut); resolve(); });
        server.closeIdleConnections();
      });
      let limit: NodeJS.Timeout | undefined;
      await Promise.race([Promise.all([...working]), new Promise((resolve) => { limit = setTimeout(resolve, workMs); })]);
      clearTimeout(limit);
      logBusy();
    },
  };
}
