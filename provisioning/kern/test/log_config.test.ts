// Protokoll und Einstellungen.
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { loadConfig } from '../src/config.ts';
import { codeOf, makeLog } from '../src/log.ts';
import { KernError } from '../src/types.ts';
import type { LogFields } from '../src/types.ts';

test('Protokoll: eine JSON-Zeile je Ereignis, langer Text und Objekte bleiben draußen', () => {
  const lines: string[] = [];
  const log = makeLog((line) => { lines.push(line); });
  log('run_start', { run_id: 'abc', n: 3, ok: true, none: null, gone: undefined, text: 'x'.repeat(201), edge: 'y'.repeat(200), event: 'fremd' });
  log('db_error', { obj: { detail: 'geheim' }, nan: NaN } as unknown as LogFields);
  assert.equal(lines.length, 2);
  const [a, b] = lines.map((l) => JSON.parse(l) as Record<string, unknown>);
  assert.match(String(a!.t), /^\d{4}-\d{2}-\d{2}T/);
  assert.deepEqual({ ...a, t: 0 }, { t: 0, event: 'run_start', run_id: 'abc', n: 3, ok: true, none: null, text: 'too_long', edge: 'y'.repeat(200) });
  assert.deepEqual({ ...b, t: 0 }, { t: 0, event: 'db_error', obj: 'not_a_scalar', nan: null });
});

test('Fehler-Code: nur feste Codes, nie der Text einer Ausnahme', () => {
  assert.equal(codeOf(new KernError('db', 'db_42501')), 'db_42501');
  assert.equal(codeOf(new Error('Zeile (Erika, 1200) abgelehnt')), 'internal_error');
  assert.equal(codeOf(new KernError('db', 'Text mit Leerzeichen')), 'internal_error');
});

const env = {
  DB_POSTGRESDB_DATABASE: 'd', DB_POSTGRESDB_USER: 'u', DB_POSTGRESDB_PASSWORD: 'test-fake-p', ANTHROPIC_API_KEY: 'test-fake-k',
  TELEGRAM_BOT_TOKEN: 'test-fake-b', OWNER_CHAT_ID: '900501', KERN_SECRET: 'test-fake-secret-with-32-characters',
};

test('Einstellungen: Standards des Vertrags', () => {
  const c = loadConfig(env);
  assert.deepEqual(
    { db: [c.db.host, c.db.port, c.db.timeZone, c.db.trust], model: c.modelUrl, tg: c.tgUrl, card: c.cardUrl, keep: c.keepAliveHours, at: [c.host, c.port], agents: c.agents, crons: c.crons },
    { db: ['127.0.0.1', 5432, 'Europe/Berlin', undefined], model: 'https://api.anthropic.com', tg: 'https://api.telegram.org', card: 'http://127.0.0.1:8085', keep: 24, at: ['127.0.0.1', 8095], agents: [], crons: [] });
  assert.match(c.packagesDir.replaceAll('\\', '/'), /\/packages$/);
});

test('Einstellungen: Listen, Rollen-Passwörter, Zahlen', () => {
  const c = loadConfig({ ...env, KERN_AGENTS: ' a, b ,', KERN_CRONS: 'x.y, z.w', CAREER_RW_PASSWORD: 'test-fake-r', KERN_PORT: '9000', LLM_GATEWAY_KEEPALIVE_HOURS: '0.5' });
  assert.deepEqual([c.agents, c.crons, c.port, c.keepAliveHours], [['a', 'b'], ['x.y', 'z.w'], 9000, 0.5]);
  assert.equal(c.db.rolePassword('career_rw'), 'test-fake-r');
  assert.equal(c.db.rolePassword('career_ro'), undefined);
  assert.equal(loadConfig({ ...env, KERN_AGENTS: 'a,*' }).agents, '*');
  // Ein Stern schlösse jeden später gebauten Zeitplan ein, dessen n8n-Fassung noch läuft.
  assert.throws(() => loadConfig({ ...env, KERN_CRONS: 'x.y,*' }), (e: KernError) => e.kind === 'config' && e.code === 'invalid_kern_crons');
});

