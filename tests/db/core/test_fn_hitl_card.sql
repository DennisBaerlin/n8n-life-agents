-- tests/db/core/test_fn_hitl_card.sql
-- Karten des HITL-Gates (agent.hitl_cards): fn_open_hitl_card / fn_set_hitl_card_message / fn_get_hitl_card_choice /
-- fn_tap_hitl_card / fn_close_hitl_card. Schutz-Zeilen, die hier belegt sind:
--   * nur der Empfaenger tippt, nur im Privatchat; der erste Tipp zaehlt; eine Wahl ausserhalb choices wird abgewiesen
--   * Vier-Augen: je Stufe eine Zeile mit eigenem Token, ein Tipp des Mitglieds entscheidet die Owner-Karte nicht
--   * Schliessen ist atomar: ohne Wahl expired, danach bewirkt kein Tipp mehr etwas; ein zweites Schliessen liefert nie die Wahl
--   * t (Als Text zeigen) vermerkt nichts; Anpassen gibt es auf Loesch-, Beenden- und Owner-Stufen-Karten nicht
--   * die Weck-Adresse steht nur in der Antwort auf einen gueltigen Entscheidungs-Tipp
--   * gleiche Karte nach Anpassen nie still: Hinweis, mit adjust_key vorher einmal zurueck ans Modell (fn_claim_hitl_unchanged)
-- BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  r jsonb; t1 text; t2 text; t3 text; v_n int;
  v_base jsonb := jsonb_build_object('execution_id', 'hc1', 'stage', 'owner', 'approver_uid', '900301', 'origin_chat_id', '900301',
    'card_chat_id', '900301', 'choices', '["a","e","d","t"]'::jsonb, 'ttl_minutes', 10,
    'resume_url', 'https://example.com/webhook-waiting/1?signature=x', 'card_parts', '["Teil 1","Teil 2"]'::jsonb,
    'buttons', '[[{"text":"A","choice":"a"}]]'::jsonb, 'caption', 'Zeile', 'lang', 'de',
    'picture', '[[{"template":"object","data":{"name":"X"}}]]'::jsonb);
  v_tap jsonb;
  v_s jsonb := '{"title":"core.hitl.x","card_kind":"book","lines":[{"value":"80"}]}'; v_b jsonb := '{"title":"core.hitl.x","card_kind":"book"}'; v_k jsonb; v_i int := 0; v_c record;
