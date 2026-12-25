// Das Ja gilt für die Werte der Karte, auch nach Mitternacht oder nach einer neuen Einstellung: Gespeichert werden Datum, Bundesland und
// Sonderfälle so, wie die Vorschau sie aufgelöst hat.
import { defineWriteTool, withCard, type JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { enumLine, enumValue, textLine } from '../lib/card.ts';
import { CASE_FLAGS, findPerson, refuse, STATES } from '../lib/register.ts';

const PHASES = ['immediate', 'first_week', 'first_month', 'later'] as const;

type Preview = { ok: false; reason: string } | {
  ok: true; case_type: string; event_date: string; knowledge_date: string; bundesland: string; total_open: number; phase_counts: Record<string, number>;
  intake_facts: string[]; special_assets: { asset_type: string; description: string }[]; supersede_case_id: number | null;
};

export default defineWriteTool({
  description: 'Open a guided EVENT case (a household member has DIED or become INCAPACITATED) and instantiate the deadline checklist. Use ONLY in event mode, after acknowledging the loss and gathering the facts. The DATABASE computes all legal deadlines - never invent dates. subject_person is the AFFECTED member (must be a household member and NOT you the sender). bundesland (German state) is required unless configured; if you do not have it, ask. The database DERIVES the intake facts from the register (will, Vorsorgevollmacht, employer, pension number, landlord) - pass an intake value ONLY if the user stated it (true or false); leave it empty otherwise, never ask for what the register already shows. The result lists unknown_flags: ask about those ONCE, together, then correct with tool_set_case. Special cases the user NAMES (firearm, pet, vehicle, business) go into the matching fields of THIS call - the database then registers them and adds their mandatory checklist steps itself; do not register them separately first, and do not pass ones the register already shows. For an incapacity case only business is accepted. Shows a short confirmation (task counts per phase, what applies, special cases), then instantiates.',
  fields: {
    subject_person: { type: 'string', required: true, description: 'The affected household member (the deceased or incapacitated person; a first name is fine). NOT you.' },
    case_type: { type: 'string', required: true, description: 'death (a member died) or incapacity (Vorsorgefall/Pflegefall - a member cannot act for themselves)' },
    event_date: { type: 'string', required: true, description: `Date of death or onset of incapacity: ${DATE_HINT}` },
    knowledge_date: { type: 'string', description: `Date the household learned of it: ${DATE_HINT}; leave empty if same as event_date` },
    bundesland: { type: 'string', description: `German state for deadline/holiday calculation, exactly one of these slugs: ${STATES}. Leave empty ONLY if it is configured.` },
    tenant: { type: 'string', description: 'true or false only if the user said whether the affected person rented a home; empty = derive from the register' },
    employed: { type: 'string', description: 'true or false only if the user said whether the affected person was employed; empty = derive from the register' },
    pension_relevant: { type: 'string', description: 'true or false only if the user said whether a statutory pension is involved; empty = derive from the register' },
    has_will: { type: 'string', description: 'true or false only if the user said whether a will (Testament) exists; empty = derive from the register' },
    no_poa: { type: 'string', description: 'incapacity only: true if the user said there is NO Vorsorgevollmacht, false if there is one; empty = derive from the register' },
    abroad_or_work_accident: { type: 'string', description: 'true or false: death abroad or a work accident (consulate / Berufsgenossenschaft); empty if not mentioned' },
    firearm: { type: 'string', description: 'Firearm the user mentioned, as a short description (e.g. hunting rifle in the gun cabinet); several separated by a semicolon; empty if none was mentioned or it is already in the register. Death case only.' },
    pet: { type: 'string', description: 'Pet the user mentioned, as a short description (e.g. cat Mimi); several separated by a semicolon; empty if none was mentioned or it is already in the register. Death case only.' },
    vehicle: { type: 'string', description: 'Vehicle the user mentioned, as a short description (e.g. blue estate car); several separated by a semicolon; empty if none was mentioned or it is already in the register. Death case only.' },
    business: { type: 'string', description: 'Business interest or company the user mentioned, as a short description (e.g. GmbH share); several separated by a semicolon; empty if none was mentioned or it is already in the register.' },
  },
  action: 'the create_case action',
  write: { fn: 'estate.fn_create_case', role: 'estate_rw' },
  async params(i, ctx) {
    const who = await findPerson(ctx, i.subject_person);
    if (who.hits !== 1) {
      return refuse(`The affected person '${i.subject_person}' could not be uniquely resolved. Name the household member clearly (you cannot open a case for someone outside the household).`);
    }
    // Nur ausdrückliche Aussagen: Was fehlt, leitet die Datenbank aus dem Register ab.
    const flags: JsonObject = {};
    for (const k of CASE_FLAGS) {
      const said = i[k]?.toLowerCase();
      if (said === 'true' || said === 'false') flags[k] = said === 'true';
    }
    const named = [['firearm', i.firearm], ['pet', i.pet], ['vehicle', i.vehicle], ['business_interest', i.business]] as const;
    const special_assets = named.flatMap(([asset_type, list]) =>
      (list ?? '').split(';').map((s) => s.trim()).filter(Boolean).map((description) => ({ asset_type, description })));
    const asked = {
      chat_id: ctx.chatId, subject_person_id: who.id, case_type: i.case_type, event_date: i.event_date,
      knowledge_date: i.knowledge_date, bundesland: i.bundesland, flags, special_assets,
    };
    const v = await ctx.db.as('estate_rw').fn<Preview>('estate.fn_preview_case', asked);
    if (!v.ok) return refuse(v.reason);
    const { case_type, event_date, knowledge_date, bundesland } = v;
    return withCard({ ...asked, case_type, event_date, knowledge_date, bundesland, special_assets: v.special_assets }, { ...v, person: who.name || i.subject_person });
  },
  card(p, _preview, v) {
    const phases = PHASES.filter((k) => v.phase_counts[k]).map((k) => ({
      kind: 'tpl', value: 'estate.tpl.phase_count', params: { phase: enumValue('estate.enum.case_phase', k), n: v.phase_counts[k] },
    }));
    return {
      title: 'estate.hitl.create_case', card_kind: 'create',
      lines: [
        enumLine('estate.label.case_type', 'estate.enum.case_type', p.case_type),
        textLine('estate.label.affected_person', v.person),
        { label: 'estate.label.event_date', kind: 'date', value: p.event_date },
        enumLine('estate.label.state', 'estate.enum.state', p.bundesland),
        { label: 'estate.label.task_checklist', kind: 'tpl', value: phases.length ? 'estate.tpl.checklist_phases' : 'estate.tpl.checklist',
          params: { n: v.total_open, phases: { kind: 'list', value: phases } } },
        { label: 'estate.label.intake_facts', kind: 'list', value: v.intake_facts.map((k) => enumValue('estate.enum.case_flag', k)), omit_empty: true },
        { label: 'estate.label.special_cases', kind: 'list', omit_empty: true, value: p.special_assets.map((a) => ({
          kind: 'tpl', value: 'estate.tpl.special_case', params: { type: enumValue('estate.enum.asset_type', a.asset_type), description: a.description } })) },
        ...(v.supersede_case_id ? [{ label: 'estate.label.hint', kind: 'key' as const, value: 'estate.note.supersede_incapacity' }] : []),
      ],
    };
  },
  result: (r) => ({
    case_id: r.case_id, total_open: r.total_open, superseded_case_id: r.superseded_case_id ?? null,
    unknown_flags: r.unknown_flags ?? [], special_asset_ids: r.special_asset_ids ?? [],
  }),
});
