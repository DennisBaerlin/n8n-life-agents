// Einen Wächter ändern, reparieren, wieder scharf stellen oder stilllegen. Eine neue Quelle wird vor der Karte ausprobiert.
// Zwilling von agent.tool_set_monitor_trigger.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { CardLine, CardValue, JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { every } from '../lib/check_interval.ts';
import { DATE_HINT_FORWARD } from '../lib/date_hint.ts';
import { modelId } from '../lib/model_id.ts';
import { comparator, cut, DOMAINS, methodParams, notFound, PROBE_COLUMNS, probeLine, rangeLine, triggerDomain, webValue, withUnit } from '../lib/monitor_value.ts';
import type { Probe, Resolved } from '../lib/monitor_value.ts';

interface Trigger extends Resolved { method: string; spec: JsonObject; unit: string | null; comparator: string | null; threshold: string | null; min: string | null; max: string | null; jump: string | null; last: string | null; status: string;
  due: { ok: boolean; reason?: string; due_date?: string } | null }

export default defineWriteTool({
  action: 'the set_monitor_trigger action',
  description: 'Change ONE existing monitoring trigger by label (partial update - only fields you send change). Also the LIFECYCLE tool: status=armed RE-ARMS a fired trigger (new epoch; add reset_peak=true to also reset the drawdown peak) - a date reminder whose date has passed re-arms only together with its new due_date (ask for it), status=disabled parks it without deleting. REPAIR a broken acquisition by sending a new acquisition_prompt / acquisition_sql / acquisition_params (package method: only the keys to change) - the tool test-fetches the NEW spec before the button confirmation (diagnose first: read agent.monitor_observations via postgres_select for the failure reasons, then load trigger_design and re-engineer the source). The trigger type cannot be changed - delete and create instead. Web cadence stays at least 12 hours.',
  fields: {
    domain: { type: 'string', default: 'general', description: `Domain of the trigger (${DOMAINS})` },
    label: { type: 'string', required: true, description: 'Label of the existing trigger to change' },
    new_label: { type: 'string', description: 'Optional new label (rename)' },
    acquisition_prompt: { type: 'string', description: 'web_search: NEW retrieval prompt (repair)' },
    acquisition_sql: { type: 'string', description: 'sql: NEW SELECT (dry-run first)' },
    acquisition_params: { type: 'string', description: 'Package method: changed method parameters as a JSON object string (only the keys to change)' },
    comparator: { type: 'string', description: 'threshold: gte or lte' },
    threshold_value: { type: 'string', description: 'threshold: new numeric limit' },
    drawdown_pct: { type: 'string', description: 'drawdown: new percent' },
    due_date: { type: 'string', description: `date: new due date, ${DATE_HINT_FORWARD}` },
    warn_days_before: { type: 'string', description: 'date: new warning lead time in days' },
    expected_unit: { type: 'string', description: 'New expected unit' },
    min_plausible: { type: 'string', description: 'New lower bound' },
    max_plausible: { type: 'string', description: 'New upper bound' },
    max_jump_pct: { type: 'string', description: 'New continuity guard percent' },
    check_interval: { type: 'string', description: 'New check cadence, e.g. 1 day' },
    action_note: { type: 'string', description: 'New German alert note' },
    status: { type: 'string', description: 'armed (re-arm) or disabled (park) - never fired' },
    reset_peak: { type: 'string', description: 'true to reset the drawdown peak on re-arm' },
  },
  write: { fn: 'agent.fn_set_monitor_trigger', role: 'host' },
  async params(input, ctx) {
    const host = ctx.db.as('host');
    const domain = triggerDomain(ctx, input.domain);
    const old = (await host.one<Trigger>(
      `SELECT r.hit_count, r.candidates::text AS candidates, t.acquisition_method AS method, t.acquisition_spec AS spec, t.expected_unit AS unit, t.comparator, trim_scale(t.threshold_value)::text AS threshold, t.min_plausible AS min, t.max_plausible AS max,
              t.max_jump_pct AS jump, t.last_value AS last, t.status, CASE WHEN $3::text IS NOT NULL THEN agent.fn_resolve_monitor_due($3) END AS due
         FROM agent.fn_resolve_monitor_trigger($1, $2, false) r LEFT JOIN agent.monitor_triggers t ON t.id = r.id`, [input.label, domain, input.due_date ?? null]))!;
    const missing = notFound(old);
    if (missing) return missing;
    if (old.due?.ok === false) return { ok: false, error: `Nothing was changed: ${old.due.reason}. Ask the user for the date again and pass it as said (YYYY-MM-DD or relative like +6 months).` };

    const changed = methodParams(input.acquisition_params);
    const source = old.method === 'web_search' ? input.acquisition_prompt : old.method === 'sql' ? input.acquisition_sql
      : old.method === 'none' ? undefined : input.acquisition_params;
    let probe: Probe | null = null;
    if (source?.trim()) {
      const observation = old.method === 'web_search' ? await webValue(ctx, { usageName: 'agent.tool_set_monitor_trigger', model: await modelId(host, 'core', 'monitor_acquisition'), prompt: source }) : null;
      const tested = (await host.one<Probe & { ok: boolean; reason: string | null }>(`SELECT (r->>'ok')::boolean AS ok, r->>'reason' AS reason, ${PROBE_COLUMNS} FROM agent.fn_monitor_probe($1::jsonb) r`, [JSON.stringify({
        acquisition_method: old.method, acquisition_sql: input.acquisition_sql,
        // Der Test braucht die ganze Quelle; gespeichert werden unten nur die geänderten Angaben, die fn mischt selbst.
        acquisition_params: typeof changed === 'object' && changed !== null && !Array.isArray(changed) ? { ...old.spec, ...changed } : changed,
        expected_unit: input.expected_unit ?? old.unit, min_plausible: input.min_plausible ?? old.min, max_plausible: input.max_plausible ?? old.max,
        max_jump_pct: input.max_jump_pct ?? old.jump, last_value: old.last, observation,
      })]))!;
      if (!tested.ok) return { ok: false, error: `Test acquisition with the NEW spec failed BEFORE approval - nothing was changed. Reason: ${tested.reason || 'unknown'}. Refine the acquisition with the user and retry.` };
      probe = tested;
    }
    return withCard({ ...input, chat_id: ctx.chatId, domain, acquisition_params: changed, due_date: old.due?.due_date }, { old, probe });
  },
  card(p, _preview, { old, probe }) {
    const { status } = old;
    const lines: CardLine[] = [{ label: 'core.label.trigger', kind: 'tpl', value: 'core.tpl.monitor_trigger_ref',
      params: { label: p.label, domain: p.domain, status: { kind: 'enum', enum: 'core.enum.trigger_status', value: status } } }];
    const add = (given: CardValue, line: CardLine): void => { if (given) lines.push(line); };
    add(p.new_label, { label: 'core.label.new_label', kind: 'text', value: p.new_label });
    // Vergleich und Grenze stehen immer zusammen da, das nicht Geänderte mit dem heutigen Wert.
    add(p.comparator ?? p.threshold_value, { label: 'core.label.condition', kind: 'tpl', value: 'core.tpl.monitor_threshold',
      params: { op: comparator(p.comparator ?? old.comparator), value: p.threshold_value ?? old.threshold, unit: withUnit(p.expected_unit ?? old.unit) } });
    add(p.drawdown_pct, { label: 'core.label.new_drawdown', kind: 'tpl', value: 'core.tpl.percent', params: { pct: p.drawdown_pct } });
    add(p.due_date, { label: 'core.label.new_due', kind: 'date', value: p.due_date });
    add(p.warn_days_before, { label: 'core.label.warn_before', kind: 'tpl', value: 'core.tpl.days', params: { days: p.warn_days_before } });
    add(p.check_interval, every('core.label.new_check_interval', p.check_interval ?? ''));
    add(p.expected_unit, { label: 'core.label.unit', kind: 'text', value: p.expected_unit });
    add(p.min_plausible ?? p.max_plausible, rangeLine(p.min_plausible, p.max_plausible));
    add(p.max_jump_pct, { label: 'core.label.jump_guard', kind: 'tpl', value: 'core.tpl.monitor_jump_max', params: { pct: p.max_jump_pct } });
    add(p.action_note, { label: 'core.label.action_on_fire', kind: 'text', value: p.action_note });
    add(p.acquisition_prompt, { label: 'core.label.new_prompt_start', kind: 'text', value: `"${cut(p.acquisition_prompt ?? '')}"` });
    add(p.acquisition_sql, { label: 'core.label.new_sql_start', kind: 'text', value: cut(p.acquisition_sql ?? '') });
    add(probe?.display, { kind: 'raw', value: probe?.display });
    if (p.status === 'armed' && status === 'fired') lines.push({ label: 'core.label.rearm', kind: 'bool', value: true });
    else add(p.status, { label: 'core.label.status', kind: 'enum', enum: 'core.enum.trigger_status_change', value: p.status });
    add(p.reset_peak === 'true', { label: 'core.label.reset_peak', kind: 'bool', value: true });
    if (probe) lines.push(probeLine('core.label.probe_new_source', probe));
    lines.push({ kind: 'note', value: 'core.note.unchanged_fields' });
    return { title: 'core.hitl.set_monitor_trigger', card_kind: 'change', lines };
  },
  result: (r) => ({ trigger_id: r.trigger_id, status: r.status, next_check_at: r.next_check_at, check_interval: r.check_interval, reference_value: r.reference_value }),
});
