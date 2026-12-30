-- ============================================================
-- fn_resume_recurring_chain (INTERNAL HELPER — not tool-facing)
--   Setzt eine pausierte Zahlung ab p_from (heute) fort. Termine aus der Pause werden nicht nachgefordert: Offene Termine vom
--   Pausenbeginn (recurring_payments.paused_since, der Tag des Pausierens zaehlt mit) bis zum Tag vor p_from kommen in
--   recurring_payment_skips (paused = true). Ein schon vor der Pause offener Termin bleibt offen.
--   Angefasst werden nur pausierte Glieder: alle nicht beendeten, beendete nur aus der jetzigen Pause (gleiches paused_since wie
--   das am Tag p_from gueltige pausierte Glied; ist die Zahlung an p_from beendet, wie der Kopf). So bleibt das Glied einer frueheren
--   Pause pausiert, waehrend eine Pause ueber eine geplante Aenderung hinweg beide Glieder erfasst. Ohne Pausenbeginn (vor dem Feld pausiert) gelten alle offenen
--   Termine nach dem letzten erledigten als Pause.
--   Eingabe: p_rp_id (beliebiges Glied), p_from. Rueckgabe: {resumed (Zahl der fortgesetzten Glieder), skipped [ISO-Daten]};
--   resumed 0 = es war nichts pausiert, nichts geschrieben.
--   Gerufen von fn_set_recurring_payment, fn_resume_plan_chain und fn_resume_owned_chain.
--   Tests: tests/db/finance/test_fn_resume_recurring_chain.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_resume_recurring_chain(p_rp_id int, p_from date)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    r         RECORD;
    v_pause   DATE;
    v_done    DATE := finance.fn_recurring_last_done(p_rp_id);
    v_n       INT  := 0;
    v_skipped DATE[] := '{}';
    v_new     DATE[];
BEGIN
    SELECT x.paused_since INTO v_pause FROM finance.recurring_payments x
     WHERE x.status = 'paused'
       AND CASE WHEN finance.fn_recurring_chain_ended(p_rp_id, p_from) THEN x.id = finance.fn_recurring_lineage_head(p_rp_id)
                ELSE x.id IN (SELECT finance.fn_recurring_lineage(p_rp_id)) AND x.valid_from <= p_from AND (x.valid_to IS NULL OR x.valid_to > p_from) END;

    FOR r IN SELECT x.id, COALESCE(x.paused_since, GREATEST(x.valid_from, v_done + 1)) AS since
               FROM finance.recurring_payments x
              WHERE x.id IN (SELECT finance.fn_recurring_lineage(p_rp_id)) AND x.status = 'paused'
                AND (x.valid_to IS NULL OR x.valid_to > p_from OR x.paused_since = v_pause)
              ORDER BY x.valid_from, x.id LOOP
        UPDATE finance.recurring_payments SET status = 'active' WHERE id = r.id;
        v_n := v_n + 1;
        WITH s AS (
            INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date, paused)
            SELECT o.recurring_payment_id, o.due_date, true FROM finance.fn_recurring_due_open(r.since, p_from - 1) o
             WHERE o.recurring_payment_id = r.id
            RETURNING due_date
        )
        SELECT array_agg(s.due_date) INTO v_new FROM s;
        v_skipped := v_skipped || COALESCE(v_new, '{}');
    END LOOP;
    RETURN jsonb_build_object('resumed', v_n, 'skipped',
        COALESCE((SELECT jsonb_agg(d ORDER BY d) FROM unnest(v_skipped) d), '[]'::jsonb));
END;
$$;

