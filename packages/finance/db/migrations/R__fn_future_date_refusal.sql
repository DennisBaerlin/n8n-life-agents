-- ============================================================
-- fn_future_date_refusal (READ HELPER, STABLE) -- Sperre gegen Buchungen fuer einen Tag, der noch kommt
--   Der Kontostand aendert sich beim Buchen sofort, darum bucht der Chat nur Geschehenes. Die eine Adresse fuer
--   fn_book_transaction, fn_book_transfer, fn_book_stock_buy, fn_book_stock_sell, fn_book_dividend, fn_book_loan_payment
--   und die Bestands-Zeilen von fn_import_bundle.
--   Eingabe: p = deren Eingabe; in_transit = 'true' laesst die Sperre aus (INTERN, nie vom Modell: der Kontoauszug legt ein Bein
--   unterwegs auf den Tag nach dem Abgleich des Gegenkontos, das kann morgen sein;
--   Tests spielen damit kuenftige Raten durch). p_date = Buchungsdatum.
--   Rueckgabe: NULL = buchbar, sonst {ok:false, code:'future_date', reason} mit dem naechsten Schritt.
--   Tests: tests/db/finance/test_fn_book_transaction.sql, test_fn_book_transfer.sql, test_bank_statement_transfer.sql, test_fn_book_stock_buy.sql,
--   test_fn_book_stock_sell.sql, test_fn_book_dividend.sql, test_fn_book_loan_payment.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_future_date_refusal(p jsonb, p_date date)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('ok', false, 'code', 'future_date', 'reason',
               'The day ' || p_date || ' is in the future. Nothing was booked. If it already happened, it may have been '
               || (p_date - interval '1 year')::date || ': ask the user for the day. If it is still to come, offer to plan it'
               || ' as a payment for that day (not for a trade or dividend: the user reports it once it has happened).')
    WHERE p_date > core.fn_today() AND COALESCE(p->>'in_transit', '') <> 'true';
$$;
