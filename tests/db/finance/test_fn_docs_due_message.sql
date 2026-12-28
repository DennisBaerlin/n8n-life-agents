-- ============================================================
-- test_fn_docs_due_message -- Inhalt der Erinnerungen Monats-Check und Renten-Check (Bild und Text aus einer Adresse)
--   finance.fn_docs_due_picture: dieselben Zeilen als fertige Bild-Daten (ein Eintrag progress, mehrere list, mehr als ein Bild traegt keins).
--   finance.fn_docs_due_message: Zeilen in der Reihenfolge der Faelligkeits-fn, Zeichen und Name getrennt, die Zeile sagt
--   per finance.fn_statement_request, was zu schicken ist, die Notiz bittet einheitlich darum; Art (Auszug, Datei, gemischt)
--   waehlt nur den Satz; die Text-Fassung traegt Kopf mit Stichtag, je Eintrag eine
--   Zeile, Anleitung nur bei PDF-Konten. Alle anderen Konten und Renten
--   werden im Test geschlossen bzw. pausiert, damit nur die eigenen zaehlen. Werte erfunden, Zeitraum 2030.
-- ============================================================
BEGIN;
UPDATE finance.accounts SET status = 'closed' WHERE status = 'active';
UPDATE finance.pension SET status = 'paused' WHERE status = 'active';
CREATE FUNCTION pg_temp.dm_acc(p_name text, p_bank text) RETURNS int LANGUAGE plpgsql AS $$
DECLARE v_id INT;
BEGIN
    v_id := (finance.fn_create_account(jsonb_build_object('name', p_name, 'account_type', 'cash', 'currency', 'EUR',
                 'bank', p_bank))->>'account_id')::int;
    IF v_id IS NULL THEN RAISE EXCEPTION 'SETUP %', p_name; END IF;
    UPDATE finance.accounts SET opening_balance_date = NULL, last_reconciled_at = NULL,
                                created_at = TIMESTAMPTZ '2030-01-02 10:00+00' WHERE id = v_id;
    RETURN v_id;
END $$;
CREATE FUNCTION pg_temp.dm_key(t jsonb) RETURNS text LANGUAGE sql AS $$ SELECT t->>'value' $$;
CREATE FUNCTION pg_temp.dm(p_today date) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_docs_due_message(jsonb_build_object('kind', 'statements'), p_today)
$$;
DO $$
DECLARE
    N3 DATE := DATE '2030-11-03';
    v_giro INT; v_spar INT; v_file INT; v_r JSONB; v_row JSONB;
