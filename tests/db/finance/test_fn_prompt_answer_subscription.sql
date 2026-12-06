-- tests/db/finance/test_fn_prompt_answer_subscription.sql
-- Antworten auf das Angebot und den Ueberblick, ueber den echten Dispatcher core.fn_answer_chat_prompt (q:<id>:<key>):
--   Nein -> Merker no, Frage beantwortet; Ja bei wartender Frage / frischem Berater-Entwurf -> busy-Toast, Angebot offen,
--   nichts gemerkt; Ja -> Folge-Frage subscription_list wartet hinter dem Angebot (then next), Merker yes; Doppeltipp veraltet;
--   Ja bei leerem Ueberblick -> Satz empty, keine Folge-Frage; Spar-Tipps -> feste Nachricht (mit/ohne Gebuehren), help_at,
--   Frage bleibt offen, „Als Text zeigen“ geht danach noch, Knopf q:<id>:text an der Nachricht nur bis dahin; fremde Person;
--   Messpunkt fn_subscription_offer_stats. Die Antwort-Funktionen laufen unter der Host-Cred des Dispatchers (kein finance_rw-Test).
-- Erfundene Werte, self-contained.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'sa', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__sa_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7631,'as_of','2026-10-23'),
    jsonb_build_object('person_id','__sa_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7632,'as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES
  ('subscription_offer', 'finance.fn_prompt_answer_subscription_offer', 'finance', 'supersede'),
  ('subscription_list', 'finance.fn_prompt_answer_subscription_list', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;

CREATE FUNCTION pg_temp.offer(p_chat text, p_pid text) RETURNS bigint LANGUAGE plpgsql AS $f$
DECLARE v_oid int; v_q jsonb;
BEGIN
  DELETE FROM finance.subscription_offers WHERE person_id = p_pid;
  INSERT INTO finance.subscription_offers (person_id) VALUES (p_pid) RETURNING id INTO v_oid;
  v_q := core.fn_queue_package_prompt(jsonb_build_object('kind', 'subscription_offer', 'chat_id', p_chat, 'agent', 'agent.finance',
           'card', jsonb_build_object('lines', '[]'::jsonb),
           'options', jsonb_build_array(jsonb_build_object('key', 'yes', 'label_key', 'finance.subscriptions.btn_yes'),
                                        jsonb_build_object('key', 'no', 'label_key', 'finance.subscriptions.btn_no')),
           'payload', jsonb_build_object('offer_id', v_oid)));
  IF (v_q->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'setup offer: %', v_q; END IF;
  -- gesendet = offen (wie core.fn_chat_prompt_sent)
  UPDATE agent.chat_prompts SET status = 'open', sent_at = now() WHERE id = (v_q->>'prompt_id')::bigint;
  UPDATE finance.subscription_offers SET prompt_id = (v_q->>'prompt_id')::bigint WHERE id = v_oid;
  RETURN (v_q->>'prompt_id')::bigint;
END $f$;
CREATE FUNCTION pg_temp.tap(p_chat text, p_id bigint, p_key text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_answer_chat_prompt(jsonb_build_object('data', format('q:%s:%s', p_id, p_key), 'chat_id', p_chat, 'chat_type', 'private'));
$f$;

DO $$
DECLARE
  t date := CURRENT_DATE;
  v_acc int; v_id bigint; v_res jsonb; v_list agent.chat_prompts%ROWTYPE; v_st jsonb;
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__sa_o__', 'Olli Muster', 'owner'), ('__sa_p__', 'Petra Muster', 'partner')
  ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id IN ('7631', '7632');
  DELETE FROM agent.thinking_lease WHERE chat_id IN (7631, 7632);
  v_acc := (finance.fn_create_account(jsonb_build_object('name', 'Girokonto', 'account_type', 'cash', 'currency', 'EUR',
              'opening_balance', '2000', 'opening_balance_date', to_char(t - 400, 'YYYY-MM-DD')))->>'account_id')::int;
  INSERT INTO finance.recurring_payments (name, account_id, amount, schedule_unit, first_payment_date, valid_from) VALUES
    ('Lesekiste Weide', v_acc, -17.45, 'month', t - 100, t - 100),
    ('Filmkiste Linde', v_acc, -8.35, 'month', t - 100, t - 100),
    ('Kontoführung', v_acc, -3.85, 'month', t - 100, t - 100);

  -- (1) Nein: Merker no, Frage beantwortet, Satz darunter
  v_id := pg_temp.offer('7631', '__sa_o__');
  v_res := pg_temp.tap('7631', v_id, 'no');
  IF (v_res->>'ok')::boolean IS NOT TRUE OR v_res->>'then' <> 'none' OR v_res->'edit'->>'append' IS NULL
     OR (SELECT answer FROM finance.subscription_offers WHERE person_id = '__sa_o__') <> 'no'
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_id) <> 'answered' THEN
    RAISE EXCEPTION 'FAIL [1 Nein]: %', v_res; END IF;

  -- (2) Ja, aber eine andere Frage wartet schon -> busy, Angebot offen, nichts gemerkt
  v_id := pg_temp.offer('7631', '__sa_o__');
  INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, status, options) VALUES ('7631', '__sa_o__', 'agent.finance', 'choice', 'queued', '[]');
  v_res := pg_temp.tap('7631', v_id, 'yes');
  IF (v_res->>'ok')::boolean OR v_res->>'reason' <> 'busy'
     OR v_res->>'toast' IS DISTINCT FROM core.fn_ui_text('finance.subscriptions.toast_busy', 'de')
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_id) <> 'open'
     OR (SELECT answer FROM finance.subscription_offers WHERE person_id = '__sa_o__') IS NOT NULL
     OR EXISTS (SELECT 1 FROM agent.chat_prompts WHERE chat_id = '7631' AND kind = 'subscription_list') THEN
    RAISE EXCEPTION 'FAIL [2 busy wartend]: %', v_res; END IF;
  DELETE FROM agent.chat_prompts WHERE chat_id = '7631' AND kind = 'choice';

  -- (3) Ja bei frischem Berater-Entwurf -> busy
  INSERT INTO agent.advisor_plans (domain, plan_name, person_id, status, updated_at) VALUES ('finance', 'Plan', '__sa_o__', 'draft', now());
  v_res := pg_temp.tap('7631', v_id, 'yes');
  IF (v_res->>'ok')::boolean OR v_res->>'reason' <> 'busy' OR (SELECT status FROM agent.chat_prompts WHERE id = v_id) <> 'open' THEN
    RAISE EXCEPTION 'FAIL [3 busy Berater]: %', v_res; END IF;
  DELETE FROM agent.advisor_plans WHERE person_id = '__sa_o__';

  -- (4) Ja: Folge-Frage wartet hinter dem Angebot, then next, Merker yes; Doppeltipp veraltet
  v_res := pg_temp.tap('7631', v_id, 'yes');
  SELECT * INTO v_list FROM agent.chat_prompts WHERE chat_id = '7631' AND kind = 'subscription_list';
  IF (v_res->>'ok')::boolean IS NOT TRUE OR v_res->>'then' <> 'next'
     OR v_res->'edit'->>'append' IS DISTINCT FROM core.fn_ui_text('finance.subscriptions.btn_yes_done', 'de')
     OR v_list.id IS NULL OR v_list.status <> 'queued' OR v_list.agent <> 'agent.finance'
     OR v_list.card->'picture'->>'template' <> 'list' OR (v_list.payload->>'has_fees')::boolean IS NOT TRUE
     OR (v_list.payload->>'offer_id')::int <> (SELECT id FROM finance.subscription_offers WHERE person_id = '__sa_o__')
     OR v_list.options->0->>'key' <> 'help'
     OR (SELECT answer FROM finance.subscription_offers WHERE person_id = '__sa_o__') <> 'yes'
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_id) <> 'answered' THEN
    RAISE EXCEPTION 'FAIL [4 Ja]: % / %', v_res, to_jsonb(v_list); END IF;
  v_res := pg_temp.tap('7631', v_id, 'yes');
  IF (v_res->>'ok')::boolean OR v_res->>'reason' <> 'outdated' THEN RAISE EXCEPTION 'FAIL [4 Doppeltipp]: %', v_res; END IF;

  -- (5) Spar-Tipps am Bild: feste Nachricht mit Gebuehren-Punkt, Knopf „Als Text zeigen“, Frage bleibt offen, help_at
  UPDATE agent.chat_prompts SET status = 'open', sent_at = now(), payload = payload || '{"photo": true}' WHERE id = v_list.id;
  v_res := pg_temp.tap('7631', v_list.id, 'help');
  IF (v_res->>'ok')::boolean IS NOT TRUE OR v_res->>'then' <> 'none'
     OR v_res->'reply'->>'text' IS DISTINCT FROM core.fn_ui_text('finance.subscriptions.help_fees', 'de')
     OR v_res->'reply'->'buttons'->0->0->>'data' <> format('q:%s:text', v_list.id)
     OR v_res->'edit'->>'append' IS DISTINCT FROM core.fn_ui_text('finance.subscriptions.btn_help_done', 'de')
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_list.id) <> 'open'
     OR (SELECT help_at FROM finance.subscription_offers WHERE person_id = '__sa_o__') IS NULL THEN
    RAISE EXCEPTION 'FAIL [5 Hilfe]: %', v_res; END IF;
  -- danach „Als Text zeigen“; ein zweiter Tipp auf Spar-Tipps (an der Text-Fassung) zeigt die Tipps erneut, ohne Text-Knopf
  v_res := pg_temp.tap('7631', v_list.id, 'text');
  IF (v_res->>'ok')::boolean IS NOT TRUE OR v_res->>'then' <> 'text' THEN RAISE EXCEPTION 'FAIL [5 Als Text]: %', v_res; END IF;
  v_res := pg_temp.tap('7631', v_list.id, 'help');
  IF (v_res->>'ok')::boolean IS NOT TRUE OR v_res->'reply' ? 'buttons' OR v_res->'reply'->>'text' IS NULL
     OR (SELECT status FROM agent.chat_prompts WHERE id = v_list.id) <> 'open' THEN
    RAISE EXCEPTION 'FAIL [5 zweiter Hilfe-Tipp]: %', v_res; END IF;

  -- (6) fremde Person tippt -> not_yours
  v_res := pg_temp.tap('7632', v_list.id, 'help');
  IF (v_res->>'ok')::boolean OR v_res->>'reason' <> 'not_yours' THEN RAISE EXCEPTION 'FAIL [6 fremd]: %', v_res; END IF;

  -- (7) ohne Gebuehren: Spar-Tipps ohne Gebuehren-Punkt; leerer Ueberblick -> Satz empty, keine Folge-Frage
  DELETE FROM agent.chat_prompts WHERE chat_id = '7631';
  DELETE FROM finance.recurring_payments WHERE name = 'Kontoführung';
  v_id := pg_temp.offer('7631', '__sa_o__');
  v_res := pg_temp.tap('7631', v_id, 'yes');
  SELECT * INTO v_list FROM agent.chat_prompts WHERE chat_id = '7631' AND kind = 'subscription_list';
  UPDATE agent.chat_prompts SET status = 'open', sent_at = now() WHERE id = v_list.id;
  v_res := pg_temp.tap('7631', v_list.id, 'help');
  IF v_res->'reply'->>'text' IS DISTINCT FROM core.fn_ui_text('finance.subscriptions.help', 'de') OR v_res->'reply' ? 'buttons' THEN
    RAISE EXCEPTION 'FAIL [7 Hilfe ohne Gebuehren]: %', v_res; END IF;
  DELETE FROM agent.chat_prompts WHERE chat_id = '7631';
  UPDATE finance.recurring_payments SET valid_to = t - 1 WHERE account_id = v_acc;
  v_id := pg_temp.offer('7631', '__sa_o__');
  v_res := pg_temp.tap('7631', v_id, 'yes');
  IF (v_res->>'ok')::boolean IS NOT TRUE OR v_res->>'then' <> 'none'
     OR v_res->'edit'->>'append' IS DISTINCT FROM core.fn_ui_text('finance.subscriptions.empty', 'de')
     OR EXISTS (SELECT 1 FROM agent.chat_prompts WHERE chat_id = '7631' AND kind = 'subscription_list') THEN
    RAISE EXCEPTION 'FAIL [7 leer]: %', v_res; END IF;

  -- (8) Messpunkt: Owner ja (leer), Partnerin angeboten ohne Antwort
  PERFORM pg_temp.offer('7632', '__sa_p__');
  UPDATE finance.subscription_offers SET help_at = now() WHERE person_id = '__sa_o__';
  v_st := finance.fn_subscription_offer_stats();
  IF (v_st->>'offered')::int <> 2 OR (v_st->>'yes')::int <> 1 OR (v_st->>'no')::int <> 0 OR (v_st->>'no_answer')::int <> 1
     OR (v_st->>'help')::int <> 1 THEN
    RAISE EXCEPTION 'FAIL [8 Messpunkt]: %', v_st; END IF;
  RAISE NOTICE 'PASS fn_prompt_answer_subscription [Nein, busy, Ja + Folge-Frage, Doppeltipp, Spar-Tipps, Als Text, fremd, leer, Messpunkt]';
END $$;
ROLLBACK;
