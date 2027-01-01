// Stündliche Prüfung aller fälligen Wächter: Werte aus dem Netz holt der Zeitplan, alles andere samt der Entscheidung die Datenbank. Eine Nachricht
// je Lauf, ohne Modell formuliert.
import { defineCron, KernError } from '../../../../provisioning/kern/src/types.ts';
import type { CronResult, Json, JsonObject, Renderer } from '../../../../provisioning/kern/src/types.ts';
import { packageKnowledge } from '../lib/manifests.ts';
import { modelId } from '../lib/model_id.ts';
import { webValue } from '../lib/monitor_value.ts';
import { noteProactiveTurn } from '../lib/proactive_note.ts';

const { advisorDomains, advisorPackage } = packageKnowledge();
const KEYS = ['core.monitor.title', 'core.monitor.fired', 'core.monitor.date_reached', 'core.monitor.drawdown', 'core.monitor.threshold', 'core.monitor.threshold_previous', 'core.enum.comparator.gte', 'core.enum.comparator.lte', 'core.monitor.source',
  'core.monitor.source_as_of', 'core.monitor.action', 'core.monitor.advisor_hint', 'core.monitor.info', 'core.monitor.date_warning', 'core.monitor.value_as_of', 'core.monitor.problems',
  'core.monitor.problem', 'core.monitor.repair', 'core.monitor.fired_note', ...new Set(advisorDomains.map((d) => `${advisorPackage(d)}.package.name`))];

// Rückgabe von agent.fn_monitor_evaluate; leere Angaben fehlen.
interface Entry { id: number; label: string; domain: string; unit?: string; as_of?: string; due_date?: string; action_note?: string }
interface Fired extends Entry { trigger_type: string; value?: number; source_url?: string; comparator?: string; threshold_value?: number; drawdown_observed?: number; reference_value?: number; previous_value?: number }
interface Info extends Entry { kind: string; value?: number; days_left?: number }
interface Problem extends Entry { fail_streak: number; reason?: string; first_fail?: string }
interface Evaluated { checked: number; in_window: boolean; fired: Fired[]; info: Info[]; problems: Problem[] }

function message(r: Renderer, { fired, info, problems }: Evaluated): string {
  // Werte mit bis zu sechs Nachkommastellen, ohne erzwungene Nullen.
  const num = (v: number | undefined): string => (v === undefined ? '-' : v.toLocaleString(r.locale, { maximumFractionDigits: 6 }));
  const amount = (v: number | undefined, unit?: string): string => num(v) + (unit ? ` ${unit}` : '');
  const detail = (f: Fired): string => {
    if (f.trigger_type === 'date') return r.fill('core.monitor.date_reached', { date: r.date(f.due_date) });
    if (f.trigger_type === 'drawdown') return r.fill('core.monitor.drawdown', { pct: num(f.drawdown_observed), reference: amount(f.reference_value, f.unit), value: amount(f.value, f.unit) });
    return r.fill(f.previous_value === undefined ? 'core.monitor.threshold' : 'core.monitor.threshold_previous',
      { value: amount(f.value, f.unit), comparator: r.text(f.comparator === 'lte' ? 'core.enum.comparator.lte' : 'core.enum.comparator.gte'), threshold: num(f.threshold_value), previous: num(f.previous_value) });
  };
  const lines = [r.text('core.monitor.title')];
  if (fired.length) lines.push('', r.text('core.monitor.fired'));
  for (const f of fired) {
    lines.push(`• ${f.label}: ${detail(f)}`);
    if (f.source_url) lines.push(`  ${r.fill(f.as_of ? 'core.monitor.source_as_of' : 'core.monitor.source', { url: f.source_url, date: r.date(f.as_of) })}`);
    if (f.action_note) lines.push(`  ${r.fill('core.monitor.action', { note: f.action_note })}`);
    const pkg = advisorPackage(f.domain);
    if (pkg) lines.push(`  -> ${r.fill('core.monitor.advisor_hint', { package: r.text(`${pkg}.package.name`) })}`);
  }
  if (info.length) lines.push('', r.text('core.monitor.info'));
  for (const i of info) {
    const what = i.kind === 'date_warning' ? r.fill('core.monitor.date_warning', { days: num(i.days_left), date: r.date(i.due_date) })
      : (i.value === undefined ? '-' : amount(i.value, i.unit)) + (i.as_of ? ` ${r.fill('core.monitor.value_as_of', { date: r.date(i.as_of) })}` : '');
    lines.push(`• ${i.label}: ${what}${i.action_note ? ` - ${i.action_note}` : ''}`);
  }
  if (problems.length) lines.push('', r.text('core.monitor.problems'));
  for (const p of problems) {
    lines.push(`• ${p.label}: ${r.fill('core.monitor.problem', { since: p.first_fail ? r.date(p.first_fail) : '?', streak: num(p.fail_streak), reason: p.reason ?? '' })}`,
      `  ${r.fill('core.monitor.repair', { label: p.label })}`);
  }
  if (fired.length) lines.push('', r.text('core.monitor.fired_note'));
  return lines.join('\n');
}

