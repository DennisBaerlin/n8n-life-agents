-- tests/db/core/test_fn_text_same.sql
-- core.fn_text_same(a, b): Textvergleich ohne Gross-/Kleinschreibung und Rand-Leerzeichen. Wertetabelle gegen die
-- Inline-Formel lower(btrim(a)) = lower(btrim(b)) (auch NULL: Ergebnis NULL) und gegen die
-- trim()-Schreibweise zweier Aufrufer; finance.fn_name_matches delegiert den unscharfen Zweig.
BEGIN;

DO $$
DECLARE
  r record;
  v_got boolean;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('T1 gleich',               'Alpha',     'Alpha',     true),
      ('T2 Gross/Klein',          'ALPHA',     'alpha',     true),
      ('T3 Rand-Leerzeichen',     '  Alpha ',  'alpha',     true),
      ('T4 inneres Leerzeichen',  'Al pha',    'alpha',     false),
      ('T5 verschieden',          'Alpha',     'Beta',      false),
      ('T6 leer gegen leer',      '',          '   ',       true),
      ('T7 leer gegen Text',      '',          'alpha',     false),
      ('T8 Muster-Zeichen',       'a_b%',      'A_B%',      true),
      ('T9 Muster kein Platzhalter', 'a_b',    'axb',       false),
      ('T10 Umlaut',              'Äpfel',     'äpfel',     true),
      ('N1 links NULL',           NULL,        'alpha',     NULL),
      ('N2 rechts NULL',          'alpha',     NULL,        NULL),
      ('N3 beide NULL',           NULL,        NULL,        NULL)
    ) t(label, a, b, want)
  LOOP
    v_got := core.fn_text_same(r.a, r.b);
    IF v_got IS DISTINCT FROM r.want THEN
      RAISE EXCEPTION 'FAIL fn_text_same [%]: got % want %', r.label, v_got, r.want;
    END IF;
    IF v_got IS DISTINCT FROM (lower(btrim(r.a)) = lower(btrim(r.b)))
       OR v_got IS DISTINCT FROM (lower(trim(r.a)) = lower(trim(r.b))) THEN
      RAISE EXCEPTION 'FAIL fn_text_same [% gleich Inline-Formel]: got %', r.label, v_got;
    END IF;
    IF finance.fn_name_matches(r.a, r.b, false) IS DISTINCT FROM v_got THEN
      RAISE EXCEPTION 'FAIL fn_name_matches [% unscharf = fn_text_same]', r.label;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS fn_text_same [Wertetabelle 13 Zeilen, gleich Inline-Formel, fn_name_matches delegiert]';

  IF finance.fn_name_matches('Alpha', 'alpha', true) IS DISTINCT FROM false
     OR finance.fn_name_matches('Alpha', 'Alpha', true) IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL fn_name_matches [exakt bleibt exakt]';
  END IF;
  RAISE NOTICE 'PASS fn_name_matches [exakt unveraendert]';
END $$;

ROLLBACK;
