// Daueraufträge aus einem Bank-Export vorschlagen: füllt nur den Vorschlags-Stapel des Chats. Die Datei geht nie ans Modell.
import { defineActionTool } from '../../../../provisioning/kern/src/types.ts';
import type { JsonObject } from '../../../../provisioning/kern/src/types.ts';
import { readBankTable } from '../lib/bank_table.ts';

const account = (r: JsonObject): JsonObject => ({ account_name: r.account_name || '', account_label: r.account_label || '' });

export default defineActionTool({
  description: 'FIND MISSING STANDING ORDERS IN A BANK EXPORT - no card, books nothing, creates nothing. Reads a bank export FILE (CSV or Excel, the banks of tool_import_bank_export) covering several months and puts the regular payments it shows that no recurring payment covers yet (rent, subscriptions, salary, child benefit, pension, membership fees, standing transfers to own accounts) into the open suggestion list of this chat; the database finds rhythm, amount, day and start date. WHEN: (a) in the onboarding area liabilities after the user sent such an export, (b) when the user asks which standing orders or subscriptions are missing. If the user sends the file for the monthly check (or the onboarding asks for it), call tool_import_bank_export FIRST and this tool afterwards with the same file_id (whatever the check answered, except a file or bank error); if the user sends it only to find missing standing orders, call this tool directly. A photo or PDF of a bank statement goes to tool_reconcile_bank_statement instead (it finds the same suggestions). No file yet -> ask for an export of the last 3-6 months (online banking or app). file_id verbatim; account_name ONLY if the user named the account. Result: unsent_count > 0 -> call tool_send_recurring_suggestions right away (one message with buttons per suggestion); never list the suggestions yourself and never create them with tool_create_recurring_payment. household = payments to or from a household member without an own account: ask about each one, which own account it goes to or comes from (own account -> tool_create_recurring_transfer, otherwise tool_create_recurring_payment). hints kind area = an insurance or loan: offer that area (tool_create_insurance, tool_create_loan) instead of a standing order; kind name_taken = a running payment already has this name. known_elsewhere = already recorded on another account: mention it once. hint export_too_short -> ask for an export covering at least 3 months (better 6); hint export_stale -> ask for a current one. Errors (ok:false) as in tool_import_bank_export: export_account_mismatch / account_unknown / account_ambiguous -> ask which account (candidates); multiple_sub_accounts -> export each account on its own; export_profile_unknown -> this bank is not supported yet; not_an_export -> a photo or PDF is no export; export_invalid -> one row cannot be read: name row_no (line number in the file) and the problem from error, ask for a corrected export - never say the bank was not recognised.',
  confidential: true,
  fields: {
    file_id: { type: 'string', required: true, description: 'The file_id from the attachment marker, verbatim' },
    account_name: { type: 'string', description: 'The account the user named, also in passing: its exact name; empty only if the user named none (the database then picks the account of the bank that made the file)' },
  },
  noCard: 'only fills the suggestion list; each entry is created by a button of the user',
  write: { fn: 'finance.fn_import_stage_recurring', role: 'finance_rw' },
  async params({ file_id, account_name }, ctx) {
    const table = await readBankTable(ctx, file_id);
    return table.ok ? { mode: 'export', chat_id: ctx.chatId, account_name, table: { rows: table.rows } } : table;
  },
  result: (r) => ({
    ...account(r), hint: r.hint || '', reason: r.reason || '', staged: r.staged || 0, open_count: r.open_count || 0, unsent_count: r.unsent_count || 0,
    names: ((r.rows ?? []) as JsonObject[]).map((x) => x.name ?? null), hints: r.hints || [], household: r.household || [], known_elsewhere: r.known_elsewhere || [],
  }),
  rejected: (r) => ({ code: r.code, error: r.reason, row_no: String(r.row_no ?? ''), candidates: r.candidates || [], bank: r.bank || '', ...account(r) }),
});
