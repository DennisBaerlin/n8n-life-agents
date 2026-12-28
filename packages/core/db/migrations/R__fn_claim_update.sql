-- ============================================================
-- agent.fn_claim_update(p) — die nächste Arbeit aus dem Eingang übernehmen (agent.tg_updates)
--   Eingabe p: genau eins von {chat_id} (nächste Nachricht dieses Chats) oder {update_id} (dieser Knopf-Tipp), dazu again?.
--   Rückgabe {ok:true, action:process, update_id (führende Zeile), update, merged_update_ids, attempts, result? (aus einem früheren Versuch)}
--     | {ok:true, action:wait, wait_ms} (das Bündel kann noch wachsen) | {ok:true, action:none, reason? busy (der Chat arbeitet noch)}.
--   Bündel = Kette ab der ältesten offenen Nachricht: derselbe Absender, kein Befehl dazwischen, Ankunft höchstens runtime.burst_gap_ms und
--   Sendezeit höchstens runtime.burst_sent_gap_s auseinander, insgesamt höchstens runtime.burst_max_ms. Die erste Lücke beendet es. Darum hängt
--   das Ergebnis nicht davon ab, wie lange der vorige Lauf dauerte, und nach einem Stillstand verschmilzt nichts Altes. Gewartet wird, bis
--   burst_gap_ms seit der ersten und burst_quiet_ms seit der jüngsten Nachricht vorbei sind. Zusammenlegen: agent.fn_merge_ingress_updates;
--   update.update_id ist dann die der frühesten Datei, gerechnet wird immer mit update_id.
--   Nach einem Absturz zurückgestellt: genau dasselbe Bündel, ohne Warten.
--   again:true (Wiederholung, weil auf den ersten Aufruf keine Antwort kam): gibt auch heraus, was schon in Arbeit ist und noch keinen Lauf hat,
--   ohne den Versuch neu zu zählen. Nur für den, der sicher weiß, dass sonst niemand daran arbeitet.
--   Seiteneffekt: UPDATE agent.tg_updates; Sperre je Chat bis zum Ende der Transaktion.
--   Tests: tests/db/core/test_fn_tg_updates.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_claim_update(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_chat  text := p->>'chat_id';
    v_tap   bigint := (p->>'update_id')::bigint;
    v_again boolean := COALESCE((p->>'again')::boolean, false);
    v_none  CONSTANT jsonb := '{"ok":true,"action":"none"}';
    v_row   agent.tg_updates%ROWTYPE;
    v_ids   bigint[];
    v_now   timestamptz;
    v_young timestamptz;
    v_gap   interval;
    v_max   interval;
    v_sent  interval;
    v_wait  interval;
BEGIN
    IF (v_chat IS NULL) = (v_tap IS NULL) THEN
        RAISE EXCEPTION 'fn_claim_update: exactly one of chat_id and update_id is required';
    END IF;
    IF v_tap IS NOT NULL THEN
        SELECT * INTO v_row FROM agent.tg_updates WHERE update_id = v_tap AND kind = 'callback'
           AND (state = 'new' OR (v_again AND state = 'working' AND run_id IS NULL)) FOR UPDATE;
    ELSE
        PERFORM pg_advisory_xact_lock(hashtext('agent.tg_updates'), hashtext(v_chat));
        SELECT * INTO v_row FROM agent.tg_updates WHERE chat_id = v_chat AND kind = 'message' AND state = 'working' AND lead_id = update_id;
        IF NOT FOUND THEN
            SELECT * INTO v_row FROM agent.tg_updates WHERE chat_id = v_chat AND kind = 'message' AND state = 'new' ORDER BY update_id LIMIT 1;
        ELSIF NOT v_again OR v_row.run_id IS NOT NULL THEN
            RETURN v_none || '{"reason":"busy"}';
        END IF;
    END IF;
    IF v_row.update_id IS NULL THEN
        RETURN v_none;
    END IF;

    IF v_row.lead_id IS NOT NULL THEN
        SELECT array_agg(update_id) INTO v_ids FROM agent.tg_updates WHERE lead_id = v_row.lead_id AND state = v_row.state;
    ELSIF v_row.burst = 'solo' THEN
        v_ids := ARRAY[v_row.update_id];
    ELSE
        v_gap := core.fn_config_require('core', 'runtime', 'burst_gap_ms')::int * interval '1 millisecond';
        v_max := core.fn_config_require('core', 'runtime', 'burst_max_ms')::int * interval '1 millisecond';
        v_sent := make_interval(secs => core.fn_config_require('core', 'runtime', 'burst_sent_gap_s')::int);
        v_now := clock_timestamp();
        WITH chain AS (
            SELECT u.update_id, u.received_at, u.sent_at,
                   lag(u.received_at) OVER w AS prev_received, lag(u.sent_at) OVER w AS prev_sent
              FROM agent.tg_updates u
             WHERE u.chat_id = v_chat AND u.kind = 'message' AND u.state = 'new' AND u.lead_id IS NULL
               AND u.from_id = v_row.from_id AND u.burst <> 'solo'
               AND NOT EXISTS (SELECT 1 FROM agent.tg_updates s
                                WHERE s.chat_id = v_chat AND s.kind = 'message' AND s.state = 'new' AND s.burst = 'solo' AND s.update_id < u.update_id)
            WINDOW w AS (ORDER BY u.update_id)
        ), counted AS (
            SELECT c.update_id, c.received_at,
                   count(*) FILTER (WHERE c.received_at - c.prev_received > v_gap OR c.sent_at - c.prev_sent > v_sent
                                       OR c.received_at > v_row.received_at + v_max) OVER (ORDER BY c.update_id) AS gaps
              FROM chain c
        )
        SELECT array_agg(update_id), max(received_at) INTO v_ids, v_young FROM counted WHERE gaps = 0;
        v_wait := GREATEST(v_gap - (v_now - v_row.received_at),
            CASE WHEN v_now - v_row.received_at < v_max
                 THEN core.fn_config_require('core', 'runtime', 'burst_quiet_ms')::int * interval '1 millisecond' - (v_now - v_young) END);
        IF v_wait > interval '0' THEN
            RETURN jsonb_build_object('ok', true, 'action', 'wait', 'wait_ms', ceil(extract(epoch FROM v_wait) * 1000)::int);
        END IF;
    END IF;

    v_row.attempts := v_row.attempts + (v_row.state = 'new')::int;
    UPDATE agent.tg_updates SET state = 'working', lead_id = v_row.update_id, attempts = v_row.attempts, claimed_at = clock_timestamp()
     WHERE update_id = ANY (v_ids);
    RETURN (SELECT jsonb_build_object('ok', true, 'action', 'process', 'update_id', v_row.update_id,
                       'update', agent.fn_merge_ingress_updates(jsonb_agg(u.payload ORDER BY u.message_id, u.update_id)),
                       'merged_update_ids', jsonb_agg(u.update_id ORDER BY u.message_id, u.update_id), 'attempts', v_row.attempts)
              FROM agent.tg_updates u WHERE u.update_id = ANY (v_ids))
        || CASE WHEN v_row.result IS NULL THEN '{}' ELSE jsonb_build_object('result', v_row.result) END;
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_claim_update(jsonb) FROM public;
