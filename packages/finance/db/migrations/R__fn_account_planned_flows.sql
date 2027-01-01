-- ============================================================
-- fn_account_planned_flows (READ, STABLE) -- offene Dauerauftrags-Vorkommen eines Kontos in [p_from, p_until], je Vorkommen
--   die eine Quelle fuer die Tagesreihe finance.fn_account_projection und die Einzelzeilen der Bruecke auf dem
--   Mini-App-Bildschirm „Konten“ (dieselben Betraege wie die Reihe, nie nachgerechnet).
--   Eingabe: p_account_id, p_from, p_until.
--   Quell-Seite = Buchungsbetrag aus finance.fn_upcoming_payments (signiert; Kredit-Schlussrate = Abloese);
--   Ziel-Seite eines Uebertrags = abs(geplanter Betrag) in Zielwaehrung: gleiche Waehrung roh, sonst ueber den Kurs
--   (fn_to_eur_unrounded, 2 Stellen); fehlt ein Kurs, zaehlt der Quellbetrag roh (nie still 0) und fx_gap ist true.
--   Eine erwartete Steuererstattung (finance.fn_tax_refund_expected) zaehlt nicht: ihr Tag ist offen.
--   Eine zurueckgekommene, noch offene Zahlung (finance.fn_recurring_kept_open) liegt vor dem bestaetigten Stand und fehlte sonst: Sie
--   zaehlt an ihrem fruehesten Tag, heute oder am Tag nach diesem Stand, und nur, wenn der in [p_from, p_until] liegt. due_date ist dann dieser Tag.
--   Ebenso eine Zahlung, die auf die Kreditkartenabrechnung wartet (finance.fn_card_payment_open), hoechstens finance.card_payment_open_days
--   lang und nur mit einem Termin bis zum bestaetigten Stand: spaetere gelten wie bei jeder Zahlung als abgebucht.
--   Rueckgabe: (due_date, recurring_payment_id, amount, fx_gap); unbekanntes Konto -> leer
--   Tests: tests/db/finance/test_fn_account_projection.sql, tests/db/finance/test_fn_card_payment_open.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_account_planned_flows(p_account_id int, p_from date, p_until date)
RETURNS TABLE(due_date date, recurring_payment_id int, amount numeric, fx_gap boolean)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_cur   CHAR(3);
    v_next  DATE;   -- fruehester Tag einer Nachholung
    v_first DATE;   -- aeltester Termin, der nach einer Rueckgabe oder fuer die Kreditkarte offen sein kann
    v_card  DATE;   -- ab hier warten Zahlungen auf die Kreditkartenabrechnung ...
    v_until DATE;   -- ... und bis hier
BEGIN
    SELECT a.currency, GREATEST(core.fn_today(), a.last_reconciled_at + 1),
           core.fn_today() - core.fn_config_require('finance', 'finance', 'card_payment_open_days')::int,
           LEAST(p_from - 1, COALESCE(a.last_reconciled_at, DATE '1900-01-01'))
      INTO v_cur, v_next, v_card, v_until FROM finance.accounts a WHERE a.id = p_account_id;
    IF NOT FOUND THEN
        RETURN;
    END IF;
    IF v_next BETWEEN p_from AND p_until THEN
        SELECT min((x->>'due_date')::date) INTO v_first FROM finance.bank_statements s, jsonb_array_elements(s.returned) x
         WHERE (x->>'due_date')::date < p_from AND finance.fn_recurring_kept_open((x->>'recurring_payment_id')::int, (x->>'due_date')::date, core.fn_today());
        v_first := LEAST(v_first, (SELECT min(c.due_date) FROM finance.fn_card_payment_open(p_account_id, v_card, v_until) c));
    END IF;
    RETURN QUERY
    WITH u AS (
        SELECT n.due_date, n.recurring_payment_id, n.account_id, n.target_account_id, n.amount, n.planned_amount FROM finance.fn_upcoming_payments(p_from, p_until) n
        UNION ALL
        SELECT v_next, b.recurring_payment_id, b.account_id, b.target_account_id, b.amount, b.planned_amount
          FROM finance.fn_upcoming_payments(v_first, p_from - 1) b
         WHERE v_first IS NOT NULL
           AND (finance.fn_recurring_kept_open(b.recurring_payment_id, b.due_date, core.fn_today())
                OR (b.due_date BETWEEN v_card AND v_until AND EXISTS (SELECT 1 FROM finance.fn_card_payment_open(p_account_id, b.due_date, b.due_date) c
                                                     WHERE c.recurring_payment_id = b.recurring_payment_id)))
    ), occ AS (
        SELECT u.due_date AS fd, u.recurring_payment_id AS rp,
               CASE WHEN u.account_id = p_account_id THEN u.amount
                    WHEN sa.currency = v_cur THEN abs(u.planned_amount)
                    ELSE round(finance.fn_to_eur_unrounded(abs(u.planned_amount), sa.currency)
                               / NULLIF(finance.fn_to_eur_unrounded(1, v_cur), 0), 2) END AS amt,
               abs(u.planned_amount) AS raw
        FROM u
        JOIN finance.accounts sa ON sa.id = u.account_id
        WHERE (u.account_id = p_account_id OR u.target_account_id = p_account_id)
          AND NOT finance.fn_tax_refund_expected(u.recurring_payment_id)
    )
    SELECT occ.fd, occ.rp, COALESCE(occ.amt, occ.raw), occ.amt IS NULL FROM occ;
END;
$$;
