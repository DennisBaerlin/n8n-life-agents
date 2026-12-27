// Auflösen und Ablehnen, bevor eine Karte entsteht. Texte wörtlich wie in packages/finance/build/workflows/tools.
import type { Json, ReadContext, ToolRefusal } from '../../../../provisioning/kern/src/types.ts';

export const refuse = (error: string): ToolRefusal => ({ ok: false, error });
const db = (ctx: ReadContext) => ctx.db.as('finance_rw');

export interface Hit { id: number | null; hit_count: number; candidates: Json }
// what und ask sind die Teile der Absage, die je Werkzeug anders lauten: 'Debit account', 'Ask the user which exact account to use.'
export const ambiguous = (what: string, name: string, hit: Pick<Hit, 'hit_count' | 'candidates'>, ask: string): ToolRefusal =>
  refuse(`${what} '${name}' resolves to ${hit.hit_count} matches. Candidates: ${JSON.stringify(hit.candidates)}. ${ask}`);

// JSON als Text; Kaputtes lehnt die fn mit ihrem eigenen Satz ab.
export function parseJson(text: string | undefined): Json {
  try { return text ? JSON.parse(text) as Json : null; } catch { return '__invalid_json__'; }
}

// ---- Konto --------------------------------------------------------------------------------------------------------
// label = Name mit Zeichen; nur so steht ein Konto auf einer Karte. currency für Beträge auf der Karte. Beides nur bei genau einem Treffer.
export interface Account extends Hit { label: string | null; currency: string | null }
// Nur aktive Konten; ohne types jede Art. Ohne Namen: kein Treffer.
export async function findAccount(ctx: ReadContext, name: string | undefined, types?: readonly string[]): Promise<Account> {
  const r = await db(ctx).one<Account>(`SELECT id, hit_count, candidates, label, currency FROM finance.fn_resolve_account($1${types ? ', $2::text[]' : ''})`, types ? [name ?? null, types] : [name ?? null]);
  return r!;
}
export async function oneAccount(ctx: ReadContext, name: string, text: { what: string; ask: string }, types?: readonly string[]): Promise<Account | ToolRefusal> {
  const hit = await findAccount(ctx, name, types);
  return hit.hit_count === 1 ? hit : ambiguous(text.what, name, hit, text.ask);
}

// ---- Person -------------------------------------------------------------------------------------------------------
export interface Person { person_id: string | null; full_name: string | null }
// „ich“ meint die Person, die gerade schreibt. Ohne Namen gehört der Eintrag dem Haushalt (beides null).
export async function householdPerson(ctx: ReadContext, name: string | undefined, text: { what: string; ask: string }): Promise<Person | ToolRefusal> {
  if (!name) return { person_id: null, full_name: null };
  const r = (await db(ctx).one<Person & { hit_count: number; candidates: Json }>(
    'SELECT person_id, full_name, hit_count, candidates FROM core.fn_resolve_person($1, $2)', [name, ctx.chatId]))!;
  return r.hit_count === 1 ? { person_id: r.person_id, full_name: r.full_name }
    : refuse(`The ${text.what} '${name}' could not be uniquely resolved (${r.hit_count} match(es)). Candidates: ${JSON.stringify(r.candidates)}. ${text.ask}`);
}

// ---- Eintrag für Verkauf, Ablösung und Löschen --------------------------------------------------------------------
// Auch Verkauftes und Abgelöstes. Mehrdeutige Namen meldet erst der Probelauf, mit Kandidaten.
const unknown = (what: string, name: string, view: string): ToolRefusal =>
  refuse(`No ${what} named '${name}' exists. List them via postgres_select on finance.${view} and ask the user which one is meant.`);

export interface Property { current_value: string | null; owner: string | null; re_status: string | null }
export async function findProperty(ctx: ReadContext, name: string): Promise<Property | ToolRefusal> {
  const r = (await db(ctx).one<Property & { hits: number | null }>(
    `SELECT CASE WHEN r.hit_count > 0 THEN r.hit_count END AS hits, re.current_value, rep.full_name AS owner, re.status::text AS re_status
       FROM finance.fn_resolve_real_estate($1, FALSE) r
       LEFT JOIN finance.real_estate re ON re.id = r.id
       LEFT JOIN core.fn_household_persons() rep ON rep.person_id = re.owner_person_id`, [name]))!;
  return r.hits === null ? unknown('property', name, 'real_estate_overview') : r;
}

export interface Loan { lender: string | null; loan_status: string; original_amount: string | null; remaining_debt: string; repayment_count: number }
export async function findLoan(ctx: ReadContext, name: string): Promise<Loan | ToolRefusal> {
  return await db(ctx).one<Loan>(
    `SELECT l.lender, l.status::text AS loan_status, l.original_amount, GREATEST(-COALESCE(bal.balance,0),0) AS remaining_debt,
            (SELECT COUNT(*)::int FROM finance.transactions t WHERE t.loan_id = l.id AND t.category IN ('loan_payment','principal','settlement')) AS repayment_count
       FROM finance.loans l LEFT JOIN finance.account_balances bal ON bal.account_id = l.loan_account_id
      WHERE l.name = $1 ORDER BY l.id LIMIT 1`, [name]) ?? unknown('loan', name, 'loan_overview');
}

// ---- Depot-Position -----------------------------------------------------------------------------------------------
export interface Holding { holding_id: number; symbol: string; isin: string | null; name: string | null; holding_currency: string | null }
export async function findHolding(ctx: ReadContext, depot_name: string, position: string): Promise<Holding | ToolRefusal> {
  const r = await db(ctx).fn<(Holding & { ok: true }) | { ok: false; reason: string; code: string; candidates?: Json }>('finance.fn_find_holding', { depot_name, position });
  if (!r.ok) return { ok: false, error: r.reason, code: r.code, candidates: r.candidates ?? [] };
  const { holding_id, symbol, isin, name, holding_currency } = r;
  return { holding_id, symbol, isin, name, holding_currency };
}
