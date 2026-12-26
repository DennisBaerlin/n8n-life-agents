// Tägliche Fristen-Erinnerung im Ereignisfall: je Empfänger eine Nachricht in seiner Sprache, Knöpfe für die dringlichste Aufgabe.
// Zwilling von packages/estate/build/workflows/cron.remind_case_tasks.ps1.
import { defineCron, KernError } from '../../../../provisioning/kern/src/types.ts';
import type { CronContext } from '../../../../provisioning/kern/src/types.ts';
import { noteProactiveTurn } from '../../../core/kern/lib/proactive_note.ts';

const TITLE = 'estate.dialog.case_tasks_title';
const KEYS = [TITLE, 'estate.dialog.case_task_overdue', 'estate.dialog.case_task_due', 'estate.dialog.case_tasks_more',
  'estate.dialog.btn_done', 'estate.dialog.btn_not_applicable', 'estate.dialog.subject_fallback'];
const MARK: Record<string, string> = { critical: '‼️', recommended: '•', optional: '·' };

// Rückgabe von estate.fn_case_tasks_claim: dringendste Aufgabe zuerst, chat_id leer = Chat des Owners.
type Task = { id: number; title: string; title_key: string | null; title_suffix: string | null; subject: string | null; due_date: string; overdue: boolean; hardness: string };
interface Due { chat_id: string; ids: number[]; tasks: Task[] }

async function send(ctx: CronContext, { chat_id, tasks }: Due): Promise<void> {
  const r = await ctx.texts({ chatId: chat_id, keys: KEYS, doc: tasks });
  const title = (t: Task): string => (t.title_key && r.has(t.title_key) ? r.text(t.title_key) + (t.title_suffix ? ` — ${t.title_suffix}` : '') : t.title);
  const lines = tasks.map((t) => {
    const when = r.fill(t.overdue ? 'estate.dialog.case_task_overdue' : 'estate.dialog.case_task_due', { date: { kind: 'date', value: t.due_date } });
    return `${MARK[t.hardness] ?? '•'} ${title(t)} (${t.subject || r.text('estate.dialog.subject_fallback')}) — ${when}`;
  });
  const foot = tasks.length > 1 ? `\n\n${r.text('estate.dialog.case_tasks_more')}` : '';
  // Zwei Reihen: Nebeneinander kürzt Telegram die langen Knopf-Texte.
  await ctx.tg.sendText(chat_id || ctx.ownerChatId, `${r.fill(TITLE, { count: tasks.length })}\n${lines.join('\n')}${foot}`, { buttons: [
    [{ text: r.text('estate.dialog.btn_done'), data: `est:done:${tasks[0]!.id}` }],
    [{ text: r.text('estate.dialog.btn_not_applicable'), data: `est:skip:${tasks[0]!.id}` }],
  ] });
}

export default defineCron({
  scheduleKey: 'remind_case_tasks',
  enableKey: 'remind_case_tasks',
  timeoutS: 120,
  async run(ctx) {
    // Reserviert nur: Endet der Lauf dazwischen, kommen die Aufgaben beim nächsten Mal wieder.
    const due = (await ctx.db.as('estate_rw').one<{ due: Due[] }>("SELECT estate.fn_case_tasks_claim(INTERVAL '30 minutes') AS due"))?.due ?? [];
    // Scheitert ein Merker, läuft die Reservierung aus; den Fehler protokolliert der Datenbank-Zugang.
    const latch = (call: string, ids: number[]) => ctx.db.as('host').many(`SELECT ${call} FROM unnest($1::text[]) AS id`, [ids]).catch(() => {});
    let failure: unknown = null;
    let tasks = 0;
    for (const one of due) {
      try {
        await send(ctx, one);
      } catch (err) {
        failure ??= err;
        await latch("core.fn_notify_resolve('estate', 'case_task:' || id)", one.ids);
        continue;
      }
      tasks += one.ids.length;
      // Ein halber Tag weniger als drei: Am dritten Tag kommt die Aufgabe auch dann wieder, wenn der Lauf etwas früher startet.
      await latch("core.fn_notify_commit('estate', 'case_task:' || id, INTERVAL '2 days 12 hours')", one.ids);
      await noteProactiveTurn(ctx, { chatId: one.chat_id || ctx.ownerChatId, agent: 'agent.estate_advisor', msg: [{ kind: 'tpl', value: TITLE, params: { count: one.tasks.length } }] });
    }
    if (failure) {
      throw new KernError('telegram', 'case_reminder_unsent', { cause: failure,
        message: 'The case deadline reminder could not be sent. Its tasks are released and come again on the next run.' });
    }
    return { tasks, sent: tasks > 0 };
  },
});
