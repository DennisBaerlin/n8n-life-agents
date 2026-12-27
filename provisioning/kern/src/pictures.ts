// Bilder senden: ein Weg für Karten, offene Fragen, Listen und Zeitpläne. Erst sind alle Bilder gemalt, dann geht das erste hinaus; danach die
// Knöpfe am letzten. Vorbilder: core.sub_hitl_send, pictureMessages (list_picture.js), New-ListPhotoChain.
import { setTimeout as sleep } from 'node:timers/promises';
import { checkPictureSequence, makePainter, pickPictures } from './card_picture.ts';
import type { PaintResult } from './card_picture.ts';
import { codeOf } from './log.ts';
import type { Db, HttpClient, Log, PictureCandidate, PictureSpec, PicturesOrder, TelegramOut } from './types.ts';

export interface PictureDeps { db: Pick<Db, 'as'>; tg: Pick<TelegramOut, 'sendPhoto' | 'sendText'>; http: HttpClient; log: Log; painterUrl: string }
// budgetMs 0 = keine Bilder. stepMs = Obergrenze ab dem zweiten Bild.
export interface PaintSettings { theme: 'light' | 'dark'; budgetMs: number; maxImages: number; stepMs?: number }

// Malzeit-Grenze des Malers (8 s) und der Weg dahin; das erste Bild darf wegen seines Kaltstarts alles nutzen.
const STEP_MS = 8_500;

// confirm = Bestätigungs-Karten: eigenes Budget und ein Schalter. Fehlt eine Einstellung, bleibt der Text.
export async function paintSettings(d: Pick<PictureDeps, 'db' | 'log'>, kind: 'confirm' | 'paint'): Promise<PaintSettings> {
  try {
    const c = await d.db.as('host').one<{ theme: string; on: string; budget: string; images: string }>(
      `SELECT core.fn_config_require('core', 'cards', 'theme') AS theme, core.fn_config_require('core', 'cards', 'confirm_picture') AS "on",
              core.fn_config_require('core', 'cards', $1::text) AS budget, core.fn_config_require('core', 'cards', 'max_images') AS images`, [`${kind}_budget_ms`]);
    const off = kind === 'confirm' && c!.on !== 'true';
    return { theme: c!.theme === 'dark' ? 'dark' : 'light', budgetMs: off ? 0 : Number(c!.budget), maxImages: Number(c!.images) || 1, ...(kind === 'paint' ? { stepMs: STEP_MS } : {}) };
  } catch (err) {
    d.log('db_error', { where: 'card_settings', code: codeOf(err) });
    return { theme: 'light', budgetMs: 0, maxImages: 1 };
  }
}

type Paint = (spec: PictureSpec) => Promise<PaintResult>;
type Picked = { images: Buffer[]; specs: PictureCandidate };

async function pick(candidates: { specs: PictureCandidate; tallest?: PictureCandidate }[], paint: Paint): Promise<Picked | { text: string }> {
  let best: Picked | null = null;
  for (let at = 0; at < candidates.length;) {
    const found = await pickPictures(candidates.slice(at).map((c) => c.specs), paint);
    if ('text' in found) return best ?? found;
    at += found.candidate;
    const { specs, tallest } = candidates[at++]!;
    best = { images: found.images, specs };
    const probe = tallest && await pickPictures([tallest], paint);
    // Nur zu hoch zählt: Ist das Budget aufgebraucht, bleibt das Bild, das schon da ist.
    if (!probe || !('text' in probe) || probe.text !== 'too_tall') return best;
  }
  return best ?? { text: 'too_tall' };
}

async function show(d: PictureDeps, o: PicturesOrder, s: PaintSettings): Promise<{ ids: number[] } | { text: string }> {
  if (!(s.budgetMs > 0)) return { text: 'switched_off' };
  const paint = makePainter({ url: d.painterUrl }, d.http);
  const until = Date.now() + s.budgetMs;
  let step = Infinity;
  const picked = await pick(o.candidates.map((specs, i) => ({ specs, tallest: o.probe?.[i] })).filter((c) => c.specs.length <= s.maxImages), (spec) => {
    const budgetMs = Math.min(until - Date.now(), step);
    step = s.stepMs ?? Infinity;
    return paint(spec, { theme: s.theme, lang: o.lang, budgetMs });
  });
  if ('text' in picked) return picked;
  const { images, specs } = picked;
  const last = images.length - 1;
  const captions = specs.map((spec, i) => (i === last ? o.caption ?? spec.caption : spec.caption));
  const bad = checkPictureSequence(specs, captions);
  if (bad) return { text: bad };
  if (last > 0 && o.announce) {
    const { text, button } = o.announce(images.length);
    // telegram_error steht schon im Protokoll.
    await d.tg.sendText(o.chatId, text, { buttons: [[button]], once: true }).catch(() => {});
  }
  const buttons = typeof o.buttons === 'function' ? o.buttons(images.length) : o.buttons;
  const ids: number[] = [];
  for (const [i, png] of images.entries()) {
    if (i > 0 && o.gapMs) await sleep(o.gapMs);
    ids.push(await d.tg.sendPhoto(o.chatId, png, { caption: captions[i], ...(i === last ? { buttons } : {}) }));
  }
  return { ids };
}

// null = Text schicken: Entweder ging nichts hinaus, oder mitten in der Folge nahm Telegram ein Bild nicht an.
export async function sendPictures(d: PictureDeps, o: PicturesOrder, s?: PaintSettings): Promise<{ ids: number[] } | null> {
  let reason: string;
  try {
    const sent = await show(d, o, s ?? await paintSettings(d, 'paint'));
    if ('ids' in sent) return sent;
    reason = sent.text;
  } catch (err) { reason = codeOf(err); }
  d.log('card_text_fallback', { reason });
  return null;
}
