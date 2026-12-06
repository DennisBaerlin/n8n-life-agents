-- tests/db/finance/test_fn_advisor_alert_prompt.sql
-- finance.fn_advisor_alert_prompt + finance.fn_account_short_picture + finance.fn_prompt_answer_account_short:
--   * nur account_coverage oder savings_funding mit picture_values -> Frage account_short, sonst NULL;
--   * Text-Fassung = die Saetze des Punkts; Zusatz-Knoepfe Lösungen zeigen (plan:ask) + Abschalten (cron_off:drift_check);
--   * Bild: Marke ins Minus (alert) bzw. unter dem Puffer (warn), Umbuchen-Zeile nur mit Vorschlag, Caption-Key je Fall;
--     ohne Kontoauszug ohne Puffer-Zeile; savings_funding mit eigenem Titel;
--   * answer_fn kennt keine Option.
-- Werte erfunden. BEGIN..ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  v_pv jsonb := jsonb_build_object('account_id', 7, 'account_label', '🏦 Haushaltskonto', 'currency', 'EUR', 'min', -100,
      'min_date', '2026-12-27', 'short_date', '2026-12-06', 'single', false, 'buffer', 80, 'shortfall', 180,
      'default_buffer', false, 'provisional', false,
      'suggestion', jsonb_build_object('amount', 200, 'by_date', '2026-12-04', 'from_account_label', '🐷 Tagesgeld'));
  v_alert jsonb;
  r jsonb; p jsonb;
