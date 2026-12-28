// Prüfrhythmus eines Wächters in Worten („alle 2 Wochen“). Zwilling von Get-MonitorEveryJs (scripts/build/lib/monitor_helpers.ps1).
import type { CardLine } from '../../../../provisioning/kern/src/types.ts';

// Ausgeschrieben, damit der Abgleich mit dem Textkatalog jeden Schlüssel sieht.
const KEYS: Record<string, readonly [one: string, many: string]> = {
  hour: ['core.tpl.monitor_every_hour_one', 'core.tpl.monitor_every_hour_many'],
  day: ['core.tpl.monitor_every_day_one', 'core.tpl.monitor_every_day_many'],
  week: ['core.tpl.monitor_every_week_one', 'core.tpl.monitor_every_week_many'],
  month: ['core.tpl.monitor_every_month_one', 'core.tpl.monitor_every_month_many'],
  year: ['core.tpl.monitor_every_year_one', 'core.tpl.monitor_every_year_many'],
};

// Was nicht wie „2 weeks“ aussieht, steht als Rohtext auf der Karte.
export function every(label: string, interval: string): CardLine {
  const m = /^\s*(\d{1,4})\s*(hour|day|week|month|year)s?\s*$/i.exec(interval);
  if (!m) return { label, kind: 'tpl', value: 'core.tpl.monitor_every', params: { interval } };
  const n = Number(m[1]);
  const [one, many] = KEYS[m[2]!.toLowerCase()]!;
  return n === 1 ? { label, kind: 'tpl', value: one, params: {} } : { label, kind: 'tpl', value: many, params: { n } };
}
