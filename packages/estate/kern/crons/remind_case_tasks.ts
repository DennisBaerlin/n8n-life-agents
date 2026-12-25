// Tägliche Fristen-Erinnerung im Ereignisfall: eine Nachricht an den Owner, Knöpfe für die dringlichste Aufgabe.
// Zwilling von packages/estate/build/workflows/cron.remind_case_tasks.ps1.
import { defineCron, FORMAT_KEYS, type UiTexts } from '../../../../provisioning/kern/src/types.ts';

const KEYS = ['estate.dialog.case_tasks_title', 'estate.dialog.case_task_overdue', 'estate.dialog.case_task_due', 'estate.dialog.case_tasks_more',
  'estate.dialog.btn_done', 'estate.dialog.btn_not_applicable', 'estate.dialog.subject_fallback', ...FORMAT_KEYS];
const MARK: Record<string, string> = { critical: '‼️', recommended: '•', optional: '·' };

interface Task { id: number; title: string; title_key: string | null; title_suffix: string | null; subject: string | null; due_date: string; overdue: boolean; hardness: string }

// Merker und Texte in einer Anweisung: Scheitert das Laden der Texte, ist auch nichts als erinnert vermerkt.
const DUE = `WITH due AS (
  SELECT ct.id, ct.title, ct.due_date, ct.hardness, hp.full_name AS subject, tp->>'title_key' AS title_key, tp->>'title_suffix' AS title_suffix
    FROM estate.fn_case_tasks_due() ct
    LEFT JOIN LATERAL (SELECT full_name FROM core.fn_household_persons() WHERE person_id = ct.subject_person_id) hp ON true
    LEFT JOIN LATERAL estate.fn_case_task_title_parts(ct.id) tp ON true
), latched AS MATERIALIZED (
  SELECT d.*, core.fn_should_notify('estate', 'case_task:' || d.id, INTERVAL '3 days') AS notify FROM due d
), agg AS (
  SELECT COALESCE(jsonb_agg(jsonb_build_object('id', l.id, 'title', l.title, 'title_key', l.title_key, 'title_suffix', l.title_suffix,
           'subject', l.subject, 'due_date', l.due_date, 'overdue', l.due_date < CURRENT_DATE, 'hardness', l.hardness)
           ORDER BY (l.hardness = 'critical') DESC, l.due_date) FILTER (WHERE l.notify), '[]'::jsonb) AS tasks FROM latched l
)
SELECT a.tasks, core.fn_ui_texts_for(jsonb_build_object('keys', to_jsonb($1::text[]), 'doc', a.tasks)) AS ui FROM agg a`;

export default defineCron({
  scheduleKey: 'remind_case_tasks',
  enableKey: 'remind_case_tasks',
  timeoutS: 120,
  async run(ctx) {
    const row = await ctx.db.as('estate_rw').one<{ tasks: Task[]; ui: UiTexts }>(DUE, [KEYS]);
    const tasks = row?.tasks ?? [];
    const first = tasks[0];
    if (!row || !first) return { tasks: 0, sent: false };

    const r = ctx.renderer(row.ui);
    const title = (t: Task): string => (t.title_key && r.has(t.title_key) ? r.text(t.title_key) + (t.title_suffix ? ` — ${t.title_suffix}` : '') : t.title);
    const lines = tasks.map((t) => {
      const when = r.fill(t.overdue ? 'estate.dialog.case_task_overdue' : 'estate.dialog.case_task_due', { date: { kind: 'date', value: t.due_date } });
      return `${MARK[t.hardness] ?? '•'} ${title(t)} (${t.subject || r.text('estate.dialog.subject_fallback')}) — ${when}`;
    });
    const head = r.fill('estate.dialog.case_tasks_title', { count: tasks.length });
    const foot = tasks.length > 1 ? `\n\n${r.text('estate.dialog.case_tasks_more')}` : '';
    // Zwei Reihen: Nebeneinander kürzt Telegram die langen Knopf-Texte.
    await ctx.tg.sendText(ctx.ownerChatId, `${head}\n${lines.join('\n')}${foot}`, { buttons: [
      [{ text: r.text('estate.dialog.btn_done'), data: `est:done:${first.id}` }],
      [{ text: r.text('estate.dialog.btn_not_applicable'), data: `est:skip:${first.id}` }],
    ] });
    return { tasks: tasks.length, sent: true };
  },
});