BEGIN
    -- [1] nichts faellig: count 0, keine Zeilen, Text-Fassung trotzdem vorhanden
    v_r := pg_temp.dm(N3);
    IF (v_r->>'ok')::boolean IS DISTINCT FROM true OR (v_r->>'count')::int <> 0 OR jsonb_array_length(v_r->'rows') <> 0 THEN
        RAISE EXCEPTION 'FAIL [1 nichts faellig]: %', v_r; END IF;
    IF v_r->>'off_key' <> 'reconcile_accounts' OR v_r->>'text_data' <> 'docs:text:statements' THEN
        RAISE EXCEPTION 'FAIL [1 Knopf-Daten]: %', v_r; END IF;

    -- [2] ein PDF-Konto, Name beginnt mit einem Listen-Zeichen -> Zeichen in symbol, Name ohne Zeichen
    -- Bestandsname mit Zeichen (die Anlage-fn lehnt das heute ab, deshalb direkt gesetzt)
    v_giro := pg_temp.dm_acc('__dm Tulvari', 'Murtavesk');
    UPDATE finance.accounts SET name = '🏦 __dm Tulvari', last_reconciled_at = DATE '2030-09-30', last_reconciled_balance = 5182.65 WHERE id = v_giro;
    v_r := pg_temp.dm(N3);
    v_row := v_r->'rows'->0;
    IF (v_r->>'count')::int <> 1 OR (v_row->>'id')::int <> v_giro OR v_row->>'name' <> '__dm Tulvari' OR v_row->>'symbol' <> '🏦'
       OR (v_row->>'file_export')::boolean THEN RAISE EXCEPTION 'FAIL [2 Zeile]: %', v_row; END IF;
    IF jsonb_array_length(v_row->'detail') <> 1 OR v_row->'detail'->0 IS DISTINCT FROM finance.fn_statement_request(DATE '2030-09-30', DATE '2030-10-31', false, false)
       THEN RAISE EXCEPTION 'FAIL [2 Anforderung]: %', v_row; END IF;
    IF pg_temp.dm_key(v_r->'head') <> 'finance.dialog.monthly_check_pic_head_one' OR pg_temp.dm_key(v_r->'note') <> 'finance.dialog.monthly_check_pic_note'
       OR pg_temp.dm_key(v_r->'cap') <> 'finance.dialog.monthly_check_cap_one' OR v_r->'cap'->'params'->>'name' <> '__dm Tulvari' THEN
        RAISE EXCEPTION 'FAIL [2 Kopf und Satz]: %', v_r; END IF;
    -- Text-Fassung: Kopf mit Stichtag, eine Zeile mit dem Anzeigenamen, Anleitung (PDF-Konto)
    IF jsonb_array_length(v_r->'text') <> 3 OR pg_temp.dm_key(v_r->'text'->0->0) <> 'finance.dialog.monthly_check_intro'
       OR v_r->'text'->0->0->'params'->'date'->>'value' <> '2030-10-31'
       OR pg_temp.dm_key(v_r->'text'->1->0) <> 'finance.dialog.monthly_check_line' OR v_r->'text'->1->0->'params'->>'name' <> '🏦 __dm Tulvari'
       OR pg_temp.dm_key(v_r->'text'->2->0) <> 'finance.dialog.monthly_check_howto' THEN RAISE EXCEPTION 'FAIL [2 Text]: %', v_r->'text'; END IF;

    -- [3] noch nie bestaetigt -> Anforderung ohne Stand, im Text monthly_check_never; steht vorn (Reihenfolge der Faelligkeits-fn)
    v_spar := pg_temp.dm_acc('__dm Pexomin', 'Murtavesk');
    v_r := pg_temp.dm(N3);
    IF (v_r->>'count')::int <> 2 OR (v_r->'rows'->0->>'id')::int <> v_spar THEN RAISE EXCEPTION 'FAIL [3 Reihenfolge]: %', v_r->'rows'; END IF;
    IF v_r->'rows'->0->'detail'->0 IS DISTINCT FROM finance.fn_statement_request(NULL, DATE '2030-10-31', false, false)
       OR v_r->'text'->1->0->'params'->'date'->>'value' <> 'finance.dialog.monthly_check_never' THEN RAISE EXCEPTION 'FAIL [3 nie]: %', v_r; END IF;
    IF pg_temp.dm_key(v_r->'head') <> 'finance.dialog.monthly_check_pic_head' OR (v_r->'head'->'params'->>'n')::int <> 2
       OR pg_temp.dm_key(v_r->'cap') <> 'finance.dialog.monthly_check_cap' OR pg_temp.dm_key(v_r->'note') <> 'finance.dialog.monthly_check_pic_note' THEN
        RAISE EXCEPTION 'FAIL [3 zwei PDF-Konten]: %', v_r; END IF;
    IF (SELECT array_agg((e->>'id')::int ORDER BY o) FROM jsonb_array_elements(v_r->'rows') WITH ORDINALITY x(e, o))
       IS DISTINCT FROM (SELECT array_agg((e->>'account_id')::int ORDER BY o) FROM jsonb_array_elements(finance.fn_statements_due(N3)->'accounts') WITH ORDINALITY x(e, o)) THEN
        RAISE EXCEPTION 'FAIL [3 dieselben Konten wie fn_statements_due]: %', v_r->'rows'; END IF;

    -- [4] gemischt: Datei-Konto (Export-Profil N26) -> Zeile nennt die Datei samt Zeitraum, Satz gemischt, Notiz gleich, Anleitung bleibt
    v_file := pg_temp.dm_acc('__dm Gostrevan', 'N26');
    UPDATE finance.accounts SET last_reconciled_at = DATE '2030-09-30', last_reconciled_balance = 5182.65 WHERE id = v_file;
    v_r := pg_temp.dm(N3);
    SELECT e INTO v_row FROM jsonb_array_elements(v_r->'rows') e WHERE (e->>'id')::int = v_file;
    IF NOT (v_row->>'file_export')::boolean OR jsonb_array_length(v_row->'detail') <> 1
       OR v_row->'detail'->0 IS DISTINCT FROM finance.fn_statement_request(DATE '2030-09-30', DATE '2030-10-31', true, false)
       OR pg_temp.dm_key(v_row->'detail'->0) <> 'finance.dialog.monthly_check_pic_file_range' THEN RAISE EXCEPTION 'FAIL [4 Datei-Zeile]: %', v_row; END IF;
    IF pg_temp.dm_key(v_r->'cap') <> 'finance.dialog.monthly_check_cap_mixed' OR pg_temp.dm_key(v_r->'note') <> 'finance.dialog.monthly_check_pic_note'
       OR jsonb_array_length(v_r->'text') <> 3 THEN RAISE EXCEPTION 'FAIL [4 gemischt]: %', v_r; END IF;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_r->'text'->1) l WHERE l->>'value' = 'finance.dialog.monthly_check_line_file') THEN
        RAISE EXCEPTION 'FAIL [4 Text-Zeile Datei]: %', v_r->'text'; END IF;

    -- [5] nur Datei-Konten: Satz der Datei-Fassung, Zeile mit Zeitraum, keine PDF-Anleitung
    UPDATE finance.accounts SET last_reconciled_at = DATE '2030-10-31' WHERE id IN (v_giro, v_spar);
    v_r := pg_temp.dm(N3);
    v_row := v_r->'rows'->0;
    IF (v_r->>'count')::int <> 1 OR pg_temp.dm_key(v_row->'detail'->0) <> 'finance.dialog.monthly_check_pic_file_range'
       OR pg_temp.dm_key(v_r->'cap') <> 'finance.dialog.monthly_check_cap_one_file' OR pg_temp.dm_key(v_r->'note') <> 'finance.dialog.monthly_check_pic_note'
       OR jsonb_array_length(v_r->'text') <> 2 THEN RAISE EXCEPTION 'FAIL [5 nur Datei]: %', v_r; END IF;

    -- [6] unbekannte Art
    v_r := finance.fn_docs_due_message('{"kind":"x"}'::jsonb);
    IF (v_r->>'ok')::boolean OR v_r->>'reason' <> 'bad_kind' THEN RAISE EXCEPTION 'FAIL [6 bad_kind]: %', v_r; END IF;
    RAISE NOTICE 'PASS [1-6 Monats-Check]';
