// Wächter oder Erinnerung anlegen. Der Wert wird vor der Karte einmal so beschafft wie später im Zeitplan; scheitert das, entsteht nichts.
// Zwilling von agent.tool_create_monitor_trigger.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { CardLine, Json, JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { every } from '../lib/check_interval.ts';
import { DATE_HINT, DATE_HINT_FORWARD } from '../lib/date_hint.ts';
import { packageKnowledge } from '../lib/manifests.ts';
import { modelId } from '../lib/model_id.ts';
import { cut, DOMAINS, methodParams, PROBE_COLUMNS, probeLine, rangeLine, triggerDomain, webValue, withUnit } from '../lib/monitor_value.ts';
import type { Probe } from '../lib/monitor_value.ts';

const { advisorDomains, monitorMethods } = packageKnowledge();
const METHODS = Object.entries(monitorMethods).map(([name, m]) => `${name} (package ${m.package}) ${m.paramsDescription}`).join('; ') || 'none in this build';

// Test der Quelle und beide Datums-Angaben in einer Abfrage. agent.fn_resolve_monitor_due lehnt auch ein fehlendes Datum ab, darum das CASE.
const PROBE = `SELECT (r->>'ok')::boolean AND d.err IS NULL AS ok, COALESCE(d.err, r->>'reason') AS reason, r AS observation, ${PROBE_COLUMNS},
    d.chk->>'due_date' AS due_date, d.fchk->>'due_date' AS first_check
  FROM agent.fn_monitor_probe($1::jsonb) r, LATERAL (
    SELECT x.chk, x.fchk, COALESCE(CASE WHEN NOT (x.chk->>'ok')::boolean THEN x.chk->>'reason' END,
             CASE WHEN NOT (x.fchk->>'ok')::boolean THEN 'first_check: ' || replace(x.fchk->>'reason', 'due_date', 'the start date') END) AS err
      FROM (SELECT CASE WHEN ($1::jsonb)->>'trigger_type' = 'date' THEN agent.fn_resolve_monitor_due(($1::jsonb)->>'due_date') ELSE jsonb_build_object('ok', true) END AS chk,
                   CASE WHEN NULLIF(btrim(COALESCE(($1::jsonb)->>'first_check', '')), '') IS NOT NULL THEN agent.fn_resolve_monitor_due(($1::jsonb)->>'first_check')
                        ELSE jsonb_build_object('ok', true) END AS fchk) x) d`;
interface Tested extends Probe { ok: boolean; reason: string | null; observation: JsonObject; due_date: string | null; first_check: string | null }

