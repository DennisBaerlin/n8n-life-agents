import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { dbLines, eur, lines, owner, text } from '../lib/card_lines.ts';
import { findProperty, oneAccount } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Record the SALE of a property: credits the sale proceeds to a cash account and marks the property as sold. Provide real_estate_name, proceeds_account_name (where the money lands), sale_date and sale_price. Linked active loans are NOT paid off automatically - the tool returns them (name + remaining debt) so you can tell the user to settle them separately via tool_settle_loan. (To merely re-value a property without a sale use tool_set_real_estate.) The tool shows an approve/decline summary first.',
  fields: {
    real_estate_name: { type: 'string', required: true, description: 'Exact name of the property being sold' },
    proceeds_account_name: { type: 'string', required: true, description: 'Exact name of the cash account the sale proceeds are credited to' },
    sale_date: { type: 'string', description: `Sale date (${DATE_HINT}), only if the user names one (empty = today)` },
    sale_price: { type: 'number', required: true, description: 'Sale price in EUR (positive)' },
  },
  action: 'the sell_real_estate action',
  write: { fn: 'finance.fn_sell_real_estate', role: 'finance_rw' },
  async params({ real_estate_name, proceeds_account_name, sale_date, sale_price }, ctx) {
    const proceeds = await oneAccount(ctx, proceeds_account_name, { what: 'Proceeds account', ask: 'Ask the user which exact account to use.' }, ['cash']);
    if ('ok' in proceeds) return proceeds;
    const property = await findProperty(ctx, real_estate_name);
    if ('ok' in property) return property;
    return withCard({ real_estate_name, proceeds_account_id: proceeds.id, sale_date, sale_price },
      { owner: property.owner, value: property.current_value, proceeds: proceeds.label });
  },
  card: (p, preview, c) => ({
    title: 'finance.hitl.sell_real_estate', card_kind: 'book',
    lines: lines(
      text('finance.label.real_estate', p.real_estate_name),
      owner('finance.label.owner', c.owner),
      { label: 'finance.label.previous_value', ...eur(c.value) },
      { label: 'finance.label.sale_price', ...eur(p.sale_price) },
      text('finance.label.credited_to', c.proceeds),
      { label: 'core.label.date', kind: 'date', value: p.sale_date },
      { kind: 'note', value: 'finance.note.sell_re_action' },
      Number(preview.linked_loan_count) > 0 && { kind: 'note', value: 'finance.note.sell_re_loans', params: { count: preview.linked_loan_count } },
      dbLines(preview),
    ),
  }),
  result: (r) => ({ real_estate_id: r.real_estate_id, sale_price: r.sale_price, linked_loan_count: r.linked_loan_count, linked_loans: r.linked_loans, note: r.note }),
});
