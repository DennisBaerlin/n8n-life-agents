-- tests/db/finance/test_fn_prompt_answer_price_up.sql
-- finance.fn_prompt_answer_price_up ueber den echten Tipp-Weg core.fn_answer_chat_prompt (q:<id>:<key>):
-- wrong (nichts geschrieben, Merker wrong, Ergebnis-Zeile), zweiter Tipp -> outdated; take (Split ab Tag nach dem letzten erledigten
-- Termin, neuer Betrag mit Vorzeichen der Kette, Merker taken); take bei schon angepasster Kette -> kein Write; Versicherungs-
-- Kette -> Beitrag ueber fn_change_owned_recurring; Mitglied am eigenen Konto -> Write + owner_notice; Mitglied am fremden
-- Konto -> not_allowed ohne Write; schon beantwortet / Zahlung beendet -> Frage superseded. Erfundene Werte, self-contained.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'pu', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__pa_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7701,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__pa_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7702,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('price_up', 'finance.fn_prompt_answer_price_up', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;

CREATE FUNCTION pg_temp.ask(p_chat text, p_person text, p_notice int, p_item jsonb) RETURNS bigint LANGUAGE sql AS $f$
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, sent_at, options, payload)
    VALUES (p_chat, p_person, 'agent.finance', 'price_up', 'open', now(), (finance.fn_price_up_card(p_item, NULL))->'options',
            jsonb_build_object('notice_id', p_notice, 'item', p_item))
    RETURNING id;
$f$;
CREATE FUNCTION pg_temp.tap(p_id bigint, p_key text, p_chat text) RETURNS jsonb LANGUAGE sql AS $f$
    SELECT core.fn_answer_chat_prompt(jsonb_build_object('data', 'q:' || p_id || ':' || p_key, 'chat_id', p_chat, 'chat_type', 'private'));
$f$;

