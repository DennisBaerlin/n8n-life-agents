-- tests/db/core/test_fn_hitl_texts.sql
-- core.fn_hitl_texts({summary, chat_id}): die Text-Buendel des HITL-Gates je moeglichem Empfaenger.
--   * owner: Sprache des Owners, t = Gate-Chrome-Keys + alle Keys des strukturierten Summary
--     (title, note, lines[].label, Enum-Keys <enum>.<wert> lower/normalisiert)
--   * member: nur fuer eine numerische chat_id, die zu einem Nicht-Owner aufloest (Sprache + Name)
--   * liefert nie eine chat_id (Texte entscheiden nie ueber Empfaenger)
--   * kaputtes/String-Summary wirft nicht (Chrome-Keys bleiben, Summary-Keys entfallen)
--   * languages = Code -> Eigenname (fuer kind=language)
BEGIN;

DO $$
DECLARE
  r JSONB;
  s JSONB := jsonb_build_object(
      'title', 'core.test_title',
      'note',  'core.test_note',
      'lines', jsonb_build_array(
         jsonb_build_object('label','core.test_amount','kind','money','value','12.5','currency','EUR'),
         jsonb_build_object('label','core.test_dir','kind','enum','enum','core.test_enum_dir','value','Out-Flow'),
         jsonb_build_object('label','core.test_lang','kind','language','value','ko')));
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'hitl_texts fixture', NULL, 'lazy', E'## fam',
          jsonb_build_object('managed_by','agent',
            'facts', jsonb_build_object('persons', jsonb_build_array(
              jsonb_build_object('person_id','powner','first_name','Owner','last_name','P','role','owner',
                                 'birth_date','1980-01-01','language','de','telegram_user_id',111),
              jsonb_build_object('person_id','nora','first_name','Nora','last_name','Beispiel','role','partner',
                                 'birth_date','1985-01-01','language','en','telegram_user_id',222)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata, content = EXCLUDED.content;

  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.test_title', 'de', 'Titel', 'core'), ('core.test_title', 'en', 'Title-en', 'core'),
    ('core.test_enum_dir.out_flow', 'de', 'Ausgabe', 'core'),
    ('core.hitl.btn_create', 'de', 'Bestaetigen-DE', 'core'), ('core.hitl.btn_create', 'en', 'Confirm-EN', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;

  -- ---------- Mitglied (en) ----------
  r := core.fn_hitl_texts(jsonb_build_object('summary', s, 'chat_id', '222'));
  IF r->'owner'->>'lang' IS DISTINCT FROM 'de' OR r->'owner'->>'locale' IS DISTINCT FROM 'de-DE' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Owner-Sprache: %]', r->'owner'; END IF;
  IF r->'member'->>'lang' IS DISTINCT FROM 'en' OR r->'member'->>'locale' IS DISTINCT FROM 'en-GB'
     OR r->'member'->>'name' IS DISTINCT FROM 'Nora Beispiel' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Member-Buendel: %]', r->'member'; END IF;
  IF r->'owner'->'t'->>'core.test_title' IS DISTINCT FROM 'Titel'
     OR r->'member'->'t'->>'core.test_title' IS DISTINCT FROM 'Title-en' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Titel je Sprache: %]', r; END IF;
  IF r->'owner'->'t'->>'core.hitl.btn_create' IS DISTINCT FROM 'Bestaetigen-DE'
     OR r->'member'->'t'->>'core.hitl.btn_create' IS DISTINCT FROM 'Confirm-EN' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Chrome-Key fehlt: %]', r; END IF;
  -- eigener Knopf-Text (New-HitlSummary -ApproveKeyExpr): summary.approve_key kommt ins Buendel
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.test_approve', 'de', 'Risiko-DE', 'core'), ('core.test_approve_done', 'de', 'Risiko-Ja-DE', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  IF core.fn_hitl_texts(jsonb_build_object('summary', s || '{"approve_key":"core.test_approve"}'::jsonb, 'chat_id', '111'))
       ->'owner'->'t'->>'core.test_approve' IS DISTINCT FROM 'Risiko-DE' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [approve_key fehlt im Buendel]'; END IF;
  IF core.fn_hitl_texts(jsonb_build_object('summary', s || '{"approve_key":"core.test_approve"}'::jsonb, 'chat_id', '111'))
       ->'owner'->'t'->>'core.test_approve_done' IS DISTINCT FROM 'Risiko-Ja-DE' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Vergangenheitsform des eigenen Knopfs fehlt]'; END IF;
  -- eigener Satz (btn_x -> caption_x) und eigener zweiter Knopf (keep_key) samt Vergangenheitsform
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.test.caption_go', 'de', 'Satz-DE', 'core'), ('core.test_keep', 'de', 'Offen-DE', 'core'), ('core.test_keep_done', 'de', 'Offen-Ja-DE', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  IF (SELECT t->>'core.test.caption_go' || '|' || (t->>'core.test_keep') || '|' || (t->>'core.test_keep_done')
        FROM (SELECT core.fn_hitl_texts(jsonb_build_object('summary', s || '{"approve_key":"core.test.btn_go","keep_key":"core.test_keep"}'::jsonb, 'chat_id', '111'))->'owner'->'t' AS t) q)
     IS DISTINCT FROM 'Satz-DE|Offen-DE|Offen-Ja-DE' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [eigener Satz oder zweiter Knopf fehlt im Buendel]'; END IF;
  IF (r->>'today')::date IS DISTINCT FROM core.fn_today() THEN RAISE EXCEPTION 'FAIL hitl_texts [Stand: %]', r->>'today'; END IF;
  IF r->'owner'->'t'->>'core.test_enum_dir.out_flow' IS DISTINCT FROM 'Ausgabe' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Enum-Key nicht normalisiert: %]', r->'owner'->'t'; END IF;
  IF NOT (r->'owner'->'t' ? 'core.test_note') OR NOT (r->'owner'->'t' ? 'core.test_amount')
     OR NOT (r->'owner'->'t' ? 'core.hitl.caption_create') OR NOT (r->'owner'->'t' ? 'core.hitl.part')
     -- Zeile der Zweitfreigabe und Ausgang je Art: fehlt einer, zeigt die Karte den rohen Key
     OR NOT (r->'owner'->'t' ? 'core.hitl.caption_request') OR NOT (r->'owner'->'t' ? 'core.hitl.out_decline_end') THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Note/Label/Hint/Teil-Key fehlt im Buendel: %]', r->'owner'->'t'; END IF;
  IF r->'languages'->>'ko' IS DISTINCT FROM '한국어' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [languages-Map: %]', r->'languages'; END IF;
  IF r::text ~ '222' OR r::text ~ '111' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Ergebnis enthaelt eine chat_id: %]', r; END IF;

  -- ---------- Owner / Test-Sentinel / Unbekannt -> kein member ----------
  r := core.fn_hitl_texts(jsonb_build_object('summary', s, 'chat_id', '111'));
  IF jsonb_typeof(r->'member') IS DISTINCT FROM 'null' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Owner bekommt member-Buendel: %]', r; END IF;
  r := core.fn_hitl_texts(jsonb_build_object('summary', s, 'chat_id', 'test_e2e'));
  IF jsonb_typeof(r->'member') IS DISTINCT FROM 'null' OR r->'owner'->>'lang' IS DISTINCT FROM 'de' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Sentinel: %]', r; END IF;
  r := core.fn_hitl_texts(jsonb_build_object('summary', s, 'chat_id', '999'));
  IF jsonb_typeof(r->'member') IS DISTINCT FROM 'null' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Unbekannter als member: %]', r; END IF;

  -- ---------- String-/kaputtes Summary wirft nicht ----------
  r := core.fn_hitl_texts(jsonb_build_object('summary', 'plain text summary', 'chat_id', '111'));
  IF NOT (r->'owner'->'t' ? 'core.hitl.btn_create') THEN
    RAISE EXCEPTION 'FAIL hitl_texts [String-Summary: %]', r; END IF;
  r := core.fn_hitl_texts(jsonb_build_object('summary', jsonb_build_object('lines', 'kaputt'), 'chat_id', '111'));
  IF NOT (r->'owner'->'t' ? 'core.hitl.btn_create') THEN
    RAISE EXCEPTION 'FAIL hitl_texts [kaputtes Summary: %]', r; END IF;
  r := core.fn_hitl_texts(NULL);
  IF r->'owner'->>'lang' IS DISTINCT FROM 'de' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [NULL-Payload: %]', r; END IF;

  -- ---------- {owner} in den Karten-Texten: der Weg des Gates (Rolle core_ro) ----------
  -- 'Compose messages' fuellt nur eigene Parameter; ein roher {owner} staende als Luecke auf der Karte. Darum muss das
  -- Buendel selbst den Vornamen tragen, ohne Haushaltsdaten den Ersatztext. Die Test-DB traegt keinen Katalog: die Zeilen
  -- hier haben die Form der Katalog-Texte (den Wortlaut prueft tests/cards/hitl_compose.test.mjs am echten Katalog).
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.hitl.caption_member', 'de', 'Ja von {owner}, dann {verb}.', 'core'),
    ('core.hitl.caption_member.fallback', 'de', 'Ja vom Haushalt, dann {verb}.', 'core'),
    ('core.hitl.out_member_sent', 'de', 'An {owner} geschickt', 'core'),
    ('core.hitl.out_member_sent.fallback', 'de', 'An den Haushalt geschickt', 'core'),
    ('core.hitl.caption_member', 'en', 'Yes from {owner}, then {verb}.', 'core'),
    ('core.hitl.caption_member.fallback', 'en', 'Yes from the household, then {verb}.', 'core'),
    ('core.hitl.out_member_sent', 'en', 'Sent to {owner}', 'core'),
    ('core.hitl.out_member_sent.fallback', 'en', 'Sent to the household', 'core')
  ON CONFLICT (key, lang) DO UPDATE SET text = EXCLUDED.text;
  SET LOCAL ROLE core_ro;
  r := core.fn_hitl_texts(jsonb_build_object('summary', s, 'chat_id', '222'));
  RESET ROLE;
  IF r->'owner'->'t'->>'core.hitl.caption_member' IS DISTINCT FROM 'Ja von Owner, dann {verb}.'
     OR r->'owner'->'t'->>'core.hitl.out_member_sent' IS DISTINCT FROM 'An Owner geschickt' THEN
    RAISE EXCEPTION 'FAIL hitl_texts [Vorname nicht in den Karten-Texten: %]', r->'owner'->'t'->>'core.hitl.caption_member'; END IF;
  DELETE FROM agent.core_contexts WHERE name = 'family';
  SET LOCAL ROLE core_ro;
  r := core.fn_hitl_texts(jsonb_build_object('summary', s, 'chat_id', '222'));
  RESET ROLE;
  -- ohne Haushaltsdaten gilt die Standardsprache; der Ersatztext kommt in ihr
  IF r->'owner'->'t'->>'core.hitl.caption_member' IS DISTINCT FROM
        (CASE r->'owner'->>'lang' WHEN 'de' THEN 'Ja vom Haushalt, dann {verb}.' ELSE 'Yes from the household, then {verb}.' END)
     OR r->'owner'->'t'->>'core.hitl.out_member_sent' IS DISTINCT FROM
        (CASE r->'owner'->>'lang' WHEN 'de' THEN 'An den Haushalt geschickt' ELSE 'Sent to the household' END) THEN
    RAISE EXCEPTION 'FAIL hitl_texts [kein Ersatztext ohne Haushaltsdaten: %]', r->'owner'->'t'->>'core.hitl.caption_member'; END IF;

  RAISE NOTICE 'PASS fn_hitl_texts [Owner/Member-Sprache, Keys, Enum-Normalisierung, keine chat_id, robust]';
END $$;

ROLLBACK;
