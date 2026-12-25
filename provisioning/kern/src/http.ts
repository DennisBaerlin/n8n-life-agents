// HTTP nach außen für Werkzeuge und Zeitpläne. Adressen kommen auch aus Modell-Hand und aus fremden Seiten: Erreichbar ist nur https auf
// öffentliche Adressen, dazu die in allow eingestellten Ziele und der trustedOrigin einer Anfrage. Verbunden wird mit genau der Adresse,
// die geprüft wurde (eigenes lookup); eine zweite Namens-Auflösung könnte eine andere liefern.
import { lookup } from 'node:dns/promises';
import http from 'node:http';
import https from 'node:https';
import { BlockList, isIP } from 'node:net';
import type { LookupFunction } from 'node:net';
import { codeOf } from './log.ts';
import { KernError } from './types.ts';
import type { HttpClient, HttpReply, HttpRequest, Json, Log } from './types.ts';

const TIMEOUT_MS = 15_000;
const MAX_BYTES = 10 * 1024 * 1024;
const MAX_REDIRECTS = 3;

export interface Address { address: string; family: number }
export interface HttpDeps { log: Log; resolve?: (host: string) => Promise<Address[]> }

const reserved4 = new BlockList();
for (const [net, bits] of [
  ['0.0.0.0', 8], ['100.64.0.0', 10], ['127.0.0.0', 8], ['169.254.0.0', 16], ['192.0.0.0', 24], ['192.0.2.0', 24], ['192.88.99.0', 24],
  ['198.18.0.0', 15], ['198.51.100.0', 24], ['203.0.113.0', 24], ['224.0.0.0', 4], ['240.0.0.0', 4],
] as const) reserved4.addSubnet(net, bits, 'ipv4');
// Heimnetz (10/8, 172.16/12, 192.168/16) über die ersten beiden Zahlen, wie _reach_ipv4_shared in provisioning/lib/reach.sh.
function isHomeNetwork(address: string): boolean {
  const [a = 0, b = 0] = address.split('.').map(Number);
  return a === 10 || (a === 172 && b >= 16 && b <= 31) || (a === 192 && b === 168);
}
// IPv6: öffentlich ist nur 2000::/3. Ausgenommen sind Bereiche, in denen eine IPv4-Adresse steckt (Teredo, 6to4), und die der Doku.
const global6 = new BlockList();
global6.addSubnet('2000::', 3, 'ipv6');
const reserved6 = new BlockList();
for (const [net, bits] of [['2001::', 23], ['2001:db8::', 32], ['2002::', 16], ['3fff::', 20]] as const) reserved6.addSubnet(net, bits, 'ipv6');

export function isPublicAddress(address: string): boolean {
  const family = isIP(address);
  if (family === 4) return !isHomeNetwork(address) && !reserved4.check(address, 'ipv4');
  return family === 6 && global6.check(address, 'ipv6') && !reserved6.check(address, 'ipv6');
}

const blocked = (message: string): KernError => new KernError('http', 'http_blocked', { message });

function parse(url: string, base?: string): URL {
  if (!URL.canParse(url, base)) throw blocked('invalid url');
  return new URL(url, base);
}

export interface Sending { url: URL; method: string; headers: Record<string, string>; body: string | undefined }
const BASE_HEADERS = { 'accept-encoding': 'identity', 'user-agent': 'lifeagents-kern' };

// Nächste Anfrage nach einer Umleitung. Schlüssel in Kopfzeilen und ein Anfrage-Inhalt gehören dem ersten Ziel.
export function redirected(from: Sending, status: number, location: string): Sending {
  const url = parse(location, from.url.href);
  const kept = status < 307 && from.method === 'POST' ? { method: 'GET', body: undefined } : { method: from.method, body: from.body };
  if (url.origin === from.url.origin) return { ...from, ...kept, url };
  if (kept.body !== undefined) throw blocked('redirect with body to another origin');
  return { ...kept, url, headers: BASE_HEADERS };
}

interface Hop { status: number; contentType: string; location: string | undefined; body: Buffer }

function send({ url, ...req }: Sending, target: Address, maxBytes: number, signal: AbortSignal): Promise<Hop> {
  const pinned: LookupFunction = (_host, options, done) => {
    if (options.all) done(null, [target]); else done(null, target.address, target.family);
  };
  return new Promise((resolve, reject) => {
    const client = url.protocol === 'https:' ? https : http;
    const out = client.request(url, { method: req.method, headers: req.headers, agent: false, lookup: pinned, signal }, (res) => {
      const chunks: Buffer[] = [];
      let size = 0;
      const tooLarge = () => { out.destroy(); reject(new KernError('http', 'http_too_large')); };
      if (Number(res.headers['content-length'] ?? 0) > maxBytes) { tooLarge(); return; }
      res.on('data', (chunk: Buffer) => {
        size += chunk.length;
        if (size > maxBytes) tooLarge(); else chunks.push(chunk);
      });
      res.on('error', reject);
      res.on('end', () => resolve({
        status: res.statusCode ?? 0, contentType: res.headers['content-type'] ?? '', location: res.headers.location, body: Buffer.concat(chunks),
      }));
    });
    out.on('error', reject);
    out.end(req.body);
  });
}