// Was Wächter-Agent und Verteiler sich merken, damit „erinnere mich nochmal“ diese Meldung trifft. Ein langer Name oder eine Adresse darin verwürfe
// die ganze Notiz, darum gekürzt; den Rest liest der Agent über die id.
const noteOf = ({ fired, info, problems }: Evaluated): Json => ([['core.monitor.fired', fired], ['core.monitor.info', info], ['core.monitor.problems', problems]] as const)
  .flatMap(([value, entries]) => entries.map((e) => ({ kind: 'tpl', value, params: { id: e.id, label: [...e.label.replaceAll('://', ' ')].slice(0, 80).join(''), ...(e.due_date ? { due_date: e.due_date } : {}) } })));

export default defineCron({
  scheduleKey: 'monitor_triggers',
  // Eigener Schalter statt cron_enable: feature.monitor_triggers, unten gelesen.
  enableKey: null,
  // Je Web-Wächter bis zu zwei Minuten, nacheinander. Eine Grenze zwischen Auswerten und Senden verlöre die Meldung.
  timeoutS: 3000,
  async run(ctx): Promise<CronResult> {
    const host = ctx.db.as('host');
    const flag = await host.one<{ value: string }>("SELECT core.fn_config_require('core', 'feature', 'monitor_triggers') AS value");
    if (flag?.value !== 'true') return { enabled: false };

    const model = await modelId(host, 'core', 'monitor_acquisition');
    const due = await host.many<{ run_ts: string; id: number; prompt: string | null }>(
      "SELECT run_ts::text AS run_ts, id, acquisition_spec->>'prompt' AS prompt FROM agent.fn_monitor_due(now()) WHERE acquisition_method = 'web_search'");
    const observations: Json[] = [];
    for (const t of due) observations.push({ ...(await webValue(ctx, { usageName: 'agent.monitor.cron_check_triggers', model, prompt: t.prompt ?? '' })), trigger_id: t.id });

    // Vor dem Auswerten: Danach gilt ein Wächter als ausgelöst, und nichts darf mehr zwischen ihm und der Nachricht scheitern.
    const texts = await ctx.texts({ keys: KEYS });
    // run_ts: dieselbe Uhr wie bei der Auswahl, auch wenn das Beschaffen Minuten dauerte.
    const r = await ctx.write({ fn: 'agent.fn_monitor_evaluate', role: 'host' }, { now: due[0]?.run_ts ?? null, observations }) as JsonObject & Evaluated;
    const counts = { checked: r.checked, fired: r.fired.length, info: r.info.length, problems: r.problems.length };
    if (!counts.fired && !counts.info && !counts.problems) return { ...counts, sent: false };

    try {
      await ctx.tg.sendText(ctx.ownerChatId, message(texts, r), { once: true, ...(r.in_window === true ? {} : { silent: true }) });
    } catch (cause) {
      await ctx.write({ fn: 'agent.fn_monitor_reset_unsent', role: 'host' }, { trigger_ids: r.fired.map((f) => f.id), problem_ids: r.problems.map((p) => p.id), info_ids: r.info.map((i) => i.id) });
      throw new KernError('telegram', 'monitor_alert_unsent', { cause });
    }
    await noteProactiveTurn(ctx, { chatId: ctx.ownerChatId, agent: 'agent.monitor', msg: noteOf(r) });
    return { ...counts, sent: true };
  },
});
