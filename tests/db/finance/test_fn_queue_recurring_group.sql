-- ============================================================
-- test_fn_queue_recurring_group -- Dauerauftrags-Vorschlaege als offene Frage mit Listen-Bild (erfundene Werte)
--   G1 ein Vorschlag -> keine Frage (Einzel-Nachricht wie bisher); G2 drei -> eine wartende Frage recurring_group mit Bild
--   (list, drei Zeilen, Marke beim unsicheren), Optionen all/each/none (Alle mit Anzahl), payload.items, alle gestempelt;
--   G3 offene Frage im Chat -> busy, keine Frage; G4 each -> reply = Einzel-Nachrichten der offenen Zeilen mit rsug-Knoepfen;
--   G5 all -> alle angelegt ueber den Einzel-Weg, kurze Zeile, Hinweis-Zeilen ohne Doppel nur im reply; G6 none -> abgelehnt (mit Grabstein);
--   G7 Queue-Nachricht = fn_recurring_suggestion_offer (eine Adresse); G8 Schwelle aus core.config cards.list_min_rows;
--   G9 ueberholt ohne Tipp -> wieder angeboten; G10 hoechstens cards.list_max_rows Zeilen, Rest als more; G6b nichts mehr offen.
-- ============================================================
BEGIN;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'rg', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__rg_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7901,'language','de','as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('finance.recurring_suggest.note_cashflow', 'de', 'cf {deficit}', 'finance')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.prompt_kinds (kind, answer_fn, package, on_reply)
VALUES ('recurring_group', 'finance.fn_prompt_answer_recurring_group', 'finance', 'supersede') ON CONFLICT (kind) DO NOTHING;

CREATE FUNCTION pg_temp.row(p_batch uuid, p_no int, p_chat text, p_acct int, p_name text, p_amt numeric, p_n int)
RETURNS int LANGUAGE sql AS $$
    INSERT INTO finance.import_staging (batch_id, row_no, entity_type, payload, status, source, origin, chat_id, version, merged_at)
    SELECT p_batch, p_no, 'recurring_payment', jsonb_build_object('name', p_name, 'series', p_name, 'account_id', p_acct,
               'account', '__t_rg_giro__', 'direction', 'expense', 'amount', p_amt, 'schedule_unit', 'month', 'schedule_interval', 1,
               'schedule_day_of_month', 5, 'first_payment_date', (date_trunc('month', core.fn_today()) + interval '1 month 4 days')::date,
               'recurring_kind', 'subscription', 'rhythm_hint', 'monthly', 'origin_kind', 'statement',
               'occurrences', (SELECT jsonb_agg(jsonb_build_object('date', (date_trunc('month', core.fn_today()) - make_interval(months => g) + interval '4 days')::date,
                                   'amount', -p_amt, 'account_id', p_acct) ORDER BY g)
                               FROM generate_series(0, p_n - 1) g)),
           'staged', 'vision', 'recurring_suggestion', p_chat, 1, now()
    RETURNING id;
$$;

DO $$
DECLARE
    T      DATE := core.fn_today();
    v_acct INT;
    v_b    UUID := gen_random_uuid();
    r      JSONB;
    v_pid  BIGINT;
    v_pr   JSONB;
    v_ids  INT[] := '{}';
    v_pls  JSONB;
