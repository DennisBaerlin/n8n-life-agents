// Geführte Abfolge: nach einer Antwort genau ein nächster Schritt zum veröffentlichten Plan. Vorlage:
// packages/core/build/workflows/core.sub_plan_rollout_next.ps1.
import { noteProactiveTurn } from '../../../../../packages/core/kern/lib/proactive_note.ts';
import type { Json, JsonObject } from '../../types.ts';
import { orLog } from './menu.ts';
import type { MenuDeps } from './menu.ts';

interface Latch { source: string; key: string }
interface Step {
  chat_id: string; msg?: Json; lines?: Json; buttons?: { text_key: string; data: string; params?: JsonObject }[];
  latch?: Latch; latches?: Latch[]; memory_agent?: string | null; picture?: { domain?: string } | null;
}
// Sendet die Einträge einer Domäne als Bild samt Knöpfen; false = kein Bild, dann geht der Text hinaus.
export interface RolloutDeps extends MenuDeps { handoffPicture?(p: { chatId: string; domain: string }): Promise<boolean> }

// Wirft nie: Die Antwort an den Nutzer ist schon draußen. budget: ungefragt, braucht darum einen Tages-Platz.
export async function rolloutNext(d: RolloutDeps, p: { chatId: string; footerKey: string; skip: boolean; budget?: boolean; agent?: string; runStartedAt?: string }): Promise<void> {
  if (p.skip) return;
  const host = d.db.as('host');
  const claim = await orLog(d, 'rollout_claim', host.fn<{ messages?: Step[] }>('core.fn_plan_rollout_claim', { chat_id: p.chatId, agent: p.agent ?? '', run_started_at: p.runStartedAt ?? '', ...(p.budget ? { budget: 'true' } : {}) }));
  for (const step of claim?.messages ?? []) {
    if (!step.buttons?.length) continue;
    const latches = step.latches?.length ? step.latches : step.latch ? [step.latch] : [];
    const sent = await orLog(d, 'rollout_send', deliver(d, step, p.footerKey));
    // Der Claim hält die Merker nur auf Zeit. Erst zugestellt gelten sie; sonst werden sie frei, und der Schritt kommt wieder.
    for (const l of latches) await orLog(d, 'rollout_latch', host.one(sent ? 'SELECT core.fn_notify_commit($1, $2)' : 'SELECT core.fn_notify_resolve($1, $2)', [l.source, l.key]));
    if (sent && step.memory_agent) await noteProactiveTurn({ write: ({ fn }, params) => host.fn(fn, params) }, { chatId: step.chat_id, agent: step.memory_agent, msg: step.msg ?? [] });
  }
}

async function deliver(d: RolloutDeps, step: Step, footerKey: string): Promise<boolean> {
  const domain = step.picture?.domain;
  if (domain && await orLog(d, 'rollout_picture', d.handoffPicture?.({ chatId: step.chat_id, domain }) ?? Promise.resolve(false))) return true;
  const r = await d.texts({ chatId: step.chat_id, keys: footerKey ? [footerKey] : [], doc: step as unknown as JsonObject });
  const text = Array.isArray(step.lines) ? r.lines(step.lines) : r.msg(step.msg ?? []);
  await d.tg.sendText(step.chat_id, footerKey ? `${text}\n\n${r.text(footerKey)}` : text,
    { unasked: true, buttons: [step.buttons!.slice(0, 2).map((b) => ({ text: r.fill(b.text_key, b.params), data: b.data }))] });
  return true;
}
