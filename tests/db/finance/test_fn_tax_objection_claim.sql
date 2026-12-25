-- tests/db/finance/test_fn_tax_objection_claim.sql
-- Erinnerung an die Einspruchsfrist (finance.fn_tax_objection_claim). Bescheid vom 08.03.2027 -> Frist 12.04.2027.
--   [1] 8 Tage vorher nichts, 7 Tage vorher ja, zweiter Lauf nichts.
--   [2] ausgefallener Lauf: am letzten Tag der Frist noch, danach nie.
--   [3] abgeschaltet bzw. Owner ohne Telegram-Kopplung: nichts, kein Merker, kein Budget; nach dem Einschalten kommt sie noch.
--   [4] ersetzter Bescheid nie, der neue zu seiner eigenen Frist; anderes Jahr, andere Person, andere Art ersetzen nicht.
--   [5] nie am Tag des Einlesens, am naechsten Tag ja.
--   [6] gleiche Frist = eine Nachricht mit einer Zeile je Bescheid, verschiedene Fristen = zwei; Name nur beim Einzelbescheid.
--   [7] Pause und volles Tagesbudget halten eine Frist nicht auf; finance_rw fuehrt den Claim aus.
--   [8] Senden gescheitert (nicht festgeschrieben): der naechste Lauf sendet; festgeschrieben: nie wieder.
-- Werte erfunden. Self-contained (BEGIN..ROLLBACK).
BEGIN;
CREATE FUNCTION pg_temp.tax(p_date date, p_year int DEFAULT 2025, p_person text DEFAULT NULL, p_kind text DEFAULT 'income_tax',
                            p_read timestamptz DEFAULT '2027-01-15 12:00') RETURNS int
LANGUAGE sql AS $$
    INSERT INTO finance.tax_assessments (kind, tax_year, person_id, assessment_date, assessed_total, paid_total, refunded_total, created_at)
    SELECT p_kind, CASE WHEN p_kind = 'income_tax' THEN p_year END, p_person, p_date, x.a, x.a, CASE WHEN x.a IS NOT NULL THEN 0 END, p_read
    FROM (SELECT CASE WHEN p_kind = 'income_tax' THEN 1000 END AS a) x
    RETURNING id;
$$;
CREATE FUNCTION pg_temp.ids(r jsonb) RETURNS int[] LANGUAGE sql AS $$
    SELECT COALESCE(array_agg(i::int ORDER BY i::int), '{}') FROM jsonb_array_elements(r) e, jsonb_array_elements_text(e->'assessment_ids') i;
$$;
CREATE FUNCTION pg_temp.latched(p_id int) RETURNS boolean LANGUAGE sql AS $$
    SELECT EXISTS (SELECT 1 FROM core.notification_state WHERE source = 'finance:tax_objection' AND key = p_id::text AND state = 'fired');
$$;
CREATE FUNCTION pg_temp.fresh() RETURNS void LANGUAGE sql AS $$
    DELETE FROM finance.tax_assessments;
    DELETE FROM core.notification_state WHERE source = 'finance:tax_objection';
    DELETE FROM core.proactive_budget;
$$;

