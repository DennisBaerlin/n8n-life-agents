// Huelle des Bild-Malers: duenner HTTP-Dienst nur mit Node-Kern (wie provisioning/llm_gateway/server.js). Kennt weder Telegram
// noch Datenbank noch Schluessel; der Mal-Prozess (painter.mjs) laeuft als Kind, startet bei der ersten Anfrage und endet nach
// CARDS_IDLE_MS ohne Anfrage (in Ruhe nur die Huelle im Speicher; der Container startet dabei nie neu).
//   POST /render {template, theme: light|dark, lang, data}  -> 200 image/png
//        422 {ok:false, reason: missing_glyph|too_tall|bad_template|bad_data} · 429 {reason: busy} · 504 {reason: timeout}
//        500 {reason: painter_failed} (Mal-Prozess abgestuerzt) · 404 {reason: not_found} (anderer Pfad)
//   GET  /health -> {ok:true}
// Grenzen gegen Fehlbedienung und Ueberlast: Anfrage <= 64 KB, <= 12 Zeilen, jedes Textfeld <= 200 Zeichen, jede Zahl <= 1000,
// ein Bild zur Zeit, <= 3 wartende Anfragen, Abbruch nach 8 s Malen (der Mal-Prozess wird dann beendet). Protokoll ohne Daten: Vorlage, Dauer, Groesse, Grund.
// Env: CARDS_PORT (8085, die feste Adresse von agent.tool_show_list), CARDS_HOST (127.0.0.1), CARDS_TEMPLATES (Ordner der Vorlagen), CARDS_IDLE_MS (600000), CARDS_TIMEOUT_MS (8000),
// CARDS_START_MS (30000, Start des Mal-Prozesses).
import http from 'node:http';
import path from 'node:path';
import { fork } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
export const LIMITS = { bodyBytes: 64 * 1024, rows: 12, fieldChars: 200, number: 1000, waiting: 3 };

class Reject extends Error { constructor(status, reason) { super(reason); this.status = status; this.reason = reason; } }

// Prueft Form und Grenzen der Anfrage, ohne die Vorlage zu kennen (die kennt nur der Mal-Prozess).
export function validate(req) {
  if (!req || typeof req !== 'object' || Array.isArray(req)) throw new Reject(422, 'bad_data');
  if (typeof req.template !== 'string' || !/^[a-z_]{1,32}$/.test(req.template)) throw new Reject(422, 'bad_template');
  if (req.theme !== 'light' && req.theme !== 'dark') throw new Reject(422, 'bad_data');
  if (typeof req.lang !== 'string' || !/^[a-z]{2}$/.test(req.lang)) throw new Reject(422, 'bad_data');
  if (!req.data || typeof req.data !== 'object' || Array.isArray(req.data)) throw new Reject(422, 'bad_data');
  let rows = 0;
  const walk = (v, depth) => {
    if (depth > 8) throw new Reject(422, 'bad_data');
    if (typeof v === 'string') { if (v.length > LIMITS.fieldChars) throw new Reject(422, 'bad_data'); return; }
    if (typeof v === 'number') { if (!Number.isFinite(v) || Math.abs(v) > LIMITS.number) throw new Reject(422, 'bad_data'); return; }
    if (Array.isArray(v)) { v.forEach((x) => walk(x, depth + 1)); return; }
    if (v && typeof v === 'object') for (const [k, x] of Object.entries(v)) { if (k === 'rows' && Array.isArray(x)) rows += x.length; walk(x, depth + 1); }
  };
  walk(req.data, 0);
  if (rows > LIMITS.rows) throw new Reject(422, 'bad_data');
}

