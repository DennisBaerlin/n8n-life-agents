-- tests/db/core/test_fn_advisor_publish_plan.sql
-- Testet fn_advisor_publish_plan: Draft -> active (+ Vorgaenger superseded) und Upsert des
-- Domaenen-Plan-Doc (finance->'financial_planning'; Test-Domain->'<domain>_planning';
-- lazy, agent_name=NULL, managed_by='agent' [Spalte], package=Domain)
-- in einer Transaktion. Korrigierbar (kein Draft) -> {ok:false, reason}. plan_md setzt die DB zusammen (ein mitgeschicktes zaehlt nicht).
-- Invariante (DB-Gesetz): genau ein aktiver Plan pro Domain (Partial-UNIQUE).
-- Negativ-Test: finance_ro darf advisor_plans lesen, aber nicht schreiben.
BEGIN;

DO $$
DECLARE
  v_result   JSONB;
  v_plan_v1  INT;
  v_plan_v2  INT;
  v_ctx      RECORD;
  v_cnt      INT;
  v_facts    JSONB;
BEGIN

  -- Setup: Draft via fn_advisor_save_section (der einzige Anlage-Pfad)
  SELECT agent.fn_advisor_save_section(jsonb_build_object(
    'domain', '__test_pubdom__', 'plan_name', '__test_pubplan__',
    'section_key', 'goals', 'section_content', 'Goal A.'
  )) INTO v_result;
  v_plan_v1 := (v_result->>'plan_id')::int;

  -- TEST 0 (owner_only-Backstop): gepairter Nicht-Owner darf keinen Plan publizieren.
  -- family-Fixture (erika owner@111, lena partner@222). Owner-Check laeuft VOR dem Draft-/plan_md-Check.
  INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
  VALUES ('family', 'publish owner-check fixture', NULL, 'lazy', E'## fam',
          jsonb_build_object('managed_by','agent','protected', true,
            'facts', jsonb_build_object('persons', jsonb_build_array(
              jsonb_build_object('person_id','erika','first_name','Erika','last_name','Mustermann',
                                 'role','owner','birth_date','1980-05-20','telegram_user_id',111,'as_of','2026-06-11'),
              jsonb_build_object('person_id','lena','first_name','Lena','last_name','Beispiel',
                                 'role','partner','birth_date','1985-06-21','telegram_user_id',222,'as_of','2026-06-11')
            ))))
  ON CONFLICT (name) DO UPDATE
    SET description = EXCLUDED.description, content = EXCLUDED.content, metadata = EXCLUDED.metadata;

  SELECT agent.fn_advisor_publish_plan(jsonb_build_object(
    'domain','__test_pubdom__','chat_id','222','plan_md','# member tries to publish'
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR v_result->>'reason' IS DISTINCT FROM 'owner_only' THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [non-owner]: erwartet ok=false/owner_only, got %', v_result;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM agent.advisor_plans WHERE id = v_plan_v1 AND status = 'draft') THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [non-owner]: Draft wurde trotzdem publiziert';
  END IF;
  RAISE NOTICE 'PASS fn_advisor_publish_plan [gepairter Nicht-Owner -> owner_only, kein Publish]';

  -- TEST 2: Publish v1 -> active, plan_md persistiert, Context-Doc angelegt
  SELECT agent.fn_advisor_publish_plan(jsonb_build_object(
    'domain', '__test_pubdom__',
    'plan_md', '# Plan v1' || E'\n' || 'Content of plan version one.',
    'change_summary', 'Erste Fassung: Notgroschen festgelegt'
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [v1]: erwartet ok=true, got %', v_result;
  END IF;
  IF (v_result->>'plan_id')::int IS DISTINCT FROM v_plan_v1
     OR (v_result->>'version')::int IS DISTINCT FROM 1
     OR (v_result->>'context_name') IS DISTINCT FROM '__test_pubdom___planning' THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [v1 return]: got %', v_result;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM agent.advisor_plans
    WHERE id = v_plan_v1 AND status = 'active' AND plan_md LIKE '# __test_pubplan__%' AND plan_md LIKE '%Goal A.%'
      AND plan_md NOT LIKE '%Content of plan version one.%'
  ) THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [v1]: Plan-Zeile nicht active/plan_md fehlt';
  END IF;
  RAISE NOTICE 'PASS fn_advisor_publish_plan [v1 -> active]';
  -- Plan teilen: die Aenderungs-Zusammenfassung bildet die DB aus dem Themen-Unterschied (agent.fn_advisor_plan_changes) in
  -- der Sprache des Owners; ein mitgeschicktes change_summary zaehlt nicht. Dieselbe Zeile steht als erste auf der Karte.
  IF (SELECT change_summary FROM agent.advisor_plans WHERE id = v_plan_v1)
        IS DISTINCT FROM core.fn_ui_text('core.tpl.plan_changes_first', agent.fn_person_lang(agent.fn_owner_person_id())->>'lang')
     OR (SELECT change_summary_lang FROM agent.advisor_plans WHERE id = v_plan_v1)
        IS DISTINCT FROM (agent.fn_person_lang(agent.fn_owner_person_id())->>'lang') THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [change_summary]: %', (SELECT row_to_json(a) FROM agent.advisor_plans a WHERE id = v_plan_v1);
  END IF;
  IF v_result->'card_lines'->0 IS DISTINCT FROM jsonb_build_object('label', 'core.label.changes', 'kind', 'text',
       'value', (SELECT change_summary FROM agent.advisor_plans WHERE id = v_plan_v1)) THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [Kartenzeile Aenderungen]: %', v_result->'card_lines';
  END IF;
  RAISE NOTICE 'PASS fn_advisor_publish_plan [Aenderungen aus der DB, gespeichert mit Sprache, erste Kartenzeile]';

  -- Assert: Context-Doc korrekt (lazy, global, managed_by=agent [Spalte], package=Domain, content=plan_md)
  SELECT name, description, agent_name, load_strategy, content, managed_by, package, metadata INTO v_ctx
  FROM agent.core_contexts WHERE name = '__test_pubdom___planning';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [context]: Doc nicht angelegt';
  END IF;
  IF v_ctx.load_strategy IS DISTINCT FROM 'lazy' OR v_ctx.agent_name IS NOT NULL THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [context]: erwartet lazy/global, got %/%', v_ctx.load_strategy, v_ctx.agent_name;
  END IF;
  IF v_ctx.managed_by IS DISTINCT FROM 'agent' THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [context]: managed_by-Spalte != agent, got %', v_ctx.managed_by;
  END IF;
  IF v_ctx.package IS DISTINCT FROM '__test_pubdom__' THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [context]: package-Spalte != Domain, got %', v_ctx.package;
  END IF;
  IF v_ctx.content NOT LIKE '# __test_pubplan__%' THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [context]: content != plan_md';
  END IF;
  IF COALESCE(v_ctx.description, '') = '' THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [context]: description leer';
  END IF;
  RAISE NOTICE 'PASS fn_advisor_publish_plan [Context-Doc lazy/global/managed_by=agent]';

  -- TEST 3: Publish ohne Draft -> {ok:false} (kein zweiter Publish moeglich, bis neuer Draft existiert)
  SELECT agent.fn_advisor_publish_plan(jsonb_build_object(
    'domain', '__test_pubdom__', 'plan_md', '# again'
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [no draft]: erwartet ok=false, got %', v_result;
  END IF;
  RAISE NOTICE 'PASS fn_advisor_publish_plan [kein Draft -> ok:false]';

  -- TEST 4: Versionierung — neuer Draft (Revision) + Publish v2 -> v1 superseded, v2 active, Context aktualisiert
  SELECT agent.fn_advisor_save_section(jsonb_build_object(
    'domain', '__test_pubdom__', 'section_key', 'goals', 'section_content', 'Goal A revised.'
  )) INTO v_result;
  v_plan_v2 := (v_result->>'plan_id')::int;
  IF v_plan_v2 = v_plan_v1 OR (v_result->>'version')::int IS DISTINCT FROM 2 THEN
    RAISE EXCEPTION 'FAIL fn_advisor_save_section [revision draft]: erwartet neue Zeile v2, got %', v_result;
  END IF;

  v_facts := agent.fn_advisor_plan_changes(v_plan_v2);
  SELECT agent.fn_advisor_publish_plan(jsonb_build_object(
    'domain', '__test_pubdom__', 'plan_md', '# Plan v2'
  )) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true
     OR (v_result->>'version')::int IS DISTINCT FROM 2
     OR (v_result->>'superseded_plan_id')::int IS DISTINCT FROM v_plan_v1 THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [v2]: got %', v_result;
  END IF;
  IF jsonb_array_length(v_facts->'changed') <> 1 OR v_result->'card_lines'->0->>'value' IS DISTINCT FROM v_facts->>'text'
     OR (SELECT change_summary FROM agent.advisor_plans WHERE id = v_plan_v2) IS DISTINCT FROM v_facts->>'text' THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [v2 Aenderungen]: changes %, card %', v_facts, v_result->'card_lines';
  END IF;
  v_facts := NULL;
  IF NOT EXISTS (SELECT 1 FROM agent.advisor_plans WHERE id = v_plan_v1 AND status = 'superseded')
     OR NOT EXISTS (SELECT 1 FROM agent.advisor_plans WHERE id = v_plan_v2 AND status = 'active') THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [v2]: Supersede-Kette falsch';
  END IF;
  SELECT count(*) INTO v_cnt FROM agent.core_contexts WHERE name = '__test_pubdom___planning';
  IF v_cnt IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [v2 context]: erwartet 1 Doc-Zeile, got %', v_cnt;
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM agent.core_contexts
    WHERE name = '__test_pubdom___planning' AND content LIKE '%Goal A revised.%'
      AND (metadata->>'version')::int = 2
  ) THEN
    RAISE EXCEPTION 'FAIL fn_advisor_publish_plan [v2 context]: content/metadata nicht aktualisiert';
  END IF;
  RAISE NOTICE 'PASS fn_advisor_publish_plan [v2 active, v1 superseded, Context upserted]';

  -- TEST 5 (Invariante, DB-Gesetz): zweiter aktiver Plan derselben Domain per Direkt-INSERT -> unique_violation
  BEGIN
    INSERT INTO agent.advisor_plans (domain, plan_name, status, version)
    VALUES ('__test_pubdom__', '__test_second_active__', 'active', 99);
    RAISE EXCEPTION 'FAIL advisor_plans [one-active-per-domain]: zweiter aktiver Plan akzeptiert';
  EXCEPTION WHEN unique_violation THEN
    RAISE NOTICE 'PASS advisor_plans [Partial-UNIQUE: ein aktiver Plan pro Domain]';
  END;

  -- TEST 6 (Paket-Isolation): finance_ro ist eng auf `finance` skopiert → ein direkter SELECT auf
  -- agent.advisor_plans muss scheitern (Isolation); der Advisor liest die Plaene nur ueber die
  -- publizierte SECURITY-DEFINER-Read-fn core.fn_advisor_read_plan
  -- (EXECUTE-GRANT via core.fn_provision_package_roles). Schreiben bleibt verwehrt.
  -- (Nur sinnvoll, wenn finance_ro paket-provisioniert ist, sonst SKIP.)
  IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'finance_ro')
     AND has_function_privilege('finance_ro', 'core.fn_advisor_read_plan(text, text)', 'EXECUTE') THEN
    SET LOCAL ROLE finance_ro;
    -- (a) direkter Tabellenzugriff scheitert physisch
    BEGIN
      PERFORM count(*) FROM agent.advisor_plans;
      RESET ROLE;
      RAISE EXCEPTION 'FAIL advisor_plans [finance_ro]: direkter SELECT auf agent.advisor_plans NICHT geblockt (Isolation gebrochen)';
    EXCEPTION WHEN insufficient_privilege THEN NULL;   -- erwartet
    END;
    -- (b) Lesen ueber das publizierte Fenster funktioniert (kein Fehler; Inhalt egal)
    PERFORM count(*) FROM core.fn_advisor_read_plan('__test_pubdom__');
    -- (c) Schreiben bleibt verwehrt
    BEGIN
      INSERT INTO agent.advisor_plans (domain, plan_name) VALUES ('__test_ro__', '__test_ro__');
      RESET ROLE;
      RAISE EXCEPTION 'FAIL advisor_plans [finance_ro]: INSERT wurde NICHT geblockt';
    EXCEPTION WHEN insufficient_privilege THEN NULL;   -- erwartet
    END;
    RESET ROLE;
    RAISE NOTICE 'PASS advisor_plans [finance_ro: direkt verwehrt, Read-fn ja, INSERT nein]';
  ELSE
    RAISE NOTICE 'SKIP advisor_plans [finance_ro nicht paket-provisioniert auf dieser DB]';
  END IF;

  -- ===== Compose-on-Publish (section_data -> metadata.facts; Facts-Key-Merge) =====
  -- 7a: neuer Draft mit strukturiertem section_data (goal-Block) -> Publish -> facts.goal + _meta-Stempel.
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__test_pubdom__','section_key','objectives',
    'section_content','Ziele.','section_data', jsonb_build_object('goal', jsonb_build_object('horizon_years',25))));
  PERFORM agent.fn_advisor_publish_plan(jsonb_build_object('domain','__test_pubdom__','plan_md','# Plan v3'));
  SELECT metadata->'facts' INTO v_facts FROM agent.core_contexts WHERE name='__test_pubdom___planning';
  IF v_facts->'goal'->>'horizon_years' IS DISTINCT FROM '25' THEN
    RAISE EXCEPTION 'FAIL [compose 7a]: facts.goal nicht materialisiert: %', v_facts; END IF;
  IF v_facts->'_meta'->>'last_confirmed_at' IS DISTINCT FROM to_char(CURRENT_DATE,'YYYY-MM-DD') THEN
    RAISE EXCEPTION 'FAIL [compose 7a]: _meta.last_confirmed_at nicht gesetzt: %', v_facts; END IF;
  RAISE NOTICE 'PASS [compose 7a: section_data.goal -> metadata.facts + _meta-Stempel]';

  -- 7b: neuer Draft mit anderem Block (target_allocation) -> Publish -> goal bewahrt + neuer Block dazu.
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__test_pubdom__','section_key','wealth',
    'section_content','x','section_data', jsonb_build_object('target_allocation', jsonb_build_object('rebalance_drift_pp',5))));
  PERFORM agent.fn_advisor_publish_plan(jsonb_build_object('domain','__test_pubdom__','plan_md','# Plan v4'));
  SELECT metadata->'facts' INTO v_facts FROM agent.core_contexts WHERE name='__test_pubdom___planning';
  IF v_facts->'goal'->>'horizon_years' IS DISTINCT FROM '25' THEN
    RAISE EXCEPTION 'FAIL [compose 7b P1-A]: ungetouchter goal-Block nicht bewahrt: %', v_facts; END IF;
  IF v_facts->'target_allocation'->>'rebalance_drift_pp' IS DISTINCT FROM '5' THEN
    RAISE EXCEPTION 'FAIL [compose 7b P1-A]: neuer Block fehlt: %', v_facts; END IF;
  RAISE NOTICE 'PASS [compose 7b: Facts-Key-Merge bewahrt ungetouchte Bloecke (P1-A)]';

  -- 7c: Draft ohne section_data -> Publish -> geseedete facts bewahrt, nur _meta-Stempel frisch.
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__test_pubdom__','section_key','note','section_content','just prose'));
  PERFORM agent.fn_advisor_publish_plan(jsonb_build_object('domain','__test_pubdom__','plan_md','# Plan v5'));
  SELECT metadata->'facts' INTO v_facts FROM agent.core_contexts WHERE name='__test_pubdom___planning';
  IF v_facts->'goal'->>'horizon_years' IS DISTINCT FROM '25'
     OR v_facts->'target_allocation'->>'rebalance_drift_pp' IS DISTINCT FROM '5' THEN
    RAISE EXCEPTION 'FAIL [compose 7c P1-C]: Leer-Compose hat geseedete facts nukliert: %', v_facts; END IF;
  RAISE NOTICE 'PASS [compose 7c: Leer-Compose bewahrt geseedete facts (P1-C)]';

  -- ===== Naht-Backstop — deterministischer Block-Kollisions-Guard =====
  -- 8a: zwei verschiedene Sektionen emittieren beide den Top-Block 'goal' -> Publish {ok:false, reason}
  --     ohne Write (nicht-deterministischer jsonb_each-Merge wuerde sonst still eine Haelfte verlieren).
  --     Frischer Draft (nach 7c gibt es keinen) mit zwei kollidierenden Sektionen.
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__test_pubdom__','section_key','sec_a',
    'section_content','a','section_data', jsonb_build_object('goal', jsonb_build_object('withdrawal_rate_pct',4))));
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__test_pubdom__','section_key','sec_b',
    'section_content','b','section_data', jsonb_build_object('goal', jsonb_build_object('withdrawal_rate_pct',3))));
  SELECT agent.fn_advisor_publish_plan(jsonb_build_object('domain','__test_pubdom__','plan_md','# collide')) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR (v_result->>'reason') NOT LIKE '%goal%' THEN
    RAISE EXCEPTION 'FAIL [8a collision]: erwartet ok:false mit Block-Name "goal", got %', v_result; END IF;
  -- Kein Write: der Draft bleibt draft (nicht superseded/aktiviert), kein neuer active
  IF NOT EXISTS (SELECT 1 FROM agent.advisor_plans WHERE domain='__test_pubdom__' AND status='draft') THEN
    RAISE EXCEPTION 'FAIL [8a collision]: Draft wurde trotz Kollision konsumiert (Write trotz ok:false)'; END IF;
  RAISE NOTICE 'PASS [8a: Block-Kollision -> ok:false, kein Write (Draft bleibt)]';

  -- 8b: kein false-positive — eine Sektion mit zwei Bloecken (target_allocation + glidepath) ist erlaubt.
  --     Kollision aufloesen: sec_b auf andere Bloecke umstellen -> nur eine 'goal'-Quelle bleibt (sec_a).
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__test_pubdom__','section_key','sec_b',
    'section_content','b','section_data', jsonb_build_object(
      'target_allocation', jsonb_build_object('rebalance_drift_pp',5),
      'glidepath', jsonb_build_object('start_age',54))));
  SELECT agent.fn_advisor_publish_plan(jsonb_build_object('domain','__test_pubdom__','plan_md','# ok multi')) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [8b multi-block one section]: eine Sektion mit mehreren Bloecken muss erlaubt sein, got %', v_result; END IF;
  RAISE NOTICE 'PASS [8b: eine Sektion mit mehreren Bloecken erlaubt (kein false-positive)]';

