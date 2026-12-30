// Karten-Zeilen als fertiges HTML für Telegram, höchstens eine Nachricht lang. Zwilling von Get-CardRenderJs (scripts/build/lib/build_helpers.ps1),
// das die Karten aus der Übersicht-App setzt; verglichen in test/ingress_deliver.test.ts.
export interface Line { kind?: string; text?: string; title?: string; items?: { state?: string; text?: string }[]; symbol?: string; name?: string; value?: string; note?: string; flag?: string }
export interface Card { lines?: Line[] }

export const escapeHtml = (s: string): string => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

// html = schon fertiger Text des Links.
export const linkHtml = (url: string, html: string): string => `<a href="${escapeHtml(url).replace(/"/g, '&quot;')}">${html}</a>`;
export const isWebUrl = (url: string | undefined): url is string => /^https?:\/\//.test(url ?? '');

const LIMIT = 4096;
const WARN = '⚠️';
const MARK: Record<string, string> = { done: '✅', current: '▶️', open: '◻️' };
const filled = (value: unknown): string => (value === null || value === undefined ? '' : escapeHtml(String(value).trim()));

function segment(l: Line): string {
  const text = filled(l.text);
  switch (l.kind) {
    case 'list': return (l.items ?? []).flatMap((x) => (filled(x.text) ? [`${MARK[x.state ?? ''] ?? MARK.open} ${filled(x.text)}`] : [])).join('\n');
    case 'item': return filled(l.name) && [`${filled(l.symbol)} <b>${filled(l.name)}</b>`.trim(), filled(l.value), filled(l.note), filled(l.flag) && `${WARN} ${filled(l.flag)}`].filter(Boolean).join(' · ');
  }
  if (!text) return '';
  switch (l.kind) {
    case 'head': case 'label': case 'total': return `<b>${text}</b>`;
    case 'expand': return `<blockquote expandable>${filled(l.title) && `<b>${filled(l.title)}</b>\n`}${text}</blockquote>`;
    case 'warning': return text.startsWith(WARN[0]!) ? text : `${WARN} ${text}`;
    case 'hint': return `<i>${text}</i>`;
    default: return text;
  }
}

const isBlock = (kind: string): boolean => kind === 'quote' || kind === 'expand';
function joined(lines: Line[]): string {
  const parts: { kind: string; html: string }[] = [];
  for (const l of lines) {
    const html = segment(l);
    if (!html) continue;
    const kind = l.kind || 'text';
    const prev = parts.at(-1);
    if (prev && ((kind === prev.kind && ['quote', 'row', 'item'].includes(kind)) || (kind === 'item' && prev.kind === 'label'))) { prev.html += `\n${html}`; prev.kind = kind; } else parts.push({ kind, html });
  }
  // Einen Zitat-Block setzt Telegram selbst mit Abstand ab.
  return parts.map((p, i) => `${i === 0 ? '' : isBlock(p.kind) || isBlock(parts[i - 1]!.kind) ? '\n' : '\n\n'}${p.kind === 'quote' ? `<blockquote>${p.html}</blockquote>` : p.html}`).join('');
}

export function cardHtml(card: Card | undefined): string {
  let lines = (card?.lines ?? []).map((l) => ({ ...l }));
  let html = joined(lines);
  // Zu lang: erst die längsten Fließtexte kürzen, dann Zeilen vom Ende weglassen.
  for (let i = 0; i < 20 && html.length > LIMIT; i++) {
    const longest = lines.filter((l) => l.kind === 'text' || l.kind === 'expand').reduce<Line | null>((best, l) => ((l.text?.length ?? 0) > (best?.text?.length ?? 0) ? l : best), null);
    if (!longest?.text || longest.text.length < 40) break;
    longest.text = `${longest.text.slice(0, Math.max(20, longest.text.length - (html.length - LIMIT) - 20)).replace(/\s+\S*$/, '')} …`;
    html = joined(lines);
  }
  while (html.length > LIMIT && lines.length > 1) { lines = lines.slice(0, -1); html = joined(lines); }
  return html.slice(0, LIMIT);
}
