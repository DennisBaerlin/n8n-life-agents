-- tests/db/finance/test_fn_bank_todo_nudge.sql
-- Nachfrage „Dauerauftrag noch offen“: an welchem Tag sie kommt (Soll-Tabelle von Hand), dass „Noch nicht“ denselben Tag nennt, an dem der Bot
-- wirklich fragt, und was sie zeigt (Karte, Text-Fassung, Liste). Werte erfunden.
BEGIN;
-- Die Test-Datenbank enthaelt keine Katalogtexte: Kopien der deutschen Texte aus packages/finance/locales und packages/core/locales.
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT k, 'de', t, split_part(k, '.', 1) FROM (VALUES
  ('finance.card.before', 'Vorher'), ('finance.card.after', 'Nachher'), ('finance.card.amount', 'Betrag'), ('finance.card.when', 'Wann'),
  ('finance.card.from_account', 'von {account}'), ('finance.card.to_account', 'auf {account}'), ('finance.card.every_month_day', 'am {day}. jedes Monats'),
  ('finance.card.line_from', 'Von: {account}'), ('finance.card.line_from_bank', 'Von: {account} ({bank})'),
  ('finance.card.line_to', 'Auf: {account}'), ('finance.card.line_to_bank', 'Auf: {account} ({bank})'),
  ('finance.card.line_amount', 'Betrag: {amount}'), ('finance.card.line_amount_change', 'Betrag: vorher {before}, nachher {after}'),
  ('finance.card.line_effective', 'Gilt ab: {date}'), ('finance.card.line_when', 'Wann: {when}'), ('finance.card.line_when_change', 'Wann: vorher {before}, nachher {after}'),
  ('finance.label.effective_from', 'Gilt ab'),
  ('finance.bank_todo.pic_title', 'Dauerauftrag noch offen'),
  ('finance.bank_todo.hint_change', 'Ändere den Dauerauftrag bei {bank}{holder} selbst auf {amount}.'),
  ('finance.bank_todo.hint_change_generic', 'Ändere den Dauerauftrag bei deiner Bank{holder} selbst auf {amount}.'),
  ('finance.bank_todo.hint_change_terms', 'Ändere den Dauerauftrag bei {bank}{holder} selbst.'),
  ('finance.bank_todo.hint_change_terms_generic', 'Ändere den Dauerauftrag bei deiner Bank{holder} selbst.'),
  ('finance.bank_todo.hint_setup', 'Richte den Dauerauftrag bei {bank}{holder} selbst ein.'),
  ('finance.bank_todo.hint_setup_generic', 'Richte den Dauerauftrag bei deiner Bank{holder} selbst ein.'),
  ('finance.bank_todo.ask_change', 'Hast du den Dauerauftrag bei {bank}{holder} schon geändert?'),
  ('finance.bank_todo.ask_change_generic', 'Hast du den Dauerauftrag bei deiner Bank{holder} schon geändert?'),
  ('finance.bank_todo.ask_setup', 'Hast du den Dauerauftrag bei {bank}{holder} schon eingerichtet?'),
  ('finance.bank_todo.ask_setup_generic', 'Hast du den Dauerauftrag bei deiner Bank{holder} schon eingerichtet?'),
  ('finance.bank_todo.btn_yes', 'Ja, erledigt'), ('finance.bank_todo.btn_later', 'Noch nicht'),
  ('finance.bank_todo.intro', 'Das stellst du bei {bank}{holder} ein:'), ('finance.bank_todo.nudge', 'Hast du das schon bei {bank}{holder} eingestellt?'),
  ('finance.bank_todo.howto', 'Tippe, wenn alles bei dieser Bank eingerichtet ist.'), ('finance.bank_todo.btn_done', 'Bei {bank} erledigt'),
  ('finance.bank_todo.rhythm_days', 'monatlich am {days}.'),
  ('core.fmt.on_last_day', 'am Monatsende'), ('core.fmt.on_second_last_day', 'am vorletzten Tag im Monat'),
  ('core.fmt.day_month', '{day}.{month}'), ('core.fmt.day_month_year', '{day}.{month}'),
  ('core.list.stamp', 'Stand {date}'), ('core.list.show_text', 'Als Text zeigen'), ('core.reminders.btn_off', 'Abschalten')) x(k, t)
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.ui_texts (key, lang, text, package) SELECT 'core.fmt.month_' || m, 'de', m::text, 'core' FROM generate_series(1, 12) m
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
INSERT INTO core.package_registry (package, status) VALUES ('core', 'active'), ('finance', 'active') ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO agent.persons (person_id, full_name, role) VALUES ('__bn_o__', 'Olli Muster', 'owner'), ('__bn_p__', 'Petra Muster', 'partner') ON CONFLICT (person_id) DO NOTHING;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'bn', NULL, 'lazy', 'x', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons', jsonb_build_array(
    jsonb_build_object('person_id','__bn_o__','first_name','Olli','last_name','Muster','role','owner','birth_date','1980-01-01','telegram_user_id',7931,'language','de','as_of','2026-10-23'),
    jsonb_build_object('person_id','__bn_p__','first_name','Petra','last_name','Muster','role','partner','birth_date','1982-01-01','telegram_user_id',7932,'language','de','as_of','2026-10-23')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata;
INSERT INTO core.cron_labels (cron_key, package, scope, default_enabled) VALUES
  ('remind_bank_todo', 'finance', 'household', TRUE), ('remind_bank_todo_person', 'finance', 'person', TRUE)
