-- tests/db/finance/test_fn_set_manual_fx_rate.sql
-- fn_set_manual_fx_rate: Wechselkurs von Hand (Quelle fn_manual_rate_source()), beide Schreibweisen, gespeichert als
-- EUR -> Waehrung; Ablehnungen ohne Write; Plausi-Hinweis ab finance.manual_rate_far_pct; Tageszeile einer anderen Quelle
-- wird ueberschrieben; Alter-Regel: Hand-Kurs erst nach finance.manual_rate_stale_days stale (fn_fx_rate_status).
BEGIN;

DO $$
DECLARE
  v_r JSONB; v_acct INT; v_row RECORD;
  v_far NUMERIC := core.fn_config_require('finance', 'finance', 'manual_rate_far_pct')::numeric;
  v_mdays INT := core.fn_config_require('finance', 'finance', 'manual_rate_stale_days')::int;
  v_fdays INT := core.fn_config_require('finance', 'finance', 'fx_stale_days')::int;
BEGIN
  DELETE FROM finance.fx_rates WHERE quote_currency IN ('XTS', 'XAU');
  IF finance.fn_manual_rate_source() IS DISTINCT FROM 'user' OR finance.fn_manual_rate_source() = finance.fn_fx_feed_source() THEN
    RAISE EXCEPTION 'FAIL [Kennung]: %', finance.fn_manual_rate_source(); END IF;
  v_acct := (finance.fn_create_account('{"name":"__mfx_xts__","account_type":"cash","currency":"XTS"}'::jsonb)->>'account_id')::int;

  -- 1 "1 Euro sind 3,95 XTS" -> gespeichert 3.95 (EUR -> XTS), heute, Quelle user
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'xts', 'fx_rate', '3,95', 'fx_rate_unit', 'units_per_eur'));
  SELECT * INTO v_row FROM finance.fx_rates WHERE base_currency = 'EUR' AND quote_currency = 'XTS';
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_row.rate IS DISTINCT FROM 3.95::numeric(20,10) OR v_row.as_of IS DISTINCT FROM current_date
     OR v_row.source IS DISTINCT FROM 'user' OR (v_r->>'rate')::numeric IS DISTINCT FROM 3.95 OR v_r->>'currency' IS DISTINCT FROM 'XTS' OR (v_r->>'eur_per_unit')::numeric IS DISTINCT FROM round(1 / 3.95, 10)
     OR (v_r->>'as_of')::date IS DISTINCT FROM current_date OR v_r ? 'far_pct' THEN
    RAISE EXCEPTION 'FAIL [1 units_per_eur]: r=% row=%', v_r, to_jsonb(v_row); END IF;

  -- 2 "1 XTS sind 0,25 Euro" zu gestern -> gespeichert 4 (Kehrwert rechnet die fn), Vergleich mit dem juengsten Kurs davor
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'XTS', 'fx_rate', 0.25, 'fx_rate_unit', 'eur_per_unit',
      'fx_rate_date', (current_date - 1)::text));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true
     OR (SELECT rate FROM finance.fx_rates WHERE quote_currency = 'XTS' AND as_of = current_date - 1) IS DISTINCT FROM 4::numeric(20,10)
     OR (v_r->>'rate')::numeric IS DISTINCT FROM 4 THEN
    RAISE EXCEPTION 'FAIL [2 eur_per_unit]: %', v_r; END IF;

  -- 3 Abweichung > far_pct vom letzten Kurs: Hinweis mit Richtung wie auf der Karte (weniger XTS je Euro = down), kein Block
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'XTS', 'fx_rate', round(3.95 / (1 + (v_far + 10) / 100), 4), 'fx_rate_unit', 'units_per_eur'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR v_r->>'far_direction' IS DISTINCT FROM 'down' OR (v_r->>'far_pct')::numeric <= v_far
     OR (v_r->>'previous_as_of')::date IS DISTINCT FROM current_date - 1 OR (v_r->>'previous_rate')::numeric IS DISTINCT FROM 4
     OR v_r->'card_lines'->0->>'value' IS DISTINCT FROM 'finance.note.manual_rate_far_down'
     -- Prozent und Datum typisiert (Darstellung in der Sprache des Empfaengers)
     OR v_r->'card_lines'->0->'params'->'pct'->>'kind' IS DISTINCT FROM 'number'
     OR v_r->'card_lines'->0->'params'->'date'->>'kind' IS DISTINCT FROM 'date' THEN
    RAISE EXCEPTION 'FAIL [3 Plausi down]: %', v_r; END IF;
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'XTS', 'fx_rate', 9, 'fx_rate_unit', 'units_per_eur'));
  IF v_r->>'far_direction' IS DISTINCT FROM 'up' OR v_r->'card_lines'->0->>'value' IS DISTINCT FROM 'finance.note.manual_rate_far_up' THEN
    RAISE EXCEPTION 'FAIL [3 Plausi up]: %', v_r; END IF;

  -- 4 Ablehnungen ohne Write
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'EUR', 'fx_rate', 1, 'fx_rate_unit', 'units_per_eur'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'fx_not_needed' THEN RAISE EXCEPTION 'FAIL [4 EUR]: %', v_r; END IF;
  INSERT INTO finance.currencies (code, minor_unit, kind) VALUES ('XAU', 4, 'metal') ON CONFLICT (code) DO NOTHING;
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'XAU', 'fx_rate', 1, 'fx_rate_unit', 'units_per_eur'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR EXISTS (SELECT 1 FROM finance.fx_rates WHERE quote_currency = 'XAU') THEN RAISE EXCEPTION 'FAIL [4 Metall]: %', v_r; END IF;
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'XTS', 'fx_rate', '0', 'fx_rate_unit', 'units_per_eur', 'fx_rate_date', (current_date - 5)::text));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR EXISTS (SELECT 1 FROM finance.fx_rates WHERE quote_currency = 'XTS' AND as_of = current_date - 5) THEN
    RAISE EXCEPTION 'FAIL [4 null]: %', v_r; END IF;
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'XTS', 'fx_rate', 'viel', 'fx_rate_unit', 'units_per_eur'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [4 Text]: %', v_r; END IF;
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'XTS', 'fx_rate', 4, 'fx_rate_unit', 'sometimes'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL [4 unit]: %', v_r; END IF;
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'XTS', 'fx_rate', 4));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR v_r->>'code' IS DISTINCT FROM 'missing_required' THEN RAISE EXCEPTION 'FAIL [4 ohne unit]: %', v_r; END IF;
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'XTS', 'fx_rate', 4, 'fx_rate_unit', 'units_per_eur', 'fx_rate_date', (current_date + 1)::text));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR EXISTS (SELECT 1 FROM finance.fx_rates WHERE quote_currency = 'XTS' AND as_of > current_date) THEN
    RAISE EXCEPTION 'FAIL [4 Zukunft]: %', v_r; END IF;

  -- 5 Tageszeile einer anderen Quelle: der Hand-Kurs ersetzt sie (der Nutzer nennt ihn ausdruecklich)
  INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of, source) VALUES ('EUR', 'XTS', 5, current_date - 2, finance.fn_fx_history_source());
  v_r := finance.fn_set_manual_fx_rate(jsonb_build_object('currency', 'XTS', 'fx_rate', '4,1', 'fx_rate_unit', 'units_per_eur', 'fx_rate_date', (current_date - 2)::text));
  SELECT * INTO v_row FROM finance.fx_rates WHERE quote_currency = 'XTS' AND as_of = current_date - 2;
  IF v_row.rate IS DISTINCT FROM 4.1::numeric(20,10) OR v_row.source IS DISTINCT FROM 'user' THEN RAISE EXCEPTION 'FAIL [5 ersetzt Tageszeile]: %', to_jsonb(v_row); END IF;

  -- 6 Alter-Regel: Hand-Kurs bleibt bis manual_rate_stale_days ok, ein Feed-Kurs gleichen Alters waere stale
  DELETE FROM finance.fx_rates WHERE quote_currency = 'XTS';
  INSERT INTO finance.fx_rates (base_currency, quote_currency, rate, as_of, source) VALUES ('EUR', 'XTS', 4, current_date - v_fdays - 1, 'user');
  IF (SELECT status FROM finance.fn_fx_rate_status() WHERE code = 'XTS') IS DISTINCT FROM 'ok'
     OR (SELECT source FROM finance.fn_fx_rate_status() WHERE code = 'XTS') IS DISTINCT FROM 'user' THEN
    RAISE EXCEPTION 'FAIL [6 Hand-Kurs nach fx_stale_days noch ok]'; END IF;
  UPDATE finance.fx_rates SET as_of = current_date - v_mdays - 1 WHERE quote_currency = 'XTS';
  IF (SELECT status FROM finance.fn_fx_rate_status() WHERE code = 'XTS') IS DISTINCT FROM 'stale' THEN
    RAISE EXCEPTION 'FAIL [6 Hand-Kurs nach manual_rate_stale_days stale]'; END IF;
  UPDATE finance.fx_rates SET as_of = current_date - v_fdays - 1, source = finance.fn_fx_feed_source() WHERE quote_currency = 'XTS';
  IF (SELECT status FROM finance.fn_fx_rate_status() WHERE code = 'XTS') IS DISTINCT FROM 'stale' THEN
    RAISE EXCEPTION 'FAIL [6 Feed-Kurs nach fx_stale_days stale]'; END IF;
  -- Spalten-Standard 'manual' (Bestand ohne Quelle) faellt nicht unter die Hand-Regel
  UPDATE finance.fx_rates SET source = 'manual' WHERE quote_currency = 'XTS';
  IF (SELECT status FROM finance.fn_fx_rate_status() WHERE code = 'XTS') IS DISTINCT FROM 'stale' THEN
    RAISE EXCEPTION 'FAIL [6 Standard-Quelle manual bleibt bei fx_stale_days]'; END IF;
  RAISE NOTICE 'PASS fn_set_manual_fx_rate [Schreibweisen, Plausi, Ablehnungen, Tageszeile, Alter-Regel]';
