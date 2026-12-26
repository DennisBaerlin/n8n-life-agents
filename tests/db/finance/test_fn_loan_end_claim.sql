-- tests/db/finance/test_fn_loan_end_claim.sql
-- Kredit laeuft aus: fn_loan_end_due (Faelligkeit), fn_loan_end_claim (Nachricht + Merker), fn_advisor_ask_data (Knopf-Daten).
--   [1] Fenster: letzte Rate in [heute, heute + N Monate] faellig, danach nicht; Schlussrate am Stichtag nicht.
--   [2] Kind -> nie; Partner und Haushalt -> ja; may_refinance -> nie; Schlussrate ohne Zinsbindung -> ja; pausiert -> nie.
--   [3] Claim: genau einmal je Kredit; zwei Kredite = zwei Eintraege, ein Budget-Platz; verschobenes Ende -> keine zweite.
--   [4] abgeschaltet -> nichts, kein Merker, kein Budget; Owner ohne Telegram-Kopplung -> dasselbe.
--   [5] Budget voll -> nichts gemerkt, Folgetag gemeldet; Pause -> nichts gemerkt.
--   [6] fn_advisor_ask_data: nur typisierte Felder; ausserhalb, anderes Thema, kaputter Bezug -> NULL.
--   [7] finance_rw fuehrt den Claim aus (Owner-Suche ohne Schema agent).
-- db_test hat kein seed_data -> family + Registry self-seeden. Werte erfunden. Self-contained (BEGIN..ROLLBACK).
BEGIN;
CREATE FUNCTION pg_temp.loan(p_name text, p_giro int, p_bal numeric, p_rate numeric, p_first date,
    p_borrower text DEFAULT NULL, p_term date DEFAULT NULL, p_fixed date DEFAULT NULL, p_int numeric DEFAULT 0) RETURNS int
LANGUAGE sql AS $$
    SELECT (finance.fn_create_loan(jsonb_strip_nulls(jsonb_build_object('name', p_name, 'lender', 'Beispielbank',
        'current_balance', p_bal, 'interest_rate', p_int, 'monthly_annuity', p_rate, 'first_payment_date', p_first::text,
        'debit_account_id', p_giro, 'borrower_person_id', p_borrower, 'term_end_date', p_term::text,
        'interest_rate_fixed_until', p_fixed::text)))->>'loan_id')::int;
$$;
CREATE FUNCTION pg_temp.ids(r jsonb) RETURNS int[] LANGUAGE sql AS $$
    SELECT COALESCE(array_agg((e->>'loan_id')::int ORDER BY o), '{}') FROM jsonb_array_elements(r) WITH ORDINALITY x(e, o);
$$;
CREATE FUNCTION pg_temp.latched(p_id int) RETURNS boolean LANGUAGE sql AS $$
    SELECT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'finance:loan_end' AND key = p_id::text AND state = 'fired');
$$;