BEGIN
  -- ---------- open: Zeile, Token, Ablauf ----------
  r := agent.fn_open_hitl_card(v_base);
  t1 := r->>'token';
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR t1 !~ '^[0-9a-f]{32}$' THEN RAISE EXCEPTION 'FAIL open [Token fehlt oder zu kurz: %]', r; END IF;
  IF (r->>'expires_at')::timestamptz IS DISTINCT FROM now() + interval '10 minutes' THEN RAISE EXCEPTION 'FAIL open [expires_at: %]', r; END IF;
  t2 := agent.fn_open_hitl_card(v_base || '{"execution_id":"hc2"}')->>'token';
  IF t1 = t2 THEN RAISE EXCEPTION 'FAIL open [zwei Karten, ein Token]'; END IF;
  IF length('hitl:' || t1 || ':a') > 64 THEN RAISE EXCEPTION 'FAIL open [callback_data ueber 64 Byte]'; END IF;
  RAISE NOTICE 'PASS open [Token je Karte, Ablauf = Wartegrenze]';

  -- ---------- open: Bau-Fehler brechen ab, die Tabelle haelt die Regeln ----------
  BEGIN PERFORM agent.fn_open_hitl_card(v_base || '{"execution_id":""}'); RAISE EXCEPTION 'FAIL open [ohne execution_id angelegt]';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_open_hitl_card(v_base || '{"execution_id":"hcx","approver_uid":""}'); RAISE EXCEPTION 'FAIL open [ohne Empfaenger angelegt]';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  BEGIN PERFORM agent.fn_open_hitl_card(v_base || '{"execution_id":"hcx","resume_url":null}'); RAISE EXCEPTION 'FAIL open [Entscheidungs-Karte ohne Weck-Adresse]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN PERFORM agent.fn_open_hitl_card(v_base || '{"execution_id":"hcx","stage":"co"}'); RAISE EXCEPTION 'FAIL open [Anpassen auf der Owner-Stufe]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN PERFORM agent.fn_open_hitl_card(v_base || '{"execution_id":"hcx","stage":"info"}'); RAISE EXCEPTION 'FAIL open [Info-Karte mit Entscheidung]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN PERFORM agent.fn_open_hitl_card(v_base || '{"execution_id":"hcx","choices":["a","x"]}'); RAISE EXCEPTION 'FAIL open [unbekannte Wahl]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN PERFORM agent.fn_open_hitl_card(v_base); RAISE EXCEPTION 'FAIL open [zweite Karte je Ausfuehrung und Stufe]';
  EXCEPTION WHEN unique_violation THEN NULL; END;
  RAISE NOTICE 'PASS open [Bau-Fehler und verbotene Formen abgewiesen]';

  -- ---------- message: Nachrichten mit Knoepfen an die Zeile; das Schliessen gibt sie zum Markieren zurueck ----------
  r := agent.fn_set_hitl_card_message(jsonb_build_object('token', t1, 'messages', '[{"id":71,"kind":"photo","text":"Zeile"}]'::jsonb));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (r->>'updated')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL message [%]', r; END IF;
  r := agent.fn_set_hitl_card_message(jsonb_build_object('token', t1, 'messages', '[{"id":73,"kind":"text","text":"Teil 2"}]'::jsonb));
  IF (SELECT messages FROM agent.hitl_cards WHERE token = t1) IS DISTINCT FROM '[{"id":71,"kind":"photo","text":"Zeile"},{"id":73,"kind":"text","text":"Teil 2"}]'::jsonb THEN
    RAISE EXCEPTION 'FAIL message [Text-Fassung ersetzt das Bild statt es zu ergaenzen]'; END IF;
  r := agent.fn_set_hitl_card_message('{"token":"00000000000000000000000000000000","messages":[{"id":1}]}');
  IF (r->>'updated')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL message [unbekanntes Token: %]', r; END IF;
  RAISE NOTICE 'PASS message [ergaenzt, unbekanntes Token ohne Wirkung]';

  -- ---------- Sende-Daten: alles, was core.sub_hitl_send braucht, nie die Weck-Adresse ----------
  r := agent.fn_get_hitl_card_message(jsonb_build_object('token', t1));
  IF r->>'card_chat_id' IS DISTINCT FROM '900301' OR r->>'caption' IS DISTINCT FROM 'Zeile' OR r->>'lang' IS DISTINCT FROM 'de' OR jsonb_array_length(r->'card_parts') <> 2
     OR jsonb_array_length(r->'picture') <> 1 OR jsonb_array_length(r->'buttons') <> 1 OR r->>'token' IS DISTINCT FROM t1 THEN RAISE EXCEPTION 'FAIL senden [%]', r; END IF;
  IF (r->>'for_asker')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'FAIL senden [Karte im Chat der Anfrage gilt nicht als Antwort: %]', r; END IF;
  IF r ? 'resume_url' OR r::text LIKE '%webhook-waiting%' THEN RAISE EXCEPTION 'FAIL senden [Weck-Adresse in der Antwort: %]', r; END IF;
  BEGIN PERFORM agent.fn_get_hitl_card_message('{"token":"00000000000000000000000000000000"}'); RAISE EXCEPTION 'FAIL senden [unbekanntes Token ohne Fehler]';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  RAISE NOTICE 'PASS senden [Empfaenger und Texte aus der Zeile, keine Weck-Adresse]';

  -- ---------- tap: wer nicht darf ----------
  v_tap := jsonb_build_object('data', 'hitl:' || t1 || ':a', 'chat_id', '900301', 'chat_type', 'private');
  r := agent.fn_tap_hitl_card(v_tap || '{"chat_id":"900302"}');
  IF r->>'reason' IS DISTINCT FROM 'not_yours' OR r->>'toast' IS NULL OR r ? 'resume_url' THEN RAISE EXCEPTION 'FAIL tap [fremder Absender: %]', r; END IF;
  r := agent.fn_tap_hitl_card(v_tap || '{"chat_type":"group"}');
  IF r->>'reason' IS DISTINCT FROM 'not_private_chat' OR r ? 'resume_url' THEN RAISE EXCEPTION 'FAIL tap [Gruppenchat: %]', r; END IF;
  r := agent.fn_tap_hitl_card(v_tap || '{"chat_id":"abc"}');
  IF r->>'reason' IS DISTINCT FROM 'not_yours' THEN RAISE EXCEPTION 'FAIL tap [nicht-numerischer Chat: %]', r; END IF;
  r := agent.fn_tap_hitl_card(v_tap || jsonb_build_object('data', 'hitl:' || repeat('0', 32) || ':a'));
  IF r->>'reason' IS DISTINCT FROM 'expired' OR r->>'toast' IS NULL THEN RAISE EXCEPTION 'FAIL tap [unbekanntes Token: %]', r; END IF;
  r := agent.fn_tap_hitl_card(v_tap || '{"data":"hitl:kaputt"}');
  IF (r->>'ok')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL tap [kaputte Daten: %]', r; END IF;
  IF (SELECT choice FROM agent.hitl_cards WHERE token = t1) IS NOT NULL THEN RAISE EXCEPTION 'FAIL tap [Abgewiesener Tipp hat vermerkt]'; END IF;
  RAISE NOTICE 'PASS tap [fremd, Gruppe, unbekannt, kaputt: nichts vermerkt, keine Weck-Adresse]';

  -- ---------- tap t: Text-Fassung, keine Entscheidung ----------
  r := agent.fn_tap_hitl_card(v_tap || jsonb_build_object('data', 'hitl:' || t1 || ':t'));
  IF r->>'action' IS DISTINCT FROM 'text' OR r->>'token' IS DISTINCT FROM t1 OR r ? 'card_parts' OR r ? 'resume_url' THEN
    RAISE EXCEPTION 'FAIL text [%]', r; END IF;
  IF (SELECT status FROM agent.hitl_cards WHERE token = t1) IS DISTINCT FROM 'open' THEN RAISE EXCEPTION 'FAIL text [entscheidet die Karte]'; END IF;
  RAISE NOTICE 'PASS text [nur das Token, Karte bleibt offen]';

  -- ---------- choice vor dem Warten, erster Tipp zaehlt ----------
  IF agent.fn_get_hitl_card_choice(jsonb_build_object('token', t1))->>'choice' IS NOT NULL THEN RAISE EXCEPTION 'FAIL choice [vor dem Tipp]'; END IF;
  IF (SELECT status FROM agent.hitl_cards WHERE token = t1) <> 'open' THEN RAISE EXCEPTION 'FAIL choice [Lesen schliesst die Karte]'; END IF;
  r := agent.fn_tap_hitl_card(v_tap);
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR r->>'choice' IS DISTINCT FROM 'a' OR r->>'action' IS DISTINCT FROM 'decide'
     OR r->>'route' IS DISTINCT FROM 'hitl' OR r->>'resume_url' IS NULL OR r->>'stage' IS DISTINCT FROM 'owner' THEN RAISE EXCEPTION 'FAIL tap [%]', r; END IF;
  r := agent.fn_tap_hitl_card(v_tap || jsonb_build_object('data', 'hitl:' || t1 || ':d'));
  IF r->>'reason' IS DISTINCT FROM 'already_decided' OR r ? 'resume_url' THEN RAISE EXCEPTION 'FAIL tap [zweiter Tipp: %]', r; END IF;
  IF agent.fn_get_hitl_card_choice(jsonb_build_object('token', t1))->>'choice' IS DISTINCT FROM 'a' THEN RAISE EXCEPTION 'FAIL tap [zweiter Tipp aendert die Wahl]'; END IF;
  r := agent.fn_close_hitl_card(jsonb_build_object('token', t1));
  IF r->>'outcome' IS DISTINCT FROM 'approved' OR r->>'choice' IS DISTINCT FROM 'a' THEN RAISE EXCEPTION 'FAIL close [Wahl: %]', r; END IF;
  IF jsonb_array_length(r->'messages') IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'FAIL close [Nachrichten zum Markieren: %]', r; END IF;
  IF EXISTS (SELECT 1 FROM agent.hitl_cards WHERE token = t1 AND (picture IS NOT NULL OR caption IS NOT NULL OR card_parts <> '{}' OR buttons <> '[]' OR messages <> '[]')) THEN
    RAISE EXCEPTION 'FAIL close [Karten-Inhalt bleibt nach dem Schliessen liegen]'; END IF;
  r := agent.fn_set_hitl_card_message(jsonb_build_object('token', t1, 'messages', '[{"id":74,"kind":"text","text":"zu spaet"}]'::jsonb));
  IF (r->>'updated')::boolean IS DISTINCT FROM false THEN RAISE EXCEPTION 'FAIL message [geschlossene Karte nimmt Inhalt an: %]', r; END IF;
  BEGIN PERFORM agent.fn_get_hitl_card_message(jsonb_build_object('token', t1)); RAISE EXCEPTION 'FAIL senden [geschlossene Karte noch sendbar]';
  EXCEPTION WHEN raise_exception THEN IF SQLERRM LIKE 'FAIL%' THEN RAISE; END IF; END;
  r := agent.fn_close_hitl_card(jsonb_build_object('token', t1));
  IF r->>'outcome' IS DISTINCT FROM 'expired' OR r->>'choice' IS NOT NULL THEN RAISE EXCEPTION 'FAIL close [zweites Schliessen gibt die Wahl frei: %]', r; END IF;
  RAISE NOTICE 'PASS tap/close [erster Tipp zaehlt, eine Wahl gilt genau einmal]';

  -- ---------- Schliessen ohne Wahl = expired; spaeterer Tipp bewirkt nichts ----------
  r := agent.fn_close_hitl_card(jsonb_build_object('token', t2));
  IF r->>'outcome' IS DISTINCT FROM 'expired' THEN RAISE EXCEPTION 'FAIL close [ohne Wahl: %]', r; END IF;
  r := agent.fn_tap_hitl_card(v_tap || jsonb_build_object('data', 'hitl:' || t2 || ':a'));
  IF r->>'reason' IS DISTINCT FROM 'expired' OR (SELECT choice FROM agent.hitl_cards WHERE token = t2) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL close [Tipp nach dem Schliessen: %]', r; END IF;
  r := agent.fn_close_hitl_card('{"token":"00000000000000000000000000000000"}');
  IF r->>'outcome' IS DISTINCT FROM 'expired' THEN RAISE EXCEPTION 'FAIL close [unbekanntes Token: %]', r; END IF;
  RAISE NOTICE 'PASS close [ohne Wahl expired, Tipp danach wirkungslos]';

  -- ---------- Ablauf ohne Schliessen: expires_at gilt auch fuer den Tipp ----------
  t3 := agent.fn_open_hitl_card(v_base || '{"execution_id":"hc3"}')->>'token';
  UPDATE agent.hitl_cards SET created_at = now() - interval '20 minutes', expires_at = now() - interval '1 minute' WHERE token = t3;
  r := agent.fn_tap_hitl_card(v_tap || jsonb_build_object('data', 'hitl:' || t3 || ':a'));
  IF r->>'reason' IS DISTINCT FROM 'expired' THEN RAISE EXCEPTION 'FAIL ablauf [%]', r; END IF;
  RAISE NOTICE 'PASS ablauf [Tipp nach der Wartegrenze]';

  -- ---------- Loesch-Karte: Anpassen wird von der DB abgewiesen, Behalten = declined ----------
  t3 := agent.fn_open_hitl_card(v_base || '{"execution_id":"hc4","choices":["a","d","t"]}')->>'token';
  r := agent.fn_tap_hitl_card(v_tap || jsonb_build_object('data', 'hitl:' || t3 || ':e'));
  IF r->>'reason' IS DISTINCT FROM 'unknown_choice' OR (SELECT status FROM agent.hitl_cards WHERE token = t3) <> 'open' THEN
    RAISE EXCEPTION 'FAIL loeschen [Anpassen-Tipp: %]', r; END IF;
  PERFORM agent.fn_tap_hitl_card(v_tap || jsonb_build_object('data', 'hitl:' || t3 || ':d'));
  IF agent.fn_close_hitl_card(jsonb_build_object('token', t3))->>'outcome' IS DISTINCT FROM 'declined' THEN RAISE EXCEPTION 'FAIL loeschen [Behalten]'; END IF;
  t3 := agent.fn_open_hitl_card(v_base || '{"execution_id":"hc5"}')->>'token';
  PERFORM agent.fn_tap_hitl_card(v_tap || jsonb_build_object('data', 'hitl:' || t3 || ':e'));
  IF agent.fn_close_hitl_card(jsonb_build_object('token', t3))->>'outcome' IS DISTINCT FROM 'adjust' THEN RAISE EXCEPTION 'FAIL anpassen [outcome]'; END IF;
  RAISE NOTICE 'PASS wahl [Anpassen nur wo erlaubt, Behalten = declined]';

  -- ---------- Vier-Augen: zwei Zeilen, zwei Token ----------
  t1 := agent.fn_open_hitl_card(v_base || '{"execution_id":"hc6","stage":"member","approver_uid":"900302","card_chat_id":"900302"}')->>'token';
  t2 := agent.fn_open_hitl_card(v_base || '{"execution_id":"hc6","stage":"co","choices":["a","d","t"]}')->>'token';
  r := agent.fn_tap_hitl_card(jsonb_build_object('data', 'hitl:' || t1 || ':a', 'chat_id', '900302', 'chat_type', 'private'));
  IF (r->>'ok')::boolean IS DISTINCT FROM true OR (SELECT choice FROM agent.hitl_cards WHERE token = t2) IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL vieraugen [Mitglieds-Tipp: %]', r; END IF;
  r := agent.fn_tap_hitl_card(jsonb_build_object('data', 'hitl:' || t2 || ':a', 'chat_id', '900302', 'chat_type', 'private'));
  IF r->>'reason' IS DISTINCT FROM 'not_yours' THEN RAISE EXCEPTION 'FAIL vieraugen [Mitglied tippt die Owner-Karte: %]', r; END IF;
  RAISE NOTICE 'PASS vieraugen [getrennte Token und Empfaenger]';

  -- ---------- zwei Mitglieds-Wege des Gates: eigene Zeile, eigene Weck-Stufe ----------
  t3 := agent.fn_open_hitl_card(v_base || '{"execution_id":"hc9","stage":"member","approver_uid":"900302","card_chat_id":"900302"}')->>'token';
  PERFORM agent.fn_open_hitl_card(v_base || '{"execution_id":"hc9","stage":"member_info","approver_uid":"900302","card_chat_id":"900302"}');
  r := agent.fn_tap_hitl_card(jsonb_build_object('data', 'hitl:' || t3 || ':a', 'chat_id', '900302', 'chat_type', 'private'));
  IF r->>'stage' IS DISTINCT FROM 'member' OR (SELECT status FROM agent.hitl_cards WHERE execution_id = 'hc9' AND stage = 'member_info') IS DISTINCT FROM 'open' THEN
    RAISE EXCEPTION 'FAIL member_info [Tipp auf den einen Weg trifft den anderen: %]', r; END IF;
  RAISE NOTICE 'PASS member_info [getrennte Zeilen und Weck-Stufen]';

  -- ---------- Schliessen je Ausfuehrung (Fehlerweg) gibt nie etwas frei ----------
  r := agent.fn_close_hitl_card('{"execution_id":"hc6"}');
  SELECT count(*) INTO v_n FROM agent.hitl_cards WHERE execution_id = 'hc6' AND status IN ('open', 'decided');
  IF EXISTS (SELECT 1 FROM agent.hitl_cards WHERE execution_id = 'hc6' AND (picture IS NOT NULL OR caption IS NOT NULL OR card_parts <> '{}')) THEN
    RAISE EXCEPTION 'FAIL fehlerweg [Karten-Inhalt bleibt liegen]'; END IF;
  IF (r->>'closed')::int IS DISTINCT FROM 2 OR v_n <> 0 OR r ? 'choice' OR r ? 'outcome' THEN RAISE EXCEPTION 'FAIL fehlerweg [%]', r; END IF;
  IF agent.fn_close_hitl_card(jsonb_build_object('token', t1))->>'outcome' IS DISTINCT FROM 'expired' THEN RAISE EXCEPTION 'FAIL fehlerweg [Wahl danach noch lesbar]'; END IF;
  r := agent.fn_close_hitl_card('{"execution_id":""}');
  IF (r->>'closed')::int IS DISTINCT FROM 0 THEN RAISE EXCEPTION 'FAIL fehlerweg [leere execution_id: %]', r; END IF;
  RAISE NOTICE 'PASS fehlerweg [alle Karten der Ausfuehrung zu, keine Wahl]';

  -- ---------- Info-Karte und Test-Sentinel ----------
  t3 := agent.fn_open_hitl_card(v_base || '{"execution_id":"hc7","stage":"info","choices":["t"],"resume_url":null,"origin_chat_id":"test_hitl"}')->>'token';
  IF (agent.fn_get_hitl_card_message(jsonb_build_object('token', t3))->>'for_asker')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL senden [Karte an jemand anderen gilt als Antwort]'; END IF;
  r := agent.fn_tap_hitl_card(v_tap || jsonb_build_object('data', 'hitl:' || t3 || ':a'));
  IF r->>'reason' IS DISTINCT FROM 'unknown_choice' THEN RAISE EXCEPTION 'FAIL info [Entscheidung angenommen: %]', r; END IF;
  r := agent.fn_tap_hitl_card(v_tap || jsonb_build_object('data', 'hitl:' || t3 || ':t'));
  IF r->>'action' IS DISTINCT FROM 'text' THEN RAISE EXCEPTION 'FAIL info [Text: %]', r; END IF;
  UPDATE agent.hitl_cards SET created_at = now() - interval '3 hours', expires_at = now() - interval '2 hours' WHERE token = t3;
  r := agent.fn_tap_hitl_card(v_tap || jsonb_build_object('data', 'hitl:' || t3 || ':t'));
  IF r->>'action' IS DISTINCT FROM 'text' THEN RAISE EXCEPTION 'FAIL info [Text Stunden spaeter: %]', r; END IF;
  RAISE NOTICE 'PASS info [nur Als Text zeigen, auch nach der Wartegrenze; Sentinel-Chat erlaubt]';

  -- ---------- gleiche Karte nach Anpassen: Hinweis; mit adjust_key vorher einmal ohne Karte zurueck ans Modell ----------
  -- Je Schritt eine frueher gezeigte Karte (Chat, Summary, Wahl; NULL = abgelaufen), die spaetere ist die juengere.
  v_k := v_s || '{"adjust_key":"lage-1"}';
  FOR v_c IN SELECT * FROM (VALUES
      (1, '900311', v_s, 'e'), (2, '900312', v_k, 'e'), (3, '900313', v_s, 'a'), (4, '900314', v_s, 'd'), (5, '900315', v_s, NULL),
      (6, '900316', v_k, 'e'), (7, '900316', v_s || '{"title":"core.hitl.y"}', 'a'),
      (8, '900317', v_s, 'e'), (9, '900317', v_s, 'a'), (10, '900318', v_s || '{"repeat_key":"plan:x"}', 'e'),
      (11, '900319', v_k, 'e'), (12, 'test_unchanged', v_s, 'e'), (13, '900320', NULL, 'e'), (14, '900321', v_k, 'e'),
      (15, '900322', v_b || '{"lines":[{"kind":"text","value":"Konto A"},{"kind":"money","value":"5"},{"kind":"text","value":"Kaffee"}]}', 'e'),
      (16, '900322', v_b || '{"lines":[{"kind":"text","value":"Konto A"},{"kind":"money","value":"6"},{"kind":"text","value":"Kaffee"}]}', 'a'),
      (19, '900324', v_b || '{"title_params":{"account":"Konto A"},"lines":[{"kind":"money","value":"5"}]}', 'e'),
      (20, '900324', v_b || '{"title_params":{"account":"Konto B"},"lines":[{"kind":"money","value":"5"}]}', 'a'),
      (21, '900325', v_b || '{"lines":[{"kind":"text","value":"Konto A"},{"kind":"money","value":"5"},{"kind":"text","value":"Kaffee"}]}', 'e'),
      (22, '900325', v_b || '{"lines":[{"kind":"text","value":"Konto A"},{"kind":"money","value":"3"},{"kind":"text","value":"Brot"}]}', 'a'),
      (17, '900323', v_s, 'e'), (18, '900323', v_s || '{"title":"core.hitl.y"}', 'a')) x(n, chat, s, ch) ORDER BY n LOOP
    t2 := agent.fn_open_hitl_card(v_base || jsonb_build_object('execution_id', 'hu' || v_c.n, 'origin_chat_id', v_c.chat, 'summary', v_c.s))->>'token';
    UPDATE agent.hitl_cards SET created_at = now() - interval '1 hour' + v_c.n * interval '1 minute', choice = v_c.ch,
           status = CASE WHEN v_c.ch IS NULL THEN 'expired' ELSE 'closed' END WHERE token = t2;
  END LOOP;
  UPDATE agent.hitl_cards SET created_at = now() - interval '31 days', expires_at = now() - interval '30 days' WHERE execution_id = 'hu11';
  FOR v_c IN SELECT * FROM (VALUES
      ('ohne adjust_key sofort Hinweis',        '900311', v_s, false, true),
      ('ohne adjust_key bleibt es beim Hinweis','900311', v_s, false, true),
      ('geaenderte Karte',                      '900311', v_s || '{"lines":[{"value":"90"}]}', false, false),
      ('adjust_key: erst zurueck, trotz anderem Text', '900312', v_k || '{"lines":[{"value":"anders gelesen"}]}', true, false),
      ('adjust_key: danach Hinweis',            '900312', v_k, false, true),
      ('andere Lage und anderer Text',          '900312', v_k || '{"adjust_key":"lage-2","lines":[]}', false, false),
      ('andere Lage, gleicher Text: erst zurueck', '900321', v_k || '{"adjust_key":"lage-2"}', true, false),
      ('geaenderte Karte schon bestaetigt: neuer Vorgang', '900322', v_b || '{"lines":[{"kind":"text","value":"Konto A"},{"kind":"money","value":"5"},{"kind":"text","value":"Kaffee"}]}', false, false),
      ('gleicher Titel, anderes Konto bestaetigt', '900324', v_b || '{"title_params":{"account":"Konto A"},"lines":[{"kind":"money","value":"5"}]}', false, true),
      ('gleiches Konto, andere Buchung bestaetigt', '900325', v_b || '{"lines":[{"kind":"text","value":"Konto A"},{"kind":"money","value":"5"},{"kind":"text","value":"Kaffee"}]}', false, true),
      ('nur eine fremde Karte bestaetigt',      '900323', v_s, false, true),
      ('nach Bestaetigen',                      '900313', v_s, false, false),
      ('nach Abbrechen',                        '900314', v_s, false, false),
      ('nach Ablauf',                           '900315', v_s, false, false),
      ('andere Karte dazwischen: nur Hinweis',  '900316', v_k, false, true),
      ('danach bestaetigt',                     '900317', v_s, false, false),
      ('gleicher repeat_key, anderer Text',     '900318', v_s || '{"repeat_key":"plan:x","lines":[]}', false, false),
      ('gleicher repeat_key, gleicher Text',    '900318', v_s || '{"repeat_key":"plan:x"}', false, true),
      ('zu alt',                                '900319', v_k, false, false),
      ('Test-Chat',                             'test_unchanged', v_s, false, true),
      ('ohne Summary',                          '900320', NULL, false, false),
      ('anderer Chat',                          '900399', v_s, false, false)) x(name, chat, s, unchanged, hint) LOOP
    r := agent.fn_claim_hitl_unchanged(jsonb_build_object('chat_id', v_c.chat, 'summary', v_c.s));
    IF r IS DISTINCT FROM jsonb_build_object('unchanged', v_c.unchanged, 'hint', v_c.hint) THEN RAISE EXCEPTION 'FAIL unchanged [%: %]', v_c.name, r; END IF;
    v_i := v_i + 1;
  END LOOP;
  IF v_i <> 22 THEN RAISE EXCEPTION 'FAIL unchanged [nur % Faelle gelaufen]', v_i; END IF;
  IF agent.fn_claim_hitl_unchanged('{}') IS DISTINCT FROM '{"unchanged":false,"hint":false}'::jsonb THEN RAISE EXCEPTION 'FAIL unchanged [leere Eingabe]'; END IF;
  RAISE NOTICE 'PASS unchanged [gleiche Karte nach Anpassen nie still, alle anderen Wege frei]';

  -- ---------- Aufraeumen: alte Zeilen fallen beim naechsten Oeffnen weg ----------
  UPDATE agent.hitl_cards SET created_at = now() - interval '400 days', expires_at = now() - interval '399 days' WHERE token = t3;
  PERFORM agent.fn_open_hitl_card(v_base || '{"execution_id":"hc8"}');
  IF EXISTS (SELECT 1 FROM agent.hitl_cards WHERE token = t3) THEN RAISE EXCEPTION 'FAIL aufraeumen [alte Zeile noch da]'; END IF;
  RAISE NOTICE 'PASS aufraeumen [Frist cards.confirm_keep_days]';
END $$;

ROLLBACK;
