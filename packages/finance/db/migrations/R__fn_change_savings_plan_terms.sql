-- ============================================================
-- fn_change_savings_plan_terms (INTERNAL HELPER — not tool-facing) -- Betrag oder Ausfuehrungstag eines Sparplans: an Ort und Stelle oder teilen?
--   Reihenfolge: gleicher Tag und nichts sonst -> no_change; eine geplante Aenderung ist gemeint -> sie wird korrigiert
--   (fn_change_planned_savings_plan, mit neuem Tag fn_change_owned_terms); noch nichts gebucht oder faellig und kein spaeterer Tag genannt
--   -> die erste Zeile wird korrigiert (fn_change_owned_recurring); sonst teilt der Aufrufer.
--   Eingabe: p_plan_id, p_from (genannter Tag, NULL = keiner), p_amount (positiv), p_unit/p_interval (genannter Rhythmus), p_dom (neuer
--   Einzeltag, geprueft), p_days (rohe Kalender-Antwort), p_user_unit/p_user_interval (Rhythmus des Plans, wie ihn der Nutzer nennt). Neuer Rhythmus, p_days oder Betrag <= 0 -> NULL (Aufrufer).
--   Rueckgabe: NULL = nichts Besonderes, der Aufrufer macht normal weiter
--   | {ok:true, go:true, effective_from} neuer Tag im laufenden Plan: der Aufrufer teilt ab diesem Tag (erste Ausfuehrung am neuen Tag;
--     ohne p_from der erste Monat, dessen alte Ausfuehrung noch nicht erledigt ist)
--   | {ok:true, recurring_payment_id, planned_from (erster Termin der Korrektur), previous_amount, effective_from, ...}: geschrieben.
--     effective_from ist der gespeicherte Beginn vor der Korrektur: Mit ihm nimmt das Schreiben nach der Karte denselben Weg.
--   Der neue Tag gilt nie rueckwirkend: Laege die erste Ausfuehrung damit vor heute, beginnt er mit dem naechsten.
--   | {ok:false, ...}: no_change, off_calendar, day_not_monthly, planned_change und Ablehnungen der Helfer.
--   Gerufen von fn_set_savings_plan. Tests: tests/db/finance/test_fn_change_savings_plan_terms.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_change_savings_plan_terms(
    p_plan_id int, p_from date, p_amount numeric, p_unit finance.schedule_unit, p_interval smallint, p_dom smallint, p_days text,
    p_user_unit finance.schedule_unit, p_user_interval smallint)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_today DATE := core.fn_today();
    v_plan  finance.savings_plans%ROWTYPE;
    v_rp    finance.recurring_payments%ROWTYPE;
    v_tgt   JSONB;
    v_res   JSONB;
    v_sched JSONB;
    v_eff   DATE;
    v_old   NUMERIC;
    v_past  BOOLEAN := false;