DO $$
DECLARE
  t date := core.fn_today();
  v_giro int; a int; b int; c int; d int; e int; f int; g int; h int; v_r jsonb; v_ids int[]; v_open date;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'loan_end fixture', NULL, 'lazy', E'## fam',
          jsonb_build_object('managed_by','agent','facts', jsonb_build_object('persons', jsonb_build_array(
            jsonb_build_object('person_id','__le_owner__','first_name','Olli','last_name','Muster','role','owner',
                               'birth_date','1980-01-01','telegram_user_id',7501,'as_of','2026-10-23'),
            jsonb_build_object('person_id','__le_partner__','first_name','Petra','last_name','Muster','role','partner',
                               'birth_date','1982-01-01','telegram_user_id',7502,'as_of','2026-10-23'),
            jsonb_build_object('person_id','__le_child__','first_name','Kim','last_name','Muster','role','child',
                               'birth_date','2012-01-01','as_of','2026-10-23')))))
  ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;
  INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_loan_end', 'finance', 'household', true)
  ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope, default_enabled = excluded.default_enabled;
  INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'remind_loan_end', 'true')
  ON CONFLICT (category, key) DO UPDATE SET value = 'true';
  UPDATE core.config SET value = '2' WHERE category = 'finance' AND key = 'loan_end_notice_months';
  UPDATE core.config SET value = default_value WHERE category = 'general' AND key IN ('proactive_daily_max', 'proactive_age_days');
  DELETE FROM core.proactive_budget; DELETE FROM core.proactive_deferred; DELETE FROM agent.reminder_pause;
  v_giro := (finance.fn_create_account('{"name":"__le_giro__","account_type":"cash","currency":"EUR"}'::jsonb)->>'account_id')::int;

  -- [1] Fenster (0 %, Rate 300): a endet in ~1 Monat, b in ~4 Monaten
  a := pg_temp.loan('__le_a__', v_giro, 500, 300, t + 5);
  b := pg_temp.loan('__le_b__', v_giro, 1400, 300, t + 5);
  IF finance.fn_loan_end_due(a, t) IS NULL OR finance.fn_loan_end_due(b, t) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [1a] Fenster: % / %', finance.fn_loan_end_due(a, t), finance.fn_loan_end_due(b, t); END IF;
  v_r := finance.fn_loan_runoff(a, t);
  IF finance.fn_loan_end_due(a, (v_r->>'last_due')::date) IS NULL THEN RAISE EXCEPTION 'FAIL [1b] letzte Rate heute (full)'; END IF;
  -- erster Tag, von dem aus zwei Monate bis zur letzten Rate reichen (31.01. minus 2 Monate waere der 30.11., plus 2 Monate nur der 30.01.)
  v_open := (SELECT min(x)::date FROM generate_series((v_r->>'last_due')::date - 65, (v_r->>'last_due')::date, interval '1 day') x
              WHERE (x + interval '2 months')::date >= (v_r->>'last_due')::date);
  IF finance.fn_loan_end_due(a, v_open) IS NULL THEN
    RAISE EXCEPTION 'FAIL [1c] Grenze heute + 2 Monate'; END IF;
  IF finance.fn_loan_end_due(a, v_open - 1) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [1d] einen Tag vor dem Fenster'; END IF;
  c := pg_temp.loan('__le_c__', v_giro, 10000, 100, t + 5, NULL, t + 20, NULL, 2);
  IF finance.fn_loan_end_due(c, t) IS NULL THEN RAISE EXCEPTION 'FAIL [1e] Schlussrate ohne Zinsbindung im Fenster'; END IF;
  IF finance.fn_loan_end_due(c, t + 20) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [1f] Schlussrate am Stichtag'; END IF;
  RAISE NOTICE 'PASS [1] Fenster';

  -- [2] Rollen und Lagen
  d := pg_temp.loan('__le_kind__', v_giro, 500, 300, t + 5, '__le_child__');
  e := pg_temp.loan('__le_partner__', v_giro, 500, 300, t + 5, '__le_partner__');
  f := pg_temp.loan('__le_bindung__', v_giro, 10000, 100, t + 5, NULL, t + 20, t + 20, 2);
  g := pg_temp.loan('__le_pause__', v_giro, 500, 300, t + 5);
  UPDATE finance.loans SET status = 'paused' WHERE id = g;
  IF finance.fn_loan_end_due(d, t) IS NOT NULL OR finance.fn_loan_end_due(e, t) IS NULL
     OR finance.fn_loan_end_due(f, t) IS NOT NULL OR finance.fn_loan_end_due(g, t) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [2] Kind/Partner/may_refinance/pausiert'; END IF;
  RAISE NOTICE 'PASS [2] Rollen und Lagen';

  -- [3] Claim: a, c, e faellig, ein Budget-Platz
  v_r := finance.fn_loan_end_claim(t);
  v_ids := pg_temp.ids(v_r);
  IF NOT (v_ids @> ARRAY[a, c, e] AND ARRAY[a, c, e] @> v_ids) OR NOT pg_temp.latched(a) OR NOT pg_temp.latched(c)
     OR (v_r->0->>'chat_id')::bigint IS DISTINCT FROM 7501 OR v_r->0->'runoff'->>'end_kind' IS NULL
     OR (SELECT count(*) FROM core.proactive_budget) <> 1 THEN
    RAISE EXCEPTION 'FAIL [3a] Claim: % / budget %', v_r, (SELECT count(*) FROM core.proactive_budget); END IF;
  IF finance.fn_loan_end_claim(t) <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [3b] zweiter Lauf'; END IF;
  UPDATE finance.recurring_payments SET amount = -250 WHERE id = (SELECT recurring_payment_id FROM finance.loans WHERE id = a);
  IF finance.fn_loan_end_claim(t) <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [3c] verschobenes Ende meldet nicht noch einmal'; END IF;
  RAISE NOTICE 'PASS [3] Claim einmal je Kredit';

  -- [4] abgeschaltet / ohne Kopplung
  DELETE FROM core.notification_state WHERE source = 'finance:loan_end';
  DELETE FROM core.proactive_budget;
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'remind_loan_end';
  IF finance.fn_loan_end_claim(t) <> '[]'::jsonb OR pg_temp.latched(a) OR EXISTS (SELECT 1 FROM core.proactive_budget) THEN
    RAISE EXCEPTION 'FAIL [4a] abgeschaltet'; END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'remind_loan_end';
  UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,0}', (metadata->'facts'->'persons'->0) - 'telegram_user_id')
   WHERE name = 'family';
  IF finance.fn_loan_end_claim(t) <> '[]'::jsonb OR pg_temp.latched(a) OR EXISTS (SELECT 1 FROM core.proactive_budget) THEN
    RAISE EXCEPTION 'FAIL [4b] Owner ohne Telegram'; END IF;
  UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,0,telegram_user_id}', '7501') WHERE name = 'family';
  RAISE NOTICE 'PASS [4] abgeschaltet / ohne Kopplung';

  -- [5] Budget voll -> Folgetag; Pause
  PERFORM core.fn_proactive_claim(NULL, 'x1', 'normal'); PERFORM core.fn_proactive_claim(NULL, 'x2', 'normal');
  IF finance.fn_loan_end_claim(t) <> '[]'::jsonb OR pg_temp.latched(a) THEN RAISE EXCEPTION 'FAIL [5a] Budget voll'; END IF;
  UPDATE core.proactive_budget SET day = day - 1;
  IF cardinality(pg_temp.ids(finance.fn_loan_end_claim(t))) <> 3 THEN RAISE EXCEPTION 'FAIL [5b] Folgetag'; END IF;
  DELETE FROM core.notification_state WHERE source = 'finance:loan_end';
  DELETE FROM core.proactive_budget;
  INSERT INTO agent.reminder_pause (person_id, until_date) VALUES ('__le_owner__', t + 3);
  IF finance.fn_loan_end_claim(t) <> '[]'::jsonb OR pg_temp.latched(a) THEN RAISE EXCEPTION 'FAIL [5c] Pause'; END IF;
  DELETE FROM agent.reminder_pause;
  RAISE NOTICE 'PASS [5] Budget und Pause';

  -- [6] Knopf-Daten
  v_r := finance.fn_advisor_ask_data('loan_end', e::text, '7501');
  IF v_r->>'kind' IS DISTINCT FROM 'loan_end' OR v_r->>'end_kind' IS DISTINCT FROM 'full'
     OR (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(v_r) k)
        IS DISTINCT FROM ARRAY['currency', 'end_kind', 'final_missing_eur', 'free_eur', 'free_from', 'kind', 'last_amount', 'last_due', 'monthly_freed']
     OR (v_r->>'monthly_freed')::numeric IS DISTINCT FROM 300 THEN
    RAISE EXCEPTION 'FAIL [6a] Knopf-Daten: %', v_r; END IF;
  IF finance.fn_advisor_ask_data('loan_end', b::text, '7501') IS NOT NULL OR finance.fn_advisor_ask_data('other', e::text, '7501') IS NOT NULL
     OR finance.fn_advisor_ask_data('loan_end', 'x1', '7501') IS NOT NULL OR finance.fn_advisor_ask_data('loan_end', d::text, '7501') IS NOT NULL
     OR finance.fn_advisor_ask_data('loan_end', '999999', '7501') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [6b] NULL-Faelle'; END IF;
  RAISE NOTICE 'PASS [6] Knopf-Daten';

  -- [7] Rollen
  DELETE FROM core.notification_state WHERE source = 'finance:loan_end';
  DELETE FROM core.proactive_budget;
  SET LOCAL ROLE finance_rw;
  v_r := finance.fn_loan_end_claim(t);
  RESET ROLE;
  IF cardinality(pg_temp.ids(v_r)) <> 3 THEN RAISE EXCEPTION 'FAIL [7] finance_rw: %', v_r; END IF;
  SET LOCAL ROLE finance_ro;
  PERFORM finance.fn_advisor_ask_data('loan_end', e::text, '7501');
  RESET ROLE;
  RAISE NOTICE 'PASS [7] Rollen';
END $$;
ROLLBACK;
