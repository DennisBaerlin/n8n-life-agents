// Bestätigungs-Karte -> Daten der Bild-Vorlage object. Portierung von packages/core/build/cards/object_picture.js, picture_sequence.js
// und pickPictures (list_picture.js); die Sollwerte prüft test/card_picture.test.ts.
// Nie kürzen: Was der Maler nicht annimmt (Fließtext, Wert über FIELD_CHARS = LIMITS.fieldChars in card_renderer/server.mjs) oder als
// leere Stelle malt (Emoji außerhalb der gezeichneten Auswahl), kommt als Text-Fassung.
import { readFileSync } from 'node:fs';
import type { CardLine, CardSummary, HttpClient, Json, JsonObject, Lang, PictureCandidate, PictureSpec, Renderer } from './types.ts';

// stamp = fertiges Datum, requester = fertiger Text (nur Antrag), emoji = gezeichnete Auswahl (ohne Angabe ungeprüft).
export interface PictureOptions { theme: 'light' | 'dark'; maxImages: number; stamp?: string; requester?: string; emoji?: string[] }

const FIELD_CHARS = 200;
const NAME_LABEL = /^(core\.label\.name|\w+\.label\.designation)$/;
const NO_FIELD: readonly CardLine['kind'][] = ['note', 'heading', 'raw', 'body'];
const EMOJI_FILE = new URL('../../../packages/core/build/cards/emoji.txt', import.meta.url);

type Field = { label: string; value: string; before?: string };

export function drawnEmoji(): string[] {
  return readFileSync(EMOJI_FILE, 'utf8').split('\n').map((l) => l.trim()).filter(Boolean);
}

export function objectPicture(summary: CardSummary, r: Renderer, opts: PictureOptions): { text: string } | { candidates: PictureCandidate[] } {
  const lines = (Array.isArray(summary.lines) ? summary.lines : []).filter((l) => l && l.detail !== true);
  if (lines.some((l) => l.kind === 'body' && !r.isEmpty(l.value))) return { text: 'body' };
  const upper = (s: string): string => { try { return s.toLocaleUpperCase(r.locale); } catch { return s.toUpperCase(); } };
  const label = (l: CardLine): string => (l.label || l.label_fallback ? r.label(l) : '');
  const value = (l: CardLine): string => r.val(l) + (l.is_default ? ` ${r.text('core.fmt.default_suffix')}` : '');

  // Unter einer Überschrift zählt kein Name: Sammel-Karten haben je Block einen, keiner steht für die ganze Karte.
  const firstHeading = lines.findIndex((l) => l.kind === 'heading');
  const object = lines.find((l) => l.object === true)
    ?? (firstHeading < 0 ? lines : lines.slice(0, firstHeading)).find((l) => !NO_FIELD.includes(l.kind) && NAME_LABEL.test(l.label ?? '') && !r.isEmpty(l.value));
  const big = lines.find((l) => l.headline === true && l !== object);

  // open = Überschrift mit Wert, unter der noch keine Zeile kam: Bleibt sie leer, wird sie selbst zur Zeile.
  const notes: { text: string; tone: string }[] = [];
  const flat: { band: string; field: Field }[] = [];
  let band = ''; let open = '';
  const keepOpen = (): void => { if (open) flat.push({ band: '', field: { label: '', value: open } }); open = ''; };
  const push = (field: Field): void => { open = ''; flat.push({ band, field }); };
  for (const l of lines) {
    if (l === object || l === big || l.kind === 'body') continue;
    if (l.kind === 'note') {
      const text = r.fill(String(l.value), l.params);
      const warn = /^\s*⚠/u.test(text);
      notes.push({ text: text.replace(/^\s*(⚠️?|👉|🔔)\s*/u, ''),
        tone: l.tone || (warn ? (summary.card_kind === 'delete' || summary.card_kind === 'end' ? 'alert' : 'warn') : 'info') });
    } else if (l.kind === 'heading') {
      keepOpen();
      open = r.isEmpty(l.value) ? '' : `${label(l)}: ${String(l.value)}`;
      band = upper(open || label(l));
    } else if (l.kind === 'raw') {
      if (!r.isEmpty(l.value)) push({ label: '', value: typeof l.value === 'object' ? r.val(l.value) : String(l.value) });
    } else {
      push({ label: label(l), value: value(l), ...(l.before !== null && l.before !== undefined ? { before: r.val(l.before) } : {}) });
    }
  }
  keepOpen();
  if (!flat.length && !object) return { text: 'empty' };

  const action = summary.title ? r.fill(summary.title, summary.title_params) : '';
  const base = { requester: opts.requester || '', action: object ? action : '', symbol: summary.symbol ? String(summary.symbol) : '', name: object ? value(object) : action,
    headline: big ? value(big) : '', headline_note: big ? label(big) : '' };
  const stamp = opts.stamp ? r.fill('core.list.stamp', { date: opts.stamp }) : '';
  const texts = [base.requester, base.action, base.name, base.headline, base.headline_note, ...notes.map((n) => n.text),
    ...flat.flatMap((x) => [x.band, x.field.label, x.field.value, x.field.before || ''])];
  if (texts.some((t) => t.length > FIELD_CHARS)) return { text: 'long_value' };
  // Nur was als Emoji gemalt wird (Emoji_Presentation oder VS16); ™ oder ✓ kommen aus der Schrift.
  const bare = (e: string): string => e.replace(/\uFE0F/g, '');
  const drawn = opts.emoji?.map(bare);
  if (drawn && texts.some((t) => (t.match(/\p{Emoji_Presentation}|\p{Extended_Pictographic}\uFE0F/gu) ?? []).some((e) => !drawn.includes(bare(e))))) return { text: 'emoji' };

  // Gleiche Bänder hintereinander sind ein Abschnitt; ein geteilter Abschnitt trägt sein Band auf jedem Bild.
  const sections = (part: typeof flat): JsonObject[] => {
    const out: { label: string; fields: Field[] }[] = [];
    for (const x of part) {
      if (out.at(-1)?.label !== x.band) out.push({ label: x.band, fields: [] });
      out.at(-1)!.fields.push(x.field);
    }
    return out;
  };
  const image = (part: typeof flat, i: number, n: number, compact: boolean): PictureSpec => ({
    template: 'object',
    data: { ...base, sections: sections(part), notes: i === n ? notes : [], stamp, more: '',
      part: n > 1 ? r.fill('core.list.picture_of', { i, n }) : '', ...(compact ? { compact: true } : {}) },
    caption: i < n ? r.text('core.hitl.caption_part') : '',
  });
  // Stufen für zu hohe Karten: ein Bild, kompakt, 2 bis maxImages Bilder.
  const candidates: PictureCandidate[] = [[image(flat, 1, 1, false)], [image(flat, 1, 1, true)]];
  for (let n = 2; n <= Math.min(Math.max(1, Number(opts.maxImages) || 1), flat.length); n++) {
    const per = Math.ceil(flat.length / n);
    const imgs = Array.from({ length: n }, (_, k) => flat.slice(k * per, (k + 1) * per));
    if (imgs.some((p) => !p.length)) continue;
    candidates.push(imgs.map((p, j) => image(p, j + 1, n, false)));
  }
  return { candidates };
}