export function makeHttp(cfg: { allow: readonly string[] }, deps: HttpDeps): HttpClient {
  const allowed = new Set(cfg.allow.map((url) => new URL(url).origin));
  const resolve = deps.resolve ?? ((host: string) => lookup(host, { all: true }));

  async function check(url: URL, trusted: boolean): Promise<Address> {
    if (!trusted && url.protocol !== 'https:') throw blocked('not https');
    if (url.username || url.password) throw blocked('credentials in url');
    const host = url.hostname.replace(/^\[|\]$/g, '');
    const family = isIP(host);
    const addresses = family ? [{ address: host, family }] : await resolve(host);
    if (!addresses.length) throw new KernError('http', 'http_unreachable');
    // Eine einzige interne Adresse unter mehreren genügt zur Ablehnung.
    if (!trusted && !addresses.every((a) => isPublicAddress(a.address))) throw blocked('address not public');
    return addresses[0]!;
  }

  async function run(req: HttpRequest, signal: AbortSignal): Promise<Hop> {
    signal.throwIfAborted();
    const body = req.json === undefined ? undefined : JSON.stringify(req.json);
    let next: Sending = {
      url: parse(req.url), method: req.method ?? (body === undefined ? 'GET' : 'POST'), body,
      headers: { ...BASE_HEADERS, ...(body === undefined ? {} : { 'content-type': 'application/json' }), ...req.headers },
    };
    let trusted = req.trustedOrigin !== undefined;
    if (trusted && (req.trustedOrigin !== next.url.origin || !['http:', 'https:'].includes(next.url.protocol))) throw blocked('trusted origin does not match');
    for (let hops = 0; ; hops++) {
      const target = await check(next.url, trusted || (hops === 0 && allowed.has(next.url.origin)));
      signal.throwIfAborted();
      const hop = await send(next, target, req.maxBytes ?? MAX_BYTES, signal);
      if (![301, 302, 303, 307, 308].includes(hop.status) || !hop.location) return hop;
      if (hops === MAX_REDIRECTS) throw blocked('too many redirects');
      next = redirected(next, hop.status, hop.location);
      // Einmal verlassen bleibt verlassen: Eine fremde Seite darf nicht ins eigene Netz zurückschicken.
      trusted &&= next.url.origin === req.trustedOrigin;
    }
  }

  return {
    async request(req) {
      const started = performance.now();
      const limit = AbortSignal.timeout(req.timeoutMs ?? TIMEOUT_MS);
      const signal = req.signal ? AbortSignal.any([limit, req.signal]) : limit;
      const host = URL.canParse(req.url) ? new URL(req.url).host : 'invalid';
      const done = (fields: { status?: number; code?: string }) => deps.log('http_request', { host, ...fields, ms: Math.round(performance.now() - started) });
      let onAbort = (): void => {};
      const aborted = new Promise<never>((_, reject) => { onAbort = () => reject(signal.reason); });
      signal.addEventListener('abort', onAbort, { once: true });
      try {
        // Auch die Namens-Auflösung zählt zur Zeitgrenze; dns.lookup selbst lässt sich nicht abbrechen.
        const hop = await Promise.race([run(req, signal), aborted]);
        done({ status: hop.status });
        return reply(hop);
      } catch (err) {
        if (req.signal?.aborted && signal.reason === req.signal.reason) {
          done({ code: 'aborted' });
          throw req.signal.reason;
        }
        const e = err instanceof KernError ? err
          : new KernError('http', signal.aborted ? 'http_timeout' : 'http_unreachable', { cause: err });
        done({ code: codeOf(e) });
        throw e;
      } finally {
        // Sonst bliebe der Inhalt jeder fertigen Antwort bis zur Zeitgrenze im Speicher.
        signal.removeEventListener('abort', onAbort);
      }
    },
  };
}

function reply(hop: Hop): HttpReply {
  return {
    status: hop.status, contentType: hop.contentType, body: hop.body,
    json<T = Json>(): T {
      try { return JSON.parse(hop.body.toString('utf8')) as T; } catch (cause) { throw new KernError('http', 'http_invalid_json', { cause }); }
    },
  };
}
