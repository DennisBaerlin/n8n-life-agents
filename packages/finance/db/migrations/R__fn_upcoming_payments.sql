-- ============================================================
-- fn_upcoming_payments (READ, STABLE) -- offene Dauerauftrags-Vorkommen eines Zeitraums mit ihrem Buchungsbetrag
--   Die eine Quelle fuer „was geht wann von welchem Konto ab / auf welches Konto ein“: Kontovorschau
--   (finance.fn_account_outlook) und Mini-App-Bildschirm „Konten“ (ueber finance.fn_account_planned_flows).
--   Vorkommen = finance.fn_recurring_due_open(p_from, p_until) (Status, Gueltigkeit, gebucht/uebersprungen); p_from wird
--   nie auf heute hochgesetzt (die Vorschau startet am Tag nach dem bestaetigten Stand).
--   amount         = Betrag, den die Buchung nehmen wuerde, signiert aus Sicht von account_id (Quelle).
--   Kreditraten    = der Reihe nach gerechnet: Jede offene Rate mindert die Restschuld, auf die die naechste Zins traegt; die letzte ist
--                    der Rest samt Zins, danach kommt keine mehr. Offene Raten vor p_from zaehlen mit, solange sie noch buchbar sind
--                    (Scheduler-Fenster, nicht im bestaetigten Stand). Zins je Rate wie bei der Buchung (fn_loan_interest_due).
--   planned_amount = recurring_payments.amount roh (die Ziel-Seite eines Uebertrags rechnet abs() davon).
--   RUECKGABE: (recurring_payment_id, due_date, account_id, target_account_id, amount, planned_amount)
--   Tests: tests/db/finance/test_fn_upcoming_payments.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_upcoming_payments(p_from date, p_until date)
RETURNS TABLE(recurring_payment_id int, due_date date, account_id int, target_account_id int, amount numeric,
              planned_amount numeric)
LANGUAGE sql STABLE AS $$
    WITH RECURSIVE chain AS MATERIALIZED (   -- von den Krediten aus: ohne Kredit kostet der Zweig nichts
        SELECT l.id AS loan_id, finance.fn_recurring_lineage(l.recurring_payment_id) AS rp_id, GREATEST(-b.balance, 0) AS debt, l.interest_rate
          FROM finance.loans l
          JOIN finance.account_balances b ON b.account_id = l.loan_account_id
         WHERE l.recurring_payment_id IS NOT NULL
    ), due AS (
        SELECT c.*, o.due_date, r.account_id, r.target_account_id, r.amount, finance.fn_loan_period_months(r.id) AS months,
               row_number() OVER (PARTITION BY c.loan_id ORDER BY o.due_date, r.id) AS n
          FROM chain c
          JOIN finance.recurring_payments r ON r.id = c.rp_id
         CROSS JOIN LATERAL finance.fn_recurring_due_open(LEAST(p_from, core.fn_today() - 90), p_until) o
         WHERE o.recurring_payment_id = c.rp_id
           AND (o.due_date >= p_from OR finance.fn_reconciled_reason(r.account_id, o.due_date) IS NULL)
    ), rate AS MATERIALIZED (
        -- Zins einer Rate = Monatszins auf den mitlaufenden Rest + was am heutigen Rest davon abweicht (Sondertilgung nach dem Termin)
        SELECT d.*, finance.fn_loan_interest_due(d.loan_id, d.due_date, d.months)
                    - finance.fn_loan_monthly_interest(d.debt, d.interest_rate, d.months) AS shift
          FROM due d
    ), walk AS (
        SELECT r.loan_id, r.n, r.debt AS rest, x.pay, x.interest
          FROM rate r
         CROSS JOIN LATERAL (SELECT GREATEST(0, finance.fn_loan_monthly_interest(r.debt, r.interest_rate, r.months) + r.shift) AS interest) i
         CROSS JOIN LATERAL (SELECT LEAST(abs(r.amount), r.debt + i.interest) AS pay, i.interest) x
         WHERE r.n = 1 AND r.debt > 0
        UNION ALL
        SELECT r.loan_id, r.n, v.rest, x.pay, x.interest
          FROM walk w
          JOIN rate r ON r.loan_id = w.loan_id AND r.n = w.n + 1
         CROSS JOIN LATERAL (SELECT w.rest - (w.pay - w.interest) AS rest) v
         CROSS JOIN LATERAL (SELECT GREATEST(0, finance.fn_loan_monthly_interest(v.rest, r.interest_rate, r.months) + r.shift) AS interest) i
         CROSS JOIN LATERAL (SELECT LEAST(abs(r.amount), v.rest + i.interest) AS pay, i.interest) x
         WHERE v.rest > 0
    )
    SELECT o.recurring_payment_id, o.due_date, r.account_id, r.target_account_id, COALESCE(-x.pay, r.amount), r.amount
      FROM finance.fn_recurring_due_open(p_from, p_until) o
      JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
      LEFT JOIN (SELECT d.rp_id, d.due_date, w.pay FROM rate d JOIN walk w ON w.loan_id = d.loan_id AND w.n = d.n) x
             ON x.rp_id = o.recurring_payment_id AND x.due_date = o.due_date
     WHERE x.pay IS NOT NULL OR NOT EXISTS (SELECT 1 FROM chain c WHERE c.rp_id = r.id);   -- nach der letzten Rate kommt keine mehr
$$;
