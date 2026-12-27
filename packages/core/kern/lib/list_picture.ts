// Liste einer fn (core.fn_list_card, docs/package-contract.md 3.13) -> Bilder der Vorlage list. Portierung von listPicture aus
// packages/core/build/cards/list_picture.js; Gleichheit prüfen send_tools.test.ts und finance_picture_crons.test.ts.
import type { CardValue, DbRole, InlineButton, JsonObject, PictureCandidate, PicturesOrder, Queryable, Renderer } from '../../../../provisioning/kern/src/types.ts';

export type ListRow = { symbol?: string; name: string; value?: CardValue; note?: CardValue; flag?: { text: CardValue; tone?: string } | null; detail?: CardValue[] | null;
  kid?: boolean; progress?: { pct: number | null } | null };
export type ListGroup = { label?: CardValue; sum?: CardValue; sum_note?: CardValue; count?: number; kid?: boolean; rows: ListRow[] };
export type ListCard = { title?: CardValue; headline: CardValue; headline_note?: CardValue; sum?: CardValue; sum_note?: CardValue; groups: ListGroup[]; more?: CardValue; stamp?: CardValue };

// today = Tag der Datenbank, für „Stand …“.
export interface ListLimits { maxImages: number; minRows: number; maxRows: number; today: CardValue }

// null = eine Einstellung fehlt; dann bleibt der Text. Den Fehler protokolliert der Datenbank-Zugang.
export async function listLimits(d: { db: { as(role: DbRole): Pick<Queryable, 'one'> } }): Promise<ListLimits | null> {
  try {
    const c = (await d.db.as('host').one<{ images: string; min: string; max: string; today: string }>(
      `SELECT core.fn_config_require('core', 'cards', 'max_images') AS images, core.fn_config_require('core', 'cards', 'list_min_rows') AS min,
              core.fn_config_require('core', 'cards', 'list_max_rows') AS max, core.fn_today()::text AS today`))!;
    return { maxImages: Number(c.images), minRows: Number(c.min), maxRows: Number(c.max), today: { kind: 'date', value: c.today } };
  } catch { return null; }
}

// Mehr Zeilen passen nie in ein Bild.
const MAX_ROWS = 7;
const PART_SIZES = [7, 5];

