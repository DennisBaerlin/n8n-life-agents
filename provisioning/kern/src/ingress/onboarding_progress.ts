// Weiter-Karte der Einrichtung: Hat ein Schreiben dieses Laufs (auch in einem Unter-Lauf oder nach einer Karte) einen Bereich geschlossen, kommt
// vor der Antwort das Menü mit dem nächsten Abschnitt. Vorlage: packages/core/build/workflows/core.sub_onboarding_progress.ps1.
import { orLog } from './menus/menu.ts';
import type { DeliverDeps } from './types.ts';

interface ProgressEvent { send_all_done?: boolean; send_learn_offer?: boolean; member_chats?: (string | number)[]; members_have_areas?: boolean }
const READY = 'core.onboarding.ready.member';
const READY_AREAS = 'core.onboarding.ready.member_areas';
const AREAS = 'core.onboarding.ready.btn_areas';
const NEUTRAL = 'core.next_step.example_neutral';

// Wirft nie: Die Antwort kommt trotzdem.
export async function sendOnboardingProgress(runId: string, chatId: string, d: DeliverDeps): Promise<void> {
  const host = d.db.as('host');
  const closed = await orLog(d, 'onboarding_progress', host.many<{ package: string; skipped: boolean }>(
    `SELECT split_part(s.name, ':', 1) AS package, COALESCE(s.content->'area_all_skipped' = 'true'::jsonb, false) AS skipped
       FROM agent.fn_run_chain($1::uuid) c JOIN agent.run_steps s ON s.run_id = c.run_id
      WHERE s.kind = 'write_finished' AND s.ok AND s.content->'area_completed_now' = 'true'::jsonb ORDER BY s.created_at, s.seq`, [runId]));
  for (const area of closed ?? []) {
    const e = await orLog(d, 'onboarding_event', host.fn<ProgressEvent>('core.fn_onboarding_progress_event', { chat_id: chatId, package: area.package, area_completed_now: 'true' })) ?? {};
    await orLog(d, 'onboarding_menu', d.menus.onboarding(chatId, '', { area: area.package, mode: e.send_all_done ? 'all' : area.skipped ? 'skipped' : 'done' }));
    if (e.send_learn_offer) await orLog(d, 'onboarding_learn', offerLearning(chatId, d));
    for (const member of e.member_chats ?? []) await orLog(d, 'onboarding_member', welcome(String(member), e.members_have_areas === true, d));
  }
}

async function offerLearning(chatId: string, d: DeliverDeps): Promise<void> {
  const t = await d.texts({ chatId, keys: ['core.offer.learning', 'core.offer.btn_learning'] });
  await d.tg.sendText(chatId, t.text('core.offer.learning'), { buttons: [[{ text: t.text('core.offer.btn_learning'), data: 'cron_on:learn_context' }]] });
}

async function welcome(chatId: string, hasAreas: boolean, d: DeliverDeps): Promise<void> {
  const t = await d.texts({ chatId, keys: [READY, READY_AREAS, AREAS, NEUTRAL] });
  const row = await orLog(d, 'onboarding_example', d.db.as('host').one<{ example: string | null }>(
    "SELECT core.fn_get_next_step_example(agent.fn_resolve_sender($1::bigint)->>'person_id', $2::jsonb) AS example", [chatId, JSON.stringify(d.manifests.nextStepOrder)]));
  const ready = t.fill(READY, { example: row?.example || t.text(NEUTRAL) });
  await d.tg.sendText(chatId, hasAreas ? `${ready}\n\n${t.text(READY_AREAS)}` : ready, { unasked: true, ...(hasAreas ? { buttons: [[{ text: t.text(AREAS), data: 'onboarding:_area:' }]] } : {}) });
}