BEGIN
    SELECT * INTO v_plan FROM finance.savings_plans WHERE id = p_plan_id;
    SELECT * INTO v_rp FROM finance.recurring_payments WHERE id = v_plan.recurring_payment_id;
    IF p_days IS NOT NULL OR p_amount <= 0 OR COALESCE(p_unit, p_user_unit) <> p_user_unit OR COALESCE(p_interval, p_user_interval) <> p_user_interval THEN
        RETURN NULL;
    END IF;

    IF p_dom IS NOT NULL THEN
        IF v_rp.schedule_days_of_month IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'day_not_monthly',
                'reason', 'This savings plan runs on several fixed days of the month (' || array_to_string(v_rp.schedule_days_of_month, ', ')
                       || '), so there is no single day to move. Nothing was changed. For one execution per month pass schedule_unit month and schedule_interval 1 together with the day.');
        END IF;
        v_res := finance.fn_recurring_day_reject(v_rp.id, p_dom);
        IF v_res IS NOT NULL THEN
            RETURN v_res;
        END IF;
        -- Verglichen wird mit dem Glied, das am genannten Tag gilt; ein Tag vor einer geplanten Aenderung ist eine Rueckfrage, kein "laeuft schon so"
        v_tgt := finance.fn_recurring_change_target(v_rp.id, p_from);
        IF NOT (v_tgt->>'ok')::boolean THEN
            RETURN v_tgt || jsonb_build_object('reason', replace(v_tgt->>'reason', 'effective_from', 'valid_from'));
        END IF;
        IF p_dom = (v_tgt->>'dom')::int THEN
            p_dom := NULL;
            IF p_amount IS NULL THEN
                RETURN finance.fn_savings_plan_no_change(p_plan_id, (v_tgt->>'id')::int);
            END IF;
        END IF;
    END IF;

    IF p_dom IS NULL THEN
        IF p_amount IS NULL THEN
            RETURN NULL;
        END IF;
        IF p_unit IS NULL AND p_interval IS NULL THEN
            v_res := finance.fn_change_planned_savings_plan(p_plan_id, p_from, p_amount);
            IF v_res IS NOT NULL THEN
                RETURN v_res || jsonb_build_object('effective_from', v_res->'planned_from');
            END IF;
        END IF;
    ELSE
        v_eff := (v_tgt->>'eff')::date;
        v_sched := finance.fn_resolve_plan_day(v_plan.depot_id, p_user_unit, p_user_interval, p_dom,
                       GREATEST(v_today, p_from, v_eff, CASE WHEN v_rp.predecessor_id IS NULL THEN v_rp.valid_from END), NULL);
        IF (v_sched->>'ok')::boolean IS DISTINCT FROM true THEN
            RETURN v_sched;
        END IF;
        -- Liegt der neue Tag im Monat der ersten Ausfuehrung schon hinter uns, waere die Korrektur rueckwirkend
        SELECT finance.fn_schedule_first_occurrence(date_trunc('month', finance.fn_schedule_first_from(r.first_payment_date, r.schedule_interval, r.schedule_unit,
                   r.schedule_day_of_month, r.schedule_days_of_month, r.valid_from))::date, 1, 'month', p_dom, NULL) < v_today
          INTO v_past FROM finance.recurring_payments r WHERE r.id = (v_tgt->>'id')::int;
    END IF;

    IF v_eff IS NOT NULL AND v_past IS NOT TRUE THEN   -- sonst teilt der Aufrufer ab dem naechsten neuen Tag
        SELECT abs(r.amount) INTO v_old FROM finance.recurring_payments r WHERE r.id = (v_tgt->>'id')::int;
        v_res := finance.fn_change_owned_terms(v_rp.id, v_eff, sign(v_rp.amount) * p_amount, NULL, NULL, p_dom);
    ELSIF v_rp.predecessor_id IS NULL AND finance.fn_recurring_last_done(v_rp.id) IS NULL AND COALESCE(p_from <= v_rp.valid_from, true)
          AND NOT EXISTS (SELECT 1 FROM finance.fn_schedule_occurrences(v_rp.first_payment_date, v_rp.schedule_interval, v_rp.schedule_unit,
                              v_rp.schedule_day_of_month, v_rp.schedule_days_of_month, v_rp.valid_from, v_today - 1)) THEN
        IF p_dom IS NULL AND p_amount = abs(v_rp.amount) THEN
            RETURN NULL;
        END IF;
        v_eff := v_rp.valid_from;
        v_old := abs(v_rp.amount);
        v_res := finance.fn_change_owned_recurring(v_rp.id, NULL, sign(v_rp.amount) * p_amount, NULL, NULL, p_dom);
        IF v_past AND (v_res->>'ok')::boolean THEN   -- noch nichts gelaufen: der Plan beginnt mit dem naechsten neuen Tag
            IF v_rp.valid_to <= (v_sched->>'first')::date THEN
                RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'no payment left';
            END IF;
            UPDATE finance.recurring_payments SET valid_from = (v_sched->>'first')::date, first_payment_date = (v_sched->>'first')::date, valid_to = v_rp.valid_to WHERE id = v_rp.id;
        END IF;
    ELSIF p_dom IS NULL THEN
        RETURN NULL;
    ELSE
        v_eff := (v_sched->>'first')::date;
        v_res := finance.fn_plan_day_shift(v_rp.id, v_eff, p_dom);
        IF p_from IS NULL AND NOT (v_res->>'ok')::boolean THEN
            v_eff := (v_res->>'first_free_date')::date;
        END IF;
        RETURN jsonb_build_object('ok', true, 'go', true, 'effective_from', v_eff);
    END IF;
    -- pausiert gibt es keinen offenen Termin: dann der erste des Rasters
    RETURN finance.fn_plan_correction_answer(v_res, (SELECT COALESCE(finance.fn_recurring_first_due(r.id), finance.fn_schedule_first_from(r.first_payment_date,
                   r.schedule_interval, r.schedule_unit, r.schedule_day_of_month, r.schedule_days_of_month, GREATEST(r.valid_from, v_today)))
                   FROM finance.recurring_payments r WHERE r.id = finance.fn_recurring_current((v_res->>'recurring_payment_id')::int, GREATEST(v_eff, v_today))), v_old)
        || jsonb_build_object('effective_from', v_eff);