END $$;

-- ===== "## Gelernt" ist ein system-verwalteter Block =====
-- Ein Publish darf die bestaetigten Lern-Notizen nicht ueberschreiben (content = plan_md loeschte sie sonst still).
DO $$
DECLARE
  v_result JSONB;
  v_cont   TEXT;
  v_md     TEXT;
BEGIN
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__test_learndom__','section_key','s1','section_content','x'));
  PERFORM agent.fn_advisor_publish_plan(jsonb_build_object('domain','__test_learndom__','plan_md','# Plan v1'));
  -- bestaetigte Notiz im Plan-Doc (Layout wie core.fn_append_context_note)
  UPDATE agent.core_contexts
  SET content = content || E'\n\n## Gelernt\n\n- plant ein Sabbatical (gelernt am 2026-10-01 aus Chat)'
  WHERE name = '__test_learndom___planning';

  -- Re-Publish: ein Gelernt-Block im Thementext (vom Modell eingeschmuggelt) wird verworfen, der Rest bleibt
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__test_learndom__','section_key','s1',
    'section_content', E'Massnahme m1\n\n## Gelernt\n- erfundene Notiz\n\n## Massnahmen\n- m2'));
  SELECT agent.fn_advisor_publish_plan(jsonb_build_object('domain','__test_learndom__')) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [gelernt publish]: erwartet ok, got %', v_result; END IF;
  SELECT content INTO v_cont FROM agent.core_contexts WHERE name = '__test_learndom___planning';
  IF v_cont NOT LIKE '%plant ein Sabbatical%' THEN
    RAISE EXCEPTION 'FAIL [gelernt publish]: bestaetigte Notiz ging beim Re-Publish verloren: %', v_cont; END IF;
  IF v_cont LIKE '%erfundene Notiz%' THEN
    RAISE EXCEPTION 'FAIL [gelernt publish]: mitgeschickter Gelernt-Block uebernommen: %', v_cont; END IF;
  IF v_cont NOT LIKE '%Massnahme m1%' OR v_cont NOT LIKE '%## Massnahmen%' THEN
    RAISE EXCEPTION 'FAIL [gelernt publish]: neuer Plan-Text fehlt/verstuemmelt: %', v_cont; END IF;
  SELECT plan_md INTO v_md FROM agent.advisor_plans WHERE domain = '__test_learndom__' AND status = 'active';
  IF v_md LIKE '%Gelernt%' OR v_md NOT LIKE '%## Massnahmen%' THEN
    RAISE EXCEPTION 'FAIL [gelernt audit]: Versions-Audit plan_md traegt den Fremd-Block / verlor Inhalt: %', v_md; END IF;
  RAISE NOTICE 'PASS [Gelernt-Block: ueberlebt Re-Publish, Fremd-Block verworfen (Doc + Audit)]';