test('KERN_CRONS_READY grenzt nur ein: ohne Angabe gilt KERN_CRONS, leer gibt nichts frei, fremde Schlüssel schalten nichts ein', () => {
  for (const [ready, crons] of [[undefined, ['x.y', 'z.w']], ['', []], [' , ', []], ['z.w', ['z.w']], ['z.w, a.b ,x.y', ['x.y', 'z.w']], ['a.b', []]] as const) {
    assert.deepEqual(loadConfig({ ...env, KERN_CRONS: 'x.y,z.w', KERN_CRONS_READY: ready }).crons, crons, String(ready));
  }
  assert.deepEqual(loadConfig({ ...env, KERN_CRONS_READY: 'x.y' }).crons, []);
  assert.throws(() => loadConfig({ ...env, KERN_CRONS: 'x.y', KERN_CRONS_READY: 'x.y,*' }), (e: KernError) => e.kind === 'config' && e.code === 'invalid_kern_crons_ready');
});

test('Eingang: nur mit KERN_INGRESS=on, der Google-Schlüssel ist wahlfrei', () => {
  const got = (more: Record<string, string>) => { const c = loadConfig({ ...env, ...more }); return [c.ingress, c.googleApiKey]; };
  assert.deepEqual([got({}), got({ KERN_INGRESS: ' ' }), got({ KERN_INGRESS: 'off' }), got({ KERN_INGRESS: 'on', GOOGLE_API_KEY: 'test-fake-g' })],
    [[false, undefined], [false, undefined], [false, undefined], [true, 'test-fake-g']]);
});

test('Übersicht: nur mit KERN_APP=on, am festen Port; ein fehlender oder falscher Pfad hält den Bot nicht auf', () => {
  const path = 'app-11111111-2222-4333-8444-555555555555';
  const got = (more: Record<string, string | undefined>) => loadConfig({ ...env, ...more }).app;
  for (const off of [{}, { KERN_APP: ' ' }, { KERN_APP: 'off' }]) assert.equal(got({ ...off, KERN_APP_PATH: path }), null);
  assert.deepEqual(got({ KERN_APP: 'on', KERN_APP_PATH: ` ${path} ` }), { path, port: 5678 });
  for (const bad of ['', 'app-', '__APP_PATH__', `${path}/x`, `../${path}`, `${path.slice(0, -1)}G`, path.slice(4)]) assert.deepEqual(got({ KERN_APP: 'on', KERN_APP_PATH: bad }), { path: null, port: 5678 }, bad);
});

test('Konto des Owners: Mit Eingang darf es fehlen, denn gekoppelt wird über den Dienst selbst; ohne Eingang und bei falschem Wert bleibt es ein Fehler', () => {
  const owner = (ingress: string, id: string | undefined) => loadConfig({ ...env, KERN_INGRESS: ingress, OWNER_CHAT_ID: id }).ownerChatId;
  assert.deepEqual([owner('on', undefined), owner('on', ' '), owner('on', '900501')], ['', '', '900501']);
  for (const [ingress, id, code] of [['off', undefined, 'missing_owner_chat_id'], ['off', '', 'missing_owner_chat_id'], ['on', 'erika', 'invalid_owner_chat_id']] as const) {
    assert.throws(() => owner(ingress, id), (e: KernError) => e.kind === 'config' && e.code === code, `${ingress} ${id}`);
  }
});

test('Einstellungen: ein Fehler nennt nur den Namen', () => {
  for (const name of Object.keys(env)) {
    assert.throws(() => loadConfig({ ...env, [name]: '  ' }), (e: KernError) => e.kind === 'config' && e.code === `missing_${name.toLowerCase()}`);
  }
  for (const [name, value] of Object.entries({
    KERN_SECRET: 'zu-kurz', OWNER_CHAT_ID: 'erika', KERN_PORT: '99999', DB_POSTGRESDB_PORT: '54x', HOUSEHOLD_TIMEZONE: 'Mond/Krater', TELEGRAM_API_URL: 'ftp://x', LLM_GATEWAY_KEEPALIVE_HOURS: '-1', KERN_INGRESS: 'ja', KERN_APP: 'ja',
  })) {
    assert.throws(() => loadConfig({ ...env, [name]: value }), (e: KernError) => e.code === `invalid_${name.toLowerCase()}` && !e.message.includes(value));
  }
});

test('Einstellungen: Zugangsdaten der Pakete, leer gilt als nicht eingerichtet', () => {
  const c = loadConfig({ ...env, DEMO_TOKEN: ' test-fake-token ', DEMO_LEER: '  ' });
  assert.deepEqual([c.packageSecret('DEMO_TOKEN'), c.packageSecret('DEMO_LEER'), c.packageSecret('DEMO_FEHLT')], ['test-fake-token', undefined, undefined]);
});