DO $$
DECLARE
  t date := CURRENT_DATE;
  v_acc int; v_acc2 int; r_a int; r_b int; r_c int; r_d int; v_nid int; v_pid bigint; v_res jsonb; v_item jsonb; v_head int; v_ins jsonb;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__pa_o__', 'Olli Muster', 'owner'), ('__pa_p__', 'Petra Muster', 'partner')
  ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id IN ('7701', '7702');
  v_acc := (finance.fn_create_account(jsonb_build_object('name', '__t_pua_giro__', 'account_type', 'cash', 'currency', 'EUR',
              'opening_balance', '5000', 'opening_balance_date', to_char(t - 400, 'YYYY-MM-DD')))->>'account_id')::int;
  v_acc2 := (finance.fn_create_account(jsonb_build_object('name', '__t_pua_petra__', 'account_type', 'cash', 'currency', 'EUR',
              'owner_person_id', '__pa_p__', 'opening_balance', '500', 'opening_balance_date', to_char(t - 400, 'YYYY-MM-DD')))->>'account_id')::int;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Beispiel-Fitness', v_acc, -29.90, 'month', 15, t - 150, t - 150) RETURNING id INTO r_a;
  PERFORM finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', r_a, 'due_date', finance.fn_recurring_next_due(r_a, t - 40), 'amount', 34.90));
  v_item := jsonb_build_object('root_id', r_a, 'name', 'Beispiel-Fitness', 'currency', 'EUR', 'amount_old', 29.90,
              'amount_new', 34.90, 'diff', 5, 'annual', 60, 'per', 'month');

  -- (1) wrong: nichts geschrieben, Merker wrong; zweiter Tipp -> outdated
  INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id)
    VALUES (r_a, 3490, 2990, t - 20, '__pa_o__') RETURNING id INTO v_nid;
  v_pid := pg_temp.ask('7701', '__pa_o__', v_nid, v_item);
  v_res := pg_temp.tap(v_pid, 'wrong', '7701');
  IF (v_res->>'ok')::boolean IS NOT TRUE OR v_res->'edit'->>'append' IS NULL OR v_res->>'then' <> 'none'
     OR (SELECT status FROM finance.price_up_notices WHERE id = v_nid) <> 'wrong'
     OR (SELECT count(*) FROM finance.recurring_payments WHERE id IN (SELECT finance.fn_recurring_lineage(r_a))) <> 1 THEN
    RAISE EXCEPTION 'FAIL [1 wrong]: %', v_res; END IF;
  v_res := pg_temp.tap(v_pid, 'wrong', '7701');
  IF v_res->>'reason' <> 'outdated' THEN RAISE EXCEPTION 'FAIL [1 zweiter Tipp]: %', v_res; END IF;

  -- (2) take: Split ab Tag nach dem letzten erledigten Termin, neuer Betrag negativ
  UPDATE finance.price_up_notices SET status = 'asked', answered_at = NULL WHERE id = v_nid;
  v_pid := pg_temp.ask('7701', '__pa_o__', v_nid, v_item);
  v_res := pg_temp.tap(v_pid, 'take', '7701');
  v_head := finance.fn_recurring_lineage_head(r_a);
  IF (v_res->>'ok')::boolean IS NOT TRUE OR v_res ? 'owner_notice' OR v_head = r_a
     OR (SELECT amount FROM finance.recurring_payments WHERE id = v_head) <> -34.90
     OR (SELECT valid_from FROM finance.recurring_payments WHERE id = v_head) <> finance.fn_recurring_last_done(r_a) + 1
     OR (SELECT status FROM finance.price_up_notices WHERE id = v_nid) <> 'taken' THEN
    RAISE EXCEPTION 'FAIL [2 take]: % / head %', v_res, to_jsonb((SELECT r FROM finance.recurring_payments r WHERE r.id = v_head)); END IF;

  -- (3) take, Kette steht schon auf dem neuen Betrag -> kein zweiter Split
  INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id)
    VALUES (r_a, 3491, 2990, t - 10, '__pa_o__') RETURNING id INTO v_nid;
  UPDATE finance.recurring_payments SET amount = -34.91 WHERE id = v_head;
  v_pid := pg_temp.ask('7701', '__pa_o__', v_nid, v_item);
  v_res := pg_temp.tap(v_pid, 'take', '7701');
  IF (v_res->>'ok')::boolean IS NOT TRUE OR finance.fn_recurring_lineage_head(r_a) <> v_head THEN
    RAISE EXCEPTION 'FAIL [3 schon angepasst]: %', v_res; END IF;

  -- (4) Mitglied am eigenen Konto: Write + owner_notice
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Beispiel-Hobby', v_acc2, -20, 'month', 10, t - 150, t - 150) RETURNING id INTO r_b;
  INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id)
    VALUES (r_b, 2500, 2000, t - 20, '__pa_p__') RETURNING id INTO v_nid;
  v_pid := pg_temp.ask('7702', '__pa_p__', v_nid, v_item || jsonb_build_object('root_id', r_b, 'name', 'Beispiel-Hobby'));
  v_res := pg_temp.tap(v_pid, 'take', '7702');
  IF (v_res->>'ok')::boolean IS NOT TRUE OR v_res->>'owner_notice' IS NULL
     OR (SELECT amount FROM finance.recurring_payments WHERE id = finance.fn_recurring_lineage_head(r_b)) <> -25 THEN
    RAISE EXCEPTION 'FAIL [4 Mitglied eigenes Konto]: %', v_res; END IF;
  IF v_res->>'owner_notice' <> core.fn_ui_text('finance.price_up.owner_notice_taken', agent.fn_person_lang(agent.fn_owner_person_id())->>'lang',
       jsonb_build_object('name', 'Beispiel-Hobby', 'per', core.fn_ui_tpl(finance.fn_price_up_per_key('month'), '{}'::jsonb),
                          'new', core.fn_ui_money(25, 'EUR'), 'member', 'Petra')) THEN
    RAISE EXCEPTION 'FAIL [4 Hinweis mit Vorname]: %', v_res; END IF;

  -- (4b) Mitglied ohne Vornamen: der Hinweis nimmt den Schluessel _anon (fehlender Platzhalter wird sonst zum Leerstring)
  UPDATE agent.persons SET full_name = '' WHERE person_id = '__pa_p__';
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Beispiel-Zeitschrift', v_acc2, -12, 'month', 12, t - 150, t - 150) RETURNING id INTO r_d;
  INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id)
    VALUES (r_d, 1500, 1200, t - 20, '__pa_p__') RETURNING id INTO v_nid;
  v_pid := pg_temp.ask('7702', '__pa_p__', v_nid, v_item || jsonb_build_object('root_id', r_d, 'name', 'Beispiel-Zeitschrift'));
  v_res := pg_temp.tap(v_pid, 'take', '7702');
  IF (v_res->>'ok')::boolean IS NOT TRUE
     OR v_res->>'owner_notice' IS DISTINCT FROM core.fn_ui_text('finance.price_up.owner_notice_taken_anon', agent.fn_person_lang(agent.fn_owner_person_id())->>'lang',
          jsonb_build_object('name', 'Beispiel-Zeitschrift', 'per', core.fn_ui_tpl(finance.fn_price_up_per_key('month'), '{}'::jsonb),
                             'new', core.fn_ui_money(15, 'EUR')))
     OR v_res->>'owner_notice' = '' OR v_res->>'owner_notice' LIKE ' %' THEN
    RAISE EXCEPTION 'FAIL [4b Mitglied ohne Vornamen]: %', v_res; END IF;
  UPDATE agent.chat_prompts SET status = 'superseded', decided_at = now() WHERE chat_id = '7702' AND status = 'open';

  -- (5) Mitglied am Haushalts-Konto -> not_allowed, nichts geschrieben
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from)
    VALUES ('Beispiel-Zeitung', v_acc, -10, 'month', 5, t - 150, t - 150) RETURNING id INTO r_c;
  INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id)
    VALUES (r_c, 1200, 1000, t - 20, '__pa_p__') RETURNING id INTO v_nid;
  v_pid := pg_temp.ask('7702', '__pa_p__', v_nid, v_item || jsonb_build_object('root_id', r_c));
  v_res := pg_temp.tap(v_pid, 'take', '7702');
  IF v_res->>'reason' <> 'not_allowed' OR finance.fn_recurring_lineage_head(r_c) <> r_c
     OR (SELECT amount FROM finance.recurring_payments WHERE id = r_c) <> -10 THEN
    RAISE EXCEPTION 'FAIL [5 fremdes Konto]: %', v_res; END IF;

  -- (6) Versicherung: neuer Beitrag ueber fn_change_owned_recurring (Kopf der Police zeigt auf die neue Zeile)
  UPDATE agent.chat_prompts SET status = 'superseded', decided_at = now() WHERE chat_id = '7701' AND status = 'open';
  v_ins := finance.fn_create_insurance(jsonb_build_object('name', '__t_pua_haftpflicht__', 'insurance_company', 'Beispiel AG',
             'premium_amount', 6, 'schedule_unit', 'month', 'first_payment_date', (t - 100)::text, 'debit_account_id', v_acc));
  IF (v_ins->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'SETUP [6]: %', v_ins; END IF;
  INSERT INTO finance.price_up_notices (root_id, amount_cents, amount_old_cents, due_date, person_id)
    VALUES ((v_ins->>'recurring_payment_id')::int, 700, 600, t - 20, '__pa_o__') RETURNING id INTO v_nid;
  v_pid := pg_temp.ask('7701', '__pa_o__', v_nid, v_item || jsonb_build_object('root_id', (v_ins->>'recurring_payment_id')::int));
  v_res := pg_temp.tap(v_pid, 'take', '7701');
  IF (v_res->>'ok')::boolean IS NOT TRUE
     OR (SELECT r.amount FROM finance.insurances i JOIN finance.recurring_payments r ON r.id = i.recurring_payment_id
          WHERE i.id = (v_ins->>'insurance_id')::int) <> -7 THEN
    RAISE EXCEPTION 'FAIL [6 Versicherung]: %', v_res; END IF;

  -- (7) Meldung schon beantwortet (andere Frage derselben Erhoehung) -> answered, die offene Frage schliesst selbst
  UPDATE finance.price_up_notices SET status = 'wrong' WHERE id = v_nid;
  v_pid := pg_temp.ask('7701', '__pa_o__', v_nid, v_item);
  v_res := pg_temp.tap(v_pid, 'take', '7701');
  IF v_res->>'reason' <> 'answered' OR (SELECT status FROM agent.chat_prompts WHERE id = v_pid) <> 'superseded' THEN
    RAISE EXCEPTION 'FAIL [7 schon beantwortet]: % / %', v_res, (SELECT status FROM agent.chat_prompts WHERE id = v_pid); END IF;

  -- (8) Zahlung beendet -> gone, die offene Frage schliesst selbst
  UPDATE agent.chat_prompts SET status = 'superseded', decided_at = now() WHERE chat_id = '7702' AND status = 'open';
  UPDATE finance.recurring_payments SET valid_to = t WHERE id = r_c;
  UPDATE finance.price_up_notices SET person_id = '__pa_o__' WHERE root_id = r_c;
  v_pid := pg_temp.ask('7701', '__pa_o__', (SELECT id FROM finance.price_up_notices WHERE root_id = r_c), v_item || jsonb_build_object('root_id', r_c));
  v_res := pg_temp.tap(v_pid, 'take', '7701');
  IF v_res->>'reason' <> 'gone' OR (SELECT status FROM agent.chat_prompts WHERE id = v_pid) <> 'superseded' THEN
    RAISE EXCEPTION 'FAIL [8 beendet]: % / %', v_res, (SELECT status FROM agent.chat_prompts WHERE id = v_pid); END IF;
  -- ebenso, wenn sie fuer eine andere Karte zurueckgetreten war (queued, weiter tippbar): sonst kaeme sie noch einmal
  UPDATE agent.chat_prompts SET status = 'queued', decided_at = NULL, payload = payload || jsonb_build_object('parked_at', now()) WHERE id = v_pid;
  v_res := pg_temp.tap(v_pid, 'take', '7701');
  IF v_res->>'reason' <> 'gone' OR (SELECT status FROM agent.chat_prompts WHERE id = v_pid) <> 'superseded' THEN
    RAISE EXCEPTION 'FAIL [8 zurueckgetreten]: % / %', v_res, (SELECT status FROM agent.chat_prompts WHERE id = v_pid); END IF;
  RAISE NOTICE 'PASS fn_prompt_answer_price_up [wrong, zweiter Tipp, take, schon angepasst, Mitglied eigen/ohne Vornamen/fremd, Versicherung, beantwortet, beendet]';
END $$;
ROLLBACK;
