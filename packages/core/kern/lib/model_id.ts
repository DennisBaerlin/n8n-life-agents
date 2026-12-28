// Kennung des Modells beim Anbieter zu einem Eintrag aus core.config, Bereich model. Bei jedem Aufruf gelesen: Ein Wechsel wirkt ohne Neustart.
import { KernError } from '../../../../provisioning/kern/src/types.ts';
import type { PackageName, Queryable } from '../../../../provisioning/kern/src/types.ts';

// db = ctx.db.as('host')
export async function modelId(db: Queryable, pkg: PackageName, configKey: string): Promise<string> {
  const row = await db.one<{ id: string | null }>("SELECT m.n8n_model_id AS id FROM agent.ai_models m WHERE m.model_key = core.fn_config_require($1, 'model', $2)", [pkg, configKey]);
  if (!row?.id) throw new KernError('config', 'missing_model');
  return row.id;
}