// Kandidaten vom kleinsten zum größten Satz, leer = Text: zu wenige Einträge, zu viele, oder mehr Bilder als erlaubt. caption = Unterschrift,
// wenn ein Bild reicht; mehrere tragen je ihre eigene.
export function listPicture(card: ListCard, r: Renderer, o: ListLimits & { count: number; caption: string }): PictureCandidate[] {
  const maxRows = Math.min(MAX_ROWS, o.maxRows);
  const groups = card.groups.filter((g) => g.rows.length);
  const shown = groups.reduce((n, g) => n + g.rows.length, 0);
  if (shown < Math.max(2, o.minRows) || o.count > o.maxImages * maxRows) return [];

  const v = (x: CardValue): string => (r.isEmpty(x) ? '' : r.val(x));
  const then = (x: CardValue): string => (r.isEmpty(x) ? '' : ` ${v(x)}`);
  const join = (parts: string[]): string => parts.filter(Boolean).join(' · ');
  const row = (x: ListRow): JsonObject => ({
    symbol: x.symbol ?? '', name: x.name, detail: join((x.detail ?? []).map(v)), value: v(x.value), note: v(x.note),
    ...(x.flag ? { flag: { text: v(x.flag.text), tone: x.flag.tone === 'alert' ? 'alert' : 'warn' } } : {}),
    ...(x.kid ? { kid: true } : {}),
    ...(typeof x.progress?.pct === 'number' ? { progress: { pct: x.progress.pct } } : {}),
  });
  const kidNote = (g: ListGroup): string => (g.kid ? r.text('core.list.kid_excluded') : '');
  const together = (g: ListGroup): string => (g.sum ? r.fill('core.list.sum', { sum: g.sum }) + then(g.sum_note) : '');
  const title = v(card.headline) || v(card.title);
  const stamp = card.stamp ? r.fill('core.list.stamp', { date: card.stamp }) : '';

  const candidates: PictureCandidate[] = [];
  if (shown <= maxRows) {
    candidates.push([{ template: 'list', caption: o.caption, data: {
      title, headline: card.sum ? v(card.sum) : '', headline_note: card.sum ? v(card.sum_note) : '', subline: card.sum ? '' : v(card.headline_note),
      groups: groups.map((g) => ({ label: g.label ? v(g.label).toLocaleUpperCase(r.locale) : '', sum: g.label ? kidNote(g) || together(g) : '', rows: g.rows.map(row) })),
      more: v(card.more), stamp } }]);
  }

  // Trägt eine einzige Gruppe (ohne Kinder) alle Einträge, ist die Summe der Karte ihre.
  const oneAdult = groups.filter((g) => !g.kid).length === 1;
  const seen = new Set<string>();
  for (const size of [maxRows, ...PART_SIZES.filter((s) => s < maxRows)]) {
    const parts = groups.flatMap((g) => {
      const n = Math.ceil(g.rows.length / size);
      const per = Math.ceil(g.rows.length / n);
      return Array.from({ length: n }, (_, i) => ({ g, i: i + 1, n, rows: g.rows.slice(i * per, (i + 1) * per) }));
    });
    const key = parts.map((p) => p.rows.length).join();
    if (parts.length < 2 || parts.length > o.maxImages || seen.has(key)) continue;
    seen.add(key);
    candidates.push(parts.map(({ g, i, n, rows }, k) => {
      const label = v(g.label);
      const cardSum = !g.sum && !g.kid && oneAdult ? card.sum : null;
      const sum = v(g.sum || cardSum);
      const all = n > 1 ? r.fill('core.list.all_sum', { n: g.count || g.rows.length }) : '';
      const ownNote = g.sum ? then(g.sum_note) : '';
      const picture = r.fill('core.list.picture_of', { i: k + 1, n: parts.length });
      // Bei einer einzigen Gruppe wären Teil und Bild dieselbe Zahl.
      const partOf = n > 1 && groups.length > 1 ? r.fill('core.list.part_of', { i, n }) : '';
      return {
        template: 'list',
        // Die Notiz der Karten-Summe beginnt schon mit „zusammen“: darum steht sie nie neben „alle {n} zusammen“.
        caption: join([label || title, partOf || (n > 1 ? picture : ''), !sum ? kidNote(g) : all ? `${all} ${sum}${ownNote}` : g.sum ? together(g) : sum + then(card.sum_note)]),
        data: {
          title: label || title, headline: sum,
          headline_note: !sum ? '' : all ? all + ownNote : g.sum ? r.fill('core.list.sum', { sum: '' }).trim() + ownNote : v(card.sum_note),
          subline: join([label && title, partOf, kidNote(g)]), part: picture,
          groups: [{ rows: rows.map(row) }],
          more: k === parts.length - 1 ? v(card.more) : '', stamp },
      };
    }));
  }
  return candidates;
}

// Knopf, der dieselbe Liste als Text holt.
export const textButton = (r: Renderer, images: number, data: string): InlineButton => ({ text: r.text(images > 1 ? 'core.list.all_text' : 'core.list.show_text'), data });
// Was jede Folge von Bildern braucht: Ankündigung mit diesem Knopf und Abstand, denn Telegram nimmt etwa eine Nachricht je Sekunde an.
export const inSequence = (r: Renderer, line: string, data: string): Pick<PicturesOrder, 'announce' | 'gapMs'> => ({
  announce: (n) => ({ text: r.fill('core.list.pictures_follow', { line, n }), button: textButton(r, n, data) }), gapMs: 1_200,
});
export const SEQUENCE_KEYS = ['core.list.show_text', 'core.list.all_text', 'core.list.pictures_follow', 'core.list.picture_of', 'core.list.stamp'];
