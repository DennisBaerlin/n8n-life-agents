-- tests/db/core/test_fn_update_requests.sql
-- Update-Hinweis: Auftrags-Bruecke Bot -> root-Runner + Fehler-Hilfe.
--   core.fn_handle_update_cb(p)       = Registry-Handler 'upd' (owner-only): upd:now|retry:<tag> -> Auftrag + Toast.
--   core.fn_update_retry_allowed(tag) = eine Regel fuer [Erneut versuchen] (Handler + Hilfe-Knopf).
--   core.fn_update_request_claim(p)   = Runner (unter der Sperre): Haengende schliessen, offenen Auftrag uebernehmen.
--   core.fn_update_request_finish(p)  = Runner: Ergebnis festhalten (nie RAISE).
--   core.fn_update_report(p)          = Text + Knoepfe jeder Runner-Meldung (Fehlerklassen -> Hilfe), Owner-Sprache.
-- db_test hat kein seed_data -> family + Registry-Zeile self-seeden; Texte fallen auf den Key zurueck. BEGIN..ROLLBACK.
BEGIN;

INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'update_requests fixture', NULL, 'lazy', E'## fam',
        jsonb_build_object('managed_by','agent','facts', jsonb_build_object('persons', jsonb_build_array(
          jsonb_build_object('person_id','ur_owner','first_name','UR','last_name','Owner',
                             'role','owner','birth_date','1980-01-01','telegram_user_id',8201,'language','de','as_of','2026-10-24'),
          jsonb_build_object('person_id','ur_partner','first_name','UR','last_name','Partner',
                             'role','partner','birth_date','1982-01-01','telegram_user_id',8202,'as_of','2026-10-24')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;

INSERT INTO core.callback_handlers (prefix, handler_fn, package, member_permeable)
VALUES ('upd', 'core.fn_handle_update_cb', 'core', FALSE)
ON CONFLICT (prefix) DO UPDATE SET handler_fn = excluded.handler_fn, member_permeable = excluded.member_permeable;

-- Katalog-Fixture: Kopf-Texte = Key + Platzhalter -> die Assertions sehen, dass Grund/Schritt eingesetzt werden
-- (deren Texte fallen ohne Seed auf den Key zurueck: core.update.reason.<code> / core.update.stage.<code>).
INSERT INTO core.ui_texts (key, lang, text, package)
SELECT k, 'de', k || ' {reason} {stage}', 'core'
FROM unnest(ARRAY['core.update.fail.unchanged', 'core.update.fail.security', 'core.update.fail.midway',
                  'core.update.fail.bot_down']) k
ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

DELETE FROM core.update_requests;

DO $$
DECLARE
  r      jsonb;
  v_id   bigint;
  v_cnt  int;
  v_txt  text;
  v_kb   text;
BEGIN
  PERFORM core.fn_release_card_sent('v0.15.0');   -- die Karte fuer v0.15.0 wurde gesendet (Latch)

  -- ---------- 1) Owner tippt [Jetzt aktualisieren] -> Auftrag + Toast ----------
  r := core.fn_dispatch_callback('{"data":"upd:now:v0.15.0","chat_id":"8201","chat_type":"private"}');
  IF (r->>'ok')::boolean IS NOT TRUE OR r->>'toast' IS NULL THEN RAISE EXCEPTION 'FAIL [1a ok + toast]: %', r; END IF;
  SELECT id INTO v_id FROM core.update_requests WHERE finished_at IS NULL AND tag = 'v0.15.0' AND kind = 'update' AND requested_by = 'ur_owner';
  IF v_id IS NULL THEN RAISE EXCEPTION 'FAIL [1b offene Zeile erwartet]'; END IF;

  -- ---------- 2) Doppel-Tap / Mitglied / ungueltig -> kein zweiter Auftrag ----------
  r := core.fn_dispatch_callback('{"data":"upd:now:v0.15.0","chat_id":"8201","chat_type":"private"}');
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' IS DISTINCT FROM 'already_open' THEN RAISE EXCEPTION 'FAIL [2a Doppel-Tap]: %', r; END IF;
  r := core.fn_dispatch_callback('{"data":"upd:now:v0.15.0","chat_id":"8202","chat_type":"private"}');
  IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [2b Mitglied abgelehnt]: %', r; END IF;
  r := core.fn_handle_update_cb('{"data":"upd:now:../etc","chat_id":"8201"}');
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' IS DISTINCT FROM 'invalid' THEN RAISE EXCEPTION 'FAIL [2c kaputter Tag]: %', r; END IF;
  r := core.fn_handle_update_cb('{"data":"upd:maybe:v0.15.0","chat_id":"8201"}');
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' IS DISTINCT FROM 'invalid' THEN RAISE EXCEPTION 'FAIL [2d Verb]: %', r; END IF;
  r := core.fn_handle_update_cb('{"data":"upd:now:v0.15.0","chat_id":"8202"}');
  IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [2e Handler direkt, Mitglied]: %', r; END IF;
  SELECT count(*) INTO v_cnt FROM core.update_requests;
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL [2f genau ein Auftrag, ist %]', v_cnt; END IF;

  -- ---------- 3) Constraint: zweiter offener Auftrag ist DB-Gesetz ----------
  BEGIN
    INSERT INTO core.update_requests (tag) VALUES ('v0.15.0');
    RAISE EXCEPTION 'FAIL [3 zweiter offener Auftrag muss scheitern]';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;

  -- ---------- 4) Claim + Recovery ----------
  r := core.fn_update_request_claim('{"installed":"v0.14.0"}');
  IF (r#>>'{claimed,id}')::bigint IS DISTINCT FROM v_id OR r#>>'{claimed,from_version}' IS DISTINCT FROM 'v0.14.0'
     OR jsonb_array_length(r->'recovered') <> 0 THEN RAISE EXCEPTION 'FAIL [4a claim]: %', r; END IF;
  -- Runner stirbt; naechster Lauf (unter der Sperre) -> Haengender wird interrupted (VERSION noch alt)
  r := core.fn_update_request_claim('{"installed":"v0.14.0"}');
  IF r->'claimed' <> 'null'::jsonb OR r#>>'{recovered,0,outcome}' IS DISTINCT FROM 'interrupted' THEN RAISE EXCEPTION 'FAIL [4b recovery interrupted]: %', r; END IF;
  -- gleicher Fall, aber VERSION = Tag (Abbruch nach dem CLI-Tausch) -> succeeded
  INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v0.15.0', now(), 'v0.14.0');
  r := core.fn_update_request_claim('{"installed":"v0.15.0"}');
  IF r#>>'{recovered,0,outcome}' IS DISTINCT FROM 'succeeded' THEN RAISE EXCEPTION 'FAIL [4c recovery succeeded]: %', r; END IF;
  -- Wiederholung nach partial: VERSION war schon beim Start = Tag -> ein Abbruch ist nicht "fertig"
  INSERT INTO core.update_requests (kind, tag, claimed_at, from_version) VALUES ('retry', 'v0.15.0', now(), 'v0.15.0');
  r := core.fn_update_request_claim('{"installed":"v0.15.0"}');
  IF r#>>'{recovered,0,outcome}' IS DISTINCT FROM 'interrupted' THEN RAISE EXCEPTION 'FAIL [4d retry-Abbruch -> interrupted]: %', r; END IF;
  -- sehr lange (aber SemVer-gueltige) Tags: Handler raised nie, Tabelle nimmt dieselbe Form wie fn_semver_cmp
  DELETE FROM core.update_requests;
  PERFORM core.fn_release_card_sent('v123456.0.0');
  r := core.fn_handle_update_cb('{"data":"upd:now:v123456.0.0","chat_id":"8201"}');
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [4e langes Tag angenommen, kein RAISE]: %', r; END IF;
  r := core.fn_handle_update_cb('{"data":"upd:now:v1234567.0.0","chat_id":"8201"}');
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' IS DISTINCT FROM 'invalid' THEN RAISE EXCEPTION 'FAIL [4f zu langes Tag -> invalid]: %', r; END IF;
  DELETE FROM core.update_requests;

  -- ---------- 5) Finish ----------
  DELETE FROM core.update_requests;
  r := core.fn_dispatch_callback('{"data":"upd:now:v0.15.0","chat_id":"8201","chat_type":"private"}');
  r := core.fn_update_request_claim('{"installed":"v0.14.0"}');
  v_id := (r#>>'{claimed,id}')::bigint;
  r := core.fn_update_request_finish(jsonb_build_object('id', v_id, 'outcome', 'bogus'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' IS DISTINCT FROM 'invalid_outcome' THEN RAISE EXCEPTION 'FAIL [5a outcome]: %', r; END IF;
  r := core.fn_update_request_finish(jsonb_build_object('id', v_id, 'outcome', 'failed', 'stage', 'download',
         'reason_code', 'net', 'changed', false, 'detail', repeat('x', 900)));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [5b finish]: %', r; END IF;
  IF (SELECT length(detail) FROM core.update_requests WHERE id = v_id) > 500 THEN RAISE EXCEPTION 'FAIL [5c detail gekuerzt]'; END IF;
  r := core.fn_update_request_finish(jsonb_build_object('id', v_id, 'outcome', 'succeeded'));
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' IS DISTINCT FROM 'not_open' THEN RAISE EXCEPTION 'FAIL [5d zweimal]: %', r; END IF;

  -- ---------- 6) Erneut versuchen: max. 2 Wiederholungen ----------
  IF core.fn_update_retry_allowed('v0.15.0') IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [6a retry nach net erlaubt]'; END IF;
  FOR i IN 1..2 LOOP
    r := core.fn_dispatch_callback('{"data":"upd:retry:v0.15.0","chat_id":"8201","chat_type":"private"}');
    IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [6b retry % angenommen]: %', i, r; END IF;
    r := core.fn_update_request_claim('{"installed":"v0.14.0"}');
    IF r#>>'{claimed,kind}' IS DISTINCT FROM 'retry' THEN RAISE EXCEPTION 'FAIL [6c kind retry]: %', r; END IF;
    PERFORM core.fn_update_request_finish(jsonb_build_object('id', (r#>>'{claimed,id}')::bigint, 'outcome', 'failed',
              'stage', 'workflows', 'reason_code', 'unknown', 'changed', true));
  END LOOP;
  IF core.fn_update_retry_allowed('v0.15.0') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [6d nach 2 Wiederholungen aus]'; END IF;
  r := core.fn_dispatch_callback('{"data":"upd:retry:v0.15.0","chat_id":"8201","chat_type":"private"}');
  IF (r->>'ok')::boolean IS NOT FALSE OR r->>'reason' IS DISTINCT FROM 'no_retry' THEN RAISE EXCEPTION 'FAIL [6e no_retry]: %', r; END IF;
  -- [Jetzt aktualisieren] bleibt moeglich (neuer Anlauf, zaehlt nicht als Wiederholung)
  IF core.fn_update_retry_allowed('v0.16.0') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [6f ohne Vorlauf kein retry]'; END IF;

  -- ---------- 7) Sicherheitswarnung: nie wiederholen ----------
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, stage, reason_code, changed)
  VALUES ('v0.15.0', now(), 'v0.14.0', now(), 'failed', 'verify', 'signature', false);
  IF core.fn_update_retry_allowed('v0.15.0') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [7a signature -> kein retry]'; END IF;
  INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome)
  VALUES ('v0.15.0', now(), 'v0.14.0', now(), 'succeeded');
  IF core.fn_update_retry_allowed('v0.15.0') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [7b nach succeeded kein retry]'; END IF;

  -- ---------- 8) Hilfe je Fehlerklasse ----------
  DELETE FROM core.update_requests;
  -- 8a Start-Meldung
  INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v0.15.0', now(), 'v0.14.0') RETURNING id INTO v_id;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'start'));
  IF position('core.update.running' IN r->>'text') = 0 THEN RAISE EXCEPTION 'FAIL [8a start]: %', r; END IF;
  -- 8b nichts geaendert (Netz) -> Ursache + [Erneut versuchen] + Hilfe-Link
  PERFORM core.fn_update_request_finish(jsonb_build_object('id', v_id, 'outcome', 'failed', 'stage', 'download', 'reason_code', 'net', 'changed', false));
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true,
         'help_url', 'https://example.org/hilfe', 'repo_slug', 'owner/repo'));
  v_txt := r->>'text'; v_kb := r->>'keyboard';
  IF position('core.update.fail.unchanged' IN v_txt) = 0 OR position('core.update.reason.net' IN v_txt) = 0 THEN RAISE EXCEPTION 'FAIL [8b Klasse]: %', v_txt; END IF;
  IF position('upd:retry:v0.15.0' IN v_kb) = 0 OR position('https://example.org/hilfe#' IN v_kb) = 0 THEN RAISE EXCEPTION 'FAIL [8b Knoepfe]: %', v_kb; END IF;
  -- Telegram antwortete vor dem Update nicht: eigener Grund, Wiederholen hilft
  UPDATE core.update_requests SET reason_code = 'telegram' WHERE id = v_id;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true));
  IF position('core.update.reason.telegram' IN r->>'text') = 0 OR position('upd:retry:v0.15.0' IN r->>'keyboard') = 0 THEN RAISE EXCEPTION 'FAIL [8b Telegram]: %', r; END IF;
  -- der Verweis auf den Anleitungs-Knopf steht nur unter Schritten, die das "Wie" brauchen (Wiederholen allein nicht)
  IF position('core.update.todo.help_hint' IN v_txt) > 0 THEN RAISE EXCEPTION 'FAIL [8b kein Verweis]: %', v_txt; END IF;
  -- 8c Sicherheitswarnung -> kein Wiederholen, dafuer [Problem melden] ohne Freitext
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, stage, reason_code, changed, detail)
  VALUES ('v0.15.0', now(), 'v0.14.0', now(), 'failed', 'verify', 'signature', false, 'GEHEIM-host.example.lan') RETURNING id INTO v_id;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true,
         'help_url', 'https://example.org/hilfe', 'repo_slug', 'owner/repo'));
  v_txt := r->>'text'; v_kb := r->>'keyboard';
  IF position('core.update.fail.security' IN v_txt) = 0 OR position('core.update.todo.security' IN v_txt) = 0 THEN RAISE EXCEPTION 'FAIL [8c Klasse]: %', v_txt; END IF;
  IF position('callback_data' IN v_kb) > 0 THEN RAISE EXCEPTION 'FAIL [8c kein Callback-Knopf]: %', v_kb; END IF;
  IF position('github.com/owner/repo/security/advisories/new' IN v_kb) = 0 OR position('GEHEIM' IN v_kb) > 0 THEN RAISE EXCEPTION 'FAIL [8c Problem melden ohne Detail]: %', v_kb; END IF;
  IF position('issues/new' IN v_kb) > 0 THEN RAISE EXCEPTION 'FAIL [8c Issues sind aus]: %', v_kb; END IF;
  -- 8d mittendrin abgebrochen, Bot laeuft -> [Erneut versuchen] + Rueckweg
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, stage, reason_code, changed)
  VALUES ('v0.15.0', now(), 'v0.14.0', now(), 'failed', 'workflows', 'unknown', true) RETURNING id INTO v_id;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true,
         'help_url', 'https://example.org/hilfe', 'repo_slug', 'owner/repo', 'backup', '/var/backups/lifeagents/x.dump.gpg'));
  v_txt := r->>'text'; v_kb := r->>'keyboard';
  IF position('core.update.fail.midway' IN v_txt) = 0 OR position('core.update.todo.rollback' IN v_txt) = 0
     OR position('core.update.stage.workflows' IN v_txt) = 0 THEN RAISE EXCEPTION 'FAIL [8d Klasse]: %', v_txt; END IF;
  IF position('upd:retry:v0.15.0' IN v_kb) = 0 THEN RAISE EXCEPTION 'FAIL [8d retry-Knopf]: %', v_kb; END IF;
  IF position('github.com/owner/repo' IN v_kb) > 0 THEN RAISE EXCEPTION 'FAIL [8d Problem melden nur bei security]: %', v_kb; END IF;
  IF (length(v_txt) - length(replace(v_txt, 'core.update.todo.help_hint', ''))) <> length('core.update.todo.help_hint')
     THEN RAISE EXCEPTION 'FAIL [8d genau ein Verweis]: %', v_txt; END IF;
  v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'backup', '/x.gpg'))->>'text';
  IF position('core.update.todo.help_hint' IN v_txt) > 0 THEN RAISE EXCEPTION 'FAIL [8d ohne Knopf kein Verweis]: %', v_txt; END IF;
  -- 8e gleicher Fall, Bot aus -> keine Callback-Knoepfe, Terminal-Schritte
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', false,
         'help_url', 'https://example.org/hilfe', 'repo_slug', 'owner/repo'));
  v_txt := r->>'text'; v_kb := r->>'keyboard';
  IF position('core.update.fail.bot_down' IN v_txt) = 0 OR position('core.update.todo.terminal_update' IN v_txt) = 0 THEN RAISE EXCEPTION 'FAIL [8e Klasse]: %', v_txt; END IF;
  IF position('callback_data' IN v_kb) > 0 THEN RAISE EXCEPTION 'FAIL [8e keine Callback-Knoepfe]: %', v_kb; END IF;
  -- 8f teilweise / wartet / schon aktuell / ueberholt / fertig / unterbrochen
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, stage, reason_code, changed)
  VALUES ('v0.15.0', now(), 'v0.14.0', now(), 'partial', 'packages', 'package', true) RETURNING id INTO v_id;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'failed', 'Finanzen'));
  IF position('core.update.partial' IN r->>'text') = 0 OR position('upd:retry:v0.15.0' IN r->>'keyboard') = 0 THEN RAISE EXCEPTION 'FAIL [8f partial]: %', r; END IF;
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, changed)
  VALUES ('v0.15.0', now(), 'v0.14.0', now(), 'held', false) RETURNING id INTO v_id;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'missing', 'Telegram-Bot-Token'));
  IF position('core.update.held' IN r->>'text') = 0 OR position('core.update.todo.held' IN r->>'text') = 0 THEN RAISE EXCEPTION 'FAIL [8g held]: %', r; END IF;
  FOR v_txt IN SELECT unnest(ARRAY['already_current', 'superseded', 'succeeded', 'interrupted']) LOOP
    DELETE FROM core.update_requests;
    INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome)
    VALUES ('v0.15.0', now(), 'v0.14.0', now(), v_txt) RETURNING id INTO v_id;
    r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'latest', 'v0.16.0'));
    IF r->>'text' IS NULL OR length(r->>'text') = 0 OR jsonb_typeof(r->'keyboard') <> 'array' THEN RAISE EXCEPTION 'FAIL [8h %]: %', v_txt, r; END IF;
  END LOOP;
  IF position('core.update.fail.interrupted' IN r->>'text') = 0 THEN RAISE EXCEPTION 'FAIL [8i interrupted-Key]: %', r; END IF;
  -- 8j unbekannte Zeile -> kein RAISE, leerer Text
  r := core.fn_update_report('{"request_id":-1,"phase":"result"}');
  IF COALESCE(r->>'text', '') <> '' THEN RAISE EXCEPTION 'FAIL [8j unbekannt]: %', r; END IF;

  -- ---------- 9) Fortschritts-Plan: fertig gerenderte Texte je Schritt ----------
  DELETE FROM core.update_requests;
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.update.bar.filled', 'de', '#', 'core'), ('core.update.bar.empty', 'de', '-', 'core'),
    ('core.update.progress', 'de', 'P {tag} {bar} {pct} {stage}', 'core'),
    ('core.update.progress.done', 'de', 'D {tag} {bar} {pct}', 'core'),
    ('core.update.progress.stopped', 'de', 'S {tag} {bar} {pct}', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
  INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v0.15.0', now(), 'v0.14.0') RETURNING id INTO v_id;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'progress_plan'));
  IF r#>>'{start,pct}' IS DISTINCT FROM '0' OR position('P v0.15.0 ---------- 0' IN r#>>'{start,text}') = 0 THEN RAISE EXCEPTION 'FAIL [9a start]: %', r; END IF;
  IF r#>>'{done,text}' IS DISTINCT FROM 'D v0.15.0 ########## 100' THEN RAISE EXCEPTION 'FAIL [9b done]: %', r; END IF;
  IF (SELECT array_agg(k ORDER BY k) FROM jsonb_object_keys(r->'stages') k) IS DISTINCT FROM
     (SELECT array_agg(k ORDER BY k) FROM unnest(ARRAY['download','verify','preflight','base','backup','postgres','gateway',
                                                       'schema','access','packages','workflows','cli','backup_dir','final']) k)
  THEN RAISE EXCEPTION 'FAIL [9c jeder Schritt-Code hat ein Gewicht]: %', r->'stages'; END IF;
  DECLARE
    v_prev int := 0; v_pct int; v_code text;
  BEGIN
    FOREACH v_code IN ARRAY ARRAY['download','verify','preflight','base','backup','postgres','gateway',
                                  'schema','access','packages','workflows','cli','backup_dir','final'] LOOP
      v_pct := (r->'stages'->v_code->>'pct')::int;
      IF v_pct <= v_prev OR v_pct >= 100 THEN RAISE EXCEPTION 'FAIL [9d % steigt nicht: % nach %]', v_code, v_pct, v_prev; END IF;
      v_prev := v_pct;
    END LOOP;
  END;
  v_txt := r#>'{stages,postgres}'->>'text';
  IF position('####------ 40 core.update.stage.postgres' IN v_txt) = 0 THEN RAISE EXCEPTION 'FAIL [9e Balken 40 %%]: %', v_txt; END IF;
  v_txt := r#>'{stages,schema}'->>'text';
  IF position('######---- 66' IN v_txt) = 0 THEN RAISE EXCEPTION 'FAIL [9f Balken rundet ab]: %', v_txt; END IF;
  IF r#>'{stages,schema}'->>'stopped' IS DISTINCT FROM 'S v0.15.0 ######---- 66' THEN RAISE EXCEPTION 'FAIL [9g gestoppt]: %', r#>'{stages,schema}'; END IF;
  -- unbekannter Auftrag -> kein Plan, kein RAISE
  r := core.fn_update_report('{"request_id":-1,"phase":"progress_plan"}');
  IF r ? 'stages' THEN RAISE EXCEPTION 'FAIL [9h unbekannt]: %', r; END IF;

  -- ---------- 10) Erfolg, aber Bot antwortet nicht -> kein „alles laeuft“ ----------
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome) VALUES ('v0.15.0', now(), 'v0.14.0', now(), 'succeeded') RETURNING id INTO v_id;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', false, 'help_url', 'https://example.org/hilfe'));
  IF r->>'class' IS DISTINCT FROM 'done_not_ready' OR position('core.update.done_not_ready' IN r->>'text') = 0 THEN RAISE EXCEPTION 'FAIL [10a Klasse]: %', r; END IF;
  -- kein Wiederholen-Knopf (nur Hilfe: der Chat nennt keinen Befehl), der Hilfe-Knopf zeigt auf den Abschnitt der Klasse
  IF r->'keyboard' <> '[[{"url": "https://example.org/hilfe#done-not-ready", "text": "core.update.button.help"}]]'::jsonb
  THEN RAISE EXCEPTION 'FAIL [10b nur Hilfe-Knopf]: %', r; END IF;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true));
  IF r->>'class' IS DISTINCT FROM 'done' THEN RAISE EXCEPTION 'FAIL [10c mit Bot -> done]: %', r; END IF;

  -- ---------- 11) Merker: faellig -> gesendet ----------
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v0.15.0', now(), 'v0.14.0') RETURNING id INTO v_id;
  -- ohne report-Key (alter Runner) bleibt die Zeile aussen vor: er meldet selbst
  PERFORM core.fn_update_request_finish(jsonb_build_object('id', v_id, 'outcome', 'failed', 'stage', 'download', 'reason_code', 'net', 'changed', false));
  IF (SELECT report_state FROM core.update_requests WHERE id = v_id) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [11a alter Runner -> NULL]'; END IF;
  r := core.fn_update_report_due('{}');
  IF jsonb_array_length(r) <> 0 THEN RAISE EXCEPTION 'FAIL [11b Altbestand nie nachsenden]: %', r; END IF;
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v0.15.0', now(), 'v0.14.0') RETURNING id INTO v_id;
  PERFORM core.fn_update_request_finish(jsonb_build_object('id', v_id, 'outcome', 'failed', 'stage', 'workflows', 'reason_code', 'unknown', 'changed', true,
            'report', jsonb_build_object('log', '/var/log/x.log', 'backup', '/var/backups/x.gpg')));
  r := core.fn_update_report_due('{"bot_up":false}');
  IF jsonb_array_length(r) <> 1 OR (r#>>'{0,id}')::bigint IS DISTINCT FROM v_id OR r#>>'{0,params,log}' IS DISTINCT FROM '/var/log/x.log' THEN RAISE EXCEPTION 'FAIL [11c faellig mit Parametern]: %', r; END IF;
  r := core.fn_update_report_sent(jsonb_build_object('id', v_id));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [11d sent]: %', r; END IF;
  IF jsonb_array_length(core.fn_update_report_due('{}')) <> 0 THEN RAISE EXCEPTION 'FAIL [11e nach sent nichts mehr]'; END IF;
  r := core.fn_update_report_sent(jsonb_build_object('id', v_id));
  IF (r->>'ok')::boolean IS NOT TRUE OR (r->>'changed')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [11f zweimal harmlos]: %', r; END IF;
  r := core.fn_update_report_sent('{"id":"kaputt"}');
  IF (r->>'ok')::boolean IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [11g ungueltig, kein RAISE]: %', r; END IF;

  -- 24-Stunden-Grenze
  UPDATE core.update_requests SET report_state = 'due', finished_at = now() - interval '25 hours' WHERE id = v_id;
  IF jsonb_array_length(core.fn_update_report_due('{}')) <> 0 THEN RAISE EXCEPTION 'FAIL [11h nach 24 h nicht mehr]'; END IF;

  -- Erfolg/teilweise warten auf den Bot, hoechstens 15 Minuten; Fehler und "schon aktuell" nie
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, report_state) VALUES
    ('v0.15.0', now(), 'v0.14.0', now(), 'succeeded', 'due') RETURNING id INTO v_id;
  IF jsonb_array_length(core.fn_update_report_due('{"bot_up":false}')) <> 0 THEN RAISE EXCEPTION 'FAIL [11i Erfolg wartet auf Bot]'; END IF;
  IF jsonb_array_length(core.fn_update_report_due('{"bot_up":true}')) <> 1 THEN RAISE EXCEPTION 'FAIL [11j Bot bereit -> faellig]'; END IF;
  IF jsonb_array_length(core.fn_update_report_due('{}')) <> 1 THEN RAISE EXCEPTION 'FAIL [11k ohne bot_up: alles Offene zaehlen]'; END IF;
  UPDATE core.update_requests SET finished_at = now() - interval '16 minutes', outcome = 'partial' WHERE id = v_id;
  IF jsonb_array_length(core.fn_update_report_due('{"bot_up":false}')) <> 1 THEN RAISE EXCEPTION 'FAIL [11l nach 15 min auch ohne Bot]'; END IF;
  UPDATE core.update_requests SET finished_at = now(), outcome = 'already_current' WHERE id = v_id;
  IF jsonb_array_length(core.fn_update_report_due('{"bot_up":false}')) <> 1 THEN RAISE EXCEPTION 'FAIL [11m ohne Wartepflicht]'; END IF;

  -- ---------- 12) Claim markiert erholte Auftraege nur mit report:true ----------
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v0.15.0', now(), 'v0.14.0') RETURNING id INTO v_id;
  PERFORM core.fn_update_request_claim('{"installed":"v0.14.0"}');
  IF (SELECT report_state FROM core.update_requests WHERE id = v_id) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [12a alter Runner meldet selbst]'; END IF;
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v0.15.0', now(), 'v0.14.0') RETURNING id INTO v_id;
  PERFORM core.fn_update_request_claim('{"installed":"v0.14.0","report":true}');
  IF (SELECT report_state FROM core.update_requests WHERE id = v_id) IS DISTINCT FROM 'due' THEN RAISE EXCEPTION 'FAIL [12b erholt -> due]'; END IF;

  -- ---------- 13) Frist: ein uebernommener Auftrag, der laenger haengt als jeder Runner-Lauf, blockiert den Knopf nicht ----------
  -- Grenze = zwei Runner-Laeufe (alter + neuer master im Docker-Verbund, je 2 h) + Puffer: 4 h 30 min ab Uebernahme.
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v0.15.0', now() - interval '4 hours 20 minutes', 'v0.14.0')
    RETURNING id INTO v_id;
  r := core.fn_handle_update_cb('{"data":"upd:now:v0.15.0","chat_id":"8201"}');
  IF r->>'reason' IS DISTINCT FROM 'already_open' THEN RAISE EXCEPTION 'FAIL [13a innerhalb der Frist laeuft schon]: %', r; END IF;
  UPDATE core.update_requests SET claimed_at = now() - interval '4 hours 31 minutes' WHERE id = v_id;
  r := core.fn_handle_update_cb('{"data":"upd:now:v0.15.0","chat_id":"8201"}');
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [13b nach der Frist neuer Auftrag]: %', r; END IF;
  IF (SELECT outcome FROM core.update_requests WHERE id = v_id) IS DISTINCT FROM 'interrupted'
     OR (SELECT report_state FROM core.update_requests WHERE id = v_id) IS DISTINCT FROM 'due'
     OR (SELECT finished_at FROM core.update_requests WHERE id = v_id) IS NULL THEN
    RAISE EXCEPTION 'FAIL [13c alter Auftrag interrupted + Meldung faellig]: %', (SELECT row_to_json(u) FROM core.update_requests u WHERE id = v_id);
  END IF;
  SELECT count(*) INTO v_cnt FROM core.update_requests WHERE finished_at IS NULL;
  IF v_cnt <> 1 THEN RAISE EXCEPTION 'FAIL [13d genau ein offener Auftrag, ist %]', v_cnt; END IF;
  -- Ein spaet endender Lauf trifft den geschlossenen Auftrag nicht mehr (kein RAISE, nichts ueberschrieben).
  r := core.fn_update_request_finish(jsonb_build_object('id', v_id, 'outcome', 'succeeded'));
  IF r->>'reason' IS DISTINCT FROM 'not_open' THEN RAISE EXCEPTION 'FAIL [13e spaetes finish]: %', r; END IF;
  -- Nie uebernommen (Runner laeuft nicht): bleibt offen, Frist gilt nur fuer uebernommene (finish_claimed ist Gesetz).
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, requested_at) VALUES ('v0.15.0', now() - interval '9 hours') RETURNING id INTO v_id;
  r := core.fn_handle_update_cb('{"data":"upd:now:v0.15.0","chat_id":"8201"}');
  IF r->>'reason' IS DISTINCT FROM 'already_open' THEN RAISE EXCEPTION 'FAIL [13f nie uebernommen bleibt offen]: %', r; END IF;
  -- Mitglied loest das Schliessen nicht aus (Owner-Gate vor der Frist).
  UPDATE core.update_requests SET claimed_at = now() - interval '5 hours' WHERE id = v_id;
  r := core.fn_handle_update_cb('{"data":"upd:now:v0.15.0","chat_id":"8202"}');
  IF (SELECT finished_at FROM core.update_requests WHERE id = v_id) IS NOT NULL THEN RAISE EXCEPTION 'FAIL [13g Mitglied schliesst nicht]'; END IF;

  -- ---------- 14) Befehl je Weg: der Runner gibt cli/cli_tty mit (rt_master_cli_hint), die Hilfe nennt genau diesen Befehl ----------
  -- `docker exec -i|-it <projekt>-master lifeagents`; -it nur fuer Befehle mit Rueckfrage (rollback, update nach einem Halt).
  -- Unbekanntes/fehlendes cli (alter Runner) -> Standard-Projekt lifeagents.
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.update.where.docker', 'de', 'WD', 'core'),
    ('core.update.todo.later', 'de', 'TL {where}|{cli} update', 'core'),
    ('core.update.todo.terminal_update', 'de', 'TU {where}|{cli} update', 'core'),
    ('core.update.todo.rollback', 'de', 'RB {where}|{cli_tty} rollback', 'core'),
    ('core.update.todo.held', 'de', 'TH {where}|{cli_tty} update', 'core'),
    ('core.update.todo.doctor', 'de', 'TD {where}|{cli} doctor', 'core'),
    ('core.update.done_not_ready', 'de', 'DNR {where}|{cli} doctor', 'core'),
    ('core.update.cmd.later', 'de', 'CL {where}|{cli} update', 'core'),
    ('core.update.cmd.terminal_update', 'de', 'CU {where}|{cli} update', 'core'),
    ('core.update.cmd.rollback', 'de', 'CR {where}|{cli_tty} rollback', 'core'),
    ('core.update.cmd.held', 'de', 'CH {where}|{cli_tty} update', 'core'),
    ('core.update.cmd.doctor', 'de', 'CD {where}|{cli} doctor', 'core'),
    ('core.update.todo.disk_docker', 'de', 'DISKDOCKER', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
  DECLARE
    c_dk  constant text := 'docker exec -i la-x-master lifeagents';
    c_dkt constant text := 'docker exec -it la-x-master lifeagents';
    -- r14 <outcome> <reason> <changed> <from_version> <bot_up> <cli|null> <cli_tty|null> -> Text der Meldung
    v_t text;
  BEGIN
    -- 14a Docker, mittendrin, Bot aus: Terminal-Update mit -i, Rueckweg mit -it, Ort "Docker"
    DELETE FROM core.update_requests;
    INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, stage, reason_code, changed)
    VALUES ('v0.15.0', now(), 'v0.14.0', now(), 'failed', 'workflows', 'unknown', true) RETURNING id INTO v_id;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', false, 'backup', '/x.gpg',
             'cli', c_dk, 'cli_tty', c_dkt))->>'text';
    IF position('TU WD|' || c_dk || ' update' IN v_t) = 0 OR position('RB WD|' || c_dkt || ' rollback' IN v_t) = 0
       THEN RAISE EXCEPTION 'FAIL [14a bot_down]: %', v_t; END IF;
    -- 14c ohne cli (alter Runner) -> Standard-Projekt; fremdes cli (kein erlaubtes Muster) -> Standard, nie der fremde Text
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', false))->>'text';
    IF position('TU WD|docker exec -i lifeagents-master lifeagents update' IN v_t) = 0 THEN RAISE EXCEPTION 'FAIL [14c ohne cli]: %', v_t; END IF;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', false, 'backup', '/x.gpg',
             'cli', 'sudo lifeagents', 'cli_tty', 'docker exec -it a b; lifeagents'))->>'text';
    IF position('sudo' IN v_t) > 0 OR position('a b;' IN v_t) > 0
       OR position('TU WD|docker exec -i lifeagents-master lifeagents update' IN v_t) = 0
       OR position('RB WD|docker exec -it lifeagents-master lifeagents rollback' IN v_t) = 0 THEN RAISE EXCEPTION 'FAIL [14c fremdes cli]: %', v_t; END IF;
    -- 14d Rueckweg nur, wenn `lifeagents rollback` laufen kann (upgrade_rollback): mit irgendeiner Versionsangabe (dev), ohne nie
    UPDATE core.update_requests SET from_version = 'dev' WHERE id = v_id;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', false, 'backup', '/x.gpg', 'cli', c_dk, 'cli_tty', c_dkt))->>'text';
    IF position('RB WD|' || c_dkt IN v_t) = 0 THEN RAISE EXCEPTION 'FAIL [14d dev mit Rueckweg]: %', v_t; END IF;
    UPDATE core.update_requests SET from_version = NULL WHERE id = v_id;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', false, 'backup', '/x.gpg', 'cli', c_dk, 'cli_tty', c_dkt))->>'text';
    IF position('RB ' IN v_t) > 0 THEN RAISE EXCEPTION 'FAIL [14d ohne Version ohne Rueckweg]: %', v_t; END IF;
    -- 14e nichts geaendert: spaeter (cli -i), Speicherplatz ohne df-Befehl; Bot aus -> kein Wiederholen-Knopf, also "spaeter"
    DELETE FROM core.update_requests;
    INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, stage, reason_code, changed)
    VALUES ('v0.16.0', now(), 'v0.15.0', now(), 'failed', 'preflight', 'disk', false) RETURNING id INTO v_id;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', false, 'cli', c_dk, 'cli_tty', c_dkt))->>'text';
    IF position('DISKDOCKER' IN v_t) = 0 OR position('TL WD|' || c_dk || ' update' IN v_t) = 0 THEN RAISE EXCEPTION 'FAIL [14e Platz]: %', v_t; END IF;
    -- 14f wartet (update mit -it), teilweise + fertig ohne Bot (doctor mit -i)
    DELETE FROM core.update_requests;
    INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, changed)
    VALUES ('v0.16.0', now(), 'v0.15.0', now(), 'held', false) RETURNING id INTO v_id;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'missing', 'X', 'cli', c_dk, 'cli_tty', c_dkt))->>'text';
    IF position('TH WD|' || c_dkt || ' update' IN v_t) = 0 THEN RAISE EXCEPTION 'FAIL [14f held Docker]: %', v_t; END IF;
    UPDATE core.update_requests SET outcome = 'partial', changed = true WHERE id = v_id;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'failed', 'Y', 'cli', c_dk, 'cli_tty', c_dkt))->>'text';
    IF position('TD WD|' || c_dk || ' doctor' IN v_t) = 0 THEN RAISE EXCEPTION 'FAIL [14f partial Docker]: %', v_t; END IF;
    UPDATE core.update_requests SET outcome = 'succeeded' WHERE id = v_id;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', false, 'cli', c_dk, 'cli_tty', c_dkt))->>'text';
    IF position('DNR WD|' || c_dk || ' doctor' IN v_t) = 0 THEN RAISE EXCEPTION 'FAIL [14f done_not_ready]: %', v_t; END IF;
    -- 14g Kanal: im Chat (ohne terminal) steht kein Befehl-Text (core.update.cmd.*), im Terminal (lifeagents doctor,
    -- terminal:true) stehen an derselben Stelle die Befehls-Fassungen; Schritte ohne Befehls-Fassung (retry) bleiben
    UPDATE core.update_requests SET outcome = 'held', changed = false WHERE id = v_id;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'missing', 'X', 'cli', c_dk, 'cli_tty', c_dkt))->>'text';
    IF position('CH ' IN v_t) > 0 OR position('TH ' IN v_t) = 0 THEN RAISE EXCEPTION 'FAIL [14g Chat ohne Befehl]: %', v_t; END IF;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'missing', 'X', 'cli', c_dk, 'cli_tty', c_dkt,
             'terminal', true))->>'text';
    IF position('CH WD|' || c_dkt || ' update' IN v_t) = 0 OR position('TH ' IN v_t) > 0
       THEN RAISE EXCEPTION 'FAIL [14g Terminal mit Befehl]: %', v_t; END IF;
    UPDATE core.update_requests SET outcome = 'partial', changed = true WHERE id = v_id;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'failed', 'Y', 'cli', c_dk, 'cli_tty', c_dkt,
             'terminal', true))->>'text';
    IF position('CD WD|' || c_dk || ' doctor' IN v_t) = 0 OR position('TD ' IN v_t) > 0
       THEN RAISE EXCEPTION 'FAIL [14g Terminal partial]: %', v_t; END IF;
    UPDATE core.update_requests SET outcome = 'succeeded' WHERE id = v_id;
    v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', false, 'cli', c_dk, 'cli_tty', c_dkt,
             'terminal', true))->>'text';
    IF position('CD WD|' || c_dk || ' doctor' IN v_t) = 0 THEN RAISE EXCEPTION 'FAIL [14g Terminal done_not_ready]: %', v_t; END IF;
  END;

  -- ---------- 15) Abbruch-Gruende ohne Sinn fuer eine Wiederholung: eigener Satz, kein Knopf, kein "spaeter" ----------
  -- master_image (Release ohne master-Image), pg_major (Daten in anderer PostgreSQL-Hauptversion) und not_found (zurueckgezogen)
  -- kaemen beim selben Tag wieder.
  FOR v_txt IN SELECT unnest(ARRAY['master_image', 'pg_major', 'not_found']) LOOP
    DELETE FROM core.update_requests;
    INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, stage, reason_code, changed)
    VALUES ('v0.16.0', now(), 'v0.15.0', now(), 'failed', 'preflight', v_txt, false) RETURNING id INTO v_id;
    IF core.fn_update_retry_allowed('v0.16.0') IS NOT FALSE THEN RAISE EXCEPTION 'FAIL [15a % -> kein retry]', v_txt; END IF;
    r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true,
           'help_url', 'https://example.org/hilfe', 'cli', 'docker exec -i la-x-master lifeagents'));
    IF position('core.update.reason.' || v_txt IN r->>'text') = 0 OR position('core.update.reason.unknown' IN r->>'text') > 0
    THEN RAISE EXCEPTION 'FAIL [15b % eigener Satz]: %', v_txt, r->>'text'; END IF;
    IF position('core.update.todo.no_retry' IN r->>'text') = 0 OR position('TL ' IN r->>'text') > 0
       OR position('core.update.todo.retry' IN r->>'text') > 0 THEN RAISE EXCEPTION 'FAIL [15c % Folgezeile]: %', v_txt, r->>'text'; END IF;
    IF position('callback_data' IN r->>'keyboard') > 0 OR position('https://example.org/hilfe#unchanged' IN r->>'keyboard') = 0
    THEN RAISE EXCEPTION 'FAIL [15d % Knoepfe]: %', v_txt, r->'keyboard'; END IF;
  END LOOP;
  -- changed=true heisst: ein frueheres Update ist noch offen, die Daten sind halb umgebaut. Dann nie "nichts geaendert" und
  -- nie "dein Assistent laeuft mit der bisherigen Version weiter", sondern "mittendrin" mit Rueckweg.
  FOR v_txt IN SELECT unnest(ARRAY['master_image', 'pg_major']) LOOP
    UPDATE core.update_requests SET changed = true, reason_code = v_txt WHERE id = v_id;
    r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'backup', '/x.gpg', 'cli', 'docker exec -i la-x-master lifeagents'));
    IF r->>'class' IS DISTINCT FROM 'midway' OR position('core.update.todo.no_retry' IN r->>'text') > 0
       OR position('RB ' IN r->>'text') = 0 OR position('callback_data' IN r->>'keyboard') > 0
    THEN RAISE EXCEPTION 'FAIL [15e % bei offenem Update]: %', v_txt, r; END IF;
    -- 15f ohne Angabe (Runner ohne changed): beide brechen vor jedem Tausch ab, also "nichts geaendert" ohne Rueckweg
    UPDATE core.update_requests SET changed = NULL WHERE id = v_id;
    r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true));
    IF r->>'class' IS DISTINCT FROM 'unchanged' OR position('core.update.todo.no_retry' IN r->>'text') = 0
       OR position('RB ' IN r->>'text') > 0 OR position('callback_data' IN r->>'keyboard') > 0
    THEN RAISE EXCEPTION 'FAIL [15f % ohne Angabe]: %', v_txt, r; END IF;
  END LOOP;
  -- 15g zurueckgezogen, waehrend ein frueheres Update offen ist: Fortsetzen geht nicht mehr, also auf eine neuere Version warten;
  -- der Kopf nennt den Grund, den Rueckweg nur der Chat (im Terminal steht er schon in der Zeile von doctor zum offenen Update)
  UPDATE core.update_requests SET changed = true, reason_code = 'not_found' WHERE id = v_id;
  FOR i IN 0..3 LOOP
    r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', i % 2 = 0, 'terminal', i > 1, 'backup', '/x.gpg', 'to', 'v0.16.0'));
    IF r->>'class' IS DISTINCT FROM (CASE WHEN i % 2 = 0 THEN 'midway' ELSE 'bot_down' END)
       OR position('1. ' || core.fn_ui_text('core.update.todo.open_wait', 'de', '{"to": "v0.16.0"}') IN r->>'text') = 0
       OR (r->>'text') !~ 'core\.update\.reason\.not_found\n\ncore\.update\.todo\.heading'
       OR (position(E'\n2. ' || core.fn_ui_text('core.update.todo.open_rollback', 'de') IN r->>'text') > 0) IS DISTINCT FROM (i < 2)
       OR (r->>'text') ~ '\n3\. |RB |CR ' OR (i > 1 AND (r->>'text') ~ '\n2\. ')
    THEN RAISE EXCEPTION 'FAIL [15g zurueckgezogen bei offenem Update, Fall %]: %', i, r; END IF;
  END LOOP;

  -- ---------- 16) "Laeuft weiter auf ...": Versionsangabe nur mit Release-Tag, nie "?" oder "dev" ----------
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.update.from_note', 'de', ' (V {from})', 'core'),
    ('core.update.held', 'de', 'HELD{running}', 'core'),
    ('core.update.held.running', 'de', '{from_note}.', 'core'),
    ('core.update.held.open', 'de', ' OFFEN', 'core'),
    ('core.update.fail.unchanged', 'de', 'UNCH{from_note}.', 'core'),
    ('core.update.fail.security', 'de', 'SEC{running}', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
  DECLARE
    v_t text; v_case text[];
  BEGIN
    FOREACH v_case SLICE 1 IN ARRAY ARRAY[['held', '', 'HELD'], ['failed', 'net', 'UNCH'], ['failed', 'signature', 'SEC']] LOOP
      DELETE FROM core.update_requests;
      INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, stage, reason_code, changed)
      VALUES ('v0.16.0', now(), 'v0.15.0', now(), v_case[1], 'download', NULLIF(v_case[2], ''), false) RETURNING id INTO v_id;
      v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'missing', 'X'))->>'text';
      IF position(v_case[3] || ' (V v0.15.0).' IN v_t) = 0 THEN RAISE EXCEPTION 'FAIL [16a % mit Version]: %', v_case[3], v_t; END IF;
      UPDATE core.update_requests SET from_version = NULL WHERE id = v_id;
      v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'missing', 'X'))->>'text';
      IF position(v_case[3] || '.' IN v_t) = 0 OR position('?' IN v_t) > 0 THEN RAISE EXCEPTION 'FAIL [16b % ohne Version]: %', v_case[3], v_t; END IF;
      UPDATE core.update_requests SET from_version = 'dev' WHERE id = v_id;
      v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'missing', 'X'))->>'text';
      IF position(v_case[3] || '.' IN v_t) = 0 OR position('dev' IN v_t) > 0 THEN RAISE EXCEPTION 'FAIL [16c % dev]: %', v_case[3], v_t; END IF;
      UPDATE core.update_requests SET from_version = 'v0.15.0-rc.2' WHERE id = v_id;
      v_t := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'missing', 'X'))->>'text';
      IF position(v_case[3] || ' (V v0.15.0-rc.2).' IN v_t) = 0 THEN RAISE EXCEPTION 'FAIL [16d % Vorab-Stand mit Version]: %', v_case[3], v_t; END IF;
    END LOOP;
  END;

  -- ---------- 17) Codes mit Ziffer werden gespeichert; bekannte Codes nennt der Bericht ----------
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v0.16.0', now(), 'v0.15.0') RETURNING id INTO v_id;
  r := core.fn_update_request_finish(jsonb_build_object('id', v_id, 'outcome', 'failed', 'stage', 'zz4step',
         'reason_code', 'zz4step_start', 'changed', true));
  IF (SELECT stage FROM core.update_requests WHERE id = v_id) IS DISTINCT FROM 'zz4step'
     OR (SELECT reason_code FROM core.update_requests WHERE id = v_id) IS DISTINCT FROM 'zz4step_start'
  THEN RAISE EXCEPTION 'FAIL [17a Code mit Ziffer verworfen]: %', (SELECT row_to_json(u) FROM core.update_requests u WHERE id = v_id); END IF;
  UPDATE core.update_requests SET stage = 'schema', reason_code = 'db' WHERE id = v_id;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', true, 'cli', 'docker exec -i la-x-master lifeagents'));
  IF position(core.fn_ui_text('core.update.stage.unknown', 'de') IN r->>'text') > 0
     OR position(core.fn_ui_text('core.update.reason.unknown', 'de') IN r->>'text') > 0
  THEN RAISE EXCEPTION 'FAIL [17b Bericht nennt Schritt/Grund nicht]: %', r->>'text'; END IF;
  -- Die Form bleibt eng: Ziffer vorn, Grossbuchstabe, Leerzeichen -> NULL (finish) bzw. abgelehnt (CHECK)
  DELETE FROM core.update_requests;
  INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v0.16.0', now(), 'v0.15.0') RETURNING id INTO v_id;
  r := core.fn_update_request_finish(jsonb_build_object('id', v_id, 'outcome', 'failed', 'stage', '8n', 'reason_code', 'N8n start'));
  IF (SELECT stage IS NOT NULL OR reason_code IS NOT NULL FROM core.update_requests WHERE id = v_id)
  THEN RAISE EXCEPTION 'FAIL [17c ungueltige Form uebernommen]'; END IF;
  BEGIN
    UPDATE core.update_requests SET stage = 'X-1' WHERE id = v_id;
    RAISE EXCEPTION 'FAIL [17d CHECK nimmt X-1]';
  EXCEPTION WHEN check_violation THEN NULL;
  END;

  -- ---------- 18) Sicherung und Angaben aus dem Auftrag (report_params); Rueckweg nur mit bekannter Sicherung ----------
  -- Ohne eigene Sicherung naehme `lifeagents rollback` die des vorigen Updates.
  FOR v_txt IN SELECT unnest(ARRAY['failed', 'interrupted']) LOOP
    DELETE FROM core.update_requests;
    INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, stage, changed, report_params)
    VALUES ('v0.16.0', now(), 'v0.15.0', now(), v_txt, 'workflows', NULL, '{"backup": "", "log": "/l.log"}') RETURNING id INTO v_id;
    FOR i IN 0..1 LOOP
      r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', i = 0));
      IF position('RB ' IN r->>'text') > 0 THEN RAISE EXCEPTION 'FAIL [18a % ohne Sicherung kein Rueckweg]: %', v_txt, r; END IF;
      r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', i = 0, 'backup', '/b.gpg'));
      IF position('RB ' IN r->>'text') = 0 THEN RAISE EXCEPTION 'FAIL [18b % mit Sicherung]: %', v_txt, r; END IF;
    END LOOP;
  END LOOP;
  -- doctor gibt nur den Auftrag an: Sicherung, Angabe und Protokoll stehen in report_params; eine Angabe im Aufruf gewinnt
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.update.fail.interrupted', 'de', 'INT {backup_note}', 'core'), ('core.update.log', 'de', 'LOG {log}', 'core'),
    ('core.update.backup_note', 'de', 'unter {backup}', 'core'), ('core.update.no_backup', 'de', 'OHNE', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
  UPDATE core.update_requests SET report_params = '{"backup": "/alt.gpg", "log": "/l.log"}' WHERE id = v_id;
  v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'terminal', true))->>'text';
  IF position('INT unter /alt.gpg' IN v_txt) = 0 OR position('LOG /l.log' IN v_txt) = 0 OR position('CR ' IN v_txt) = 0
  THEN RAISE EXCEPTION 'FAIL [18c Felder aus dem Auftrag]: %', v_txt; END IF;
  v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'backup', '/neu.gpg'))->>'text';
  IF position('INT unter /neu.gpg' IN v_txt) = 0 THEN RAISE EXCEPTION 'FAIL [18d Aufruf gewinnt]: %', v_txt; END IF;
  -- 18e wartet auf eine Angabe, waehrend ein frueheres Update offen ist: nie "laeuft weiter wie bisher"
  UPDATE core.ui_texts SET text = 'HELD {missing}{running}' WHERE key = 'core.update.held' AND lang = 'de';
  UPDATE core.update_requests SET outcome = 'held', changed = true, report_params = '{"missing": "Schluessel"}' WHERE id = v_id;
  v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'terminal', true))->>'text';
  IF position('HELD Schluessel OFFEN' IN v_txt) = 0 OR position('(V ' IN v_txt) > 0 THEN RAISE EXCEPTION 'FAIL [18e wartet bei offenem Update]: %', v_txt; END IF;

  -- 18f Sagt der Lauf, dass es keine Sicherung gibt (backup leer): ein eigener Satz, nie ein Pfad. Ohne Angabe ist nichts bekannt: kein Satz.
  UPDATE core.update_requests SET outcome = 'interrupted', changed = NULL, report_params = NULL WHERE id = v_id;
  v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'backup', ''))->>'text';
  IF position('INT OHNE' IN v_txt) = 0 OR position('unter' IN v_txt) > 0 THEN RAISE EXCEPTION 'FAIL [18f ohne Sicherung]: %', v_txt; END IF;
  v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result'))->>'text';
  IF position(E'INT\n' IN v_txt) = 0 OR position('OHNE' IN v_txt) > 0 THEN RAISE EXCEPTION 'FAIL [18f Sicherung unbekannt]: %', v_txt; END IF;
  -- Sicherung da, aber `rollback` kann nicht laufen (can_rb): kein Rueckweg-Schritt, und nie "keine Sicherung"
  v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'backup', '/b.gpg', 'can_rb', FALSE))->>'text';
  IF position('INT unter /b.gpg' IN v_txt) = 0 OR position('RB ' IN v_txt) > 0 THEN RAISE EXCEPTION 'FAIL [18f Rueckweg geht nicht]: %', v_txt; END IF;
  -- 18g Unterschrift ungueltig, waehrend ein frueheres Update offen ist: nie "laeuft weiter wie bisher"
  UPDATE core.update_requests SET outcome = 'failed', reason_code = 'signature', changed = true WHERE id = v_id;
  v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result'))->>'text';
  IF position('SEC OFFEN' IN v_txt) = 0 THEN RAISE EXCEPTION 'FAIL [18g Sicherheit bei offenem Update]: %', v_txt; END IF;
  -- 18h kein Platz: zuerst Platz schaffen, auch mittendrin (Bot laeuft / laeuft nicht)
  FOR i IN 0..1 LOOP
    UPDATE core.update_requests SET reason_code = 'disk' WHERE id = v_id;
    v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', i = 0))->>'text';
    IF position('1. DISKDOCKER' IN v_txt) = 0 OR position('2. ' IN v_txt) = 0 THEN RAISE EXCEPTION 'FAIL [18h Platz, Bot laeuft: %]: %', i = 0, v_txt; END IF;
  END LOOP;

  -- 18i installiert, aber die Daten gehoeren zu einer neueren Version (to): nie "fertig", auch wenn der Bot (noch) nicht antwortet
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.update.done_open', 'de', 'OPEN {tag} {to}', 'core'), ('core.update.open_note', 'de', 'NOTE {to}', 'core'),
    ('core.update.todo.open_wait', 'de', 'WAIT {to}', 'core'), ('core.update.todo.open_rollback', 'de', 'ORB', 'core'),
    ('core.update.partial', 'de', 'PART {failed}', 'core'), ('core.update.todo.help_hint', 'de', 'HINT', 'core'),
    ('core.update.not_ready_note', 'de', 'STUMM', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
  UPDATE core.update_requests SET outcome = 'succeeded', reason_code = NULL, changed = NULL, report_params = '{"to": "v0.17.0"}' WHERE id = v_id;
  FOR i IN 0..1 LOOP
    r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'bot_up', i = 0, 'backup', '/b.gpg', 'help_url', 'https://h.example/u.html'));
    IF r->>'class' IS DISTINCT FROM 'done_open' OR position('OPEN v0.16.0 v0.17.0' IN r->>'text') = 0 OR position('1. WAIT v0.17.0' IN r->>'text') = 0
       OR position('2. ORB' IN r->>'text') = 0 OR position('HINT' IN r->>'text') = 0 OR position('u.html#done-open' IN (r->'keyboard')::text) = 0
       OR (position('OPEN v0.16.0 v0.17.0 STUMM' IN r->>'text') > 0) IS DISTINCT FROM (i = 1)
    THEN RAISE EXCEPTION 'FAIL [18i Bot laeuft: %]: %', i = 0, r; END IF;
  END LOOP;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'backup', '/b.gpg', 'can_rb', FALSE));
  IF position('ORB' IN r->>'text') > 0 OR position('WAIT' IN r->>'text') = 0 THEN RAISE EXCEPTION 'FAIL [18i Rueckweg geht nicht]: %', r; END IF;
  r := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'backup', '', 'help_url', 'https://h.example/u.html'));
  IF position('ORB' IN r->>'text') > 0 OR position('HINT' IN r->>'text') = 0 THEN RAISE EXCEPTION 'FAIL [18j ohne Sicherung kein Rueckweg, aber der Verweis auf die Anleitung]: %', r; END IF;
  -- 18k teilweise eingespielt und ein frueheres Update offen: beides sagen, im Terminal ohne die zwei Schritte (doctor nennt sie selbst)
  UPDATE core.update_requests SET outcome = 'partial', reason_code = 'package', changed = true, report_params = '{"to": "v0.17.0", "failed": "Finanzen", "backup": "/b.gpg"}' WHERE id = v_id;
  v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result'))->>'text';
  IF position('PART Finanzen NOTE v0.17.0' IN v_txt) = 0 OR v_txt !~ '\d\. TD .*\n\d\. WAIT v0\.17\.0\n\d\. ORB' THEN RAISE EXCEPTION 'FAIL [18k teilweise]: %', v_txt; END IF;
  v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result', 'terminal', true))->>'text';
  IF position('NOTE v0.17.0' IN v_txt) = 0 OR position('ORB' IN v_txt) > 0 THEN RAISE EXCEPTION 'FAIL [18l teilweise, Terminal]: %', v_txt; END IF;
  UPDATE core.update_requests SET report_params = '{"to": "", "failed": "Finanzen"}' WHERE id = v_id;
  v_txt := core.fn_update_report(jsonb_build_object('request_id', v_id, 'phase', 'result'))->>'text';
  IF position('NOTE' IN v_txt) > 0 OR position('WAIT' IN v_txt) > 0 THEN RAISE EXCEPTION 'FAIL [18m ohne offenes Update]: %', v_txt; END IF;

  RAISE NOTICE 'test_fn_update_requests: alle Faelle gruen';