// Vorlage notice, eine Karte auf einem oder mehreren Bildern: Die Zahlungszeilen am Anfang verteilen sich gleichmäßig. Alles ab dem ersten anderen
// Eintrag (Abschnitt), der Hinweis im Fuß und die Streifen stehen nur auf dem letzten, neben Frage und Knöpfen; Titel, Konten, Summe und Stand auf
// jedem. Ob geteilt wird, entscheidet der Maler (pickPictures); was über cards.max_images liegt, lässt sendPictures weg.
export function noticePictures({ template, data, caption }: PictureSpec, texts: { tag: string; caption: string }): PictureCandidate[] {
  const entries = (Array.isArray(data.body) ? data.body : []) as JsonObject[];
  const other = entries.findIndex((e) => !e?.row);
  const rows = other < 0 ? entries.length : other;
  const { hint, warn, alert, more, ...shared } = data;
  const candidates: PictureCandidate[] = [[{ template, data, caption }]];
  for (let n = 2; n <= rows; n++) {
    const per = Math.ceil(rows / n);
    if (per * (n - 1) >= rows) continue;
    candidates.push(Array.from({ length: n }, (_, k) => {
      const last = k === n - 1;
      return { template, caption: last ? caption : texts.caption,
        data: { ...(last ? data : shared), body: entries.slice(k * per, last ? undefined : (k + 1) * per), part: texts.tag.replace('{i}', String(k + 1)).replace('{n}', String(n)) } };
    }));
  }
  return candidates;
}

export type PaintResult = { ok: true; png: Buffer } | { ok: false; reason: string };

// Erst alle Bilder eines Kandidaten, dann senden (nie eine halbe Folge). too_tall -> nächster Kandidat, jeder andere Grund -> Text.
export async function pickPictures(candidates: PictureCandidate[], paint: (spec: PictureSpec) => Promise<PaintResult>): Promise<{ images: Buffer[]; candidate: number } | { text: string }> {
  next: for (const [candidate, specs] of candidates.entries()) {
    const images: Buffer[] = [];
    for (const spec of specs) {
      const p = await paint(spec);
      if (p.ok) { images.push(p.png); continue; }
      if (p.reason === 'too_tall') continue next;
      return { text: p.reason || 'paint_failed' };
    }
    return { images, candidate };
  }
  return { text: 'too_tall' };
}

// '' = gut. Mehrere Bilder: jedes trägt eine eigene Marke „Bild i von n“, jedes vor dem letzten eine Zeile darunter (sonst wirkt ein
// Folge-Bild wie die alte Karte noch einmal). Ein Bild: keine Marke.
export function checkPictureSequence(specs: PictureSpec[], texts: string[]): '' | 'part_missing' | 'part_single' | 'caption_missing' {
  const marks = specs.map((s) => String(s.data.part || ''));
  if (marks.length === 1) return marks[0] ? 'part_single' : '';
  if (marks.some((m) => !m) || new Set(marks).size !== marks.length) return 'part_missing';
  if (texts.length !== specs.length || texts.slice(0, -1).some((t) => !t.trim())) return 'caption_missing';
  return '';
}

export function makePainter(cfg: { url: string }, http: HttpClient): (spec: PictureSpec, o: { theme: 'light' | 'dark'; lang: Lang; budgetMs: number }) => Promise<PaintResult> {
  const url = `${cfg.url.replace(/\/+$/, '')}/render`;
  return async (spec, o) => {
    if (!(o.budgetMs > 0)) return { ok: false, reason: 'budget' };
    try {
      const reply = await http.request({ method: 'POST', url, timeoutMs: Math.max(1, Math.round(o.budgetMs)),
        json: { template: spec.template, theme: o.theme, lang: o.lang || 'en', data: spec.data } });
      if (reply.status === 200) return { ok: true, png: reply.body };
      let reason: Json | undefined;
      try { reason = reply.json<JsonObject>().reason; } catch { /* kein JSON */ }
      return { ok: false, reason: typeof reason === 'string' && reason ? reason : 'paint_failed' };
    } catch { return { ok: false, reason: 'unreachable' }; }
  };
}
