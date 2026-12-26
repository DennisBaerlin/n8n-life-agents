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
  provider_contract: 'SELECT id, hit_count, candidates FROM estate.fn_resolve_provider_contract($1, $2, $3)',
  digital_account: 'SELECT id, hit_count, candidates FROM estate.fn_resolve_digital_account($1, $2)',
  contact: 'SELECT id, hit_count, candidates FROM estate.fn_resolve_contact($1, $2, $3)',
  special_asset: 'SELECT id, hit_count, candidates FROM estate.fn_resolve_special_asset($1, $2, $3)',
  storage_place: 'SELECT id, hit_count, candidates FROM estate.fn_resolve_storage_place($1)',
} as const;
export interface Hit { id: string | null; hits: number; candidates: Json }
// Register, deren Einträge ein Mitglied oder der Haushalt führt: Derselbe Name darf je Person einmal vorkommen.
type Owned = 'provider_contract' | 'contact' | 'special_asset';
const HOUSEHOLD = 'household';
// Ohne filter zählt jeder Eintrag mit diesem Namen. owner nur bei Owned: person_id, HOUSEHOLD oder leer = alle.
export async function find(ctx: ReadContext, register: keyof typeof RESOLVE, name: string, filter?: string, owner?: string | null): Promise<Hit> {
  const params = register === 'storage_place' ? [name] : register === 'digital_account' ? [name, filter ?? null] : [name, filter ?? null, owner ?? null];
  const r = await ctx.db.as('estate_rw').one<{ id: string | null; hit_count: number; candidates: Json }>(RESOLVE[register], params);
  return { id: r?.id ?? null, hits: r?.hit_count ?? 0, candidates: r?.candidates ?? [] };
}
// Genau ein Eintrag zum Ändern oder Löschen. what und ask sind die Teile der Absage, die je Werkzeug anders lauten.
export async function findOne(ctx: ReadContext, register: keyof typeof RESOLVE, name: string, filter: string | undefined, text: { what: string; ask: string }, owner?: string | null): Promise<Hit | ToolRefusal> {
  const hit = await find(ctx, register, name, filter, owner);
  return hit.hits === 1 ? hit : refuse(`The ${text.what} '${name}' resolves to ${hit.hits} matches. Candidates: ${JSON.stringify(hit.candidates)}. ${text.ask}`);
}
// Gibt es den Eintrag bei dieser Person (ohne Person: im Haushalt) schon?
export const isDuplicate = async (ctx: ReadContext, register: Owned, name: string, filter: string, who: Person): Promise<boolean> =>
  (await find(ctx, register, name, filter, who.id ?? HOUSEHOLD)).hits >= 1;
// Wie findOne, dazu wessen Eintrag gemeint ist (owner_person: leer = alle, 'household' = nur der Haushalt). ownerId geht in den
// Schreibvorgang, damit er denselben Eintrag meint wie die Karte; ownerName ist beim Haushalt leer.
export async function findOwned(ctx: ReadContext, register: Owned, name: string, filter: string | undefined, person: string | undefined, text: { what: string; ask: string }):
Promise<{ id: string | null; ownerId: string; ownerName: string | null } | ToolRefusal> {
  let owner: string | null = HOUSEHOLD;
  if (person?.trim().toLowerCase() !== HOUSEHOLD) {
    const who = await findPerson(ctx, person);
    if (person && who.hits !== 1) return refuse(`The person '${person}' could not be uniquely resolved. Ask which household member, or pass 'household' for the shared entry.`);
    owner = who.id;
  }
  const hit = await findOne(ctx, register, name, filter, text, owner);
  if ('ok' in hit) return hit;
  const [entry] = hit.candidates as { owner_person_id: string | null; owner_name: string | null }[];
  return { id: hit.id, ownerId: entry?.owner_person_id ?? HOUSEHOLD, ownerName: entry?.owner_name ?? null };
}
export const OWNER_PERSON = 'Whose entry it is, if several exist: a member first name, or household for the shared one';

// ---- Ereignisfall -------------------------------------------------------------------------------------------------
// Ohne diese Prüfung scheitert erst die Umwandlung in der Datenbank, und der Owner bekäme einen Alarm.
export const isNumber = (v: string): boolean => /^\s*\d{1,18}\s*$/.test(v);
export const NOT_A_CASE = 'case_id must be the number of the case (look it up via a SELECT on estate.cases).';
export const NOT_A_TASK = 'case_task_id must be the number of the task (look it up via a SELECT on estate.case_tasks).';

export const CASE_FLAGS = ['tenant', 'employed', 'pension_relevant', 'has_will', 'no_poa', 'abroad_or_work_accident'] as const;
export const STATES = 'baden_wuerttemberg, bayern, berlin, brandenburg, bremen, hamburg, hessen, mecklenburg_vorpommern, niedersachsen, nordrhein_westfalen, rheinland_pfalz, saarland, sachsen, sachsen_anhalt, schleswig_holstein, thueringen';