END $$;

-- ---------- 19) Hilfe zum letzten Update in `lifeagents doctor`: dieselbe Abfrage-Datei wie dort (_doctor_last_update) ----------
\set cli 'docker exec -i la-x-master lifeagents'
\set cli_tty 'docker exec -it la-x-master lifeagents'
\set backup ''
\set can_rb ''
\set to ''
\set stand ''
DELETE FROM core.update_requests;
INSERT INTO core.update_requests (tag, claimed_at, from_version, finished_at, outcome, stage, changed, report_params) VALUES
    ('v0.15.0', now(), 'v0.14.0', now() - interval '1 day', 'succeeded', NULL, NULL, NULL),
    ('v0.16.0', now(), 'v0.15.0', now(), 'interrupted', NULL, NULL, '{"backup": "/alt.gpg"}');
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_auftrag', :'upd_help', TRUE);
\set backup '/offen''s.gpg'
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_offen', :'upd_help', TRUE);
\set can_rb 'false'
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_kein_weg', :'upd_help', TRUE);
\set can_rb ''
-- 19e ohne offenes Update sagt die installierte Version (stand), ob das Update inzwischen gelungen ist
\set stand 'v0.15.0'
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_noch_alt', :'upd_help', TRUE);
\set stand 'v0.16.0'
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_gelungen', :'upd_help', TRUE);
\set stand 'v0.17.0-rc.1'
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_neuer', :'upd_help', TRUE);
-- 19f teilweise eingespielt: VERSION ist schon das Ziel, die Hilfe bleibt bis zu einer neueren Version
UPDATE core.update_requests SET outcome = 'partial' WHERE tag = 'v0.16.0';
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_teil_neuer', :'upd_help', TRUE);
\set stand 'v0.16.0'
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_teil', :'upd_help', TRUE);
-- 19h die Wiederholung nach partial scheitert: VERSION war schon vorher das Ziel, sagt also auch hier nichts
UPDATE core.update_requests SET outcome = 'failed', from_version = tag WHERE tag = 'v0.16.0';
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_wdh', :'upd_help', TRUE);
\set stand 'v0.17.0'
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_wdh_neuer', :'upd_help', TRUE);
UPDATE core.update_requests SET from_version = 'v0.15.0' WHERE tag = 'v0.16.0';
\set stand ''
-- 19g zurueckgezogen bei offenem Update: das Ziel kommt vom Aufrufer
\set to 'v0.16.0'
UPDATE core.update_requests SET outcome = 'failed', reason_code = 'not_found', changed = TRUE WHERE tag = 'v0.16.0';
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_ziel', :'upd_help', TRUE);
\set to ''
UPDATE core.update_requests SET finished_at = now() - interval '2 days' WHERE tag = 'v0.16.0';
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_danach_gut', :'upd_help', TRUE);
UPDATE core.update_requests SET finished_at = now() - interval '8 days';
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_alt', :'upd_help', TRUE);
DO $$ BEGIN
  IF position('INT unter /alt.gpg' IN current_setting('test.h_auftrag')) = 0
     OR position('CR WD|docker exec -it la-x-master lifeagents rollback' IN current_setting('test.h_auftrag')) = 0
  THEN RAISE EXCEPTION 'FAIL [19a Hilfe aus dem Auftrag]: %', current_setting('test.h_auftrag'); END IF;
  IF position('INT unter /offen''s.gpg' IN current_setting('test.h_offen')) = 0
  THEN RAISE EXCEPTION 'FAIL [19b Sicherung des offenen Updates geht vor]: %', current_setting('test.h_offen'); END IF;
  IF position('CR ' IN current_setting('test.h_offen')) = 0 OR position('CR ' IN current_setting('test.h_kein_weg')) > 0
     OR position('INT unter /offen''s.gpg' IN current_setting('test.h_kein_weg')) = 0
  THEN RAISE EXCEPTION 'FAIL [19d Rueckweg geht nicht]: %', current_setting('test.h_kein_weg'); END IF;
  IF position('INT ' IN current_setting('test.h_noch_alt')) = 0 OR current_setting('test.h_gelungen') || current_setting('test.h_neuer') <> ''
  THEN RAISE EXCEPTION 'FAIL [19e inzwischen gelungen -> nichts]: % / % / %', current_setting('test.h_noch_alt'), current_setting('test.h_gelungen'), current_setting('test.h_neuer'); END IF;
  IF position('PART ' IN current_setting('test.h_teil')) = 0 OR current_setting('test.h_teil_neuer') <> ''
  THEN RAISE EXCEPTION 'FAIL [19f teilweise]: % / %', current_setting('test.h_teil'), current_setting('test.h_teil_neuer'); END IF;
  IF current_setting('test.h_wdh') = '' OR current_setting('test.h_wdh_neuer') <> ''
  THEN RAISE EXCEPTION 'FAIL [19h Wiederholung nach partial gescheitert]: % / %', current_setting('test.h_wdh'), current_setting('test.h_wdh_neuer'); END IF;
  IF position('WAIT v0.16.0' IN current_setting('test.h_ziel')) = 0 OR position('CR ' IN current_setting('test.h_ziel')) > 0
  THEN RAISE EXCEPTION 'FAIL [19g Ziel des offenen Updates]: %', current_setting('test.h_ziel'); END IF;
  IF current_setting('test.h_danach_gut') || current_setting('test.h_alt') <> ''
  THEN RAISE EXCEPTION 'FAIL [19c danach gelungen oder zu alt -> nichts]: % / %', current_setting('test.h_danach_gut'), current_setting('test.h_alt'); END IF;
