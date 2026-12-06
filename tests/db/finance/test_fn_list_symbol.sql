-- tests/db/finance/test_fn_list_symbol.sql
-- finance.fn_list_symbol(kind, code) + finance.fn_list_symbol_choices() — Zeichen der Listen im Chat.
--   1) jede Versicherungs-Art (CHECK-Liste der Tabelle), jede Vorsorge-Art und jede Sparziel-Art hat ein eigenes Zeichen;
--   2) unbekannte Art/Code und NULL -> neutrales Zeichen, nie NULL;
--   3) jedes gelieferte Zeichen steht in fn_list_symbol_choices() (Wächter der Bild-Karten: je Zeichen ein Bild).
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
DO $$
DECLARE
  v_code text; v_sym text; v_all text[] := finance.fn_list_symbol_choices();
  v_neutral text := finance.fn_list_symbol(NULL, NULL);
BEGIN
  IF v_neutral IS NULL OR v_neutral = '' THEN RAISE EXCEPTION 'FAIL symbol: neutrales Zeichen leer'; END IF;
  IF finance.fn_list_symbol('nope', 'x') IS DISTINCT FROM v_neutral THEN RAISE EXCEPTION 'FAIL symbol: unbekannte Art nicht neutral'; END IF;
  IF finance.fn_list_symbol('insurance', 'gibts_nicht') IS DISTINCT FROM finance.fn_list_symbol('insurance', 'other') THEN
    RAISE EXCEPTION 'FAIL symbol: unbekannte Versicherungs-Art nicht wie other';
  END IF;

  FOREACH v_code IN ARRAY ARRAY['life','accident','disability','health','care','liability','household',
                                'residential_building','legal','vehicle','other'] LOOP
    v_sym := finance.fn_list_symbol('insurance', v_code);
    IF v_sym IS NULL OR NOT v_sym = ANY (v_all) THEN RAISE EXCEPTION 'FAIL symbol: insurance % -> % nicht in choices', v_code, v_sym; END IF;
  END LOOP;
  IF (SELECT count(DISTINCT finance.fn_list_symbol('insurance', c)) FROM unnest(ARRAY['life','accident','disability','health',
        'care','liability','household','residential_building','legal','vehicle','other']) c) <> 11 THEN
    RAISE EXCEPTION 'FAIL symbol: Versicherungs-Arten teilen sich Zeichen';
  END IF;
  FOREACH v_code IN ARRAY enum_range(NULL::finance.pension_type)::text[] LOOP
    v_sym := finance.fn_list_symbol('pension', v_code);
    IF v_sym IS NULL OR v_sym = v_neutral OR NOT v_sym = ANY (v_all) THEN RAISE EXCEPTION 'FAIL symbol: pension % -> %', v_code, v_sym; END IF;
  END LOOP;
  FOREACH v_code IN ARRAY enum_range(NULL::finance.savings_goal_kind)::text[] LOOP
    v_sym := finance.fn_list_symbol('goal', v_code);
    IF v_sym IS NULL OR v_sym = v_neutral OR NOT v_sym = ANY (v_all) THEN RAISE EXCEPTION 'FAIL symbol: goal % -> %', v_code, v_sym; END IF;
  END LOOP;
  FOREACH v_code IN ARRAY ARRAY['insurance','income','expense'] LOOP
    v_sym := finance.fn_list_symbol('recurring', v_code);
    IF v_sym IS NULL OR NOT v_sym = ANY (v_all) THEN RAISE EXCEPTION 'FAIL symbol: recurring % -> %', v_code, v_sym; END IF;
  END LOOP;
  -- gebuchte Gebuehr (category fee) hat ein eigenes Zeichen, andere Buchungen das der Ausgabe
  IF finance.fn_list_symbol('transaction', 'fee') = finance.fn_list_symbol('recurring', 'expense')
     OR NOT finance.fn_list_symbol('transaction', 'fee') = ANY (v_all)
     OR finance.fn_list_symbol('transaction', 'other') <> finance.fn_list_symbol('recurring', 'expense') THEN
    RAISE EXCEPTION 'FAIL symbol: transaction fee'; END IF;
  IF NOT v_neutral = ANY (v_all) THEN RAISE EXCEPTION 'FAIL symbol: neutrales Zeichen nicht in choices'; END IF;
  -- Konto-Zeichen (Konten, Kredite, Ziel-Konto eines Dauerauftrags) kommen aus fn_account_emoji_choices: mit drin.
  IF NOT (finance.fn_account_emoji_choices() <@ v_all) THEN RAISE EXCEPTION 'FAIL symbol: Konto-Zeichen fehlen in choices'; END IF;
  RAISE NOTICE 'PASS test_fn_list_symbol';
END $$;
ROLLBACK;
