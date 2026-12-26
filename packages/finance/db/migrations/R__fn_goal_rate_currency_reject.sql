-- ============================================================
-- fn_goal_rate_currency_reject (READ HELPER, STABLE) -- eigene Rate eines Sparziels nur von einem EUR-Konto
--   Ziele, Ruecklagen und ihre Raten rechnen in EUR, eine wiederkehrende Zahlung steht aber in der Waehrung ihres
--   Kontos: 200 EUR im Monat von einem CHF-Konto wuerden dort als 200 CHF gebucht. Die eine Adresse dieser Regel fuer
--   fn_savings_goal_funding (Anlegen) und fn_set_savings_goal (neue Rate, Neuberechnung, genannte Ruecklagen-Rate).
--   Eingabe: p_account (Abbuchungskonto; NULL = keins), p_running (true = die Rate laeuft schon, die Antwort nennt dann
--   den Ausweg: Beitraege stoppen). Rueckgabe: NULL (in Ordnung) | {ok:false, code:'rate_currency', reason}.
--   Tests: tests/db/finance/test_fn_create_savings_goal.sql, tests/db/finance/test_fn_set_savings_goal.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_goal_rate_currency_reject(p_account int, p_running boolean DEFAULT FALSE)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object('ok', false, 'code', 'rate_currency',
               'reason', 'Savings goals and their monthly rates are kept in EUR, but the debit account "' || finance.fn_account_label(a.emoji, a.account_type, a.name) || '" is in ' || a.currency || ' - '
                      || CASE WHEN p_running
                              THEN 'this rate cannot be recalculated. Ask the user whether to stop the contributions (stop_funders=true); after that the goal itself can be changed.'
                              ELSE 'ask the user for a EUR account the monthly rate is debited from.' END)
    FROM finance.accounts a WHERE a.id = p_account AND a.currency <> 'EUR';
$$;