ON CONFLICT (cron_key) DO UPDATE SET scope = excluded.scope, default_enabled = excluded.default_enabled;
INSERT INTO core.config (package, category, key, value) VALUES
  ('finance', 'cron_enable', 'remind_bank_todo', 'true'), ('finance', 'cron_enable', 'remind_bank_todo_person', 'true'),
  ('finance', 'finance', 'bank_todo_nudge_days', '7,21'), ('finance', 'finance', 'bank_todo_lead_days', '2')
ON CONFLICT (category, key) DO UPDATE SET value = excluded.value;
DELETE FROM finance.bank_todos;

CREATE FUNCTION pg_temp.mk(p_acct int, p_tgt int, p_from date, p_dom int DEFAULT 1, p_amount numeric DEFAULT -1400) RETURNS int LANGUAGE sql AS $f$
  INSERT INTO finance.recurring_payments (name, account_id, target_account_id, amount, schedule_unit, schedule_day_of_month, first_payment_date, valid_from, created_at)
  VALUES ('Ausgleich', p_acct, p_tgt, p_amount, 'month', p_dom, p_from, p_from, now() - interval '90 days') RETURNING id;
$f$;
-- Bank-Punkt, der am Tag heute + p_day gemeldet wurde, Merker wie nach gelungenem Senden
CREATE FUNCTION pg_temp.told(p_rp int, p_event text, p_day int DEFAULT 0) RETURNS int LANGUAGE plpgsql AS $f$
DECLARE v int;
BEGIN
  INSERT INTO finance.bank_todos (head_id, event, first_sent_at) VALUES (finance.fn_recurring_lineage_head(p_rp), p_event, now() + make_interval(days => p_day)) RETURNING id INTO v;
  INSERT INTO core.notification_state (source, key, state, last_fired_at) SELECT 'finance:bank_todo', v || ':r0:' || w, 'fired', now() + make_interval(days => p_day) FROM unnest(ARRAY['owner', '__bn_p__']) w;
  RETURN v;
END $f$;
-- die Morgen bis Tag p_until: an welchen Tagen der Bot fragt; nach jeder Frage (und am Anfang) muss fn_bank_todo_next_ask genau den naechsten nennen
CREATE FUNCTION pg_temp.days(p_ids int[], p_from int, p_until int) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE t date := core.fn_today(); d int; r jsonb; v_days int[] := '{}'; v_said date[] := ARRAY[finance.fn_bank_todo_next_ask(p_ids, 'owner', t + p_from)]; i int;
BEGIN
  FOR d IN p_from + 1 .. p_until LOOP
    r := finance.fn_bank_todo_morning('{"person_id": "__bn_o__", "chat_id": "7931", "role": "owner"}', t + d);
    CONTINUE WHEN r = '[]'::jsonb;
    UPDATE core.notification_state SET expires_at = NULL, last_fired_at = now() + make_interval(days => d) WHERE source = 'finance:bank_todo' AND expires_at IS NOT NULL;
    v_days := v_days || d; v_said := v_said || finance.fn_bank_todo_next_ask(p_ids, 'owner', t + d);
  END LOOP;
  FOR i IN 1 .. cardinality(v_said) LOOP
    IF v_said[i] IS DISTINCT FROM t + v_days[i] THEN RAISE EXCEPTION 'FAIL [angekuendigter Tag]: % statt % (Tage %)', v_said[i] - t, v_days[i], v_days; END IF;
  END LOOP;
  RETURN array_to_string(v_days, ',');
END $f$;
CREATE FUNCTION pg_temp.shown(p_id int, p_person text DEFAULT '__bn_o__') RETURNS jsonb LANGUAGE sql AS $f$
  SELECT core.fn_open_items(p_person, 'bank_todo:' || p_id)->'items'->0->'reply';
$f$;
CREATE FUNCTION pg_temp.is(p_got text, p_want text, p_what text) RETURNS void LANGUAGE plpgsql AS $f$
BEGIN IF p_got IS DISTINCT FROM p_want THEN RAISE EXCEPTION E'FAIL [%]:\n%\nstatt\n%', p_what, p_got, p_want; END IF; END; $f$;

