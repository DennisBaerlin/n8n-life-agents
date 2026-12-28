// Zeitplan-Ausdruck (Grammatik von core.fn_config_cron_valid) und der nächste Termin in der Zeitzone des Haushalts. Rein, ohne Uhr.
import { KernError } from './types.ts';

export interface CronSpec {
  minute: ReadonlySet<number>; hour: ReadonlySet<number>; day: ReadonlySet<number>; month: ReadonlySet<number>; weekday: ReadonlySet<number>;
  // Feste Stunde: Zeit auf der Uhr zählt. Stern oder Schritt: echte Minuten zählen. Wirkt nur bei der Zeitumstellung.
  hourIsFixed: boolean;
  dayAny: boolean;
  weekdayAny: boolean;
}

const MINUTE = 60_000;
const DAY = 86_400_000;
// 29. Februar über ein ausgelassenes Schaltjahr hinweg (2096 bis 2104) liegt am weitesten auseinander.
const SEARCH_DAYS = 8 * 366 + 2;

const invalid = (): KernError => new KernError('definition', 'cron_invalid');

function parseField(field: string, min: number, max: number): Set<number> {
  const values = new Set<number>();
  for (const part of field.split(',')) {
    const m = /^(?:(\*)|([0-9]{1,2})(?:-([0-9]{1,2}))?)(?:\/([0-9]{1,2}))?$/.exec(part);
    if (!m) throw invalid();
    const step = m[4] === undefined ? 1 : Number(m[4]);
    const from = m[1] ? min : Number(m[2]);
    // '5/15' heißt wie bei n8n: ab 5 alle 15 bis zum Ende des Felds.
    const to = m[1] ? max : m[3] !== undefined ? Number(m[3]) : m[4] !== undefined ? max : from;
    if (step < 1 || from < min || to > max || from > to) throw invalid();
    for (let v = from; v <= to; v += step) values.add(v);
  }
  return values;
}

export function parseCron(expr: string): CronSpec {
  let fields = expr.replace(/^[ \t]+|[ \t]+$/g, '').split(/[ \t]+/);
  // Sechs Felder nimmt die Datenbank an, wenn vorn eine feste Sekunde steht. Der Kern prüft je Minute, die Sekunde entfällt.
  if (fields.length === 6) {
    if (!/^[0-9]{1,2}$/.test(fields[0]!) || Number(fields[0]) > 59) throw invalid();
    fields = fields.slice(1);
  }
  if (fields.length !== 5) throw invalid();
  const [minute, hour, day, month, weekday] = fields as [string, string, string, string, string];
  const days = parseField(day, 1, 31);
  const weekdays = new Set([...parseField(weekday, 0, 7)].map((d) => d % 7));
  return {
    minute: parseField(minute, 0, 59), hour: parseField(hour, 0, 23), day: days, month: parseField(month, 1, 12), weekday: weekdays,
    hourIsFixed: !/[*/]/.test(hour), dayAny: days.size === 31, weekdayAny: weekdays.size === 7,
  };
}

const formats = new Map<string, Intl.DateTimeFormat>();
// Uhrzeit der Zone zum Zeitpunkt t, als Millisekunden gerechnet, als wäre sie UTC.
export function wallClock(t: number, timeZone: string): number {
  let format = formats.get(timeZone);
  if (!format) {
    format = new Intl.DateTimeFormat('en-US', { timeZone, hourCycle: 'h23', year: 'numeric', month: 'numeric', day: 'numeric', hour: 'numeric', minute: 'numeric', second: 'numeric' });
    formats.set(timeZone, format);
  }
  const p: Record<string, number> = {};
  for (const { type, value } of format.formatToParts(t)) p[type] = Number(value);
  return Date.UTC(p.year!, p.month! - 1, p.day!, p.hour!, p.minute!, p.second!);
}

// Termine eines Kalendertags (Mitternacht als UTC gerechnet), aufsteigend.
function termsOf(day: number, spec: CronSpec, timeZone: string): number[] {
  const offset = (t: number): number => wallClock(t, timeZone) - t;
  let [lo, hi] = [day - DAY, day + 2 * DAY];
  const before = offset(lo);
  const after = offset(hi);
  // Erste Minute mit der neuen Verschiebung; ohne Umstellung liegt sie hinter dem Tag.
  if (before !== after) {
    while (hi - lo > MINUTE) {
      const mid = Math.floor((lo + hi) / 2 / MINUTE) * MINUTE;
      if (offset(mid) === before) lo = mid; else hi = mid;
    }
  }
  const change = hi;
  const terms = new Set<number>();
  for (const hour of spec.hour) {
    for (const minute of spec.minute) {
      const wall = day + (hour * 60 + minute) * MINUTE;
      const old = wall - before < change;
      const now = wall - after >= change;
      if (old) terms.add(wall - before);
      if (now && !(old && spec.hourIsFixed)) terms.add(wall - after);
      // Übersprungen: die erste Minute nach der Umstellung.
      if (!old && !now && spec.hourIsFixed) terms.add(change);
    }
  }
  return [...terms].sort((a, b) => a - b);
}

// Erster Termin nach after. Ein Ausdruck, der nie zutrifft (30. Februar), wirft cron_never.
export function nextAfter(spec: CronSpec, timeZone: string, after: Date): Date {
  const start = Math.floor(wallClock(after.getTime(), timeZone) / DAY) * DAY;
  // Einen Tag früher beginnen: Eine Umstellung kurz nach Mitternacht stellt die Uhr auf gestern zurück.
  for (let i = -1; i <= SEARCH_DAYS; i++) {
    const day = start + i * DAY;
    const date = new Date(day);
    if (!spec.month.has(date.getUTCMonth() + 1)) continue;
    const byDay = spec.day.has(date.getUTCDate());
    const byWeekday = spec.weekday.has(date.getUTCDay());
    // Sind Tag und Wochentag beide eingeschränkt, genügt einer.
    if (spec.dayAny || spec.weekdayAny ? !(byDay && byWeekday) : !(byDay || byWeekday)) continue;
    for (const t of termsOf(day, spec, timeZone)) if (t > after.getTime()) return new Date(t);
  }
  throw new KernError('definition', 'cron_never');
}

// Ersatz für core.fn_in_reminder_window ohne Datenbank: das Standard-Fenster, damit ein Ausfall am Tag hörbar bleibt.
export function quietByClock(now: number, timeZone: string): boolean {
  const hour = new Date(wallClock(now, timeZone)).getUTCHours();
  return hour < 10 || hour >= 20;
}