-- ============================================================
-- fn_resume_plan_chain (INTERNAL HELPER — not tool-facing) -- Raten-Kette eines Sparplans ab heute fortsetzen
--   fn_resume_recurring_chain mit Schlusspruefung: kaeme danach keine Ausfuehrung mehr, rollt ein Savepoint zurueck.
--   Eingabe: p_rp_id, p_paused (der Plan selbst ist nicht aktiv; ohne das und ohne pausiertes Glied entfaellt die Pruefung, „aktiv“
--   mit Notiz auf einen laufenden Plan ist kein Fortsetzen). Rueckgabe: {ok:true, resumed, skipped} | {ok:false,
--   code:'no_payment_left', reason, last_valid_day}. Gerufen von fn_set_savings_plan.
--   Tests: tests/db/finance/test_fn_resume_recurring_chain.sql (R12)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_resume_plan_chain(p_rp_id int, p_paused boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_res JSONB;
BEGIN
    v_res := finance.fn_resume_recurring_chain(p_rp_id, core.fn_today());
    IF (p_paused OR (v_res->>'resumed')::int > 0) AND finance.fn_recurring_next_open(p_rp_id, core.fn_today()) IS NULL THEN
        RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'no payment left';
    END IF;
    RETURN v_res || '{"ok":true}';
EXCEPTION WHEN SQLSTATE 'LA002' THEN
    RETURN jsonb_build_object('ok', false, 'code', 'no_payment_left',
        'reason', 'Nothing was changed: no execution would be left before the plan ends (last valid day '
               || finance.fn_recurring_last_valid_day(p_rp_id) || '). Set a later end first (valid_to), then resume it.',
        'last_valid_day', finance.fn_recurring_last_valid_day(p_rp_id));
END;
$$;

-- ============================================================
-- fn_resume_recurring_from (INTERNAL HELPER — not tool-facing) -- „laeuft wieder ab <Tag in der Zukunft>“ zum alten Betrag
--   Bis p_from bleibt die Zahlung pausiert. Massgeblich ist das am Tag p_from gueltige, nicht leere Glied, sonst das naechste danach:
--   schon aktiv -> {ok:false, code 'already_active', active_from}; beginnt es an p_from oder spaeter -> es und alle spaeteren werden
--   aktiv; sonst wird es dort geteilt (fn_split_recurring_payment), der hintere Teil und alle spaeteren werden aktiv. Ein Nachfolger (geplante Aenderung) wird dafuer geloest und an das neue Glied gehaengt (UNIQUE auf
--   predecessor_id); Besitzer haengen am Kopf und bleiben dort.
--   Neuer Tag, beendete Zahlung und vorgezogener Neustart: fn_resume_recurring_terms.
--   Eingabe: p_rp_id (beliebiges Glied einer an p_from nicht beendeten Kette), p_from.
--   Rueckgabe: {ok:true, recurring_payment_id (Kopf danach), split, previous_id (nur split)} | {ok:false, ...}, auch aus den
--   Split-Guards; der Aufrufer rollt dann zurueck.
--   Tests: tests/db/finance/test_fn_resume_recurring_chain.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_resume_recurring_from(p_rp_id int, p_from date)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_ids   INT[] := ARRAY(SELECT finance.fn_recurring_lineage(p_rp_id));
    v_link  finance.recurring_payments%ROWTYPE;
    v_prev  finance.recurring_payments%ROWTYPE;
    v_next  INT;
    v_new   INT;
    v_since DATE;
    v_res   JSONB;
BEGIN
    SELECT * INTO v_link FROM finance.recurring_payments x
     WHERE x.id = ANY (v_ids) AND (x.valid_to IS NULL OR (x.valid_to > p_from AND x.valid_to > x.valid_from))
     ORDER BY x.valid_from, x.id LIMIT 1;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'This payment has already ended on ' || p_from || '.');
    END IF;

    IF v_link.status = 'active' THEN
        v_since := v_link.valid_from;
        v_prev  := v_link;
        LOOP
            SELECT x.* INTO v_prev FROM finance.recurring_payments x
             WHERE x.id = v_prev.predecessor_id AND x.status = 'active' AND x.valid_to = v_since AND x.valid_to > x.valid_from;
            EXIT WHEN NOT FOUND;
            v_since := v_prev.valid_from;
        END LOOP;
        RETURN jsonb_build_object('ok', false, 'code', 'already_active', 'active_from', v_since,
            'reason', CASE WHEN v_since <= core.fn_today() THEN 'This payment is already running (since ' || v_since || ').'
                           ELSE 'This payment is already set to run from ' || v_since || '.' END
                   || ' Nothing was changed. ' || CASE WHEN p_from < v_since
                          THEN 'It has not started yet; to let it start earlier, delete it and create it again with the earlier first payment.'
                          ELSE 'To let it start only on ' || p_from || ', pause it first, then resume it from that date.' END);
    END IF;

    IF v_link.valid_from >= p_from THEN
        UPDATE finance.recurring_payments SET status = 'active'
         WHERE id = ANY (v_ids) AND status = 'paused' AND valid_from >= v_link.valid_from;
        RETURN jsonb_build_object('ok', true, 'recurring_payment_id', finance.fn_recurring_lineage_head(p_rp_id), 'split', false);
    END IF;

    UPDATE finance.recurring_payments SET predecessor_id = NULL WHERE predecessor_id = v_link.id RETURNING id INTO v_next;
    v_res := finance.fn_split_recurring_payment(v_link.id, p_from, NULL, NULL, NULL, NULL, NULL, NULL, NULL);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
        RETURN v_res;
    END IF;
    v_new := (v_res->>'recurring_payment_id')::int;
    UPDATE finance.recurring_payments SET predecessor_id = v_new WHERE id = v_next;
    UPDATE finance.recurring_payments SET status = 'active'
     WHERE id = v_new OR (id = ANY (v_ids) AND status = 'paused' AND valid_from > v_link.valid_from);
    RETURN jsonb_build_object('ok', true, 'recurring_payment_id', finance.fn_recurring_lineage_head(v_new), 'split', true,
                              'previous_id', v_link.id);
