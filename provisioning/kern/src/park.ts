// Karte öffnen, Kette parken, senden, und nach Tipp oder Ablauf weitermachen. Vorbilder: agent.tool_human_approval, core.sub_hitl_send.
// Geparkt wird vor dem Senden: Ein Tipp trifft so nie auf einen Lauf, der noch nicht wartet. Entschieden wird nur, was
// agent.fn_run_claim_resume liefert, und sie liefert jede Wahl genau einem Aufrufer.
import { randomUUID } from 'node:crypto';
import { setTimeout as sleep } from 'node:timers/promises';
import { codeOf } from './log.ts';
import { checkPictureSequence, drawnEmoji, makePainter, pickPictures } from './card_picture.ts';
import { composeCards } from './card_text.ts';
import type { CardName, HitlTexts } from './card_text.ts';
import { firstStep, nextStep } from './gate.ts';
import type { GateStep } from './gate.ts';
import { senderLeft } from './runlog.ts';
import { cardButtons, rememberMessage, sendCardText } from './tap.ts';
import { escapeHtml } from './telegram.ts';
import { KernError } from './types.ts';
import type { Runner } from './agent.ts';
import type { Turn } from './ingress/turn.ts';
import type { ToolRunner, ToolRunnerDeps } from './write_tool.ts';
import type { CallContext, CardChoice, CardOutcome, CardStage, Db, Deliver, HttpClient, Json, JsonObject, Log, PendingWrite, RenderedCard, RunFrame, RunOutcome, Sender, TelegramOut } from './types.ts';

export interface ParkingDeps { db: Db; log: Log; tg: TelegramOut; http: HttpClient; ownerChatId: string; wakeUrl(runId: string): string; painterUrl: string;
  runner(): Runner; context(frame: RunFrame, sender: Sender): CallContext; tools: Pick<ToolRunner, 'commit' | 'cancelled'>; alert: ToolRunnerDeps['alert'];
  // Nur für Tests, siehe SWEEP_WAIT_MS.
  sweepWaitMs?: number }

export interface Parking {
  parkAndSend(frames: RunFrame[], sender: Sender): Promise<{ parked: true; token: string } | { parked: false; result: Json; unlinkAlerted?: true }>;
  resume(runId: string, opts?: { abort?: boolean }): Promise<RunOutcome | null>;
  wake(ref: { token?: string; run_id?: string }): Promise<void>;
  sweep(): Promise<number>;
  settleLater(runId: string): void;
}

const CARD_MINUTES = 10;
// Länger als die Karte: Der Chat bleibt gesperrt, bis ihr Ablauf verarbeitet ist.
const LOCK_MINUTES = 16;
// Nach dem Tipp schreibt die Kette noch Antwort und Gedächtnis.
const GRACE_MINUTES = 2;
const DUE_PER_SWEEP = 20;
// Ein Agent rechnet nach der Karte oft Minuten. Der Durchgang wartet nicht so lange, sonst bliebe die nächste fällige Karte liegen.
const SWEEP_WAIT_MS = 45_000;
const CARD_OF_STAGE: Record<Exclude<CardStage, 'info'>, CardName> = { owner: 'owner', member: 'member_co', member_info: 'member', co: 'co', self: 'member' };

interface CardMessage { id: number; kind: 'photo' | 'text'; text: string }
interface ClosedCard { outcome: CardOutcome; choice: CardChoice | null; messages: CardMessage[]; stage: CardStage }
type Claim = { ok: true; frames: RunFrame[]; card: ClosedCard; sender: Sender; deliver: Deliver; turn?: Turn | null } | { ok: false; reason: 'not_waiting' | 'card_open' };
interface CardSettings { theme: 'light' | 'dark'; pictures: boolean; budgetMs: number; maxImages: number }
// result = weiter mit diesem Ergebnis; parked = eine Karte ist offen, oder ein anderer Aufruf führt die Kette schon weiter.
// unlinkAlerted = der Owner weiß schon, dass ein Konto getrennt ist.
type Outcome = { parked: true; token: string } | { parked: false; result: Json; isError?: boolean; unlinkAlerted?: true };