END $$;

-- Renten: Person in der grauen Zeile, im Satz in Klammern; Zeichen nach Art; nie / letzte Information
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__dm_p__', 'Ondrik Valtessu', 'owner')
ON CONFLICT (person_id) DO UPDATE SET full_name = excluded.full_name, role = excluded.role;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'dm', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__dm_p__','first_name','Ondrik','last_name','Valtessu','role','owner','birth_date','1980-01-01','telegram_user_id',7931,'language','de','as_of','2026-01-01')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
DO $$
DECLARE
    v_stat INT; v_occ INT; v_r JSONB; v_row JSONB; v_owner TEXT;
BEGIN
    INSERT INTO finance.pension (name, pension_type, owner_person_id) VALUES ('__dm Kribonel Usmatro', 'statutory', '__dm_p__') RETURNING id INTO v_stat;
    INSERT INTO finance.pension (name, pension_type) VALUES ('__dm Femdalur Ostrovik', 'occupational') RETURNING id INTO v_occ;
    INSERT INTO finance.pension_statements (pension_id, statement_date) VALUES (v_occ, core.fn_today() - 1127);
    SELECT owner INTO v_owner FROM finance.pension_overview WHERE id = v_stat;

    v_r := finance.fn_docs_due_message('{"kind":"pensions"}'::jsonb);
    IF (v_r->>'count')::int <> 2 OR v_r->>'off_key' <> 'remind_pension_statement' OR v_r->>'text_data' <> 'docs:text:pensions' THEN
        RAISE EXCEPTION 'FAIL [R1 Renten]: %', v_r; END IF;
    SELECT e INTO v_row FROM jsonb_array_elements(v_r->'rows') e WHERE (e->>'id')::int = v_stat;
    IF v_row->>'symbol' <> '🏛️' OR v_row->>'name' <> '__dm Kribonel Usmatro' OR v_row->'detail'->>0 <> v_owner
       OR pg_temp.dm_key(v_row->'detail'->1) <> 'finance.dialog.pension_statement_pic_never'
       OR v_row->>'label' <> '__dm Kribonel Usmatro (' || v_owner || ')' THEN RAISE EXCEPTION 'FAIL [R2 Person in der grauen Zeile]: %', v_row; END IF;
    SELECT e INTO v_row FROM jsonb_array_elements(v_r->'rows') e WHERE (e->>'id')::int = v_occ;
    IF v_row->>'symbol' <> '🏢' OR jsonb_array_length(v_row->'detail') <> 1
       OR v_row->'detail'->0->'params'->'date'->>'value' <> (core.fn_today() - 1127)::text THEN RAISE EXCEPTION 'FAIL [R3 ohne Person]: %', v_row; END IF;
    IF pg_temp.dm_key(v_r->'cap') <> 'finance.dialog.pension_statement_cap' OR jsonb_array_length(v_r->'text') <> 3
       OR pg_temp.dm_key(v_r->'text'->2->0) <> 'finance.dialog.pension_statement_howto' THEN RAISE EXCEPTION 'FAIL [R4 Satz und Text]: %', v_r; END IF;
    -- eine Rente: Satz mit Name samt Person
    UPDATE finance.pension SET status = 'paused' WHERE id = v_occ;
    v_r := finance.fn_docs_due_message('{"kind":"pensions"}'::jsonb);
    IF pg_temp.dm_key(v_r->'cap') <> 'finance.dialog.pension_statement_cap_one' OR v_r->'cap'->'params'->>'name' <> '__dm Kribonel Usmatro (' || v_owner || ')'
       OR pg_temp.dm_key(v_r->'head') <> 'finance.dialog.pension_statement_pic_head_one' THEN RAISE EXCEPTION 'FAIL [R5 eine Rente]: %', v_r; END IF;
    RAISE NOTICE 'PASS [R1-R5 Renten-Check]';
