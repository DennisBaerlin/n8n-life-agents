-- tests/db/estate/test_estate_entry_per_person.sql
-- Gleicher Anbieter/Kontakt/Sonderfall bei zwei Personen: jede fuehrt ihren eigenen Eintrag. Dublette nur bei derselben
--   Person (leer = Haushalt); ohne Person mehrdeutig, mit Person (oder 'household') genau einer; Loeschen trifft nur den
--   genannten. Name ohne Gross-/Kleinschreibung; exakt gewinnt nur innerhalb derselben Person. Je Bereich dieselbe Matrix; erfundene Persona.
BEGIN;

DO $$
DECLARE
  v_fail TEXT[] := '{}';
  c      RECORD;
  v      JSONB;
  rr     RECORD;
  v_left TEXT;
BEGIN
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'test fixture', NULL, 'lazy', E'## Prosa',
          jsonb_build_object('facts', jsonb_build_object('persons', jsonb_build_array(
            jsonb_build_object('person_id','erika','first_name','Erika','last_name','Mustermann','role','owner','birth_date','1980-05-20','telegram_user_id',111),
            jsonb_build_object('person_id','hans','first_name','Hans','last_name','Mustermann','role','partner','birth_date','1979-02-02','telegram_user_id',222)))))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;

  FOR c IN SELECT * FROM (VALUES
      ('provider_contract', 'provider_contracts', 'provider',    'category',   '{"provider":"Funkhaus","category":"telecom"}'::jsonb),
      ('contact',           'contacts',           'name',        'role',       '{"name":"Funkhaus","role":"notary"}'::jsonb),
      ('special_asset',     'special_assets',     'description', 'asset_type', '{"description":"Funkhaus","asset_type":"pet"}'::jsonb)
    ) AS x(obj, tbl, name_col, kind_col, base) LOOP
    -- je ein Eintrag fuer Erika, Hans und den Haushalt; der zweite derselben Person ist eine Dublette
    FOR rr IN SELECT * FROM (VALUES ('erika', true), ('hans', true), ('', true), ('erika', false), ('hans', false), ('', false)) AS y(who, want) LOOP
      EXECUTE format('SELECT estate.fn_create_%s($1)', c.obj) INTO v
        USING c.base || jsonb_build_object('chat_id', '111', 'owner_person_id', rr.who);
      IF (v->>'ok')::boolean IS DISTINCT FROM rr.want OR (NOT rr.want AND (v->>'code' IS DISTINCT FROM 'duplicate' OR jsonb_array_length(v->'candidates') <> 1)) THEN
        v_fail := v_fail || format('%s anlegen fuer "%s": %s', c.obj, rr.who, v); END IF;
    END LOOP;
    -- andere Schreibweise derselben Person ist dieselbe Sache
    EXECUTE format('SELECT estate.fn_create_%s($1)', c.obj) INTO v
      USING c.base || jsonb_build_object('chat_id', '111', 'owner_person_id', 'hans', c.name_col, ' funkHAUS ');
    IF v->>'code' IS DISTINCT FROM 'duplicate' THEN v_fail := v_fail || format('%s Schreibweise: %s', c.obj, v); END IF;

    -- Resolver: ohne Person 3 Treffer, je Person/Haushalt genau einer, unbekannte Person 0
    FOR rr IN SELECT * FROM (VALUES (NULL, 3), ('', 3), ('erika', 1), ('hans', 1), ('household', 1), ('niemand', 0)) AS y(who, want) LOOP
      EXECUTE format('SELECT to_jsonb(r) FROM estate.fn_resolve_%s($1, NULL, $2) r', c.obj) INTO v USING 'Funkhaus'::text, rr.who;
      IF (v->>'hit_count')::int IS DISTINCT FROM rr.want OR (rr.want = 1) IS DISTINCT FROM (v->>'id' IS NOT NULL) THEN
        v_fail := v_fail || format('%s aufloesen fuer "%s": %s', c.obj, rr.who, v); END IF;
    END LOOP;

    -- Loeschen: ohne Person mehrdeutig, mit Person nur deren Eintrag
    EXECUTE format('SELECT estate.fn_delete_%s($1)', c.obj) INTO v USING c.base || '{"chat_id":"111"}'::jsonb;
    IF v->>'code' IS DISTINCT FROM 'ambiguous' OR jsonb_array_length(v->'candidates') <> 3 THEN v_fail := v_fail || format('%s loeschen ohne Person: %s', c.obj, v); END IF;
    EXECUTE format('SELECT estate.fn_delete_%s($1)', c.obj) INTO v USING c.base || '{"chat_id":"111","owner_person_id":"hans"}'::jsonb;
    EXECUTE format('SELECT string_agg(COALESCE(owner_person_id, ''haushalt''), '','' ORDER BY owner_person_id NULLS LAST) FROM estate.%I', c.tbl) INTO v_left;
    IF (v->>'ok')::boolean IS DISTINCT FROM true OR v_left IS DISTINCT FROM 'erika,haushalt' THEN v_fail := v_fail || format('%s loeschen von Hans: %s, uebrig %s', c.obj, v, v_left); END IF;
    EXECUTE format('SELECT estate.fn_delete_%s($1)', c.obj) INTO v USING c.base || '{"chat_id":"111","owner_person_id":"household"}'::jsonb;
    EXECUTE format('SELECT string_agg(COALESCE(owner_person_id, ''haushalt''), '','' ORDER BY owner_person_id NULLS LAST) FROM estate.%I', c.tbl) INTO v_left;
    IF (v->>'ok')::boolean IS DISTINCT FROM true OR v_left IS DISTINCT FROM 'erika' THEN v_fail := v_fail || format('%s loeschen des Haushalts: %s, uebrig %s', c.obj, v, v_left); END IF;

    -- Hans schreibt denselben Namen anders: ohne Person bleibt es mehrdeutig, in jeder Schreibweise; die Treffer nennen die Person
    EXECUTE format('SELECT estate.fn_create_%s($1)', c.obj) INTO v
      USING c.base || jsonb_build_object('chat_id', '111', 'owner_person_id', 'hans', c.name_col, 'funkhaus');
    FOR rr IN SELECT * FROM (VALUES ('Funkhaus', NULL, 'Erika Mustermann,Hans Mustermann'), ('funkhaus', NULL, 'Erika Mustermann,Hans Mustermann'), ('FUNKHAUS', NULL, 'Erika Mustermann,Hans Mustermann'),
                                    ('Funkhaus', 'hans', 'Hans Mustermann'), ('funkhaus', 'erika', 'Erika Mustermann'), ('Funkhaus', 'household', NULL)) AS y(nm, who, want) LOOP
      EXECUTE format('SELECT string_agg(x->>''owner_name'', '','' ORDER BY x->>''owner_name'') FROM estate.fn_resolve_%s($1, NULL, $2) r, jsonb_array_elements(r.candidates) x', c.obj) INTO v_left USING rr.nm, rr.who;
      IF v_left IS DISTINCT FROM rr.want THEN v_fail := v_fail || format('%s "%s" fuer "%s": %s', c.obj, rr.nm, rr.who, v_left); END IF;
    END LOOP;
  END LOOP;

  IF cardinality(v_fail) > 0 THEN RAISE EXCEPTION 'FAIL [Eintrag je Person] (% Faelle): %', cardinality(v_fail), array_to_string(v_fail, ' ||| '); END IF;
  -- je Resolver genau eine Signatur (kein Rest der zweistelligen Fassung, sonst waere ein Aufruf mehrdeutig)
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'estate'::regnamespace
              AND proname IN ('fn_resolve_provider_contract', 'fn_resolve_contact', 'fn_resolve_special_asset') GROUP BY proname HAVING count(*) <> 1) THEN
    RAISE EXCEPTION 'FAIL [Resolver doppelt vorhanden]'; END IF;
  RAISE NOTICE 'PASS [Vertrag, Kontakt, Sonderfall je Person]';
END $$;

ROLLBACK;