END;
$$;

-- ============================================================
-- fn_resume_plan_from (INTERNAL HELPER — not tool-facing) -- Raten-Kette eines Sparplans ab p_from wieder laufen lassen
--   Ein eingetragener, noch nicht begonnener Neustart (fn_plan_restart_pending) faellt vorher ganz weg: Verschoben bliebe sein altes Glied als
--   wirkungslose geplante Aenderung in der Kette. Danach je nach Lage beendet, ab heute oder ab einem spaeteren Tag.
--   Eingabe: p_rp_id, p_from (ab heute). Rueckgabe: Felder des gerufenen Helfers mit recurring_payment_id (Kopf danach), resumed, from
--   | {ok:false, ...}, nichts geschrieben: no_payment_left, already_active, restart_pending (eine geplante Aenderung haengt am Neustart).
--   Gerufen von fn_set_savings_plan. Tests: tests/db/finance/test_fn_resume_plan_from.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_resume_plan_from(p_rp_id int, p_from date)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_old  INT := finance.fn_plan_restart_pending(p_rp_id);
    v_new  INT;
    v_head INT := finance.fn_recurring_lineage_head(p_rp_id);
    v_res  JSONB;
BEGIN
    IF v_old IS NOT NULL THEN
        v_head := (finance.fn_delete_planned_change(v_old)->>'recurring_payment_id')::int;
        IF v_head IS NULL THEN
            v_res := jsonb_build_object('ok', false, 'code', 'restart_pending',
                'reason', 'Nothing was changed: a restart and a later change of the plan are both entered. Offer to pause the plan first (only status paused), then resume it from the new day in a second step.');
            RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'resume rejected';
        END IF;
    END IF;
    v_res := CASE WHEN finance.fn_recurring_chain_ended(v_head, p_from) THEN finance.fn_resume_owned_chain(v_head, false, p_from)
                  WHEN p_from > core.fn_today() THEN finance.fn_resume_recurring_from(v_head, p_from)
                  ELSE finance.fn_resume_plan_chain(v_head, true) || jsonb_build_object('recurring_payment_id', v_head) END;
    IF (v_res->>'ok')::boolean AND finance.fn_recurring_next_open((v_res->>'recurring_payment_id')::int, p_from) IS NULL THEN
        v_res := jsonb_build_object('ok', false, 'code', 'no_payment_left', 'last_valid_day', finance.fn_recurring_last_valid_day(v_head),
            'reason', 'Nothing was changed: no execution would be left from ' || p_from || ' on (last valid day '
                   || finance.fn_recurring_last_valid_day(v_head) || '). Set a later end first (valid_to), then resume it.');
    END IF;
    IF v_res->>'code' = 'already_active' AND (v_res->>'active_from')::date <= core.fn_today() THEN
        v_res := v_res || jsonb_build_object('reason', 'Nothing was changed: the plan is running. For a gap until ' || p_from
                     || ' make two steps, each with its own card: first only valid_to = the last day it should still run, then status active with valid_from = ' || p_from || '.');
    END IF;
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
        RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'resume rejected';
    END IF;
    -- schliesst der Neustart lueckenlos an ein laufendes Glied mit denselben Bedingungen an, laeuft dieses einfach weiter
    SELECT r.id INTO v_new FROM finance.recurring_payments r JOIN finance.recurring_payments pr ON pr.id = r.predecessor_id
     WHERE r.id = (v_res->>'recurring_payment_id')::int AND r.valid_from > core.fn_today() AND pr.status = 'active' AND pr.valid_to = r.valid_from AND finance.fn_recurring_same_terms(r.id, pr.id);
    IF FOUND THEN v_res := (v_res - 'previous_id') || jsonb_build_object('recurring_payment_id', finance.fn_delete_planned_change(v_new)->'recurring_payment_id'); END IF;
    RETURN jsonb_build_object('from', p_from) || v_res || '{"resumed":true}'::jsonb;
