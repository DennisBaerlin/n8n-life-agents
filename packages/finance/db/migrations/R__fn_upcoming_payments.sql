-- ============================================================
-- fn_upcoming_payments (READ, STABLE) -- offene Dauerauftrags-Vorkommen eines Zeitraums mit ihrem Buchungsbetrag
--   Die eine Quelle fuer „was geht wann von welchem Konto ab / auf welches Konto ein“: Kontovorschau
--   (finance.fn_account_outlook) und Mini-App-Bildschirm „Konten“ (ueber finance.fn_account_planned_flows).
--   Vorkommen = finance.fn_recurring_due_open(p_from, p_until) (Status, Gueltigkeit, gebucht/uebersprungen); p_from wird
--   nie auf heute hochgesetzt (die Vorschau startet am Tag nach dem bestaetigten Stand).
--   amount         = Betrag, den die Buchung nehmen wuerde, signiert aus Sicht von account_id (Quelle).
--   Kreditraten    = der Reihe nach gerechnet: Jede offene Rate mindert die Restschuld, auf die die naechste Zins traegt; die letzte ist
--                    der Rest samt Zins, danach kommt keine mehr. Offene Raten vor p_from zaehlen mit, solange sie noch buchbar sind
--                    (Scheduler-Fenster, nicht im bestaetigten Stand)
--                    oder nach einer Rueckgabe offen gehalten werden (fn_recurring_kept_open). Gerechnet wie bei der Buchung (fn_loan_allocate).
--   planned_amount = recurring_payments.amount roh (die Ziel-Seite eines Uebertrags rechnet abs() davon).
--   RUECKGABE: (recurring_payment_id, due_date, account_id, target_account_id, amount, planned_amount)
--   Tests: tests/db/finance/test_fn_upcoming_payments.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_upcoming_payments(p_from date, p_until date)
RETURNS TABLE(recurring_payment_id int, due_date date, account_id int, target_account_id int, amount numeric,
              planned_amount numeric)
LANGUAGE sql STABLE AS $$
    WITH chain AS MATERIALIZED (   -- von den Krediten aus: ohne Kredit kostet der Zweig nichts
        SELECT l.id AS loan_id, finance.fn_recurring_lineage(l.recurring_payment_id) AS rp_id, b.balance < 0 AS owes
          FROM finance.loans l
          JOIN finance.account_balances b ON b.account_id = l.loan_account_id
         WHERE l.recurring_payment_id IS NOT NULL
    ), due AS MATERIALIZED (
        SELECT c.loan_id, c.rp_id, o.due_date, abs(r.amount) AS amount, row_number() OVER (PARTITION BY c.loan_id ORDER BY o.due_date, r.id) AS n
          FROM chain c
          JOIN finance.recurring_payments r ON r.id = c.rp_id
         CROSS JOIN LATERAL finance.fn_recurring_due_open(LEAST(p_from, core.fn_today() - 90), p_until) o
         WHERE c.owes AND o.recurring_payment_id = c.rp_id
           AND (o.due_date >= p_from OR finance.fn_reconciled_reason(r.account_id, o.due_date) IS NULL
                OR finance.fn_recurring_kept_open(c.rp_id, o.due_date, core.fn_today()))
    ), paid AS MATERIALIZED (
        SELECT q.loan_id, a.add_no AS n, a.amount AS pay
          FROM (SELECT d.loan_id, jsonb_agg(jsonb_build_object('due_date', d.due_date, 'recurring_payment_id', d.rp_id, 'amount', d.amount, 'cap', true) ORDER BY d.n) AS adds
                  FROM due d GROUP BY d.loan_id) q
         CROSS JOIN LATERAL finance.fn_loan_allocate(q.loan_id, q.adds) a
         WHERE a.add_no IS NOT NULL AND a.amount > 0
    )
    SELECT o.recurring_payment_id, o.due_date, r.account_id, r.target_account_id, COALESCE(-x.pay, r.amount), r.amount
      FROM finance.fn_recurring_due_open(p_from, p_until) o
      JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
      LEFT JOIN (SELECT d.rp_id, d.due_date, w.pay FROM due d JOIN paid w ON w.loan_id = d.loan_id AND w.n = d.n) x
             ON x.rp_id = o.recurring_payment_id AND x.due_date = o.due_date
     WHERE x.pay IS NOT NULL OR NOT EXISTS (SELECT 1 FROM chain c WHERE c.rp_id = r.id);   -- nach der letzten Rate kommt keine mehr
$$;
