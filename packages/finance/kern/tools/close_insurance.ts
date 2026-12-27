import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, eur, lines, opt, owner, text } from '../lib/card_lines.ts';
import { refuse } from '../lib/resolve.ts';

interface Insurance { insurance_company: string | null; policyholder: string | null; annual_premium: string | null; status: string }

export default defineWriteTool({
  description: 'Close/remove an insurance policy. Smart-close guard based on payment history: NO premium payments booked -> Hard-DELETE (policy + linked recurring premium removed completely, Karteileiche cleanup); payments exist -> Soft-Close (status=cancelled, valid_to=today, the linked recurring premium is ended, history preserved). Use this to remove a wrongly-created policy OR to cancel a real one - the tool decides automatically from the booking history. To only change attributes (premium, schedule, policyholder) WITHOUT ending it, use tool_set_insurance instead. Call this tool directly - it reads the payment count and shows a precise approve/decline summary first. Input: insurance_name.',
  fields: {
    insurance_name: { type: 'string', required: true, description: 'Exact name of the insurance to close/remove' },
  },
  action: 'the close_insurance action',
  write: { fn: 'finance.fn_close_insurance', role: 'finance_rw' },
  async params({ insurance_name }, ctx) {
    const insurance = await ctx.db.as('finance_rw').one<Insurance>(
      `SELECT i.insurance_company, ip.full_name AS policyholder, i.status::text AS status,
              finance.fn_annual_equivalent(abs(rc.amount), rc.schedule_interval, rc.schedule_unit, COALESCE(cardinality(rc.schedule_days_of_month), 1)) AS annual_premium
         FROM finance.insurances i
         LEFT JOIN finance.recurring_payments rc ON rc.id = finance.fn_recurring_current(i.recurring_payment_id, current_date)
         LEFT JOIN core.fn_household_persons() ip ON ip.person_id = i.policyholder_person_id
        WHERE i.name ILIKE $1 LIMIT 1`, [insurance_name]);
    return insurance ? withCard({ insurance_name }, insurance)
      : refuse(`No insurance named '${insurance_name}' exists. List the insurances via postgres_select on finance.active_insurances and ask the user which one to close.`);
  },
  card(p, preview, insurance) {
    // Mit gebuchten Beiträgen beendet die fn, sonst löscht sie.
    const kept = preview.action === 'closed';
    return {
      title: 'finance.hitl.close_insurance', card_kind: kept ? 'end' : 'delete',
      title_params: { title: { kind: 'key', value: kept ? 'finance.hitl.close_insurance_close' : 'finance.hitl.close_insurance_delete' } },
      lines: lines(
        text('finance.label.insurance', p.insurance_name),
        opt('finance.label.company', insurance.insurance_company),
        owner('finance.label.policyholder', insurance.policyholder),
        { label: 'finance.label.annual_contribution', ...eur(insurance.annual_premium), omit_empty: true },
        { label: 'core.label.status', kind: 'enum', value: insurance.status, enum: 'finance.enum.insurance_status' },
        text('finance.label.booked_payments', preview.tx_count as number),
        { kind: 'note', value: kept ? 'finance.note.close_insurance_soft' : 'finance.note.close_insurance_hard' },
        dbLines(preview)),
    };
  },
  result: (r) => ({ action: r.action, tx_count: r.tx_count }),
});
