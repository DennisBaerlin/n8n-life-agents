-- tests/db/core/test_fn_tap_line.sql — core.fn_tap_line: Auswahl-Zeile (Vergangenheitsform) zum getippten Knopftext.
--   Genauer Treffer -> <key>_done derselben Sprache; Text mit Platzhaltern -> Werte aus dem Knopftext uebernommen;
--   Knopftext ohne Katalog-Eintrag -> core.tap.chosen ("Gewählt: {label}") in der Sprache des Tippenden; leer -> NULL.
BEGIN;
DO $$
DECLARE r jsonb;
BEGIN
  INSERT INTO core.ui_texts (key, lang, text, package)
  SELECT t.k, l.code, t.v, 'core' FROM core.ui_languages l, (VALUES
    ('core.zz_tap.btn_go', 'ZZ Los'), ('core.zz_tap.btn_go_done', 'ZZ Gestartet'),
    ('core.zz_tap.btn_bank', 'ZZ Bei {bank} erledigt'), ('core.zz_tap.btn_bank_done', 'ZZ Erledigt bei {bank}'),
    ('core.zz_tap.no_button', 'ZZ Kein Knopf'),
    ('core.tap.chosen', 'Gewählt: {label}')) AS t(k, v)
  ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;

  r := core.fn_tap_line('{"label":"ZZ Los","chat_id":""}');
  IF r->>'line' IS DISTINCT FROM 'ZZ Gestartet' THEN RAISE EXCEPTION 'FAIL [genauer Treffer -> _done]: %', r; END IF;

  r := core.fn_tap_line('{"label":"ZZ Bei Beispielbank & Co erledigt","chat_id":""}');
  IF r->>'line' IS DISTINCT FROM 'ZZ Erledigt bei Beispielbank & Co' THEN RAISE EXCEPTION 'FAIL [Platzhalter uebernommen]: %', r; END IF;

  -- ein Katalog-Text ohne _done-Geschwister ist kein Knopf -> Ersatz-Zeile
  r := core.fn_tap_line('{"label":"ZZ Kein Knopf","chat_id":""}');
  IF r->>'line' IS DISTINCT FROM 'Gewählt: ZZ Kein Knopf' THEN RAISE EXCEPTION 'FAIL [ohne _done -> Gewählt]: %', r; END IF;

  r := core.fn_tap_line('{"label":"🐷","chat_id":"abc"}');
  IF r->>'line' IS DISTINCT FROM 'Gewählt: 🐷' THEN RAISE EXCEPTION 'FAIL [dynamischer Text -> Gewählt]: %', r; END IF;

  r := core.fn_tap_line('{"label":"  ","chat_id":""}');
  IF r ? 'line' AND r->>'line' IS NOT NULL THEN RAISE EXCEPTION 'FAIL [leer -> keine Zeile]: %', r; END IF;

  -- Regex-Zeichen im Katalog-Text duerfen den Platzhalter-Vergleich nicht brechen
  INSERT INTO core.ui_texts (key, lang, text, package)
  SELECT 'core.zz_tap.btn_rx', l.code, 'ZZ (Teil {n}) + ?', 'core' FROM core.ui_languages l
  UNION ALL SELECT 'core.zz_tap.btn_rx_done', l.code, 'ZZ Teil {n} fertig', 'core' FROM core.ui_languages l
  ON CONFLICT (key, lang) DO UPDATE SET text = excluded.text;
  r := core.fn_tap_line('{"label":"ZZ (Teil 2) + ?","chat_id":""}');
  IF r->>'line' IS DISTINCT FROM 'ZZ Teil 2 fertig' THEN RAISE EXCEPTION 'FAIL [Regex-Zeichen im Knopftext]: %', r; END IF;
END $$;
ROLLBACK;