BEGIN
    DELETE FROM finance.import_staging;
    DELETE FROM agent.chat_prompts;
    DELETE FROM core.notification_state WHERE source = 'finance' AND key = 'cashflow_coverage';
    v_acct := (finance.fn_create_account(jsonb_build_object('name', '__t_rg_giro__', 'account_type', 'cash', 'currency', 'EUR',
                 'bank', 'Testbank', 'opening_balance', 1000, 'opening_balance_date', (T - 200)::text))->>'account_id')::int;

    -- G1 ein Vorschlag -> keine Frage
    v_ids := v_ids || pg_temp.row(v_b, 1, '7901', v_acct, 'Miete Eins', 850, 3);
    -- laeuft schon in diesem Monat -> zaehlt im Cashflow (Warnung bei Alle)
    UPDATE finance.import_staging SET payload = payload || jsonb_build_object('first_payment_date', T) WHERE id = v_ids[1];
    r := finance.fn_queue_recurring_group('{"chat_id":"7901"}');
    IF (r->>'queued')::boolean OR jsonb_array_length(r->'queue'->'items') <> 1 OR EXISTS (SELECT 1 FROM agent.chat_prompts) THEN
        RAISE EXCEPTION 'FAIL [G1 ein Vorschlag]: %', r; END IF;

    -- G3 (vorab) offene Frage im Chat -> busy, Einzel-Nachrichten bleiben der Weg
    v_ids := v_ids || pg_temp.row(v_b, 2, '7901', v_acct, 'Abo Zwei', 6, 3) || pg_temp.row(v_b, 3, '7901', v_acct, 'Abo Drei', 7, 1);
    INSERT INTO agent.chat_prompts (chat_id, person_id, agent, kind, ord, status, card, options, payload)
    VALUES ('7901', '__rg_o__', 'agent.finance', 'recurring_group', 1, 'open', '{}', '[]', '{}');
    r := finance.fn_queue_recurring_group('{"chat_id":"7901"}');
    IF (r->>'queued')::boolean OR r->>'reason' <> 'busy' OR jsonb_array_length(r->'queue'->'items') <> 3 THEN
        RAISE EXCEPTION 'FAIL [G3 busy]: %', r; END IF;
    DELETE FROM agent.chat_prompts;

    -- G8 Einstellung cards.list_min_rows: mit 4 bleiben drei Vorschlaege Einzel-Nachrichten, mit 3 kommt die Liste (unten G2)
    UPDATE core.config SET value = '4' WHERE category = 'cards' AND key = 'list_min_rows';
    r := finance.fn_queue_recurring_group('{"chat_id":"7901"}');
    IF (r->>'queued')::boolean OR jsonb_array_length(r->'queue'->'items') <> 3 OR EXISTS (SELECT 1 FROM agent.chat_prompts) THEN
        RAISE EXCEPTION 'FAIL [G8 Einstellung 4]: %', r; END IF;
    UPDATE core.config SET value = '3' WHERE category = 'cards' AND key = 'list_min_rows';

    -- G2 drei -> eine wartende Frage mit Bild, gestempelt
    r := finance.fn_queue_recurring_group('{"chat_id":"7901"}');
    v_pid := (r->>'prompt_id')::bigint;
    SELECT to_jsonb(c) INTO v_pr FROM agent.chat_prompts c WHERE c.id = v_pid;
    IF (r->>'queued')::boolean IS NOT TRUE OR (r->>'count')::int <> 3 OR v_pr->>'status' <> 'queued' OR v_pr->>'kind' <> 'recurring_group'
       OR v_pr->'card'->'picture'->>'template' <> 'list'
       OR jsonb_array_length(v_pr->'card'->'picture'->'data'->'groups'->0->'rows') <> 3
       OR NOT (v_pr->'card'->'picture'->'data'->'groups'->0->'rows') @? '$[*] ? (@.flag.tone == "warn")'
       OR jsonb_array_length(v_pr->'options') <> 3 OR v_pr->'options'->0->>'key' <> 'all' OR v_pr->'options'->0->'label_params' IS NULL
       OR jsonb_array_length(v_pr->'payload'->'items') <> 3 OR jsonb_array_length(v_pr->'card'->'lines') <> 4
       OR EXISTS (SELECT 1 FROM finance.import_staging s WHERE s.id = ANY (v_ids) AND s.sent_version IS NOT DISTINCT FROM s.version) THEN
        RAISE EXCEPTION 'FAIL [G2 Frage]: % / %', r, v_pr; END IF;
    -- kein zweites Mal, solange die Frage wartet oder offen ist (nicht gestempelt, sondern zurueckgehalten)
    IF jsonb_array_length(finance.fn_get_recurring_suggestion_queue('{"chat_id":"7901"}')->'items') <> 0 THEN
        RAISE EXCEPTION 'FAIL [G2 zurueckgehalten]'; END IF;
    -- G2b eine geaenderte Fassung (neuer Auszug) steht nicht mehr in der Frage -> sie kommt neu
    UPDATE finance.import_staging SET version = version + 1 WHERE id = v_ids[2];
    IF (SELECT array_agg((i->>'id')::int) FROM jsonb_array_elements(finance.fn_get_recurring_suggestion_queue('{"chat_id":"7901"}')->'items') i) IS DISTINCT FROM ARRAY[v_ids[2]] THEN
        RAISE EXCEPTION 'FAIL [G2b geaenderte Fassung]'; END IF;
    UPDATE finance.import_staging SET version = version - 1 WHERE id = v_ids[2];
    -- G9 ueberholt ohne Tipp -> die Vorschlaege kommen beim naechsten Aufruf wieder
    UPDATE agent.chat_prompts SET status = 'superseded', decided_at = now() WHERE id = v_pid;
    IF jsonb_array_length(finance.fn_get_recurring_suggestion_queue('{"chat_id":"7901"}')->'items') <> 3 THEN
        RAISE EXCEPTION 'FAIL [G9 wieder angeboten]'; END IF;
    -- G10 hoechstens cards.list_max_rows Zeilen, der Rest als more
    UPDATE core.config SET value = '2' WHERE category = 'cards' AND key = 'list_max_rows';
    UPDATE core.config SET value = '2' WHERE category = 'cards' AND key = 'list_min_rows';
    r := finance.fn_queue_recurring_group('{"chat_id":"7901"}');
    IF (r->>'count')::int <> 2 OR (r->>'more')::int <> 1
       OR jsonb_array_length((SELECT payload->'items' FROM agent.chat_prompts WHERE id = (r->>'prompt_id')::bigint)) <> 2 THEN
        RAISE EXCEPTION 'FAIL [G10 Kappung]: %', r; END IF;
    DELETE FROM agent.chat_prompts WHERE id = (r->>'prompt_id')::bigint;
    UPDATE core.config SET value = '7' WHERE category = 'cards' AND key = 'list_max_rows';
    UPDATE agent.chat_prompts SET status = 'queued', decided_at = NULL WHERE id = v_pid;

    -- G4 each -> Einzel-Nachrichten mit rsug-Knoepfen, nichts angelegt
    r := finance.fn_prompt_answer_recurring_group(jsonb_build_object('key', 'each', 'chat_id', '7901', 'lang', 'de',
             'prompt', jsonb_build_object('payload', v_pr->'payload')));
    IF (r->>'ok')::boolean IS NOT TRUE OR jsonb_array_length(r->'reply') <> 3
       OR r->'reply'->0->'buttons'->0->0->>'data' NOT LIKE 'rsug:ok:%' OR r->'reply'->0->'buttons'->0->1->>'data' NOT LIKE 'rsug:no:%'
       OR EXISTS (SELECT 1 FROM finance.import_staging s WHERE s.id = ANY (v_ids) AND s.status <> 'staged') THEN
        RAISE EXCEPTION 'FAIL [G4 each]: %', r; END IF;

    -- G5 all -> alle ueber den Einzel-Weg angelegt; kurze Zeile; Hinweise nur im reply
    -- volle Payloads sichern: die Anlage kuerzt sie auf den Namen, G6 braucht wieder offene Zeilen wie aus dem Stapel
    SELECT jsonb_object_agg(id::text, payload) INTO v_pls FROM finance.import_staging WHERE id = ANY (v_ids);
    r := finance.fn_prompt_answer_recurring_group(jsonb_build_object('key', 'all', 'chat_id', '7901', 'lang', 'de',
             'prompt', jsonb_build_object('payload', v_pr->'payload')));
    IF (r->>'ok')::boolean IS NOT TRUE OR r->>'append' <> core.fn_ui_text('finance.recurring_group.result_all', 'de', jsonb_build_object('n', core.fn_ui_num(3), 'failed', core.fn_ui_num(0)))
       OR (SELECT count(*) FROM finance.import_staging s WHERE s.id = ANY (v_ids) AND s.status = 'committed') <> 3 THEN
        RAISE EXCEPTION 'FAIL [G5 all]: %', r; END IF;
    -- ohne Einnahme: die Cashflow-Warnung der Anlagen steht genau einmal im reply, nie in der Zeile am Bild
    IF (SELECT count(*) FROM unnest(string_to_array(r->'reply'->0->>'text', E'\n')) l WHERE l ~ '^cf ') <> 1
       OR position('cf ' IN r->>'append') > 0
       OR (SELECT count(*) FROM unnest(string_to_array(r->'reply'->0->>'text', E'\n')) l) <>
                       (SELECT count(DISTINCT l) FROM unnest(string_to_array(r->'reply'->0->>'text', E'\n')) l) THEN
        RAISE EXCEPTION 'FAIL [G5 Hinweise ohne Doppel]: %', r; END IF;
    -- zweiter Sammel-Tipp: nichts mehr offen -> alle uebersprungen (Zeile result_partial)
    r := finance.fn_prompt_answer_recurring_group(jsonb_build_object('key', 'all', 'chat_id', '7901', 'lang', 'de',
             'prompt', jsonb_build_object('payload', v_pr->'payload')));
    IF r->>'append' <> core.fn_ui_text('finance.recurring_group.result_partial', 'de', jsonb_build_object('n', core.fn_ui_num(0), 'failed', core.fn_ui_num(3))) THEN
        RAISE EXCEPTION 'FAIL [G5 zweiter Tipp]: %', r; END IF;

    -- G6 none -> abgelehnt
    DELETE FROM finance.recurring_payments WHERE account_id = v_acct;
    UPDATE finance.import_staging SET status = 'staged', recurring_payment_id = NULL, payload = v_pls->(id::text) WHERE id = ANY (v_ids);
    r := finance.fn_prompt_answer_recurring_group(jsonb_build_object('key', 'none', 'chat_id', '7901', 'lang', 'de',
             'prompt', jsonb_build_object('payload', v_pr->'payload')));
    IF (r->>'ok')::boolean IS NOT TRUE
       OR (SELECT count(*) FROM finance.import_staging s WHERE s.id = ANY (v_ids) AND s.status = 'declined') <> 3
       OR (SELECT count(*) FROM finance.recurring_suggestion_dismissals d WHERE d.account_id = v_acct) <> 3 THEN
        RAISE EXCEPTION 'FAIL [G6 none]: %', r; END IF;
    IF finance.fn_prompt_answer_recurring_group('{"key":"x"}')->>'reason' <> 'unknown_option' THEN RAISE EXCEPTION 'FAIL [G6 unbekannt]'; END IF;
    IF finance.fn_prompt_answer_recurring_group('{}')->>'reason' IS DISTINCT FROM 'unknown_option' THEN RAISE EXCEPTION 'FAIL [G6 fehlt]'; END IF;

    -- G6b Einzeln entscheiden, wenn nichts mehr offen ist -> already_decided, kein reply
    r := finance.fn_prompt_answer_recurring_group(jsonb_build_object('key', 'each', 'chat_id', '7901', 'lang', 'de',
             'prompt', jsonb_build_object('payload', v_pr->'payload')));
    IF r ? 'reply' OR r->>'append' <> core.fn_ui_text('finance.recurring_group.already_decided', 'de') THEN
        RAISE EXCEPTION 'FAIL [G6b nichts offen]: %', r; END IF;

    -- G7 eine Adresse fuer die Einzel-Nachricht
    DELETE FROM agent.chat_prompts;
    UPDATE finance.import_staging SET status = 'staged', sent_version = NULL WHERE id = v_ids[1];
    IF finance.fn_get_recurring_suggestion_queue('{"chat_id":"7901"}')->'items'->0->>'message'
       IS DISTINCT FROM finance.fn_recurring_suggestion_offer(v_ids[1],
            finance.fn_recurring_suggestion_measure((SELECT payload FROM finance.import_staging WHERE id = v_ids[1])), 'de')->>'message' THEN
        RAISE EXCEPTION 'FAIL [G7 eine Adresse]'; END IF;
    RAISE NOTICE 'PASS [recurring_suggestion_group G1-G7]';
END $$;
ROLLBACK;
