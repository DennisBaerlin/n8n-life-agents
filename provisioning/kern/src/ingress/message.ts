// Weg einer Nachricht von der Schlange bis zum Lauf des Verteilers. Vorbild und Reihenfolge: agent.orchestrator.ps1 ab „Resolve sender“.
import { codeOf } from '../log.ts';
import type { Json } from '../types.ts';
import { handleCommand } from './commands.ts';
import { launch, thinkingKey } from './launch.ts';
import { handleStranger, wasPairing } from './pairing.ts';
import { once } from './queue.ts';
import type { Turn } from './turn.ts';
import type { Claimed, IngressContext, IngressDeps, TgFrom, TgMessage } from './types.ts';
import { attachmentTask, messageKind } from './update.ts';

const NOTE_MAX = 1000;

interface NextStep { callback?: string | null; state?: string; generation?: Json; example?: string | null }
export interface Incoming {
  c: Claimed; m: TgMessage; from: TgFrom; chatId: string; ctx: IngressContext;
  step(name: string): void;
  // null auch bei einem Lesefehler: Ohne Vorschlag geht es trotzdem weiter.
  nextStep(): Promise<NextStep | null>;
}

// Rückgabe: Code fürs Update; ohne Code ist die Nachricht beantwortet. Gerechnet wird mit c.updateId, nicht mit update.update_id.
export async function handleMessage(c: Claimed, d: IngressDeps): Promise<string | undefined> {
  const m = c.update.message;
  if (!m?.from) return undefined;
  const { from } = m;
  const text = m.text ?? '';
  const chatId = String(m.chat?.id ?? from.id);
  const host = d.db.as('host');
  const ctx = await host.fn<IngressContext>('agent.fn_ingress_context', { telegram_user_id: from.id, text });
  const x: Incoming = {
    c, m, from, chatId, ctx,
    step: (name) => { d.log('ingress_step', { update_id: c.updateId, step: name }); },
    nextStep: () => lenient(d, 'next_step', () => host.fn<NextStep>('core.fn_get_next_step', {
      chat_id: chatId, order: d.manifests.nextStepOrder, plan_order: d.manifests.planOrder, smalltalk: ctx.smalltalk ?? '', with_example: text.startsWith('/start'),
    })),
  };

  // Ein Fremder bekommt auch auf ein Danke keine Reaktion: Er soll nicht merken, dass hier jemand antwortet.
  if (!ctx.sender.found || wasPairing(x)) { await handleStranger(x, d); return undefined; }
  if (await thanks(x, d) || await cardLocked(x, d)) return undefined;

  const kind = messageKind(m);
  if (kind === 'none') return undefined;
  if (kind === 'unsupported') {
    x.step('unsupported_type');
    await tell(d, chatId, 'core.orch.unsupported_type');
    return undefined;
  }
  if (kind === 'text') {
    const command = await handleCommand(x, d);
    if (command) return 'dispatch' in command ? run(x, d, { ...command.dispatch, mode: 'command' }) : undefined;
    x.step('kind_text');
    return route(x, d, text, false);
  }
  if (kind === 'audio' || kind === 'voice') {
    const heard = await listen(x, d, m[kind]!);
    if (heard === null) return undefined;
    x.step('kind_voice');
    return route(x, d, heard, false);
  }
  await seen(x, d);
  return route(x, d, attachmentTask(m), true);
}

async function tell(d: IngressDeps, chatId: string, key: string): Promise<void> {
  await d.tg.sendText(chatId, (await d.texts({ chatId, keys: [key] })).text(key));
}

async function lenient<T>(d: IngressDeps, where: string, read: () => Promise<T>): Promise<T | null> {
  try { return await read(); } catch (err) {
    d.log('ingress_error', { where, code: codeOf(err) });
    return null;
  }
}

async function thanks({ m, chatId, ctx, step }: Incoming, d: IngressDeps): Promise<boolean> {
  if (ctx.smalltalk !== 'thanks' || m.reply_to_message?.from?.is_bot || m.forward_origin || m.forward_date) return false;
  step('thanks');
  await d.tg.react(chatId, m.message_id, '❤');
  return true;
}

