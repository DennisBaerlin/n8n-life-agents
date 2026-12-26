// Notfallmappe als Dokument in den Chat der anfragenden Person: Karte, dann lesen und senden. Es wird nichts gespeichert.
import { defineSendTool } from '../../../../provisioning/kern/src/types.ts';
import { isYes } from '../lib/card.ts';
import { refuse } from '../lib/register.ts';

export default defineSendTool({
  description: 'Export the ENTIRE emergency register as ONE forwardable document (sent to the chat as a Telegram file) - the printable Notfallmappe the surviving partner keeps so they have everything even if the system is off. Only an adult household member may request it and the export is confirmed once before sending. By default it is COMPLETE (all numbers and notes); set mask_sensitive=true only if the user wants a redacted copy to share more widely, and say what stays readable in it. The tool SENDS the document itself - after it succeeds, confirm briefly and do NOT repeat the register content.',
  fields: {
    mask_sensitive: { type: 'string', description: 'true for a copy shared with third parties: tax ID, pension, bank account and health insurance numbers are hidden, notes and addresses left out; customer, contract and policy numbers, usernames and locations stay readable; default false = complete binder for the partner' },
  },
  action: 'the export_emergency_binder action',
  async params(i, ctx) {
    const r = await ctx.db.as('estate_rw').one<{ is_adult: boolean }>(
      "SELECT core.fn_check_write_permission('adults_only', $1, NULL) IS NULL AS is_adult", [ctx.chatId]);
    if (!r?.is_adult) return refuse('Only adult household members (owner/partner) may export the emergency binder.');
    // Fester Wert, damit Karte und Dokument dasselbe sagen: Die Funktion läse auch 'TRUE' oder 'yes' als wahr.
    return { chat_id: ctx.chatId, mask_sensitive: isYes(i.mask_sensitive) ? 'true' : 'false' };
  },
  card: (p) => ({
    title: 'estate.hitl.export_emergency_binder', card_kind: 'create', approve_key: 'estate.hitl.btn_create_binder',
    lines: [
      { label: 'estate.label.scope', kind: 'key', value: 'estate.value.binder_scope' },
      { label: 'estate.label.sensitive_ids', kind: 'key', value: p.mask_sensitive === 'true' ? 'estate.value.masked' : 'estate.value.fully_visible' },
    ],
  }),
  async send(p, ctx) {
    const r = await ctx.db.as('estate_rw').one<{ binder: string; t: Record<string, string> }>(
      `SELECT estate.fn_render_emergency_binder($1::jsonb) AS binder,
              core.fn_ui_texts_for(jsonb_build_object('chat_id', $1::jsonb->>'chat_id', 'keys', to_jsonb($2::text[])))->'t' AS t`,
      [JSON.stringify(p), ['estate.binder.caption', 'estate.binder.file_name']]);
    await ctx.tg.sendDocument(p.chat_id, { name: r!.t['estate.binder.file_name']!, mime: 'text/markdown', bytes: Buffer.from(r!.binder, 'utf8') },
      { caption: r!.t['estate.binder.caption'] });
    return { sent: true };
  },
});
