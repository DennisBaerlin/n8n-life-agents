-- ============================================================
-- agent.fn_run_collect(p) — die Antwort eines Laufs abholen, den n8n an den Dienst provisioning/kern gegeben hat (deliver poll)
--   Eingabe p: {run_id, lost? (n8n gibt auf, weil der Dienst nicht antwortet)}. Rückgabe {ok:true, final:false, state (running|waiting)}
--     | {ok:true, final:true, state, output, error (Code oder null), events:[{package, area_all_skipped}]}
--     | {ok:false, reason:'not_found'} (keine Wurzel mit deliver poll, auch bei einer Kennung, die keine UUID ist).
--   Beim Ende vermerkt sie collected_by caller: Dann spricht n8n, nicht der Dienst. Hat der Dienst schon gesendet, ist output NO_REPLY.
--   lost bei einem offenen Lauf liefert den Text nach dem Stand der Datenbank mit error kern_unreachable; ein rechnender Lauf wird als
--   lost vermerkt (der Dienst darf später noch eine Neuigkeit senden), ein wartender nicht. Wiederholt: dieselbe Rückgabe.
--   Seiteneffekt: UPDATE agent.runs. Tests: tests/db/core/test_fn_run_collect.sql
-- agent.fn_run_take_uncollected(p) — Antworten, die niemand abgeholt hat, für das Senden durch den Dienst vergeben
--   Eingabe p: {}. Rückgabe {ok:true, runs:[{run_id, chat_id, lang, output, failed}]}, älteste zuerst. Ende vor runtime.uncollected_after_s bis
--   runtime.uncollected_until_s Sekunden, echter Chat, der noch derselben Person gehört. Nach lost nur eine Neuigkeit: Antwort fertig oder danach noch etwas gespeichert.
--   Vermerkt collected_by kern vor dem Senden, jede Antwort geht also höchstens einmal hinaus.
--   Seiteneffekt: UPDATE agent.runs.
-- agent.fn_run_answer(p_run) — Text eines Laufs für den Nutzer: output bei done, core.run.card_open, solange er auf seine Karte
--   wartet (er macht nach dem Tipp weiter), sonst ein fester Satz nach agent.fn_run_saved
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_run_answer(p_run agent.runs)
RETURNS text LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF p_run.state = 'done' THEN
        RETURN COALESCE(p_run.output, '');
    END IF;
    RETURN core.fn_ui_text(
        CASE WHEN p_run.state = 'waiting' THEN 'core.run.card_open' ELSE CASE agent.fn_run_saved(jsonb_build_object('run_id', p_run.run_id))->>'saved'
            WHEN 'all' THEN 'core.run.interrupted_saved'
            WHEN 'partly' THEN 'core.run.interrupted_partly'
            WHEN 'unclear' THEN 'core.run.interrupted_unclear'
            ELSE CASE WHEN p_run.error_code = 'interrupted' THEN 'core.run.interrupted' ELSE 'core.dispatch.no_answer' END END END,
        agent.fn_run_sender(p_run.chat_id)->>'lang');
END;
$$;