END $$;

-- 7 Weg ueber fn_set_account: Kontowaehrung, Karten-Zeilen und fx_manual im Ergebnis; Ablehnung ohne Write (auch Name)
DO $$
DECLARE v_r JSONB; v_acct INT; v_eur INT;
BEGIN
  DELETE FROM finance.fx_rates WHERE quote_currency = 'XTS';
  v_acct := (finance.fn_create_account('{"name":"__mfx_set__","account_type":"cash","currency":"XTS"}'::jsonb)->>'account_id')::int;
  v_eur := (finance.fn_create_account('{"name":"__mfx_eur__","account_type":"cash"}'::jsonb)->>'account_id')::int;
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_acct, 'fx_rate', '3,95', 'fx_rate_unit', 'units_per_eur',
           'fx_rate_date', 'yesterday'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->'fx_manual'->>'rate')::numeric IS DISTINCT FROM 3.95
     OR v_r->'fx_manual'->>'currency' IS DISTINCT FROM 'XTS' OR (v_r->'fx_manual'->>'as_of')::date IS DISTINCT FROM current_date - 1
     OR v_r->'fx_manual' ? 'ok' OR jsonb_typeof(v_r->'card_lines') IS DISTINCT FROM 'array'
     OR (SELECT source FROM finance.fx_rates WHERE quote_currency = 'XTS' AND as_of = current_date - 1) IS DISTINCT FROM 'user' THEN
    RAISE EXCEPTION 'FAIL [7 set_account]: %', v_r; END IF;
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_acct, 'name', '__mfx_neu__', 'fx_rate', '-2', 'fx_rate_unit', 'units_per_eur'));
  IF (v_r->>'ok')::boolean IS DISTINCT FROM false OR (SELECT name FROM finance.accounts WHERE id = v_acct) IS DISTINCT FROM '__mfx_set__' THEN
    RAISE EXCEPTION 'FAIL [7 Ablehnung ohne Write]: %', v_r; END IF;
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_eur, 'fx_rate', '1', 'fx_rate_unit', 'units_per_eur'));
  IF v_r->>'code' IS DISTINCT FROM 'fx_not_needed' THEN RAISE EXCEPTION 'FAIL [7 Euro-Konto]: %', v_r; END IF;
  v_r := finance.fn_set_account(jsonb_build_object('account_id', v_eur, 'name', '__mfx_eur2__'));
  IF v_r->'card_lines' IS DISTINCT FROM '[]'::jsonb OR v_r ? 'fx_manual' THEN RAISE EXCEPTION 'FAIL [7 ohne Kurs]: %', v_r; END IF;
  RAISE NOTICE 'PASS fn_set_account [Wechselkurs von Hand]';
END $$;

ROLLBACK;
