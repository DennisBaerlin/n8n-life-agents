-- ============================================================
-- fn_set_insurance (ATOMIC WRITE)
--   Aendert eine bestehende Versicherung (Beitrag/Rhythmus/Kuendigung/Police). Partielles Update (leer = unveraendert;
--   Leeren geht nicht).
--   Eine Quelle: Beitrag je Abbuchung, Rhythmus, Tag, Vertragsende und Konto
--   stehen nur an der Beitrags-Kette.
--     - Beitrag (premium_amount je Abbuchung oder annual_premium; fn_insurance_fields, bisheriger Rhythmus als Default),
--       Rhythmus oder Tag geaendert -> fn_change_owned_terms: Korrektur direkt nach der Anlage oder an einer geplanten
--       Aenderung in place, sonst neues
--       Glied ab effective_from (Default: naechster noch nicht erledigter Termin) -- der alte Beitrag bleibt Historie.
--       Nur die Einheit genannt ("monatlich") = Intervall 1; derselbe Tag im selben Rhythmus ist keine Aenderung, allein
--       genannt -> {ok:false, no_change:true}.
--       Ein neuer Rhythmus ohne neuen Betrag -> {ok:false} (Versicherer berechnen Ratenzuschlaege; das LLM rechnet nicht um).
--     - Police ohne Beitrag (recurring_payment_id NULL): ein Beitrag legt die Kette an, wie fn_set_loan beim Kredit ohne
--       Rate -- effective_from = erste Abbuchung und debit_account_id sind dann Pflicht; Tag/Vertragsende ohne Beitrag
--       -> {ok:false}.
--     - valid_to kommt als letzter Vertragstag (inklusiv) und wird als exklusives Ende (Folgetag) an der Kette gespeichert
--       (fn_set_recurring_chain_end ueber alle Glieder).
--     - status in ('cancelled','expired') -> Kette endet zum Kuendigungsdatum (Fallback bisheriges Ende / heute); 'paused'
--       nur, wenn dieses Datum erreicht ist -- eine Kuendigung zum kuenftigen Vertragsende laesst die Beitraege bis dahin
--       laufen; liegt es vor dem Beginn des naechsten Glieds, beginnt dieses heute (der Schutz gilt bis dahin). Ebenso der Vertrag, wenn
--       sein kuenftiger Beginn nie genannt war (valid_from_defaulted: nur die erste Abbuchung); vor einem genannten -> {ok:false}.
--       status='active' -> der Beitrag laeuft wieder (fn_resume_owned_chain), dann gilt der Rest des Aufrufs. Mit einem
--       neuen Tag im Monats-Rhythmus entsteht das Glied gleich mit ihm (fn_resume_recurring_terms, wie fn_set_loan): sonst
--       bekaeme ein Monat zwei Beitraege. effective_from an einem anderen Tag als heute -> code resumes_today.
--     - Umbenennung fuehrt 'Versicherung <Name>' an allen Gliedern mit (fn_rename_owned_recurring).
--   Eingabe jsonb: insurance_id (vom Werkzeug via fn_resolve_insurance aufgeloest), name, insurance_company, policy_number,
--   policyholder_person_id (Slug; leer=unveraendert), premium_amount, annual_premium, schedule_interval, schedule_unit,
--   schedule_day_of_month, effective_from, valid_to, status, notes, debit_account_id (nur beim Nachtragen), insurance_type/beneficiary/coverage_amount/
--   claim_deadline_hours (Nachlass-Felder; leer=unveraendert).
--   RUECKGABE: {ok:true, insurance_id, recurring_payment_id (Kopf), split/previous_id (nur bei Beitragsaenderung), effective_from (erste
--   Abbuchung des neuen bzw. nachgetragenen Beitrags), premium_amount + annual_premium (wirksam ab dem Stichtag, nur bei Beitragsaenderung),
--   previous_premium_amount + previous_annual_premium (bisher, ebenso), previous_planned (true: das Bisherige war selbst erst geplant),
--   schedule_interval + schedule_unit (wirksamer Rhythmus, ebenso), earlier_planned, later_planned und card_lines (fn_change_owned_terms),
--   first_due + first_due_amount (naechste Abbuchung und ihr Betrag, nur wenn der Beitrag wieder laeuft),
--   effective (aufgeloeste relative Daten)}.
--   Korrigierbar (nicht aufloesbares Datum -> code invalid_date, Konto ausser beim Nachtragen, Beitrag <= 0/unstimmig/unlesbar, Rhythmus ohne Betrag, Tag/Ende an einer Police ohne Beitrag, Beitrag
--   nachtragen an einer nicht aktiven Police, ohne effective_from oder Konto bzw. auf ein Nicht-EUR- oder nicht buchbares Konto,
--   Beitrag/Rhythmus/Tag nach dem Ende (code policy_ended), Fortsetzen mit neuem Tag ab einem anderen Tag als heute (code resumes_today), status/schedule_unit/insurance_type unbekannt, ungueltiger schedule_day_of_month (fn_schedule_dom_reason),
--   coverage_amount<0, Meldefrist ungueltig, Ende vor Vertragsbeginn,
--   Split-Guards, planned_change/already_booked aus fn_recurring_change_target) -> {ok:false}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_insurance(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_id       INT     := (p->>'insurance_id')::int;
    v_ins      finance.insurances%ROWTYPE;
    v_cur      finance.recurring_payments%ROWTYPE;
    v_head     INT;
    v_fields   JSONB;
    v_reason   TEXT;
    v_status   finance.insurance_status;   -- Casts erst nach dem Enum-Guard
    v_valid_to DATE;
    v_interval SMALLINT := NULLIF(p->>'schedule_interval', '')::smallint;
    v_unit     finance.schedule_unit;
    v_dom      SMALLINT := NULLIF(p->>'schedule_day_of_month', '')::smallint;
    v_per      NUMERIC;
    v_end      DATE;
    v_today    DATE    := core.fn_today();
    v_chg      JSONB   := '{}'::jsonb;
    v_dates    JSONB;
    v_acct     INT     := NULLIF(p->>'debit_account_id', '')::int;   -- nur zum Nachtragen eines Beitrags
    v_first    DATE;
    v_added    BOOLEAN := false;
    v_tgt      JSONB;
    v_resume   JSONB;
    v_next     RECORD;     -- Glied, das nach dem genannten Ende begaenne, mit seinem ersten Termin (next_due)
    v_new_dom  SMALLINT;   -- neuer Abbuchungstag beim Fortsetzen
BEGIN
    -- relative Datumsangaben ("in 1 month") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := core.fn_resolve_input_dates(p, ARRAY['valid_to', 'effective_from']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_valid_to := NULLIF(p->>'valid_to', '')::date;
    v_reason := COALESCE(finance.fn_enum_reason('finance.insurance_status'::regtype, p->>'status', 'status'),
                         finance.fn_enum_reason('finance.schedule_unit'::regtype, p->>'schedule_unit', 'schedule_unit'));
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    v_status := NULLIF(p->>'status', '')::finance.insurance_status;
    v_unit   := NULLIF(p->>'schedule_unit', '')::finance.schedule_unit;
    v_interval := COALESCE(v_interval, CASE WHEN v_unit IS NOT NULL THEN 1 END);   -- nur "monatlich" genannt = jeden Monat
    IF finance.fn_schedule_dom_reason(v_dom) IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', finance.fn_schedule_dom_reason(v_dom));
    END IF;
    SELECT * INTO v_ins FROM finance.insurances WHERE id = v_id FOR UPDATE;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Insurance % not found.', v_id;
    END IF;
    v_head := finance.fn_recurring_lineage_head(v_ins.recurring_payment_id);

    -- Wieder aktiv: erst laeuft die Beitrags-Kette wieder, dann gilt der Rest des Aufrufs fuer die aktive Police. Eine Ablehnung
    -- dort rollt beides zurueck.
    IF v_status = 'active' AND v_head IS NOT NULL THEN
        SELECT NULLIF(v_dom, COALESCE(r.schedule_day_of_month, extract(day FROM r.first_payment_date)::smallint)) INTO v_new_dom
          FROM finance.recurring_payments r
         WHERE r.id = finance.fn_recurring_current(v_head, v_today) AND r.schedule_unit = 'month' AND COALESCE(v_unit, 'month') = 'month'
           AND COALESCE(v_interval, r.schedule_interval) = r.schedule_interval
           AND (r.status = 'paused' OR finance.fn_recurring_chain_ended(v_head, v_today));
        IF v_new_dom IS NOT NULL AND NULLIF(p->>'effective_from', '')::date <> v_today THEN
            RETURN jsonb_build_object('ok', false, 'code', 'resumes_today',
                'reason', 'Setting the policy active resumes its premium from today, with the new debit day right away, not from ' || (p->>'effective_from')
                       || '. Nothing was changed. Ask the user: resume it now (call again without effective_from), or set it active on that day.');
        END IF;
        BEGIN
            v_resume := CASE WHEN v_new_dom IS NOT NULL THEN finance.fn_resume_recurring_terms(v_head, v_today, NULL, v_new_dom, NULL) END;
            IF v_resume IS NULL THEN
                v_new_dom := NULL;
                v_resume  := finance.fn_resume_owned_chain(v_head, v_ins.status = 'active');
            ELSIF (v_resume->>'ok')::boolean THEN   -- das neue Glied kann erst im Folgemonat beginnen; es ist selbst keine geplante Aenderung
                v_resume := v_resume || jsonb_build_object('resumed', true, 'from', (SELECT r.valid_from FROM finance.recurring_payments r
                                                                                      WHERE r.id = (v_resume->>'recurring_payment_id')::int));
            END IF;
            IF (v_resume->>'ok')::boolean IS DISTINCT FROM true THEN
                v_chg := v_resume;
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'premium could not be resumed';
            END IF;
            UPDATE finance.insurances SET status = 'active' WHERE id = v_id;
            v_chg := finance.fn_set_insurance(p - CASE WHEN v_new_dom IS NOT NULL   -- Tag und Beginn hat das Fortsetzen bestimmt
                         THEN ARRAY['status', 'schedule_day_of_month', 'effective_from'] ELSE ARRAY['status'] END);
            IF (v_chg->>'no_change')::boolean THEN   -- daneben nur der schon geltende Tag genannt: sie laeuft wieder, sonst aendert sich nichts
                v_chg := jsonb_build_object('ok', true, 'insurance_id', v_id, 'recurring_payment_id', v_resume->'recurring_payment_id');
            END IF;
            IF (v_chg->>'ok')::boolean IS DISTINCT FROM true THEN
                RAISE EXCEPTION USING ERRCODE = 'FN001', MESSAGE = 'change refused';
            END IF;
        EXCEPTION WHEN SQLSTATE 'FN001' THEN
            RETURN v_chg;
        END;
        IF v_new_dom IS NOT NULL THEN
            v_chg := v_chg - 'previous_planned';
        END IF;
        RETURN v_chg || finance.fn_resumed_chain_fold(v_resume, v_chg, v_valid_to IS NOT NULL) || jsonb_build_object('effective', v_dates->'resolved');
    END IF;
    -- Beendete Beitrags-Kette (am Tag der Aenderung): der Grund der Helfer ("create a new payment") passte zu keiner Police
    IF v_head IS NOT NULL AND COALESCE(NULLIF(p->>'premium_amount', ''), NULLIF(p->>'annual_premium', ''), v_interval::text, v_unit::text, v_dom::text) IS NOT NULL
       AND finance.fn_recurring_chain_ended(v_head, GREATEST(NULLIF(p->>'effective_from', '')::date, v_today)) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'policy_ended',
            'reason', 'The premium of this policy ends with ' || finance.fn_recurring_last_valid_day(v_head) || ' (policy status: ' || COALESCE(v_status, v_ins.status)
                   || '), so its premium, rhythm or debit day cannot change after that. Nothing was changed. If the policy runs again, set status active in the same call; '
                   || 'otherwise tell the user it has ended.');
    END IF;
    -- Beitrag/Rhythmus/Tag: verglichen wird mit dem Glied, das gemeint ist (auch eine geplante Aenderung)
    IF v_head IS NOT NULL AND (NULLIF(p->>'premium_amount', '') IS NOT NULL OR NULLIF(p->>'annual_premium', '') IS NOT NULL
                               OR v_interval IS NOT NULL OR v_unit IS NOT NULL OR v_dom IS NOT NULL) THEN
        v_tgt := finance.fn_recurring_change_target(v_head, NULLIF(p->>'effective_from', '')::date);
        IF NOT (v_tgt->>'ok')::boolean THEN RETURN v_tgt; END IF;
    END IF;
    SELECT * INTO v_cur FROM finance.recurring_payments
     WHERE id = COALESCE((v_tgt->>'id')::int, finance.fn_recurring_current(v_head, COALESCE(NULLIF(p->>'effective_from', '')::date, v_today)));
    -- derselbe Tag im selben Rhythmus ist keine Aenderung; bei neuem Rhythmus bestimmt er den ersten Termin
    IF v_dom = (v_tgt->>'dom')::smallint AND COALESCE(v_interval, v_cur.schedule_interval) = v_cur.schedule_interval
       AND COALESCE(v_unit, v_cur.schedule_unit) = v_cur.schedule_unit THEN
        IF NOT EXISTS (SELECT 1 FROM jsonb_each_text(p) e WHERE NULLIF(btrim(e.value), '') IS NOT NULL
                        AND e.key NOT IN ('insurance_id', 'schedule_day_of_month', 'schedule_interval', 'schedule_unit', 'effective_from')) THEN
            RETURN jsonb_build_object('ok', false, 'no_change', true,
                'reason', 'Nothing to change: the premium is already debited on this day. Do not call tool_set_insurance again for it.');
        END IF;
        v_dom := NULL;
    END IF;

    -- Rohwerte lesen + pruefen: eine Adresse mit fn_create_insurance und der Karten-Vorschau; ohne neuen Rhythmus gilt
    -- der bisherige (ein reiner Beitrag "jetzt 15" ist je Abbuchung im bisherigen Rhythmus gemeint).
    v_fields := finance.fn_insurance_fields(p || jsonb_strip_nulls(jsonb_build_object(
                    'schedule_interval', COALESCE(v_interval, v_cur.schedule_interval),
                    'schedule_unit',     COALESCE(v_unit, v_cur.schedule_unit))));
    IF (v_fields->>'ok')::boolean IS DISTINCT FROM true THEN
        RETURN v_fields;
    END IF;
    v_per := (v_fields->>'premium_amount')::numeric;
    IF v_per IS NULL AND ((v_interval IS NOT NULL AND v_interval IS DISTINCT FROM v_cur.schedule_interval)
                          OR (v_unit IS NOT NULL AND v_unit IS DISTINCT FROM v_cur.schedule_unit)) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'A new payment rhythm usually changes the amount per debit - ask the user for the new amount per debit '
                   || '(premium_amount) or the annual premium.');
    END IF;
    IF v_head IS NULL AND v_per IS NULL AND (v_dom IS NOT NULL OR v_valid_to IS NOT NULL) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'This policy has no premium recorded yet - a debit day or contract end needs the premium first '
                   || '(premium with effective_from = first debit and the debit account); to end it without a premium set status cancelled/expired.');
    END IF;
    -- Das Konto zaehlt nur beim Nachtragen; an einer bestehenden Kette wuerde es still verworfen, die Karte zeigte es aber
    IF v_acct IS NOT NULL AND (v_head IS NOT NULL OR v_per IS NULL) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'A debit account is only taken together with the premium of a policy that has none yet - the debit account of a recorded premium cannot be changed here.');
    END IF;
    -- Beitrag nachtragen (Police ohne Kette, wie fn_set_loan beim Kredit ohne Rate): effective_from = erste Abbuchung
    IF v_head IS NULL AND v_per IS NOT NULL THEN
        IF COALESCE(v_status, v_ins.status) <> 'active' THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'This policy is ' || COALESCE(v_status, v_ins.status) || ' - a premium can only be added to an active policy.');
        END IF;
        v_first := NULLIF(p->>'effective_from', '')::date;
        IF v_first IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'This policy has no premium yet: adding one needs the date of its first debit (effective_from) - ask the user.');
        END IF;
        IF v_acct IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'This policy has no premium yet: adding one needs the debit account it is paid from - ask the user.');
        END IF;
        IF (SELECT currency FROM finance.accounts WHERE id = v_acct) IS DISTINCT FROM 'EUR' THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Insurance premiums are kept in EUR - choose a EUR account for the debit.');
        END IF;
        v_reason := finance.fn_bookable_account_reason(v_acct);
        IF v_reason IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_reason);
        END IF;
        v_added := true;
    END IF;

    -- Korrigierbar: Kuendigungs-/Enddatum darf nicht vor dem Vertragsbeginn liegen.
    -- War keiner genannt, steht dort die kuenftige erste Abbuchung: die Police laeuft schon, ihr Beginn wird heute.
    IF v_ins.valid_from_defaulted AND v_valid_to >= v_today AND v_valid_to < v_ins.valid_from THEN
        v_ins.valid_from := v_today;
    END IF;
    IF v_valid_to IS NOT NULL AND v_valid_to < v_ins.valid_from THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'valid_to (' || v_valid_to || ') must not be before the policy start valid_from (' || v_ins.valid_from || ').',
            'valid_from', v_ins.valid_from);
    END IF;
    -- Eingabe = letzter Vertragstag (inklusiv, wie vom Nutzer genannt); gespeichert wird das exklusive Ende
    -- (Konvention [valid_from, valid_to) aller Views/close_*/Split) — die fn rechnet um, nicht das LLM.
    v_valid_to := v_valid_to + 1;

    -- Erst nach allen korrigierbaren Ablehnungen schreiben (ein spaeteres ok:false rollte die Kette nicht zurueck)
    IF v_added THEN
        v_first := finance.fn_schedule_first_occurrence(v_first, (v_fields->>'schedule_interval')::smallint,
                       (v_fields->>'schedule_unit')::finance.schedule_unit, v_dom, NULL);
        v_head := finance.fn_add_recurring_payment(
            v_acct, -v_per, left('Versicherung ' || v_ins.name, 100),
            (v_fields->>'schedule_interval')::smallint, (v_fields->>'schedule_unit')::finance.schedule_unit, v_dom, v_first,
            finance.fn_recurring_valid_from(v_acct, v_ins.valid_from), NULL, NULL, NULL);
        UPDATE finance.insurances SET recurring_payment_id = v_head WHERE id = v_id;
    END IF;

    -- Beitrag / Rhythmus / Tag ueber die Kette (Historie); unveraenderter Beitrag im selben Rhythmus = keine Aenderung
    IF v_per = abs(v_cur.amount) AND (v_fields->>'schedule_interval')::smallint = v_cur.schedule_interval
       AND (v_fields->>'schedule_unit')::finance.schedule_unit = v_cur.schedule_unit THEN
        v_per := NULL;
    END IF;
    IF v_head IS NOT NULL AND NOT v_added AND (v_per IS NOT NULL OR v_dom IS NOT NULL) THEN
        v_chg := finance.fn_change_owned_terms(v_head, NULLIF(p->>'effective_from', '')::date, -v_per,
                     CASE WHEN v_per IS NOT NULL THEN (v_fields->>'schedule_interval')::smallint END,
                     CASE WHEN v_per IS NOT NULL THEN (v_fields->>'schedule_unit')::finance.schedule_unit END, v_dom);
        IF (v_chg->>'ok')::boolean IS DISTINCT FROM true THEN
            RETURN v_chg;
        END IF;
        v_head := (v_chg->>'recurring_payment_id')::int;
    END IF;

    UPDATE finance.insurances SET
        name                  = COALESCE(NULLIF(p->>'name', ''), name),
        insurance_company     = COALESCE(NULLIF(p->>'insurance_company', ''), insurance_company),
        policy_number         = COALESCE(NULLIF(p->>'policy_number', ''), policy_number),
        policyholder_person_id = COALESCE(NULLIF(p->>'policyholder_person_id', ''), policyholder_person_id),  -- Slug; leer=unveraendert
        valid_from            = v_ins.valid_from,
        status                = COALESCE(v_status, status),
        notes                 = COALESCE(NULLIF(p->>'notes', ''), notes),
        -- Nachlass-Felder (leer=unveraendert; type-CHECK = Backstop)
        insurance_type        = COALESCE(NULLIF(p->>'insurance_type', ''), insurance_type),
        beneficiary           = COALESCE(NULLIF(p->>'beneficiary', ''), beneficiary),
        coverage_amount       = COALESCE((v_fields->>'coverage_amount')::numeric, coverage_amount),
        claim_deadline_hours  = COALESCE((v_fields->>'claim_deadline_hours')::int, claim_deadline_hours)
    WHERE id = v_id;

    IF v_head IS NOT NULL THEN
        PERFORM finance.fn_rename_owned_recurring(v_head, 'Versicherung', v_ins.name, NULLIF(p->>'name', ''));

        -- Vertragsende an der ganzen Kette (auch Verlaengerung, dann ohne Luecke vor einer geplanten Aenderung)
        v_end := CASE WHEN v_status IN ('cancelled', 'expired')
                      THEN COALESCE(v_valid_to, finance.fn_recurring_last_valid_day(v_head) + 1, v_today)
                      ELSE v_valid_to END;
        -- Deaktivierungs-Kaskade: Kuendigung/Ablauf -> Beitrag verlaesst den Cashflow ab dem Enddatum (paused erst, wenn
        -- es erreicht ist).
        IF v_end IS NOT NULL THEN
            -- Ende vor dem naechsten Glied, und heute gilt keines (nach dem Fortsetzen beginnt es erst im neuen Monat): der Schutz laeuft bis
            -- dahin. Das Glied beginnt dann heute, sonst waere es leer und das genannte Ende verloren. Faellig wird vorher nichts: der Anker
            -- rueckt auf seinen ersten Termin (ohne Blick auf ein frueher genanntes Ende, anders als fn_recurring_starts_on). Steht der
            -- Abbuchungstag nur im Anker und ist jener Monat zu kurz fuer ihn (31. -> 28.), bleibt der Anker, und die Termine davor, schon
            -- unter dem Glied davor bezahlt, sind uebersprungen.
            IF v_end > v_today AND v_ins.valid_from <= v_today AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments r
                   WHERE r.id IN (SELECT finance.fn_recurring_lineage(v_head)) AND r.valid_from <= v_today AND (r.valid_to IS NULL OR r.valid_to > v_today)) THEN
                SELECT r.*, COALESCE(o.d, r.first_payment_date) AS next_due INTO v_next
                  FROM finance.recurring_payments r CROSS JOIN LATERAL (
                       SELECT min(x.d) AS d FROM finance.fn_schedule_occurrences(r.first_payment_date, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month,
                           r.schedule_days_of_month, r.valid_from, (GREATEST(r.valid_from, r.first_payment_date) + 2 * r.schedule_interval * ('1 ' || r.schedule_unit)::interval)::date + 31) x(d)) o
                 WHERE r.valid_from >= v_end
                   AND CASE WHEN EXISTS (SELECT 1 FROM finance.recurring_payments l WHERE l.id IN (SELECT finance.fn_recurring_lineage(v_head)) AND (l.valid_to IS NULL OR l.valid_to > l.valid_from))
                            THEN r.id = finance.fn_recurring_current(v_head, v_today) AND (r.valid_to IS NULL OR r.valid_to > r.valid_from)
                            -- alle leer (vor dem Beginn ohne Datum gekuendigt): ein jetzt genanntes Ende gilt ab dem fruehesten Glied, ohne Datum bleibt es dabei
                            ELSE v_valid_to IS NOT NULL AND r.id = (SELECT l.id FROM finance.recurring_payments l WHERE l.id IN (SELECT finance.fn_recurring_lineage(v_head))
                                                                     ORDER BY l.valid_from, l.id LIMIT 1) END;
                IF (v_next.schedule_unit = 'year' OR (v_next.schedule_unit = 'month' AND v_next.schedule_day_of_month IS NULL AND v_next.schedule_days_of_month IS NULL))
                   AND extract(day FROM v_next.next_due) <> extract(day FROM v_next.first_payment_date) THEN
                    INSERT INTO finance.recurring_payment_skips (recurring_payment_id, due_date)
                    SELECT v_next.id, o.d FROM finance.fn_schedule_occurrences(v_next.first_payment_date, v_next.schedule_interval, v_next.schedule_unit,
                               v_next.schedule_day_of_month, v_next.schedule_days_of_month, v_today, v_next.valid_from - 1) o(d)
                    ON CONFLICT DO NOTHING;
                    v_next.next_due := v_next.first_payment_date;
                END IF;
                UPDATE finance.recurring_payments SET valid_from = v_today, first_payment_date = v_next.next_due WHERE id = v_next.id;
            END IF;
            IF v_status IN ('cancelled', 'expired') AND v_end <= v_today THEN
                UPDATE finance.recurring_payments SET status = 'paused'
                 WHERE id IN (SELECT finance.fn_recurring_lineage(v_head)) AND (id = v_head OR valid_to IS NULL OR valid_to > v_end);
            END IF;
            PERFORM finance.fn_set_recurring_chain_end(v_head, v_end);
            IF v_chg ? 'effective_from' THEN   -- was erst nach dem neuen Ende kaeme, ist nicht mehr geplant
                v_chg := (v_chg - 'later_planned') || (finance.fn_recurring_later_planned(v_head, (v_chg->>'effective_from')::date) - 'card_lines')
                    || jsonb_build_object('card_lines', COALESCE((SELECT jsonb_agg(l.line ORDER BY l.i)
                           FROM jsonb_array_elements(v_chg->'card_lines') WITH ORDINALITY l(line, i)
                          WHERE NOT (l.line->>'value' LIKE 'finance.note.recurring\_planned\_%' AND (l.line #>> '{params,date,value}')::date >= v_end)), '[]'::jsonb));
            END IF;
        END IF;
    END IF;

    RETURN jsonb_build_object('ok', true, 'insurance_id', v_id, 'recurring_payment_id', v_head)
        || jsonb_strip_nulls(jsonb_build_object(
               'split', v_chg->'split', 'previous_id', v_chg->'previous_id', 'effective_from', COALESCE(v_chg->'effective_from', CASE WHEN v_added THEN to_jsonb(v_first) END),
               'premium_amount', v_per, 'annual_premium', CASE WHEN v_per IS NOT NULL THEN v_fields->'annual_premium' END,
               'schedule_interval', CASE WHEN v_per IS NOT NULL THEN v_fields->'schedule_interval' END,
               'schedule_unit', CASE WHEN v_per IS NOT NULL THEN v_fields->'schedule_unit' END,
               'previous_planned', CASE WHEN v_per IS NOT NULL THEN v_tgt->'planned' END,
               'previous_premium_amount', CASE WHEN v_per IS NOT NULL THEN abs(v_cur.amount) END,
               'previous_annual_premium', CASE WHEN v_per IS NOT NULL AND v_cur.id IS NOT NULL
                   THEN finance.fn_annual_equivalent(abs(v_cur.amount), v_cur.schedule_interval, v_cur.schedule_unit,
                                                     COALESCE(cardinality(v_cur.schedule_days_of_month), 1)) END,
               'earlier_planned', v_chg->'earlier_planned', 'later_planned', v_chg->'later_planned', 'card_lines', v_chg->'card_lines'))
        || jsonb_build_object('effective', v_dates->'resolved');
END;
$$;
