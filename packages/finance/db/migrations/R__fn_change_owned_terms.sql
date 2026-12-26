-- ============================================================
-- fn_change_owned_terms (INTERNAL HELPER — not tool-facing) -- fn_change_owned_recurring fuer Ketten mit geplanten Aenderungen
--   Korrigiert die gemeinte geplante Aenderung (fn_recurring_change_target) und laesst keine wirkungslose zurueck:
--   * Hat das letzte Glied danach denselben Betrag und dieselben Termine wie sein lueckenlos anschliessender Vorgaenger, entfernt es
--     fn_delete_planned_change. Es sperrte sonst jede fruehere Aenderung. Ein Glied mit Buchung bleibt stehen.
--   * Endet die Zahlung vor einer geplanten Aenderung (leeres Glied am Kopf), faellt diese vorher weg; sonst traefe die Aenderung
--     das leere Glied und wirkte nie.
--   Args und Vorzeichen wie fn_change_owned_recurring. Rueckgabe: deren Felder (effective_from = Stichtag, auch wenn das Glied danach
--   entfaellt), dazu first_due (nur wenn es entfiel: erster Termin ab dem Stichtag), earlier_planned und later_planned (was vor bzw. nach dem
--   Stichtag kommt, als Text fuer die Antwort) und
--   card_lines (entfallene Aenderungen und jede, die bestehen bleibt, auch vor dem Stichtag,
--   dort nur mit anderem Betrag oder anderen Terminen als davor) | {ok:false, ...}: nichts geschrieben, auch das Aufraeumen am Kopf ist zurueckgerollt (SQLSTATE FN001).
--   Gerufen von fn_set_loan, fn_set_insurance, fn_set_pension. Das Sparziel bleibt bei fn_change_owned_recurring: Seine Rate rechnet
--   die DB neu, einen Betrag "doch wie vorher" nennt dort niemand zu einem Stichtag.
--   Tests: tests/db/finance/test_fn_change_owned_terms.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_change_owned_terms(
    p_rp_id int, p_eff_from date, p_amount numeric, p_interval smallint, p_unit finance.schedule_unit, p_dom smallint)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    h         finance.recurring_payments%ROWTYPE;
    pr        finance.recurring_payments%ROWTYPE;
    v_id      INT := finance.fn_recurring_lineage_head(p_rp_id);
    v_tgt     JSONB;
    v_from    DATE;   -- Beginn der gemeinten Aenderung vor der Korrektur (ein neuer Tag verschiebt ihn)
    v_first   DATE;
    v_until   DATE;
    v_gone    JSONB;
    v_dropped JSONB := '[]'::jsonb;
    v_res     JSONB;
    v_before  JSONB;
    v_earlier TEXT;
    v_eff     DATE;   -- ab hier gilt eine Aenderung noch als geplant