// Getippte Nachricht: ihr Text, darunter der Ausgang. Grenzen von Telegram (Text 4096, Unterschrift 1024 sichtbare Zeichen) wie in
// core.sub_mark_tapped; gekürzt wird der Text der Karte, nie der Ausgang. html = derselbe Text mit Formatierung; ist er so zu lang, fällt sie weg.
export function markedHtml(kind: 'photo' | 'text', text: string, outcome: string, html = escapeHtml(text)): string {
  const line = outcome.trim().slice(0, 1000);
  const tail = line ? `\n\n${escapeHtml(line)}` : '';
  const visible = (s: string): number => s.replace(/<[^>]+>/g, '').replace(/&(amp|lt|gt|quot);/g, 'x').length;
  const [limit, step, size] = kind === 'photo' ? [1024, 50, visible] as const : [4096, 200, (s: string): number => s.length] as const;
  for (const body of [html, escapeHtml(text)]) if (size(body + tail) <= limit) return body + tail;
  let rest = text;
  while (rest.length > 0 && size(`${escapeHtml(rest)} …${tail}`) > limit) rest = rest.slice(0, Math.max(0, rest.length - step)).replace(/\s+\S*$/, '');
  return `${escapeHtml(rest)} …${tail}`;
}

export function makeParking(deps: ParkingDeps): Parking {
  const { db, log, tg } = deps;
  const host = db.as('host');
  const paint = makePainter({ url: deps.painterUrl }, deps.http);
  // Was der nächste Durchgang klärt. claim_id = Übernahme, deren Bestätigung verloren ging: Nur wenn genau sie die Kette hält, führt
  // niemand sie weiter.
  const unsettled = new Map<string, { run_id: string; claim_id?: string }>();
  let emoji: string[] | null = null;

  const leafOf = (frames: RunFrame[]): { leaf: RunFrame; pending: PendingWrite } => {
    const leaf = frames.at(-1);
    if (leaf?.pending?.kind !== 'write') throw new KernError('definition', 'park_without_write');
    return { leaf, pending: leaf.pending };
  };
  const alert = (where: string, err: unknown, runId?: string): Promise<void> => deps.alert(where, err, runId).catch(() => {});

  // Sperre, Merker und Notiz sind Komfort: Fällt eine aus, geht der Lauf trotzdem weiter.
  async function comfort<T>(where: string, runId: string, work: () => Promise<T>): Promise<T | null> {
    try { return await work(); } catch (err) {
      log('db_error', { where, run_id: runId, code: codeOf(err) });
      return null;
    }
  }
  const releaseLock = (p: PendingWrite, runId: string, minutes: number): Promise<unknown> =>
    comfort('release_lock', runId, () => host.fn('agent.fn_set_hitl_pending_released', { execution_id: p.gate_id, grace_minutes: minutes }));

  async function cardSettings(): Promise<CardSettings> {
    try {
      const c = await host.one<{ theme: string; pictures: string; budget: string; images: string }>(
        `SELECT core.fn_config_require('core', 'cards', 'theme') AS theme, core.fn_config_require('core', 'cards', 'confirm_picture') AS pictures,
                core.fn_config_require('core', 'cards', 'confirm_budget_ms') AS budget, core.fn_config_require('core', 'cards', 'max_images') AS images`);
      const budgetMs = Number(c!.budget);
      return { theme: c!.theme === 'dark' ? 'dark' : 'light', pictures: c!.pictures === 'true' && budgetMs > 0, budgetMs, maxImages: Number(c!.images) || 1 };
    } catch (err) {
      // Ohne Einstellungen bleibt die Text-Fassung.
      log('db_error', { where: 'card_settings', code: codeOf(err) });
      return { theme: 'light', pictures: false, budgetMs: 0, maxImages: 1 };
    }
  }

  async function compose(p: PendingWrite, chatId: string, name: CardName, maxImages: number): Promise<RenderedCard> {
    const texts = await db.as('core_ro').fn<HitlTexts>('core.fn_hitl_texts', { summary: p.summary as unknown as JsonObject, chat_id: chatId });
    emoji ??= drawnEmoji();
    const card = composeCards(p.summary, texts, { tier: p.tier, maxImages, emoji, unchangedHint: p.unchanged_hint })[name];
    if (!card?.parts.some((s) => s.trim())) throw new KernError('card', 'card_no_text');
    return card;
  }

  // summary bei jeder Karte: Nur darüber findet agent.fn_claim_hitl_unchanged später ihre Vorgängerin.
  const cardRow = (p: PendingWrite, stage: CardStage, card: RenderedCard, chatId: string, originChatId: string, resumeUrl: string | null): JsonObject => ({
    execution_id: p.gate_id, stage, approver_uid: chatId, card_chat_id: chatId, origin_chat_id: originChatId, ttl_minutes: CARD_MINUTES, resume_url: resumeUrl,
    summary: p.summary as unknown as JsonObject,
    choices: card.choices, buttons: card.buttons as unknown as Json, card_parts: card.parts, caption: card.caption, lang: card.lang, picture: card.picture as unknown as Json });

  // true = als Bild draußen. Erst sind alle Bilder gemalt, dann geht das erste raus.
  async function sendPictures(token: string, chatId: string, card: RenderedCard, s: CardSettings): Promise<boolean> {
    if (!card.picture?.length) return false;
    const fallback = (reason: string): false => { log('card_text_fallback', { reason }); return false; };
    if (!s.pictures) return fallback('switched_off');
    const until = Date.now() + s.budgetMs;
    const candidates = card.picture.filter((c) => c.length <= s.maxImages);
    const pick = await pickPictures(candidates, (spec) => paint(spec, { theme: s.theme, lang: card.lang, budgetMs: until - Date.now() }));
    if ('text' in pick) return fallback(pick.text);
    const specs = candidates[pick.candidate]!;
    const last = specs.length - 1;
    const captions = specs.map((spec, i) => (i === last ? card.caption : spec.caption));
    const bad = checkPictureSequence(specs, captions);
    if (bad) return fallback(bad);
    try {
      for (const [i, png] of pick.images.entries()) {
        const id = await tg.sendPhoto(chatId, png, { caption: captions[i], ...(i === last ? { buttons: cardButtons(token, card.buttons) } : {}) });
        if (i === last) await rememberMessage(deps, token, { id, kind: 'photo', text: card.caption });
      }
      return true;
    } catch (err) { return fallback(codeOf(err)); }
  }

  async function sendCard(token: string, chatId: string, card: RenderedCard, s: CardSettings): Promise<void> {
    const picture = await sendPictures(token, chatId, card, s);
    if (!picture) await sendCardText(deps, { token, chatId, parts: card.parts, buttons: card.buttons });
    log('card_sent', { form: picture ? 'picture' : 'text' });
  }

  const claim = (runId: string, abort: boolean, claimId: string): Promise<Claim> => host.fn<Claim>('agent.fn_run_claim_resume', { run_id: runId, abort, claim_id: claimId });

  // Die Karte kam nicht an: nichts schreiben, Sperre sofort weg, der Lauf geht mit dieser Auskunft weiter.
  async function cardFailed(frames: RunFrame[], sender: Sender, err: unknown): Promise<Outcome> {
    const { leaf, pending } = leafOf(frames);
    await releaseLock(pending, leaf.run_id, 0);
    log('card_closed', { run_id: leaf.run_id, outcome: 'card_failed', code: codeOf(err) });
    await alert(pending.tool, err, leaf.run_id);
    return { parked: false, result: await deps.tools.cancelled(pending, 'card_failed', undefined, deps.context(leaf, sender)) };
  }

  async function present(frames: RunFrame[], sender: Sender, step: Extract<GateStep, { do: 'card' }>): Promise<Outcome> {
    const { leaf, pending } = leafOf(frames);
    const p: PendingWrite = { ...pending, stage: step.stage };
    const waiting: RunFrame[] = [...frames.slice(0, -1), { ...leaf, pending: p }];
    const chatId = step.to === 'owner' ? deps.ownerChatId : sender.chat_id;
    let card: RenderedCard;
    let settings: CardSettings;
    try {
      settings = await cardSettings();
      card = await compose(p, sender.chat_id, step.card, settings.maxImages);
    } catch (err) { return cardFailed(waiting, sender, err); }

    await comfort('create_lock', leaf.run_id, () => host.fn('agent.fn_create_hitl_pending', { chat_id: sender.chat_id, execution_id: p.gate_id, ttl_minutes: LOCK_MINUTES, own_card: step.ownCard }));
    let token: string | undefined;
    try {
      token = await db.tx('host', async (q) => {
        const opened = await q.fn<{ token: string }>('agent.fn_open_hitl_card', cardRow(p, step.stage, card, chatId, sender.chat_id, deps.wakeUrl(leaf.run_id)));
        await q.fn('agent.fn_run_park', { token: opened.token, frames: waiting as unknown as Json });
        return opened.token;
      });
      log('card_opened', { run_id: leaf.run_id, stage: step.stage, tool: p.tool });
      await sendCard(token, chatId, card, settings);
      return { parked: true, token };
    } catch (err) {
      // Auch nach einem Fehler kann der Lauf warten (verlorene Bestätigung des COMMIT) oder der Tipp schon da sein (Karte kam trotz
      // Fehlermeldung an). Eine vermerkte Wahl gilt; sonst wartete der Lauf auf eine Karte, die niemand sieht.
      const claimId = randomUUID();
      let back: Claim;
      try { back = await claim(leaf.run_id, true, claimId); } catch (claimErr) {
        // Nie geparkt: Niemand sonst führt die Kette, der Aufrufer beendet sie.
        if (token === undefined) throw claimErr;
        // Der Lauf wartet noch, oder nur die Bestätigung ging verloren. Der Aufrufer darf ihn nicht beenden: Ein Tipp kann ihn schon führen.
        unsettled.set(claimId, { run_id: leaf.run_id, claim_id: claimId });
        log('db_error', { where: 'claim', run_id: leaf.run_id, code: codeOf(claimErr) });
        await alert(pending.tool, err, leaf.run_id);
        return { parked: true, token };
      }
      if (back.ok && back.card.choice !== null) return decide(back.frames, back.sender, back.card);
      if (!back.ok && token !== undefined) return { parked: true, token };
      return cardFailed(waiting, sender, err);
    }
  }

  // Einweg-Info an den Owner. Sie ist bei owner_info seine einzige Kontrolle: Kommt sie nicht an, wird nicht geschrieben.
  async function informOwner(p: PendingWrite, runId: string, sender: Sender): Promise<void> {
    const settings = await cardSettings();
    const card = await compose(p, sender.chat_id, 'info', settings.maxImages);
    const { token } = await host.fn<{ token: string }>('agent.fn_open_hitl_card', cardRow(p, 'info', card, deps.ownerChatId, sender.chat_id, null));
    try { await sendCard(token, deps.ownerChatId, card, settings); } catch (err) {
      await comfort('close_card', runId, () => host.fn('agent.fn_close_hitl_card', { token }));
      throw err;
    }
  }

  // Nur Anzeige: Knöpfe weg, darunter der Ausgang. Eine abgelaufene Karte bleibt, wie sie ist. revoked = die Wahl zählt nicht mehr, dann
  // stünde ihr Ausgang („Gebucht“) falsch da.
  async function markTapped(p: PendingWrite, chatId: string, card: ClosedCard, revoked: boolean): Promise<void> {
    if (card.choice === null || card.stage === 'info' || !card.messages?.length) return;
    const to = card.stage === 'owner' || card.stage === 'co' ? deps.ownerChatId : chatId;
    let line = '';
    try {
      line = revoked
        ? (await host.one<{ t: string }>("SELECT core.fn_ui_text('core.hitl.tap_expired', agent.fn_run_sender($1)->>'lang') AS t", [to]))?.t ?? ''
        : (await compose(p, chatId, CARD_OF_STAGE[card.stage], 1)).outcome[card.choice] ?? '';
    } catch (err) { log('db_error', { where: 'mark_tapped', code: codeOf(err) }); }
    await Promise.all(card.messages.map((m) => (m.kind === 'photo' ? tg.editCaption : tg.editText)(to, m.id, markedHtml(m.kind, m.text, line))));
  }

  // Wurde seit dem Tipp ein Konto getrennt, das für diesen Schreibvorgang zählt? Bei owner und co entscheidet der Owner, nicht der Chat des
  // Laufs: Ihn darf auch ein Fremder oder ein Test-Chat gefragt haben. Ein Lesefehler wirft, geschrieben wird dann nicht.
  async function accountGone(p: PendingWrite, runId: string, card: ClosedCard): Promise<boolean> {
    if (await senderLeft(db, runId)) return true;
    if (card.outcome !== 'approved' || (card.stage !== 'owner' && card.stage !== 'co')) return false;
    const row = await host.one<{ owner: boolean }>(
      "SELECT (agent.fn_run_sender(approver_uid::text)->>'is_owner')::boolean AS owner FROM agent.hitl_cards WHERE execution_id = $1 AND stage = $2", [p.gate_id, card.stage]);
    return row?.owner !== true;
  }

  // Eine geschlossene Karte auswerten: nächste Karte, schreiben oder absagen.
  async function decide(frames: RunFrame[], sender: Sender, card: ClosedCard): Promise<Outcome> {
    const { leaf, pending } = leafOf(frames);
    const runId = leaf.run_id;
    log('card_closed', { run_id: runId, stage: card.stage, outcome: card.outcome });
    const step = async (fields: JsonObject): Promise<void> => { await comfort('run_step', runId, () => host.fn('agent.fn_run_step', { run_id: runId, ...fields })); };
    await step({ kind: 'resume', ref: pending.tool_use_id, name: pending.tool, ok: card.outcome === 'approved', code: card.outcome });
    const revoked = await accountGone(pending, runId, card);
    void markTapped(pending, sender.chat_id, card, revoked).catch((err) => { log('telegram_error', { where: 'mark_tapped', code: codeOf(err) }); });
    await releaseLock(pending, runId, GRACE_MINUTES);

    const ctx = deps.context(leaf, sender);
    let next = nextStep(pending.tier, card.stage, revoked && card.outcome === 'approved' ? 'expired' : card.outcome);
    // Gehört das Konto dem Chat des Laufs, beendet der Runner die Kette (reenter in agent.ts).
    if (revoked) await alert(pending.tool, new KernError('run', 'sender_unlinked'), runId);
    if (next.do === 'card') return present(frames, sender, next);
    if (next.do === 'info_then_approve') {
      try { await informOwner(pending, runId, sender); } catch (err) { return cardFailed(frames, sender, err); }
      next = { do: 'approved' };
    }
    if (next.do !== 'approved') {
      const outcome = next.do === 'cancelled' ? next.outcome : 'expired';
      await comfort('mark_declined', runId, () => host.fn('agent.fn_set_hitl_pending_declined', { execution_id: pending.gate_id, summary: pending.summary as unknown as JsonObject }));
      const taken = await comfort('take_note', runId, () => host.fn<{ note: string | null }>('agent.fn_take_hitl_note', { execution_id: pending.gate_id, approved: false }));
      return { parked: false, result: await deps.tools.cancelled(pending, outcome, taken?.note || undefined, ctx), ...(revoked ? { unlinkAlerted: true } : {}) };
    }
    await comfort('mark_approved', runId, () => host.fn('agent.fn_set_hitl_pending_approved', { execution_id: pending.gate_id }));
    try {
      return { parked: false, result: await deps.tools.commit(pending, ctx) };
    } catch (err) {
      if (err instanceof KernError && err.code === 'write_unknown') throw err;
      const code = codeOf(err);
      log('tool_error', { run_id: runId, tool: pending.tool, code });
      await step({ kind: 'error', ref: pending.tool_use_id, name: pending.tool, ok: false, code });
      await alert(pending.tool, err, runId);
      return { parked: false, result: { ok: false, error: 'tool_failed' }, isError: true };
    }
  }

  async function resume(runId: string, opts: { abort?: boolean } = {}): Promise<RunOutcome | null> {
    const claimId = randomUUID();
    let c: Claim;
    try { c = await claim(runId, opts.abort === true, claimId); } catch (err) {
      unsettled.set(claimId, { run_id: runId, claim_id: claimId });
      log('db_error', { where: 'claim', run_id: runId, code: codeOf(err) });
      await alert('kern resume', err, runId);
      return null;
    }
    if (!c.ok) return null;
    const root = c.frames[0]!.run_id;
    if (c.turn) c.frames[0]!.turn = c.turn;
    log('run_resumed', { run_id: root, stage: c.card.stage, outcome: c.card.outcome });
    try {
      const o = await decide(c.frames, c.sender, c.card);
      if (o.parked) return { status: 'parked', run_id: root, token: o.token };
      return await deps.runner().continueChain(c.frames, c.sender, c.deliver, { value: o.result, ...(o.isError ? { isError: true } : {}), ...(o.unlinkAlerted ? { unlinkAlerted: true } : {}) });
    } catch (err) {
      // Die Kette steht auf 'running' und gehört nur noch diesem Aufruf. Was gespeichert ist, weiß die Datenbank: Sie beendet den Lauf,
      // sobald sie antwortet; erst danach erfährt es der Nutzer.
      const code = codeOf(err);
      log('run_failed', { run_id: root, code });
      settleLater(root);
      await alert('kern resume', err, runId);
      return { status: 'failed', run_id: root, code };
    }
  }

  async function due(ref: { token?: string; run_id?: string; limit?: number }, waitMs?: number): Promise<number> {
    const { runs } = await host.fn<{ runs: { run_id: string }[] }>('agent.fn_run_list_due', { ...ref });
    let resumed = 0;
    const all = Promise.all(runs.map(async (r) => {
      try { if (await resume(r.run_id) !== null) resumed++; } catch (err) { log('db_error', { where: 'resume', run_id: r.run_id, code: codeOf(err) }); }
    }));
    await (waitMs === undefined ? all : Promise.race([all, sleep(waitMs, undefined, { ref: false })]));
    return resumed;
  }

  function settleLater(runId: string): void { unsettled.set(runId, { run_id: runId }); }

  async function settleNow(key: string, p: { run_id: string; claim_id?: string }): Promise<void> {
    const runId = p.run_id;
    let r: { failed: number; messages: { chat_id: string; text: string }[] };
    try { r = await host.fn('agent.fn_run_recover', p); } catch (err) {
      log('db_error', { where: 'recover', run_id: runId, code: codeOf(err) });
      return;
    }
    unsettled.delete(key);
    log('run_recovered', { run_id: runId, failed: r.failed, messages: r.messages.length });
    for (const m of r.messages) {
      try { await tg.sendText(m.chat_id, m.text); } catch (err) { await alert('kern recover', err, runId); }
    }
  }

  return {
    async parkAndSend(frames, sender) {
      const { pending } = leafOf(frames);
      const first = firstStep(pending.tier, sender);
      if (first.do !== 'card') throw new KernError('definition', 'park_without_card');
      const o = await present(frames, sender, first);
      return o.parked ? o : { parked: false, result: o.result, ...(o.unlinkAlerted ? { unlinkAlerted: true } : {}) };
    },
    resume,
    async wake(ref) {
      if (!ref.token && !ref.run_id) return;
      await due({ token: ref.token, run_id: ref.run_id });
    },
    async sweep() {
      for (const [key, p] of [...unsettled]) await settleNow(key, p);
      return due({ limit: DUE_PER_SWEEP }, deps.sweepWaitMs ?? SWEEP_WAIT_MS);
    },
    settleLater,
  };
}
