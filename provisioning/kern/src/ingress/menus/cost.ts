// KI-Kosten (/costs). Vorlage: packages/core/build/workflows/core.sub_send_cost_report.ps1. Die Datenbank rechnet, hier wird gesetzt.
import { escapeHtml } from '../../telegram.ts';
import type { Renderer } from '../../types.ts';
import { orLog, withTexts } from './menu.ts';
import type { MenuDeps } from './menu.ts';

type Num = number | string | null;
export interface CostReport {
  ok?: boolean; reason?: string; data_since?: string | null;
  periods?: { d7: { total_usd: Num; avg_per_day_usd: Num; change_pct: number | null }; d30: { total_usd: Num; projected_month_usd: Num; days_covered: number; unpriced_requests: number } };
  converted?: { currency: string; as_of: string; d7_total: Num; d30_total: Num; projected_month: Num } | null;
  by_workflow?: { workflow?: string; other?: boolean; usd_d7: Num; usd_d30: Num }[];
  by_model?: { model: string; usd_d7: Num; usd_d30: Num }[];
  kinds_d7?: { kind: string; usd: Num; pct: Num }[];
  insights?: { cold_starts_d7?: number; cold_start_usd_d7?: Num; top_day?: string | null; top_day_usd?: Num; cache_hit_pct_d7?: number | null };
}

// Spalten für die Handy-Breite von etwa 32 Zeichen: Name 15, 7 Tage 7, 30 Tage 8.
const cells = (name: string, d7: string, d30: string): string => `${name.length > 15 ? `${name.slice(0, 14)}.` : name.padEnd(15)} ${d7.padStart(7)} ${d30.padStart(8)}`;
const modelName = (id: string): string => {
  const s = id.replace(/^claude-/, '').replace(/-(\d+)-(\d+)$/, ' $1.$2').replace(/-(\d+)$/, ' $1');
  return s.charAt(0).toUpperCase() + s.slice(1);
};

// labels: Kurzname eines Ablaufs -> Anzeige-Name. Rückgabe ist HTML.
export function costMessage(rep: CostReport, labels: Record<string, string>, r: Renderer): string {
  const t = (key: string, params?: Record<string, string | number>): string => escapeHtml(r.fill(`core.cost.${key}`, params));
  if (rep.ok !== true || !rep.periods) return rep.reason === 'owner_only' ? escapeHtml(r.text('core.toast.owner_only')) : t('load_failed');
  const lines = [`💰 <b>${t('title')}</b>`, ''];
  if (!rep.data_since) return [...lines, t('empty')].join('\n');

  const money = (v: Num | undefined, currency = 'USD'): string => r.money(v ?? 0, currency);
  const { d7, d30 } = rep.periods;
  const change = typeof d7.change_pct === 'number' ? ` · ${t('change', { pct: `${d7.change_pct > 0 ? '+' : ''}${d7.change_pct}` })}` : '';
  lines.push(t('d7', { total: money(d7.total_usd), avg: money(d7.avg_per_day_usd) }) + change, t('d30', { total: money(d30.total_usd), projected: money(d30.projected_month_usd) }));
  const c = rep.converted;
  if (c) {
    const currency = new Intl.DisplayNames([r.locale], { type: 'currency' }).of(c.currency) ?? c.currency;
    lines.push(t('converted', { currency, date: r.date(c.as_of), d7: money(c.d7_total, c.currency), d30: money(c.d30_total, c.currency), projected: money(c.projected_month, c.currency) }));
  }
  if (d30.days_covered < 30) lines.push(`<i>${t('coverage', { date: r.date(rep.data_since), days: d30.days_covered })}</i>`);

  const table = (title: string, rows: { name: string; usd_d7: Num; usd_d30: Num }[]): string[] => (rows.length ? [`<pre>${escapeHtml([
    cells(r.text(title), r.text('core.cost.col_7'), r.text('core.cost.col_30')), ...rows.map((x) => cells(x.name, r.num(x.usd_d7 ?? 0, 2), r.num(x.usd_d30 ?? 0, 2)))].join('\n'))}</pre>`] : []);
  const workflowName = (name = ''): string => { const short = name.replace(/^(agent|core)\./, '').replace(/[.-]/g, '_'); return labels[short] ?? short; };
  const workflows = table('core.cost.by_workflow', (rep.by_workflow ?? []).map((x) => ({ ...x, name: x.other ? r.text('core.cost.other') : workflowName(x.workflow) })));
  if (workflows.length) lines.push('', ...workflows);
  lines.push(...table('core.cost.by_model', (rep.by_model ?? []).map((x) => ({ ...x, name: modelName(x.model) }))));
  const kinds = (rep.kinds_d7 ?? []).filter((k) => Number(k.usd) > 0);
  if (kinds.length) lines.push(`<b>${t('kinds')}</b>`, kinds.map((k) => `${t(`kind.${k.kind}`)} ${k.pct} %`).join(' · '));

  const i = rep.insights ?? {};
  const notes = [
    ...(i.cold_starts_d7 ? [t('cold_starts', { n: i.cold_starts_d7, usd: money(i.cold_start_usd_d7) })] : []),
    ...(i.top_day ? [t('top_day', { date: r.date(i.top_day), usd: money(i.top_day_usd) })] : []),
    ...(typeof i.cache_hit_pct_d7 === 'number' ? [t('cache_hit', { pct: i.cache_hit_pct_d7 })] : []),
    ...(d30.unpriced_requests > 0 ? [t('unpriced', { n: d30.unpriced_requests })] : []),
  ];
  if (notes.length) lines.push('', `💡 <b>${t('insights')}</b>`, ...notes.map((n) => `• ${n}`));
  return [...lines, '', `<i>${t('footer')}</i>`].join('\n');
}

export async function sendCost(d: MenuDeps, chatId: string): Promise<void> {
  const host = d.db.as('host');
  const rep = await orLog(d, 'menu_cost', host.fn<CostReport>('core.fn_get_llm_cost_report', { chat_id: chatId })) ?? {};
  // Jedes Paket darf seinen Abläufen Anzeige-Namen geben; fehlt die Sprache des Betrachters, gilt Englisch.
  const labels = rep.ok !== true ? [] : await host.many<{ short: string; text: string }>(`SELECT DISTINCT ON (x.key) split_part(x.key, '.wf.', 2) AS short, x.text
    FROM core.ui_texts x, (SELECT agent.fn_person_lang(agent.fn_resolve_sender($1::bigint)->>'person_id')->>'lang' AS lang) l
    WHERE x.key LIKE '%.wf.%' AND x.lang IN (l.lang, 'en') ORDER BY x.key, x.lang = l.lang DESC`, [chatId]);
  const names = Object.fromEntries(labels.map((l) => [l.short, l.text]));
  await d.tg.sendText(chatId, await withTexts(d, chatId, (r) => costMessage(rep, names, r)), { html: true });
}
