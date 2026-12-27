// Wächter endgültig löschen, seine Prüfungen gehen mit. Zwilling von agent.tool_delete_monitor_trigger.
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { DOMAINS, notFound, triggerDomain } from '../lib/monitor_value.ts';
import type { Resolved } from '../lib/monitor_value.ts';

export default defineWriteTool({
  action: 'the delete_monitor_trigger action',
  description: 'Hard-delete ONE monitoring trigger by label (mistaken creation or permanently obsolete; its observation history is deleted with it). For temporary deactivation use tool_set_monitor_trigger with status=disabled instead - mention that option to the user before deleting.',
  fields: {
    domain: { type: 'string', default: 'general', description: `Domain of the trigger (${DOMAINS})` },
    label: { type: 'string', required: true, description: 'Label of the trigger to delete' },
  },
  write: { fn: 'agent.fn_delete_monitor_trigger', role: 'host' },
  async params({ label, domain: wanted }, ctx) {
    const domain = triggerDomain(ctx, wanted);
    const row = (await ctx.db.as('host').one<Resolved & { trigger_type: string; status: string; observations: number }>(
      `SELECT r.hit_count, r.candidates::text AS candidates, t.trigger_type, t.status,
              (SELECT COUNT(*) FROM agent.monitor_observations o WHERE o.trigger_id = r.id)::int AS observations
         FROM agent.fn_resolve_monitor_trigger($1, $2, false) r LEFT JOIN agent.monitor_triggers t ON t.id = r.id`, [label, domain]))!;
    return notFound(row) ?? withCard({ chat_id: ctx.chatId, domain, label }, row);
  },
  card: (p, _preview, old) => ({
    title: 'core.hitl.delete_monitor_trigger', card_kind: 'delete', lines: [
      { label: 'core.label.label', kind: 'text', value: p.label },
      { label: 'core.label.domain', kind: 'text', value: p.domain },
      { label: 'core.label.type', kind: 'tpl', value: 'core.tpl.type_with_status', params: {
        type: { kind: 'enum', enum: 'core.enum.trigger_type', value: old.trigger_type }, status: { kind: 'enum', enum: 'core.enum.trigger_status', value: old.status } } },
      { label: 'core.label.observation_history', kind: 'tpl', value: 'core.tpl.monitor_obs_deleted', params: { n: old.observations } },
      { kind: 'note', value: 'core.note.monitor_delete_final' },
    ],
  }),
  result: (r) => ({ trigger_id: r.trigger_id, observations_deleted: r.observations_deleted }),
});