EXCEPTION WHEN SQLSTATE 'LA002' THEN
    RETURN jsonb_build_object('ok', false, 'code', 'no_payment_left', 'last_valid_day', v_rp.valid_to - 1,
        'reason', 'Nothing was changed: the first execution on the new day would be ' || (v_sched->>'first') || ', after the plan ends (last valid day '
               || (v_rp.valid_to - 1) || '). Set a later end first (valid_to).');
END;
$$;

-- ============================================================
-- fn_savings_plan_no_change (READ HELPER, STABLE) -- Antwort "laeuft schon so" mit Rhythmus und Betrag
--   Eingabe: p_plan_id, p_rp_id (Glied, mit dem verglichen wurde). Rueckgabe: {ok:false, code:'no_change', rhythm, amount_per_execution, monthly_amount, reason}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_savings_plan_no_change(p_plan_id int, p_rp_id int)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT jsonb_build_object('ok', false, 'code', 'no_change', 'rhythm', l.label, 'amount_per_execution', abs(r.amount),
                'monthly_amount', abs(r.monthly_equivalent),
                'reason', 'Nothing to change: savings plan "' || sp.name || '" is already stored as ' || l.label || CASE WHEN r.valid_from > core.fn_today() THEN ' from ' || r.valid_from ELSE '' END || ' with '
                       || to_char(abs(r.amount), 'FM999999990D00') || ' ' || a.currency || ' per execution = '
                       || to_char(abs(r.monthly_equivalent), 'FM999999990D00') || ' per month. Tell the user it already runs that way; do not offer a change. '
                       || 'Only if the user named another day of the month: call again with schedule_day_of_month.')
              FROM finance.recurring_payments r
              JOIN finance.accounts a ON a.id = r.account_id
              JOIN finance.savings_plans sp ON sp.id = p_plan_id
             CROSS JOIN LATERAL (SELECT finance.fn_schedule_label(r.schedule_unit, r.schedule_interval, r.schedule_day_of_month, r.schedule_days_of_month) AS label) l
             WHERE r.id = p_rp_id);
END;
$$;

-- ============================================================
-- fn_resolve_plan_day (READ HELPER, STABLE) -- fn_resolve_plan_schedule mit einem genannten Einzeltag
--   Ohne p_dom dasselbe wie dort (erste Ausfuehrung = p_from). Mit p_dom ist die erste Ausfuehrung der erste solche Tag ab p_from: Ein Tag
--   ausserhalb eines festen Bank-Kalenders bekommt so die Ablehnung mit next_possible_date. Monatsletzter (-1/-2) geht bei festem Kalender
--   nie, auch wenn er im Februar zufaellig ein Kalendertag waere.
--   Eingabe wie fn_resolve_plan_schedule, p_from = Stichtag. Rueckgabe: deren Felder, dazu first (erste Ausfuehrung); schedule_day_of_month = p_dom.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_resolve_plan_day(p_depot_id int, p_unit finance.schedule_unit, p_interval smallint, p_dom smallint, p_from date, p_days text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_first DATE := CASE WHEN p_dom IS NULL THEN p_from ELSE finance.fn_schedule_first_occurrence(p_from, 1, 'month', p_dom, NULL) END;
    v_res   JSONB;
BEGIN
    IF p_dom IS NOT NULL AND p_unit <> 'month' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'day_not_monthly',
            'reason', 'A day of the month only fits a monthly rhythm (schedule_unit month). Nothing was changed.');
    END IF;
    v_res := finance.fn_resolve_plan_schedule(p_depot_id, p_unit, p_interval, NULL, v_first, p_days);
    IF p_dom < 0 AND (v_res->>'ok')::boolean AND jsonb_typeof(v_res->'calendar') = 'array' AND jsonb_array_length(v_res->'calendar') > 0 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'off_calendar',
            'reason', 'This bank executes savings plans only on these days of the month: '
                   || (SELECT string_agg(d, ', ') FROM jsonb_array_elements_text(v_res->'calendar') d) || '. Ask the user which of them to use.');
    END IF;
    RETURN v_res || jsonb_build_object('first', v_first)
        || CASE WHEN p_dom IS NOT NULL AND (v_res->>'ok')::boolean THEN jsonb_build_object('schedule_day_of_month', p_dom) ELSE '{}'::jsonb END;