CREATE OR REPLACE FUNCTION agent.fn_run_collect(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_id     uuid;
    v_run    agent.runs%ROWTYPE;
    v_lost   boolean := COALESCE((p->>'lost')::boolean, false);
    v_output text;
    v_error  text;
    v_events jsonb := '[]'::jsonb;
BEGIN
    IF pg_input_is_valid(COALESCE(p->>'run_id', ''), 'uuid') THEN
        v_id := (p->>'run_id')::uuid;
    END IF;
    SELECT * INTO v_run FROM agent.runs WHERE run_id = v_id AND kind = 'agent' AND parent_run_id IS NULL AND deliver = 'poll';
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'not_found');
    END IF;
    IF v_run.state IN ('running', 'waiting') AND NOT v_lost THEN
        RETURN jsonb_build_object('ok', true, 'final', false, 'state', v_run.state);
    END IF;

    -- Ab hier gilt nur der Stand unter der Sperre: Sonst sprächen beide (agent.fn_run_take_uncollected vermerkt dazwischen), oder eine
    -- Antwort ginge ohne Vermerk hinaus (der Lauf endet dazwischen) und käme später noch einmal.
    SELECT * INTO v_run FROM agent.runs WHERE run_id = v_id FOR UPDATE;

    IF v_run.state IN ('running', 'waiting') THEN
        IF v_run.state = 'running' THEN
            -- Schreibt der Lauf gerade, gilt der Beginn dieses Vorgangs: Sein COMMIT fehlt im Text unten und zählt so später als Neuigkeit
            -- (created_at von write_finished ist der Beginn der Schreib-Transaktion, also womöglich vor jetzt).
            UPDATE agent.runs SET collected_by = 'lost', collected_at = COALESCE((
                SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM agent.run_steps w WHERE w.run_id = s.run_id AND w.ref = s.ref AND w.kind = 'write_finished')
                            THEN s.created_at END
                  FROM agent.fn_run_chain(v_id) c JOIN agent.run_steps s ON s.run_id = c.run_id
                 WHERE s.kind = 'write_started' ORDER BY s.created_at DESC, s.seq DESC LIMIT 1), now())
             WHERE run_id = v_id;
        END IF;
        RETURN jsonb_build_object('ok', true, 'final', true, 'state', v_run.state, 'output', agent.fn_run_answer(v_run),
                                  'error', 'kern_unreachable', 'events', v_events);
    END IF;

    IF v_run.state = 'done' THEN
        SELECT s.code INTO v_error FROM agent.run_steps s
         WHERE s.run_id = v_id AND s.kind = 'error' AND s.name = 'refused' ORDER BY s.seq DESC LIMIT 1;
    ELSE
        v_error := COALESCE(v_run.error_code, 'expired');
    END IF;
    IF v_run.collected_by = 'kern' THEN
        v_output := 'NO_REPLY';
    ELSE
        -- sender_unlinked: Der Chat gehört nicht mehr der Person, die gefragt hat.
        v_output := CASE WHEN v_error = 'sender_unlinked' THEN 'NO_REPLY' ELSE agent.fn_run_answer(v_run) END;
        SELECT COALESCE(jsonb_agg(jsonb_build_object(
                   'package', split_part(s.name, ':', 1),
                   'area_all_skipped', COALESCE(s.content->'area_all_skipped' = 'true'::jsonb, false)) ORDER BY s.created_at, s.seq), '[]'::jsonb)
          INTO v_events
          FROM agent.fn_run_chain(v_id) c JOIN agent.run_steps s ON s.run_id = c.run_id
         WHERE s.kind = 'write_finished' AND s.ok AND s.content->'area_completed_now' = 'true'::jsonb;
        UPDATE agent.runs SET collected_at = now(), collected_by = 'caller' WHERE run_id = v_id AND collected_by IS DISTINCT FROM 'caller';
    END IF;
    RETURN jsonb_build_object('ok', true, 'final', true, 'state', v_run.state, 'output', v_output, 'error', v_error, 'events', v_events);
END;
$$;

CREATE OR REPLACE FUNCTION agent.fn_run_take_uncollected(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_run    agent.runs%ROWTYPE;
    v_sender jsonb;
    v_runs   jsonb := '[]'::jsonb;
    v_from   timestamptz := now() - make_interval(secs => core.fn_config_require('core', 'runtime', 'uncollected_until_s')::int);
    v_to     timestamptz := now() - make_interval(secs => core.fn_config_require('core', 'runtime', 'uncollected_after_s')::int);
BEGIN
    FOR v_run IN
        SELECT r.* FROM agent.runs r
         WHERE r.kind = 'agent' AND r.deliver = 'poll' AND r.parent_run_id IS NULL AND r.chat_id ~ '^[0-9]+$'
           AND r.finished_at BETWEEN v_from AND v_to
           AND r.collected_by IS DISTINCT FROM 'caller' AND r.collected_by IS DISTINCT FROM 'kern'   -- so passt runs_uncollected_idx
           AND r.error_code IS DISTINCT FROM 'sender_unlinked'
           AND (r.collected_by IS NULL OR r.state = 'done' OR EXISTS (
                SELECT 1 FROM agent.fn_run_chain(r.run_id) c JOIN agent.run_steps s ON s.run_id = c.run_id
                 WHERE s.kind = 'write_finished' AND s.ok AND s.created_at > r.collected_at))
         ORDER BY r.finished_at, r.run_id
           FOR UPDATE OF r SKIP LOCKED
    LOOP
        v_sender := agent.fn_run_sender(v_run.chat_id);
        CONTINUE WHEN v_run.person_id IS DISTINCT FROM v_sender->>'person_id';
        UPDATE agent.runs SET collected_at = now(), collected_by = 'kern' WHERE run_id = v_run.run_id;
        v_runs := v_runs || jsonb_build_object('run_id', v_run.run_id, 'chat_id', v_run.chat_id, 'lang', v_sender->>'lang',
                                               'output', agent.fn_run_answer(v_run), 'failed', v_run.state <> 'done');
    END LOOP;
    RETURN jsonb_build_object('ok', true, 'runs', v_runs);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_run_answer(agent.runs) FROM public;
REVOKE ALL ON FUNCTION agent.fn_run_collect(jsonb) FROM public;
REVOKE ALL ON FUNCTION agent.fn_run_take_uncollected(jsonb) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION agent.fn_run_answer(agent.runs) FROM context_ro;
        REVOKE ALL ON FUNCTION agent.fn_run_collect(jsonb) FROM context_ro;
        REVOKE ALL ON FUNCTION agent.fn_run_take_uncollected(jsonb) FROM context_ro;
    END IF;
END $$;