DO $$
DECLARE
  c_none CONSTANT jsonb := '[]'::jsonb;
  c_dl   CONSTANT date := DATE '2027-04-12';
  a int; b int; c int; d int; v_r jsonb;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'tax_objection fixture', NULL, 'lazy', E'## fam',
          jsonb_build_object('managed_by','agent','facts', jsonb_build_object('persons', jsonb_build_array(
            jsonb_build_object('person_id','__to_owner__','first_name','Olli','last_name','Muster','role','owner',
                               'birth_date','1980-01-01','telegram_user_id',7601,'as_of','2026-10-23'),
            jsonb_build_object('person_id','__to_partner__','first_name','Petra','last_name','Muster','role','partner',
                               'birth_date','1982-01-01','telegram_user_id',7602,'as_of','2026-10-23')))))
  ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;
  INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_tax_objection', 'finance', 'household', true)
  ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope, default_enabled = excluded.default_enabled;
  INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'remind_tax_objection', 'true')
  ON CONFLICT (category, key) DO UPDATE SET value = 'true';
  UPDATE core.config SET value = '7' WHERE category = 'finance' AND key = 'tax_objection_notice_days';
  UPDATE core.config SET value = default_value WHERE category = 'general' AND key IN ('proactive_daily_max', 'proactive_age_days');
  DELETE FROM core.proactive_deferred; DELETE FROM agent.reminder_pause;
  PERFORM pg_temp.fresh();
  IF finance.fn_tax_objection_deadline(DATE '2027-03-08') <> c_dl THEN RAISE EXCEPTION 'FAIL [0] Frist der Fixture'; END IF;

  -- [1] genau einmal, 7 Tage vorher
  a := pg_temp.tax(DATE '2027-03-08');
  IF finance.fn_tax_objection_claim(c_dl - 8) <> c_none OR pg_temp.latched(a) THEN RAISE EXCEPTION 'FAIL [1a] 8 Tage vorher'; END IF;
  v_r := finance.fn_tax_objection_claim(c_dl - 7);
  IF jsonb_array_length(v_r) <> 1 OR pg_temp.ids(v_r) <> ARRAY[a] OR NOT pg_temp.latched(a) OR (v_r->0->>'chat_id')::bigint IS DISTINCT FROM 7601
     OR (v_r->0->>'deadline')::date IS DISTINCT FROM c_dl THEN RAISE EXCEPTION 'FAIL [1b] 7 Tage vorher: %', v_r; END IF;
  IF v_r->0->'msg'->0->'params'->'date'->>'value' IS DISTINCT FROM c_dl::text
     OR v_r->0->'msg'->1->'params'->>'year' IS DISTINCT FROM '2025'
     OR v_r->0->'msg'->1->'params'->'date'->>'value' IS DISTINCT FROM '2027-03-08'
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_r->0->'msg') m WHERE m->>'kind' IS DISTINCT FROM 'tpl') THEN
    RAISE EXCEPTION 'FAIL [1c] Nachricht: %', v_r; END IF;
  IF finance.fn_tax_objection_claim(c_dl - 7) <> c_none OR finance.fn_tax_objection_claim(c_dl - 3) <> c_none THEN
    RAISE EXCEPTION 'FAIL [1d] zweiter Lauf'; END IF;
  RAISE NOTICE 'PASS [1] genau einmal, 7 Tage vorher';

  -- [2] ausgefallener Lauf
  PERFORM pg_temp.fresh();
  a := pg_temp.tax(DATE '2027-03-08');
  IF finance.fn_tax_objection_claim(c_dl + 1) <> c_none OR pg_temp.latched(a) THEN RAISE EXCEPTION 'FAIL [2a] nach der Frist'; END IF;
  IF pg_temp.ids(finance.fn_tax_objection_claim(c_dl)) <> ARRAY[a] THEN RAISE EXCEPTION 'FAIL [2b] letzter Tag'; END IF;
  RAISE NOTICE 'PASS [2] nachgeholt bis zum letzten Tag';

  -- [3] abgeschaltet, ohne Kopplung
  PERFORM pg_temp.fresh();
  a := pg_temp.tax(DATE '2027-03-08');
  UPDATE core.config SET value = 'false' WHERE category = 'cron_enable' AND key = 'remind_tax_objection';
  IF finance.fn_tax_objection_claim(c_dl - 7) <> c_none OR pg_temp.latched(a) OR EXISTS (SELECT 1 FROM core.proactive_budget) THEN
    RAISE EXCEPTION 'FAIL [3a] abgeschaltet'; END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'remind_tax_objection';
  UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,0}', (metadata->'facts'->'persons'->0) - 'telegram_user_id')
   WHERE name = 'family';
  IF finance.fn_tax_objection_claim(c_dl - 6) <> c_none OR pg_temp.latched(a) OR EXISTS (SELECT 1 FROM core.proactive_budget) THEN
    RAISE EXCEPTION 'FAIL [3b] Owner ohne Telegram'; END IF;
  UPDATE agent.core_contexts SET metadata = jsonb_set(metadata, '{facts,persons,0,telegram_user_id}', '7601') WHERE name = 'family';
  IF pg_temp.ids(finance.fn_tax_objection_claim(c_dl - 5)) <> ARRAY[a] THEN RAISE EXCEPTION 'FAIL [3c] nach dem Einschalten'; END IF;
  RAISE NOTICE 'PASS [3] abgeschaltet / ohne Kopplung';

  -- [4] ersetzt: b (22.03.) ersetzt a (08.03.)
  PERFORM pg_temp.fresh();
  a := pg_temp.tax(DATE '2027-03-08');
  b := pg_temp.tax(DATE '2027-03-22');
  IF finance.fn_tax_objection_claim(c_dl - 7) <> c_none OR pg_temp.latched(a) THEN RAISE EXCEPTION 'FAIL [4a] ersetzter Bescheid'; END IF;
  IF pg_temp.ids(finance.fn_tax_objection_claim(finance.fn_tax_objection_deadline(DATE '2027-03-22') - 7)) <> ARRAY[b] THEN
    RAISE EXCEPTION 'FAIL [4b] neuer Bescheid'; END IF;
  PERFORM pg_temp.fresh();
  a := pg_temp.tax(DATE '2027-03-08');
  PERFORM pg_temp.tax(DATE '2027-03-22', 2024);
  PERFORM pg_temp.tax(DATE '2027-03-22', 2025, '__to_partner__');
  PERFORM pg_temp.tax(DATE '2027-03-22', NULL, NULL, 'prepayment');
  IF pg_temp.ids(finance.fn_tax_objection_claim(c_dl - 7)) <> ARRAY[a] THEN RAISE EXCEPTION 'FAIL [4c] anderes Jahr/Person/Art'; END IF;
  RAISE NOTICE 'PASS [4] nur der juengste Bescheid';

  -- [5] Tag des Einlesens
  PERFORM pg_temp.fresh();
  a := pg_temp.tax(DATE '2027-03-08', p_read => ((c_dl - 4) + time '09:00')::timestamptz);
  IF finance.fn_tax_objection_claim(c_dl - 4) <> c_none OR pg_temp.latched(a) THEN RAISE EXCEPTION 'FAIL [5a] Tag des Einlesens'; END IF;
  IF pg_temp.ids(finance.fn_tax_objection_claim(c_dl - 3)) <> ARRAY[a] THEN RAISE EXCEPTION 'FAIL [5b] naechster Tag'; END IF;
  RAISE NOTICE 'PASS [5] nie am Tag des Einlesens';

  -- [6] ein Brief mit beiden Bescheiden, dazu ein Einzelbescheid mit derselben und einer mit frueherer Frist
  PERFORM pg_temp.fresh();
  a := pg_temp.tax(DATE '2027-03-08');
  b := pg_temp.tax(DATE '2027-03-08', NULL, NULL, 'prepayment');
  c := pg_temp.tax(DATE '2027-03-08', 2025, '__to_partner__');
  d := pg_temp.tax(DATE '2027-03-04', 2024);
  v_r := finance.fn_tax_objection_claim(c_dl - 5);
  IF jsonb_array_length(v_r) <> 2 OR pg_temp.ids(v_r) <> ARRAY[a, b, c, d] OR pg_temp.ids(jsonb_build_array(v_r->0)) <> ARRAY[d]
     OR jsonb_array_length(v_r->1->'msg') <> 5 OR jsonb_array_length(v_r->0->'msg') <> 3 THEN RAISE EXCEPTION 'FAIL [6a] Buendeln: %', v_r; END IF;
  IF (SELECT array_agg(m->'params'->>'name') FILTER (WHERE m->'params' ? 'name') FROM jsonb_array_elements(v_r->1->'msg') m)
     IS DISTINCT FROM ARRAY['Petra'] THEN RAISE EXCEPTION 'FAIL [6b] Name: %', v_r; END IF;
  IF (SELECT count(*) FROM core.proactive_budget) <> 1 THEN RAISE EXCEPTION 'FAIL [6c] ein Budget-Platz'; END IF;
  RAISE NOTICE 'PASS [6] gleiche Frist = eine Nachricht';

  -- [7] Pause, volles Budget, Rolle
  PERFORM pg_temp.fresh();
  a := pg_temp.tax(DATE '2027-03-08');
  PERFORM core.fn_proactive_claim(NULL, 'x1', 'normal'); PERFORM core.fn_proactive_claim(NULL, 'x2', 'normal');
  INSERT INTO agent.reminder_pause (person_id, until_date) VALUES ('__to_owner__', core.fn_today() + 3);
  SET LOCAL ROLE finance_rw;
  v_r := finance.fn_tax_objection_claim(c_dl - 7);
  RESET ROLE;
  IF pg_temp.ids(v_r) <> ARRAY[a] OR NOT pg_temp.latched(a) THEN RAISE EXCEPTION 'FAIL [7] Pause/Budget/finance_rw: %', v_r; END IF;
  RAISE NOTICE 'PASS [7] Frist wartet nicht, finance_rw';

  -- [8] die Frist des Merkers laeuft ab, solange core.fn_notify_commit nicht gelaufen ist
  UPDATE core.notification_state SET expires_at = now() - interval '1 minute' WHERE source = 'finance:tax_objection' AND expires_at IS NOT NULL;
  IF pg_temp.ids(finance.fn_tax_objection_claim(c_dl - 6)) <> ARRAY[a] THEN RAISE EXCEPTION 'FAIL [8a] nach gescheitertem Senden'; END IF;
  PERFORM core.fn_notify_commit('finance:tax_objection', a::text);
  UPDATE core.notification_state SET expires_at = now() - interval '1 minute' WHERE source = 'finance:tax_objection' AND expires_at IS NOT NULL;
  IF finance.fn_tax_objection_claim(c_dl - 5) <> c_none THEN RAISE EXCEPTION 'FAIL [8b] nach dem Senden'; END IF;
  RAISE NOTICE 'PASS [8] erst nach dem Senden erledigt';
END $$;
ROLLBACK;