export function createServer(opts = {}) {
  const templatesDir = opts.templatesDir || process.env.CARDS_TEMPLATES || path.join(HERE, '..', '..', 'packages', 'core', 'build', 'cards');
  const idleMs = Number(opts.idleMs || process.env.CARDS_IDLE_MS || 600000);
  const timeoutMs = Number(opts.timeoutMs || process.env.CARDS_TIMEOUT_MS || 8000);
  const log = opts.log || ((o) => console.log(JSON.stringify(o)));

  const startMs = Number(opts.startMs || process.env.CARDS_START_MS || 30000);
  let child = null; let ready = null; let idle = null; let seq = 0;
  const queue = []; let busy = false;

  function stopChild() {
    if (idle) { clearTimeout(idle); idle = null; }
    if (child) { const c = child; child = null; ready = null; c.kill(); }
  }
  // Offene Anfragen haengen am Kind, das sie bekam: das spaete exit eines beendeten Kinds trifft nie die Anfragen des neuen.
  function startChild() {
    if (ready) return ready;
    child = fork(path.join(HERE, 'painter.mjs'), ['--child'], { env: Object.assign({}, process.env, { CARDS_TEMPLATES: templatesDir }), stdio: ['ignore', 'inherit', 'inherit', 'ipc'] });
    const c = child;
    c.pending = new Map();
    ready = new Promise((resolve, reject) => {
      c.on('message', (m) => {
        if (m && m.ready) { resolve(); return; }
        const p = c.pending.get(m && m.id); if (p) { c.pending.delete(m.id); p(m); }
      });
      c.on('exit', () => {
        if (child === c) { child = null; ready = null; }
        reject(new Reject(500, 'painter_failed'));
        for (const [id, p] of c.pending) { c.pending.delete(id); p({ ok: false, reason: 'painter_failed' }); }
      });
    });
    ready.catch(() => {});
    return ready;
  }
  const after = (ms, value) => { let t; const p = new Promise((resolve) => { t = setTimeout(() => resolve(value), ms); }); p.clear = () => clearTimeout(t); return p; };
  // Zwei Zeitgrenzen: der Start des Mal-Prozesses (Buendel, WASM, Schriften; nach jedem Ruhezustand) hat eine eigene, laengere,
  // damit ein langsamer Rechner nicht jede erste Anfrage nach der Pause verliert; das Malen selbst hat CARDS_TIMEOUT_MS.
  async function paint(req) {
    if (idle) { clearTimeout(idle); idle = null; }
    try {
      const boot = after(startMs, 'timeout');
      const started = await Promise.race([startChild().then(() => 'ok', () => 'failed'), boot]);
      boot.clear();
      if (started !== 'ok') { stopChild(); return { ok: false, reason: started === 'timeout' ? 'timeout' : 'painter_failed' }; }
      const c = child; const id = ++seq;
      const work = new Promise((resolve) => { c.pending.set(id, resolve); c.send(Object.assign({ id }, req)); });
      const limit = after(timeoutMs, { ok: false, reason: 'timeout' });
      const out = await Promise.race([work, limit]);
      limit.clear();
      if (out.reason === 'timeout') stopChild();
      return out;
    } finally {
      if (child) idle = setTimeout(stopChild, idleMs);
    }
  }
  function next() {
    if (busy || !queue.length) return;
    busy = true;
    const job = queue.shift();
    paint(job.req).then(job.done, () => job.done({ ok: false, reason: 'painter_failed' })).finally(() => { busy = false; next(); });
  }
  const enqueue = (req) => new Promise((done) => {
    if (busy && queue.length >= LIMITS.waiting) { done({ ok: false, reason: 'busy' }); return; }
    queue.push({ req, done }); next();
  });

  const send = (res, status, body, type) => {
    res.writeHead(status, { 'Content-Type': type || 'application/json; charset=utf-8', 'Cache-Control': 'no-store' });
    res.end(type ? body : JSON.stringify(body));
  };
  const STATUS = { busy: 429, timeout: 504, painter_failed: 500 };

  const server = http.createServer((req, res) => {
    if (req.method === 'GET' && req.url === '/health') { send(res, 200, { ok: true }); return; }
    if (req.method !== 'POST' || req.url !== '/render') { send(res, 404, { ok: false, reason: 'not_found' }); return; }
    const t0 = Date.now();
    // Zu grosse Anfrage: Rest verwerfen und erst am Ende antworten (ein Abbruch der Verbindung liesse den Absender ohne Grund)
    const chunks = []; let size = 0; let over = false;
    req.on('data', (c) => { size += c.length; if (size > LIMITS.bodyBytes) over = true; else chunks.push(c); });
    req.on('end', async () => {
      if (over) { log({ ms: Date.now() - t0, reason: 'bad_data' }); send(res, 422, { ok: false, reason: 'bad_data' }); return; }
      let body;
      try { body = JSON.parse(Buffer.concat(chunks).toString('utf8')); validate(body); } catch (e) {
        const reason = e instanceof Reject ? e.reason : 'bad_data';
        log({ template: body && body.template, ms: Date.now() - t0, reason });
        send(res, 422, { ok: false, reason }); return;
      }
      const out = await enqueue({ template: body.template, theme: body.theme, lang: body.lang, data: body.data });
      log({ template: body.template, ms: Date.now() - t0, bytes: out.ok ? Math.round(out.png.length * 3 / 4) : 0, reason: out.ok ? null : out.reason });
      if (out.ok) send(res, 200, Buffer.from(out.png, 'base64'), 'image/png');
      else send(res, STATUS[out.reason] || 422, { ok: false, reason: out.reason });
    });
  });
  server.on('close', stopChild);
  server.painterRunning = () => Boolean(child);
  return server;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const port = Number(process.env.CARDS_PORT || 8085);
  const host = process.env.CARDS_HOST || '127.0.0.1';
  createServer().listen(port, host, () => console.log(JSON.stringify({ listening: host + ':' + port })));
}
