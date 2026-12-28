// Erinnerungs-Menü (/reminders): Zeitplan und Schalter je Erinnerung. Vorlage: packages/core/build/workflows/core.sub_send_reminders_menu.ps1.
import { existsSync, readdirSync, readFileSync } from 'node:fs';
import type { InlineButton, Renderer } from '../../types.ts';
import { orLog, sendMenu } from './menu.ts';
import type { Menu, MenuDeps } from './menu.ts';

interface Item { key: string; package: string; personal: boolean }
interface Labels { list?: string[]; person?: Record<string, unknown>; mandatory?: string[] }
export interface ReminderState {
  ok?: boolean; viewer_role?: string | null; pause_until?: string | null;
  reminders?: { key: string; active: boolean; mandatory: boolean; enabled: boolean; schedule: string | null }[];
}
export interface ReminderSettings { pause_days: string; win_from: string; win_until: string }

const PACKAGES = new URL('../../../../../packages/', import.meta.url);
let known: Item[] | undefined;
// Alle Pakete im Baum, nicht nur die installierten: Das Menü zeigt auch, was noch nicht dabei ist.
function items(): Item[] {
  if (known) return known;
  const names = readdirSync(PACKAGES).filter((name) => existsSync(new URL(`${name}/manifest.json`, PACKAGES)));
  return known = names.sort((a, b) => Number(b === 'core') - Number(a === 'core') || (a < b ? -1 : 1)).flatMap((name) => {
    const { list = [], person = {}, mandatory = [] } = (JSON.parse(readFileSync(new URL(`${name}/manifest.json`, PACKAGES), 'utf8')) as { cron_labels?: Labels }).cron_labels ?? {};
    const item = (personal: boolean) => (key: string): Item => ({ key, package: name, personal });
    return [...list.map(item(false)), ...Object.keys(person).filter((key) => key !== '_comment').map(item(true)), ...mandatory.map(item(false))];
  });
}

function schedule(expr: string | null, r: Renderer): string {
  if (!expr) return '';
  const [minute = '', hour = '', days = '', month = '', weekday = ''] = expr.trim().split(/\s+/);
  const as = (kind: string, params: Record<string, string>): string => r.fill(`core.reminders.sched_${kind}`, params);
  const custom = as('custom', { expr });
  if (!/^\d+$/.test(minute) || !/^\d+$/.test(hour)) return custom;
  const time = `${hour.padStart(2, '0')}:${minute.padStart(2, '0')}`;
  if (days === '*') return month !== '*' ? custom : weekday === '*' ? as('daily', { time }) : weekday === '1-5' ? as('weekdays', { time }) : custom;
  if (weekday !== '*') return custom;
  const on = { days: days.split(',').join('./'), time };
  return month === '*' ? as('monthly', on) : /^(1,4,7,10|2,5,8,11|3,6,9,12)$/.test(month) ? as('quarterly', on) : custom;
}

export function remindersMenu(state: ReminderState, cfg: ReminderSettings, r: Renderer): Menu {
  const t = (key: string, params?: Record<string, string>): string => r.fill(`core.reminders.${key}`, params);
  // Nach einem Lesefehler keine Knöpfe: Der Owner sähe sonst die Sicht eines Mitglieds, alles „nicht installiert“.
  if (state.ok !== true) return { text: `${t('title')}\n\n${t('load_failed')}`, buttons: [] };
  const owner = state.viewer_role === 'owner';
  const lines = [t('title'), '', t(owner ? 'intro_owner' : 'intro_member'), ''];
  if (state.pause_until) {
    const until = new Date(`${state.pause_until}T12:00:00Z`).toLocaleDateString(r.locale, { day: '2-digit', month: '2-digit', timeZone: 'UTC' });
    lines.push(t('pause_active', { until }), '');
  }
  const buttons: InlineButton[][] = [[state.pause_until ? { text: t('pause_off_btn'), data: 'rem:pause:off:m' } : { text: t('pause_btn', { days: cfg.pause_days }), data: 'rem:pause:on:m' }]];
  let usable = false;
  for (const it of items()) {
    if (!owner && !it.personal) continue;
    const row = state.reminders?.find((x) => x.key === it.key);
    const label = r.text(`${it.package}.cron.${it.key}.label`) + (owner && it.personal ? ` (${t('for_you')})` : '');
    const button = (text: string): void => { buttons.push([{ text, data: `rem:${row?.enabled ? 'off' : 'on'}:${it.key}:m` }]); };
    if (!row?.active) {
      button(`${label} - ${t('not_installed')}`);
      lines.push(`🔕 ${label} - ${t('not_installed')}`);
      continue;
    }
    usable = true;
    const when = schedule(row.schedule, r);
    const icon = row.mandatory ? '🔒' : row.enabled ? '🔔' : '🔕';
    const now = t(row.mandatory ? 'mandatory' : row.enabled ? 'state_on' : 'state_off');
    button(`${icon} ${label}: ${now}`);
    lines.push(`${icon} ${label}${when ? ` - ${when}` : ''} - ${now}`);
  }
  if (!usable) lines.push(t('empty'));
  lines.push('', t('window', { from: cfg.win_from, until: cfg.win_until }));
  if (owner) lines.push(t('monitor_note'));
  return { text: lines.join('\n'), buttons };
}

export async function sendReminders(d: MenuDeps, chatId: string): Promise<void> {
  const host = d.db.as('host');
  // Fehlt eine Einstellung, scheitert das Menü laut, statt erfundene Werte zu zeigen.
  const cfg = (await host.one<ReminderSettings>(`SELECT core.fn_config_require('core', 'general', 'proactive_pause_days') AS pause_days,
    core.fn_config_require('core', 'general', 'reminders_from') AS win_from, core.fn_config_require('core', 'general', 'reminders_until') AS win_until`))!;
  const state = await orLog(d, 'menu_reminders', host.one<{ r: ReminderState }>('SELECT core.fn_reminders_overview($1) AS r', [chatId]));
  await sendMenu(d, chatId, (r) => remindersMenu(state?.r ?? {}, cfg, r));
}