BEGIN
    LOOP
        SELECT * INTO h FROM finance.recurring_payments WHERE id = v_id;
        EXIT WHEN h.predecessor_id IS NULL OR h.valid_from <= core.fn_today() OR h.valid_to IS NULL OR h.valid_to > h.valid_from;
        v_gone := finance.fn_delete_planned_change(v_id);
        EXIT WHEN v_gone IS NULL;
        v_dropped := v_dropped || jsonb_build_array(v_gone->'planned_from');
        v_id := (v_gone->>'recurring_payment_id')::int;
    END LOOP;

    v_tgt := finance.fn_recurring_change_target(v_id, p_eff_from);
    IF NOT (v_tgt->>'ok')::boolean THEN
        v_res := v_tgt;
        RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'change target refused';
    END IF;
    v_from := (v_tgt->>'eff')::date;
    v_res  := finance.fn_change_owned_recurring(v_id, COALESCE(p_eff_from, v_from), p_amount, p_interval, p_unit, p_dom);
    IF (v_res->>'ok')::boolean IS DISTINCT FROM true THEN
        RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'change refused';
    END IF;
    v_id := (v_res->>'recurring_payment_id')::int;

    IF v_from IS NOT NULL AND NOT (v_res->>'split')::boolean THEN
        v_first := finance.fn_recurring_first_due((v_tgt->>'id')::int);
        LOOP
            SELECT * INTO h  FROM finance.recurring_payments WHERE id = v_id;
            SELECT * INTO pr FROM finance.recurring_payments WHERE id = h.predecessor_id;
            v_until := (h.valid_from + 3 * h.schedule_interval * ('1 ' || h.schedule_unit)::interval)::date;
            EXIT WHEN pr.id IS NULL OR h.valid_from <= core.fn_today() OR pr.valid_to IS DISTINCT FROM h.valid_from
                   OR h.amount <> pr.amount OR h.status <> pr.status OR h.account_id <> pr.account_id
                   OR ARRAY(SELECT finance.fn_schedule_occurrences(h.first_payment_date, h.schedule_interval, h.schedule_unit, h.schedule_day_of_month,
                                h.schedule_days_of_month, h.valid_from, v_until))
                      IS DISTINCT FROM
                      ARRAY(SELECT finance.fn_schedule_occurrences(pr.first_payment_date, pr.schedule_interval, pr.schedule_unit, pr.schedule_day_of_month,
                                pr.schedule_days_of_month, h.valid_from, v_until));
            v_gone := finance.fn_delete_planned_change(v_id);
            EXIT WHEN v_gone IS NULL;
            v_id := (v_gone->>'recurring_payment_id')::int;
        END LOOP;
        IF NOT EXISTS (SELECT 1 FROM finance.recurring_payments WHERE id = (v_tgt->>'id')::int) THEN
            v_dropped := v_dropped || jsonb_build_array(v_from);
            v_res     := v_res || jsonb_strip_nulls(jsonb_build_object('first_due', v_first));
        END IF;
        v_res := v_res || jsonb_build_object('recurring_payment_id', v_id);
    END IF;

    v_gone := finance.fn_recurring_later_planned(v_id, (v_res->>'effective_from')::date);
    v_eff := GREATEST(core.fn_today(), finance.fn_recurring_last_done(v_id));
    SELECT jsonb_agg(l.line ORDER BY c.valid_from), string_agg(c.label, ', ' ORDER BY c.valid_from)
      INTO v_before, v_earlier
      FROM finance.fn_recurring_planned_changes(v_id, v_eff) c
      JOIN jsonb_array_elements(finance.fn_recurring_later_planned(v_id, v_eff)->'card_lines') l(line)
        ON (l.line #>> '{params,date,value}')::date = c.valid_from
     WHERE c.valid_from < (v_res->>'effective_from')::date AND c.kind <> 'none';   -- 20 -> 20 aendert nichts
    SELECT v_res || (v_gone - 'card_lines') || jsonb_strip_nulls(jsonb_build_object('earlier_planned', v_earlier)) || jsonb_build_object('card_lines',
               finance.fn_recurring_resume_note('[]'::jsonb, v_dropped, abs(r.amount), a.currency)
               || COALESCE(v_before, '[]'::jsonb) || COALESCE(v_gone->'card_lines', '[]'::jsonb))
      INTO v_res
      FROM finance.recurring_payments r JOIN finance.accounts a ON a.id = r.account_id
     WHERE r.id = finance.fn_recurring_current(v_id, (v_res->>'effective_from')::date);
    RETURN v_res;
EXCEPTION WHEN SQLSTATE 'FN001' THEN
    RETURN v_res;
END;
$$;

-- ============================================================
-- fn_recurring_change_target (READ HELPER, STABLE) -- welches Glied meint eine Aenderung an einer Kette mit geplanten Aenderungen?
--   Geplant = Glied, das lueckenlos an seinen Vorgaenger anschliesst, nicht leer, Beginn nach heute und nach dem letzten gebuchten oder
--   uebersprungenen Termin. Nach einer Luecke beginnt ein Neustart (fn_restart_recurring_chain: heute gebucht -> er beginnt morgen), keine
--   Aenderung. Mit dem gemeinten Glied vergleichen die Aufrufer Betrag, Rhythmus und Tag; das heute laufende waere falsch: "doch 20" zu
--   einer geplanten Aenderung 20 -> 25 saehe dort wie "schon 20" aus.
--   - Nichts geplant, oder p_eff liegt nach allen geplanten Aenderungen -> das am Tag p_eff (sonst das am naechsten offenen Termin) geltende Glied.
--   - p_eff ist der Beginn einer geplanten Aenderung -> diese; ist dort schon ein Termin gebucht oder uebersprungen -> already_booked,
--     ebenso, wenn p_eff vor einem kommenden Neustart an oder vor dem letzten erledigten Termin liegt.
--   - Genau eine geplant und kein p_eff -> diese.
--   - Sonst (mehrere ohne p_eff, oder p_eff davor) -> code planned_change: Der Grund nennt jeden Tag mit Betrag (fn_recurring_planned_text), der Nutzer waehlt.
--   Eingabe: p_rp_id (beliebiges Glied), p_eff (NULL = kein Tag genannt).
--   Rueckgabe: {ok:true, id, eff (Beginn der gemeinten geplanten Aenderung, nur wenn eine gemeint ist), planned (true: das Glied id gilt
--   noch nicht, sein Betrag ist selbst nur geplant), dom (sein Abbuchungstag, nur bei einem Tag je Monat oder Jahr; derselbe Tag ist keine Aenderung)}
--   | {ok:false, code, reason, planned_from, planned_amount (positiv, die erste geplante)}.
--   Gerufen von fn_set_loan, fn_set_insurance, fn_set_pension (vor dem Vergleich) und fn_change_owned_terms.
--   Tests: tests/db/finance/test_fn_change_owned_terms.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_change_target(p_rp_id int, p_eff date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_today DATE := core.fn_today();
    v_done  DATE := finance.fn_recurring_last_done(p_rp_id);
    v_n     INT;
    v_last  DATE;
    v_start DATE;
    v_first NUMERIC;
    v_id    INT;
    v_eff   DATE;
BEGIN
    IF v_done >= p_eff AND EXISTS (SELECT 1 FROM finance.recurring_payments r JOIN finance.recurring_payments pr ON pr.id = r.predecessor_id
                                    WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id))
                                      AND (r.valid_from = p_eff OR (r.valid_from > p_eff AND r.valid_from > pr.valid_to))
                                      AND r.valid_from > v_today AND (r.valid_to IS NULL OR r.valid_to > r.valid_from)) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'already_booked', 'planned_from', p_eff,
            'reason', 'The payment due ' || v_done || ' is already booked or skipped, so the terms cannot change from ' || p_eff
                   || '. Nothing was changed. To change what follows, call again with effective_from empty (next open debit).');
    END IF;
    SELECT count(*), max(r.valid_from), min(r.valid_from), (array_agg(abs(r.amount) ORDER BY r.valid_from))[1],
           max(r.id) FILTER (WHERE r.valid_from = p_eff OR p_eff IS NULL)
      INTO v_n, v_last, v_start, v_first, v_id
      FROM finance.recurring_payments r JOIN finance.recurring_payments pr ON pr.id = r.predecessor_id
     WHERE r.id IN (SELECT finance.fn_recurring_lineage(p_rp_id)) AND r.valid_from <= COALESCE(pr.valid_to, r.valid_from)
       AND r.valid_from > GREATEST(v_today, v_done) AND (r.valid_to IS NULL OR r.valid_to > r.valid_from);
    IF v_n = 0 OR p_eff > v_last THEN
        v_id := finance.fn_recurring_current(p_rp_id, COALESCE(p_eff, GREATEST(v_today, v_done + 1)));
    ELSIF v_id IS NOT NULL AND (p_eff IS NOT NULL OR v_n = 1) THEN
        v_eff := COALESCE(p_eff, v_start);
    ELSE
        v_id := NULL;
    END IF;
    IF v_id IS NOT NULL THEN
        RETURN (SELECT jsonb_strip_nulls(jsonb_build_object('ok', true, 'id', v_id, 'eff', v_eff, 'planned', CASE WHEN v_n > 0 THEN true END,
                           'dom', CASE WHEN r.schedule_unit IN ('month', 'year') AND r.schedule_days_of_month IS NULL
                                       THEN COALESCE(r.schedule_day_of_month, extract(day FROM r.first_payment_date)::smallint) END))
                  FROM finance.recurring_payments r WHERE r.id = v_id);
    END IF;
    RETURN jsonb_build_object('ok', false, 'code', 'planned_change', 'planned_from', v_start, 'planned_amount', v_first,
        'reason', 'Already planned: ' || finance.fn_recurring_planned_text(p_rp_id, GREATEST(v_today, v_done)) || '. Nothing was changed. Ask the user which of these to correct, then call again with '
               || 'effective_from = its date. For a change on another, earlier day, first set each planned one after it, the latest first, back to the amount, rhythm and debit day before it.');
