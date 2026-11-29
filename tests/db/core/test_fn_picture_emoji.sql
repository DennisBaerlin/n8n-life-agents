-- tests/db/core/test_fn_picture_emoji.sql
-- core.fn_picture_emoji() — der Bild-Maler liefert fuer jedes Zeichen, das eine Liste zeigen kann, ein Bild mit.
--   1) Jedes Element jeder <schema>.fn_*_emoji_choices() / fn_*_symbol_choices() (text[], ohne Argument; aus pg_proc,
--      kein Paketname im Test) steht in core.fn_picture_emoji(). Fehlt eines: in packages/core/build/cards/emoji.txt
--      eintragen und scripts/dev/build_card_renderer.ps1 laufen lassen.
--   2) Selbst-Assert: mindestens eine solche Funktion gefunden (sonst waere der Waechter tot).
-- Self-contained (BEGIN..ROLLBACK).
BEGIN;
DO $$
DECLARE
  f record; v_all text[]; v_missing text[]; v_n int := 0;
BEGIN
  FOR f IN SELECT p.oid::regprocedure AS sig, n.nspname, p.proname
             FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE (p.proname LIKE 'fn\_%\_emoji\_choices' OR p.proname LIKE 'fn\_%\_symbol\_choices')
              AND p.pronargs = 0 AND p.prorettype = 'text[]'::regtype LOOP
    EXECUTE format('SELECT %I.%I()', f.nspname, f.proname) INTO v_all;
    SELECT array_agg(e) INTO v_missing FROM unnest(v_all) e WHERE NOT e = ANY(core.fn_picture_emoji());
    IF v_missing IS NOT NULL THEN
      RAISE EXCEPTION 'FAIL [1] % liefert Zeichen ohne Bild: %', f.sig, v_missing;
    END IF;
    v_n := v_n + 1;
  END LOOP;
  IF v_n = 0 THEN RAISE EXCEPTION 'FAIL [2] keine *_emoji_choices/*_symbol_choices gefunden'; END IF;
  RAISE NOTICE 'PASS [1][2] % Auswahl-Funktion(en) vollstaendig im Bild-Satz', v_n;
END $$;
ROLLBACK;