-- [1] Tage. Soll-Tabelle des Plans, Gilt ab 1.2.: Ja 12.1. (20 Tage vorher) -> 25.1. = Tag 13; 24.1. (8) -> 30.1. = Tag 6; 25.1. (7) -> 30.1. = Tag 5;
-- 29.1. (3) -> 30.1. = Tag 1. Die zweite bleibt an Tag 21. Beginn morgen oder uebermorgen: morgen. Gilt schon (heute, frueher): Tag 7 wie bisher.
-- Beginn in 60 Tagen: nur eine, 7 Tage vorher. Beenden: nie.
DO $$
DECLARE t date := core.fn_today(); v_a int; v_h int; v_rp int; v_id int; v_b int; v_ev text; c record;
BEGIN
  INSERT INTO finance.accounts (name, account_type, currency, status, bank, owner_person_id) VALUES ('Girokonto', 'cash', 'EUR', 'active', 'Lindenbank', '__bn_o__') RETURNING id INTO v_a;
  INSERT INTO finance.accounts (name, account_type, currency, status, bank) VALUES ('Haushaltskonto', 'cash', 'EUR', 'active', 'Musterbank') RETURNING id INTO v_h;
  FOREACH v_ev IN ARRAY ARRAY['setup', 'change', 'stop'] LOOP
    FOR c IN SELECT * FROM (VALUES (20, '13,21'), (8, '6,21'), (7, '5,21'), (3, '1,21'), (2, '1,21'), (1, '1,21'), (0, '7,21'), (-30, '7,21'), (60, '53')) x(gap, want) LOOP
      BEGIN
        v_rp := pg_temp.mk(v_a, v_h, t + c.gap);
        v_id := pg_temp.told(v_rp, v_ev);
        PERFORM pg_temp.is(pg_temp.days(ARRAY[v_id], 0, 62), CASE v_ev WHEN 'stop' THEN '' ELSE c.want END, format('%s, gilt ab in %s Tagen', v_ev, c.gap));
        RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
      EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
      END;
    END LOOP;
  END LOOP;

  -- [2] An Tag 12 kam die Liste wegen eines zweiten Auftrags (gilt ab in 60 Tagen): Die Runde von Tag 13 wartet, hoechstens aber bis 2 Tage vor „Gilt ab“
  -- (Tag 18 statt 19). Die zweite Runde (Tag 21) haelt den Abstand von 7 Tagen: Tag 25. Der zweite Auftrag fragt an Tag 53.
  BEGIN
    v_id := pg_temp.told(pg_temp.mk(v_a, v_h, t + 20), 'change');
    v_b := pg_temp.told(pg_temp.mk(v_a, v_h, t + 60), 'setup', 12);
    PERFORM pg_temp.is(pg_temp.days(ARRAY[v_id, v_b], 12, 62), '18,25,53', 'Liste kam an Tag 12');
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;
  -- Der erste gilt ab Tag 54 und hat nur eine Nachfrage (Tag 47). Die Liste kam an Tag 46 wegen eines zweiten, der schon gilt: Sie wartet bis Tag 52.
  -- Der zweite (Tag 53) ist damit mitgefragt und meldet sich an Tag 46 + 21 = 67 wieder.
  BEGIN
    v_id := pg_temp.told(pg_temp.mk(v_a, v_h, t + 54), 'change');
    v_b := pg_temp.told(pg_temp.mk(v_a, v_h, t + 40), 'setup', 46);
    PERFORM pg_temp.is(pg_temp.days(ARRAY[v_id, v_b], 46, 80), '52,67', 'einzige Nachfrage, Liste kam an Tag 46');
    RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
  EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
  END;
  -- „Gilt ab“ 23, 24 oder 27 Tage nach der Meldung: Die zweite Runde (Tag 21) beginnt vor dem spaetesten Tag (21, 22, 25). Kam 8 Tage vor „Gilt ab“ die
  -- Liste, ist bis dahin noch nie nachgefragt worden, und der spaeteste Tag gilt trotzdem. Danach fragt nur noch der zweite Auftrag (Tag 53).
  FOR c IN SELECT * FROM (VALUES (23, 15, '21,53'), (24, 16, '22,53'), (27, 19, '25,53')) x(gap, list, want) LOOP
    BEGIN
      v_id := pg_temp.told(pg_temp.mk(v_a, v_h, t + c.gap), 'change');
      v_b := pg_temp.told(pg_temp.mk(v_a, v_h, t + 60), 'setup', c.list);
      PERFORM pg_temp.is(pg_temp.days(ARRAY[v_id, v_b], c.list, 62), c.want, format('gilt ab in %s Tagen, Liste kam an Tag %s', c.gap, c.list));
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;
  RAISE NOTICE 'PASS [1-2] Tage der Nachfrage';
END $$;

-- [3] Karte und Text-Fassung
DO $$
DECLARE
  t date := core.fn_today(); f date := (date_trunc('month', core.fn_today()) + interval '2 months')::date; v_a int; v_h int; v_rp int; v_new int; v_id int; v_id2 int; v_g int; r jsonb; d jsonb;
  v_ab text := extract(day FROM (date_trunc('month', core.fn_today()) + interval '2 months'))::int || '.' || extract(month FROM (date_trunc('month', core.fn_today()) + interval '2 months'))::int;
  v_eur text := core.fn_fmt_money(1400, 'EUR', 'de'); v_eur2 text := core.fn_fmt_money(1550, 'EUR', 'de');
