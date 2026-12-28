// Einrichtungs-Knöpfe: onboarding:<paket>:<abschnitt>[:next], onboarding:_area:<paket>. Der Owner kommt direkt hierher, ein Mitglied erst
// nach der Prüfung in core.fn_handle_onboarding_cb.
import type { Tap } from './dispatch.ts';

const HOUSEHOLD = 'The user chose the household in the onboarding menu. Start or continue the household onboarding.';
const AREA = 'The user chose this area in the onboarding menu. Start with the first open onboarding section (self-onboarding) and then mark it as done.';
// Wer tippt, kann die Daten eines Knopfs frei wählen: In den Auftrag kommt nur, was wie ein Schlüssel aussieht.
const SECTION = /^[a-z][a-z0-9_]{0,39}$/;

export async function onboardingTap(t: Tap): Promise<string | undefined> {
  const { d, chatId } = t;
  const [, part = '', key = ''] = t.parts;
  let check: { ok?: boolean; toast?: string } = {};
  await t.soft('next_step_tap', async () => {
    check = await d.db.as('host').fn('core.fn_check_next_step_tap', { chat_id: t.uid, data: t.data, order: d.manifests.nextStepOrder, plan_order: d.manifests.planOrder });
  });
  if (check.ok === false) {
    await d.tg.answerCallback(t.c.update.callback_query!.id, check.toast);
    await t.mark('plain');
    await d.menus.onboarding(chatId);
    return undefined;
  }
  const agent = part === 'core' ? 'guide' : d.manifests.onboardingAgent.get(part);
  if (!agent && part !== '_area') {
    await t.ack('core.toast.area_unavailable');
    await t.mark('plain');
    return undefined;
  }
  await t.ack('');
  await t.mark('choice');
  if (!agent) {
    await d.menus.onboarding(chatId, key);
    return undefined;
  }
  const section = `The user chose the onboarding section ${key} in the onboarding menu. Capture this section step by step (self-onboarding) and then mark it as done.`;
  return t.run({ agent, mode: 'onboarding', task: part === 'core' ? HOUSEHOLD : SECTION.test(key) ? section : AREA });
}
