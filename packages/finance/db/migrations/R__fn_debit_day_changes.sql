-- ============================================================
-- fn_debit_day_changes (READ, STABLE) -- faellige Fragen "Soll ich mir den neuen Abbuchungstag merken?"
--   Auswahl der Ketten wie finance.fn_price_increases (Konsum, Ausgabe, kein Zielkonto, Kopf aktiv ohne vergangenes Ende).
--   Belege (fn_debit_day_evidence), je Kette die letzten zwei per Kontoauszug gebuchten Termine:
--     * Monats-Rhythmus (auch alle n Monate) ohne feste Monatstage, der Plantag beider Glieder ist der des Kopfs (sonst ist der Plan seither geaendert);
--     * beide Buchungen im Kalendermonat ihres Termins und mehr als debit_day_tolerance_days Tage daneben;
--     * gleicher Monatstag 1 bis 28, sonst beide am Monatsletzten (-1). Der 29. und 30. fehlen im Februar, dazu wird nicht gefragt;
--     * es kommt noch ein Termin.
--   Juengster belegter Termin aelter als spending_price_max_age_days -> nicht fragen (nachgereichter alter Auszug), auch nicht noch einmal. Eine schon
--   gestellte Frage verfaellt dadurch nicht, wie beim Preis.
--   Merker finance.debit_day_notices (Wurzel der Kette + neuer Tag): kept sperrt diesen Tag fuer immer. taken sperrt nur dieselben Belege: Wer den Tag
--   danach zurueckstellt, wird erst nach einer neuen Abbuchung wieder gefragt. asked kommt wie beim Preis nach spending_price_reask_days wieder,
--   hoechstens spending_price_max_asks Mal.
--   Empfaenger = Inhaber des Kontos; Haushalts- und Kinderkonto -> Owner.
--   Eingabe p: {} (reserviert; Stichtag ist heute).
--   Rueckgabe {ok:true, items:[{root_id, head_id, account_id, account (fn_card_account), account_label, currency, name, amount (Betrag des Kopfs, positiv), old_day,
--   new_day (-1 = Monatsletzter), first_on, last_on (die zwei Buchungstage), due_date (juengster Termin der Belege), recipient_person_id}]} nach root_id.
--   Familie: fn_debit_day_evidence() (READ) = die Belege ohne Merker.
--   Familie: fn_debit_day_open(notice_id) (READ) = die Frage ist unbeantwortet und ihre Belege gelten noch (ein Storno macht sie hinfaellig).
--   Tests: tests/db/finance/test_fn_debit_day_changes.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_debit_day_evidence()
RETURNS TABLE(root_id int, head_id int, old_day int, new_day int, first_on date, last_on date, due_date date)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_today date := core.fn_today();
    v_tol   int  := core.fn_config_require('finance', 'finance', 'debit_day_tolerance_days')::int;