BEGIN
  v_alert := jsonb_build_object('kind', 'account_coverage', 'metric_key', 'account_coverage:7', 'picture_values', v_pv,
      'msg', jsonb_build_array(core.fn_ui_tpl('finance.advisor.account_coverage', jsonb_build_object('account', '🏦 Haushaltskonto')),
                               core.fn_ui_tpl('finance.advisor.account_coverage_suggest', '{}'::jsonb)));
  r := finance.fn_advisor_alert_prompt(v_alert, '111');
  p := r->'card'->'picture';
  IF r->>'kind' <> 'account_short' OR jsonb_array_length(r->'options') <> 0
     OR r->'card'->'lines'->0->>'key' <> 'finance.advisor.account_coverage' OR r->'card'->'lines'->0->>'kind' <> 'warning'
     OR jsonb_array_length(r->'card'->'lines') <> 2
     OR r->'card'->'extra_buttons'->0->>'data' <> 'plan:ask:finance:account_short:7'
     OR r->'card'->'extra_buttons'->1->>'data' <> 'cron_off:drift_check'
     OR (r->'payload'->>'account_id')::int <> 7 THEN
    RAISE EXCEPTION 'FAIL [1 Frage]: %', r; END IF;
  IF p->>'template' <> 'progress' OR p->'caption'->>'key' <> 'finance.account_short.caption_move'
     OR jsonb_array_length(p->'data'->'rows') <> 2 OR p->'data'->'rows'->0->'flag'->>'tone' <> 'alert'
     OR p->'data'->'headline' <> core.fn_ui_money(-100, 'EUR')
     OR p->'data'->'rows'->1->'value' <> core.fn_ui_money(200, 'EUR') OR p->'data'->'rows'->1->>'symbol' <> '🐷' THEN
    RAISE EXCEPTION 'FAIL [1 Bild]: %', p; END IF;

  -- nur unter dem Puffer, ohne Vorschlag, erster Fehltag = tiefster Tag
  p := finance.fn_account_short_picture('account_coverage', v_pv || jsonb_build_object('min', 40, 'single', true, 'suggestion', NULL));
  IF p->'caption'->>'key' <> 'finance.account_short.caption_single' OR jsonb_array_length(p->'data'->'rows') <> 1
     OR p->'data'->'rows'->0->'flag'->>'tone' <> 'warn' OR p->'data'->'rows'->0->'detail'->>'value' <> 'finance.account_short.row_buffer_gone_on' THEN
    RAISE EXCEPTION 'FAIL [2 ohne Vorschlag]: %', p; END IF;
  -- ohne Kontoauszug: keine Puffer-Zeile, Caption = Hinweis-Satz mit Fehlbetrag
  p := finance.fn_account_short_picture('account_coverage', v_pv || jsonb_build_object('has_history', false, 'min', -60));
  IF p->'caption'->>'key' <> 'finance.hint.account_short' OR p->'caption'->'params'->'amount' <> core.fn_ui_money(60, 'EUR')
     OR p->'data'->'rows'->0->'name'->>'value' <> 'finance.account_short.row_no_statement' THEN
    RAISE EXCEPTION 'FAIL [3 ohne Kontoauszug]: %', p; END IF;
  -- Sparkonto reicht nicht
  p := finance.fn_account_short_picture('savings_funding', jsonb_build_object('account_label', '🐷 Sparkonto Urlaub', 'currency', 'EUR',
         'min', -40, 'min_date', '2027-04-01', 'runs_out_on', '2027-03-15'));
  IF p->'data'->'title'->>'value' <> 'finance.account_short.pic_title_funding' OR p->'caption'->>'key' <> 'finance.hint.funding_runs_out' THEN
    RAISE EXCEPTION 'FAIL [4 Sparkonto]: %', p; END IF;
  -- Sparkonto ohne Minus: kein Puffer, keine Marke (der Titel sagt es schon); rechts der niedrigste Kontostand statt des Datums
  p := finance.fn_account_short_picture('savings_funding', jsonb_build_object('account_label', '🐷 Sparkonto Urlaub', 'currency', 'EUR',
         'min', 10, 'min_date', '2027-04-01', 'runs_out_on', '2027-03-15'));
  IF jsonb_typeof(p->'data'->'rows'->0->'flag') IS DISTINCT FROM 'null' AND p->'data'->'rows'->0 ? 'flag'
     OR p->'data'->'rows'->0->'value' <> core.fn_ui_money(10, 'EUR') THEN
    RAISE EXCEPTION 'FAIL [4b Sparkonto ohne Minus]: %', p; END IF;
  -- Symbol aus dem Label: Zeichen vorn -> Zeichen, sonst Ersatz
  IF finance.fn_account_label_symbol('🐷 Tagesgeld', '💸') <> '🐷' OR finance.fn_account_label_symbol('Tagesgeld 🐷', '💸') <> '💸'
     OR finance.fn_account_label_symbol(NULL, '💸') <> '💸' THEN
    RAISE EXCEPTION 'FAIL [4c Symbol]'; END IF;

  -- 4d Berater-Punkt savings_funding: dieselbe Bild-Frage mit dem Sparkonto-Bild und eigenem Loesungen-Thema
  r := finance.fn_advisor_alert_prompt(jsonb_build_object('kind', 'savings_funding', 'metric_key', 'savings_funding:9',
         'picture_values', jsonb_build_object('account_id', 9, 'account_label', '🐷 Sparkonto Urlaub', 'currency', 'EUR',
             'min', -40, 'min_date', '2027-04-01', 'runs_out_on', '2027-03-15'),
         'msg', jsonb_build_array(core.fn_ui_tpl('finance.advisor.savings_funding', '{}'::jsonb))), '111');
  IF r->>'kind' <> 'account_short' OR r->'card'->'picture'->'data'->'title'->>'value' <> 'finance.account_short.pic_title_funding'
     OR r->'card'->'lines'->0->>'key' <> 'finance.advisor.savings_funding'
     OR r->'card'->'extra_buttons'->0->>'data' <> 'plan:ask:finance:savings_funding:9'
     OR r->'card'->'extra_buttons'->1->>'data' <> 'cron_off:drift_check' OR (r->'payload'->>'account_id')::int <> 9 THEN
    RAISE EXCEPTION 'FAIL [4d savings_funding]: %', r; END IF;

  -- 4e Plan-Luecken: Karte ohne Bild mit Plan-Knopf; nur Notreserve (plan_button false) -> NULL
  r := finance.fn_advisor_alert_prompt(jsonb_build_object('kind', 'plan_gaps', 'metric_key', 'plan_gaps', 'plan_button', true,
         'msg', jsonb_build_array(core.fn_ui_tpl('finance.advisor.plan_gaps_open', '{}'::jsonb))), '111');
  IF r->>'kind' <> 'account_short' OR r->'card' ? 'picture' OR r->'card'->'lines'->0->>'key' <> 'finance.advisor.plan_gaps_open'
     OR r->'card'->'extra_buttons'->0->>'data' <> 'plan:finance'
     OR r->'card'->'extra_buttons'->0->>'label_key' <> 'finance.advisor.btn_plan_resume'
     OR r->'card'->'extra_buttons'->1->>'data' <> 'cron_off:drift_check' THEN
    RAISE EXCEPTION 'FAIL [4e plan_gaps]: %', r; END IF;
  IF finance.fn_advisor_alert_prompt(jsonb_build_object('kind', 'plan_gaps', 'plan_button', false, 'msg', '[]'::jsonb), '111') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [4e nur Notreserve -> NULL]'; END IF;

  -- andere Punkte und fehlende Bild-Werte -> NULL
  IF finance.fn_advisor_alert_prompt(jsonb_build_object('kind', 'savings_pace', 'picture_values', v_pv), '111') IS NOT NULL
     OR finance.fn_advisor_alert_prompt(v_alert - 'picture_values', '111') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [5 NULL]'; END IF;
  IF finance.fn_prompt_answer_account_short('{"key":"x"}'::jsonb)->>'reason' <> 'unknown_option' THEN RAISE EXCEPTION 'FAIL [6 answer_fn]'; END IF;
  RAISE NOTICE 'PASS [fn_advisor_alert_prompt: Frage, Bild je Fall, ohne Auszug, Sparkonto, NULL, answer_fn]';
END $$;

ROLLBACK;
