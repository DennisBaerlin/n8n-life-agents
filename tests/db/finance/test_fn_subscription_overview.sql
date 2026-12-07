-- tests/db/finance/test_fn_subscription_overview.sql
-- finance.fn_subscription_overview / finance.fn_subscription_card:
--   1) Abo = laufende Konsum-Ausgabe ohne Besitzer-Entitaet bis subscriptions_max_monthly im Monat (im Test 38: 38,00 ja, 38,01 nein);
--      nicht: Versicherung, Uebertrag, Einnahme, beendete Kette, Kinder-Konto, Ausschluss-Wort; „Gastro-Abo“ zaehlt.
--   2) Gebuehr = Gebuehren-Wort (auch ueber der Grenze) + je Konto gebuchte fee der letzten 12 Monate ohne recurring_payment_id
--      (die Termine der Kette „Kontofuehrung“ zaehlen nicht doppelt; aelter und Kinder-Konto nicht).
--   3) Jahreswert je Takt (Monat, Quartal, Jahr), Fremdwaehrung ohne Kurs bleibt als Zeile ausserhalb der Summen (fx_gap),
--      Sortierung nach Jahreswert, Summen, kids_excluded.
--   4) Config-Wert geaendert -> Grenze wandert mit.
--   5) Karte: Text-Fassung (Zeile darunter, Abschnitte, 🧪), Bild mit hoechstens list_max_rows Zeilen (die teuersten ueber beide
--      Abschnitte), „alle n zusammen“, more, Kopf mit Fremdwaehrung und „(ohne Kinder)“, Zeichen; unter list_min_rows kein Bild.
-- Erfundene Werte, self-contained.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'so', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__so_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7611,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__so_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2015-01-01','as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;