BEGIN
  SELECT id INTO v_a FROM finance.accounts WHERE name = 'Girokonto' AND bank = 'Lindenbank';
  SELECT id INTO v_h FROM finance.accounts WHERE name = 'Haushaltskonto' AND bank = 'Musterbank';
  v_rp := pg_temp.mk(v_a, v_h, t - 90);
  v_new := (finance.fn_split_recurring_payment(v_rp, f, -1550, NULL, NULL, NULL, NULL, NULL, NULL)->>'recurring_payment_id')::int;

  -- noch nie gemeldet oder gerade unterwegs (Merker mit Frist): die Liste wie bisher
  INSERT INTO finance.bank_todos (head_id, event, first_sent_at) VALUES (v_new, 'change', now()) RETURNING id INTO v_id;
  PERFORM core.fn_morning_reserve('finance:bank_todo', v_id || ':r0:owner');
  r := pg_temp.shown(v_id);
  IF r ? 'picture' OR r->>'text' NOT LIKE 'Das stellst du bei Lindenbank ein:%' THEN RAISE EXCEPTION 'FAIL [erste Meldung]: %', r; END IF;

  -- gemeldet -> Karte, Aenderung
  UPDATE core.notification_state SET expires_at = NULL WHERE source = 'finance:bank_todo' AND key = v_id || ':r0:owner';
  r := pg_temp.shown(v_id); d := r->'picture'->'data';
  PERFORM pg_temp.is((d - 'stamp' - 'accounts')::text, jsonb_build_object('title', 'Dauerauftrag noch offen',
      'body', jsonb_build_array(
        jsonb_build_object('change', jsonb_build_object('before', jsonb_build_object('label', 'Vorher', 'value', v_eur), 'after', jsonb_build_object('label', 'Nachher', 'value', v_eur2))),
        jsonb_build_object('fact', jsonb_build_object('name', 'Gilt ab', 'value', v_ab)), jsonb_build_object('fact', jsonb_build_object('name', 'Wann', 'value', 'am 1. jedes Monats'))),
      'hint', 'Ändere den Dauerauftrag bei Lindenbank selbst auf ' || v_eur2 || '.')::text, 'Karte aendern');
  PERFORM pg_temp.is((SELECT string_agg(concat_ws('/', a->>'name', a->>'detail'), ', ' ORDER BY o) FROM jsonb_array_elements(d->'accounts') WITH ORDINALITY x(a, o)),
      'von Girokonto/Lindenbank, auf Haushaltskonto/Musterbank', 'Konten');
  PERFORM pg_temp.is(concat_ws('|', r->'picture'->>'template', r->'picture'->>'lang', r->'picture'->>'caption', d->>'stamp'),
      'notice|de|Hast du den Dauerauftrag bei Lindenbank schon geändert?|Stand ' || core.fn_fmt_date(t, 'de'), 'Bild');
  PERFORM pg_temp.is((r->'picture'->'buttons')::text, format('[[{"data": "btodo:%1$s:%1$s", "text": "Ja, erledigt"}, {"data": "btodo:%1$s:%1$s:later", "text": "Noch nicht"}], [{"data": "btodo:%1$s:%1$s:text", "text": "Als Text zeigen"}]]', v_id), 'Knoepfe am Bild');
  PERFORM pg_temp.is(r->>'text', 'Ändere den Dauerauftrag bei Lindenbank selbst auf ' || v_eur2 || E'.\n\nVon: Girokonto (Lindenbank)\nAuf: Haushaltskonto (Musterbank)\nBetrag: vorher ' || v_eur || ', nachher ' || v_eur2
      || E'\nGilt ab: ' || v_ab || E'\nWann: am 1. jedes Monats\n\nHast du den Dauerauftrag bei Lindenbank schon geändert?', 'Text-Fassung');
  PERFORM pg_temp.is((r->'buttons')::text, format('[[{"data": "btodo:%1$s:%1$s", "text": "Ja, erledigt"}, {"data": "btodo:%1$s:%1$s:later", "text": "Noch nicht"}], [{"data": "cron_off:remind_bank_todo", "text": "Abschalten"}]]', v_id), 'Knoepfe am Text');

  -- dieselbe geplante Aenderung noch einmal geaendert, bei der Bank laeuft weiter der erste Betrag
  UPDATE finance.recurring_payments SET amount = -1600 WHERE id = v_new;
  PERFORM pg_temp.is(pg_temp.shown(v_id)->'picture'->'data'->'body'->0->'change'->'before'->>'value', v_eur, 'Vorher nach Korrektur');
  -- war die Aenderung schon erledigt, steht bei der Bank ein Betrag, den niemand mehr kennt: kein „Vorher“
  UPDATE finance.recurring_payments SET created_at = now() - interval '1 day' WHERE id = v_new;
  PERFORM pg_temp.is((pg_temp.shown(v_id)->'picture'->'data'->'body'->0)::text, jsonb_build_object('single', jsonb_build_object('label', 'Betrag', 'value', core.fn_fmt_money(1600, 'EUR', 'de')))::text, 'ohne Vorher');
  UPDATE finance.recurring_payments SET created_at = now() WHERE id = v_new;

  -- nur der Tag ist neu: Vorher/Nachher fuer den Tag, der Streifen nennt keinen Betrag
  UPDATE finance.recurring_payments SET amount = -1400, schedule_day_of_month = -1 WHERE id = v_new;
  r := pg_temp.shown(v_id); d := r->'picture'->'data';
  PERFORM pg_temp.is((d->'body')::text, jsonb_build_array(
        jsonb_build_object('change', jsonb_build_object('before', jsonb_build_object('label', 'Vorher', 'value', 'am 1. jedes Monats'), 'after', jsonb_build_object('label', 'Nachher', 'value', 'am Monatsende'))),
        jsonb_build_object('fact', jsonb_build_object('name', 'Betrag', 'value', v_eur)),
        jsonb_build_object('fact', jsonb_build_object('name', 'Gilt ab', 'value', v_ab)))::text, 'nur der Tag');
  PERFORM pg_temp.is(d->>'hint', 'Ändere den Dauerauftrag bei Lindenbank selbst.', 'Streifen nur der Tag');
  PERFORM pg_temp.is(r->>'text', E'Ändere den Dauerauftrag bei Lindenbank selbst.\n\nVon: Girokonto (Lindenbank)\nAuf: Haushaltskonto (Musterbank)\nBetrag: ' || v_eur || E'\nGilt ab: ' || v_ab
      || E'\nWann: vorher am 1. jedes Monats, nachher am Monatsende\n\nHast du den Dauerauftrag bei Lindenbank schon geändert?', 'Text nur der Tag');
  -- Betrag und Tag: zwei Paare
  UPDATE finance.recurring_payments SET amount = -1550 WHERE id = v_new;
  d := pg_temp.shown(v_id)->'picture'->'data';
  IF d->'body'->0->'change'->'after'->>'value' IS DISTINCT FROM v_eur2 OR d->'body'->1->'change'->'after'->>'value' IS DISTINCT FROM 'am Monatsende' OR jsonb_array_length(d->'body') <> 3 THEN RAISE EXCEPTION 'FAIL [zwei Paare]: %', d; END IF;
  UPDATE finance.recurring_payments SET schedule_day_of_month = 1 WHERE id = v_new;

  -- Mitglied: eigener Merker (bisher nichts bekommen -> Einleitung), sein Konto, seine Abschaltung; der Owner sieht dort den Namen
  UPDATE finance.accounts SET owner_person_id = '__bn_p__' WHERE id = v_a;
  IF pg_temp.shown(v_id, '__bn_p__')->>'text' NOT LIKE 'Das stellst du bei Lindenbank ein:%' THEN RAISE EXCEPTION 'FAIL [Mitglied, erste Meldung]: %', pg_temp.shown(v_id, '__bn_p__'); END IF;
  PERFORM core.fn_should_notify('finance:bank_todo', v_id || ':r0:__bn_p__');
  r := pg_temp.shown(v_id, '__bn_p__');
  IF r->'picture'->>'caption' IS DISTINCT FROM 'Hast du den Dauerauftrag bei Lindenbank schon geändert?' OR r->'buttons'->1->0->>'data' IS DISTINCT FROM 'rem:off:remind_bank_todo_person' THEN
    RAISE EXCEPTION 'FAIL [Mitglied]: %', r; END IF;
  PERFORM pg_temp.is(pg_temp.shown(v_id)->'picture'->>'caption', 'Hast du den Dauerauftrag bei Lindenbank (Petra) schon geändert?', 'Owner, fremdes Konto');
  UPDATE finance.accounts SET owner_person_id = '__bn_o__' WHERE id = v_a;

  -- neu einrichten, ohne Bank, Monatsletzter
  UPDATE finance.bank_todos SET event = 'setup' WHERE id = v_id;
  UPDATE finance.recurring_payments SET schedule_day_of_month = -1 WHERE id = v_new;
  UPDATE finance.accounts SET bank = NULL WHERE id IN (v_a, v_h);
  r := pg_temp.shown(v_id); d := r->'picture'->'data';
  PERFORM pg_temp.is((d->'body')::text, jsonb_build_array(jsonb_build_object('single', jsonb_build_object('label', 'Betrag', 'value', v_eur2)),
      jsonb_build_object('fact', jsonb_build_object('name', 'Gilt ab', 'value', v_ab)), jsonb_build_object('fact', jsonb_build_object('name', 'Wann', 'value', 'am Monatsende')))::text, 'Karte einrichten');
  PERFORM pg_temp.is(r->>'text', E'Richte den Dauerauftrag bei deiner Bank selbst ein.\n\nVon: Girokonto\nAuf: Haushaltskonto\nBetrag: ' || v_eur2 || E'\nGilt ab: ' || v_ab
      || E'\nWann: am Monatsende\n\nHast du den Dauerauftrag bei deiner Bank schon eingerichtet?', 'Text einrichten ohne Bank');
  UPDATE finance.accounts SET bank = CASE id WHEN v_a THEN 'Lindenbank' ELSE 'Musterbank' END WHERE id IN (v_a, v_h);
  -- ohne festen Monatstag zaehlt der Anker, wie auf der Karte der Frage
  FOR r IN SELECT jsonb_build_array('2026-01-15', 'am 15. jedes Monats') UNION ALL SELECT jsonb_build_array('2026-01-31', 'am Monatsende') LOOP
    UPDATE finance.recurring_payments SET schedule_day_of_month = NULL, first_payment_date = (r->>0)::date WHERE id = v_new;
    PERFORM pg_temp.is(pg_temp.shown(v_id)->'picture'->'data'->'body'->2->'fact'->>'value', r->>1, 'Anker ' || (r->>0));
  END LOOP;
  UPDATE finance.recurring_payments SET first_payment_date = f WHERE id = v_new;
  UPDATE finance.recurring_payments SET schedule_day_of_month = NULL, schedule_days_of_month = ARRAY[1, 15] WHERE id = v_new;
  PERFORM pg_temp.is(pg_temp.shown(v_id)->'picture'->'data'->'body'->2->'fact'->>'value', 'monatlich am 1, 15.', 'mehrere Tage im Monat');
  UPDATE finance.recurring_payments SET schedule_day_of_month = 1, schedule_days_of_month = NULL WHERE id = v_new;

  -- die Liste statt der Karte: Auftrag mit Ende (die Karte nennt es nicht), Auftrag eines Sparziels, Beenden, zweiter offener Auftrag
  UPDATE finance.recurring_payments SET valid_to = f + 200 WHERE id = v_new;
  r := pg_temp.shown(v_id);
  IF r ? 'picture' OR r->>'text' NOT LIKE E'Hast du das schon bei Lindenbank eingestellt?\n\n1. %\n\nTippe, wenn alles bei dieser Bank eingerichtet ist.'
     OR r->'buttons'->0 IS DISTINCT FROM jsonb_build_array(jsonb_build_object('text', 'Bei Lindenbank erledigt', 'data', format('btodo:%1$s:%1$s', v_id))) THEN RAISE EXCEPTION 'FAIL [mit Ende]: %', r; END IF;
  UPDATE finance.recurring_payments SET valid_to = NULL WHERE id = v_new;
  INSERT INTO finance.savings_goals (name, target_amount, target_date, status, recurring_payment_id) VALUES ('Neues Auto', 9000, t + 400, 'active', v_new) RETURNING id INTO v_g;
  IF pg_temp.shown(v_id) ? 'picture' THEN RAISE EXCEPTION 'FAIL [Sparziel]'; END IF;
  DELETE FROM finance.savings_goals WHERE id = v_g;
  IF NOT pg_temp.shown(v_id) ? 'picture' THEN RAISE EXCEPTION 'FAIL [wieder Karte]'; END IF;
  v_id2 := pg_temp.told(pg_temp.mk(v_a, v_h, f), 'setup');
  r := pg_temp.shown(v_id);
  IF r ? 'picture' OR r->>'text' NOT LIKE E'Hast du das schon bei Lindenbank eingestellt?\n\n1. %\n2. %' THEN RAISE EXCEPTION 'FAIL [zwei Auftraege]: %', r; END IF;
  -- einer davon noch nie gemeldet: Einleitung
  DELETE FROM core.notification_state WHERE source = 'finance:bank_todo' AND key = v_id2 || ':r0:owner';
  IF pg_temp.shown(v_id)->>'text' NOT LIKE 'Das stellst du bei Lindenbank ein:%' THEN RAISE EXCEPTION 'FAIL [einer neu]: %', pg_temp.shown(v_id); END IF;
  DELETE FROM finance.bank_todos WHERE id = v_id2;
  UPDATE finance.bank_todos SET event = 'stop' WHERE id = v_id;
  r := pg_temp.shown(v_id);
  IF r ? 'picture' OR r->>'text' NOT LIKE 'Hast du das schon%' THEN RAISE EXCEPTION 'FAIL [Beenden]: %', r; END IF;
  RAISE NOTICE 'PASS [3] Karte, Text-Fassung, Liste';
