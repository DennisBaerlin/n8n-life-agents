// Auflösen und Ablehnen, bevor eine Karte entsteht. Texte wörtlich wie in packages/estate/build/workflows/tools.
import type { Json, ReadContext, ToolRefusal } from '../../../../provisioning/kern/src/types.ts';

export const refuse = (error: string): ToolRefusal => ({ ok: false, error });

// ---- Person -------------------------------------------------------------------------------------------------------
export interface Person { id: string | null; name: string | null; hits: number; candidates: Json }
// „ich“ meint die Person, die gerade schreibt. Ohne Namen: kein Treffer, id null (= Haushalt).
export async function findPerson(ctx: ReadContext, name = ''): Promise<Person> {
  const r = await ctx.db.as('estate_rw').one<{ person_id: string | null; full_name: string | null; hit_count: number; candidates: Json }>(
    "SELECT person_id, full_name, hit_count, candidates FROM core.fn_resolve_person(NULLIF($1, ''), $2)", [name, ctx.chatId]);
  return { id: r?.person_id ?? null, name: r?.full_name ?? null, hits: r?.hit_count ?? 0, candidates: r?.candidates ?? [] };
}
// Person eines neuen Eintrags. empty = was ein leeres Feld bedeutet, z. B. 'a household contract'.
export async function ownerPerson(ctx: ReadContext, name: string | undefined, empty: string): Promise<Person | ToolRefusal> {
  const who = await findPerson(ctx, name);
  return name && who.hits !== 1 ? refuse(`The person '${name}' could not be uniquely resolved. Ask which household member, or leave empty for ${empty}.`) : who;
}

// ---- Eintrag ------------------------------------------------------------------------------------------------------
const RESOLVE = {
  provider_contract: 'SELECT id, hit_count, candidates FROM estate.fn_resolve_provider_contract($1, $2)',
  digital_account: 'SELECT id, hit_count, candidates FROM estate.fn_resolve_digital_account($1, $2)',
  contact: 'SELECT id, hit_count, candidates FROM estate.fn_resolve_contact($1, $2)',
  special_asset: 'SELECT id, hit_count, candidates FROM estate.fn_resolve_special_asset($1, $2)',
  storage_place: 'SELECT id, hit_count, candidates FROM estate.fn_resolve_storage_place($1)',
} as const;
export interface Hit { id: string | null; hits: number; candidates: Json }
// Ohne filter zählt jeder Eintrag mit diesem Namen.
export async function find(ctx: ReadContext, register: keyof typeof RESOLVE, name: string, filter?: string): Promise<Hit> {
  const r = await ctx.db.as('estate_rw').one<{ id: string | null; hit_count: number; candidates: Json }>(
    RESOLVE[register], register === 'storage_place' ? [name] : [name, filter ?? null]);
  return { id: r?.id ?? null, hits: r?.hit_count ?? 0, candidates: r?.candidates ?? [] };
}
// Genau ein Eintrag zum Ändern oder Löschen. what und ask sind die Teile der Absage, die je Werkzeug anders lauten.
export async function findOne(ctx: ReadContext, register: keyof typeof RESOLVE, name: string, filter: string | undefined, text: { what: string; ask: string }): Promise<Hit | ToolRefusal> {
  const hit = await find(ctx, register, name, filter);
  return hit.hits === 1 ? hit : refuse(`The ${text.what} '${name}' resolves to ${hit.hits} matches. Candidates: ${JSON.stringify(hit.candidates)}. ${text.ask}`);
}

// ---- Ereignisfall -------------------------------------------------------------------------------------------------
// Ohne diese Prüfung scheitert erst die Umwandlung in der Datenbank, und der Owner bekäme einen Alarm.
export const isNumber = (v: string): boolean => /^\s*\d{1,18}\s*$/.test(v);
export const NOT_A_CASE = 'case_id must be the number of the case (look it up via a SELECT on estate.cases).';
export const NOT_A_TASK = 'case_task_id must be the number of the task (look it up via a SELECT on estate.case_tasks).';

export const CASE_FLAGS = ['tenant', 'employed', 'pension_relevant', 'has_will', 'no_poa', 'abroad_or_work_accident'] as const;
export const STATES = 'baden_wuerttemberg, bayern, berlin, brandenburg, bremen, hamburg, hessen, mecklenburg_vorpommern, niedersachsen, nordrhein_westfalen, rheinland_pfalz, saarland, sachsen, sachsen_anhalt, schleswig_holstein, thueringen';
