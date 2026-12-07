-- tests/db/finance/test_label_language.sql
-- Zahlungs-Zeilen ohne gespeicherten Namen erscheinen in der Sprache des Lesers: dieselbe Zeile durch die echten
--   Lese-fns (fn_list_card_recurring, fn_bank_end_due) und das Text-Fenster core.fn_ui_texts_for(chat_id, doc) aufgeloest
--   -> Mitglied (ko) bekommt den ko-Text, Owner (de) den de-Text, nie einen offenen Key.
--   db_test seedet weder Katalog noch Haushalt: Marker-Texte und family selbst angelegt. Werte erfunden.
BEGIN;

INSERT INTO core.ui_texts (key, lang, text, package)
SELECT 'finance.recurring_name.' || v.k, x.l, CASE WHEN x.l = 'ko' THEN '{name} KO-' || v.k ELSE upper(x.l) || '-' || v.k || ' {name}' END, 'finance'
  FROM (VALUES ('loan'), ('savings_goal')) v(k) CROSS JOIN (VALUES ('de'), ('en'), ('ko')) x(l)
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

-- Anzeige wie der Renderer: Text bleibt Text, tpl = Vorlage aus der t-Map des Empfaengers mit gefuelltem {name}
CREATE FUNCTION pg_temp.shown(p_chat text, p_name jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT CASE jsonb_typeof(p_name) WHEN 'string' THEN p_name #>> '{}'
           ELSE replace((core.fn_ui_texts_for(jsonb_build_object('chat_id', p_chat, 'doc', p_name))->'t') ->> (p_name->>'value'),
                        '{name}', p_name->'params'->>'name') END;
$$;

DO $$
DECLARE
  v_today date := core.fn_today();
  v_giro int; v_topf int; v_rp int; r jsonb; v_name jsonb;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'label_language fixture', NULL, 'lazy', E'## fam',
          jsonb_build_object('managed_by','agent','facts', jsonb_build_object('persons', jsonb_build_array(
            jsonb_build_object('person_id','__ll_owner__','first_name','Ilka','last_name','Quendel','role','owner',
                               'birth_date','1980-01-01','language','de','telegram_user_id',7411,'as_of','2026-10-23'),
            jsonb_build_object('person_id','__ll_partner__','first_name','Wiebke','last_name','Quendel','role','partner',
                               'birth_date','1982-01-01','language','ko','telegram_user_id',7412,'as_of','2026-10-23')))))
  ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;

  INSERT INTO finance.accounts (name, account_type, currency, status, bank) VALUES ('__ll_giro__','cash','EUR','active','Lerchenbank')
    RETURNING id INTO v_giro;
  INSERT INTO finance.accounts (name, account_type, currency, status) VALUES ('__ll_topf__','cash','EUR','active') RETURNING id INTO v_topf;

  -- Liste Dauerzahlungen: Kreditrate ohne gespeicherten Namen
  PERFORM finance.fn_create_loan(jsonb_build_object('name','__ll_haus__','lender','B','original_amount',1000,'current_balance',1000,
    'disbursement_date',v_today::text,'interest_rate',1,'monthly_annuity',100,'first_payment_date',(v_today + 10)::text,'debit_account_id',v_giro));
  r := finance.fn_list_card_recurring(jsonb_build_object('person_id', '__ll_partner__'));
  SELECT x->'name' INTO v_name FROM jsonb_array_elements(r->'card'->'groups') g, jsonb_array_elements(g->'rows') x
   WHERE x->'name'->'params'->>'name' = '__ll_haus__';
  IF v_name IS NULL THEN RAISE EXCEPTION 'FAIL [Liste: Zeile fehlt]: %', r; END IF;
  IF pg_temp.shown('7412', v_name) IS DISTINCT FROM '__ll_haus__ KO-loan' OR pg_temp.shown('7411', v_name) IS DISTINCT FROM 'DE-loan __ll_haus__' THEN
    RAISE EXCEPTION 'FAIL [Liste: Sprache je Leser]: ko=% de=%', pg_temp.shown('7412', v_name), pg_temp.shown('7411', v_name); END IF;
  RAISE NOTICE 'PASS [Liste: Kreditrate in der Sprache des Lesers]';

  -- Erinnerung Bank-Auftrag beenden: Sparziel-Rate ohne gespeicherten Namen
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, first_payment_date, valid_from, valid_to, executed_by)
    VALUES (NULL, v_giro, v_topf, -100, 'month', v_today - 3, v_today - 3, v_today - 2, 'bank') RETURNING id INTO v_rp;
  INSERT INTO finance.savings_goals (name, target_amount, target_date, recurring_payment_id) VALUES ('__ll_rad__', 1000, v_today + 300, v_rp);
  SELECT e->'name' INTO v_name FROM jsonb_array_elements(finance.fn_bank_end_due(v_today)) e WHERE (e->>'head')::int = v_rp;
  IF v_name IS NULL THEN RAISE EXCEPTION 'FAIL [Bank-Ende: Zeile fehlt]'; END IF;
  IF pg_temp.shown('7412', v_name) IS DISTINCT FROM '__ll_rad__ KO-savings_goal' OR pg_temp.shown('7411', v_name) IS DISTINCT FROM 'DE-savings_goal __ll_rad__' THEN
    RAISE EXCEPTION 'FAIL [Bank-Ende: Sprache je Leser]: ko=% de=%', pg_temp.shown('7412', v_name), pg_temp.shown('7411', v_name); END IF;
  RAISE NOTICE 'PASS [Bank-Ende: Sparrate in der Sprache des Lesers]';
END $$;

ROLLBACK;