END $$;
-- Bild-Daten: der Soll-Wortlaut ist von Hand geschrieben, die Texte stehen dafuer fest im Katalog
INSERT INTO core.ui_texts (key, lang, text, package) VALUES
  ('finance.dialog.monthly_check_pic_title', 'de', 'Monats-Check', 'finance'), ('finance.dialog.monthly_check_pic_head', 'de', '{n} Konten', 'finance'),
  ('finance.dialog.monthly_check_pic_head_one', 'de', '1 Konto', 'finance'), ('finance.dialog.monthly_check_pic_note', 'de', 'Bitte schick mir hier im Chat:', 'finance'),
  -- welche der drei Zeilen kommt, haengt vom heutigen Tag ab (geprueft oben mit festem Stichtag)
  ('finance.dialog.monthly_check_pic_stmt_until', 'de', 'Auszug', 'finance'), ('finance.dialog.monthly_check_pic_stmt_one', 'de', 'Auszug', 'finance'),
  ('finance.dialog.monthly_check_pic_stmt_many', 'de', 'Auszug', 'finance'),
  ('finance.dialog.monthly_check_cap_one', 'de', 'Mir fehlt der neueste Kontoauszug für „{name}“.', 'finance'),
  ('finance.dialog.monthly_check_cap', 'de', 'Mir fehlen Kontoauszüge von {n} Konten.', 'finance'),
  ('finance.dialog.pension_statement_pic_never', 'de', 'noch keine Renteninformation', 'finance'),
  ('core.list.stamp', 'de', 'Stand {date}', 'core'), ('core.list.show_text', 'de', 'Als Text zeigen', 'core'),
  ('core.reminders.btn_off', 'de', 'Abschalten', 'core')
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.ui_languages (code, name, locale, date_pattern, ord) VALUES ('de', 'Deutsch', 'de-DE', 'DD.MM.YYYY', 1) ON CONFLICT (code) DO UPDATE SET date_pattern = excluded.date_pattern;
INSERT INTO core.config (package, category, key, value) VALUES ('core', 'cards', 'list_max_rows', '7') ON CONFLICT (category, key) DO UPDATE SET value = '7';
DO $$
DECLARE
    v_r JSONB; v_id INT; i INT;
    v_stamp TEXT := 'Stand ' || to_char(core.fn_today(), 'DD.MM.YYYY');
