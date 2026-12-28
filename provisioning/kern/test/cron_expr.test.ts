// Zeitplan-Ausdrücke: Grammatik, Zeitumstellung, Kalender-Ränder. Rein, ohne Datenbank (Abgleich mit der Datenbank: scheduler.test.ts).
import assert from 'node:assert/strict';
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { test } from 'node:test';
import { nextAfter, parseCron, quietByClock, wallClock } from '../src/cron_expr.ts';
import type { KernError } from '../src/types.ts';

const BERLIN = 'Europe/Berlin';
// Die nächsten n Termine ab after, als UTC.
function next(expr: string, after: string, n = 1, zone = BERLIN): string[] {
  const spec = parseCron(expr);
  const out: string[] = [];
  let t = new Date(after);
  for (let i = 0; i < n; i++) { t = nextAfter(spec, zone, t); out.push(t.toISOString().slice(0, 16)); }
  return out;
}

test('Grammatik: gültige und ungültige Ausdrücke', () => {
  const s = parseCron(' 0,30  8-10/2 1 */3 5-7 ');
  assert.deepEqual([[...s.minute], [...s.hour], [...s.day], [...s.month], [...s.weekday]], [[0, 30], [8, 10], [1], [1, 4, 7, 10], [5, 6, 0]]);
  assert.deepEqual([...parseCron('5/15 * * * *').minute], [5, 20, 35, 50]);
  assert.deepEqual([...parseCron('30 0 9 * * *').hour], [9], 'feste Sekunde vorn');
  for (const bad of ['', '* * * *', '60 * * * *', '* 24 * * *', '* * 0 * *', '* * 32 * *', '* * * 13 *', '* * * * 8', '5-3 * * * *', '*/0 * * * *', '*/100 * * * *', 'a * * * *', '1, * * * *', '-1 * * * *', '* * * * MON', '*/5 0 9 * * *', '1.5 * * * *', '* * * * * * *']) {
    assert.throws(() => parseCron(bad), (e: KernError) => e.kind === 'definition' && e.code === 'cron_invalid', bad);
  }
});

test('Tag und Wochentag: beide eingeschränkt heißt eins von beiden', () => {
  // 1. Juni 2026 ist ein Montag.
  assert.deepEqual(next('0 12 15 6 1', '2026-06-01T10:00:00Z', 4), ['2026-06-08T10:00', '2026-06-15T10:00', '2026-06-22T10:00', '2026-06-29T10:00']);
  assert.deepEqual(next('0 12 16 6 1', '2026-06-15T10:00:00Z', 2), ['2026-06-16T10:00', '2026-06-22T10:00']);
  assert.deepEqual(next('0 12 * * 0', '2026-06-01T00:00:00Z'), next('0 12 * * 7', '2026-06-01T00:00:00Z'));
  assert.deepEqual(next('0 12 16 6 *', '2026-06-01T00:00:00Z'), ['2026-06-16T10:00']);
});

test('Der nächste Termin liegt immer nach dem Ausgangspunkt', () => {
  assert.deepEqual(next('0 10 * * *', '2026-06-01T08:00:00.000Z'), ['2026-06-02T08:00']);
  assert.deepEqual(next('0 10 * * *', '2026-06-01T07:59:59.999Z'), ['2026-06-01T08:00']);
});

test('März in Berlin (02:00 wird 03:00)', () => {
  // Feste Stunde: Der übersprungene Termin läuft in der ersten Minute danach, am Tag darauf wieder normal.
  assert.deepEqual(next('30 2 * * *', '2026-03-28T00:00:00Z', 3), ['2026-03-28T01:30', '2026-03-29T01:00', '2026-03-30T00:30']);
  // Übersprungen und regulär fallen auf dieselbe Minute: ein Termin.
  assert.deepEqual(next('0 2,3 * * *', '2026-03-29T00:30:00Z', 2), ['2026-03-29T01:00', '2026-03-30T00:00']);
  // Stern und Schritt: echte Minuten, die Lücke gibt es nicht.
  assert.deepEqual(next('30 * * * *', '2026-03-29T00:00:00Z', 3), ['2026-03-29T00:30', '2026-03-29T01:30', '2026-03-29T02:30']);
  assert.deepEqual(next('0 */2 * * *', '2026-03-28T23:30:00Z', 2), ['2026-03-29T02:00', '2026-03-29T04:00']);
});

test('Oktober in Berlin (03:00 wird 02:00)', () => {
  assert.deepEqual(next('30 2 * * *', '2026-10-24T12:00:00Z', 2), ['2026-10-25T00:30', '2026-10-26T01:30']);
  assert.deepEqual(next('30 * * * *', '2026-10-25T00:00:00Z', 3), ['2026-10-25T00:30', '2026-10-25T01:30', '2026-10-25T02:30']);
  assert.deepEqual(next('*/20 2/12 * * *', '2026-10-25T00:00:00Z', 6), ['2026-10-25T00:20', '2026-10-25T00:40', '2026-10-25T01:00', '2026-10-25T01:20', '2026-10-25T01:40', '2026-10-25T13:00']);
});