EXCEPTION WHEN SQLSTATE 'LA002' THEN
    RETURN v_res;
END;
$$;

-- ============================================================
-- fn_restart_recurring_chain (INTERNAL HELPER — not tool-facing) -- eine am Tag p_from beendete Zahlung laeuft wieder
--   Neues Glied ab p_from ueber fn_reopen_recurring_payment; die Luecke wird nie faellig, alte Glieder behalten Ende und Status.
--   Gekuendigte Aenderungen (leere Glieder), deren Stichtag nach dem Start liegt, werden vorher vom Ende der Kette her entfernt
--   (fn_delete_planned_change); ein Stichtag davor ist schon eingetreten, sein Betrag gilt weiter.
--   Neuer Tag p_dom (Monats-Rhythmus): Start aus fn_recurring_day_start, sonst bekaeme der Monat der letzten Rate zwei.
--   Eingabe: p_rp_id (Kopf), p_from, p_amount signed und p_dom (NULL = unveraendert); beide gelten nur fuer das neue Glied.
--   Rueckgabe: {ok:true, recurring_payment_id, previous_id, dropped [Stichtage]} | {ok:false, reason} aus fn_reopen_recurring_payment.
--   Tests: tests/db/finance/test_fn_resume_recurring_chain.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_restart_recurring_chain(p_rp_id int, p_from date, p_amount numeric DEFAULT NULL, p_dom smallint DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_head    finance.recurring_payments%ROWTYPE;
    v_from    DATE := p_from;
    v_gone    JSONB;
    v_dropped JSONB := '[]'::jsonb;
    v_res     JSONB;
BEGIN
    SELECT * INTO v_head FROM finance.recurring_payments WHERE id = p_rp_id FOR UPDATE;
    IF v_head.schedule_unit = 'month' AND p_dom IS NOT NULL
       AND p_dom IS DISTINCT FROM COALESCE(v_head.schedule_day_of_month, extract(day FROM v_head.first_payment_date)::smallint) THEN
        v_from := finance.fn_recurring_day_start(p_rp_id, p_from);
    END IF;

    WHILE v_head.predecessor_id IS NOT NULL AND v_head.valid_to <= v_head.valid_from AND v_head.valid_from > v_from LOOP
        v_gone := finance.fn_delete_planned_change(v_head.id);
        EXIT WHEN v_gone IS NULL;
        v_dropped := v_dropped || jsonb_build_array(v_gone->'planned_from');
        SELECT * INTO v_head FROM finance.recurring_payments WHERE id = (v_gone->>'recurring_payment_id')::int;
    END LOOP;

    v_res := finance.fn_reopen_recurring_payment(v_head.id, v_from);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
        RETURN v_res;
    END IF;
    UPDATE finance.recurring_payments
       SET amount                 = COALESCE(p_amount, amount),
           schedule_day_of_month  = COALESCE(p_dom, schedule_day_of_month),
           schedule_days_of_month = CASE WHEN p_dom IS NULL THEN schedule_days_of_month END
     WHERE id = (v_res->>'recurring_payment_id')::int;
    RETURN v_res || jsonb_build_object('previous_id', v_head.id, 'dropped', v_dropped);
END;
$$;

-- ============================================================
-- fn_resume_recurring_terms (INTERNAL HELPER — not tool-facing) -- wieder aufnehmen, wenn Beginn oder Tag eines Glieds neu entsteht
--   Drei Faelle, sonst NULL (nichts geschrieben; der Aufrufer setzt einfach fort):
--   1. an p_from beendet -> fn_restart_recurring_chain.
--   2. Luecke: p_from liegt nach dem Ende und vor einem schon eingetragenen Neustart -> dessen Beginn wandert nach vorn; Betrag, Tag,
--      Ende und eine Aenderung danach bleiben, soweit p_amount/p_dom nichts anderes sagen. Ein Anker hinter dem Beginn geht um ganze
--      Perioden zurueck (eine Tag-Aenderung am Neustart legt ihn auf dessen ersten Termin), nie vor den ersten Monat der Zahlung. Ist
--      dort schon ein Termin erledigt: code already_active. Ein Glied ohne Vorgaenger ist eine noch nicht begonnene Zahlung, keine Luecke.
--   3. neuer Tag p_dom, waehrend das am Tag p_from geltende (sonst das naechste) Glied pausiert ist -> neues Glied ab
--      fn_recurring_day_start: erster neuer Tag ab p_from, ausser der Monat hatte seine Rate schon vor der Pause. Nicht ueber
--      fn_recurring_day_shift: Dessen Beginn (der fruehere der beiden Tage) laege vor p_from.
--   Neuer Tag vor einer geplanten Aenderung -> code has_successor. Kein Platz bis zum Ende -> code no_payment_left; ein neues Ende
--   p_to (exklusiv) ist dabei eingerechnet und darf hinter dem bisherigen liegen.
--   Eingabe: p_rp_id (beliebiges Glied), p_from (>= heute), p_amount signed, p_dom, p_to (NULL = unveraendert).
--   Rueckgabe: {ok:true, recurring_payment_id (Kopf danach), skipped, dropped, previous_id (nur neues Glied)} | {ok:false, ...}, dann rollt
--   der Aufrufer zurueck. Gerufen von fn_set_recurring_payment.
--   Tests: tests/db/finance/test_fn_resume_recurring_chain.sql, test_prop_reactivate_vs_preview.sql (A5)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_resume_recurring_terms(p_rp_id int, p_from date, p_amount numeric, p_dom smallint, p_to date)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_link   finance.recurring_payments%ROWTYPE;
    v_moves  BOOLEAN;
    v_gap    BOOLEAN;
    v_next   DATE;
    v_start  DATE;
    v_end    DATE;
    v_anchor DATE;
    v_dom    SMALLINT;
    v_step   INTERVAL;
    v_id     INT;
    v_res    JSONB := '{}'::jsonb;
BEGIN
    IF finance.fn_recurring_chain_ended(p_rp_id, p_from) THEN
        RETURN finance.fn_restart_recurring_chain(p_rp_id, p_from, p_amount, p_dom);
    END IF;
    SELECT * INTO v_link FROM finance.recurring_payments x
     WHERE x.id IN (SELECT finance.fn_recurring_lineage(p_rp_id)) AND (x.valid_to IS NULL OR (x.valid_to > p_from AND x.valid_to > x.valid_from))
     ORDER BY x.valid_from, x.id LIMIT 1;
    v_moves := v_link.schedule_unit = 'month' AND p_dom IS NOT NULL
               AND p_dom IS DISTINCT FROM COALESCE(v_link.schedule_day_of_month, extract(day FROM v_link.first_payment_date)::smallint);
    v_gap   := v_link.valid_from > p_from AND v_link.predecessor_id IS NOT NULL;
    IF NOT v_gap AND NOT (v_moves AND v_link.status = 'paused') THEN
        RETURN NULL;
    END IF;

    SELECT s.valid_from INTO v_next FROM finance.recurring_payments s WHERE s.predecessor_id = v_link.id;
    IF v_moves AND v_next IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'has_successor', 'successor_valid_from', v_next,
            'reason', 'A planned change from ' || v_next || ' follows, so the debit day cannot be changed while resuming. Nothing was changed. '
                   || 'Resume the payment without a new day, or first remove the planned change.');
    END IF;
    IF v_gap AND (EXISTS (SELECT 1 FROM finance.transactions t WHERE t.recurring_payment_id = v_link.id AND t.recurring_due_date IS NOT NULL)
                  OR EXISTS (SELECT 1 FROM finance.recurring_payment_skips s WHERE s.recurring_payment_id = v_link.id)) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'already_active', 'active_from', v_link.valid_from,
            'reason', 'This payment is already set to run from ' || v_link.valid_from || ' and a payment of it is already booked or skipped, '
                   || 'so its start cannot be moved. Nothing was changed.');
    END IF;

    v_start  := finance.fn_recurring_day_start(p_rp_id, p_from);
    v_anchor := v_link.first_payment_date;
    v_end    := CASE WHEN v_next IS NULL THEN COALESCE(p_to, v_link.valid_to) ELSE v_link.valid_to END;   -- Kette: das Ende verteilt der Aufrufer
    IF v_moves THEN
        v_anchor := finance.fn_schedule_first_occurrence(date_trunc('month', v_anchor)::date, 1, 'month', p_dom, NULL);
        v_end    := COALESCE(p_to, (SELECT s.valid_to FROM finance.fn_recurring_day_shift(v_link.id, p_from, p_dom) s), v_link.valid_to);
    END IF;
    IF v_gap THEN
        v_dom  := CASE WHEN v_link.schedule_unit = 'month' THEN COALESCE(p_dom, v_link.schedule_day_of_month) END;
        SELECT GREATEST(v_start, min(CASE WHEN v_dom IS NOT NULL THEN date_trunc('month', x.first_payment_date)::date ELSE x.first_payment_date END))
          INTO v_start FROM finance.recurring_payments x WHERE x.id IN (SELECT finance.fn_recurring_lineage(p_rp_id));
        IF NOT v_moves THEN
            v_start := LEAST(v_start, v_link.valid_from);
        END IF;
        v_step := v_link.schedule_interval * ('1 ' || v_link.schedule_unit)::interval;
        WHILE v_anchor > v_start LOOP
            v_anchor := CASE WHEN v_dom IS NULL THEN (v_anchor - v_step)::date
                             ELSE finance.fn_schedule_first_occurrence((date_trunc('month', v_anchor) - v_step)::date, 1, 'month', v_dom, NULL) END;
        END LOOP;
    ELSE
        v_start := GREATEST(v_start, LEAST(v_link.valid_from, v_anchor));   -- noch nicht begonnen: der Startmonat bleibt, nur der Tag wandert
    END IF;
    IF v_end <= v_start THEN
        RETURN jsonb_build_object('ok', false, 'code', 'no_payment_left', 'last_valid_day', v_end - 1,
            'reason', 'Nothing was changed: no payment would be left from ' || v_start || ' on (last valid day ' || (v_end - 1)
                   || '). Ask the user until when it should run and pass that end date (valid_to).');
    END IF;

    -- Vor dem Schnitt fortsetzen: danach waere das alte Glied beendet, und ohne Pausenbeginn fehlten seine Termine auf der Karte
    IF NOT v_gap AND p_from <= core.fn_today() THEN
        v_res := finance.fn_resume_recurring_chain(p_rp_id, p_from);
    END IF;
    IF v_gap OR v_link.valid_from >= v_start THEN
        v_id := v_link.id;
    ELSE
        UPDATE finance.recurring_payments SET valid_to = v_end WHERE id = v_link.id AND valid_to <= v_start;   -- das Glied reicht bis zum Schnitt
        v_res := v_res || finance.fn_split_recurring_payment(v_link.id, v_start, NULL, NULL, NULL, p_dom, NULL, NULL, v_end, '{}')
                       || jsonb_build_object('previous_id', v_link.id);
        IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
            RETURN v_res;
        END IF;
        v_id := (v_res->>'recurring_payment_id')::int;
    END IF;
    UPDATE finance.recurring_payments
       SET valid_from             = v_start,
           valid_to               = v_end,
           first_payment_date     = v_anchor,
           amount                 = COALESCE(p_amount, amount),
           schedule_day_of_month  = COALESCE(p_dom, schedule_day_of_month),
           schedule_days_of_month = CASE WHEN p_dom IS NULL THEN schedule_days_of_month END
     WHERE id = v_id;

    IF v_gap OR p_from > core.fn_today() THEN   -- was davor liegt, bleibt pausiert oder beendet
        UPDATE finance.recurring_payments SET status = 'active'
         WHERE id IN (SELECT finance.fn_recurring_lineage(v_id)) AND status = 'paused' AND valid_from >= v_start;
    END IF;
    RETURN v_res || jsonb_build_object('ok', true, 'recurring_payment_id', finance.fn_recurring_lineage_head(v_id));
