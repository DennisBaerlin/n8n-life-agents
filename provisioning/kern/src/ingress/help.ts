// Übersicht hinter /help und dem Knopf help:overview. Vorbild: „Split help“ in agent.orchestrator.ps1.
import { escapeHtml } from '../telegram.ts';
import type { IngressDeps } from './types.ts';

// Wie Build-ComposedCatalog (scripts/build/lib/catalog.ps1): Der Bau sichert dort, dass kein Abschnitt länger ist.
const PACK_BUDGET = 4000;

export function splitHelp(content: string, t: { unavailable: string; index: string }): string[] {
  const raw = content.replace(/\r\n/g, '\n');
  if (!raw.trim()) return [t.unavailable];
  const plain = (s: string): string => s.replace(/^##\s*/gm, '> ').replace(/^#\s*/gm, '');
  const [preamble = '', ...blocks] = raw.split(/(?=^## )/m);
  const titles = blocks.map((b) => /^##\s+(.+)$/m.exec(b)?.[1]?.trim()).filter(Boolean);
  const packed: string[] = [];
  let current = '';
  for (const block of blocks.map((b) => plain(b).replace(/\s+$/, ''))) {
    if (current && current.length + 2 + block.length > PACK_BUDGET) { packed.push(current); current = block; }
    else current = current ? `${current}\n\n${block}` : block;
  }
  if (current) packed.push(current);
  const parts = [`${plain(preamble).trim()}\n\n${t.index}\n${titles.map((h) => `• ${h}`).join('\n')}`, ...packed];
  return parts.map((p, i) => `(${i + 1}/${parts.length})\n${p}`);
}

export async function sendHelp(chatId: string, d: Pick<IngressDeps, 'db' | 'tg' | 'texts'>): Promise<void> {
  const t = await d.texts({ chatId, keys: ['core.help.unavailable', 'core.help.index'] });
  const row = await d.db.as('host').one<{ content: string }>('SELECT content FROM core.help_catalog WHERE lang IN ($1, \'en\') ORDER BY (lang = $1) DESC LIMIT 1', [t.lang]);
  // Als HTML, damit der Ausgang ein Paket (bis 4000 Zeichen) nicht noch einmal teilt.
  for (const part of splitHelp(row?.content ?? '', { unavailable: t.text('core.help.unavailable'), index: t.text('core.help.index') })) {
    await d.tg.sendText(chatId, escapeHtml(part), { html: true });
  }
}