END;
$$;

-- ============================================================
-- fn_plan_day_shift (READ HELPER, STABLE) -- reine Tag-Verlegung im Monatsrhythmus: geht der neue Tag schon im Monat von p_from?
--   Jeder Monat behaelt genau eine Ausfuehrung (fn_recurring_day_shift ab dem Monatsersten). Ist die alte Ausfuehrung des Uebergangsmonats
--   gebucht oder uebersprungen, oder beginnt der Plan in diesem Monat, gaebe es zwei: Ablehnung mit dem Folgemonat.
--   Eingabe: p_rp_id, p_from (erste Ausfuehrung am neuen Tag), p_dom.
--   Rueckgabe: {ok:true, pure (false: keine Verlegung)} | {ok:false, code:'day_shift_booked', reason, first_free_date}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_plan_day_shift(p_rp_id int, p_from date, p_dom smallint)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_start DATE;
    v_begin DATE;
    v_last  DATE;
BEGIN
    SELECT s.start_date INTO v_start FROM finance.fn_recurring_day_shift(p_rp_id, date_trunc('month', p_from)::date, p_dom) s;
    IF v_start IS NULL THEN
        RETURN '{"ok":true,"pure":false}'::jsonb;
    END IF;
    SELECT r.valid_from INTO v_begin FROM finance.recurring_payments r WHERE r.id = p_rp_id;
    SELECT max(d) INTO v_last FROM (
        SELECT max(recurring_due_date) AS d FROM finance.transactions WHERE recurring_payment_id = p_rp_id
        UNION ALL
        SELECT max(due_date) FROM finance.recurring_payment_skips WHERE recurring_payment_id = p_rp_id) x;
    IF v_start <= v_begin OR v_last >= v_start THEN
        RETURN jsonb_build_object('ok', false, 'code', 'day_shift_booked',
            'reason', 'The execution of this month at the old day is already booked, skipped or is the first one '
                   || 'of the plan, so the new day cannot apply in the same month without a second execution. '
                   || 'Choose the first execution in the next month as effective date.',
            'first_free_date', finance.fn_schedule_first_occurrence(
                (date_trunc('month', GREATEST(v_last, v_start)) + interval '1 month')::date, 1, 'month', p_dom, NULL));
    END IF;
    RETURN '{"ok":true,"pure":true}'::jsonb;
END;
$$;

-- ============================================================
-- fn_plan_pause_reject (READ HELPER, STABLE) -- "ab <Tag> pausieren": Eine Pause beginnt immer heute
--   Wie code pause_period in fn_set_recurring_payment, aber mit den Regeln des Sparplans: Ein Ende muss eine offene Ausfuehrung einschliessen.
--   Kommt bis zum genannten Tag keine mehr, wirkt die Pause ab heute genauso.
--   Eingabe: p_rp_id, p_from. Rueckgabe: {ok:false, code:'pause_period', reason}; NULL, wenn p_from nicht nach heute liegt.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_plan_pause_reject(p_rp_id int, p_from date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_next DATE := finance.fn_recurring_next_open(p_rp_id, core.fn_today());
    v_end  DATE := finance.fn_recurring_last_valid_day(p_rp_id);
    v_plan DATE;   -- geplante Aenderung nach p_from: Der Kopf haette vor diesem Ende keine Ausfuehrung
BEGIN
    IF p_from <= core.fn_today() THEN
        RETURN NULL;
    END IF;
    SELECT r.valid_from INTO v_plan FROM finance.recurring_payments r
     WHERE r.id = finance.fn_recurring_lineage_head(p_rp_id) AND r.valid_from > core.fn_today()
       AND finance.fn_schedule_first_from(r.first_payment_date, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month, r.schedule_days_of_month, r.valid_from) >= p_from;
    RETURN jsonb_build_object('ok', false, 'code', 'pause_period',
        'reason', 'A pause always starts today; nothing was changed. '
               || CASE WHEN v_end < p_from THEN 'The plan already ends before that day (last valid day ' || v_end || '), so no pause is needed.'
                       WHEN COALESCE(v_next >= p_from, true) THEN 'No execution comes before ' || p_from || ', so pausing now has the same effect: offer it and call again with only status paused.'
                       WHEN p_from = core.fn_today() + 1 THEN 'An execution is due today: book or skip it first, then pause with only status paused.'
                       WHEN v_plan IS NOT NULL THEN 'A change of the plan is already entered from ' || v_plan || '. Ask whether to drop it; if yes, first set amount and day back to what applies before it with valid_from = '
                            || v_plan || ', then, as a separate step, only valid_to = ' || (p_from - 1) || ' (last day the plan still runs).'
                       ELSE 'Offer to let the plan run until then and end: call again with only valid_to = ' || (p_from - 1) || ' (last day it still runs).' END
               || ' It can run again later: status active with valid_from = the day it runs again, as a separate step with its own card.'
               || CASE WHEN v_end >= p_from THEN ' The current end ' || v_end || ' is replaced; once it runs again, set it again if it should still apply.' ELSE '' END);
END;
$$;

-- ============================================================
-- fn_plan_restart_pending (READ HELPER, STABLE) -- eingetragener, noch nicht begonnener Neustart eines Sparplans
--   Ein aktives Glied mit Beginn nach heute, dessen Vorgaenger pausiert ist oder schon vorher endet, mit denselben Bedingungen
--   (sonst ist es eine geplante Aenderung und darf nicht mit dem Neustart wegfallen), und an dem nichts erledigt ist.
--   Eingabe: p_rp_id (beliebiges Glied). Rueckgabe: Kennung des Glieds; NULL = keiner.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_plan_restart_pending(p_rp_id int)
RETURNS int LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT r.id FROM finance.recurring_payments r JOIN finance.recurring_payments pr ON pr.id = r.predecessor_id
             WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id)) AND r.status = 'active' AND r.valid_from > core.fn_today()
               AND (r.valid_to IS NULL OR r.valid_to > r.valid_from) AND (pr.status = 'paused' OR pr.valid_to < r.valid_from) AND finance.fn_recurring_same_terms(r.id, pr.id)
               AND COALESCE(finance.fn_recurring_last_done(r.id) < r.valid_from - 1, true)
             ORDER BY r.valid_from LIMIT 1);
