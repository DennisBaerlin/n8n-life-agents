// Knöpfe, die nur der Owner hat und die an der Registry vorbeigehen (Knoten hinter „Callback action“ in agent.orchestrator).
import type { FnName, JsonObject } from '../../types.ts';
import { sendHelp } from '../help.ts';
import type { Tap } from './dispatch.ts';

type Arm = (t: Tap) => Promise<undefined>;

async function confirm(t: Tap): Promise<undefined> {
  const { d } = t;
  const r = await t.once('agent.fn_confirm_pairing', { id: t.parts[1] ?? '' }) as { ok?: boolean; person_id?: string; full_name?: string | null; member_chat_id?: string; members_have_areas?: boolean; has_language?: boolean; language_hint?: string | null };
  const ok = r.ok === true;
  await t.ack(ok ? '' : 'core.orch.toast_confirm_failed');
  await t.mark(ok ? 'choice' : 'plain');
  if (!ok || !r.member_chat_id) return;
  const to = r.member_chat_id;
  const row = await d.db.as('host').one<{ lang: string; example: string | null }>(
    "SELECT agent.fn_person_lang($1)->>'lang' AS lang, core.fn_get_next_step_example($1, $2::jsonb) AS example", [r.person_id, JSON.stringify(d.manifests.nextStepOrder)]);
  const { lang } = row!;
  const example = row!.example || await t.text('core.next_step.example_neutral', {}, lang);
  const hello = await (r.full_name ? t.text('core.orch.member_confirmed', { name: r.full_name, example }, lang) : t.text('core.orch.member_confirmed_unnamed', { example }, lang));
  if (r.members_have_areas) {
    await d.tg.sendText(to, `${hello}\n\n${await t.text('core.onboarding.ready.member_areas', {}, lang)}`,
      { unasked: true, buttons: [[{ text: await t.text('core.onboarding.ready.btn_areas', {}, lang), data: 'onboarding:_area:' }]] });
  } else await d.tg.sendText(to, hello, { unasked: true });
  if (r.has_language === false) await t.soft('language_picker', () => d.menus.language({ personId: r.person_id!, chatId: to, mode: 'self', unasked: true, ...(r.language_hint ? { suggest: r.language_hint } : {}) }));
}

async function reject(t: Tap): Promise<undefined> {
  const { d } = t;
  const r = await t.once('agent.fn_reject_pairing', { id: t.parts[1] ?? '' }) as { ok?: boolean; person_id?: string; member_chat_id?: string };
  const ok = r.ok === true;
  await t.ack(ok ? '' : 'core.orch.toast_already_done');
  await t.mark(ok ? 'choice' : 'plain');
  if (!ok || !r.member_chat_id) return;
  const row = await d.db.as('host').one<{ lang: string }>("SELECT agent.fn_person_lang($1)->>'lang' AS lang", [r.person_id]);
  await d.tg.sendText(r.member_chat_id, await t.text('core.orch.member_rejected', {}, row!.lang), { unasked: true });
}

// Die Zeile unter der Nachricht bestätigt; die neue Nachricht nennt nur die Folge und trägt den Gegen-Knopf.
const knocker = (fn: FnName, done: string, button: string, back: string): Arm => async (t) => {
  const id = t.parts[1] ?? '';
  await t.once(fn, { telegram_user_id: id });
  await t.ack('');
  await t.mark('choice');
  await t.d.tg.sendText(t.uid, await t.text(done), { buttons: [[{ text: await t.text(button), data: `${back}:${id}` }]] });
};

const cron = (enabled: boolean): Arm => async (t) => {
  const key = t.parts[1] ?? '';
  const r = await t.once('core.fn_set_cron_enable', { key, enabled: String(enabled) });
  if (r.ok !== true) {
    await t.ack('core.toast.reminder_unavailable');
    await t.mark('plain');
    await t.d.tg.sendText(t.uid, await t.text('core.reminders.card_footer'));
    return;
  }
  await t.ack('');
  const label = await t.d.db.as('host').one<{ package: string }>('SELECT package FROM core.cron_labels WHERE cron_key = $1', [key]);
  const textKey = `${label!.package}.cron.${key}.${enabled ? 'on' : 'off'}_message`;
  const line = await t.text(textKey);
  // Ohne Text im Katalog bleibt die Vergangenheitsform des Knopfs.
  await t.mark('choice', line === textKey ? '' : enabled ? line : `${line} ${await t.text('core.cron.off_reminders_hint')}`);
};

const LEARN: Record<string, FnName> = { ok: 'agent.fn_approve_learn_candidate', no: 'agent.fn_reject_learn_candidate', undo: 'core.fn_remove_context_note' };

async function learn(t: Tap): Promise<undefined> {
  const [, action = '', id = ''] = t.parts;
  const fn = LEARN[action];
  if (!fn) {
    await t.ack('core.orch.toast_action_unavailable');
    await t.mark('plain');
    return;
  }
  const r: JsonObject = await t.once(fn, { candidate_id: id, chat_id: t.uid });
  const reason = String(r.reason || '?');
  if (r.ok === true) await t.ack('');
  else if (action !== 'ok' || reason.startsWith('candidate already')) await t.ack('core.orch.toast_already_done');
  else if (reason === 'owner_only') await t.ack('core.toast.owner_only');
  // Der Grund der Datenbank hilft dem Owner, den Fehler zu finden; einen Katalog-Text gibt es dafür nicht.
  else await t.d.tg.answerCallback(t.c.update.callback_query!.id, `${await t.text('core.toast.save_failed')} (${reason})`.slice(0, 190));
  await t.mark(r.ok === true ? 'choice' : 'plain');
  if (action === 'ok' && r.ok === true && r.target_kind === 'note') {
    await t.d.tg.sendText(t.uid, await t.text('core.orch.learn_undo_offer'), { buttons: [[{ text: await t.text('core.orch.btn_undo'), data: `learn:undo:${id}` }]] });
  }
}

async function help(t: Tap): Promise<undefined> {
  await t.ack('');
  await t.mark('choice');
  await sendHelp(t.chatId, t.d);
}

export const FIXED: ReadonlyMap<string, Arm> = new Map<string, Arm>([
  ['confirm', confirm], ['reject', reject], ['cron_on', cron(true)], ['cron_off', cron(false)], ['help', help], ['learn', learn],
  ['block', knocker('agent.fn_block_knocker', 'core.orch.blocked', 'core.orch.btn_unblock', 'unblock')],
  ['unblock', knocker('agent.fn_unblock_knocker', 'core.orch.unblocked', 'core.orch.btn_block', 'block')],
]);