// Solange eine Karte offen ist, sähe ein neuer Lauf sie nicht. Gilt für jede Art von Nachricht, auch für Befehle; ein Lesefehler sperrt nicht.
async function cardLocked({ c, m, chatId, step }: Incoming, d: IngressDeps): Promise<boolean> {
  const row = await lenient(d, 'card_lock', () => d.db.as('host').one<{ state: 'own' | 'other' | null }>('SELECT agent.fn_get_hitl_pending_state($1::bigint) AS state', [chatId]));
  // Schon gemerkt, aber noch nicht gesagt: Die Karte kann inzwischen erledigt sein.
  const state = c.result?.card_note === undefined ? row?.state : 'own';
  if (!state) return false;
  step('card_locked');
  const text = m.text ?? '';
  let key = state === 'other' ? 'core.orch.card_waiting' : 'core.orch.card_open';
  if (state === 'own' && text.trim() && !text.trim().startsWith('/')) {
    // Ohne card_note: Ein früherer Versuch kam schon bis zur Bindung (route), einen zweiten Schritt merkt sich once nicht.
    const { card_note: note } = await once<{ card_note?: { stored?: number; entry?: boolean } }>(c, d.db, async (q) => ({
      card_note: await q.fn('agent.fn_stash_hitl_note', { chat_id: chatId, text: text.slice(0, NOTE_MAX).toWellFormed() }),
    }));
    if ((note?.stored ?? 0) > 0) key = note?.entry === true ? 'core.orch.card_note_entry' : 'core.orch.card_note_saved';
  }
  await tell(d, chatId, key);
  return true;
}

// Text der Aufnahme; null = nicht verstanden, und das ist schon gesagt.
async function listen({ c, chatId, step }: Incoming, d: IngressDeps, file: { file_id: string; mime_type?: string }): Promise<string | null> {
  await d.thinking.open(chatId, thinkingKey(c.updateId));
  step('voice');
  const heard = await d.voice.transcribe({ fileId: file.file_id, ...(file.mime_type ? { mime: file.mime_type } : {}) }, d.signal);
  if (heard.ok) return heard.text;
  await d.thinking.close(thinkingKey(c.updateId));
  step('voice_failed');
  await tell(d, chatId, `core.orch.${heard.error}`);
  if (heard.error === 'voice_empty') return null;

  step('voice_owner_check');
  const due = await d.db.as('host').one<{ notify: boolean }>("SELECT core.fn_should_notify('voice', 'transcription', interval '24 hours') AS notify");
  if (due?.notify !== true) return null;
  const t = await d.texts({ keys: ['core.orch.voice_owner_note', 'core.orch.reason_provider_missing'] });
  const reason = heard.reason === 'provider_missing' ? t.fill('core.orch.reason_provider_missing', { provider: heard.provider || '-' }) : heard.reason;
  await d.tg.sendText(d.ownerChatId, t.fill('core.orch.voice_owner_note', { reason }), { unasked: true });
  return null;
}

async function seen({ m, chatId }: Incoming, d: IngressDeps): Promise<void> {
  const r = await lenient(d, 'reaction', () => d.db.as('host').fn<{ emoji?: string | null }>('agent.fn_claim_reaction', { chat_id: chatId, message_id: m.message_id, event: 'seen' }));
  if (r?.emoji) await d.tg.react(chatId, m.message_id, r.emoji);
}

async function route(x: Incoming, d: IngressDeps, task: string, hasFile: boolean): Promise<string | undefined> {
  const { c, chatId, ctx } = x;
  await d.thinking.open(chatId, thinkingKey(c.updateId));
  const next = await x.nextStep();
  // Löscht die Bindung, darum once. Der Verteiler liest den Agenten aus dem Ergebnis am Update.
  await lenient(d, 'followup', () => once(c, d.db, async (q) => ({ agent: await q.fn<string | null>('agent.fn_take_dispatch_followup', { chat_id: chatId }) })));
  const previous = (await lenient(d, 'previous', () => d.db.as('host').fn<{ prev: Turn['previous'] }>('agent.fn_previous_specialist', { chat_id: chatId })))?.prev ?? null;
  return run(x, d, {
    agent: 'orchestrator', task, mode: 'router', smalltalk: ctx.smalltalk, has_file: hasFile, previous,
    next: next?.callback ? { callback: next.callback, state: next.state ?? '', generation: next.generation ?? null } : null,
  });
}

async function run({ c, m, chatId, ctx }: Incoming, d: IngressDeps, { agent, task, ...more }: { agent: string; task: string; mode: 'router' | 'command' } & Partial<Turn>): Promise<string | undefined> {
  if (more.mode === 'command') await d.thinking.open(chatId, thinkingKey(c.updateId));
  const turn: Turn = { v: 1, update_id: c.updateId, message_id: m.message_id, run_at: ctx.run_at, lang: ctx.sender.lang, smalltalk: null, has_file: false, next: null, previous: null, ...more };
  return launch({ agent, task, chatId, turn, unanswered: more.mode === 'command' ? 'core.orch.agent_unavailable' : 'core.orch.relay_empty' }, d);
}