END $$;

-- [4] Nach dem Ja im Chat (fn_bank_todo_told) steht der Auftrag in der Offen-Liste; der Knopf dort bringt die Karte, auch am Tag selbst; nach „erledigt“ ist er weg.
DO $$
DECLARE v_a int; v_h int; v_rp int; v_id int; r jsonb;
BEGIN
  DELETE FROM finance.bank_todos; DELETE FROM core.notification_state WHERE source = 'finance:bank_todo';
  SELECT id INTO v_a FROM finance.accounts WHERE name = 'Girokonto' AND bank = 'Lindenbank';
  SELECT id INTO v_h FROM finance.accounts WHERE name = 'Haushaltskonto' AND bank = 'Musterbank';
  v_rp := pg_temp.mk(v_a, v_h, core.fn_today() + 20);
  PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_setup');
  v_id := (finance.fn_bank_todo_told(v_rp, 'de')->>'id')::int;
  IF NOT jsonb_path_exists(core.fn_open_items('__bn_o__'), '$.items[*] ? (@.key == $k)', jsonb_build_object('k', 'bank_todo:' || v_id)) THEN RAISE EXCEPTION 'FAIL [nach dem Ja offen]'; END IF;
  r := core.fn_handle_open_cb(jsonb_build_object('data', 'open:bank_todo:' || v_id, 'chat_id', '7931', 'chat_type', 'private'));
  IF r->'reply'->'picture'->'data'->>'title' IS DISTINCT FROM 'Dauerauftrag noch offen' THEN RAISE EXCEPTION 'FAIL [Knopf bringt die Karte]: %', r; END IF;
  r := finance.fn_handle_bank_todo_cb(jsonb_build_object('data', r->'reply'->'picture'->'buttons'->0->0->>'data', 'chat_id', '7931', 'chat_type', 'private'));
  IF (r->>'ok')::boolean IS NOT TRUE OR jsonb_path_exists(core.fn_open_items('__bn_o__'), '$.items[*] ? (@.key starts with "bank_todo:")') THEN RAISE EXCEPTION 'FAIL [nach erledigt weg]: %', r; END IF;
  RAISE NOTICE 'PASS [4] Offen-Liste';