END $$;

-- ---------- 20) Rueckweg: Die Sicherung traegt den Auftrag offen in sich, uebernommen oder noch nicht. Danach meldet ihn niemand, und kein Lauf
-- uebernimmt ihn. Dieselbe Anweisung wie in provisioning/lib/rollback.sh (_rb_data); beim Aendern beide anfassen. ----------
DELETE FROM core.update_requests;
INSERT INTO core.update_requests (tag, claimed_at, from_version) VALUES ('v0.16.0', now(), 'v0.15.0');
UPDATE core.update_requests SET claimed_at = coalesce(claimed_at, now()), finished_at = now(), outcome = 'superseded' WHERE finished_at IS NULL;
INSERT INTO core.update_requests (tag) VALUES ('v0.16.0');
UPDATE core.update_requests SET claimed_at = coalesce(claimed_at, now()), finished_at = now(), outcome = 'superseded' WHERE finished_at IS NULL;
\set stand 'v0.15.0'
\ir ../../../provisioning/lib/update_last_failed.sql
SELECT set_config('test.h_zurueck', :'upd_help', TRUE);
DO $$
DECLARE r jsonb;
BEGIN
  r := core.fn_update_request_claim('{"installed":"v0.15.0","report":true}');
  IF r <> '{"recovered":[],"claimed":null}'::jsonb THEN RAISE EXCEPTION 'FAIL [20a nach dem Rueckweg offen]: %', r; END IF;
  r := core.fn_update_report_due('{}');
  IF r <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [20b Meldung faellig]: %', r; END IF;
  IF current_setting('test.h_zurueck') <> '' THEN RAISE EXCEPTION 'FAIL [20c doctor raet zum Fortsetzen]: %', current_setting('test.h_zurueck'); END IF;
  IF (SELECT count(*) FROM core.update_requests WHERE outcome = 'superseded') <> 2 THEN RAISE EXCEPTION 'FAIL [20d beide geschlossen]'; END IF;
