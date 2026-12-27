-- ============================================================
-- agent.fn_run_recover(p) — abgebrochene Läufe abschließen und sagen, was gespeichert wurde
--   Eingabe p: {run_id?, claim_id?}. Ohne run_id beim Start des Dienstes: jeder Lauf in running (es gibt nur einen Dienst, also arbeitet keiner
--   mehr daran). Mit run_id: nur die Kette dieses Laufs, wenn die Datenbank beim Beenden weg war.
--     Mit claim_id dazu: nur wenn genau diese Übernahme (agent.fn_run_claim_resume) die Kette hält, sonst failed 0. Eine andere
--     Übernahme arbeitet noch daran.
--   Rückgabe {ok:true, failed (Zahl), messages:[{chat_id, text}]}. Jeder Lauf wird failed mit error_code interrupted (Kinder zuerst,
--   Karten und Sperren räumt agent.fn_run_finish). Wartende Läufe bleiben: Sie machen nach dem Tipp weiter.
--   Eine Meldung je Wurzel mit deliver telegram und numerischem Chat, in der Sprache des Empfängers, nach agent.fn_run_saved:
--   core.run.interrupted (nichts gespeichert), core.run.interrupted_saved, core.run.interrupted_partly, core.run.interrupted_unclear. Senden
--   muss sie der Aufrufer.
--   Bei deliver poll keine: Dort sagt es agent.fn_run_collect bzw. agent.fn_run_take_uncollected.
--   Leert turn der beendeten Läufe: Gemeldet sind sie damit, sonst meldete agent.fn_recover_updates sie noch einmal. Frühere Läufe desselben
--   Tipps (turn.earlier) stehen mit in der Meldung und bekommen turn.told.
--   Seiteneffekt: UPDATE agent.runs, agent.hitl_cards, agent.hitl_pending. Wiederholt: keine zweite Meldung.
--   Tests: tests/db/core/test_fn_run_recover.sql
-- agent.fn_run_lost_message(p_run, p_chat) (READ-ONLY) — die Meldung {chat_id, text} zu einer verlorenen Antwort nach dem gespeicherten Stand
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_lost_message(p_run uuid, p_chat text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN jsonb_build_object('chat_id', p_chat, 'text', core.fn_ui_text(
        CASE agent.fn_run_saved(jsonb_build_object('run_id', p_run))->>'saved'
            WHEN 'all' THEN 'core.run.interrupted_saved'
            WHEN 'partly' THEN 'core.run.interrupted_partly'
            WHEN 'unclear' THEN 'core.run.interrupted_unclear'
            ELSE 'core.run.interrupted' END,
        agent.fn_run_sender(p_chat)->>'lang'));
END;
$$;

CREATE OR REPLACE FUNCTION agent.fn_run_recover(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_only uuid[];
    v_ids  uuid[];
    v_id   uuid;
    v_msgs jsonb;
BEGIN
    IF p->>'run_id' IS NOT NULL THEN
        SELECT COALESCE(array_agg(c.run_id), '{}') INTO v_only FROM agent.fn_run_chain((p->>'run_id')::uuid) c;
        IF p->>'claim_id' IS NOT NULL THEN
            -- Erst sperren: Die Übernahme kann noch im COMMIT stecken. Die nächste Anweisung sieht dann ihren Stand.
            PERFORM 1 FROM agent.runs r WHERE r.run_id = ANY (v_only) ORDER BY r.depth, r.run_id FOR UPDATE;
            IF NOT EXISTS (SELECT 1 FROM agent.runs r WHERE r.run_id = (p->>'run_id')::uuid AND r.claim_id = (p->>'claim_id')::uuid) THEN
                v_only := '{}';
            END IF;
        END IF;
    END IF;
    -- Erst sperren (wartet auf ein COMMIT, das beim Absturz noch lief), dann in neuen Anweisungen die Schritte lesen.
    SELECT array_agg(l.run_id) INTO v_ids
      FROM (SELECT r.run_id FROM agent.runs r
             WHERE r.state = 'running' AND (v_only IS NULL OR r.run_id = ANY (v_only))
             ORDER BY r.depth, r.run_id FOR UPDATE) l;
    FOR v_id IN SELECT r.run_id FROM agent.runs r WHERE r.run_id = ANY (v_ids) ORDER BY r.depth DESC, r.run_id
    LOOP
        PERFORM agent.fn_run_finish(jsonb_build_object('run_id', v_id, 'state', 'failed', 'error_code', 'interrupted'));
    END LOOP;

    -- Vor dem Leeren: agent.fn_run_saved liest turn.earlier.
    SELECT COALESCE(jsonb_agg(agent.fn_run_lost_message(r.run_id, r.chat_id) ORDER BY r.started_at, r.run_id), '[]'::jsonb)
      INTO v_msgs
      FROM agent.runs r
     WHERE r.run_id = ANY (v_ids) AND r.parent_run_id IS NULL AND r.deliver = 'telegram' AND r.chat_id ~ '^[0-9]+$';
    UPDATE agent.runs e SET turn = e.turn || '{"told":true}' FROM agent.runs r
     WHERE r.run_id = ANY (v_ids) AND r.turn->'earlier' ? e.run_id::text AND e.turn IS NOT NULL;
    UPDATE agent.runs SET turn = NULL WHERE run_id = ANY (v_ids) AND turn IS NOT NULL;
    RETURN jsonb_build_object('ok', true, 'failed', COALESCE(cardinality(v_ids), 0), 'messages', v_msgs);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_lost_message(uuid, text) FROM public;
REVOKE ALL ON FUNCTION agent.fn_run_recover(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_lost_message(uuid, text) FROM context_ro;
        REVOKE ALL ON FUNCTION agent.fn_run_recover(jsonb) FROM context_ro;
    END IF;
END $$;