BEGIN
    RETURN QUERY
    WITH heads AS (
        SELECT DISTINCT COALESCE(finance.fn_recurring_lineage_head(c.id), c.id) AS head
          FROM finance.recurring_cashflow_classified c
         WHERE c.cashflow_class = 'consumption' AND c.target_account_id IS NULL AND c.amount < 0
    ), members AS (
        -- Plantag in einer Schreibweise: 31 und -1 sind beide der Monatsletzte
        SELECT h.id AS head, m.id AS member, m.predecessor_id, pd.day,
               m.schedule_unit = 'month' AND m.schedule_days_of_month IS NULL AS monthly
          FROM heads x
          JOIN finance.recurring_payments h ON h.id = x.head AND h.status = 'active' AND (h.valid_to IS NULL OR h.valid_to > v_today)
         CROSS JOIN LATERAL finance.fn_recurring_lineage(h.id) l(id)
          JOIN finance.recurring_payments m ON m.id = l.id
         CROSS JOIN LATERAL (SELECT COALESCE(m.schedule_day_of_month, extract(day FROM m.first_payment_date))::int AS d) raw
         CROSS JOIN LATERAL (SELECT CASE raw.d WHEN 31 THEN -1 ELSE raw.d END AS day) pd
    ), terms AS (
        SELECT DISTINCT ON (mb.head, t.recurring_due_date) mb.head, mb.day, mb.monthly, t.recurring_due_date AS due, t.transaction_date AS paid
          FROM members mb
          JOIN finance.transactions t ON t.recurring_payment_id = mb.member
         WHERE t.bank_statement_id IS NOT NULL AND t.recurring_due_date IS NOT NULL
         ORDER BY mb.head, t.recurring_due_date, t.id DESC
    ), last_two AS (
        SELECT x.head, count(*) AS n, min(x.paid) AS p1, max(x.paid) AS p2, max(x.due) AS due,
               bool_and(x.monthly AND x.day = hd.day AND hd.monthly AND abs(x.paid - x.due) > v_tol
                        AND date_trunc('month', x.paid) = date_trunc('month', x.due)) AS fits, min(hd.day) AS plan_day
          FROM (SELECT tm.*, row_number() OVER (PARTITION BY tm.head ORDER BY tm.due DESC) AS rn FROM terms tm) x
          JOIN members hd ON hd.head = x.head AND hd.member = x.head
         WHERE x.rn <= 2
         GROUP BY x.head
    ), moved AS (
        SELECT lt.*, CASE WHEN extract(day FROM lt.p1) = extract(day FROM lt.p2) AND extract(day FROM lt.p1) <= 28 THEN extract(day FROM lt.p1)::int
                          WHEN extract(day FROM lt.p1 + 1) = 1 AND extract(day FROM lt.p2 + 1) = 1 THEN -1 END AS day
          FROM last_two lt WHERE lt.n = 2 AND lt.fits
    )
    SELECT (SELECT min(mb.member) FROM members mb WHERE mb.head = mv.head AND mb.predecessor_id IS NULL), mv.head, mv.plan_day, mv.day, mv.p1, mv.p2, mv.due
      FROM moved mv
     WHERE mv.day IS NOT NULL AND mv.day <> mv.plan_day AND finance.fn_recurring_next_due(mv.head, v_today) IS NOT NULL
       AND NOT finance.fn_card_payment_marked(mv.head);   -- ihr Tag ist der der Kreditkartenabrechnung
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_debit_day_evidence() FROM public;

CREATE OR REPLACE FUNCTION finance.fn_debit_day_open(p_notice_id int)
RETURNS boolean
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT EXISTS (SELECT 1 FROM finance.debit_day_notices n JOIN finance.fn_debit_day_evidence() e ON e.root_id = n.root_id AND e.new_day = n.new_day
                    WHERE n.id = p_notice_id AND n.status = 'asked');
$$;
REVOKE ALL ON FUNCTION finance.fn_debit_day_open(int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_debit_day_changes(p jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_reask int  := core.fn_config_require('finance', 'finance', 'spending_price_reask_days')::int;
    v_asks  int  := core.fn_config_require('finance', 'finance', 'spending_price_max_asks')::int;
    v_age   int  := core.fn_config_require('finance', 'finance', 'spending_price_max_age_days')::int;
    v_owner text := (SELECT hp.person_id FROM core.fn_household_persons() hp WHERE hp.role = 'owner' LIMIT 1);
BEGIN
    RETURN jsonb_build_object('ok', true, 'items', COALESCE((
        SELECT jsonb_agg(jsonb_build_object(
                   'root_id', e.root_id, 'head_id', e.head_id, 'account_id', a.id, 'account', finance.fn_card_account(a.id),
                   'account_label', finance.fn_account_label(a.emoji, a.account_type, a.name), 'currency', a.currency, 'name', r.name, 'amount', abs(r.amount),
                   'old_day', e.old_day, 'new_day', e.new_day, 'first_on', e.first_on, 'last_on', e.last_on, 'due_date', e.due_date,
                   'recipient_person_id', CASE WHEN a.owner_person_id IS NULL
                                                    OR EXISTS (SELECT 1 FROM core.fn_household_persons() hp WHERE hp.person_id = a.owner_person_id AND hp.role = 'child')
                                               THEN v_owner ELSE a.owner_person_id END) ORDER BY e.root_id)
          FROM finance.fn_debit_day_evidence() e
          JOIN finance.recurring_payments r ON r.id = e.head_id
          JOIN finance.accounts a ON a.id = r.account_id
         WHERE e.due_date >= core.fn_today() - v_age
           AND NOT EXISTS (SELECT 1 FROM finance.debit_day_notices n
                            WHERE n.root_id = e.root_id AND n.new_day = e.new_day
                              AND NOT (n.status = 'taken' AND n.due_date < e.due_date)
                              AND NOT (n.status = 'asked' AND n.ask_count < v_asks AND n.asked_at < now() - make_interval(days => v_reask)))), '[]'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_debit_day_changes(jsonb) FROM public;
