// Gemeinsames der festen Menüs: deterministisch, ohne Modell. Gelesen wird mit der Haupt-Rolle, nie core_ro.
import { makeRenderer } from '../../card_text.ts';
import { codeOf } from '../../log.ts';
import type { InlineButton, Renderer } from '../../types.ts';
import type { IngressDeps } from '../types.ts';

export type MenuDeps = Pick<IngressDeps, 'tg' | 'log' | 'texts'> & { db: Pick<IngressDeps['db'], 'as'> };
export interface Menu { text: string; buttons: InlineButton[][] }

// Welche Texte ein Menü braucht, weiß nur sein Bau: Der erste Durchgang läuft ohne Katalog und merkt sich jeden gefragten Schlüssel.
// build darf darum nichts tun außer rechnen.
export async function withTexts<T>(d: MenuDeps, chatId: string, build: (r: Renderer) => T): Promise<T> {
  const keys = new Set<string>();
  const t = new Proxy<Record<string, string>>({}, { getOwnPropertyDescriptor: (_t, key) => { keys.add(String(key)); return undefined; } });
  build(makeRenderer({ lang: 'en', locale: 'en-GB', t }, {}));
  return build(await d.texts({ chatId, keys: [...keys] }));
}

export async function sendMenu(d: MenuDeps, chatId: string, build: (r: Renderer) => Menu): Promise<void> {
  const { text, buttons } = await withTexts(d, chatId, build);
  await d.tg.sendText(chatId, text, { buttons });
}

// Für Lesewege, deren Ausfall das Menü nicht verhindern soll.
export async function orLog<T>(d: Pick<MenuDeps, 'log'>, where: string, work: Promise<T>): Promise<T | null> {
  try { return await work; } catch (err) { d.log('ingress_error', { where, code: codeOf(err) }); return null; }
}
