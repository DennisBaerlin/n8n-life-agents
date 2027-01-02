-- tests/db/core/test_ui_texts.sql
-- Textkatalog fester Nutzertexte (core.ui_languages + core.ui_texts) und die Lookup-fns:
--   * Sprachliste: core:V027 legt de/en/ko an (Manifest-Upsert ueberschreibt Name/Locale/Reihenfolge)
--   * Constraints: Code-Form, Key-Form, Key-Prefix == package, leerer Text, unbekannte Sprache (FK)
--   * core.fn_ui_text: Treffer, Fallback lang -> en -> Key selbst, {platzhalter}-Ersetzung
--   * core.fn_ui_texts: Bundle (Key -> Text) mit derselben Fallback-Kette
-- Fixture-Keys (core.test_*), keine Echt-Wortlaute. BEGIN...ROLLBACK -> kein Residual-State.
BEGIN;

DO $$
DECLARE
  r JSONB;
  t TEXT;
BEGIN
  -- ---------- Sprachliste aus V027 ----------
  IF (SELECT count(*) FROM core.ui_languages WHERE code IN ('de','en','ko')) <> 3 THEN
    RAISE EXCEPTION 'FAIL ui_texts [de/en/ko fehlen in core.ui_languages]'; END IF;
  IF (SELECT locale FROM core.ui_languages WHERE code = 'ko') IS DISTINCT FROM 'ko-KR' THEN
    RAISE EXCEPTION 'FAIL ui_texts [ko ohne Locale ko-KR]'; END IF;

  -- ---------- Constraints ----------
  BEGIN
    INSERT INTO core.ui_languages (code, name, locale, ord) VALUES ('DEU', 'x', 'x', 9);
    RAISE EXCEPTION 'FAIL ui_texts [3-Buchstaben-Code akzeptiert]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('finance.test_x', 'de', 'x', 'core');
    RAISE EXCEPTION 'FAIL ui_texts [Key-Prefix <> package akzeptiert]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core', 'de', 'x', 'core');
    RAISE EXCEPTION 'FAIL ui_texts [Key ohne Bereich akzeptiert]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.test_empty', 'de', '', 'core');
    RAISE EXCEPTION 'FAIL ui_texts [leerer Text akzeptiert]';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.test_fk', 'xx', 'x', 'core');
    RAISE EXCEPTION 'FAIL ui_texts [unbekannte Sprache akzeptiert]';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;

  -- ---------- Fixture ----------
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.test_greet', 'de', 'Hallo {name}, {name}!', 'core'),
    ('core.test_greet', 'en', 'Hello {name}', 'core'),
    ('core.test_greet', 'ko', '{name} 님 안녕하세요', 'core'),
    ('core.test_only_en', 'en', 'english only', 'core');

  -- ---------- fn_ui_text ----------
  t := core.fn_ui_text('core.test_greet', 'ko', '{"name":"Nora"}');
  IF t IS DISTINCT FROM 'Nora 님 안녕하세요' THEN
    RAISE EXCEPTION 'FAIL ui_texts [ko-Treffer/Platzhalter: %]', t; END IF;
  t := core.fn_ui_text('core.test_greet', 'de', '{"name":"Nora"}');
  IF t IS DISTINCT FROM 'Hallo Nora, Nora!' THEN
    RAISE EXCEPTION 'FAIL ui_texts [Platzhalter nicht ueberall ersetzt: %]', t; END IF;
  t := core.fn_ui_text('core.test_only_en', 'ko');
  IF t IS DISTINCT FROM 'english only' THEN
    RAISE EXCEPTION 'FAIL ui_texts [Fallback auf en fehlt: %]', t; END IF;
  t := core.fn_ui_text('core.test_missing', 'de');
  IF t IS DISTINCT FROM 'core.test_missing' THEN
    RAISE EXCEPTION 'FAIL ui_texts [fehlender Key nicht als Key zurueck: %]', t; END IF;
  t := core.fn_ui_text('core.test_greet', NULL, '{"name":"X"}');
  IF t IS DISTINCT FROM 'Hello X' THEN
    RAISE EXCEPTION 'FAIL ui_texts [lang NULL faellt nicht auf en: %]', t; END IF;
  -- ein Wert, der selbst wie ein Platzhalter aussieht, wird nicht erneut ersetzt (ein Durchlauf, wie der JS-Renderer)
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES ('core.test_two', 'de', '{name}={language}', 'core');
  t := core.fn_ui_text('core.test_two', 'de', '{"name":"{language}","language":"한국어"}');
  IF t IS DISTINCT FROM '{language}=한국어' THEN
    RAISE EXCEPTION 'FAIL ui_texts [Platzhalter im Wert erneut ersetzt: %]', t; END IF;
  t := core.fn_ui_text('core.test_two', 'de', '{"language":"x"}');
  IF t IS DISTINCT FROM '{name}=x' THEN
    RAISE EXCEPTION 'FAIL ui_texts [fehlender Parameter muss als {name} stehen bleiben: %]', t; END IF;

  -- typisierte Werte (core.fn_ui_money/_date/_num/_tpl) rendert die fn selbst in der Sprache; Strings bleiben unveraendert
  UPDATE core.ui_languages SET date_pattern = 'DD.MM.YYYY' WHERE code = 'de';
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.test_typed', 'de', '{amount} ab {date} ({inner}) {plain}', 'core'),
    ('core.test_typed', 'en', '{amount} from {date} ({inner}) {plain}', 'core'),
    ('core.test_inner', 'de', 'innen {name}', 'core');
  t := core.fn_ui_text('core.test_typed', 'de', jsonb_build_object('amount', core.fn_ui_money(1234.5, 'EUR'),
         'date', core.fn_ui_date('2026-12-03'::date), 'inner', core.fn_ui_tpl('core.test_inner', '{"name":"Nora"}'),
         'plain', 'x'));
  IF t IS DISTINCT FROM '1.234,50 € ab 03.12.2026 (innen Nora) x' THEN
    RAISE EXCEPTION 'FAIL ui_texts [typisierte Werte de: %]', t; END IF;
  -- trim: volle Betraege ohne leere Nachkommastellen, „,000“ und Cent bleiben
  SELECT string_agg(replace(core.fn_ui_text('{v}', x.l, jsonb_build_object('v', core.fn_ui_money(x.n, 'EUR') || '{"trim": true}'::jsonb)), chr(160), ' '), '|' ORDER BY x.o) INTO t
    FROM (VALUES (1, 50, 'de'), (2, 100000, 'de'), (3, 12.5, 'de'), (4, 50, 'en'), (5, 100000, 'en'), (6, 1000.01, 'en')) x(o, n, l);
  IF t IS DISTINCT FROM '50 €|100.000 €|12,50 €|€50|€100,000|€1,000.01' THEN RAISE EXCEPTION 'FAIL [trim]: %', t; END IF;
  t := core.fn_ui_text('core.test_typed', 'en', jsonb_build_object('amount', core.fn_ui_money(-20, 'EUR'),
         'date', core.fn_ui_date(NULL), 'inner', core.fn_ui_num(3), 'plain', core.fn_ui_money(5, 'USD', true)));
  IF t IS DISTINCT FROM '-€20.00 from — (3) +USD 5.00' THEN
    RAISE EXCEPTION 'FAIL ui_texts [typisierte Werte en, NULL-Datum, Zahl, Vorzeichen: %]', t; END IF;
  t := core.fn_ui_text('core.test_typed', 'de', jsonb_build_object('amount', core.fn_ui_num(12345.5, 1, true),
         'date', 'd', 'inner', core.fn_ui_num(1234567), 'plain', core.fn_ui_num(-0.25, 2)));
  IF t IS DISTINCT FROM '+12.345,5 ab d (1.234.567) -0,25' THEN
    RAISE EXCEPTION 'FAIL ui_texts [Zahlen de: Tausender, Dezimalkomma, Vorzeichen: %]', t; END IF;

  -- ---------- fn_ui_texts (Bundle) ----------
  r := core.fn_ui_texts('ko', ARRAY['core.test_greet', 'core.test_only_en', 'core.test_missing']);
  IF r->>'core.test_greet' IS DISTINCT FROM '{name} 님 안녕하세요'
     OR r->>'core.test_only_en' IS DISTINCT FROM 'english only'
     OR r->>'core.test_missing' IS DISTINCT FROM 'core.test_missing' THEN
    RAISE EXCEPTION 'FAIL ui_texts [Bundle falsch: %]', r; END IF;
  r := core.fn_ui_texts('de', ARRAY[]::text[]);
  IF r IS DISTINCT FROM '{}'::jsonb THEN
    RAISE EXCEPTION 'FAIL ui_texts [leeres Bundle nicht {}: %]', r; END IF;

  -- ---------- {owner}: Vorname des Owners, sonst der .fallback-Satz (gleiche Sprach-Kette) ----------
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.test_own', 'de', 'Das entscheidet {owner}.', 'core'),
    ('core.test_own.fallback', 'de', 'Das entscheidet der Haushalt.', 'core'),
    ('core.test_own', 'en', 'Up to {owner}.', 'core'),
    ('core.test_own.fallback', 'en', 'Up to the household.', 'core'),
    ('core.test_own_ko', 'ko', '{owner} 님', 'core'),
    ('core.test_own_ko.fallback', 'en', 'the household', 'core'),
    ('core.test_own_nofb', 'de', 'Ohne Rueckfall {owner}', 'core'),
    ('core.test_plain', 'de', 'Kein Platzhalter', 'core');
  -- ohne Vorname (kein family-Kontext): Rueckfall-Satz, in der Sprache des Aufrufs, sonst en
  DELETE FROM core.protected_contexts WHERE context_name = 'family';
  DELETE FROM agent.core_contexts WHERE name = 'family';
  IF core.fn_owner_first_name() IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL ui_texts [Owner-Vorname ohne family-Kontext nicht NULL]'; END IF;
  r := core.fn_ui_texts('de', ARRAY['core.test_own', 'core.test_own_nofb', 'core.test_plain']);
  IF r->>'core.test_own' IS DISTINCT FROM 'Das entscheidet der Haushalt.'
     OR r->>'core.test_own_nofb' IS DISTINCT FROM 'Ohne Rueckfall {owner}'
     OR r->>'core.test_plain' IS DISTINCT FROM 'Kein Platzhalter' THEN
    RAISE EXCEPTION 'FAIL ui_texts [{owner} ohne Vorname: %]', r; END IF;
  r := core.fn_ui_texts('ko', ARRAY['core.test_own_ko']);
  IF r->>'core.test_own_ko' IS DISTINCT FROM 'the household' THEN
    RAISE EXCEPTION 'FAIL ui_texts [ko-Text ohne Vorname nimmt den en-Rueckfall nicht: %]', r; END IF;
  -- mit Vorname (auch Leerzeichen ringsum): eingesetzt, in jeder Sprache, der .fallback-Key bleibt unangetastet
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, package, metadata)
  VALUES ('family', 'test fixture', NULL, 'lazy', '(Inhaber bei der Installation angelegt)', 'agent', 'core',
          jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
            jsonb_build_object('person_id','owner','first_name','  Erika ','last_name','Mustermann',
                               'role','owner','birth_date','1980-05-20','language','de','as_of','2026-06-11')))))
  ON CONFLICT (name) DO UPDATE SET content = EXCLUDED.content, metadata = EXCLUDED.metadata;
  IF core.fn_owner_first_name() IS DISTINCT FROM 'Erika' THEN
    RAISE EXCEPTION 'FAIL ui_texts [Owner-Vorname: %]', core.fn_owner_first_name(); END IF;
  r := core.fn_ui_texts('de', ARRAY['core.test_own', 'core.test_own.fallback']);
  IF r->>'core.test_own' IS DISTINCT FROM 'Das entscheidet Erika.'
     OR r->>'core.test_own.fallback' IS DISTINCT FROM 'Das entscheidet der Haushalt.' THEN
    RAISE EXCEPTION 'FAIL ui_texts [{owner} mit Vorname: %]', r; END IF;
  r := core.fn_ui_texts('ko', ARRAY['core.test_own_ko', 'core.test_own']);
  IF r->>'core.test_own_ko' IS DISTINCT FROM 'Erika 님' OR r->>'core.test_own' IS DISTINCT FROM 'Up to Erika.' THEN
    RAISE EXCEPTION 'FAIL ui_texts [{owner} ko/en-Kette: %]', r; END IF;
  -- fn_ui_text (Einzeltext mit Parametern) geht ueber dasselbe Buendel
  t := core.fn_ui_text('core.test_own', 'de');
  IF t IS DISTINCT FROM 'Das entscheidet Erika.' THEN
    RAISE EXCEPTION 'FAIL ui_texts [fn_ui_text kennt {owner} nicht: %]', t; END IF;

  -- {docs_url}: eine Adresse aus core.config general.docs_base_url; steht neben {owner} im selben Text, werden beide gefuellt
  INSERT INTO core.ui_texts (key, lang, text, package) VALUES
    ('core.test_docs', 'de', 'Mehr: {docs_url}/seite.html#anker', 'core'),
    ('core.test_both', 'de', '{owner} liest {docs_url}/seite.html', 'core');
  UPDATE core.config SET value = 'https://docs.example.org/docs' WHERE package = 'core' AND category = 'general' AND key = 'docs_base_url';
  IF NOT FOUND THEN RAISE EXCEPTION 'FAIL ui_texts [Config general.docs_base_url fehlt (Manifest-Seed)]'; END IF;
  r := core.fn_ui_texts('de', ARRAY['core.test_docs']);
  IF r->>'core.test_docs' IS DISTINCT FROM 'Mehr: https://docs.example.org/docs/seite.html#anker' THEN
    RAISE EXCEPTION 'FAIL ui_texts [{docs_url} nicht gefuellt: %]', r; END IF;
  r := core.fn_ui_texts('de', ARRAY['core.test_both']);
  IF r->>'core.test_both' IS DISTINCT FROM 'Erika liest https://docs.example.org/docs/seite.html' THEN
    RAISE EXCEPTION 'FAIL ui_texts [{owner} und {docs_url} im selben Text: %]', r; END IF;
  RAISE NOTICE 'PASS ui_texts [Sprachliste, Constraints, Fallback lang->en->Key, Platzhalter, Bundle, {owner}, {docs_url}]';
END $$;

ROLLBACK;