END;
$$;

-- ============================================================
-- fn_plan_restart_reject (READ HELPER, STABLE) -- Sperre: solange ein Neustart eingetragen ist, geht nur ein neuer Starttag oder pausieren
--   Betrag, Rhythmus, Tag oder Ende beziehen sich dann auf zwei Abschnitte; statt zu raten lehnt der Bot ab und nennt den Weg.
--   Eingabe: p_rp_id, p_status, p_from (genannter Tag oder heute), p_terms (Betrag, Rhythmus, Tag oder Ende genannt).
--   Rueckgabe: {ok:false, code:'restart_pending', reason, restart_from, runs_until?} | NULL = erlaubt.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_plan_restart_reject(p_rp_id int, p_status finance.payment_status, p_from date, p_terms boolean)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_start DATE;
    v_until DATE;   -- letzter Tag des Abschnitts, der heute noch laeuft; NULL = pausiert
BEGIN
    SELECT r.valid_from, CASE WHEN pr.status = 'active' AND pr.valid_to > core.fn_today() THEN pr.valid_to - 1 END INTO v_start, v_until
      FROM finance.recurring_payments r JOIN finance.recurring_payments pr ON pr.id = r.predecessor_id
     WHERE r.id = finance.fn_plan_restart_pending(p_rp_id);
    IF v_start IS NULL OR (p_status IS NULL AND NOT p_terms) OR (p_status = 'paused' AND p_from <= core.fn_today())
       OR (p_status = 'active' AND (v_until IS NULL OR p_from > v_until)) THEN
        RETURN NULL;
    END IF;
    RETURN jsonb_strip_nulls(jsonb_build_object('ok', false, 'code', 'restart_pending', 'restart_from', v_start, 'runs_until', v_until,
        'reason', 'Nothing was changed: the plan ' || CASE WHEN v_until IS NULL THEN 'is paused' ELSE 'runs until ' || v_until END || ' and is entered to run again from ' || v_start
               || '. Until then only these work, each as its own step: another restart day (status active with valid_from'
               || CASE WHEN v_until IS NULL THEN ', or without it to run again now' ELSE ' after ' || v_until || '; valid_from = ' || (v_until + 1) || ' lets it run on without a gap' END
               || ') or pausing now (only status paused, which also drops the restart). '
               || CASE WHEN v_until IS NULL THEN 'For another amount, rhythm, day or end: first pause, then change it, then enter the restart again.' ELSE 'Amount, rhythm, day or end can change once it runs again.' END || ' Tell the user and offer what fits.'));
END;
$$;