test('Zone ohne Umstellung und Umstellung um Mitternacht', () => {
  assert.deepEqual(next('30 2 * * *', '2026-03-28T00:00:00Z', 2, 'Asia/Seoul'), ['2026-03-28T17:30', '2026-03-29T17:30']);
  // Kairo stellt am 24.04.2026 um 00:00 auf 01:00.
  assert.deepEqual(next('15 0 * * *', '2026-04-22T23:00:00Z', 2, 'Africa/Cairo'), ['2026-04-23T22:00', '2026-04-24T21:15']);
  // Neufundland stellte bis 2011 um 00:01 zurück: Nach Mitternacht kommt noch einmal 23:30 vom Vortag.
  assert.deepEqual(next('30 * * * *', '2010-11-07T02:30:30Z', 2, 'America/St_Johns'), ['2010-11-07T03:00', '2010-11-07T04:00']);
});

test('29. Februar, Monatsende, Jahreswechsel, nie', () => {
  assert.deepEqual(next('0 0 29 2 *', '2026-01-01T00:00:00Z', 2), ['2028-02-28T23:00', '2032-02-28T23:00']);
  assert.deepEqual(next('0 0 29 2 *', '2096-03-01T00:00:00Z'), ['2104-02-28T23:00']);
  assert.deepEqual(next('0 9 31 * *', '2026-01-31T12:00:00Z', 2), ['2026-03-31T07:00', '2026-05-31T07:00']);
  assert.deepEqual(next('0 0 1 1 *', '2026-06-01T00:00:00Z'), ['2026-12-31T23:00']);
  assert.deepEqual(next('59 23 31 12 *', '2026-06-01T00:00:00Z', 2), ['2026-12-31T22:59', '2027-12-31T22:59']);
  assert.throws(() => next('0 0 30 2 *', '2026-01-01T00:00:00Z'), (e: KernError) => e.code === 'cron_never');
});

// Zweiter, naiver Rechenweg: jede echte Minute ansehen.
test('Abgleich mit dem Minuten-Durchlauf über beide Umstellungen', () => {
  for (const [expr, zone] of [['*/7 * * * *', BERLIN], ['13 */3 * * *', BERLIN], ['5 1/2 * * 0', BERLIN], ['*/30 * * * *', 'Australia/Lord_Howe']] as const) {
    const spec = parseCron(expr);
    for (const start of ['2026-03-27T00:00:00Z', '2026-04-03T00:00:00Z', '2026-10-02T00:00:00Z', '2026-10-24T00:00:00Z']) {
      const from = Date.parse(start);
      const expected: number[] = [];
      for (let t = from + 60_000; t <= from + 4 * 86_400_000; t += 60_000) {
        const wall = new Date(wallClock(t, zone));
        if (spec.minute.has(wall.getUTCMinutes()) && spec.hour.has(wall.getUTCHours()) && spec.weekday.has(wall.getUTCDay())) expected.push(t);
      }
      const got: number[] = [];
      for (let t = nextAfter(spec, zone, new Date(from)).getTime(); t <= from + 4 * 86_400_000; t = nextAfter(spec, zone, new Date(t)).getTime()) got.push(t);
      assert.deepEqual(got, expected, `${expr} ${zone} ab ${start}`);
    }
  }
});

test('Jeder Zeitplan aller Manifeste ist lesbar und trifft die Uhrzeit', () => {
  const dir = join(process.env.KERN_REPO ?? '/repo', 'packages');
  let seen = 0;
  for (const pkg of readdirSync(dir).filter((p) => existsSync(join(dir, p, 'manifest.json')))) {
    const schedule = (JSON.parse(readFileSync(join(dir, pkg, 'manifest.json'), 'utf8')) as { config?: { schedule?: Record<string, { value?: string }> } }).config?.schedule ?? {};
    for (const [key, { value }] of Object.entries(schedule)) {
      if (key.startsWith('_') || !value) continue;
      const spec = parseCron(value);
      const wall = new Date(wallClock(nextAfter(spec, BERLIN, new Date('2026-06-01T00:00:00Z')).getTime(), BERLIN));
      assert.ok(spec.minute.has(wall.getUTCMinutes()) && spec.hour.has(wall.getUTCHours()) && spec.month.has(wall.getUTCMonth() + 1), `${pkg}.${key}`);
      seen++;
    }
  }
  assert.ok(seen >= 16, `nur ${seen} Zeitpläne gefunden`);
});

test('Ohne Datenbank gilt das Fenster 10 bis 20 Uhr in der Zeitzone des Haushalts', () => {
  for (const [utc, zone, quiet] of [['08:59', 'Europe/Berlin', true], ['09:00', 'Europe/Berlin', false], ['18:59', 'Europe/Berlin', false], ['19:00', 'Europe/Berlin', true], ['09:00', 'Asia/Seoul', false], ['11:00', 'Asia/Seoul', true]] as const) {
    assert.equal(quietByClock(Date.parse(`2026-01-15T${utc}:00Z`), zone), quiet, `${utc} ${zone}`);
  }
});