END $$;


-- ===== Freundliche Vorpruefung der Plan-Fakten vor jedem Write =====
-- Der Trigger allein loest RAISE -> Owner-Alarm aus (fuer per_user lief der Paket-Validator dort gar nicht);
-- daher prueft die fn vorab Core-Form + Paket-Validator des Basis-Namens -> {ok:false, reason}, Draft bleibt Draft, kein Doc-Write.
DO $$
DECLARE
  v_result JSONB;
  v_status TEXT;
BEGIN
  CREATE FUNCTION agent.zz_test_plan_validator(p jsonb) RETURNS text LANGUAGE sql IMMUTABLE AS $f$
    SELECT CASE WHEN (p->'goal'->>'target_eur')::numeric < 0 THEN 'goal.target_eur must be >= 0' END
  $f$;
  INSERT INTO core.context_validators (context_name, validate_fn, package)
  VALUES ('__test_vdom___planning', 'agent.zz_test_plan_validator', 'core');

  -- (a) Paket-Validator lehnt ab
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__test_vdom__','section_key','s1',
    'section_content','x', 'section_data', jsonb_build_object('goal', jsonb_build_object('target_eur', -1))));
  SELECT agent.fn_advisor_publish_plan(jsonb_build_object('domain','__test_vdom__','plan_md','# Plan')) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR v_result->>'reason' NOT LIKE '%target_eur%' THEN
    RAISE EXCEPTION 'FAIL [publish validator]: erwartet ok:false mit Grund, got %', v_result; END IF;
  SELECT status INTO v_status FROM agent.advisor_plans WHERE domain = '__test_vdom__';
  IF v_status IS DISTINCT FROM 'draft' THEN
    RAISE EXCEPTION 'FAIL [publish validator]: Teil-Write - Draft-Status ist %', v_status; END IF;
  IF EXISTS (SELECT 1 FROM agent.core_contexts WHERE name = '__test_vdom___planning') THEN
    RAISE EXCEPTION 'FAIL [publish validator]: Plan-Doc trotz Ablehnung geschrieben'; END IF;
  RAISE NOTICE 'PASS [publish: Paket-Validator -> ok:false ohne Write]';

  -- (b) Core-Form (abgeleiteter Wert) lehnt ab
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__test_vdom__','section_key','s1',
    'section_content','x', 'section_data', jsonb_build_object('goal', jsonb_build_object('retirement_year', 2050))));
  SELECT agent.fn_advisor_publish_plan(jsonb_build_object('domain','__test_vdom__','plan_md','# Plan')) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM false OR v_result->>'reason' NOT LIKE '%retirement_year%' THEN
    RAISE EXCEPTION 'FAIL [publish core form]: erwartet ok:false mit Grund, got %', v_result; END IF;
  RAISE NOTICE 'PASS [publish: Core-Form -> ok:false ohne Write]';

  -- (c) gueltig -> ok
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain','__test_vdom__','section_key','s1',
    'section_content','x', 'section_data', jsonb_build_object('goal', jsonb_build_object('target_eur', 1000))));

  -- (c0) Probelauf vor der Karte (tool_publish_plan, core.fn_dry_run): meldet ok, laesst aber alles unveraendert
  v_result := core.fn_dry_run('agent.fn_advisor_publish_plan(jsonb)'::regprocedure,
    jsonb_build_object('domain','__test_vdom__','plan_md','# Plan'));
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true OR (v_result->>'dry_run')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [publish dry run]: erwartet ok+dry_run, got %', v_result; END IF;
  SELECT status INTO v_status FROM agent.advisor_plans WHERE domain = '__test_vdom__';
  IF v_status IS DISTINCT FROM 'draft' OR EXISTS (SELECT 1 FROM agent.core_contexts WHERE name = '__test_vdom___planning') THEN
    RAISE EXCEPTION 'FAIL [publish dry run]: Probelauf hat geschrieben, Status %', v_status; END IF;
  RAISE NOTICE 'PASS [publish: Probelauf ohne Spuren]';

  SELECT agent.fn_advisor_publish_plan(jsonb_build_object('domain','__test_vdom__','plan_md','# Plan')) INTO v_result;
  IF (v_result->>'ok')::boolean IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'FAIL [publish valid]: erwartet ok, got %', v_result; END IF;
  RAISE NOTICE 'PASS [publish: gueltige Fakten -> ok]';
