-- tests/db/finance/test_fn_recurring_dismissed.sql
-- Grabstein abgelehnter Dauerauftrags-Vorschlaege: fn_recurring_dismiss schreibt (idempotent), fn_recurring_dismissed
-- erkennt wie der Stapel-Abgleich (Konto, Art, Richtung; IBAN, Mandat, Serie oder Name; zwei verschiedene IBANs nie) mit
-- Betrag im Toleranzband; CHECK mindestens ein Merkmal, Betrag > 0; Konto geloescht -> Grabstein weg (CASCADE).
BEGIN;
DO $$
DECLARE
  v_a INT; v_b INT; v_pl JSONB; v_cnt INT;
  v_pct NUMERIC := core.fn_config_require('finance', 'finance', 'recurring_amount_tolerance_pct')::numeric;
BEGIN
  v_a := (finance.fn_create_account('{"name":"__rd_giro__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_b := (finance.fn_create_account('{"name":"__rd_zwei__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_pl := jsonb_build_object('account_id', v_a, 'direction', 'expense', 'amount', 12.99, 'name', 'Streaming Test',
                             'series', 'Streaming', 'counterparty_iban', 'DE89370400440532013000');
  PERFORM finance.fn_recurring_dismiss('recurring_payment', v_pl);
  PERFORM finance.fn_recurring_dismiss('recurring_payment', v_pl || '{"amount": -12.99}');
  SELECT count(*) INTO v_cnt FROM finance.recurring_suggestion_dismissals WHERE account_id = v_a;
  IF v_cnt <> 1 OR (SELECT amount FROM finance.recurring_suggestion_dismissals WHERE account_id = v_a) <> 12.99 THEN
    RAISE EXCEPTION 'FAIL [1 schreiben idempotent, Betrag positiv]: %', v_cnt; END IF;

  -- 2 Treffer je Merkmal
  IF NOT finance.fn_recurring_dismissed('recurring_payment', v_pl)
     OR NOT finance.fn_recurring_dismissed('recurring_payment', jsonb_build_object('account_id', v_a, 'direction', 'expense', 'amount', 13.5,
              'name', 'Anders', 'series', 'Anders', 'counterparty_iban', 'DE89370400440532013000'))
     OR NOT finance.fn_recurring_dismissed('recurring_payment', jsonb_build_object('account_id', v_a, 'direction', 'expense', 'amount', 12.99,
              'name', 'x', 'series', 'STREAMING'))
     OR NOT finance.fn_recurring_dismissed('recurring_payment', jsonb_build_object('account_id', v_a, 'direction', 'expense', 'amount', 12.99,
              'name', 'streaming test', 'series', 'y')) THEN
    RAISE EXCEPTION 'FAIL [2 Treffer IBAN/Serie/Name]'; END IF;

  -- 3 kein Treffer: Betrag ausserhalb, anderes Konto, andere Richtung, andere Art, fremde IBAN trotz gleichem Namen
  IF finance.fn_recurring_dismissed('recurring_payment', v_pl || jsonb_build_object('amount', round(12.99 * (1 + (v_pct + 1) / 100), 2)))
     OR finance.fn_recurring_dismissed('recurring_payment', v_pl || jsonb_build_object('account_id', v_b))
     OR finance.fn_recurring_dismissed('recurring_payment', v_pl || '{"direction":"income"}')
     OR finance.fn_recurring_dismissed('recurring_transfer', v_pl)
     OR finance.fn_recurring_dismissed('recurring_payment', v_pl || '{"counterparty_iban":"DE02120300000000202051"}') THEN
    RAISE EXCEPTION 'FAIL [3 kein Treffer]'; END IF;

  -- 4 Mandat (Glaeubiger-ID + Mandatsreferenz)
  PERFORM finance.fn_recurring_dismiss('recurring_payment', jsonb_build_object('account_id', v_a, 'direction', 'expense', 'amount', 30,
            'name', 'Verein Test', 'series', 'Verein Test', 'creditor_id', 'DE98ZZZ09999999999', 'mandate_ref', 'M-1'));
  IF NOT finance.fn_recurring_dismissed('recurring_payment', jsonb_build_object('account_id', v_a, 'direction', 'expense', 'amount', 31,
            'name', 'Beitrag', 'series', 'Beitrag', 'creditor_id', 'DE98ZZZ09999999999', 'mandate_ref', 'M-1'))
     OR finance.fn_recurring_dismissed('recurring_payment', jsonb_build_object('account_id', v_a, 'direction', 'expense', 'amount', 31,
            'name', 'Beitrag', 'series', 'Beitrag', 'creditor_id', 'DE98ZZZ09999999999', 'mandate_ref', 'M-2')) THEN
    RAISE EXCEPTION 'FAIL [4 Mandat]'; END IF;

  -- 5 Constraints
  BEGIN
    INSERT INTO finance.recurring_suggestion_dismissals (account_id, entity_type, amount) VALUES (v_a, 'recurring_payment', 5);
    RAISE EXCEPTION 'FAIL [5 ohne Merkmal angenommen]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO finance.recurring_suggestion_dismissals (account_id, entity_type, amount, name) VALUES (v_a, 'recurring_payment', 0, 'x');
    RAISE EXCEPTION 'FAIL [5 Betrag 0 angenommen]';
  EXCEPTION WHEN check_violation THEN NULL; END;

  -- 6 Konto weg -> Grabstein weg (das Konto selbst haelt der Saldo-FK; hier zaehlt die Regel des FK)
  IF (SELECT confdeltype FROM pg_constraint WHERE conrelid = 'finance.recurring_suggestion_dismissals'::regclass
        AND contype = 'f' AND confrelid = 'finance.accounts'::regclass) IS DISTINCT FROM 'c' THEN
    RAISE EXCEPTION 'FAIL [6 CASCADE]'; END IF;
  RAISE NOTICE 'PASS fn_recurring_dismiss/fn_recurring_dismissed [Merkmale, Band, Constraints, CASCADE]';
END $$;
ROLLBACK;