END $$;

-- [5] Zweimal Ja fuer denselben Stichtag, der erste Knopf blieb ungetippt: Jeder Knopf erledigt nur den Betrag, den seine Karte nannte.
CREATE FUNCTION pg_temp.age(p_days int) RETURNS void LANGUAGE sql AS $f$
  UPDATE finance.bank_todos SET created_at = created_at - make_interval(days => p_days), event_at = event_at - make_interval(days => p_days),
         first_sent_at = first_sent_at - make_interval(days => p_days), closed_at = closed_at - make_interval(days => p_days);
  UPDATE finance.recurring_payments SET created_at = created_at - make_interval(days => p_days);
  UPDATE core.notification_state SET last_fired_at = last_fired_at - make_interval(days => p_days) WHERE source = 'finance:bank_todo';
$f$;
CREATE FUNCTION pg_temp.tap(p_data text) RETURNS jsonb LANGUAGE sql AS $f$
  SELECT finance.fn_handle_bank_todo_cb(jsonb_build_object('data', p_data, 'chat_id', '7931', 'chat_type', 'private'));
$f$;
CREATE FUNCTION pg_temp.amount(p_rp int, p_amount numeric, p_from date) RETURNS void LANGUAGE plpgsql AS $f$
DECLARE r jsonb := finance.fn_set_recurring_payment(jsonb_build_object('recurring_payment_id', p_rp, 'amount', p_amount, 'valid_from', p_from));
BEGIN IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [Aendern]: %', r; END IF; END $f$;
DO $$
DECLARE
  f date := (date_trunc('month', core.fn_today()) + interval '2 months')::date; v_a int; v_h int; v_rp int; v_id int; v_one text; v_two text; r jsonb; v_body jsonb;
