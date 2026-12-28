// Zwilling von packages/finance/build/workflows/tools/create_account.ps1. Eine doppelte Bezeichnung meldet erst der Probelauf, mit Kandidaten.
import { DATE_HINT } from '../../../core/kern/lib/date_hint.ts';
import { defineWriteTool, withCard } from '../../../../provisioning/kern/src/types.ts';
import type { CardLine } from '../../../../provisioning/kern/src/types.ts';
import { dbLines, interestSchedule, isSet, lines, opt, owner, text, tpl } from '../lib/card_lines.ts';
import { householdPerson, oneAccount, refuse } from '../lib/resolve.ts';

const isDepot = (type: string): boolean => type === 'stocks_depot' || type === 'crypto_depot';
interface Interest { conv: string; conv_reason: string; auto_post: boolean; valid_from: string; first_credit_date: string | null }

export default defineWriteTool({
  description: 'Create ONE new finance account (cash = current/checking/savings, p2p, stocks_depot, crypto_depot, fixed_deposit) in ONE call with everything the user said about it - including its current balance (opening_balance) and its owner. Never split this into create + reconcile/set_account. IN A FIRST-TIME SETUP (tool_import_bank_export or tool_import_setup returned card.tool = tool_create_account in this turn) use card.params verbatim, then call tool_import_setup; a message with a new [attachment ...] marker goes to tool_import_bank_export first, never straight to a card of an earlier message. NAME: when the user names the bank and/or the kind of account, form a short name from them yourself (bank + kind, e.g. "Ahornbank Giro" for an Ahornbank Girokonto) and call right away - the card shows the name for confirmation; never ask for a name then. FROM A BANK STATEMENT (tool_reconcile_bank_statement returned account_unknown and it is a new account): copy account_number, currency, closing_balance -> opening_balance and balance_date -> opening_balance_date verbatim from that result (the card then shows the printed balance) and, unless the user said whose account it is, its owner_person (owner_joint = leave the owner empty = joint) - a suggestion from the printed holder that the card shows for confirmation; do NOT send the statement to tool_reconcile_bank_statement again afterwards (its period is contained in that balance). If the user states a different balance, use the value the user states with an empty opening_balance_date. On a correction after a cancelled card, keep every value of the previous proposal the user did not change (e.g. the IBAN). If the user only announces an account without any details (no bank, no kind; e.g. "the following account belongs to Lisa"), do not list fields to fill in - ask in one short sentence for its name or its bank statement. Use this tool for a single account; several entries in one message or a document go to the import (tool_import_stage_rows), except a depot or P2P account with its new settlement account (rule in tool_import_stage_rows). Loans are NOT accounts here - use tool_create_loan. For stocks_depot/crypto_depot a settlement_account_name is MANDATORY (the depot has no own balance; buys/sells/dividends settle on it) - ask the user which existing cash account is the Verrechnungskonto; a depot never gets an opening_balance (positions are recorded with tool_book_stock_buy existing_position=true). For p2p pass the current account the provider pays out to as settlement_account_name in this same call (one card), never afterwards via tool_set_account; for all other types leave it empty. For fixed_deposit the tool requires interest_rate, its crediting rhythm (interest_credit_unit) AND fixed_deposit_maturity_date - look missing interest terms up with web_search first, ask the user only for what is still missing (auto-renew is optional, do not ask). Interest on a cash account: only if the user calls it a savings/Tagesgeld account or says it bears interest, or a first-time setup returned interest_source web; otherwise leave interest empty (interest_source export: no interest terms, the real interest comes from the file). An interest-bearing account needs the rate AND the crediting rhythm (interest_credit_unit; for monthly also interest_credit_day_of_month) - never assume them: if the user did not state them, look the conditions up with web_search first (its description has the flow), the tool rejects a rate without rhythm (code=missing_required). ACCOUNT NUMBER: pass the IBAN or depot number if the user gives it - never ask before creating and never block on it. If it is missing, add at most ONE short sentence after the tool call: there is no need to type it, the monthly check usually learns it by itself (from the account\'s own PDF statement or from transfers to it in the statement or export of another own account, always shown on the card); it can be added any time (tool_set_account). For a P2P account at a provider paying out from a shared account (Bondora) the account number is the personal reference that appears in the purpose of payments to the provider, not an IBAN. A mistyped IBAN is rejected by its check digits: code=invalid_iban -> ask the user to check it, or create the account without it. DUPLICATES: an active account with the same name (any type, any letter case) or the same account number comes back as ok:false with candidates - then ask whether they mean that account or which distinct name to use (for a member\'s own account add their first name). OWNER: owner_person = the household member who owns it, passed as the user names them (a first name such as "Lisa" is enough - the tool resolves it against the household and reports ambiguity; only relations like "my wife" need the family context; a self-reference such as "ich", "mein" or "me" is passed as is - the tool resolves it to the sender and the card shows the name); never ask for a surname or full name; empty = joint/household. Required: name, account_type (+ settlement_account_name for depots, + interest_rate + interest_credit_unit + fixed_deposit_maturity_date for fixed_deposit; any interest_rate needs interest_credit_unit, monthly also interest_credit_day_of_month). Optional: opening_balance, owner_person, bank, account_number, currency (default EUR), the other interest_* fields, fixed_deposit_auto_renew.',
  fields: {
    name: { type: 'string', required: true, description: 'Account display name (e.g. "Lindenbank Giro")' },
    account_type: { type: 'string', required: true, description: 'One of: cash, wallet, p2p, stocks_depot, crypto_depot, fixed_deposit' },
    opening_balance: { type: 'string', description: 'The current balance the user states in the CURRENT message (or card.params of the setup, or closing_balance of a tool_reconcile_bank_statement account_unknown result), as a plain number in the account currency (negative if overdrawn). Booked as the opening balance (not a reconciliation). Leave empty if not stated; never for depots; never one from an earlier message (the tool asks).' },
    opening_balance_date: { type: 'string', description: `OPTIONAL, (${DATE_HINT}): the day opening_balance refers to - only the balance_date from a tool_reconcile_bank_statement account_unknown result. Empty = today.` },
    bank: { type: 'string', description: 'Bank/broker name (optional)' },
    account_number: { type: 'string', description: 'IBAN, depot number, P2P account id exactly as the user gives it (spaces allowed; the database normalizes it)' },
    settlement_account_name: { type: 'string', description: 'MANDATORY for stocks_depot/crypto_depot (name of the existing cash settlement/Verrechnungs-account, must resolve uniquely); for p2p the current account the provider pays out to (same call); leave empty for all other account types' },
    owner_person: { type: 'string', description: 'OPTIONAL: the single household member who owns this account, as the user names them (first name is enough, e.g. a child for a custodial depot; never ask for a surname). Leave EMPTY for a joint/household account (the common case).' },
    currency: { type: 'string', description: 'ISO 4217 currency code (optional, default EUR)' },
    interest_rate: { type: 'string', description: 'Annual interest rate in percent if the account bears interest, e.g. "2.0"; leave empty if none. REQUIRED for fixed_deposit. For an interest-bearing account the user did not give terms for, look them up with web_search first, then ask only for what is missing.' },
    interest_credit_unit: { type: 'string', description: 'REQUIRED when interest_rate is set: how often interest is credited, day/week/month/year - from the user or the published conditions of the provider (web_search), never guessed' },
    interest_credit_interval: { type: 'string', description: 'Every N units for the crediting schedule, e.g. 3 with unit=month = quarterly, 6 = half-yearly (optional, default 1)' },
    interest_credit_day_of_month: { type: 'string', description: 'Crediting day. month: REQUIRED, -1 = at the end of the month or quarter or half-year (calendar), or a fixed day 1-28. year: -1 = on 31 December, empty = on the anniversary of the start date. day/week: leave empty' },
    interest_day_count_convention: { type: 'string', description: 'Day-count method, ONLY if the user explicitly overrides the proposal: 30E/360, ACT/365 or ACT/360. Leave EMPTY normally - it is proposed from the account type (cash->ACT/365, fixed_deposit->30E/360) and shown in the confirmation.' },
    interest_posting_day_of_month: { type: 'string', description: 'Arrears: if interest is credited in the month AFTER the period ends, the day of that following month (1-28). Leave empty = credited at period end (optional)' },
    interest_auto_post: { type: 'string', description: 'Whether the scheduler books interest automatically without confirmation (true/false). Leave EMPTY normally - proposed from cadence (daily/weekly->true, monthly/yearly->false) and shown in the confirmation.' },
    interest_valid_from: { type: 'string', description: `Interest valid-from date (${DATE_HINT}) (optional, default today)` },
    fixed_deposit_maturity_date: { type: 'string', description: `Maturity date (${DATE_HINT}) (Fälligkeitsdatum/Laufzeitende). REQUIRED for fixed_deposit; leave empty for all other account types.` },
    emoji: { type: 'string', description: 'The account sign, ONLY if the user explicitly names one; never set it on your own and never derive it from the name (the card already shows the sign of the account type). Pass it raw, the database checks it. Empty = the sign of the account type.' },
    fixed_deposit_auto_renew: { type: 'string', description: 'Whether the fixed deposit auto-renews at maturity (true/false) - only if the user says it, do not ask; leave empty otherwise.' },
    fee_amount: { type: 'string', description: 'Account or depot fee per debit as stated (e.g. 4,90); needs fee_unit + fee_day_of_month.' },
    fee_unit: { type: 'string', description: 'day/week/month/year - ask, never assume.' },
    fee_interval: { type: 'string', description: 'Every N units (default 1).' },
    fee_day_of_month: { type: 'string', description: 'Debit day 1-28, -1 = last day (month/year). Ask, never assume.' },
    fee_first_date: { type: 'string', description: `First debit day (${DATE_HINT}); empty = next matching day.` },
  },
  action: 'the create_account action',
  write: { fn: 'finance.fn_create_account', role: 'finance_rw' },
  async params({ settlement_account_name, owner_person, ...entry }, ctx) {
    const { account_type } = entry;
    if (account_type === 'loan') {
      return refuse('Loans are not created as plain accounts - use tool_create_loan (it creates the loan account together with the remaining debt and the monthly rate).');
    }
    // Auch Unlesbares (NaN) zählt als genannter Stand.
    if (isDepot(account_type) && Number(entry.opening_balance || 0) !== 0) {
      return refuse('A depot has no cash balance of its own - leave opening_balance empty and put the cash balance on its settlement account.');
    }
    if (!settlement_account_name && isDepot(account_type)) {
      return refuse(`Account type '${account_type}' (depot) requires a settlement account (Verrechnungskonto). Create the cash account first, then create the depot with settlement_account_name set to that cash account.`);
    }
    const settlement = settlement_account_name ? await oneAccount(ctx, settlement_account_name, { what: 'Settlement account', ask: 'Ask the user which exact account to use.' }) : null;
    if (settlement && 'ok' in settlement) return settlement;
    const person = await householdPerson(ctx, owner_person, { what: 'owner person', ask: 'Ask the user which household member it is, or leave the owner empty for a joint/household account.' });
    if ('ok' in person) return person;
    // Dieselbe fn wie beim Schreiben: Zinsmethode, Automatik und erste Gutschrift, wie sie gespeichert werden.
    const interest = await ctx.db.as('finance_rw').fn<Interest>('finance.fn_account_interest_defaults', entry);
    return withCard(
      // user_message: Einen Startstand nimmt die fn nur an, wenn er in der Nachricht steht oder als Angebot aus einem Dokument vorliegt.
      { ...entry, settlement_id: settlement?.id, owner_person_id: person.person_id, chat_id: ctx.chatId, user_message: ctx.task },
      { owner: person.full_name, settlement: settlement?.label, interest });
  },
  card: (p, preview, c) => {
    const depot = isDepot(p.account_type);
    const rate = isSet(p.interest_rate);
    const fixed = p.account_type === 'fixed_deposit' || !!p.fixed_deposit_maturity_date || !!p.fixed_deposit_auto_renew;
    return {
      title: 'finance.hitl.create_account', card_kind: 'create',
      lines: lines(
        text('core.label.name', preview.label),
        { label: 'core.label.type', kind: 'enum', value: p.account_type, enum: 'finance.enum.account_type' },
        text('finance.label.emoji', preview.emoji),
        { kind: 'note', value: 'finance.note.emoji_change_hint' },
        opt('finance.label.bank', p.bank),
        opt('finance.label.iban_number', p.account_number),
        owner('finance.label.owner_person', c.owner),
        // Fertiger Wert der fn, mit Herkunft auch schon mit seinem Tag.
        !depot && { label: 'finance.label.balance', ...(preview.opening_balance_value as unknown as CardLine) },
        !!p.opening_balance_date && !preview.value_origin && { label: 'finance.label.statement_date', kind: 'date', value: preview.opening_balance_date },
        (depot || !!c.settlement) && text('finance.label.settlement_account', c.settlement),
        ((!depot && p.account_type !== 'wallet') || rate) && tpl('finance.label.interest', rate ? 'finance.tpl.percent_pa' : 'finance.value.none', { value: p.interest_rate }),
        rate && interestSchedule({ unit: p.interest_credit_unit, interval: p.interest_credit_interval, dom: p.interest_credit_day_of_month, pdom: p.interest_posting_day_of_month,
          firstCredit: c.interest.first_credit_date, conv: c.interest.conv, convReason: c.interest.conv_reason }),
        rate && { label: 'finance.label.auto_post', kind: 'key', value: c.interest.auto_post ? 'finance.value.auto_post_yes' : 'finance.value.auto_post_no' },
        rate && { label: 'finance.label.interest_valid_from', kind: 'date', value: c.interest.valid_from, is_default: !p.interest_valid_from },
        fixed && { label: 'finance.label.maturity', kind: 'date', value: p.fixed_deposit_maturity_date },
        fixed && { label: 'finance.label.auto_renew', kind: 'bool', value: p.fixed_deposit_auto_renew },
        { label: 'core.label.currency', kind: 'text', value: preview.currency, is_default: !p.currency },
        dbLines(preview),
      ),
    };
  },
  result: (r) => ({ account_id: r.account_id, interest_added: r.interest_added, balance: r.balance, label: r.label }),
});
