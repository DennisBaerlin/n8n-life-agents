import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, eur, lines, opt, owner, text, tpl } from '../lib/card_lines.ts';
import { householdPerson, refuse } from '../lib/resolve.ts';

export default defineWriteTool({
  description: 'Create a real-estate asset (NOT an account - no transaction flow). OWNER: optionally assign the single household member who owns it (owner_person) as the user names them (a first name is enough); leave empty for a joint/household asset. For a building also pass living_area_m2 and year_built when the user knows them: the card then shows the recommended monthly maintenance reserve (II. BV lower bound, computed by the tool - never calculate it yourself) and whether a reserve exists; offer to set it up afterwards with tool_create_savings_goal (real_estate_name). Required: name. Optional: current_value, value_updated_at, owner_person, status (default active), notes, living_area_m2, year_built.',
  fields: {
    name: { type: 'string', required: true, description: 'Display name (e.g. "Wohnung Beispielstadt")' },
    current_value: { type: 'string', description: 'Estimated current market value in EUR (optional)' },
    value_updated_at: { type: 'string', description: `Date of last valuation, only if the user names one (${DATE_HINT}); empty = today` },
    owner_person: { type: 'string', description: 'OPTIONAL: the single household member who owns this property (as the user names them - a first name is enough; never ask for a surname). Leave EMPTY for a joint/household asset.' },
    status: { type: 'string', description: 'active or sold (optional, default active)' },
    notes: { type: 'string', description: 'Free-text notes (optional)' },
    living_area_m2: { type: 'string', description: 'OPTIONAL: living area in square metres as the user states it (e.g. 105). Leave empty if unknown.' },
    year_built: { type: 'string', description: 'OPTIONAL: year the building was completed / ready for occupancy (Baujahr, four digits, e.g. 1994). Leave empty if unknown.' },
  },
  action: 'the create_real_estate action',
  write: { fn: 'finance.fn_create_real_estate', role: 'finance_rw' },
  async params({ owner_person, ...entry }, ctx) {
    if ((await ctx.db.as('finance_rw').one<{ n: number }>("SELECT COUNT(*)::int AS n FROM finance.real_estate WHERE name = $1 AND status = 'active'", [entry.name]))!.n >= 1) {
      return refuse(`An active real-estate asset named '${entry.name}' already exists. I will NOT create a duplicate. Use a different name or the dedicated update tool.`);
    }
    const person = await householdPerson(ctx, owner_person, { what: 'owner person', ask: 'Ask which household member, or leave empty for a joint/household asset.' });
    if ('ok' in person) return person;
    return withCard({ ...entry, owner_person_id: person.person_id }, person.full_name);
  },
  card: (p, preview, ownerName) => ({
    title: 'finance.hitl.create_real_estate', card_kind: 'create',
    lines: lines(
      text('core.label.name', p.name),
      { label: 'finance.label.current_value', ...eur(p.current_value), omit_empty: true },
      { label: 'finance.label.valuation_date', kind: 'date', value: p.value_updated_at, omit_empty: true },
      { ...tpl('finance.label.living_area', p.living_area_m2 ? 'finance.tpl.area_m2' : null, { value: p.living_area_m2 }), omit_empty: true },
      opt('finance.label.year_built', p.year_built),
      owner('finance.label.owner_person', ownerName),
      { label: 'core.label.status', kind: 'enum', value: p.status || 'active', enum: 'finance.enum.status', is_default: !p.status },
      opt('finance.label.notes', p.notes),
      dbLines(preview),
    ),
  }),
  result: (r, p) => ({ real_estate_id: r.real_estate_id, name: p.name }),
});