BEGIN
  DELETE FROM finance.bank_todos; DELETE FROM core.notification_state WHERE source = 'finance:bank_todo';
  SELECT id INTO v_a FROM finance.accounts WHERE name = 'Girokonto' AND bank = 'Lindenbank';
  SELECT id INTO v_h FROM finance.accounts WHERE name = 'Haushaltskonto' AND bank = 'Musterbank';
  v_rp := pg_temp.mk(v_a, v_h, (date_trunc('month', core.fn_today()) - interval '3 months')::date);
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, group_id)
  VALUES (v_a, -1400, date_trunc('month', core.fn_today())::date, 'transfer', v_rp, date_trunc('month', core.fn_today())::date, gen_random_uuid());
  PERFORM pg_temp.amount(v_rp, 1550, f);
  v_one := finance.fn_bank_todo_told(v_rp, 'de')->'buttons'->0->0->>'data';
  PERFORM pg_temp.age(8);
  PERFORM pg_temp.amount(finance.fn_recurring_lineage_head(v_rp), 1600, f);
  r := finance.fn_bank_todo_told(v_rp, 'de'); v_id := (r->>'id')::int; v_two := r->'buttons'->0->0->>'data';
  IF r->>'event' IS DISTINCT FROM 'change' OR (SELECT first_sent_at FROM finance.bank_todos WHERE id = v_id) IS DISTINCT FROM now() THEN RAISE EXCEPTION 'FAIL [zweites Ja]: %', r; END IF;

  r := pg_temp.tap(v_one);
  IF r->>'reason' IS DISTINCT FROM 'nothing_open' OR r->'edit' IS DISTINCT FROM '{"keep_text": true}'::jsonb THEN RAISE EXCEPTION 'FAIL [erster Knopf verliert nur den Knopf]: %', r; END IF;
  IF (SELECT status FROM finance.bank_todos WHERE id = v_id) IS DISTINCT FROM 'open' THEN RAISE EXCEPTION 'FAIL [neuer Betrag bleibt offen]'; END IF;
  -- Bei der Bank laeuft noch der Betrag von vor dem ersten Ja
  v_body := jsonb_build_object('before', jsonb_build_object('label', 'Vorher', 'value', core.fn_fmt_money(1400, 'EUR', 'de')), 'after', jsonb_build_object('label', 'Nachher', 'value', core.fn_fmt_money(1600, 'EUR', 'de')));
  PERFORM pg_temp.is((pg_temp.shown(v_id)->'picture'->'data'->'body'->0->'change')::text, v_body::text, 'Vorher nach zweitem Ja');

  -- derselbe Auftrag ein drittes Mal geaendert, diesmal ohne Karte mit Knopf: die Liste meldet den neuen Betrag, der zweite Knopf erledigt ihn nicht
  PERFORM pg_temp.age(8);
  PERFORM pg_temp.amount(finance.fn_recurring_lineage_head(v_rp), 1650, f);
  IF pg_temp.tap(v_two)->>'reason' IS DISTINCT FROM 'nothing_open' THEN RAISE EXCEPTION 'FAIL [zweiter Knopf]'; END IF;
  SELECT id INTO v_id FROM finance.bank_todos WHERE status = 'open';
  IF pg_temp.shown(v_id)->>'text' NOT LIKE 'Das stellst du bei Lindenbank ein:%' THEN RAISE EXCEPTION 'FAIL [neuer Betrag wird gemeldet]: %', pg_temp.shown(v_id); END IF;
  PERFORM core.fn_should_notify('finance:bank_todo', v_id || ':r0:owner');
  PERFORM pg_temp.is(pg_temp.shown(v_id)->'picture'->'data'->'body'->0->'change'->'before'->>'value', core.fn_fmt_money(1400, 'EUR', 'de'), 'Vorher nach drei Aenderungen');

  -- Beenden ersetzt ihn; noch einmal beenden ist bei der Bank derselbe Auftrag
  UPDATE finance.bank_todos SET first_sent_at = now() WHERE id = v_id;
  PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_stop');
  SELECT id INTO v_id FROM finance.bank_todos WHERE status = 'open' AND event = 'stop';
  UPDATE finance.bank_todos SET first_sent_at = now() WHERE id = v_id;
  PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_stop');
  IF (SELECT id FROM finance.bank_todos WHERE status = 'open') IS DISTINCT FROM v_id THEN RAISE EXCEPTION 'FAIL [zweimal beenden]'; END IF;
  RAISE NOTICE 'PASS [5] jeder Knopf gilt nur fuer seinen Betrag';
END $$;

