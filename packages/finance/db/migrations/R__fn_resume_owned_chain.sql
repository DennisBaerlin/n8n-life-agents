-- ============================================================
-- fn_resume_owned_chain (INTERNAL HELPER — not tool-facing) -- Vertrag wieder aktiv: seine Beitrags-Kette laeuft wieder
--   Nur den Status zu setzen ergaebe "aktiv", aber nie wieder faellig. Drei Lagen:
--   * beendet -> neues Glied ab p_from (fn_restart_recurring_chain): mit dem Betrag, der beim Beenden galt; lag der Stichtag einer mit
--     dem Vertrag gekuendigten Aenderung bis p_from, gilt ihr Betrag, spaetere entfallen. Termine der Zwischenzeit werden nie faellig.
--     Alte Glieder bleiben, wie sie sind.
--   * noch nicht beendet, der Vertrag war aber nicht aktiv (pausiert oder zu einem kuenftigen Tag gekuendigt) -> das Ende entfaellt,
--     eine geplante Aenderung kommt wie geplant. Nach einer Pause werden ihre Termine nicht nachgefordert (fn_resume_recurring_chain).
--   * lief schon -> nichts; ein Vertragsende bleibt.
--   Eingabe: p_rp_id (beliebiges Glied), p_was_active (Status des Vertrags vor dem Aufruf), p_from (Neustart einer an diesem Tag
--   beendeten Kette, Default heute).
--   Rueckgabe: {ok:true, resumed, recurring_payment_id (Kopf danach); nach einem Neustart previous_id, dropped [Stichtage], from
--   (Beginn des neuen Glieds); lifted (letzter Tag des entfallenen Endes, nur wenn es eins gab); skipped [Termine der Pause]}
--   | {ok:false, reason}: nichts geschrieben.
--   Gerufen von fn_set_insurance, fn_set_pension und fn_set_savings_plan (dort nur beendete Plaene: ein geplantes Ende bleibt, die
--   Pause setzt fn_resume_plan_chain fort); Karte und Antwort dazu: fn_resumed_chain_fold.
--   Tests: tests/db/finance/test_fn_set_insurance.sql, test_fn_set_pension_contribution.sql (je ab R1),
--   test_fn_set_savings_plan_reactivate.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_resume_owned_chain(p_rp_id int, p_was_active boolean, p_from date DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_today DATE  := core.fn_today();
    v_from  DATE  := COALESCE(p_from, v_today);
    v_head  INT   := finance.fn_recurring_lineage_head(p_rp_id);
    v_res   JSONB := '{"ok":true,"resumed":false}'::jsonb;
    v_pause JSONB;
BEGIN
    IF finance.fn_recurring_chain_ended(v_head, v_from) THEN
        v_res := finance.fn_restart_recurring_chain(v_head, v_from);
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
            RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'chain could not be restarted';   -- entfernte Aenderungen zurueckholen
        END IF;
        RETURN v_res || jsonb_build_object('resumed', true, 'from',
                   (SELECT r.valid_from FROM finance.recurring_payments r WHERE r.id = (v_res->>'recurring_payment_id')::int));
    END IF;
    IF NOT p_was_active THEN
        v_res := jsonb_strip_nulls(jsonb_build_object('ok', true, 'resumed', true, 'lifted', finance.fn_recurring_last_valid_day(v_head)));
        PERFORM finance.fn_set_recurring_chain_end(v_head, NULL);
    END IF;
    v_pause := finance.fn_resume_recurring_chain(v_head, v_today);
    RETURN v_res || jsonb_build_object('recurring_payment_id', v_head, 'skipped', v_pause->'skipped')
        || CASE WHEN (v_pause->>'resumed')::int > 0 THEN '{"resumed":true}'::jsonb ELSE '{}'::jsonb END;
EXCEPTION WHEN SQLSTATE 'FN001' THEN
    RETURN v_res;
END;
$$;

-- ============================================================
-- fn_resumed_chain_fold (READ HELPER, STABLE) -- was Karte und Antwort nach fn_resume_owned_chain sagen
--   Eingabe: p_resume (Rueckgabe von fn_resume_owned_chain), p_chg (Rueckgabe der Beitragsaenderung im selben Aufruf, NULL = keine),
--   p_new_end (true: im selben Aufruf ist ein neues Ende genannt, dann keine Zeile zum entfallenen).
--   Rueckgabe: {first_due (naechste offene Abbuchung), first_due_amount (ihr Betrag, positiv), later_planned, card_lines (uebersprungene
--   Termine, entfallene Aenderungen, entfallenes Ende, was noch geplant ist)}; {} wenn nichts wieder aufgenommen wurde.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_resumed_chain_fold(p_resume jsonb, p_chg jsonb, p_new_end boolean)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_today DATE  := core.fn_today();
    v_from  DATE  := GREATEST(v_today, (p_resume->>'from')::date);   -- ein Neustart in der Zukunft ist selbst keine geplante Aenderung
    v_head  INT   := COALESCE(p_chg->>'recurring_payment_id', p_resume->>'recurring_payment_id')::int;
    v_due   DATE  := finance.fn_recurring_next_open(v_head, v_today);
    v_later JSONB;
    v_lines JSONB;
BEGIN
    IF (p_resume->>'resumed')::boolean IS DISTINCT FROM true THEN
        RETURN '{}'::jsonb;
    END IF;
    -- hat sich der Beitrag geaendert, kennt seine Rueckgabe das Spaetere schon
    v_later := CASE WHEN p_chg ? 'effective_from' THEN p_chg ELSE finance.fn_recurring_later_planned(v_head, v_from) END;
    SELECT finance.fn_recurring_resume_note(COALESCE(p_resume->'skipped', '[]'::jsonb), COALESCE(p_resume->'dropped', '[]'::jsonb), abs(r.amount), a.currency)
      INTO v_lines
      FROM finance.recurring_payments r JOIN finance.accounts a ON a.id = r.account_id
     WHERE r.id = finance.fn_recurring_current(v_head, v_from);
    IF p_resume ? 'lifted' AND NOT p_new_end THEN
        v_lines := v_lines || jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.insurance_end_lifted',
                       'params', jsonb_build_object('date', jsonb_build_object('kind', 'date', 'value', p_resume->'lifted'))));
    END IF;
    RETURN jsonb_strip_nulls(jsonb_build_object('first_due', v_due, 'first_due_amount', (SELECT abs(r.amount) FROM finance.recurring_payments r
                                                 WHERE v_due IS NOT NULL AND r.id = finance.fn_recurring_current(v_head, v_due)),
               'later_planned', v_later->'later_planned', 'card_lines', v_lines || COALESCE(v_later->'card_lines', '[]'::jsonb)));
END;
$$;