END;
$$;

-- ============================================================
-- fn_recurring_later_planned (READ HELPER, STABLE) -- was nach einem Tag noch geplant ist, fuer Karte und Antwort
--   Eingabe: p_rp_id (beliebiges Glied), p_after. Geplant = wie fn_recurring_change_target (ein Neustart nach einer Luecke zaehlt nicht),
--   Beginn nach heute und nach p_after.
--   Rueckgabe: {later_planned: '35.00 from 2027-06-01, ...', card_lines: [je Aenderung eine Zeile
--   finance.note.recurring_planned_next (neuer Betrag), _dates (nur neue Termine) oder _both]};
--   {} wenn nichts mehr kommt.
--   Tests: tests/db/finance/test_fn_change_owned_terms.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_recurring_later_planned(p_rp_id int, p_after date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_after DATE := GREATEST(p_after, core.fn_today());
    v_list  TEXT := finance.fn_recurring_planned_text(p_rp_id, v_after);
    v_lines JSONB;
BEGIN
    SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value',
               CASE c.kind WHEN 'dates' THEN 'finance.note.recurring_planned_dates' WHEN 'both' THEN 'finance.note.recurring_planned_both'
                           ELSE 'finance.note.recurring_planned_next' END, 'params', jsonb_build_object(
               'date', jsonb_build_object('kind', 'date', 'value', c.valid_from),
               'amount', jsonb_build_object('kind', 'money', 'value', c.amount, 'currency', a.currency))) ORDER BY c.valid_from)
      INTO v_lines
      FROM finance.fn_recurring_planned_changes(p_rp_id, v_after) c
      JOIN finance.recurring_payments r ON r.id = p_rp_id JOIN finance.accounts a ON a.id = r.account_id;
    RETURN CASE WHEN v_list IS NULL THEN '{}'::jsonb ELSE jsonb_build_object('later_planned', v_list, 'card_lines', v_lines) END;
END;
$$;
