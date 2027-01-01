// Weg eines Knopf-Tipps. Erst die Quittung, dann das Markieren, dann alles Weitere: Der Knopf verschwindet, bevor ein Agent rechnet, und
// lädt nicht zum zweiten Tipp ein.
import { codeOf } from '../../log.ts';
import { sendReady } from '../../ready.ts';
import { handleTap } from '../../tap.ts';
import type { TapDeps } from '../../tap.ts';
import type { RunTapped, TappedRun } from '../../tapped.ts';
import { noteForOwner } from '../../morning_note.ts';
import type { FnName, InlineButton, Json, JsonObject, ReadyMessage } from '../../types.ts';
import { launch, thinkingKey } from '../launch.ts';
import { once } from '../queue.ts';
import { replyIn } from '../turn.ts';
import type { Turn } from '../turn.ts';
import type { Claimed, DeliverDeps, IngressContext, IngressDeps, Queue } from '../types.ts';
import { FIXED } from './fixed.ts';
import { markTapped } from './mark.ts';
import type { MarkMode } from './mark.ts';
import { onboardingTap } from './onboarding.ts';
import { planRoute } from './plan.ts';

// Rückgabe eines Handlers über core.fn_dispatch_callback; Daten einer Route stehen daneben.
export type Result = JsonObject & {
  ok?: boolean; toast?: string; route?: string; edit?: { append?: string; mode?: string; buttons?: InlineButton[][] }; reply?: ReadyMessage | ReadyMessage[];
  choice_card?: { text: string; options: Button[]; more: Button }; sticker_event?: string; owner_notice?: string; run?: TappedRun | null };
type Button = { text: string; data: string };

// Folge eines Registry-Knopfs. Sie gilt nur zusammen mit ihrem Vorsatz: Ein fremder Handler startet so nie einen Agenten.
export interface Route {
  prefix: string;
  accepts(r: Result, d: IngressDeps): boolean;
  // Schlüssel der Quittung, '' = ohne Text; ohne Angabe gilt die des Handlers.
  toast?(r: Result): string;
  run(t: Tap, r: Result): Promise<string | undefined>;
}

export interface CallbackDeps extends DeliverDeps {
  wake: TapDeps['wake'];
  queue: Pick<Queue, 'message'>;
  runTapped: RunTapped;
  // Weitere Folgen, die nicht hier wohnen.
  routes: readonly Route[];
}

export interface Tap {
  c: Claimed; d: CallbackDeps;
  // uid = wer tippt, chatId = Chat der getippten Nachricht
  uid: string; personId: string; chatId: string; runAt: string; data: string; parts: string[]; lang: string;
  text(key: string, params?: JsonObject, lang?: string): Promise<string>;
  // key '' = Quittung ohne Text
  ack(key: string): Promise<void>;
  mark(mode: MarkMode, append?: string, rows?: InlineButton[][]): Promise<void>;
  once(fn: FnName, params: JsonObject): Promise<JsonObject>;
  // Gibt den Platz in der Schlange frei, bevor etwas Langes beginnt.
  freeSlot(): void;
  // Was scheitern darf, ohne den Weg aufzuhalten.
  soft(where: string, work: () => Promise<unknown>): Promise<void>;
  // Agenten-Lauf mit dem Auftrag des Knopfs. Vorher wird der Platz in der Schlange frei; die Antwort sendet finishTurn.
  // language false: task sind Worte des Nutzers und gehen ohne Zusatz hinein.
  run(p: { agent: string; mode: Turn['mode']; task: string; tapTask?: true; language?: false; handoff?: Turn['handoff'] }): Promise<string | undefined>;
}

export async function handleCallback(c: Claimed, d: CallbackDeps, freeSlot: () => void): Promise<string | undefined> {
  const q = c.update.callback_query;
  if (!q) return undefined;
  const step = (name: string): void => { d.log('ingress_step', { update_id: c.updateId, step: name }); };
  const data = q.data ?? '';
  const uid = String(q.from.id);
  const chatType = q.message?.chat?.type ?? '';
  if (data.startsWith('hitl:')) {
    step('tap_card');
    await handleTap({ data, chat_id: uid, chat_type: chatType, callback_id: q.id }, d);
    return undefined;
  }
  const ctx = await d.db.as('host').fn<IngressContext>('agent.fn_ingress_context', { telegram_user_id: uid, text: '' });
  if (!ctx.sender.found) {
    step('tap_stranger');
    await d.tg.answerCallback(q.id);
    return undefined;
  }
  const t = makeTap(c, d, freeSlot, ctx, { id: q.id, data, uid, chatId: String(q.message?.chat?.id ?? uid) });
  const prefix = t.parts[0]!;
  const fixed = ctx.sender.role === 'owner' ? (prefix === 'onboarding' ? onboardingTap : FIXED.get(prefix)) : undefined;
  step(fixed ? 'tap_fixed' : 'tap_registry');
  return fixed ? fixed(t) : registryTap(t, chatType);
}