END $$;

-- ---------- 21) Zwischenschritt: Ein Auftrag wird geparkt, fuer dasselbe Ziel wieder geoeffnet und am Ende aufgegeben, immer unter derselben
-- Nummer. Dieselben Anweisungen wie in provisioning/lib/update_step.sh; beim Aendern beide anfassen. ----------
DELETE FROM core.update_requests;
INSERT INTO core.update_requests (tag) VALUES ('v0.17.0');
DO $$
DECLARE r jsonb; v_id bigint; v_got bigint; v_row core.update_requests%ROWTYPE; i int;
BEGIN
  r := core.fn_update_request_claim('{"installed":"v0.15.0","report":true}');
  v_id := (r#>>'{claimed,id}')::bigint;
  -- Beim ersten Mal ist er uebernommen, beim zweiten nicht (der Wechsel kam nie an); ohne coalesce braeche dort update_requests_finish_claimed.
  FOR i IN 1..2 LOOP
    v_got := NULL;
    UPDATE core.update_requests SET claimed_at = coalesce(claimed_at, now()), finished_at = now(), outcome = 'superseded', report_state = NULL
     WHERE id = v_id AND finished_at IS NULL RETURNING id INTO v_got;
    IF v_got IS DISTINCT FROM v_id THEN RAISE EXCEPTION 'FAIL [21a parken, Runde %]: %', i, v_got; END IF;
    v_got := NULL;
    UPDATE core.update_requests SET claimed_at = coalesce(claimed_at, now()), finished_at = now(), outcome = 'superseded', report_state = NULL
     WHERE id = v_id AND finished_at IS NULL RETURNING id INTO v_got;
    IF v_got IS NOT NULL THEN RAISE EXCEPTION 'FAIL [21b schon zu, trotzdem getroffen, Runde %]', i; END IF;
    r := core.fn_update_request_finish(jsonb_build_object('id', v_id, 'outcome', 'failed', 'report', '{}'::jsonb));
    IF r IS DISTINCT FROM '{"ok":false,"reason":"not_open"}'::jsonb THEN RAISE EXCEPTION 'FAIL [21c Abschluss des alten Runners nach dem Parken]: %', r; END IF;
    r := core.fn_update_request_claim('{"installed":"v0.15.0","report":true}');
    IF r <> '{"recovered":[],"claimed":null}'::jsonb OR core.fn_update_report_due('{}') <> '[]'::jsonb THEN RAISE EXCEPTION 'FAIL [21d geparkt ist nicht still]: %', r; END IF;

    v_got := NULL;
    UPDATE core.update_requests SET claimed_at = NULL, finished_at = NULL, outcome = NULL, report_state = NULL, report_params = NULL
     WHERE id = v_id AND (finished_at IS NULL OR outcome IN ('superseded', 'interrupted'))
       AND NOT EXISTS (SELECT 1 FROM core.update_requests o WHERE o.finished_at IS NULL AND o.id <> v_id) RETURNING id INTO v_got;
    IF v_got IS DISTINCT FROM v_id THEN RAISE EXCEPTION 'FAIL [21e oeffnen, Runde %]: %', i, v_got; END IF;
  END LOOP;

  v_got := NULL;
  INSERT INTO core.update_requests (tag) VALUES ('v0.17.0') ON CONFLICT DO NOTHING RETURNING id INTO v_got;
  IF v_got IS NOT NULL OR (SELECT count(*) FROM core.update_requests) <> 1 THEN RAISE EXCEPTION 'FAIL [21f zweiter offener Auftrag angelegt]'; END IF;
  BEGIN
    INSERT INTO core.update_requests (tag) VALUES ('v0.18.0');
    RAISE EXCEPTION 'FAIL [21g zwei offene Auftraege]';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;

  r := core.fn_update_request_claim('{"installed":"v0.16.0","report":true}');
  IF r IS DISTINCT FROM jsonb_build_object('recovered', '[]'::jsonb, 'claimed', jsonb_build_object('id', v_id, 'tag', 'v0.17.0', 'kind', 'update', 'from_version', 'v0.16.0'))
  THEN RAISE EXCEPTION 'FAIL [21h uebernehmen mit derselben Nummer]: %', r; END IF;
  r := core.fn_update_request_finish(jsonb_build_object('id', v_id, 'outcome', 'failed', 'stage', 'preflight', 'reason_code', 'unknown', 'changed', false,
         'detail', 'docker exec -it la-x-master lifeagents update --version v0.16.0', 'report', '{}'::jsonb));
  IF (r->>'ok')::boolean IS NOT TRUE THEN RAISE EXCEPTION 'FAIL [21i aufgeben]: %', r; END IF;
  SELECT * INTO v_row FROM core.update_requests WHERE id = v_id;
  IF v_row.outcome IS DISTINCT FROM 'failed' OR v_row.report_state IS DISTINCT FROM 'due' OR position('update --version v0.16.0' IN v_row.detail) = 0
  THEN RAISE EXCEPTION 'FAIL [21j aufgegeben, aber stumm]: %', to_jsonb(v_row); END IF;
  -- Nur die eigene Meldung zaehlt als berichtet: '.' ist in LIKE kein Platzhalter, und v0.16.0 trifft v0.16.01 nicht.
  FOR i IN 1..3 LOOP
    UPDATE core.update_requests SET detail = (ARRAY['Der Zwischenschritt auf v0.16.0 ging nicht von selbst (disk).', 'Der Zwischenschritt auf v0.16.01 ging nicht von selbst.', 'Laden fehlgeschlagen'])[i] WHERE id = v_id;
    IF (SELECT count(*) FROM core.update_requests WHERE id = v_id AND outcome = 'failed' AND report_state IN ('due', 'sent') AND detail LIKE 'Der Zwischenschritt auf v0.16.0 %')
       IS DISTINCT FROM (CASE i WHEN 1 THEN 1 ELSE 0 END) THEN RAISE EXCEPTION 'FAIL [21m berichtet, Fall %]', i; END IF;
  END LOOP;
  -- Was der Minuten-Lauf der alten Version als unterbrochen schloss, geht auch wieder auf, neben einem anderen offenen Auftrag nicht.
  UPDATE core.update_requests SET outcome = 'interrupted', report_state = NULL WHERE id = v_id;
  FOR i IN 1..2 LOOP
    IF i = 1 THEN INSERT INTO core.update_requests (tag) VALUES ('v0.18.0'); ELSE DELETE FROM core.update_requests WHERE tag = 'v0.18.0'; END IF;
    v_got := NULL;
    UPDATE core.update_requests SET claimed_at = now(), finished_at = NULL, outcome = NULL, report_state = NULL, report_params = NULL
     WHERE id = v_id AND (finished_at IS NULL OR outcome IN ('superseded', 'interrupted'))
       AND NOT EXISTS (SELECT 1 FROM core.update_requests o WHERE o.finished_at IS NULL AND o.id <> v_id) RETURNING id INTO v_got;
    IF v_got IS DISTINCT FROM (CASE i WHEN 2 THEN v_id END) THEN RAISE EXCEPTION 'FAIL [21l oeffnen nach unterbrochen, Runde %]: %', i, v_got; END IF;
  END LOOP;
  UPDATE core.update_requests SET finished_at = now(), outcome = 'failed' WHERE id = v_id;
  -- Aus dem Terminal gestartet gibt es noch keinen Auftrag: Dieselbe Anweisung legt ihn an, sobald keiner mehr offen ist.
  -- Runde 1 legt an, Runde 2 findet den offenen, Runde 3 laesst dem Auftrag fuer eine andere Version den Vortritt.
  FOR i IN 1..3 LOOP
    IF i = 3 THEN UPDATE core.update_requests SET tag = 'v0.18.0' WHERE finished_at IS NULL; END IF;
    v_id := v_got; v_got := NULL;
    INSERT INTO core.update_requests (tag) VALUES ('v0.17.0') ON CONFLICT DO NOTHING;
    UPDATE core.update_requests SET claimed_at = NULL WHERE finished_at IS NULL AND tag = 'v0.17.0' RETURNING id INTO v_got;
    IF (CASE i WHEN 1 THEN v_got IS NULL WHEN 2 THEN v_got IS DISTINCT FROM v_id ELSE v_got IS NOT NULL END) THEN RAISE EXCEPTION 'FAIL [21n anlegen oder finden, Runde %]: % / %', i, v_id, v_got; END IF;
  END LOOP;
  UPDATE core.update_requests SET tag = 'v0.17.0' WHERE finished_at IS NULL RETURNING id INTO v_got;
  r := core.fn_update_request_claim('{"installed":"v0.15.0","report":true}');
  IF v_got IS NULL OR (r#>>'{claimed,id}')::bigint IS DISTINCT FROM v_got THEN RAISE EXCEPTION 'FAIL [21k Auftrag eines Terminal-Laufs]: %', r; END IF;
  -- Neuer Wunsch oder Auftrag aus der Sicherung (_step_restored): eben getippt, dann aelter als die Datenbank.
  FOR i IN 1..2 LOOP
    IF i = 2 THEN UPDATE core.update_requests SET requested_at = '2020-01-01' WHERE id = v_got; END IF;
    IF (SELECT count(*) FROM core.update_requests WHERE id = v_got AND requested_at > (SELECT (pg_stat_file('base/' || oid || '/PG_VERSION')).modification
          FROM pg_database WHERE datname = current_database())) IS DISTINCT FROM (2 - i)::bigint
      THEN RAISE EXCEPTION 'FAIL [21o Alter des Auftrags, Runde %]', i; END IF;
  END LOOP;
END $$;

ROLLBACK;
