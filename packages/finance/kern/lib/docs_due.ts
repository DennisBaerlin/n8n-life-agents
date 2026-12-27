// Welche Auszüge oder Renten-Schreiben fehlen, an den Owner: als Bild, sonst als Text. Zwilling von
// packages/finance/build/workflows/docs_due_reminder.ps1.
import type { CardValue, CronContext, CronResult, JsonObject, PictureCandidate, PictureSpec, PicturesOrder, Renderer } from '../../../../provisioning/kern/src/types.ts';
import { inSequence, listLimits, listPicture, SEQUENCE_KEYS, textButton } from '../../../core/kern/lib/list_picture.ts';
import type { ListLimits } from '../../../core/kern/lib/list_picture.ts';

// probe_details: jede Unterzeile, die diese Zeile später tragen kann, offen oder erledigt.
interface Row { symbol: string; name: string; detail: CardValue[]; probe_details: CardValue[][]; file_export: boolean }
interface Due {
  count: number; rows: Row[]; title: CardValue; head: CardValue; note: CardValue; cap: CardValue; text: CardValue[][];
  head_part_key: string; cap_part_keys: { pdf: string; file: string; mixed: string }; off_key: string; text_data: string;
}

function pictures(r: Renderer, m: Due, limits: ListLimits): Pick<PicturesOrder, 'candidates' | 'probe'> {
  const [title, head, note, caption] = [m.title, m.head, m.note, m.cap].map((x) => r.val(x)) as [string, string, string, string];
  const joined = (parts: CardValue[]): string => parts.map((x) => r.val(x)).filter(Boolean).join(' · ');
  if (m.rows.length === 1) {
    const rows = m.rows.map(({ symbol, name, detail }) => ({ symbol, name, detail: joined(detail) }));
    return { candidates: [[{ template: 'progress', caption, data: { title, headline: head, subline: note, cells: 0, filled: 0, rows, stamp: r.fill('core.list.stamp', { date: limits.today }) } }]] };
  }
  const n = m.rows.length;
  const flag = { text: r.text('finance.dialog.docs_pic_flag_open'), tone: 'warn' };
  const tall = ({ symbol, name, probe_details }: Row): JsonObject =>
    ({ symbol, name, detail: probe_details.map(joined).reduce((a, b) => (b.length >= a.length ? b : a), ''), flag });
  const candidates = listPicture({ headline: title, groups: [{ rows: m.rows.map(({ symbol, name, detail }) => ({ symbol, name, detail })) }], stamp: limits.today }, r,
    { ...limits, minRows: 2, count: n, caption });
  const probe: PictureCandidate[] = [];
  return { probe, candidates: candidates.map((images) => {
    let at = 0;
    const tallest: PictureCandidate = [];
    const shown = images.map((image, i): PictureSpec => {
      const part = m.rows.slice(at, at += (image.data.groups as { rows: unknown[] }[])[0]!.rows.length);
      const kind = part.every((x) => x.file_export) ? 'file' : part.some((x) => x.file_export) ? 'mixed' : 'pdf';
      const several = images.length > 1;
      const spec = { ...image, caption: several ? r.fill(m.cap_part_keys[kind], { i: i + 1, n: images.length }) : caption,
        data: { ...image.data, headline: several ? r.fill(m.head_part_key, { k: part.length, n }) : head, subline: note } };
      tallest.push({ ...spec, data: { ...spec.data, groups: [{ rows: part.map(tall) }] } });
      return spec;
    });
    probe.push(tallest);
    return shown;
  }) };
}

export async function remindDocsDue(ctx: CronContext, kind: 'statements' | 'pensions'): Promise<CronResult> {
  const m = await ctx.db.as('finance_ro').fn<Due>('finance.fn_docs_due_message', { kind });
  if (m.count === 0) return { due: 0, sent: false, images: 0 };
  // Nur eine Pause des Owners hält die Erinnerung auf, kein Fehler dieser Prüfung.
  const room = await ctx.db.as('finance_rw').one<{ ok: boolean }>("SELECT core.fn_proactive_claim(NULL, $1, 'priority') AS ok", [m.off_key]).catch(() => null);
  if (room?.ok === false) return { due: m.count, sent: false, images: 0 };

  const r = await ctx.texts({ keys: [...SEQUENCE_KEYS, 'core.reminders.btn_off', 'finance.dialog.docs_pic_flag_open', m.head_part_key, ...Object.values(m.cap_part_keys)], doc: m as unknown as JsonObject });
  const off = [{ text: r.text('core.reminders.btn_off'), data: `cron_off:${m.off_key}` }];
  const limits = await listLimits(ctx);
  const order = limits && pictures(r, m, limits);
  const shown = order?.candidates.length ? await ctx.pictures({ chatId: ctx.ownerChatId, lang: r.lang, ...order,
    ...inSequence(r, r.val(m.cap).replace(/\.$/, ''), m.text_data), buttons: (images) => [[textButton(r, images, m.text_data)], off] }) : null;
  if (!shown) await ctx.tg.sendText(ctx.ownerChatId, m.text.map((block) => r.lines(block as JsonObject[])).join('\n\n'), { buttons: [off] });
  return { due: m.count, sent: true, images: shown?.ids.length ?? 0 };
}