END $$;

DO $$
DECLARE
  v JSONB; v_d CONSTANT TEXT := '__e2e_finance__'; v_due DATE := core.fn_today() + 30; v_cnt INT;
BEGIN
  INSERT INTO core.config (package, category, key, value) VALUES ('core', 'advisor', 'plan_sync_required', 'true')
    ON CONFLICT (category, key) DO UPDATE SET package = 'core', value = 'true';
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain', v_d, 'plan_name', '__E2E__ s', 'section_key', 'goals_triggers', 'topic', 't', 'section_content', 'x'));
  v := agent.fn_advisor_publish_plan(jsonb_build_object('domain', v_d, 'plan_md', '# p', 'check_findings', '[]', 'check_passes', 1));
  IF v->>'code' IS DISTINCT FROM 'plan_sync_missing' THEN RAISE EXCEPTION 'FAIL [plan_sync_missing] %', v; END IF;
  v := agent.fn_advisor_publish_plan(jsonb_build_object('domain', v_d, 'plan_md', '# p', 'check_findings', '[]', 'check_passes', 1, 'reminders', jsonb_build_array(jsonb_build_object('label', 'a', 'remind_on', 'kaputt'))));
  IF v->>'code' IS DISTINCT FROM 'invalid_date' OR NOT EXISTS (SELECT 1 FROM agent.advisor_plans WHERE domain = v_d AND status = 'draft') THEN RAISE EXCEPTION 'FAIL [sync ok:false] %', v; END IF;
  v := agent.fn_advisor_publish_plan(jsonb_build_object('domain', v_d, 'plan_md', '# p', 'check_findings', '[]', 'check_passes', 1, 'reminders', jsonb_build_array(jsonb_build_object('label', 'Rente', 'remind_on', v_due))));
  IF (v->>'ok')::boolean IS NOT TRUE OR jsonb_array_length(v->'sync'->'created') <> 1 OR (v->'sync'->>'changes')::int <> 1 THEN RAISE EXCEPTION 'FAIL [sync] %', v; END IF;
  IF jsonb_array_length(v->'card_lines') <> 3 OR v->'card_lines'->0->>'label' IS DISTINCT FROM 'core.label.changes' OR (v->'effective'->>'reminders_checked_on') IS NULL THEN RAISE EXCEPTION 'FAIL [card] %', v; END IF;
  SELECT count(*) INTO v_cnt FROM agent.monitor_triggers WHERE domain = v_d AND label = 'Rente' AND due_date = v_due;
  IF v_cnt <> 1 OR (SELECT synced_at FROM agent.advisor_plans WHERE domain = v_d AND status = 'active') IS NULL THEN RAISE EXCEPTION 'FAIL [row] %', v_cnt; END IF;
  -- Publish nur mit accepted ruft den Plan-Durchlauf (Pruefung der echten Domain finance ist hier unbekannt -> accept_unknown)
  PERFORM agent.fn_advisor_save_section(jsonb_build_object('domain', v_d, 'plan_name', '__E2E__ s', 'section_key', 'goals_triggers', 'topic', 't2', 'section_content', 'y'));
  v := agent.fn_advisor_publish_plan(jsonb_build_object('domain', v_d, 'plan_md', '# p', 'check_findings', '[]', 'check_passes', 1, 'reminders', '', 'accepted', '[{"metric_key":"k","note":"n"}]'));
  IF v->>'code' IS DISTINCT FROM 'plan_sync_missing' THEN RAISE EXCEPTION 'FAIL [accepted ohne reminders bei Pflicht] %', v; END IF;
  UPDATE core.config SET value = 'false' WHERE category = 'advisor' AND key = 'plan_sync_required';
  v := agent.fn_advisor_publish_plan(jsonb_build_object('domain', v_d, 'plan_md', '# p', 'check_findings', '[]', 'check_passes', 1, 'accepted', '[{"metric_key":"k","note":"n"}]'));
  IF v->>'code' IS DISTINCT FROM 'accept_unknown' THEN RAISE EXCEPTION 'FAIL [publish accepted -> Durchlauf] %', v; END IF;
END $$;

ROLLBACK;
