// Erwachsene über einen neuen Haushalts-Plan informieren: Sie lesen es in ihrer nächsten Morgen-Nachricht. Vorlage:
// packages/core/build/workflows/core.sub_share_plan.ps1.
import type { Menus } from '../types.ts';
import type { MenuDeps } from './menu.ts';

type Shared = Awaited<ReturnType<Menus['sharePlan']>>;

export async function sharePlan(d: Pick<MenuDeps, 'db'>, p: Parameters<Menus['sharePlan']>[0]): Promise<Shared> {
  const r = await d.db.as('host').fn<Partial<Shared>>('core.fn_plan_share_note', { domain: p.domain, version: p.version, chat_id: p.chatId });
  return { ok: r.ok === true, sent: r.sent ?? 0, failed: r.failed ?? 0, already: r.already ?? 0, none: r.none === true, ...(r.reason ? { reason: r.reason } : {}) };
}