BEGIN
    UPDATE finance.accounts SET status = 'closed' WHERE status = 'active';
    IF finance.fn_docs_due_picture('{"kind":"statements","lang":"de"}') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [P0 nichts faellig]'; END IF;
    v_id := pg_temp.dm_acc('__dm Tulvari', 'Murtavesk');
    UPDATE finance.accounts SET created_at = now() - interval '100 days' WHERE id = v_id;   -- hier gilt der heutige Tag, nicht 2030
    v_r := finance.fn_docs_due_picture('{"kind":"statements","lang":"de"}');
    IF v_r->>'template' IS DISTINCT FROM 'progress' OR v_r->>'lang' <> 'de' OR v_r->>'caption' <> 'Mir fehlt der neueste Kontoauszug für „__dm Tulvari“.'
       OR v_r->'data'->>'title' <> 'Monats-Check' OR v_r->'data'->>'headline' <> '1 Konto' OR v_r->'data'->>'subline' <> 'Bitte schick mir hier im Chat:'
       OR (v_r->'data'->>'cells')::int <> 0 OR jsonb_array_length(v_r->'data'->'rows') <> 1 OR v_r->'data'->'rows'->0->>'name' <> '__dm Tulvari'
       OR v_r->'data'->'rows'->0->>'detail' IS DISTINCT FROM 'Auszug' OR v_r->'data'->>'stamp' <> v_stamp
       THEN RAISE EXCEPTION 'FAIL [P1 ein Konto]: %', v_r; END IF;
    IF v_r->'buttons' IS DISTINCT FROM '[[{"text":"Als Text zeigen","data":"docs:text:statements"}],[{"text":"Abschalten","data":"cron_off:reconcile_accounts"}]]'::jsonb
       THEN RAISE EXCEPTION 'FAIL [P1 Knoepfe]: %', v_r->'buttons'; END IF;
    FOR i IN 2..7 LOOP PERFORM pg_temp.dm_acc('__dm Konto ' || i, 'Murtavesk'); END LOOP;
    UPDATE finance.accounts SET created_at = now() - interval '100 days' WHERE status = 'active';
    v_r := finance.fn_docs_due_picture('{"kind":"statements","lang":"de"}');
    IF v_r->>'template' IS DISTINCT FROM 'list' OR v_r->'data'->>'headline' <> '7 Konten' OR jsonb_array_length(v_r->'data'->'groups'->0->'rows') <> 7
       OR v_r->>'caption' <> 'Mir fehlen Kontoauszüge von 7 Konten.' OR v_r->'data'->>'stamp' <> v_stamp THEN RAISE EXCEPTION 'FAIL [P2 sieben Konten]: %', v_r; END IF;
    PERFORM pg_temp.dm_acc('__dm Konto 8', 'Murtavesk');
    UPDATE finance.accounts SET created_at = now() - interval '100 days' WHERE status = 'active';
    IF finance.fn_docs_due_picture('{"kind":"statements","lang":"de"}') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [P3 acht Konten passen in kein Bild]'; END IF;
    -- Rente: Person und Stand in der grauen Zeile, Abschalten der Renten-Erinnerung
    v_r := finance.fn_docs_due_picture('{"kind":"pensions","lang":"de"}');
    IF v_r->'data'->'rows'->0->>'detail' IS DISTINCT FROM (SELECT owner FROM finance.pension_overview WHERE name = '__dm Kribonel Usmatro') || ' · noch keine Renteninformation'
       OR v_r->'buttons'->1->0->>'data' <> 'cron_off:remind_pension_statement' THEN RAISE EXCEPTION 'FAIL [P4 Rente]: %', v_r; END IF;
    IF finance.fn_docs_due_picture('{"kind":"x","lang":"de"}') IS NOT NULL THEN RAISE EXCEPTION 'FAIL [P5 unbekannte Art]'; END IF;
    RAISE NOTICE 'PASS [P0-P5 Bild-Daten]';
END $$;
ROLLBACK;
