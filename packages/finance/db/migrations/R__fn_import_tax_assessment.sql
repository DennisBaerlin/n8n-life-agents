-- ============================================================
-- fn_import_tax_assessment (WRITE, atomar) -- Einkommensteuerbescheid und/oder Vorauszahlungsbescheid uebernehmen
--   Prueft die gedruckten Zahlen gegeneinander, speichert den Bescheid und plant Nachzahlung, erwartete Erstattung und
--   Vorauszahlungen als recurring_payments ein. Rechnet zuerst alles, schreibt dann: keine Ablehnung nach einem Teil-Write.
--   Eingabe p: recipients[] (Namen laut Bescheid), person (Nutzer: Name | 'joint'), chat_id, assessment_date*, account_name,
--     replace_payment (Nutzer: Name/id des bisherigen Dauerauftrags | 'none'),
--     income_tax {tax_year*, assessed{parts[],total}*, paid[]*, refunded, result_amount*, result_kind* pay|refund|zero, due_date, direct_debit},
--     prepayment {dates[{date,parts[],total}], ongoing{from_date,parts[],total}, direct_debit}; direct_debit yes|no|unknown.
--     Unbekannte Felder werden nicht gelesen (Kennnummern und IBAN landen nirgends).
--     as_of, plan_hash: nur aus effective des Probelaufs (Stichtag und Fingerabdruck der Karte).
--   Rueckgabe {ok:true, tax_assessment_id, prepayment_assessment_id, balance, objection_deadline, replaces, payments:[{recurring_payment_id,
--     role, amount, date}], ended_payment_ids, tell_user (fn_tax_assessment_report), effective, card_lines}.
--   Korrigierbar {ok:false, code, reason}: incomplete, person_unclear, numbers_mismatch, account_required, several_prepayments,
--     payment_not_found (je candidates), newer_exists, already_imported, stale_preview.
--   Aufrufer: agent.finance.tool_extract_finance_document. Tests: tests/db/finance/test_fn_import_tax_assessment.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_import_tax_assessment(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_as_of   DATE := COALESCE(NULLIF(p->>'as_of', '')::date, core.fn_today());  v_wait INT := core.fn_config_require('finance', 'finance', 'tax_refund_wait_days')::int;
    v_date    DATE := NULLIF(p->>'assessment_date', '')::date;
    v_inc     JSONB := NULLIF(p->'income_tax', 'null'::jsonb);
    v_pre     JSONB := NULLIF(p->'prepayment', 'null'::jsonb);
    v_names   TEXT[];
    v_person  TEXT;  v_first TEXT;
    v_year    INT;  v_tax NUMERIC;  v_paid NUMERIC;  v_ref NUMERIC;  v_bal NUMERIC;  v_print NUMERIC;  v_due DATE;  v_dl DATE;
    v_old     finance.tax_assessments;
    v_same    finance.tax_assessments;
    v_rows    INT[] := '{}';
    v_plan    JSONB;
    v_acc     INT;  v_cand JSONB;  v_hit INT;  v_label TEXT;
    v_day     DATE;  v_keep INT;  v_settled TEXT;  v_bad BOOLEAN;  v_plan_inc BOOLEAN := false;
    v_end_inc INT[] := '{}';
    v_hash    TEXT;
    v_id      INT;  v_pid INT;  v_rp INT;  v_prev INT;  v_pays JSONB := '[]'::jsonb;  v_ended INT[] := '{}';
    v_l       JSONB := '[]'::jsonb;  v_n JSONB := '[]'::jsonb;  v_debit TEXT;
    r         RECORD;
BEGIN
    -- Pflichtwerte
    IF v_date IS NULL OR (v_inc IS NULL AND v_pre IS NULL) OR v_date > v_as_of + 31 THEN
        RETURN jsonb_build_object('ok', false, 'code', 'incomplete',
            'reason', 'The date of the tax assessment could not be read. Ask the user for the date printed on it (Bescheid vom) or a sharper photo.');
    END IF;
    v_dl := finance.fn_tax_objection_deadline(v_date);

    -- Person: der Nutzer geht vor; mehrere Empfaenger = gemeinsamer Bescheid
    SELECT COALESCE(array_agg(btrim(e)), '{}') INTO v_names
    FROM jsonb_array_elements_text(CASE WHEN jsonb_typeof(p->'recipients') = 'array' THEN p->'recipients' ELSE '[]'::jsonb END) e WHERE btrim(e) <> '';
    IF NULLIF(btrim(p->>'person'), '') IS NOT NULL AND lower(btrim(p->>'person')) <> 'joint' THEN
        v_names := ARRAY[btrim(p->>'person')];
    END IF;
    IF lower(btrim(COALESCE(p->>'person', ''))) <> 'joint' AND cardinality(v_names) < 2 THEN
        SELECT x.person_id, x.full_name, x.hit_count, x.candidates INTO v_person, v_first, v_hit, v_cand
        FROM core.fn_resolve_person(v_names[1], p->>'chat_id') x;
        IF v_hit IS DISTINCT FROM 1 THEN
            RETURN jsonb_build_object('ok', false, 'code', 'person_unclear',
                'reason', 'It is unclear whose tax assessment this is. Ask the user, then call again with person = the first name, or person = joint for both.',
                'candidates', (SELECT COALESCE(jsonb_agg(jsonb_build_object('person_id', h.person_id, 'full_name', h.full_name)), '[]'::jsonb)
                               FROM core.fn_household_persons() h));
        END IF;
        v_names := ARRAY[split_part(v_first, ' ', 1)];
    END IF;

    -- Zahlen des Steuerbescheids: Steuer - bezahlt + erstattet = gedrucktes Ergebnis
    IF v_inc IS NOT NULL THEN
        v_year := NULLIF(v_inc->>'tax_year', '')::int;
        SELECT x.amount, x.mismatch INTO v_tax, v_bad FROM finance.fn_tax_printed_amount(v_inc->'assessed') x;
        -- nichts bezahlt ist moeglich; eine ueberlesene Zeile faengt die Gegenprobe mit dem gedruckten Ergebnis
        SELECT COALESCE(sum(e::numeric), 0) INTO v_paid FROM jsonb_array_elements_text(
            CASE WHEN jsonb_typeof(v_inc->'paid') = 'array' THEN v_inc->'paid' ELSE '[]'::jsonb END) e;
        v_ref := COALESCE(NULLIF(v_inc->>'refunded', '')::numeric, 0);
        v_print := CASE v_inc->>'result_kind' WHEN 'pay' THEN 1 WHEN 'refund' THEN -1 WHEN 'zero' THEN 0 END * abs(NULLIF(v_inc->>'result_amount', '')::numeric);
        IF v_year IS NULL OR v_tax IS NULL OR v_print IS NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'incomplete',
                'reason', 'Year, assessed tax or the result could not be read. Ask the user for a sharper photo or all pages.');
        END IF;
        v_bal := v_tax - v_paid + v_ref;
        IF v_bad OR abs(v_bal - v_print) > 0.005 THEN
            RETURN jsonb_build_object('ok', false, 'code', 'numbers_mismatch', 'reason', format(
                'The numbers read from the tax assessment %s do not fit together, nothing was saved. Read: assessed tax %s, already paid %s, already refunded %s, printed result %s. Calculated result: %s (positive = still to pay, negative = refund). Tell the user these numbers and ask them to compare each with the letter, or for a sharper photo. Never suggest a number yourself. If the letter prints exactly these numbers, it cannot be saved: say that the letter itself does not add up and the tax office can explain it, and do not call again.',
                v_year, to_char(v_tax, 'FM999999990.00'), to_char(v_paid, 'FM999999990.00'), to_char(v_ref, 'FM999999990.00'),
                to_char(v_print, 'FM999999990.00'), to_char(v_bal, 'FM999999990.00')));
        END IF;
        v_due := NULLIF(v_inc->>'due_date', '')::date;
        SELECT * INTO v_same FROM finance.tax_assessments a WHERE a.kind = 'income_tax' AND a.tax_year = v_year
            AND a.person_id IS NOT DISTINCT FROM v_person AND a.assessment_date = v_date;
        SELECT * INTO v_old FROM finance.tax_assessments a WHERE a.kind = 'income_tax' AND a.tax_year = v_year
            AND a.person_id IS NOT DISTINCT FROM v_person AND a.assessment_date <> v_date ORDER BY a.assessment_date DESC LIMIT 1;
        IF v_old.assessment_date > v_date THEN
            RETURN jsonb_build_object('ok', false, 'code', 'newer_exists', 'reason', format(
                'A newer tax assessment for %s dated %s is already saved, this one from %s no longer applies.', v_year, v_old.assessment_date, v_date));
        END IF;
    END IF;

    IF v_pre IS NOT NULL THEN
        SELECT count(*) FILTER (WHERE x.mismatch) AS bad, count(*) FILTER (WHERE x.amount IS NULL OR e->>'date' IS NULL) AS missing, count(*) AS n INTO r
        FROM (SELECT e FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_pre->'dates') = 'array' THEN v_pre->'dates' ELSE '[]'::jsonb END) e
              UNION ALL
              SELECT (v_pre->'ongoing') || jsonb_build_object('date', v_pre->'ongoing'->>'from_date')
              WHERE jsonb_typeof(v_pre->'ongoing') = 'object' AND NULLIF(v_pre->'ongoing'->>'from_date', '') IS NOT NULL) q(e),
             LATERAL finance.fn_tax_printed_amount(q.e) x;
        IF r.n = 0 OR r.missing > 0 THEN
            RETURN jsonb_build_object('ok', false, 'code', 'incomplete',
                'reason', 'The dates and amounts of the advance payments could not be read completely. Ask the user for a sharper photo or all pages.');
        ELSIF r.bad > 0 THEN
            RETURN jsonb_build_object('ok', false, 'code', 'numbers_mismatch',
                'reason', 'For one advance payment the printed columns do not add up to the printed sum, nothing was saved. Ask the user for a sharper photo.');
        END IF;
        IF EXISTS (SELECT 1 FROM finance.tax_assessments a WHERE a.kind = 'prepayment' AND a.person_id IS NOT DISTINCT FROM v_person
                   AND a.assessment_date > v_date) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'newer_exists', 'reason',
                'A newer assessment of the advance payments is already saved, this one from ' || v_date || ' no longer applies.');
        END IF;
        SELECT COALESCE(array_agg(x), '{}') INTO v_rows
        FROM finance.fn_tax_prepayment_rows(v_person, NULLIF(btrim(p->>'replace_payment'), ''), v_as_of) x;
        IF cardinality(v_rows) = 0 AND lower(COALESCE(NULLIF(btrim(p->>'replace_payment'), ''), 'none')) <> 'none' THEN
            RETURN jsonb_build_object('ok', false, 'code', 'payment_not_found',
                'reason', 'No running payment with this name was found. Ask the user which one, or call again with replace_payment = none.');
        END IF;
        -- zwei Zahlungen im selben Monat aus verschiedenen Ketten: das ist nicht EIN bisheriger Plan (zwei Partner)
        SELECT jsonb_agg(DISTINCT jsonb_build_object('id', q.id, 'name', q.name, 'amount', abs(q.amount))) INTO v_cand
        FROM finance.recurring_payments q
        WHERE q.id = ANY (v_rows) AND EXISTS (
            SELECT 1 FROM finance.fn_recurring_due_open(v_as_of, v_as_of + 400) o1
            JOIN finance.fn_recurring_due_open(v_as_of, v_as_of + 400) o2
              ON date_trunc('month', o2.due_date) = date_trunc('month', o1.due_date) AND o2.recurring_payment_id = ANY (v_rows)
            WHERE o1.recurring_payment_id = q.id
              AND finance.fn_recurring_lineage_head(o2.recurring_payment_id) <> finance.fn_recurring_lineage_head(q.id));
        IF v_cand IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'several_prepayments', 'candidates', v_cand,
                'reason', 'Several running payments could be the previous advance payment. Ask the user which one this assessment replaces, then call again with replace_payment = its name, or none.');
        END IF;
    END IF;

    -- Konto: genannt > Konto der bisherigen Steuerzahlung > einziges Girokonto
    IF NULLIF(btrim(p->>'account_name'), '') IS NOT NULL THEN
        SELECT x.id, x.candidates INTO v_acc, v_cand FROM finance.fn_resolve_account(btrim(p->>'account_name'), ARRAY['cash']) x;
    ELSE
        SELECT q.account_id INTO v_acc FROM finance.recurring_payments q JOIN finance.accounts a ON a.id = q.account_id AND a.status = 'active'
        WHERE q.id = ANY (v_rows) ORDER BY q.valid_from DESC, q.id DESC LIMIT 1;
        IF v_acc IS NULL THEN
            SELECT q.account_id INTO v_acc
            FROM finance.tax_assessments t JOIN finance.tax_assessment_payments ap ON ap.tax_assessment_id = t.id
            JOIN finance.recurring_payments q ON q.id = ap.recurring_payment_id
            JOIN finance.accounts a ON a.id = q.account_id AND a.status = 'active'
            WHERE t.person_id IS NOT DISTINCT FROM v_person ORDER BY t.assessment_date DESC, q.id DESC LIMIT 1;
        END IF;
        IF v_acc IS NULL THEN
            SELECT CASE WHEN count(*) = 1 THEN min(a.id) END,
                   jsonb_agg(jsonb_build_object('id', a.id, 'name', a.name, 'label', finance.fn_account_label(a.emoji, a.account_type, a.name)) ORDER BY a.id)
            INTO v_acc, v_cand
            FROM finance.accounts a WHERE a.status = 'active' AND a.account_type = 'cash' AND a.currency = 'EUR'
              AND (v_person IS NULL OR a.owner_person_id IS NULL OR a.owner_person_id = v_person);
        END IF;
    END IF;
    IF v_acc IS NULL AND (v_pre IS NOT NULL OR v_bal > 0 OR NULLIF(btrim(p->>'account_name'), '') IS NOT NULL) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'account_required', 'candidates', COALESCE(v_cand, '[]'::jsonb),
            'reason', 'Ask the user from which account the tax is paid, then call again with account_name.');
    END IF;
    IF (SELECT a.currency FROM finance.accounts a WHERE a.id = v_acc) <> 'EUR' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'account_required', 'candidates', '[]'::jsonb,
            'reason', 'This account is not kept in EUR, but the tax is paid in EUR. Ask the user for a EUR account, then call again with account_name.');
    END IF;
    SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) INTO v_label FROM finance.accounts a WHERE a.id = v_acc;

    -- Nachzahlung / Erstattung: ein Termin
    IF v_inc IS NOT NULL THEN
        v_day := CASE WHEN v_bal > 0 THEN COALESCE(v_due, v_dl) WHEN v_bal < 0 THEN finance.fn_tax_notice_date(v_date) END;
        IF v_bal <> 0 AND v_acc IS NOT NULL THEN
            -- gebucht: von Hand (Betrag, Tag +-14) oder auf die Zahlung dieses Bescheids (jeder Betrag: Zuschlag, berichtigte Lesung).
            -- Eine Erstattung gilt wie in fn_reconcile_open_due erst nach finance.tax_refund_wait_days als erledigt: das Finanzamt nennt keinen Tag
            v_settled := COALESCE(CASE WHEN EXISTS (
                    SELECT 1 FROM finance.transactions t WHERE t.account_id = v_acc AND t.amount = -v_bal
                       AND t.recurring_payment_id IS NULL AND abs(t.transaction_date - v_day) <= 14) THEN 'booked' END,
                (SELECT CASE WHEN abs(sum(x.amount)) < abs(v_bal) THEN 'booked_less' ELSE 'booked' END FROM (SELECT DISTINCT t.id, t.amount
                    FROM finance.tax_assessments a JOIN finance.tax_assessment_payments ap ON ap.tax_assessment_id = a.id
                    JOIN finance.recurring_payments q ON q.id = ap.recurring_payment_id AND sign(q.amount) = sign(-v_bal)
                    JOIN finance.transactions t ON t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(q.id))
                    WHERE a.kind = 'income_tax' AND a.tax_year = v_year AND a.person_id IS NOT DISTINCT FROM v_person
                      AND (a.assessment_date = v_date OR (t.recurring_due_date = v_day AND -v_bal IN (q.amount, t.amount)))) x HAVING count(*) > 0),
                CASE WHEN v_bal < 0 AND v_day <= v_as_of - v_wait OR v_bal > 0 AND NOT finance.fn_tax_date_open(v_acc, v_day, v_as_of) THEN 'assumed' END);
        END IF;
        IF v_bal <> 0 AND v_acc IS NOT NULL AND COALESCE(v_settled, 'assumed') = 'assumed' THEN
            -- schon eingeplant: aus einem Bescheid dieses Jahres (gleicher Tag) oder von Hand (Name, Tag +-14)
            SELECT q.id INTO v_keep
            FROM finance.recurring_payments q JOIN finance.fn_recurring_due_open(v_day - 14, v_day + 14) o ON o.recurring_payment_id = q.id
            LEFT JOIN finance.tax_assessment_payments ap ON ap.recurring_payment_id = q.id
            LEFT JOIN finance.tax_assessments t ON t.id = ap.tax_assessment_id
            WHERE q.account_id = v_acc AND q.amount = -v_bal AND q.target_account_id IS NULL AND finance.fn_recurring_is_single(q.id)
              AND ((t.kind = 'income_tax' AND t.tax_year = v_year AND t.person_id IS NOT DISTINCT FROM v_person AND o.due_date = v_day)
                   OR (t.id IS NULL AND q.name ~* 'steuer|finanzamt'))
            ORDER BY t.id NULLS LAST, abs(o.due_date - v_day), q.id LIMIT 1;
            -- ein noch offener Termin geht der Annahme vor, die Zahlung sei laengst erledigt
            v_settled := CASE WHEN v_keep IS NULL THEN v_settled END;  v_plan_inc := v_settled IS NULL;
        END IF;
        -- offene Zahlungen frueherer Bescheide dieses Jahres enden; eine schon faellige bleibt nur, wenn der neue sie als
        -- bezahlt enthaelt (sie ist abgebucht, nur noch in keinem Auszug)
        SELECT COALESCE(array_agg(DISTINCT q.id), '{}') INTO v_end_inc
        FROM finance.tax_assessments t
        JOIN finance.tax_assessment_payments ap ON ap.tax_assessment_id = t.id
        JOIN finance.recurring_payments q ON q.id = ap.recurring_payment_id AND q.valid_to > q.valid_from
        JOIN finance.fn_recurring_due_open(v_as_of - 400, v_as_of + 800) o ON o.recurring_payment_id = q.id
        WHERE t.kind = 'income_tax' AND t.tax_year = v_year AND t.person_id IS NOT DISTINCT FROM v_person
          AND q.id IS DISTINCT FROM v_keep
          AND NOT (q.amount < 0 AND t.assessment_date < v_date AND o.due_date < v_as_of AND v_paid >= t.paid_total + t.balance - 0.005);
    END IF;
    IF v_pre IS NOT NULL THEN
        v_plan := finance.fn_tax_prepayment_plan(v_rows, v_acc, v_pre, v_as_of);
    END IF;

    -- derselbe Bescheid, und es gibt nichts mehr zu tun
    IF (v_inc IS NULL OR (v_same.id IS NOT NULL AND v_same.assessed_total = v_tax AND v_same.paid_total = v_paid AND v_same.refunded_total = v_ref
                          AND cardinality(v_end_inc) = 0 AND (NOT v_plan_inc OR v_keep IS NOT NULL
                               OR (v_bal < 0 AND NULLIF(btrim(p->>'account_name'), '') IS NULL))))
       AND (v_pre IS NULL OR (v_plan->>'cut' IS NULL AND EXISTS (SELECT 1 FROM finance.tax_assessments a WHERE a.kind = 'prepayment'
                          AND a.person_id IS NOT DISTINCT FROM v_person AND a.assessment_date = v_date))) THEN
        RETURN jsonb_build_object('ok', false, 'code', 'already_imported',
            'reason', 'This tax assessment dated ' || v_date || ' is already saved. Nothing was changed or planned twice.');
    END IF;
    v_hash := md5(jsonb_build_array(v_acc, v_person, v_bal, v_day, v_keep, v_plan_inc, v_settled, to_jsonb(v_end_inc), v_plan)::text);
    IF NULLIF(p->>'plan_hash', '') IS NOT NULL AND p->>'plan_hash' <> v_hash THEN
        RETURN jsonb_build_object('ok', false, 'code', 'stale_preview',
            'reason', 'Something changed since the card was shown, nothing was saved. Call the tool again for a fresh card.');
    END IF;

    -- Karte
    v_l := v_l || CASE WHEN v_year IS NOT NULL THEN jsonb_build_array(jsonb_build_object('label', 'finance.label.tax_year', 'kind', 'text', 'value', v_year::text)) ELSE '[]'::jsonb END
        || jsonb_build_array(
            CASE WHEN v_person IS NULL THEN core.fn_ui_tpl('finance.tax.joint', jsonb_build_object('names',
                     COALESCE((SELECT string_agg(split_part(x, ' ', 1), ', ') FROM unnest(v_names) x), '—')))
                 ELSE jsonb_build_object('kind', 'text', 'value', v_names[1]) END || jsonb_build_object('label', 'finance.label.tax_for'),
            core.fn_ui_date(v_date) || jsonb_build_object('label', 'finance.label.tax_assessment_date'));
    IF v_inc IS NOT NULL THEN
        IF v_old.id IS NOT NULL THEN
            v_l := v_l || jsonb_build_array(core.fn_ui_date(v_old.assessment_date) || jsonb_build_object('label', 'finance.label.tax_replaces'),
                core.fn_ui_tpl('finance.tax.assessed_before', jsonb_build_object('amount', core.fn_ui_money(v_tax), 'before', core.fn_ui_money(v_old.assessed_total)))
                    || jsonb_build_object('label', 'finance.label.tax_assessed'));
            IF cardinality(v_end_inc) > 0 THEN
                v_n := v_n || jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.tax_replaced'));
            END IF;
        ELSE
            v_l := v_l || jsonb_build_array(jsonb_build_object('label', 'finance.label.tax_assessed') || CASE
                WHEN (SELECT count(*) > 1 FROM jsonb_array_elements_text(COALESCE(NULLIF(v_inc->'assessed'->'parts', 'null'), '[]')) e WHERE e::numeric <> 0)
                THEN core.fn_ui_tpl('finance.tax.assessed_all', jsonb_build_object('amount', core.fn_ui_money(v_tax))) ELSE core.fn_ui_money(v_tax) END);
        END IF;
        v_l := v_l || jsonb_build_array(core.fn_ui_money(v_paid) || jsonb_build_object('label', 'finance.label.tax_paid'));
        IF v_ref <> 0 THEN
            v_l := v_l || jsonb_build_array(core.fn_ui_money(v_ref) || jsonb_build_object('label', 'finance.label.tax_refunded'));
        END IF;
        v_l := v_l || jsonb_build_array(core.fn_ui_money(abs(v_bal)) || jsonb_build_object('label',
                   CASE WHEN v_bal < 0 THEN 'finance.label.tax_refund_open' ELSE 'finance.label.tax_back_payment' END));
        IF v_bal > 0 THEN
            v_l := v_l || jsonb_build_array(core.fn_ui_date(v_day) || jsonb_build_object('label', 'finance.label.due_on'));
        END IF;
        IF v_plan_inc AND (v_bal < 0 OR v_pre IS NULL) THEN
            v_l := v_l || jsonb_build_array(jsonb_build_object('kind', 'text', 'value', v_label, 'label',
                       CASE WHEN v_bal < 0 THEN 'finance.label.tax_refund_account' ELSE 'finance.label.tax_planned_account' END));
        END IF;
        v_debit := COALESCE(v_inc->>'direct_debit', 'unknown');
        v_n := v_n || jsonb_build_array(jsonb_build_object('kind', 'note', 'params',
                   jsonb_build_object('amount', core.fn_ui_money(abs(v_bal)), 'date', core.fn_ui_date(v_day), 'year', v_year::text), 'value', CASE
                   WHEN v_bal = 0 THEN 'finance.note.tax_nothing_due' WHEN v_settled = 'booked_less' THEN 'finance.note.tax_booked_less'
                   WHEN v_settled = 'booked' THEN CASE WHEN v_bal > 0 THEN 'finance.note.tax_payment_settled' ELSE 'finance.note.tax_refund_settled' END
                   WHEN v_settled = 'assumed' THEN CASE WHEN v_bal > 0 THEN 'finance.note.tax_payment_assumed' ELSE 'finance.note.tax_refund_assumed' END
                   WHEN v_bal < 0 THEN 'finance.note.tax_refund'
                   WHEN v_day < v_as_of THEN CASE v_debit WHEN 'yes' THEN 'finance.note.tax_pay_debit_past'
                        WHEN 'no' THEN 'finance.note.tax_pay_overdue' ELSE 'finance.note.tax_pay_overdue_unknown' END
                   WHEN v_debit = 'yes' THEN 'finance.note.tax_pay_debit'
                   WHEN v_debit = 'no' THEN 'finance.note.tax_pay_transfer'
                   ELSE 'finance.note.tax_pay_unknown' END));
    END IF;
    IF v_pre IS NOT NULL THEN
        SELECT v_l || COALESCE(jsonb_agg(jsonb_build_object('kind', 'raw', 'value', core.fn_ui_tpl('finance.tax.term', jsonb_build_object(
                   'date', core.fn_ui_date((e->>'date')::date), 'amount', core.fn_ui_money((e->>'amount')::numeric)))) ORDER BY e->>'date'), '[]'::jsonb)
        INTO v_l FROM jsonb_array_elements(v_plan->'terms') e;
        IF v_plan->'from' <> 'null'::jsonb THEN
            v_l := v_l || jsonb_build_array(jsonb_build_object('kind', 'raw', 'value', core.fn_ui_tpl('finance.tax.term_from', jsonb_build_object(
                       'date', core.fn_ui_date((v_plan->'from'->>'date')::date), 'amount', core.fn_ui_money((v_plan->'from'->>'amount')::numeric)))));
        END IF;
        IF NOT (v_plan->>'past')::boolean THEN
            v_l := v_l || jsonb_build_array(jsonb_build_object('kind', 'text', 'value', v_label, 'label', 'finance.label.tax_planned_account'));
        END IF;
        -- je bisherige Zahlung die erste Zeile, die ab dem Stichtag noch gelaufen waere
        FOR r IN
            SELECT DISTINCT ON (finance.fn_recurring_lineage_head(q.id)) q.name, q.amount, finance.fn_recurring_is_single(q.id) AS single
            FROM finance.recurring_payments q
            JOIN finance.fn_recurring_due_open((v_plan->>'cut')::date, (v_plan->>'cut')::date + 400) o ON o.recurring_payment_id = q.id
            WHERE q.id IN (SELECT e::int FROM jsonb_array_elements_text(v_plan->'end') e)
            ORDER BY finance.fn_recurring_lineage_head(q.id), o.due_date
        LOOP
            v_l := v_l || jsonb_build_array(jsonb_build_object('kind', 'raw', 'value', core.fn_ui_tpl(
                CASE WHEN r.single THEN 'finance.tax.replaces_single' ELSE 'finance.tax.replaces_running' END, jsonb_build_object(
                    'date', core.fn_ui_date((v_plan->>'cut')::date), 'name', r.name, 'amount', core.fn_ui_money(abs(r.amount))))));
        END LOOP;
        v_debit := COALESCE(v_pre->>'direct_debit', 'unknown');
        SELECT v_n || COALESCE(jsonb_agg(jsonb_build_object('kind', 'note', 'value', x.k, 'params',
                   CASE WHEN x.k = 'finance.note.tax_prepay_rest' THEN jsonb_build_object('date', core.fn_ui_date((v_plan->>'rest')::date)) ELSE '{}'::jsonb END) ORDER BY x.ord), '[]'::jsonb)
        INTO v_n FROM (VALUES
            (1, CASE WHEN (v_plan->>'past')::boolean THEN 'finance.note.tax_prepay_past' WHEN v_plan->>'cut' IS NULL THEN 'finance.note.tax_prepay_same' END),
            (2, CASE WHEN v_plan->>'rest' IS NOT NULL THEN 'finance.note.tax_prepay_rest' WHEN v_plan->>'cut' IS NOT NULL AND v_plan->>'from' IS NOT NULL THEN 'finance.note.tax_prepay_until' END),
            (3, CASE WHEN NOT (v_plan->>'past')::boolean THEN CASE v_debit WHEN 'yes' THEN 'finance.note.tax_prepay_debit' WHEN 'no' THEN 'finance.note.tax_prepay_transfer' ELSE 'finance.note.tax_prepay_unknown' END END),
            (4, CASE WHEN (v_plan->>'extra')::boolean THEN 'finance.note.tax_prepay_extra' END)) x(ord, k)
        WHERE x.k IS NOT NULL;
        IF v_plan->'gap' <> 'null'::jsonb THEN
            v_n := v_n || jsonb_build_array(jsonb_build_object('kind', 'note', 'params', jsonb_build_object('from', core.fn_ui_date((v_plan->'gap'->>'from')::date),
                       'until', core.fn_ui_date((v_plan->'gap'->>'until')::date)), 'value', CASE WHEN v_plan->'gap'->'from' = v_plan->'gap'->'until'
                       THEN 'finance.note.tax_prepay_gap_one' ELSE 'finance.note.tax_prepay_gap' END));
        END IF;
    END IF;
    v_l := v_l || jsonb_build_array(CASE WHEN v_dl >= v_as_of THEN core.fn_ui_date(v_dl) || jsonb_build_object('label', 'finance.label.tax_objection')
               ELSE core.fn_ui_tpl('finance.tax.objection_over', jsonb_build_object('date', core.fn_ui_date(v_dl)))
                    || jsonb_build_object('label', 'finance.label.tax_objection_over') END) || v_n;

    -- Schreiben: Steuerbescheid
    IF v_inc IS NOT NULL THEN
        INSERT INTO finance.tax_assessments (kind, tax_year, person_id, assessment_date, assessed_total, paid_total, refunded_total, due_date)
        VALUES ('income_tax', v_year, v_person, v_date, v_tax, v_paid, v_ref, CASE WHEN v_bal > 0 THEN v_due END)
        ON CONFLICT ON CONSTRAINT finance_tax_assessments_uq DO UPDATE
            SET assessed_total = EXCLUDED.assessed_total, paid_total = EXCLUDED.paid_total, refunded_total = EXCLUDED.refunded_total, due_date = EXCLUDED.due_date
        RETURNING id INTO v_id;
        UPDATE finance.recurring_payments SET valid_to = valid_from WHERE id = ANY (v_end_inc);
        v_ended := v_end_inc;
        IF v_plan_inc THEN
            v_rp := COALESCE(v_keep, finance.fn_add_recurring_payment(v_acc, -v_bal,
                core.fn_owner_ui_text(CASE WHEN v_bal > 0 THEN 'finance.tax.name_back_payment' ELSE 'finance.tax.name_refund' END,
                                      jsonb_build_object('year', v_year::text)) || CASE WHEN v_person IS NULL THEN '' ELSE ' ' || v_names[1] END,
                1::smallint, 'year', NULL, v_day, v_day, v_day + 1, 'active', NULL));
            INSERT INTO finance.tax_assessment_payments VALUES (v_id, v_rp) ON CONFLICT DO NOTHING;
            v_pays := v_pays || jsonb_build_array(jsonb_build_object('recurring_payment_id', v_rp, 'amount', -v_bal, 'date', v_day,
                          'role', CASE WHEN v_bal > 0 THEN 'back_payment' ELSE 'expected_refund' END));
        END IF;
    END IF;

    -- Schreiben: Vorauszahlungen. Die alten Zeilen bleiben active (Termine vor dem Stichtag sind noch faellig)
    IF v_pre IS NOT NULL THEN
        INSERT INTO finance.tax_assessments (kind, person_id, assessment_date) VALUES ('prepayment', v_person, v_date)
        ON CONFLICT ON CONSTRAINT finance_tax_assessments_uq DO UPDATE SET assessment_date = EXCLUDED.assessment_date
        RETURNING id INTO v_pid;
        UPDATE finance.recurring_payments SET valid_to = GREATEST(valid_from, (v_plan->>'cut')::date)
        WHERE id IN (SELECT e::int FROM jsonb_array_elements_text(v_plan->'end') e);
        v_ended := v_ended || ARRAY(SELECT e::int FROM jsonb_array_elements_text(v_plan->'end') e);
        INSERT INTO finance.tax_assessment_payments
        SELECT v_pid, e::int FROM jsonb_array_elements_text(v_plan->'keep') e ON CONFLICT DO NOTHING;
        v_prev := (v_plan->>'predecessor_id')::int;
        FOR r IN SELECT e, ord FROM jsonb_array_elements(v_plan->'new') WITH ORDINALITY x(e, ord) ORDER BY ord LOOP
            v_rp := finance.fn_add_recurring_payment(v_acc, -(r.e->>'amount')::numeric,
                core.fn_owner_ui_text('finance.tax.name_prepayment') || CASE WHEN v_person IS NULL THEN '' ELSE ' ' || v_names[1] END,
                CASE WHEN (r.e->>'single')::boolean THEN 1 ELSE 3 END::smallint,
                CASE WHEN (r.e->>'single')::boolean THEN 'year' ELSE 'month' END::finance.schedule_unit,
                CASE WHEN NOT (r.e->>'single')::boolean AND extract(day FROM (r.e->>'first')::date) <= 28
                     THEN extract(day FROM (r.e->>'first')::date)::smallint END,
                (r.e->>'first')::date, (r.e->>'first')::date, (r.e->>'until')::date, 'active', NULL);
            -- die erste laufende Zeile haengt an der alten Kette: das gelernte Mandat gilt weiter
            IF NOT (r.e->>'single')::boolean AND ((r.e->>'chained')::boolean OR r.ord = 1) THEN
                UPDATE finance.recurring_payments SET predecessor_id = v_prev WHERE id = v_rp;
            END IF;
            v_prev := v_rp;
            INSERT INTO finance.tax_assessment_payments VALUES (v_pid, v_rp);
            v_pays := v_pays || jsonb_build_array(jsonb_build_object('recurring_payment_id', v_rp, 'role', 'advance_payment',
                          'amount', -(r.e->>'amount')::numeric, 'date', r.e->>'first'));
        END LOOP;
    END IF;

    RETURN jsonb_build_object('ok', true, 'tax_assessment_id', COALESCE(v_id, v_pid), 'prepayment_assessment_id', v_pid, 'balance', v_bal,
        'objection_deadline', v_dl, 'replaces', v_old.assessment_date, 'payments', v_pays, 'ended_payment_ids', to_jsonb(v_ended),
        'tell_user', finance.fn_tax_assessment_report(v_year, v_old.assessment_date, cardinality(v_end_inc) > 0, v_bal, v_day, v_settled, v_inc->>'direct_debit', v_plan, v_pre->>'direct_debit', v_dl, v_as_of),
        'effective', jsonb_build_object('as_of', v_as_of, 'plan_hash', v_hash), 'card_lines', v_l);
