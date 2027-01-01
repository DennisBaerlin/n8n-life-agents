-- tests/db/finance/test_fn_debit_day_morning.sql
-- finance.fn_debit_day_morning: je Person ihre Fragen zum neuen Abbuchungstag, mit vorbereiteter Frage; fn_debit_day_card: Bild und Text nennen Bank,
-- beide Abbuchungen, Vorher und Nachher. Zaehler, gescheitertes Senden und Nachfrage: tests/db/finance/test_fn_morning_due.sql. Werte erfunden.
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'dd', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__ddm_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7621,'language','de','as_of','2026-10-23'),
    jsonb_build_object('person_id','__ddm_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7622,'language','de','as_of','2026-10-23'),
    jsonb_build_object('person_id','__ddm_k__','first_name','Kim','last_name','Muster','role','child','birth_date','2012-01-01','as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES ('remind_debit_day', 'finance', 'household', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope;
INSERT INTO core.config (package, category, key, value) VALUES ('finance', 'cron_enable', 'remind_debit_day', 'false')
ON CONFLICT (category, key) DO UPDATE SET value = 'false';
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply) VALUES ('debit_day', 'finance.fn_prompt_answer_debit_day', 'finance', 'supersede')
ON CONFLICT (kind) DO NOTHING;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.debit_day.ask', 'de', 'Am {first} und am {last}: „{name}“?', 'finance'), ('finance.debit_day.line_account', 'de', 'K {account}', 'finance'),
  ('finance.debit_day.line_account_bank', 'de', 'K {account} / {bank}', 'finance'), ('finance.debit_day.line_amount', 'de', 'B {amount}', 'finance'),
  ('finance.debit_day.line_days', 'de', 'V {before} N {after}', 'finance'), ('finance.card.before', 'de', 'Vorher', 'finance'), ('finance.card.after', 'de', 'Nachher', 'finance'),
  ('finance.debit_day.pic_title', 'de', 'Abbuchungstag', 'finance'), ('core.fmt.on_day', 'de', 'am {day}.', 'core'), ('core.fmt.on_last_day', 'de', 'am Monatsende', 'core'),
  ('core.fmt.day_month', 'de', '{day}. {month}', 'core'), ('core.fmt.day_month_year', 'de', '{day}. {month} {year}', 'core'),
  ('core.fmt.month_2', 'de', 'Februar', 'core'), ('core.fmt.month_3', 'de', 'März', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

-- Zahlung am 13., im Februar und Maerz des Vorjahrs am p_day abgebucht; die Altersgrenze prueft test_fn_debit_day_changes.sql
UPDATE core.config SET value = '800' WHERE category = 'finance' AND key = 'spending_price_max_age_days';
CREATE FUNCTION pg_temp.y() RETURNS int LANGUAGE sql AS $$ SELECT extract(year FROM CURRENT_DATE)::int - 1 $$;
CREATE FUNCTION pg_temp.seed(p_acct int, p_name text, p_day int DEFAULT 1) RETURNS int LANGUAGE plpgsql AS $$
DECLARE g int; s int;
BEGIN
  g := finance.fn_add_recurring_payment(p_acct, -39.90, p_name, 1::smallint, 'month', 13::smallint, make_date(pg_temp.y(), 2, 13), make_date(pg_temp.y(), 2, 13), NULL, NULL, NULL);
  INSERT INTO finance.bank_statements (account_id, period_start, period_end, opening_balance, closing_balance, currency, line_count, matched_count, unmatched_out, unmatched_in)
  VALUES (p_acct, make_date(pg_temp.y(), 2, 1), make_date(pg_temp.y(), 3, 31), 0, 0, 'EUR', 2, 2, 0, 0)
  ON CONFLICT (account_id, period_end) DO UPDATE SET line_count = 2 RETURNING id INTO s;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, bank_statement_id)
  SELECT p_acct, -39.90, make_date(pg_temp.y(), m, p_day), 'other', g, make_date(pg_temp.y(), m, 13), s FROM generate_series(2, 3) m;
  RETURN g;
END $$;

DO $$
DECLARE
  a int; p int; k int; g1 int; g2 int; g3 int; g4 int; r jsonb; q agent.chat_prompts%ROWTYPE; c jsonb; n finance.debit_day_notices%ROWTYPE; v text := (pg_temp.y())::text;
  own CONSTANT jsonb := '{"person_id": "__ddm_o__", "chat_id": "7621", "role": "owner"}';
BEGIN
  INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__ddm_o__', 'Olli Muster', 'owner'), ('__ddm_p__', 'Petra Muster', 'partner'), ('__ddm_k__', 'Kim Muster', 'child')
  ON CONFLICT (person_id) DO NOTHING;
  DELETE FROM agent.chat_prompts WHERE chat_id IN ('7621', '7622');
  a := (finance.fn_create_account('{"name": "__ddm Haushalt", "account_type": "cash", "currency": "EUR", "bank": "Musterbank"}')->>'account_id')::int;
  p := (finance.fn_create_account('{"name": "__ddm Petra", "account_type": "cash", "currency": "EUR", "owner_person_id": "__ddm_p__"}')->>'account_id')::int;
  k := (finance.fn_create_account('{"name": "__ddm Kim", "account_type": "cash", "currency": "EUR", "owner_person_id": "__ddm_k__"}')->>'account_id')::int;
  g1 := pg_temp.seed(a, 'Sportverein'); g2 := pg_temp.seed(p, 'Hobby'); g3 := pg_temp.seed(k, 'Ballett'); g4 := pg_temp.seed(a, 'Zeitung', 5);

  -- (0) Schalter aus: nichts angelegt
  IF finance.fn_debit_day_morning(own) <> '[]'::jsonb OR EXISTS (SELECT 1 FROM finance.debit_day_notices) THEN RAISE EXCEPTION 'FAIL [0 Schalter aus]'; END IF;
  UPDATE core.config SET value = 'true' WHERE category = 'cron_enable' AND key = 'remind_debit_day';

  -- (1) der Owner bekommt Haushalts- und Kinderkonto, Petra ihr eigenes; am selben Tag nichts Zweites
  r := finance.fn_debit_day_morning(own);
  IF (SELECT array_agg(x.root_id ORDER BY o) FROM jsonb_array_elements(r) WITH ORDINALITY e(e, o) JOIN finance.debit_day_notices x ON 'debit_day:' || x.id = e.e->>'key') IS DISTINCT FROM ARRAY[g1, g3, g4]
     OR (SELECT jsonb_agg(jsonb_build_array(x.old_day, x.new_day, x.status, x.ask_count, x.person_id) ORDER BY x.root_id) FROM finance.debit_day_notices x)
        IS DISTINCT FROM '[[13, 1, "asked", 1, "__ddm_o__"], [13, 1, "asked", 1, "__ddm_o__"], [13, 5, "asked", 1, "__ddm_o__"]]'::jsonb THEN RAISE EXCEPTION 'FAIL [1 Owner]: %', r; END IF;
  IF finance.fn_debit_day_morning(own) <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [1 zweimal]'; END IF;
  SELECT * INTO q FROM agent.chat_prompts WHERE chat_id = '7621' AND (payload->'item'->>'root_id')::int = g1;
  c := q.card;
  IF q.kind <> 'debit_day' OR q.status <> 'queued' OR q.agent <> 'agent.finance' OR q.payload->>'label' IS NULL
     OR q.options IS DISTINCT FROM '[{"key": "take", "label_key": "finance.debit_day.btn_take"}, {"key": "keep", "label_key": "finance.debit_day.btn_keep"}]'::jsonb
     OR c->'extra_buttons' IS DISTINCT FROM '[{"label_key": "core.reminders.btn_off", "data": "cron_off:remind_debit_day", "text_only": true}]'::jsonb
     OR EXISTS (SELECT 1 FROM jsonb_array_elements(c->'lines') l WHERE l->>'key' = 'core.reminders.card_footer') THEN RAISE EXCEPTION 'FAIL [1 Frage]: %', to_jsonb(q); END IF;

  -- (2) Bild und Text gerendert: Bank, beide Abbuchungen, Vorher und Nachher, Betrag
  r := core.fn_render_prompt(q.id);
  c := r->'picture'->'data';
  IF r->'picture'->>'template' IS DISTINCT FROM 'notice' OR c->>'title' IS DISTINCT FROM 'Abbuchungstag'
     OR c->'accounts' IS DISTINCT FROM jsonb_build_array(finance.fn_card_account(a)) OR c->'accounts'->0->>'detail' IS DISTINCT FROM 'Musterbank'
     OR c->'body' IS DISTINCT FROM jsonb_build_array(
          jsonb_build_object('row', jsonb_build_object('symbol', finance.fn_list_symbol('recurring', 'expense'), 'name', 'Sportverein', 'value', core.fn_fmt_money(39.90, 'EUR', 'de'))),
          '{"change": {"before": {"label": "Vorher", "value": "am 13."}, "after": {"label": "Nachher", "value": "am 1."}}}'::jsonb)
     OR r->'picture'->>'caption' IS DISTINCT FROM format('Am 1. Februar %s und am 1. März %s: „Sportverein“?', v, v) THEN RAISE EXCEPTION 'FAIL [2 Bild]: %', r->'picture'; END IF;
  IF (SELECT array_agg(l->>'text' ORDER BY o) FROM jsonb_array_elements(r->'card'->'lines') WITH ORDINALITY x(l, o)) IS DISTINCT FROM ARRAY[
       format('Am 1. Februar %s und am 1. März %s: „Sportverein“?', v, v), 'K ' || finance.fn_account_label_of(a) || ' / Musterbank', 'B ' || core.fn_fmt_money(39.90, 'EUR', 'de'),
       'V am 13. N am 1.'] THEN RAISE EXCEPTION 'FAIL [2 Text]: %', r->'card'; END IF;
  -- Monatsende; ein Konto ohne Bank hat keine Bank-Zeile; ein eigenes Versicherungs-Zeichen wie in der Liste
  c := finance.fn_debit_day_card(q.payload->'item' || jsonb_build_object('new_day', -1, 'account', finance.fn_card_account(p), 'account_label', finance.fn_account_label_of(p)), 'core.reminders.card_footer')->'card';
  IF c->'picture'->'data'->'body'->1->'change'->'after'->'value' IS DISTINCT FROM core.fn_ui_month_day(-1) OR c->'picture'->'data'->'accounts'->0 ? 'detail'
     OR c->'lines'->1->>'key' <> 'finance.debit_day.line_account' OR c->'lines'->-1 IS DISTINCT FROM '{"kind": "hint", "key": "core.reminders.card_footer"}'::jsonb THEN RAISE EXCEPTION 'FAIL [2 Monatsende]: %', c; END IF;

  -- (3) das Mitglied bekommt seine eigene, mit Fusszeile; den Abschalt-Knopf zeigt fn_render_prompt nur dem Owner
  r := finance.fn_debit_day_morning('{"person_id": "__ddm_p__", "chat_id": "7622", "role": "partner"}');
  SELECT * INTO q FROM agent.chat_prompts WHERE chat_id = '7622' AND kind = 'debit_day';
  IF jsonb_array_length(r) <> 1 OR (q.payload->'item'->>'root_id')::int IS DISTINCT FROM g2 OR q.card->'lines'->-1->>'key' IS DISTINCT FROM 'core.reminders.card_footer'
     OR core.fn_render_prompt(q.id)::text LIKE '%cron_off%' THEN RAISE EXCEPTION 'FAIL [3 Mitglied]: % / %', r, to_jsonb(q); END IF;

  -- (4) mit Ja beantwortet, neuer Anlass: dieselbe Zeile fragt neu, der Zaehler laeuft weiter (sonst gaelte sie als schon gemeldet)
  SELECT * INTO n FROM finance.debit_day_notices WHERE root_id = g1;
  UPDATE finance.debit_day_notices SET status = 'taken', answered_at = now(), answered_by = '__ddm_o__' WHERE id = n.id;
  UPDATE agent.chat_prompts SET status = 'superseded', decided_at = now() WHERE payload->>'notice_id' = n.id::text;
  UPDATE core.notification_state SET expires_at = NULL WHERE source = 'finance:debit_day';
  IF finance.fn_debit_day_morning(own) <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [4 derselbe Anlass]'; END IF;
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, bank_statement_id)
  SELECT a, -39.90, make_date(pg_temp.y(), 4, 1), 'other', g1, make_date(pg_temp.y(), 4, 13), (SELECT max(id) FROM finance.bank_statements WHERE account_id = a);
  r := finance.fn_debit_day_morning(own);
  IF (SELECT array_agg(e->>'key') FROM jsonb_array_elements(r) e) IS DISTINCT FROM ARRAY['debit_day:' || n.id]
     OR (SELECT jsonb_build_array(x.status, x.ask_count, x.answered_at, x.answered_by, x.due_date) FROM finance.debit_day_notices x WHERE x.id = n.id)
        IS DISTINCT FROM jsonb_build_array('asked', 2, NULL, NULL, make_date(pg_temp.y(), 4, 13)) THEN RAISE EXCEPTION 'FAIL [4 neuer Anlass]: % / %', r, (SELECT to_jsonb(x) FROM finance.debit_day_notices x WHERE x.id = n.id); END IF;
  RAISE NOTICE 'PASS fn_debit_day_morning [aus, Owner mit Kinderkonto, Karte mit Bank und beiden Daten, Mitglied, neuer Anlass]';
END $$;
ROLLBACK;