-- [6] Einrichten nie abgehakt, aber gelaufen, dann ausgesetzt und mit neuem Betrag fortgesetzt: „Vorher“ ist der Betrag, der lief.
DO $$
DECLARE v_a int; v_h int; v_rp int; v_id int; t date := core.fn_today(); f date := (date_trunc('month', core.fn_today()) + interval '2 months')::date;
BEGIN
  DELETE FROM finance.bank_todos; DELETE FROM core.notification_state WHERE source = 'finance:bank_todo';
  SELECT id INTO v_a FROM finance.accounts WHERE name = 'Girokonto' AND bank = 'Lindenbank';
  SELECT id INTO v_h FROM finance.accounts WHERE name = 'Haushaltskonto' AND bank = 'Musterbank';
  v_rp := pg_temp.mk(v_a, v_h, t - 60);
  PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_setup');
  UPDATE finance.bank_todos SET created_at = (SELECT created_at FROM finance.recurring_payments WHERE id = v_rp), first_sent_at = now() - interval '59 days';
  INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, group_id)
  VALUES (v_a, -1400, t - 30, 'transfer', v_rp, t - 30, gen_random_uuid());
  PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_stop');
  UPDATE finance.bank_todos SET first_sent_at = now() WHERE status = 'open';
  PERFORM pg_temp.age(8);
  PERFORM pg_temp.amount(v_rp, 1550, f);
  v_id := (finance.fn_bank_todo_told(v_rp, 'de')->>'id')::int;
  PERFORM pg_temp.is(pg_temp.shown(v_id)->'picture'->'data'->'body'->0->'change'->'before'->>'value', core.fn_fmt_money(1400, 'EUR', 'de'), 'Vorher nach Aussetzen');
  RAISE NOTICE 'PASS [6] Vorher nach Aussetzen';
END $$;

-- [7] Einrichten nie abgehakt, dann geaendert. Lief der Auftrag schon, ist er eingerichtet: „Vorher“ ist der Betrag, der lief, auch wenn der Punkt nie gemeldet
-- wurde oder dazwischen ausgesetzt war. Lief er nie, obwohl der erste Termin vorbei ist, weiss niemand, ob es ihn bei der Bank gibt: einrichten, ohne „Vorher“.
DO $$
DECLARE c record; v_a int; v_h int; v_rp int; v_id int; r jsonb; d jsonb; t date := core.fn_today(); f date := (date_trunc('month', core.fn_today()) + interval '2 months')::date;
  v_old text := core.fn_fmt_money(1400, 'EUR', 'de'); v_new text := core.fn_fmt_money(1550, 'EUR', 'de');
BEGIN
  SELECT id INTO v_a FROM finance.accounts WHERE name = 'Girokonto' AND bank = 'Lindenbank';
  SELECT id INTO v_h FROM finance.accounts WHERE name = 'Haushaltskonto' AND bank = 'Musterbank';
  FOR c IN SELECT * FROM unnest(ARRAY[true, false]) ran CROSS JOIN unnest(ARRAY[true, false]) sent CROSS JOIN unnest(ARRAY[false, true]) paused LOOP
    BEGIN
      DELETE FROM finance.bank_todos; DELETE FROM core.notification_state WHERE source = 'finance:bank_todo';
      v_rp := pg_temp.mk(v_a, v_h, t - 60);
      PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_setup');
      UPDATE finance.bank_todos SET created_at = (SELECT created_at FROM finance.recurring_payments WHERE id = v_rp), first_sent_at = CASE WHEN c.sent THEN now() - interval '59 days' END;
      IF c.ran THEN
        INSERT INTO finance.transactions (account_id, amount, transaction_date, category, recurring_payment_id, recurring_due_date, group_id)
        VALUES (v_a, -1400, t - 30, 'transfer', v_rp, t - 30, gen_random_uuid());
      END IF;
      IF c.paused THEN PERFORM finance.fn_bank_note_recorded(v_rp, 'bank_stop'); PERFORM pg_temp.age(8); END IF;
      PERFORM pg_temp.amount(v_rp, 1550, f);
      r := finance.fn_bank_todo_told(v_rp, 'de'); v_id := (r->>'id')::int;
      PERFORM pg_temp.is(r->>'event', CASE WHEN c.ran THEN 'change' ELSE 'setup' END, format('Art %s', c));
      d := pg_temp.shown(v_id)->'picture'->'data';
      PERFORM pg_temp.is((d->'body'->0)::text, (CASE WHEN c.ran THEN jsonb_build_object('change', jsonb_build_object('before', jsonb_build_object('label', 'Vorher', 'value', v_old), 'after', jsonb_build_object('label', 'Nachher', 'value', v_new)))
                                                     ELSE jsonb_build_object('single', jsonb_build_object('label', 'Betrag', 'value', v_new)) END)::text, format('Betrag %s', c));
      PERFORM pg_temp.is(d->>'hint', CASE WHEN c.ran THEN 'Ändere den Dauerauftrag bei Lindenbank selbst auf ' || v_new || '.' ELSE 'Richte den Dauerauftrag bei Lindenbank selbst ein.' END, format('Streifen %s', c));
      RAISE EXCEPTION USING ERRCODE = 'RS000', MESSAGE = 'rollback';
    EXCEPTION WHEN SQLSTATE 'RS000' THEN NULL;
    END;
  END LOOP;
  RAISE NOTICE 'PASS [7] Vorher nach nie abgehaktem Einrichten';
END $$;
ROLLBACK;