END;
$$;

-- ============================================================
-- fn_tax_date_open (READ HELPER, STABLE) -- ist eine Steuerzahlung an diesem Tag auf diesem Konto noch zu planen?
--   Nein, wenn sie schon im Startstand (fn_recurring_valid_from) oder im letzten Abgleich steckt. Sonst ja ab heute; davor
--   hoechstens 90 Tage (Rueckfenster von fn_recurring_due_open), auf einem nie abgeglichenen Konto hoechstens 10: eine
--   aeltere Zahlung ist dort laengst abgebucht.
--   Eingabe: p_account_id, p_date, p_as_of. Rueckgabe: boolean.
--   Tests: tests/db/finance/test_fn_import_tax_assessment.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_tax_date_open(p_account_id int, p_date date, p_as_of date)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN finance.fn_recurring_valid_from(p_account_id, p_date) <= p_date
       AND (p_date >= p_as_of
            OR (p_date >= p_as_of - 90
                AND p_date > COALESCE((SELECT a.last_reconciled_at FROM finance.accounts a WHERE a.id = p_account_id), p_as_of - 11)));
END;
$$;

-- ============================================================
-- fn_tax_printed_amount (rein, IMMUTABLE) -- gedruckter Betrag aus {parts:[...], total}: Summe der Spalten, sonst die Summe
--   mismatch = beide gedruckt und verschieden (Lesefehler). Rueckgabe: TABLE(amount, mismatch); nichts gedruckt -> NULL, false.
--   Tests: tests/db/finance/test_fn_import_tax_assessment.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_tax_printed_amount(p jsonb)
RETURNS TABLE(amount numeric, mismatch boolean) LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(x.total, x.parts), COALESCE(abs(x.total - x.parts) > 0.005, false)
    FROM (SELECT (SELECT sum(e::numeric) FROM jsonb_array_elements_text(
                     CASE WHEN jsonb_typeof(p->'parts') = 'array' THEN p->'parts' ELSE '[]'::jsonb END) e) AS parts,
                 NULLIF(p->>'total', '')::numeric AS total) x;
$$;
