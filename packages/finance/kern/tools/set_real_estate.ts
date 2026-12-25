import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { CardValue } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { dbLines, eur, lines, text, tpl } from '../lib/card_lines.ts';
import { ambiguous, householdPerson } from '../lib/resolve.ts';
import type { Hit } from '../lib/resolve.ts';

const change = (label: string, from: CardValue, to: CardValue) => tpl(label, 'finance.tpl.change', { from, to });
const status = (value: CardValue) => ({ kind: 'enum', value, enum: 'finance.enum.status' });

interface Stored extends Hit { current_value: string | null; status: string | null; living_area_m2: string | null; year_built: number | null }

export default defineWriteTool({
  description: 'Update an EXISTING real-estate asset: revalue it (current_value; if you change the value without a date the tool stamps today as value_updated_at), assign/retag the owner (owner_person), rename, or edit notes. Only the fields you pass change (you cannot clear the owner back to household here). Resolve by exact name (ambiguity -> candidates). A SALE is never recorded here: use tool_sell_real_estate (status sold here returns ok:false with code use_sell_tool). Also records living_area_m2 / year_built (the card then shows the recommended monthly maintenance reserve per II. BV - never calculate it yourself). Required: real_estate_name. Optional: new_name, current_value, value_updated_at, owner_person, status (active), notes, living_area_m2, year_built. Returns ok:false if current_value is negative or the area/year is invalid.',
  fields: {
    real_estate_name: { type: 'string', required: true, description: 'Exact name of the property to update' },
    new_name: { type: 'string', description: 'New display name (only if renaming)' },
    current_value: { type: 'string', description: 'New estimated market value in EUR' },
    value_updated_at: { type: 'string', description: `Valuation date (${DATE_HINT}) (optional; defaults to today when current_value changes)` },
    owner_person: { type: 'string', description: 'Assign the single household member who owns this property (as the user names them - a first name is enough; never ask for a surname). Omit to leave unchanged.' },
    status: { type: 'string', description: 'active (a sale goes through tool_sell_real_estate)' },
    notes: { type: 'string', description: 'New free-text notes' },
    living_area_m2: { type: 'string', description: 'Living area in square metres as the user states it (e.g. 105). Omit to leave unchanged.' },
    year_built: { type: 'string', description: 'Year the building was completed / ready for occupancy (Baujahr, four digits). Omit to leave unchanged.' },
  },
  action: 'the set_real_estate action',
  write: { fn: 'finance.fn_set_real_estate', role: 'finance_rw' },
  async params({ real_estate_name, new_name, owner_person, ...facts }, ctx) {
    const cur = (await ctx.db.as('finance_rw').one<Stored>(
      `SELECT r.id, r.hit_count, r.candidates, re.current_value, re.status::text AS status, re.living_area_m2, re.year_built
         FROM finance.fn_resolve_real_estate($1, TRUE) r LEFT JOIN finance.real_estate re ON re.id = r.id`, [real_estate_name]))!;
    if (cur.hit_count !== 1) return ambiguous('Real estate', real_estate_name, cur, 'Ask the user which exact property.');
    const person = await householdPerson(ctx, owner_person, { what: 'owner person', ask: 'Ask which household member.' });
    if ('ok' in person) return person;
    return withCard({ real_estate_id: cur.id, name: new_name, owner_person_id: person.person_id, ...facts }, { object: real_estate_name, owner: person.full_name, cur });
  },
  card: (p, preview, { object, owner, cur }) => ({
    title: 'finance.hitl.set_real_estate', card_kind: 'change',
    lines: lines(
      text('finance.label.object', object),
      !!p.name && text('finance.label.new_name', p.name),
      !!p.current_value && change('finance.label.value', eur(cur.current_value), eur(p.current_value)),
      !!p.value_updated_at && { label: 'finance.label.valuation_date', kind: 'date', value: p.value_updated_at },
      !!owner && text('finance.label.owner_person', owner),
      !!p.status && change('core.label.status', status(cur.status), status(p.status)),
      !!p.notes && text('core.label.note', p.notes),
      !!p.living_area_m2 && change('finance.label.living_area', cur.living_area_m2, p.living_area_m2),
      !!p.year_built && change('finance.label.year_built', cur.year_built, p.year_built),
      dbLines(preview),
    ),
  }),
  result: (r) => ({ real_estate_id: r.real_estate_id }),
});