export default defineWriteTool({
  action: 'the create_monitor_trigger action',
  description: `Create ONE monitoring trigger after the co-design dialogue from trigger_design (load it FIRST; a reminder without day or start skips it, see proposal_reason). The tool TEST-FETCHES the value (probe) before the button confirmation - a failing probe returns ok:false and nothing is created; the probe value appears in the confirmation. trigger_type: threshold (needs comparator gte|lte + threshold_value), drawdown (drawdown_pct 1-99, fires on percent drop from the running peak - for crash detection; the DATABASE sets the peak: with sql send history_sql, the confirmation and the tool result show the peak it found - never name or pass a peak of your own), date (due_date in the form its parameter describes - the database computes the date; optional warn_days_before; acquisition_method none), recurring_info (periodic report/reminder, fires every cycle, never latches). acquisition_method: a PACKAGE method when one fits (ALWAYS prefer it - pass its parameters in acquisition_params as a JSON object string; available: ${METHODS}), sql (acquisition_sql = ONE SELECT returning ONE numeric value, dry-run it via postgres_select first), web_search (acquisition_prompt = precise retrieval prompt naming metric, unit and decimal format; REQUIRES expected_unit; check_interval must be at least 12 hours), none (date/reminder). check_interval is a plain interval like 12 hours, 1 day, 1 week, 1 month. max_jump_pct ONLY for metrics where jumps are implausible (interest rates, exchange rates) - NEVER on crash/drawdown metrics. domain: an advisor domain (${advisorDomains.join(', ')}) for topics of that advisor plan, general otherwise. action_note (German) is sent verbatim in the alert when the trigger fires.`,
  fields: {
    domain: { type: 'string', default: 'general', description: `Domain bucket: ${DOMAINS} (an advisor domain for topics of that advisor plan, general for everything else)` },
    // Setzt der Agent fest, nie das Modell: Mit diesem Paket verschwindet der Wächter.
    package: { type: 'string', required: true, description: 'Package that owns the trigger' },
    label: { type: 'string', required: true, description: 'Short unique trigger label, e.g. Brent over 100 USD' },
    trigger_type: { type: 'string', required: true, description: 'threshold | drawdown | date | recurring_info' },
    acquisition_method: { type: 'string', default: 'none', description: [...Object.keys(monitorMethods), 'sql', 'web_search', 'none'].join(' | ') },
    acquisition_prompt: { type: 'string', description: 'web_search only: the exact retrieval prompt (metric, unit, decimal format, preferred sources)' },
    acquisition_sql: { type: 'string', description: 'sql only: ONE SELECT returning ONE numeric value (dry-run first)' },
    acquisition_params: { type: 'string', description: 'Package method only: the method parameters as a JSON object string (shape: see tool description)' },
    history_sql: { type: 'string', description: 'drawdown with sql only (required there): ONE SELECT returning the dated history of the SAME value as rows (date, value), e.g. all stored prices of the same symbol; the database takes the peak from it. Without stored history: SELECT CURRENT_DATE, (<acquisition_sql>) and the peak starts today' },
    comparator: { type: 'string', description: 'threshold only: gte (fires at or above) or lte (fires at or below)' },
    threshold_value: { type: 'string', description: 'threshold only: the numeric limit' },
    drawdown_pct: { type: 'string', description: 'drawdown only: percent drop from peak that fires, e.g. 20' },
    due_date: { type: 'string', description: `date only: ${DATE_HINT_FORWARD}` },
    warn_days_before: { type: 'string', description: 'date only: non-latching advance warning this many days before due_date' },
    expected_unit: { type: 'string', description: 'Unit the value must be quoted in, e.g. USD/barrel or EUR (REQUIRED for web_search; render label otherwise)' },
    min_plausible: { type: 'string', description: 'Lower plausibility bound - values below count as failed acquisition' },
    max_plausible: { type: 'string', description: 'Upper plausibility bound' },
    max_jump_pct: { type: 'string', description: 'Optional continuity guard: max percent deviation from the last clean value' },
    check_interval: { type: 'string', required: true, description: 'How often to check, e.g. 12 hours / 1 day / 1 week / 1 month' },
    first_check: { type: 'string', description: `Optional day of the FIRST check, which also anchors the rhythm (every Monday = next monday), ${DATE_HINT}; a fixed day of the month = next <day>th with the day exactly as stored or as the user named it, the last day of the month = next 31st; empty = first check right away` },
    action_note: { type: 'string', description: 'German note sent verbatim in the alert: what to do when it fires' },
    proposal_reason: { type: 'string', description: 'Set ONLY when YOU propose day or start because the user gave none: one or two plain sentences in the language of the user saying where your choice comes from. Quote only values a query returned in this turn, never a number you worked out. Empty when the user named day and start.' },
  },
  write: { fn: 'agent.fn_create_monitor_trigger', role: 'host' },
  async params({ proposal_reason, ...input }, ctx) {
    const host = ctx.db.as('host');
    const domain = triggerDomain(ctx, input.domain);
    const method = input.acquisition_method;
    const same = await host.one<{ hit_count: number }>('SELECT hit_count FROM agent.fn_resolve_monitor_trigger($1, $2, false)', [input.label, domain]);
    if (same!.hit_count >= 1) return { ok: false, error: 'A trigger with this label already exists in this domain. Use tool_set_monitor_trigger to change it, or pick a different label.' };

    const acquisition_params = methodParams(input.acquisition_params);
    const observation = method !== 'web_search' ? null
      : await webValue(ctx, { usageName: 'agent.tool_create_monitor_trigger', model: await modelId(host, 'core', 'monitor_acquisition'), prompt: input.acquisition_prompt ?? '' });
    const probe = (await host.one<Tested>(PROBE, [JSON.stringify({
      chat_id: ctx.chatId, trigger_type: input.trigger_type, due_date: input.due_date, first_check: input.first_check, acquisition_method: method, acquisition_sql: input.acquisition_sql, acquisition_params,
      expected_unit: input.expected_unit, min_plausible: input.min_plausible, max_plausible: input.max_plausible, observation,
    })]))!;
    if (!probe.ok) return { ok: false, error: `The check BEFORE approval failed - nothing was created. Reason: ${probe.reason || 'unknown'}. Fix it together with the user (acquisition prompt/sql/acquisition_params, unit, bounds or due_date) and retry.` };
    // Ab hier gelten die aufgelösten Daten: Karte und Schreibvorgang zeigen und speichern denselben Tag.
    return withCard(
      { ...input, chat_id: ctx.chatId, domain, acquisition_method: method, acquisition_params, due_date: probe.due_date ?? input.due_date, first_check: probe.first_check ?? undefined, probe_observation: probe.observation },
      // Nur Erinnerungen kennen einen Vorschlag des Modells. Die Begründung wird nicht gespeichert.
      { probe, reason: ['date', 'recurring_info'].includes(input.trigger_type) ? proposal_reason : undefined });
  },
  card(p, preview, { probe, reason }) {
    const method = p.acquisition_method;
    const lines: CardLine[] = [{ label: 'core.label.label', kind: 'text', value: p.label }];
    if (p.domain !== 'general') lines.push({ label: 'core.label.domain', kind: 'text', value: p.domain });
    lines.push({ label: 'core.label.type', kind: 'enum', enum: 'core.enum.trigger_type', value: p.trigger_type });
    if (p.trigger_type === 'threshold') lines.push({ label: 'core.label.condition', kind: 'tpl', value: 'core.tpl.monitor_threshold',
      params: { op: p.comparator === 'lte' ? '<=' : '>=', value: p.threshold_value, unit: withUnit(p.expected_unit) } });
    // Aus dem Probelauf: bei drawdown Höchststand und Meldegrenze, bei Erinnerungen das Uhrzeit-Fenster.
    const own = (preview.card_lines ?? []) as Json[] as unknown as CardLine[];
    if (p.trigger_type === 'drawdown') lines.push({ label: 'core.label.condition', kind: 'tpl', value: 'core.tpl.monitor_drawdown', params: { pct: p.drawdown_pct } }, ...own);
    if (p.trigger_type === 'date') lines.push(Number(p.warn_days_before) > 0
      ? { label: 'core.label.due', kind: 'tpl', value: 'core.tpl.monitor_due_warn', params: { date: { kind: 'date', value: p.due_date }, days: p.warn_days_before } }
      : { label: 'core.label.due', kind: 'date', value: p.due_date });
    // Ein Termin hat keinen Rhythmus.
    if (p.trigger_type !== 'date') lines.push(every('core.label.check_interval', p.check_interval));
    if (p.first_check) lines.push({ label: 'core.label.first_check', kind: 'date', value: p.first_check });
    if (p.trigger_type !== 'drawdown') lines.push(...own);
    if (reason) lines.push({ label: 'core.label.reason', kind: 'text', value: cut(reason) });
    if (!(reason && method === 'none')) lines.push({ label: 'core.label.source', kind: 'key', value: `${monitorMethods[method]?.package ?? 'core'}.monitor_method.${method}`, fallback: method });
    if (method === 'web_search') lines.push({ label: 'core.label.prompt_start', kind: 'text', value: `"${cut(p.acquisition_prompt ?? '')}"` });
    if (method === 'sql') lines.push({ label: 'core.label.sql_start', kind: 'text', value: cut(p.acquisition_sql ?? '') });
    if (probe.display) lines.push({ kind: 'raw', value: probe.display });
    if (p.min_plausible || p.max_plausible) lines.push(rangeLine(p.min_plausible, p.max_plausible));
    if (p.max_jump_pct) lines.push({ label: 'core.label.jump_guard', kind: 'tpl', value: 'core.tpl.monitor_jump_guard', params: { pct: p.max_jump_pct } });
    if (method !== 'none') lines.push(probeLine('core.label.probe', probe));
    // Ein Vorschlag, dessen Text nur den Namen wiederholt, zeigt ihn nicht zweimal.
    const plain = (text = ''): string => text.trim().toLowerCase();
    if (!(reason && plain(p.action_note) === plain(p.label))) lines.push({ label: 'core.label.action_on_fire', kind: 'text', value: p.action_note });
    if (reason) lines.push({ kind: 'note', value: 'core.note.monitor_proposal' });
    else if ([p.acquisition_prompt, p.acquisition_sql].some((s) => (s ?? '').length > 200)) lines.push({ kind: 'note', value: 'core.note.monitor_full_text' });
    return {
      title: reason ? 'core.hitl.create_monitor_proposal' : 'core.hitl.create_monitor_trigger', card_kind: 'create', lines,
      // Den Grund formuliert das Modell bei jedem Aufruf neu; ohne feste Felder griffe die Sperre nach „Abbrechen“ nicht.
      ...(reason ? { repeat_key: [p.label, p.domain, p.trigger_type, p.check_interval, p.action_note, p.warn_days_before, p.first_check, p.trigger_type === 'date' ? p.due_date : ''].join('|') } : {}),
    };
  },
  result: (r) => ({ trigger_id: r.trigger_id, status: r.status, next_check_at: r.next_check_at, check_interval: r.check_interval, armed_count: r.armed_count,
    reference_value: r.reference_value, reference_as_of: r.reference_as_of, reference_since: r.reference_since }),
});
