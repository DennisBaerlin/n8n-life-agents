// Stammdaten eines Kontos ändern, dazu Puffer, Alltagsgeld, Zeichen und Wechselkurs von Hand. Zwilling von
// packages/finance/build/workflows/tools/set_account.ps1.
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard, type JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, lines, text } from '../lib/card_lines.ts';
import { householdPerson, oneAccount } from '../lib/resolve.ts';

// Dieselbe Ja-Liste wie in finance.fn_set_account: Die Karte sagt genau, was gespeichert wird.
const yes = (v: string | undefined): boolean => ['true', 't', 'yes', 'y', 'on', '1'].includes((v ?? '').toLowerCase().trim());

export default defineWriteTool({
  description: 'Update the master data (Stammdaten) of an EXISTING account: rename, bank, account number/IBAN, owner person, settlement account (depot or P2P: for a P2P account like Bondora Go&Grow the bank account it pays out to - the monthly check pairs its deposits and withdrawals with it), notes, and fixed-deposit fields (maturity date, auto-renew). Does NOT change account_type or currency (not editable), status (use tool_close_account to close) or the balance. Omitted fields stay unchanged (you cannot clear the owner back to household here). To DELETE a wrong account number (e.g. an IBAN stored at the wrong account) pass remove_account_number=true, never together with account_number; then set it at the right account in a second call. Exact account name; if ambiguous the tool returns candidates - ask the user which one. Only account_name is required. min_balance = the buffer (minimum balance) the account outlook should not fall below, in the account currency, cash accounts only; min_balance_default=true goes back to the household default buffer. Buffer change without an amount -> no call yet: read finance.fn_account_outlook(account_id) (buffer; buffer_source account = set here, default = household default), name it, then ask for the new amount. EVERYDAY SPENDING (Alltagsausgaben): everyday_amount replaces the estimate from the bank statements, everyday_default=true returns to it; without a named amount follow the section Everyday spending of your instructions first, no call yet. SIGN: emoji / emoji_default see their parameters; code=invalid_emoji -> call tool_send_account_emoji_picker right away, without another card; code=emoji_in_name -> pass the name without the sign. ownership and has_transmortal_poa ONLY if the user states them.',
  fields: {
    account_name: { type: 'string', required: true, description: 'Exact name of the account to change' },
    new_name: { type: 'string', description: 'New display name (only if renaming)' },
    bank: { type: 'string', description: 'New bank/broker name' },
    account_number: { type: 'string', description: 'New IBAN / depot number / P2P id' },
    remove_account_number: { type: 'string', description: 'true ONLY to delete the stored account number of this account (a wrong IBAN); never together with account_number. Empty = unchanged.' },
    owner_person: { type: 'string', description: 'Assign the single household member who owns this account (as the user names them - a first name is enough; never ask for a surname). Omit to leave unchanged.' },
    settlement_account: { type: 'string', description: 'ONLY for a depot or a P2P account (e.g. Bondora Go&Grow): exact name of the current account it settles with - for P2P the bank account the provider pays out to. Omit to leave unchanged.' },
    notes: { type: 'string', description: 'New free-text notes' },
    min_balance: { type: 'string', description: 'Buffer (minimum balance) for this cash account in its currency, a plain number such as 400. Only if the user states it. Empty = unchanged.' },
    min_balance_default: { type: 'string', description: 'true ONLY to reset the buffer of this account to the household default; never together with min_balance. Empty = unchanged.' },
    everyday_amount: { type: 'string', description: 'Everyday spending of this cash account in its currency, a plain number as stated (0 allowed), never converted. Empty = unchanged.' },
    expense_id: { type: 'string', description: 'ONLY to re-sort one larger expense from a bank statement: its expense_id from finance.large_expenses; with expense_kind and no other field.' },
    expense_kind: { type: 'string', description: 'oneoff (Sonderausgabe) or everyday (Alltag); only with expense_id.' },
    everyday_unit: { type: 'string', description: 'everyday_amount per day, week or month, as said; empty = month.' },
    everyday_default: { type: 'string', description: 'true ONLY to go back to the estimate from the bank statements; never together with everyday_amount. Empty = unchanged.' },
    emoji: { type: 'string', description: 'The account sign, ONLY if the user explicitly names one in words or as an emoji (for example Sparschwein = 🐷); pass it raw, the database checks it. Never set it on your own and never derive it from the account name. A loan account is named Kredit plus the loan name: take the exact name from finance.account_overview. If the user names no specific sign use tool_send_account_emoji_picker instead. Empty = unchanged.' },
    emoji_default: { type: 'string', description: 'true ONLY to go back to the standard sign of the account type; never together with emoji. Empty = unchanged.' },
    fixed_deposit_maturity_date: { type: 'string', description: `New maturity date (${DATE_HINT}) (fixed_deposit only)` },
    fixed_deposit_auto_renew: { type: 'string', description: 'Whether the fixed deposit auto-renews (true/false, fixed_deposit only)' },
    ownership: { type: 'string', description: 'OPTIONAL legal account ownership, exactly one of: single (Einzelkonto), joint_or (Oder-Konto - survivor keeps full access), joint_and (Und-Konto - restricted after death). Leave empty if not stated.' },
    has_transmortal_poa: { type: 'string', description: 'OPTIONAL whether a transmortal bank power of attorney (transmortale Bankvollmacht, valid beyond death) exists (true/false).' },
    fx_rate: { type: 'string', description: 'Exchange rate the user names for the account currency, raw (e.g. 3,95; counts for everything in it); empty = unchanged.' },
    fx_rate_unit: { type: 'string', description: 'units_per_eur (1 euro = X units) or eur_per_unit (1 unit = X euro), as said; never invert.' },
    fx_rate_date: { type: 'string', description: `Day of the rate (${DATE_HINT}); empty = today.` },
  },
  action: 'the set_account action',
  write: { fn: 'finance.fn_set_account', role: 'finance_rw' },
  async params({ account_name, new_name, owner_person, settlement_account, ...facts }, ctx) {
    const account = await oneAccount(ctx, account_name, { what: 'Account', ask: 'Ask the user which exact account.' });
    if ('ok' in account) return account;
    const person = await householdPerson(ctx, owner_person, { what: 'owner person', ask: 'Ask which household member.' });
    if ('ok' in person) return person;
    const settlement = settlement_account ? await oneAccount(ctx, settlement_account, { what: 'Settlement account', ask: 'Ask the user which exact account.' }) : null;
    if (settlement && 'ok' in settlement) return settlement;
    return withCard({ ...facts, account_id: account.id, name: new_name, owner_person_id: person.person_id, settlement_id: settlement?.id },
      { account: account.label, currency: account.currency ?? undefined, owner: person.full_name, settlement: settlement?.label });
  },
  card(p, preview, { account, currency, owner, settlement }) {
    // Eine Ausgabe umsortieren ist ein Aufruf für sich: Überschrift und Zeilen sind dann andere, alle aus der Datenbank.
    if (preview.expense_kind) return { title: 'finance.hitl.set_expense', card_kind: 'change', lines: dbLines(preview) };
    const fx = preview.fx_manual as JsonObject | undefined;
    return {
      title: 'finance.hitl.set_account', card_kind: 'change',
      lines: lines(
        text('finance.label.account', account),
        !!p.emoji && text('finance.label.emoji', preview.emoji),
        yes(p.emoji_default) && { kind: 'note', value: 'finance.note.emoji_default' },
        !!p.name && text('finance.label.new_name', p.name),
        !!p.bank && text('finance.label.bank', p.bank),
        !!p.account_number && text('finance.label.iban_number', p.account_number),
        yes(p.remove_account_number) && { kind: 'note', value: 'finance.note.iban_removed' },
        !!owner && text('finance.label.owner_person', owner),
        !!settlement && text('finance.label.settlement_account', settlement),
        !!p.fixed_deposit_maturity_date && { label: 'finance.label.maturity', kind: 'date', value: p.fixed_deposit_maturity_date },
        !!p.fixed_deposit_auto_renew && { label: 'finance.label.auto_renew', kind: 'bool', value: p.fixed_deposit_auto_renew },
        !!p.ownership && { label: 'finance.label.ownership', kind: 'enum', value: p.ownership, enum: 'finance.enum.ownership' },
        !!p.has_transmortal_poa && { label: 'finance.label.transmortal_poa', kind: 'bool', value: yes(p.has_transmortal_poa) },
        !!p.notes && text('core.label.note', p.notes),
        !!p.min_balance?.trim() && { label: 'finance.label.min_balance', kind: 'money', value: preview.min_balance, currency },
        yes(p.min_balance_default) && { kind: 'note', value: 'finance.note.min_balance_default' },
        !!p.everyday_amount?.trim() && { label: 'finance.label.everyday_monthly', kind: 'money', value: preview.everyday_monthly, currency },
        yes(p.everyday_default) && { kind: 'note', value: 'finance.note.everyday_default' },
        fx && { kind: 'note', value: 'finance.hitl.line.fx_manual',
          params: { rate: { kind: 'number', digits: -1, value: fx.rate }, currency: fx.currency, date: { kind: 'date', value: fx.as_of } } },
        dbLines(preview),
      ),
    };
  },
  result: (r) => ({
    account_id: r.account_id, label: r.label, expense_kind: r.expense_kind || '', everyday_per_month: String(r.everyday_per_month ?? ''), everyday_source: r.everyday_source || '',
  }),
});
