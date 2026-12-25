-- ============================================================
-- fn_resolve_loan (READ, STABLE)
--   Loan-Name → IDs + Stammdaten fuer Kreditraten-Buchung.
--   Mehrdeutigkeit wird wie bei Accounts via hit_count gemeldet. monthly_annuity = Rate des heute gueltigen Glieds der
--   Raten-Kette (Spaltenname consumer-stabil).
--   p_active_only: default TRUE -> nur status='active' (book_loan_payment/settle_loan);
--   FALSE -> auch paused/paid_off (delete_loan findet Fehlanlagen, settle/sell geben
--   freundliche {ok:false} bei bereits beendeten Entitaeten statt RAISE).
--   Rueckgabe: TABLE(loan_id, loan_account_id, debit_account_id, monthly_annuity, hit_count, candidates);
--   die Ids nur bei genau einem Treffer. candidates: [{loan_id, name, lender, status, monthly_annuity}] (Schluessel
--   loan_id = id der anderen fn_resolve_*).
-- fn_resolve_open_loan (unten): fuer das Buchen einer Rate. Erst die aktiven, sonst die uebrigen offenen Kredite
--   (fn_loan_is_outstanding, also pausierte); ein getilgter gleichen Namens zaehlt nie mit.
-- ============================================================
-- Alte 1-Arg-Signatur droppen: die neue (TEXT, BOOLEAN DEFAULT TRUE) ist sonst ein zweiter
-- Overload und ein 1-Arg-Aufruf wird mehrdeutig ("function is not unique").
DROP FUNCTION IF EXISTS finance.fn_resolve_loan(text);
-- Ein geaenderter RETURNS TABLE verlangt DROP + CREATE (CREATE OR REPLACE kann den Rueckgabetyp nicht aendern).
DROP FUNCTION IF EXISTS finance.fn_resolve_loan(text, boolean);

CREATE OR REPLACE FUNCTION finance.fn_resolve_loan(
    p_name        text,
    p_active_only boolean DEFAULT TRUE
) RETURNS TABLE (
    loan_id           int,
    loan_account_id   int,
    debit_account_id  int,
    monthly_annuity   numeric,
    hit_count         int,
    candidates        jsonb
) LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_count INT;
    v_cand  JSONB;
    v_exact BOOLEAN;
BEGIN
    FOREACH v_exact IN ARRAY ARRAY[TRUE, FALSE] LOOP
    SELECT
        COUNT(*),
        jsonb_agg(jsonb_build_object(
            'loan_id',         l.id,
            'name',            l.name,
            'lender',          l.lender,
            'status',          l.status,
            'monthly_annuity', (SELECT abs(r.amount) FROM finance.recurring_payments r
                                WHERE r.id = finance.fn_recurring_current(l.recurring_payment_id, current_date))
        ) ORDER BY l.id)
    INTO v_count, v_cand
    FROM finance.loans l
    WHERE finance.fn_name_matches(l.name, p_name, v_exact) AND (p_active_only = FALSE OR l.status = 'active');
    EXIT WHEN v_count > 0;
    END LOOP;

    IF v_count = 1 THEN
        RETURN QUERY
        SELECT
            l.id,
            l.loan_account_id,
            l.debit_account_id,
            (SELECT abs(r.amount) FROM finance.recurring_payments r
              WHERE r.id = finance.fn_recurring_current(l.recurring_payment_id, current_date)),
            1,
            v_cand
        FROM finance.loans l
        WHERE finance.fn_name_matches(l.name, p_name, v_exact) AND (p_active_only = FALSE OR l.status = 'active');
    ELSE
        RETURN QUERY SELECT
            NULL::INT, NULL::INT, NULL::INT, NULL::NUMERIC,
            COALESCE(v_count, 0),
            COALESCE(v_cand, '[]'::jsonb);
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION finance.fn_resolve_open_loan(p_name text)
RETURNS TABLE (
    loan_id           int,
    loan_account_id   int,
    debit_account_id  int,
    hit_count         int,
    candidates        jsonb
) LANGUAGE sql STABLE AS $$
    WITH found AS (
        SELECT e.c, (e.c->>'status') = 'active' AS is_active
        FROM (SELECT r.candidates FROM finance.fn_resolve_loan(p_name) r
              UNION
              SELECT r.candidates FROM finance.fn_resolve_loan(p_name, FALSE) r) s
        CROSS JOIN LATERAL jsonb_array_elements(s.candidates) AS e(c)
        WHERE finance.fn_loan_is_outstanding((e.c->>'status')::finance.loan_status)
    ), hits AS (
        SELECT DISTINCT f.c FROM found f
        WHERE f.is_active OR NOT EXISTS (SELECT 1 FROM found a WHERE a.is_active)
    ), one AS (
        SELECT l.* FROM finance.loans l
        WHERE (SELECT count(*) FROM hits) = 1 AND l.id = (SELECT (h.c->>'loan_id')::int FROM hits h LIMIT 1)
    )
    SELECT (SELECT o.id FROM one o), (SELECT o.loan_account_id FROM one o), (SELECT o.debit_account_id FROM one o),
           (SELECT count(*)::int FROM hits),
           COALESCE((SELECT jsonb_agg(h.c ORDER BY (h.c->>'loan_id')::int) FROM hits h), '[]'::jsonb);
$$;
