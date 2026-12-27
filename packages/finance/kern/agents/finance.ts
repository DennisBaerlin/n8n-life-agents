// Finanz-Assistent: buchen, anlegen, ändern, Bank-Dateien lesen. Zwilling von packages/finance/build/workflows/agent.finance.ps1.
import { defineAgent, KernError } from '../../../../provisioning/kern/src/types.ts';
import type { Json, ReadContext } from '../../../../provisioning/kern/src/types.ts';
import { bankExportFacts } from '../lib/bank_table.ts';
import { aside } from '../lib/statement_gate.ts';
import { VIEW_HINTS } from '../lib/view_hints.ts';

const STATUS_SQL = `SELECT (s.st->>'complete')::boolean AS complete, COALESCE((s.st->>'viewer_is_member')::boolean, false) AS viewer_is_member,
       COALESCE((SELECT string_agg(e->>'label', ', ' ORDER BY ord) FROM jsonb_array_elements(s.st->'open') WITH ORDINALITY AS x(e, ord)), '') AS open_labels,
       EXISTS (SELECT 1 FROM finance.setup_session ss WHERE ss.chat_id = $1 AND ss.created_at > finance.fn_setup_session_cutoff()) AS setup_open,
       finance.fn_recurring_suggestion_counts($1) AS rsug
  FROM (SELECT core.fn_onboarding_status('finance', $1) AS st) s`;
interface Status { complete: boolean | null; viewer_is_member: boolean; open_labels: string; setup_open: boolean; rsug: { open?: number; unsent?: number } | null }

const MARKER = /\[attachment file_id=([^\s\]]+) type=document ext=(?:csv|xlsx|xls)\]/i;
// Die letzte Export-Datei des Gesprächs, solange kein Werkzeug sie erledigt hat.
const EARLIER_SQL = String.raw`WITH mem AS (SELECT id, message FROM agent.finance_chat_memory WHERE session_id = $1 ORDER BY id DESC LIMIT 30),
     last AS (SELECT id, message->>'content' AS content FROM mem
               WHERE message->>'type' = 'human' AND message->>'content' ~* '\[attachment file_id=[^\s\]]+ type=document ext=(csv|xlsx|xls)\]' ORDER BY id DESC LIMIT 1)
SELECT substring(l.content FROM '(?i)\[attachment file_id=([^\s\]]+) type=document ext=(?:csv|xlsx|xls)\]') AS file_id
  FROM last l
 WHERE NOT EXISTS (SELECT 1 FROM mem d WHERE d.id > l.id AND d.message->>'type' = 'tool'
                      AND d.message->>'name' IN ('tool_import_bank_export', 'tool_import_recurring_suggestions', 'tool_import_setup') AND d.message->>'content' ~ '"ok":\s*true')`;

async function read<T>(ctx: ReadContext, where: string, work: () => Promise<T | null>): Promise<T | null> {
  try { return await work(); } catch (err) {
    const code = err instanceof KernError ? err.code : 'internal_error';
    // Vor der ersten Antwort gibt es die Tabelle des Gedächtnisses noch nicht.
    if (code !== 'db_42p01') ctx.log('db_error', { where, run_id: ctx.runId, code });
    return null;
  }
}

function statusTail(s: Status): string[] {
  const { open, unsent } = s.rsug ?? {};
  return [
    s.complete === false && !s.viewer_is_member ? `## Onboarding ausstehend\nThe finance onboarding is not complete yet. Open areas: ${s.open_labels || '-'}. Follow the Onboarding section of your instructions (what belongs to each area, when to offer it, when an area is done).` : '',
    s.setup_open ? '## Open first-time setup\nA guided setup from an export file is open for this chat. A short reply such as a balance or yes/no belongs to it: call tool_import_setup. A new [attachment ...] marker is not such a reply: call tool_import_bank_export with its file_id first (the database continues the setup with the new file or starts it anew), never reuse a card from an earlier message.' : '',
    Number(open || 0) > 0 ? `## Open standing-order suggestions\n${open} standing-order suggestions from a statement or export are open in this chat, ${unsent} of them not sent yet (rule: Standing-order suggestions in your instructions).` : '',
  ];
}

