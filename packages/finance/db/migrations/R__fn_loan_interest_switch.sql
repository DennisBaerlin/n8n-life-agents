-- ============================================================
-- fn_loan_interest_switch (READ HELPER, STABLE) -- steht einem neuen Kreditzins ab einem Stichtag noch eine Rate zum alten Zins im Weg?
--   loans.interest_rate hat kein Datum: Ein zu frueh gespeicherter Zins gaelte auch fuer die Raten davor. Eine Rate zahlt die Periode vor
--   ihrer Faelligkeit; sie traegt den alten Zins, wenn seit dem Stichtag weniger als die halbe Periode vergangen ist (15 Tage je Monat).
--   Im Weg steht eine offene Rate, die noch gebucht werden kann: nicht aelter als das Rueckfenster des Schedulers (90 Tage) und nicht in
--   einem Abgleich des Abbuchungskontos enthalten (der laesst wie fn_reconcile_open_due die letzten 10 Tage offen). Kommt keine Rate mehr
--   (pausiert, ohne Rate), steht nur ein Stichtag nach heute im Weg. Ein Stichtag bis zur Auszahlung oder vor der Eroeffnung zum
--   Stichtag berichtigt einen falsch erfassten Zins: Davor gab es hier keinen anderen.
--   Eingabe: p_loan_id, p_rp_id (Raten-Kette, beliebiges Glied; NULL = ohne Rate), p_from (Stichtag des neuen Zinses), p_rate (Prozent),
--   p_fixed (neue Zinsbindung oder NULL; nur fuer den Text, damit die Erinnerung sie nicht verliert).
--   Rueckgabe: NULL = der Zins kann jetzt gespeichert werden, sonst {remind_on (Tag nach der letzten Rate zum alten Zins, nie vor dem
--   Stichtag, fruehestens morgen; ist diese Rate wegen eines Abgleichs nicht mehr von Hand buchbar, der Tag, ab dem der naechste sie
--   schliesst), text (EN, mit Kredit, Satz, Stichtag und Erinnerungstag; ist der Stichtag erreicht, zuerst die ueberfaellige Rate)}. Gerufen von fn_set_loan.
--   Tests: tests/db/finance/test_fn_set_loan_future_rate.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_loan_interest_switch(p_loan_id int, p_rp_id int, p_from date, p_rate numeric, p_fixed date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_today  DATE := core.fn_today();
    v_debit  INT;
    v_closed BOOLEAN;   -- die ueberfaellige Rate liegt vor dem letzten Abgleich
    v_first  DATE;
    v_last   DATE;
    v_remind DATE;
    v_new    TEXT := trim_scale(p_rate) || '%' || COALESCE(' (fixed until ' || p_fixed || ')', '');
BEGIN
    SELECT l.debit_account_id INTO v_debit FROM finance.loans l JOIN finance.accounts a ON a.id = l.loan_account_id
     WHERE l.id = p_loan_id AND (p_from <= l.disbursement_date OR p_from < a.opening_balance_date) IS NOT TRUE;
    IF NOT FOUND THEN RETURN NULL; END IF;
    WITH link AS (
        SELECT r.id, finance.fn_loan_period_months(r.id) * 15 AS half
          FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
    )
    SELECT min(o.due_date), max(o.due_date) INTO v_first, v_last
      FROM finance.fn_recurring_due_open(v_today - 90, p_from + (SELECT ceil(max(half))::int FROM link)) o
      JOIN link ON link.id = o.recurring_payment_id
     WHERE o.due_date - p_from < link.half
       AND finance.fn_reconciled_reason(v_debit, o.due_date + 10) IS NULL;
    IF v_first IS NULL AND (p_from <= v_today OR finance.fn_recurring_next_open(p_rp_id, v_today) IS NOT NULL) THEN
        RETURN NULL;
    END IF;
    v_closed := v_first <= v_today AND p_from <= v_today AND finance.fn_reconciled_reason(v_debit, v_first) IS NOT NULL;
    v_remind := GREATEST(v_last + CASE WHEN v_closed THEN 10 ELSE 1 END, p_from, v_today + 1);
    RETURN (SELECT jsonb_build_object('remind_on', v_remind, 'text',
                'The new interest rate ' || v_new || ' for the loan "' || l.name || '" from ' || p_from
                || ' is NOT saved: the rates before it keep the old one. '
                || CASE WHEN v_closed
                        THEN 'The rate due ' || v_first || ' is still open and lies before the last balance check of its account, so only the next '
                             || 'bank statement or balance check settles it. '
                        ELSE '' END
                || CASE WHEN v_first <= v_today AND p_from <= v_today AND NOT v_closed
                        THEN 'The rate due ' || v_first || ' is still open: tell the user to book it first, then set the new interest rate again.'
                        ELSE 'Tell the user, then ask: remind you on ' || v_remind || ' of ' || v_new || ' for "' || l.name || '" from ' || p_from || '?' END)
              FROM finance.loans l WHERE l.id = p_loan_id);
END;
$$;