DO $$
DECLARE
  t date := CURRENT_DATE;
  v_giro int; v_card int; v_kid int; v_nok int; r_konto int; v_ins jsonb;
  ov jsonb; c jsonb; pic jsonb; v_names text[];
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__so_o__', 'Olli Muster', 'owner'), ('__so_k__', 'Kim Muster', 'child')
  ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM finance.fx_rates WHERE quote_currency = 'NOK' OR base_currency = 'NOK';
  v_giro := (finance.fn_create_account(jsonb_build_object('name', 'Girokonto', 'account_type', 'cash', 'currency', 'EUR',
              'opening_balance', '3000', 'opening_balance_date', to_char(t - 500, 'YYYY-MM-DD')))->>'account_id')::int;
  v_card := (finance.fn_create_account(jsonb_build_object('name', 'Kreditkarte', 'account_type', 'cash', 'currency', 'EUR',
              'opening_balance', '0', 'opening_balance_date', to_char(t - 500, 'YYYY-MM-DD')))->>'account_id')::int;
  v_kid := (finance.fn_create_account(jsonb_build_object('name', 'Kim Taschengeld', 'account_type', 'cash', 'currency', 'EUR',
              'owner_person_id', '__so_k__', 'opening_balance', '50', 'opening_balance_date', to_char(t - 500, 'YYYY-MM-DD')))->>'account_id')::int;
  v_nok := (finance.fn_create_account(jsonb_build_object('name', 'Reisekonto', 'account_type', 'cash', 'currency', 'NOK',
              'opening_balance', '100', 'opening_balance_date', to_char(t - 500, 'YYYY-MM-DD')))->>'account_id')::int;

  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_interval, first_payment_date, valid_from, target_account_id, valid_to) VALUES
    ('Boulderhalle Kiefer', v_giro, -17.40, 'month', 1, t - 100, t - 100, NULL, NULL),
    ('Hörspielwolke',      v_card,  -9.10, 'month', 1, t - 100, t - 100, NULL, NULL),
    ('Bastelbox Plus',     v_card, -41.90, 'year',  1, t - 100, t - 100, NULL, NULL),
    ('Comicheft Saison',   v_giro, -24.60, 'month', 3, t - 100, t - 100, NULL, NULL),
    ('Segelverein Esche',  v_giro, -38.00, 'month', 1, t - 100, t - 100, NULL, NULL),
    ('Planetenkurs',       v_giro, -38.01, 'month', 1, t - 100, t - 100, NULL, NULL),
    ('Miete Wohnung',      v_giro, -27.30, 'month', 1, t - 100, t - 100, NULL, NULL),
    ('Gastro-Abo',         v_giro,  -5.15, 'month', 1, t - 100, t - 100, NULL, NULL),
    ('Depotentgelt',       v_giro, -57.40, 'month', 1, t - 100, t - 100, NULL, NULL),
    ('Kim-Abo',            v_kid,   -4.90, 'month', 1, t - 100, t - 100, NULL, NULL),
    ('Sparen Karte',       v_giro, -33.00, 'month', 1, t - 100, t - 100, v_card, NULL),
    ('Nebenjob',           v_giro,  72.50, 'month', 1, t - 100, t - 100, NULL, NULL),
    ('Beendet-Abo',        v_giro,  -2.70, 'month', 1, t - 100, t - 100, NULL, t - 10),
    ('Reise-Abo',          v_nok,  -72.00, 'month', 1, t - 100, t - 100, NULL, NULL);
  UPDATE core.config SET value = '38' WHERE package = 'finance' AND category = 'finance' AND key = 'subscriptions_max_monthly';
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from)
    VALUES ('Kontoführung', v_giro, -2.95, 'month', t - 100, t - 100) RETURNING id INTO r_konto;
  v_ins := finance.fn_create_insurance(jsonb_build_object('name', 'Haftpflicht Esche', 'insurance_type', 'liability',
            'premium_amount', 7.35, 'schedule_unit', 'month', 'first_payment_date', (t + 8)::text, 'debit_account_id', v_giro));
  IF (v_ins->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'setup Versicherung: %', v_ins; END IF;
  -- gebuchte Gebuehren: 1,65 zaehlt; aelter als 12 Monate nicht; Termin der Kette Kontofuehrung nicht; Kinder-Konto nicht
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category) VALUES
    (v_giro, -1.65, t - 20, 'fee'), (v_giro, -2.40, t - 400, 'fee'), (v_kid, -0.55, t - 20, 'fee');
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date)
    VALUES (v_giro, -2.95, t - 40, 'fee', r_konto, t - 40);

  -- (1)-(3) Bestand, Jahreswerte, Summen
  ov := finance.fn_subscription_overview();
  SELECT array_agg(e->>'name' ORDER BY i) INTO v_names FROM jsonb_array_elements(ov->'abos') WITH ORDINALITY x(e, i);
  IF v_names IS DISTINCT FROM ARRAY['Segelverein Esche', 'Boulderhalle Kiefer', 'Hörspielwolke', 'Comicheft Saison', 'Gastro-Abo',
                                    'Bastelbox Plus', 'Reise-Abo'] THEN
    RAISE EXCEPTION 'FAIL [1 Abos]: %', v_names; END IF;
  SELECT array_agg(COALESCE(e->>'name', e->>'kind') ORDER BY i) INTO v_names FROM jsonb_array_elements(ov->'fees') WITH ORDINALITY x(e, i);
  IF v_names IS DISTINCT FROM ARRAY['Depotentgelt', 'Kontoführung', 'fee_booked'] THEN RAISE EXCEPTION 'FAIL [2 Gebuehren]: %', v_names; END IF;
  IF (ov->'fees'->2->>'amount')::numeric <> 1.65 OR (ov->'fees'->2->>'account_id')::int <> v_giro OR ov->'fees'->2->>'per' <> 'window' THEN
    RAISE EXCEPTION 'FAIL [2 gebucht]: %', ov->'fees'->2; END IF;
  IF (ov->'abos'->3->>'annual')::numeric <> 98.40 OR (ov->'abos'->3->>'per') <> 'quarter'
     OR (ov->'abos'->5->>'annual')::numeric <> 41.90 OR (ov->'abos'->5->>'per') <> 'year'
     OR (ov->'abos'->1->>'annual')::numeric <> 208.80 OR (ov->'abos'->1->>'amount')::numeric <> 17.40
     OR (ov->'abos'->6->>'fx_gap')::boolean IS NOT TRUE OR ov->'abos'->6->>'annual_eur' IS NOT NULL
     OR (ov->'abos'->6->>'currency') <> 'NOK' THEN
    RAISE EXCEPTION 'FAIL [3 Jahreswerte]: %', ov->'abos'; END IF;
  IF (ov->>'abo_count')::int <> 7 OR (ov->>'fee_count')::int <> 3 OR (ov->>'count')::int <> 10
     OR (ov->>'abo_year')::numeric <> 976.10 OR (ov->>'fee_year')::numeric <> 725.85 OR (ov->>'total_year')::numeric <> 1701.95
     OR (ov->>'fx_gap')::int <> 1 OR (ov->>'kids_excluded')::boolean IS NOT TRUE OR (ov->>'window_months')::int <> 12 THEN
    RAISE EXCEPTION 'FAIL [3 Summen]: %', ov - 'abos' - 'fees'; END IF;

  -- (5) Karte: 10 Eintraege, Bild mit 7 (Depotentgelt, Segelverein, Boulderhalle, Hörspielwolke, Comicheft, Gastro, Bastelbox)
  c := finance.fn_subscription_card(ov);
  pic := c->'card'->'picture';
  IF pic->>'template' <> 'list' OR jsonb_array_length(pic->'data'->'groups') <> 2
     OR jsonb_array_length(pic->'data'->'groups'->0->'rows') <> 6 OR jsonb_array_length(pic->'data'->'groups'->1->'rows') <> 1
     OR pic->'data'->'groups'->1->'rows'->0->>'name' <> 'Depotentgelt'
     OR pic->'data'->'groups'->0->'sum'->>'value' <> 'finance.subscriptions.group_sum_all'
     OR pic->'data'->'groups'->1->'sum'->>'value' <> 'finance.subscriptions.group_sum_all'
     OR pic->'data'->'groups'->0->'label'->>'value' <> 'finance.subscriptions.group_abos'
     OR pic->'data'->'more'->>'value' <> 'finance.subscriptions.pic_more'
     OR (pic->'data'->'more'->'params'->'n'->>'value')::int <> 3
     OR pic->'data'->'title'->>'value' <> 'finance.subscriptions.pic_title_fees'
     OR (pic->'data'->'headline'->>'value')::numeric <> 1701.95
     OR pic->'data'->'headline_note'->>'value' <> 'core.list.without_kids'
     OR pic->'data'->'headline_note'->'params'->'note'->>'value' <> 'finance.subscriptions.pic_note_fx_one'
     OR pic->'data'->'groups'->0->'rows'->0->>'symbol' <> finance.fn_list_symbol('recurring', 'expense')
     OR pic->'caption'->>'key' <> 'finance.subscriptions.caption_kids'
     OR c->'options'->0->>'key' <> 'help' OR (c->>'has_fees')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'FAIL [5 Bild]: %', c; END IF;
  -- Text-Fassung: Zeile darunter + Kopf Abos + 7 + Kopf Gebuehren + 3 + 🧪 = 14 Zeilen; Zeile ohne Kurs mit eigenem Satz
  IF jsonb_array_length(c->'card'->'lines') <> 14 OR c->'card'->'lines'->0->>'key' <> 'finance.subscriptions.caption_kids'
     OR c->'card'->'lines'->1->>'kind' <> 'label' OR c->'card'->'lines'->13->>'key' <> 'finance.subscriptions.rule_hint'
     OR c->'card'->'lines'->8->>'key' <> 'finance.subscriptions.row_line_fx'
     OR c->'card'->'lines'->12->'params'->'name'->>'value' <> 'finance.subscriptions.fee_booked_name'
     OR c->'card'->'lines'->12->'params'->'per'->>'value' <> 'finance.subscriptions.per_window' THEN
    RAISE EXCEPTION 'FAIL [5 Text]: %', c->'card'->'lines'; END IF;
  -- alles passt ins Bild: gebuchte Gebuehr mit eigenem Zeichen, Zeile ohne Kurs mit Marke, Band ohne „alle“, kein more
  c := finance.fn_subscription_card(jsonb_build_object('abos', jsonb_build_array(ov->'abos'->0, ov->'abos'->6),
         'fees', jsonb_build_array(ov->'fees'->1, ov->'fees'->2), 'abo_count', 2, 'fee_count', 2, 'count', 4,
         'abo_year', 456, 'fee_year', 37.05, 'total_year', 493.05, 'fx_gap', 1, 'kids_excluded', false, 'window_months', 12));
  IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(c->'card'->'picture'->'data'->'groups'->1->'rows') r
                  WHERE r->>'symbol' = finance.fn_list_symbol('transaction', 'fee'))
     OR c->'card'->'picture'->'data' ? 'more'
     OR c->'card'->'picture'->'data'->'groups'->0->'sum'->>'value' <> 'finance.subscriptions.group_sum'
     OR c->'card'->'picture'->'data'->'headline_note'->>'value' <> 'finance.subscriptions.pic_note_fx_one'
     OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(c->'card'->'picture'->'data'->'groups'->0->'rows') r
                     WHERE r->'flag'->'text'->>'value' = 'finance.subscriptions.flag_fx') THEN
    RAISE EXCEPTION 'FAIL [5 Zeichen/ohne Rest]: %', c->'card'->'picture'; END IF;
  -- Abschnitt ganz ohne Kurs: Kopf und Band ohne Summe (nicht 0,00 €)
  c := finance.fn_subscription_card(jsonb_build_object('abos', jsonb_build_array(ov->'abos'->6), 'fees', jsonb_build_array(ov->'fees'->1),
         'abo_count', 1, 'fee_count', 1, 'count', 2, 'abo_year', 0, 'fee_year', 35.40, 'total_year', 35.40, 'fx_gap', 1,
         'kids_excluded', false, 'window_months', 12));
  IF c->'card'->'lines'->1->>'key' <> 'finance.subscriptions.group_abos' OR c->'card'->'lines'->1 ? 'params'
     OR c->'card'->'picture'->'data'->'groups'->0 ? 'sum' OR NOT (c->'card'->'picture'->'data'->'groups'->1 ? 'sum') THEN
    RAISE EXCEPTION 'FAIL [5 ohne Kurs]: %', c->'card'; END IF;
  -- eine Gruppe -> ohne Ueberschrift und Band; unter list_min_rows kein Bild
  c := finance.fn_subscription_card(jsonb_build_object('abos', jsonb_build_array(ov->'abos'->0, ov->'abos'->1), 'fees', '[]'::jsonb,
         'abo_count', 2, 'fee_count', 0, 'count', 2, 'abo_year', 664.80, 'fee_year', 0, 'total_year', 664.80, 'fx_gap', 0,
         'kids_excluded', false, 'window_months', 12));
  IF c->'card'->'picture'->'data'->'groups'->0 ? 'label' OR c->'card'->'picture'->'data'->'groups'->0 ? 'sum'
     OR c->'card'->'picture'->'data'->'title'->>'value' <> 'finance.subscriptions.pic_title'
     OR c->'card'->'picture'->'data'->'headline_note'->>'value' <> 'finance.subscriptions.pic_note'
     OR c->'card'->'picture'->'caption'->>'key' <> 'finance.subscriptions.caption'
     OR c->'card'->'lines'->0->'params'->'what'->>'value' <> 'finance.subscriptions.count_abo_other'
     OR (c->>'has_fees')::boolean THEN
    RAISE EXCEPTION 'FAIL [5 eine Gruppe]: %', c; END IF;
  c := finance.fn_subscription_card(jsonb_build_object('abos', jsonb_build_array(ov->'abos'->0), 'fees', '[]'::jsonb,
         'abo_count', 1, 'fee_count', 0, 'count', 1, 'abo_year', 456, 'fee_year', 0, 'total_year', 456, 'fx_gap', 0,
         'kids_excluded', false, 'window_months', 12));
  IF c->'card' ? 'picture' OR jsonb_array_length(c->'card'->'lines') <> 4
     OR c->'card'->'lines'->0->'params'->'what'->>'value' <> 'finance.subscriptions.count_abo_one' THEN
    RAISE EXCEPTION 'FAIL [5 ohne Bild]: %', c; END IF;

  -- (4) Grenze aus der Config
  UPDATE core.config SET value = '25' WHERE package = 'finance' AND category = 'finance' AND key = 'subscriptions_max_monthly';
  ov := finance.fn_subscription_overview();
  IF (ov->>'abo_count')::int <> 6 OR EXISTS (SELECT 1 FROM jsonb_array_elements(ov->'abos') e WHERE e->>'name' = 'Segelverein Esche') THEN
    RAISE EXCEPTION 'FAIL [4 Config]: %', ov->'abos'; END IF;
  RAISE NOTICE 'PASS fn_subscription_overview [Abo-Regeln, Gebuehren, Jahreswerte, Fremdwaehrung, Summen, Config, Karte]';
END $$;
ROLLBACK;