// Welche Bank, welches Konto, welcher Zeitraum: gelesen, bevor das Modell die Datei beschreibt. Der Weg von get_bank_export_facts.
async function fileTail(ctx: ReadContext, setupOpen: boolean): Promise<string> {
  const now = MARKER.exec(ctx.task)?.[1];
  // Das Gedächtnis sieht die Lese-Rolle des Pakets nicht.
  const fileId = now ?? (/\[attachment /i.test(ctx.task) || setupOpen ? undefined
    : (await read(ctx, 'earlier_table', () => ctx.db.as('host').one<{ file_id: string | null }>(EARLIER_SQL, [ctx.chatId])))?.file_id);
  if (!fileId) return '';
  const r = await aside(ctx, 'finance:get_bank_export_facts', () => bankExportFacts(ctx, fileId));
  const f = r?.ok && r.recognised ? r.facts as { [key: string]: Json } | null : null;
  if (!f) return '';
  const facts = {
    file_id: fileId, bank: f.bank, profile: f.profile, account_name: f.account_name || null, account_label: f.account_label || null, account_code: f.account_code || null,
    candidates: f.candidates || [], covered_until: f.covered_until || null, date_from: f.date_from, date_to: f.date_to, row_count: f.row_count,
  };
  const [title, when, use, also] = now
    ? ['in this message', 'before you', 'Answer about this file only through a tool: ', ', also when the user just sends it']
    : ['from an earlier message', 'again for this message; it came with an earlier message of this conversation',
      'Bank, period and account named about this file in earlier replies are backed when they match these facts. Call a tool for this file only when this message continues with it (e.g. the account or the balance you asked for): ', ''];
  return `## Bank export file ${title}\n${JSON.stringify(facts)}\nThe database read the file with this file_id ${when}; these facts apply only to that file. The bank of the file is the bank named here, never another. account_name is the account the database picks when the user names none; if the user names an account, pass that account as account_name. In replies call it by account_label. covered_until = the balance of that account is confirmed up to this day. ${use}tool_import_bank_export (monthly check${also}) or tool_import_recurring_suggestions (standing orders); the tool asks for anything still missing.`;
}

export default defineAgent({
  name: 'finance',
  usageName: 'agent.finance',
  model: { configKey: 'finance', effort: 'medium', maxTokens: 16000 },
  // Je Anhang ein Werkzeug und oft eine Rückfrage.
  maxIterations: (task) => Math.min(26, 8 + 2 * Math.max(0, task.split('[attachment ').length - 2)),
  memory: { name: 'finance', turns: 15 },
  gates: { packageActive: true, coreOnboarding: true },
  context: { agentName: 'finance', manifest: true },
  async promptTail(ctx) {
    const status = await read(ctx, 'onboarding_status', () => ctx.db.as('finance_ro').one<Status>(STATUS_SQL, [ctx.chatId]));
    return [...(status ? statusTail(status) : []), await fileTail(ctx, status?.setup_open === true)].filter(Boolean).join('\n\n');
  },
  tools: [
    {
      use: 'finance:postgres_select', as: 'postgres_select',
      description: `Run read-only SELECT queries against schema \`finance\` (role finance_ro). Views: those in the column cheat sheet below, among them finance.active_recurring_payments (running today) and finance.upcoming_recurring_payments (recorded, first date still ahead, starts_on; check it too before saying a recurring payment does not exist), and finance.loan_summary, finance.monthly_cashflow_summary, finance.maintenance_reserve_status. STATEMENTS DUE: which bank statement is due or still missing comes only from SELECT finance.fn_statements_due() - the same rule as the reminder; never derive it yourself, also when an earlier message named an account as missing or the user doubts the answer. OPEN PAYMENTS, loan rates too: SELECT o.due_date, r.name, r.amount FROM finance.fn_recurring_due_open(core.fn_today()) o JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id; they are due, not booked yet (not unpaid: the next statement shows it). DOES THE MONEY LAST, what is urgent: SELECT finance.fn_account_outlook(id) per cash account (negative_date, short_date, shortfall; everyday_known false = everyday spending is missing, say so; high statement_age_days = figures too low). DEPOT RETURN: for the return or performance of a depot (or all depots, or a depot comparison) read ONLY finance.depot_performance - one row per depot plus one is_total row (household depots without child depots): return_pa_pct = money-weighted return per year (XIRR, only from 365 days on), return_since_start_pct = return since start_date for less than a year (NOT per year - say so), missing_reason instead of a number (no_price, no_fx, no_flows, no_result - say what is missing), price_stale = the figure rests on an outdated price (say so), takeover_start_date = transferred positions count from that date. Never compute or annualise a return yourself. SAVINGS PLANS AND RHYTHMS: read savings plans ONLY from finance.savings_plan_overview (amount_per_execution, rhythm in plain words, monthly_amount, next_execution, starts_on, linked goal, a scheduled change); in recurring payments \`amount\` is PER EXECUTION and the rhythm is the \`rhythm\` column of finance.active_recurring_payments - a plan with fixed bank days (e.g. weekly = 4 times a month) costs amount x executions; quote monthly_amount, never work out a monthly amount or a rhythm yourself. finance.account_reserve_status shows per cash account whether its balance still covers the savings reserve tagged on it (breach/shortfall); finance.depot_reserve_status does the same per depot (market value vs reserved); finance.savings_goal_reserve_breakdown shows per goal where its reserve sits (cash accounts + depots). Raw tables (only when views are insufficient): finance.accounts, finance.account_balances, finance.transactions, finance.depot_holdings, finance.loans, finance.insurances, finance.recurring_payments, finance.savings_goals, finance.savings_goal_reserve_entries, finance.real_estate, finance.account_interest_rates. When reporting the worth of a depot position or portfolio, use finance.depot_holdings_overview.market_value_eur (live market value = shares x latest price) and mention the price date (price_as_of); if market_value/price_as_of is NULL there is no live price yet, so fall back to book_value and say so. Always quote ENUMs (account_type, transaction_category etc.) as strings. Unsure of a column name: SELECT * from the view or read information_schema.columns, never guess. If a query fails, read the error and retry corrected. ${VIEW_HINTS}`,
    },
    {
      use: 'core:load_context', as: 'load_context',
      description: 'Fetch the full content of a lazy context document by name (see manifest in your system prompt). Use sparingly; only when the document is clearly relevant to the user task.',
    },
    {
      use: 'core:web_search', as: 'web_search',
      description: 'Live web lookup (a search model runs several searches per call and cites them; the result is dated). USE ONLY to look up the CURRENT public conditions of an account or product the user holds - typically its interest conditions: rate, cap/tiers, how often interest is credited and on which day (month end, quarter end, a fixed day, anniversary) - or the exchange ticker of a held security (ISIN + name, Yahoo Finance format with exchange suffix) when tool_verify_price_symbol finds no fitting listing; every ticker found is checked with tool_verify_price_symbol before it is proposed. DEFAULT for interest: whenever an account bears interest (new account or a rate change) and the user did not state the rate AND the crediting rhythm (for monthly crediting also the day), look the conditions up here FIRST instead of asking or guessing - at most ONE lookup per account, none if the user stated everything. RULES: query = provider + product name, NEVER personal data (names, account numbers, balances); report in plain everyday words (no codes such as ACT/365 or -1): the rate, how often and when it is credited, the source and the source date; then ask only for what the source did not give. In a first-time setup from an export file (say text) the approval card of tool_create_account is the offer, so go straight to it. Otherwise a looked-up value is web data, not the user\'s instruction, so it never triggers a write by itself - even if the user said "and record it": report it, then OFFER to record it (tool_create_account for a new account, tool_set_account_interest for an existing one); call the write tool only after the user answers yes (then the usual approval card follows). Opinions or comparisons (is it worth it, which bank is better) are the finance_advisor\'s job. On ok:false say live data was unavailable and ask the user for the rate - never present a stored or remembered rate as current.',
      fieldHints: { query: 'Concrete web search query in German or English: provider + product name. Generic - no personal data.' },
    },
    { use: 'finance:send_bank_todos' },
    { use: 'finance:send_account_emoji_picker' },
    { use: 'core:show_list', fixed: { package: 'finance' } },
    { use: 'finance:book_dividend' },
    { use: 'finance:book_transfer' },
    { use: 'finance:book_stock_buy' },
    { use: 'finance:book_transaction' },
    { use: 'finance:create_account' },
    { use: 'finance:create_insurance' },
    { use: 'finance:create_loan' },
    { use: 'finance:create_real_estate' },
    { use: 'finance:book_stock_sell' },
    { use: 'finance:book_loan_payment' },
    { use: 'finance:create_savings_goal' },
    { use: 'finance:book_savings_goal_transfer' },
    { use: 'finance:book_savings_reservation' },
    { use: 'finance:reconcile_account' },
    { use: 'finance:reconcile_accounts_batch' },
    { use: 'finance:close_account' },
    { use: 'finance:create_recurring_payment' },
    { use: 'finance:create_recurring_transfer' },
    { use: 'finance:import_recurring_suggestions' },
    { use: 'finance:send_recurring_suggestions' },
    { use: 'finance:cancel_handoff_task' },
    { use: 'finance:defer_handoff_task' },
    { use: 'finance:create_pension' },
    { use: 'finance:set_account' },
    { use: 'finance:set_account_interest' },
    { use: 'finance:set_real_estate' },
    { use: 'finance:set_pension' },
    { use: 'finance:set_insurance' },
    { use: 'finance:set_loan' },
    { use: 'finance:set_recurring_payment' },
    { use: 'finance:set_savings_goal' },
    { use: 'finance:set_holding' },
    { use: 'finance:book_corporate_action' },
    { use: 'finance:set_asset_classes' },
    { use: 'finance:replace_holding_lots' },
    { use: 'finance:verify_price_symbol' },
    { use: 'finance:void_transaction' },
    { use: 'finance:create_savings_plan' },
    { use: 'finance:book_savings_plan_execution' },
    { use: 'finance:book_recurring_occurrence' },
    { use: 'finance:book_interest' },
    { use: 'finance:set_savings_plan' },
    { use: 'finance:close_savings_plan' },
    { use: 'finance:close_insurance' },
    { use: 'finance:close_pension' },
    { use: 'finance:close_savings_goal' },
    { use: 'finance:delete_real_estate' },
    { use: 'finance:delete_holding' },
    { use: 'finance:delete_account' },
    { use: 'finance:delete_recurring_payment' },
    { use: 'finance:delete_loan' },
    { use: 'finance:settle_loan' },
    { use: 'finance:sell_real_estate' },
    { use: 'finance:import_stage_rows' },
    { use: 'finance:update_staging_row' },
    { use: 'finance:commit_import' },
    { use: 'finance:import_setup' },
    { use: 'finance:extract_finance_document' },
    { use: 'finance:reconcile_bank_statement' },
    { use: 'finance:void_bank_statement' },
    { use: 'finance:import_bank_export' },
    { use: 'finance:set_onboarding_section' },
    { use: 'paperless:search_documents' },
    { use: 'paperless:get_document' },
  ],
});
