-- tests/db/finance/test_fn_subscription_words.sql
-- finance.fn_fee_word / finance.fn_subscription_excluded: je Wort ein Treffer, Gross/Klein egal, Wortanfang; Gas und Hort nur
-- als ganzes Wort (Fehltreffer „Gastro-Abo“), NULL -> false. Erfundene Namen.
BEGIN;
DO $$
DECLARE w text;
BEGIN
  FOREACH w IN ARRAY ARRAY['Kontoführung', 'KONTOPREIS Giro', 'Kontomodell Plus', 'Grundpreis', 'Kartenentgelt', 'Kartengebühr Visa',
                           'Jahresgebühr', 'Jahrespreis Karte', 'Depotentgelt', 'Verwahrentgelt', 'Entgelt Konto', 'Bank: Kontoführung'] LOOP
    IF NOT finance.fn_fee_word(w) THEN RAISE EXCEPTION 'FAIL [fee %]', w; END IF;
  END LOOP;
  FOREACH w IN ARRAY ARRAY['Beispiel-Streaming', 'Fitnessstudio', 'Zeitung Beispielblatt', 'Preisentgeltlich'] LOOP
    IF finance.fn_fee_word(w) THEN RAISE EXCEPTION 'FAIL [kein fee %]', w; END IF;
  END LOOP;
  FOREACH w IN ARRAY ARRAY['Miete', 'Nebenkosten', 'Hausgeld', 'Stromabschlag', 'Gas', 'Gas Abschlag', 'Wasser', 'Heizung', 'Kita',
                           'Schulessen Schule', 'Hort', 'Rundfunkbeitrag', 'Finanzamt', 'Kfz-Steuer', 'Unterhalt', 'MIETE Wohnung', 'Hausratversicherung', 'Versicherung Rad'] LOOP
    IF NOT finance.fn_subscription_excluded(w) THEN RAISE EXCEPTION 'FAIL [aus %]', w; END IF;
  END LOOP;
  FOREACH w IN ARRAY ARRAY['Gastro-Abo', 'Hortensien-Abo', 'Beispiel-Musik', 'Spiele-Abo'] LOOP
    IF finance.fn_subscription_excluded(w) THEN RAISE EXCEPTION 'FAIL [nicht aus %]', w; END IF;
  END LOOP;
  IF finance.fn_fee_word(NULL) OR finance.fn_subscription_excluded(NULL) THEN RAISE EXCEPTION 'FAIL [NULL]'; END IF;
  RAISE NOTICE 'PASS fn_subscription_words [Gebuehren-Woerter, Ausschluss, ganzes Wort, NULL]';
END $$;
ROLLBACK;
