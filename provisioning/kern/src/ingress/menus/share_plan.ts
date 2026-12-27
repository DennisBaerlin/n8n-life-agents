// Erwachsene über einen neuen Haushalts-Plan informieren. Vorlage: packages/core/build/workflows/core.sub_share_plan.ps1.
import type { Menus } from '../types.ts';
import { orLog, sendMenu } from './menu.ts';
import type { MenuDeps } from './menu.ts';
import { unaskedOnly } from '../../telegram.ts';

interface Targets {
  ok: boolean; reason?: string; plan_id?: number; version?: number; package?: string; summary?: string; already?: number; none?: boolean;
  targets?: { person_id: string; chat_id: string; show_summary: boolean }[];
}

export async function sharePlan(d: MenuDeps, p: { domain: string; version: number; chatId: string }): ReturnType<Menus['sharePlan']> {
  const host = d.db.as('host');
  const plan = await host.fn<Targets>('core.fn_plan_share_targets', { domain: p.domain, version: p.version, chat_id: p.chatId });
  const targets = plan.targets ?? [];
  const delivered: string[] = [];
  for (const to of targets) {
    // Ein gescheiterter Versand, etwa weil jemand den Bot blockiert, hält die anderen nicht auf.
    await orLog(d, 'menu_share_plan', sendMenu({ ...d, tg: unaskedOnly(d.tg) }, String(to.chat_id), (r) => ({
      text: `${r.fill('core.plan_share.member_title', { area: r.text(`${plan.package}.package.name`), version: plan.version! })}\n\n${
        to.show_summary ? r.fill('core.plan_share.member_summary', { summary: plan.summary }) : r.text('core.plan_share.member_other_lang')}`,
      buttons: [['explain', `plan:explain:${p.domain}`], ['wish', `plan:wish:${p.domain}`], ['stop', 'rem:off:plan_news']].map(([key, data]) => [{ text: r.text(`core.plan_share.btn_${key}`), data: data! }]),
    })).then(() => { delivered.push(to.person_id); }));
  }
  // Nur wer die Nachricht bekam, gilt als informiert.
  if (delivered.length) await orLog(d, 'menu_share_plan_mark', host.fn('core.fn_plan_share_mark', { domain: p.domain, plan_id: plan.plan_id, person_ids: delivered }));
  return { ok: plan.ok, sent: delivered.length, failed: targets.length - delivered.length, already: plan.already ?? 0, none: plan.none === true, reason: plan.reason };
}
