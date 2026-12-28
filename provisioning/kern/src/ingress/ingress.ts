// Zusammenbau des Eingangs: Abruf, Schlange und die beiden Wege. Der Dienst startet und stoppt ihn (src/main.ts).
import type { RunnerDeps } from '../agent.ts';
import { makeVoice } from '../media/voice.ts';
import type { TapDeps } from '../tap.ts';
import { KernError } from '../types.ts';
import type { TelegramFiles } from '../types.ts';
import { handleCallback } from './callbacks/dispatch.ts';
import type { CallbackDeps } from './callbacks/dispatch.ts';
import { sendCost } from './menus/cost.ts';
import { sendLanguagePicker } from './menus/language.ts';
import { sendOnboarding } from './menus/onboarding.ts';
import { sendPersonaPicker } from './menus/persona.ts';
import { sendReminders } from './menus/reminders.ts';
import { rolloutNext } from './menus/rollout.ts';
import type { RolloutDeps } from './menus/rollout.ts';
import { sharePlan } from './menus/share_plan.ts';
import { thinkingKey } from './launch.ts';
import { handleMessage } from './message.ts';
import { makePoller } from './poll.ts';
import { makeQueue } from './queue.ts';
import type { Read } from './queue.ts';
import { makeThinking } from './thinking.ts';
import type { Claimed, DeliverDeps, PollStatus, UpdateSource } from './types.ts';

type FinishTurn = NonNullable<RunnerDeps['finishTurn']>;
// Was erst mit dem Verteiler entsteht: die Angaben der Manifeste, seine Antwort und die übrigen Knöpfe.
export interface IngressParts extends Pick<CallbackDeps, 'manifests' | 'routes' | 'sticker'> {
  finishTurn(...p: [...Parameters<FinishTurn>, d: DeliverDeps]): Promise<void>;
}
export interface Ingress {
  finishTurn: FinishTurn;
  status(): PollStatus;
  // open: was agent.fn_recover_updates offen fand
  start(open: { chats: readonly string[]; taps: readonly number[] }): Promise<void>;
  // Holt nichts mehr ab, beginnt nichts Neues und wartet höchstens waitMs auf Begonnenes.
  stop(waitMs: number): Promise<void>;
}

export function makeIngress(base: Omit<DeliverDeps, 'manifests' | 'thinking' | 'voice' | 'menus' | 'signal' | 'sticker'> & Pick<TapDeps, 'wake'> & Pick<CallbackDeps, 'runTapped'> & Required<Pick<RolloutDeps, 'handoffPicture'>>
  & { files: TelegramFiles; googleApiKey: string | undefined; source: UpdateSource }, parts: IngressParts): Ingress {
  const { db, tg, log, alert } = base;
  const halt = new AbortController();
  const d: DeliverDeps = {
    ...base, manifests: parts.manifests, sticker: parts.sticker, signal: halt.signal, thinking: makeThinking(base), voice: makeVoice(base),
    menus: {
      onboarding: (chatId, area, done) => sendOnboarding(base, chatId, area, done), reminders: (chatId) => sendReminders(base, chatId),
      language: (p) => sendLanguagePicker(base, p), persona: (personId, chatId) => sendPersonaPicker(base, personId, chatId),
      cost: (chatId) => sendCost(base, chatId), sharePlan: (p) => sharePlan(base, p), rolloutNext: (p) => rolloutNext(base, p),
    },
  };

  async function onError(c: Claimed, err: unknown, read: Read): Promise<void> {
    void alert('kern.ingress', err);
    await d.thinking.close(thinkingKey(c.updateId));
    const chatId = String((c.update.message ?? c.update.callback_query)?.from?.id ?? '');
    const text = await read(async () => {
      // Fremde hören nichts, auch keinen Fehler.
      const row = await db.as('host').one<{ person_id: string | null }>("SELECT agent.fn_run_sender($1)->>'person_id' AS person_id", [chatId]);
      return row?.person_id ? (await d.texts({ chatId, keys: ['core.dispatch.no_answer'] })).text('core.dispatch.no_answer') : null;
    });
    if (text) await tg.sendText(chatId, text);
  }
  const queue = makeQueue({
    db, log, alert, onError, onMessage: (c) => handleMessage(c, d),
    onTap: (c, freeSlot) => handleCallback(c, { ...d, wake: base.wake, runTapped: base.runTapped, queue, routes: parts.routes }, freeSlot),
  });
  const poller = makePoller({ source: base.source, db, log, alert, queue, ack: (id) => tg.answerCallback(id) });

  return {
    finishTurn: (turn, o, x) => parts.finishTurn(turn, o, x, d),
    status: poller.status,
    async start({ chats, taps }) {
      for (const chatId of chats) queue.message(chatId);
      for (const id of taps) queue.tap(id);
      await poller.start();
    },
    async stop(waitMs) {
      await poller.stop();
      await queue.stop(waitMs);
      halt.abort(new KernError('run', 'stopped'));
    },
  };
}