END;
$$;

-- ============================================================
-- fn_recurring_next_open (READ HELPER, STABLE) -- naechster offener Termin der ganzen Zahlung ab einem Tag
--   Erster Termin >= p_from ueber alle aktiven Glieder, nicht gebucht und nicht uebersprungen. Nicht ueber fn_recurring_due_open:
--   Die rechnet jede Zahlung im Bestand durch, nicht nur diese Kette. Anders als
--   fn_recurring_next_due (nur der Kopf, auch pausiert) und fn_recurring_first_due (eine Zeile, auch ueberfaellige Termine).
--   Eingabe: p_rp_id (beliebiges Glied), p_from. Rueckgabe: date; NULL = es kommt kein Termin mehr (Suchfenster je Glied: zwei
--   Perioden und ein Monat ab seinem Beginn bzw. p_from).
--   Tests: tests/db/finance/test_fn_resume_recurring_chain.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_next_open(p_rp_id int, p_from date)
RETURNS date LANGUAGE sql STABLE AS $$
    SELECT min(o.d)
      FROM finance.recurring_payments r
     CROSS JOIN LATERAL finance.fn_recurring_link_dates(r.id, GREATEST(p_from, r.first_payment_date)) o(d)
     WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id)) AND r.status = 'active'
       -- clone-lint: ok fn_recurring_due_open rechnet jede aktive Zahlung durch, hier zaehlt nur diese Kette (rund 1 s statt 1 ms bei 300 Zahlungen)
       AND NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.recurring_payment_id = r.id AND t.recurring_due_date = o.d)
       AND NOT EXISTS (SELECT 1 FROM finance.recurring_payment_skips s WHERE s.recurring_payment_id = r.id AND s.due_date = o.d);
