-- ============================================================
-- fn_future_date_refusal (READ HELPER, STABLE) -- Sperre gegen Buchungen fuer einen Tag, der noch kommt
--   Der Kontostand aendert sich beim Buchen sofort, darum bucht der Chat nur Geschehenes. Die eine Adresse fuer
--   fn_book_transaction und fn_book_transfer.
--   Eingabe: p = deren Eingabe; in_transit = 'true' laesst die Sperre aus (INTERN, nie $fromAI: der Kontoauszug legt ein Bein
--   unterwegs auf den Tag nach dem Abgleich des Gegenkontos, das kann morgen sein). p_date = Buchungsdatum.
--   Rueckgabe: NULL = buchbar, sonst {ok:false, code:'future_date', reason} mit dem naechsten Schritt.
--   Tests: tests/db/finance/test_fn_book_transaction.sql, test_fn_book_transfer.sql, test_bank_statement_transfer.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_future_date_refusal(p jsonb, p_date date)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('ok', false, 'code', 'future_date', 'reason',
               'The day ' || p_date || ' is in the future. Nothing was booked. If it already happened, it may have been '
               || (p_date - interval '1 year')::date || ': ask the user for the day. If it is still to come, offer to plan it'
               || ' as a payment for that day.')
    WHERE p_date > core.fn_today() AND COALESCE(p->>'in_transit', '') <> 'true';
$$;