function makeTap(c: Claimed, d: CallbackDeps, freeSlot: () => void, ctx: IngressContext, q: { id: string; data: string; uid: string; chatId: string }): Tap {
  const { uid, chatId, data } = q;
  const { lang } = ctx.sender;
  const message = c.update.callback_query?.message;
  const text: Tap['text'] = async (key, params = {}, to = lang) => (await d.db.as('host').one<{ t: string }>('SELECT core.fn_ui_text($1, $2, $3::jsonb) AS t', [key, to, JSON.stringify(params)]))!.t;
  return {
    c, d, uid, chatId, freeSlot, personId: ctx.sender.person_id ?? '-', runAt: ctx.run_at, data, lang, parts: data.split(':'), text,
    ack: async (key) => { await d.tg.answerCallback(q.id, key ? await text(key) : undefined); },
    mark: (mode, append, rows) => markTapped({ message, data, chatId: uid, mode, ...(append ? { append } : {}), ...(rows ? { rows } : {}) }, d),
    once: (fn, params) => once(c, d.db, (tx) => tx.fn<JsonObject>(fn, params)),
    async soft(where, work) {
      try { await work(); } catch (err) { d.log('ingress_error', { update_id: c.updateId, where, code: codeOf(err) }); }
    },
    async run({ agent, mode, task, tapTask, language, handoff }) {
      const turn: Turn = { v: 1, mode, update_id: c.updateId, message_id: message?.message_id ?? null, run_at: ctx.run_at, lang, smalltalk: null, has_file: false, next: null, previous: null, ...(tapTask ? { tap_task: task } : {}), ...(handoff ? { handoff } : {}) };
      await d.thinking.open(chatId, thinkingKey(c.updateId));
      freeSlot();
      return launch({ agent, task: language === false ? task : task + replyIn(lang), chatId, turn, unanswered: 'core.orch.agent_unavailable' }, d);
    },
  };
}

const remindersRoute: Route = { prefix: 'rem', accepts: (r) => r.route === 'reminders', async run(t) { await t.d.menus.reminders(t.uid); return undefined; } };
const replayRoute: Route = { prefix: 'llm', accepts: (r) => r.route === 'replay', async run(t) { t.d.queue.message(t.uid); return undefined; } };
const OWN_ROUTES: readonly Route[] = [planRoute, remindersRoute, replayRoute];

async function registryTap(t: Tap, chatType: string): Promise<string | undefined> {
  const { c, d, uid, data } = t;
  const prefix = t.parts[0]!;
  const r = await once(c, d.db, async (tx) => {
    const got = await tx.fn<Result>('core.fn_dispatch_callback', { data, chat_id: uid, chat_type: chatType });
    // Der Handler hat die gemerkte Nachricht gelöscht: Sie muss im selben Zug zurück in die Schlange.
    if (prefix === 'llm' && got.route === 'replay') await tx.fn('agent.fn_requeue_update', { update: got.update as Json });
    return got;
  });
  // Quittiert und markiert selbst.
  if (prefix === 'onboarding' && r.route === 'onboarding') return onboardingTap(t);

  const route = [...OWN_ROUTES, ...d.routes].find((w) => w.prefix === prefix && w.accepts(r, d));
  if (route?.toast) await t.ack(route.toast(r));
  else if (r.toast || r.ok === true) await d.tg.answerCallback(c.update.callback_query!.id, r.toast);
  else await t.ack('core.orch.toast_action_unavailable');
  // Eine Ablehnung ohne edit (Karte offen, Tagesgrenze) lässt die Knöpfe stehen, ebenso keep: In der Morgen-Nachricht hat jede Sache ihren eigenen.
  if ((r.ok === true || r.edit) && r.edit?.mode !== 'keep') {
    const { mode, append, buttons } = r.edit ?? {};
    await t.mark(mode === 'replace' || mode === 'rows' ? mode : r.ok === true || append ? 'choice' : 'plain', append, buttons);
  }

  if (r.sticker_event === 'persona_chosen') {
    await t.soft('persona_sticker', async () => {
      const { sticker } = await d.db.as('host').fn<{ sticker?: string | null }>('agent.fn_claim_persona_sticker', { chat_id: uid, event: 'persona_chosen' });
      if (sticker) await d.sticker(uid, sticker);
    });
  }
  for (const m of [r.reply ?? []].flat()) if (m.text) await t.soft('reply', () => sendReady(uid, m, d));
  if (r.choice_card) {
    const { text, options, more } = r.choice_card;
    const rows: InlineButton[][] = [];
    for (let i = 0; i < options.length; i += 2) rows.push(options.slice(i, i + 2));
    await d.tg.sendText(uid, text, { buttons: [...rows, [more]] });
  }
  if (r.owner_notice) {
    // Mehrere Änderungen derselben Person werden eine Zeile. Dass nichts zu tun ist, sagen nur core.note.member_one und _foot, nie der Hinweis selbst.
    const values = { notice: r.owner_notice };
    try {
      if (await noteForOwner(d.db, { grp: 'member', key: `member:${t.personId}`, emoji: '👥', values, detail: values, footKey: 'core.note.member_foot' })) d.log('ingress_step', { update_id: c.updateId, step: 'owner_note' });
    } catch (err) { await d.alert('kern.ingress', err); }
  }
  if (!route && r.route) d.log('ingress_error', { update_id: c.updateId, where: 'route', code: 'route_unknown' });
  const code = await route?.run(t, r);
  if (r.ok === true && r.run?.service) {
    // Der Dienst kann Minuten brauchen; der Chat bleibt frei.
    t.freeSlot();
    await d.runTapped(uid, r.run, d.signal);
  }
  return code;
}