$$;

-- ============================================================
-- fn_recurring_resume_note (READ HELPER, IMMUTABLE) -- Kartenzeilen beim Fortsetzen
--   p_skipped = uebersprungene Termine (ISO; ab fuenf die ersten drei und die Zahl der weiteren), p_dropped = Stichtage entfallener
--   geplanter Aenderungen (eine Zeile, auch bei mehreren), p_amount/p_currency = Betrag, der danach gilt (nur mit p_dropped gelesen).
--   Rueckgabe: jsonb-Array {kind:'note', value: finance.note.recurring_*, params}; leer, wenn beide leer sind.
--   Tests: tests/db/finance/test_fn_resume_recurring_chain.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_resume_note(
    p_skipped jsonb, p_dropped jsonb DEFAULT '[]'::jsonb, p_amount numeric DEFAULT NULL, p_currency text DEFAULT NULL)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN jsonb_array_length(p_skipped) = 0 THEN '[]'::jsonb ELSE jsonb_build_array(jsonb_build_object('kind', 'note',
               'value', CASE WHEN jsonb_array_length(p_skipped) > 4 THEN 'finance.note.recurring_skipped_more' ELSE 'finance.note.recurring_skipped' END,
               'params', jsonb_build_object('n', jsonb_array_length(p_skipped) - 3, 'dates', jsonb_build_object('kind', 'list', 'value',
                   (SELECT jsonb_agg(jsonb_build_object('kind', 'date', 'value', d) ORDER BY i)
                      FROM jsonb_array_elements_text(p_skipped) WITH ORDINALITY x(d, i) WHERE i <= CASE WHEN jsonb_array_length(p_skipped) > 4 THEN 3 ELSE 4 END))))) END
        || CASE WHEN jsonb_array_length(p_dropped) = 0 THEN '[]'::jsonb ELSE jsonb_build_array(jsonb_build_object('kind', 'note',
               'value', CASE WHEN jsonb_array_length(p_dropped) > 1 THEN 'finance.note.recurring_changes_dropped' ELSE 'finance.note.recurring_change_dropped' END,
               'params', jsonb_build_object('amount', jsonb_build_object('kind', 'money', 'value', p_amount, 'currency', p_currency))
                   || CASE WHEN jsonb_array_length(p_dropped) > 1
                           THEN jsonb_build_object('dates', jsonb_build_object('kind', 'list', 'value',
                                    (SELECT jsonb_agg(jsonb_build_object('kind', 'date', 'value', d) ORDER BY d) FROM jsonb_array_elements_text(p_dropped) d)))
                           ELSE jsonb_build_object('date', jsonb_build_object('kind', 'date', 'value', p_dropped->0)) END)) END;
$$;
