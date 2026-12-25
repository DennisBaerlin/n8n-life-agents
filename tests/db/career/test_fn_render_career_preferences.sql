-- tests/db/career/test_fn_render_career_preferences.sql
-- career.fn_render_career_preferences: Header-Render aus metadata.facts (Vorbild test_fn_render_career_profile).
-- Deckt u. a. den jsonb_typeof-'null'-Guard auf remote_preference.
BEGIN;
DO $$
DECLARE v_out TEXT;
BEGIN
  -- kein Kontext / leere facts -> NULL (Engine rendert nur Prosa)
  IF career.fn_render_career_preferences('career_preferences') IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL [no row]: erwartet NULL'; END IF;

  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, managed_by, package, metadata)
  VALUES ('career_preferences', 'test', NULL, 'lazy', '', 'agent', 'career',
          jsonb_build_object('facts', jsonb_build_object(
            'preferred_aspects', jsonb_build_array('Remote-Anteil','Agile'),
            'disliked_industries', jsonb_build_array('Rüstung'),
            'salary_floor', 4500, 'salary_floor_period', 'month', 'salary_floor_basis', 'gross',
            'remote_preference', 'hybrid',
            'commute_max_km', 40)))
  ON CONFLICT (name) DO UPDATE SET metadata = EXCLUDED.metadata;

  v_out := career.fn_render_career_preferences('career_preferences');
  IF v_out IS NULL THEN RAISE EXCEPTION 'FAIL [render]: NULL trotz facts'; END IF;
  IF position('Wichtig: Remote-Anteil' IN v_out) = 0 THEN RAISE EXCEPTION 'FAIL [preferred]: %', v_out; END IF;
  IF position('Branchen meiden: Rüstung' IN v_out) = 0 THEN RAISE EXCEPTION 'FAIL [disliked_ind]: %', v_out; END IF;
  IF position('Gehaltsuntergrenze: 4500 € brutto/Monat (≈ 54000 € brutto/Jahr)' IN v_out) = 0 THEN
    RAISE EXCEPTION 'FAIL [salary mit Einheit + Jahreswert]: %', v_out; END IF;
  IF position('Arbeitsort-Präferenz: hybrid' IN v_out) = 0 THEN RAISE EXCEPTION 'FAIL [remote]: %', v_out; END IF;
  IF position('Max. Pendelweg: 40 km' IN v_out) = 0 THEN RAISE EXCEPTION 'FAIL [commute]: %', v_out; END IF;
  RAISE NOTICE 'PASS [render facts -> Header-Zeilen]';

  -- jsonb_typeof-Guard: remote_preference als JSON-null -> keine leere "Arbeitsort-Praeferenz: "-Zeile
  UPDATE agent.core_contexts
     SET metadata = jsonb_build_object('facts', jsonb_build_object('preferred_aspects', jsonb_build_array('X'), 'remote_preference', NULL))
   WHERE name = 'career_preferences';
  v_out := career.fn_render_career_preferences('career_preferences');
  IF position('Arbeitsort-Präferenz:' IN v_out) > 0 THEN
    RAISE EXCEPTION 'FAIL [A7 null-guard]: remote_preference=null rendert leere Zeile: %', v_out; END IF;
  RAISE NOTICE 'PASS [A7: remote_preference=null -> keine Zeile]';

  -- Bestand ohne Einheit -> offen gezeigt, nie angenommen
  UPDATE agent.core_contexts SET metadata = jsonb_build_object('facts', jsonb_build_object('salary_floor', 60000))
   WHERE name = 'career_preferences';
  v_out := career.fn_render_career_preferences('career_preferences');
  IF position('Gehaltsuntergrenze: 60000 € (Einheit offen)' IN v_out) = 0 THEN
    RAISE EXCEPTION 'FAIL [salary ohne Einheit]: %', v_out; END IF;
  RAISE NOTICE 'PASS [Gehalt mit Einheit + Jahreswert, Bestand ohne Einheit offen]';
END $$;
-- Lesen -> ergaenzen -> ganze Liste zurueckschreiben: tool_set_career_preferences ersetzt jede Liste im Ganzen, also muss
-- der Header die Grenze zwischen zwei Eintraegen zeigen, auch wenn ein Eintrag selbst ein Komma traegt.
DO $$
DECLARE
  v_labels CONSTANT jsonb := '{"preferred_aspects":"Wichtig","disliked_aspects":"Vermeiden","disliked_industries":"Branchen meiden","disliked_employers":"Arbeitgeber meiden"}';
  v_list   CONSTANT jsonb := '["Muster, Beispiel & Partner","Nordwerk GmbH"]';
  v_k      TEXT;
  v_label  TEXT;
  v_out    TEXT;
  v_seen   JSONB;
BEGIN
  FOR v_k, v_label IN SELECT * FROM jsonb_each_text(v_labels) LOOP
    UPDATE agent.core_contexts SET metadata = jsonb_build_object('facts', jsonb_build_object(v_k, v_list))
     WHERE name = 'career_preferences';
    v_out := career.fn_render_career_preferences('career_preferences');
    SELECT to_jsonb(string_to_array(substring(v_out FROM v_label || ': ([^\n]*)'), '; ')) INTO v_seen;
    IF v_seen IS DISTINCT FROM v_list THEN
      RAISE EXCEPTION 'FAIL [% Eintrag mit Komma bleibt ein Eintrag]: %', v_k, v_out;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS [vier Listen: Grenze zwischen Eintraegen bleibt lesbar]';
END $$;
ROLLBACK;
