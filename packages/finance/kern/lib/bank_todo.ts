// Bank-Zettel (was der Nutzer selbst bei der Bank einstellt) und was die beiden Bank-Erinnerungen teilen. Zwilling von Get-BankTodoMessageJs in
// packages/finance/build/workflows/cron.remind_bank_todo.ps1.
import type { CronContext, InlineButton, Json, Renderer } from '../../../../provisioning/kern/src/types.ts';

export const BankTodoTextKeys = ['finance.bank_todo.intro', 'finance.bank_todo.intro_generic', 'finance.bank_todo.nudge', 'finance.bank_todo.nudge_generic',
  'finance.bank_todo.howto', 'finance.bank_todo.btn_done', 'finance.bank_todo.btn_done_generic', 'core.reminders.btn_off'];

// Eine Nachricht je Bank und Inhaber, aus finance.fn_bank_todo_groups oder _claim.
export type BankGroup = { bank: string | null; holder_name: string | null; nudge?: boolean; items: { line: Json }[]; first_id: number; max_id: number };

export function bankTodoMessage(r: Renderer, g: BankGroup, isOwner: boolean): { text: string; done: InlineButton } {
  const generic = g.bank ? '' : '_generic';
  const bank = g.bank ?? '';
  const head = r.fill(`finance.bank_todo.${g.nudge ? 'nudge' : 'intro'}${generic}`, { bank, holder: isOwner && g.holder_name ? ` (${g.holder_name})` : '' });
  return {
    text: [head, '', ...g.items.map((it, i) => `${i + 1}. ${r.msg(it.line)}`), '', r.text('finance.bank_todo.howto')].join('\n'),
    done: { text: r.fill(`finance.bank_todo.btn_done${generic}`, { bank }), data: `btodo:${g.first_id}:${g.max_id}` },
  };
}

// Owner und Mitglieder haben je einen eigenen Schalter; wer konkret etwas bekommt, entscheidet der Claim.
export async function anySwitchOn(ctx: CronContext, key: string): Promise<boolean> {
  const { on } = (await ctx.db.as('finance_rw').one<{ on: boolean }>(
    `SELECT COALESCE('true' IN (core.fn_config_get('finance', 'cron_enable', $1), core.fn_config_get('finance', 'cron_enable', $1 || '_person')), false) AS "on"`, [key]))!;
  return on;
}

export type Recipient = { recipient: string; chat_id: string | null };
export function addressOf(ctx: CronContext, m: Recipient, key: string): { chatId: string; isOwner: boolean; off(r: Renderer): InlineButton } {
  const isOwner = m.recipient === 'owner';
  return { chatId: isOwner ? ctx.ownerChatId : String(m.chat_id), isOwner,
    off: (r) => ({ text: r.text('core.reminders.btn_off'), data: isOwner ? `cron_off:${key}` : `rem:off:${key}_person` }) };
}
