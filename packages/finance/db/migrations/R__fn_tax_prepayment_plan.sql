-- ============================================================
-- fn_tax_prepayment_plan (READ HELPER, STABLE) -- Vorauszahlungsbescheid gegen den bisherigen Plan: was endet, was kommt neu
--   Vergleicht je Kalendermonat ab dem ersten Monat im Bescheid (ein anderer Buchungstag mit gleichem Betrag ist kein
--   Unterschied). Ein gebuchter oder uebersprungener Monat ist erledigt. Stichtag (cut) = erster Monat mit anderem Betrag, der
--   fruehere der beiden Tage; davor bleibt der alte Plan. Ab dem Stichtag enden die alten Zeilen, gleiche Betraege im
--   3-Monats-Raster werden je eine neue Zeile (chained = schliesst an die vorige an), ein Termin ausserhalb eine Einmalzahlung.
--   Ohne "ab Folgejahr" im Bescheid ersetzt er nur bis zum letzten gedruckten Termin (rest); danach laeuft der alte Plan in
--   derselben Kette weiter. Faellt kein alter Termin in diese Spanne (nachtraegliche Einzelzahlung), endet nichts (extra).
--   Eingabe: p_rows (alte Zeilen), p_account_id, p_pre {dates:[{date,parts,total}], ongoing:{from_date,parts,total}}, p_as_of.
--   Rueckgabe: {cut, end:[id], keep:[id], new:[{first, until, amount, single, chained}], predecessor_id, terms:[{date,amount}]
--   (offene Termine bis zum Folgejahr), from:{date,amount}, gap:{from,until}, past, extra, rest};
--   gap = erste Reihe von Quartalsterminen ab dem uebernaechsten Monat, fuer die kein Betrag gelesen wurde (NULL = keine): die
--   Karte weist darauf hin, statt eine ueberlesene Zeile still wegzulassen. past = kein Termin mehr offen.
--   Tests: tests/db/finance/test_fn_import_tax_assessment.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_tax_prepayment_plan(p_rows int[], p_account_id int, p_pre jsonb, p_as_of date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    c_quarter CONSTANT interval := interval '3 months';
    c_window  CONSTANT interval := interval '24 months';
    v_from  DATE := NULLIF(p_pre->'ongoing'->>'from_date', '')::date;
    v_rate  NUMERIC := (SELECT x.amount FROM finance.fn_tax_printed_amount(p_pre->'ongoing') x);
    v_terms JSONB;      -- gedruckte Termine [{date, amount}] vor v_from
    v_all   JSONB;      -- alle Termine des Bescheids im Vergleichszeitraum, noch zu planen
    v_until DATE;
    v_done  DATE;
    v_cut   DATE;
    v_moved BOOLEAN;
    v_new   JSONB := '[]'::jsonb;
    v_first DATE; v_last DATE; v_amt NUMERIC; v_chain BOOLEAN := false; v_open BOOLEAN;
    v_gap   JSONB;  v_extra BOOLEAN := false;  v_rest DATE;
    v_out   JSONB := '[]'::jsonb;
    r       RECORD;
BEGIN
    IF v_rate IS NULL THEN v_from := NULL; END IF;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('date', (e->>'date')::date, 'amount', x.amount) ORDER BY e->>'date'), '[]'::jsonb)
    INTO v_terms
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_pre->'dates') = 'array' THEN p_pre->'dates' ELSE '[]'::jsonb END) e,
         LATERAL finance.fn_tax_printed_amount(e) x
    WHERE v_from IS NULL OR (e->>'date')::date < date_trunc('month', v_from);
    SELECT COALESCE(CASE WHEN v_from IS NOT NULL THEN (GREATEST(v_from, p_as_of) + c_window)::date END, max((e->>'date')::date)) INTO v_until FROM jsonb_array_elements(v_terms) e;
    v_until := (date_trunc('month', v_until) + interval '1 month - 1 day')::date;

    SELECT max(x.d) INTO v_done FROM (
        SELECT t.recurring_due_date AS d FROM finance.transactions t WHERE t.recurring_payment_id = ANY (p_rows)
        UNION ALL
        SELECT k.due_date FROM finance.recurring_payment_skips k WHERE k.recurring_payment_id = ANY (p_rows)) x;

    SELECT COALESCE(jsonb_agg(jsonb_build_object('date', n.d, 'amount', n.a) ORDER BY n.d), '[]'::jsonb) INTO v_all
    FROM (SELECT (e->>'date')::date AS d, (e->>'amount')::numeric AS a FROM jsonb_array_elements(v_terms) e
          UNION ALL
          SELECT g::date, v_rate FROM generate_series(v_from::timestamp, v_until::timestamp, c_quarter) g) n
    WHERE finance.fn_tax_date_open(p_account_id, n.d, p_as_of)
      AND (v_done IS NULL OR date_trunc('month', n.d) > date_trunc('month', v_done));

    v_moved := EXISTS (SELECT 1 FROM finance.recurring_payments o WHERE o.id = ANY (p_rows) AND o.account_id <> p_account_id);
    SELECT min(LEAST(o.d, n.d)) INTO v_cut
    FROM (SELECT date_trunc('month', (e->>'date')::date) AS m, min((e->>'date')::date) AS d, sum((e->>'amount')::numeric) AS a
          FROM jsonb_array_elements(v_all) e GROUP BY 1) n
    FULL JOIN (
          SELECT date_trunc('month', u.due_date) AS m, min(u.due_date) AS d, sum(abs(q.amount)) AS a
          FROM finance.fn_recurring_due_open(p_as_of - 90, v_until) u
          JOIN finance.recurring_payments q ON q.id = u.recurring_payment_id
          WHERE q.id = ANY (p_rows) AND finance.fn_tax_date_open(q.account_id, u.due_date, p_as_of)
          GROUP BY 1) o USING (m)
    WHERE m >= (SELECT min(date_trunc('month', (e->>'date')::date)) FROM jsonb_array_elements(
                    v_terms || CASE WHEN v_from IS NULL THEN '[]'::jsonb ELSE jsonb_build_array(jsonb_build_object('date', v_from)) END) e)
      AND (COALESCE(o.a, 0) <> COALESCE(n.a, 0) OR (v_moved AND COALESCE(n.a, 0) > 0));

    -- ein Termin im naechsten Monat ist nicht mehr zu aendern und fehlt im Bescheid zu Recht
    WITH t AS (SELECT (e->>'date')::date AS d, date_trunc('month', (e->>'date')::date) AS m FROM jsonb_array_elements(v_terms) e
               WHERE extract(month FROM (e->>'date')::date) IN (3, 6, 9, 12)),
         x AS (SELECT g::date AS d FROM generate_series(COALESCE(v_from, (SELECT max(t.d) FROM t)) - c_quarter, p_as_of + interval '1 month', -c_quarter) g
               WHERE date_trunc('month', g) NOT IN (SELECT t.m FROM t)),
         f AS (SELECT min(x.d) AS d FROM x)
    SELECT jsonb_build_object('from', f.d, 'until', (SELECT max(x.d) FROM x WHERE NOT EXISTS (SELECT 1 FROM t WHERE t.d > f.d AND t.d < x.d)))
    INTO v_gap FROM f WHERE f.d IS NOT NULL;

    IF v_cut IS NOT NULL AND v_from IS NULL
       AND EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(v_until + 1, (v_until + c_window)::date) u WHERE u.recurring_payment_id = ANY (p_rows)) THEN
        IF NOT EXISTS (SELECT 1 FROM finance.fn_recurring_due_open(v_cut, v_until) u WHERE u.recurring_payment_id = ANY (p_rows)) THEN
            v_extra := true;
        ELSE
            SELECT max((e->>'date')::date) INTO v_rest FROM jsonb_array_elements(v_terms) e;
            SELECT v_all || jsonb_agg(jsonb_build_object('date', u.due_date, 'amount', abs(q.amount)) ORDER BY u.due_date),
                   min(u.due_date) FILTER (WHERE q.valid_to IS NULL AND q.schedule_unit = 'month' AND q.schedule_interval = 3)
            INTO v_all, v_from
            FROM finance.fn_recurring_due_open(v_until + 1, (v_until + c_window)::date) u
            JOIN finance.recurring_payments q ON q.id = u.recurring_payment_id
            WHERE q.id = ANY (p_rows);
            SELECT (e->>'amount')::numeric INTO v_rate FROM jsonb_array_elements(v_all) e WHERE (e->>'date')::date = v_from;
        END IF;
    END IF;

    IF v_cut IS NOT NULL THEN
        -- Einmalzahlungen ausserhalb des Rasters
        SELECT COALESCE(jsonb_agg(jsonb_build_object('first', d, 'until', d + 1, 'amount', a, 'single', true, 'chained', false)), '[]'::jsonb)
        INTO v_new
        FROM (SELECT (e->>'date')::date AS d, (e->>'amount')::numeric AS a FROM jsonb_array_elements(v_all) e) t
        WHERE a > 0 AND d >= date_trunc('month', v_cut) AND extract(month FROM d) NOT IN (3, 6, 9, 12);

        FOR r IN
            SELECT t.d, t.a, v_from IS NOT NULL AND t.d >= v_from AS ongoing,
                   lead(t.d) OVER (ORDER BY t.d) AS nd
            FROM (SELECT (e->>'date')::date AS d, (e->>'amount')::numeric AS a FROM jsonb_array_elements(v_all) e) t
            WHERE t.a > 0 AND t.d >= date_trunc('month', v_cut) AND extract(month FROM t.d) IN (3, 6, 9, 12)
            ORDER BY t.d
        LOOP
            v_open := r.ongoing;
            IF v_first IS NULL THEN
                v_first := r.d; v_amt := r.a;
            ELSIF r.a <> v_amt OR r.d <> (v_last + c_quarter)::date THEN
                -- lueckenlos: bis zum naechsten Beginn, sonst fehlte die Zahlung dazwischen in der Monatsrechnung
                v_out := v_out || jsonb_build_object('first', v_first, 'amount', v_amt, 'single', false, 'chained', v_chain,
                             'until', CASE WHEN r.d = (v_last + c_quarter)::date THEN r.d ELSE v_last + 1 END);
                v_chain := r.d = (v_last + c_quarter)::date;
                v_first := r.d; v_amt := r.a;
            END IF;
            v_last := r.d;
            EXIT WHEN v_open;
        END LOOP;
        IF v_first IS NOT NULL THEN
            v_out := v_out || jsonb_build_object('first', v_first, 'amount', v_amt, 'single', false, 'chained', v_chain,
                         'until', CASE WHEN v_open THEN NULL ELSE v_last + 1 END);
        END IF;
        v_new := v_out || v_new;
    END IF;

    RETURN jsonb_build_object(
        'cut', v_cut, 'new', v_new,
        'end', (SELECT COALESCE(jsonb_agg(q.id ORDER BY q.id), '[]'::jsonb) FROM finance.recurring_payments q
                WHERE q.id = ANY (p_rows) AND v_cut IS NOT NULL AND NOT v_extra AND (q.valid_to IS NULL OR (q.valid_to > v_cut AND q.valid_to > q.valid_from))),
        'keep', (SELECT COALESCE(jsonb_agg(q.id ORDER BY q.id), '[]'::jsonb) FROM finance.recurring_payments q
                 WHERE q.id = ANY (p_rows) AND (q.valid_to IS NULL OR (q.valid_to > q.valid_from AND q.valid_to > p_as_of))
                   AND (v_cut IS NULL OR v_extra OR q.valid_from < v_cut)),
        -- eine Einmalzahlung bekommt nie einen Nachfolger (sie zaehlte sonst in die Monatsrechnung)
        'predecessor_id', (SELECT max(finance.fn_recurring_lineage_head(q.id)) FROM finance.recurring_payments q
                           WHERE q.id = ANY (p_rows) AND NOT v_extra AND NOT finance.fn_recurring_is_single(q.id)),
        'terms', (SELECT COALESCE(jsonb_agg(e ORDER BY e->>'date'), '[]'::jsonb) FROM jsonb_array_elements(v_all) e
                  WHERE v_from IS NULL OR (e->>'date')::date < v_from),
        'from', CASE WHEN v_from IS NOT NULL THEN jsonb_build_object('date', v_from, 'amount', v_rate) END,
        'gap', v_gap, 'past', v_cut IS NULL AND v_all = '[]'::jsonb, 'extra', v_extra, 'rest', v_rest);
END;
$$;

-- ============================================================
-- fn_tax_prepayment_rows (READ HELPER, STABLE) -- die Dauerauftrags-Zeilen, die der bisherige Vorauszahlungs-Plan einer Person sind
--   Reihenfolge: (1) p_replace genannt: Zeilen dieses Namens oder dieser id; 'none' = keine; (2) Zahlungen frueherer
--   Vorauszahlungsbescheide derselben Person; (3) freistehende laufende Ausgaben mit Einkommensteuer oder Steuer-Vorauszahlung
--   im Namen und Terminen nur im Maerz, Juni, September, Dezember, auf einem Konto der Person oder einem gemeinsamen.
--   Immer die ganze Kette. Zahlungen eines anderen Steuerbescheids zaehlen in (3) nie.
--   Eingabe: p_person_id (NULL = gemeinsam), p_replace, p_as_of. Rueckgabe: SETOF int (recurring_payments.id).
--   Tests: tests/db/finance/test_fn_import_tax_assessment.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_tax_prepayment_rows(p_person_id text, p_replace text, p_as_of date)
RETURNS SETOF int LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF lower(p_replace) = 'none' THEN
        RETURN;
    ELSIF p_replace IS NOT NULL THEN
        RETURN QUERY
        SELECT DISTINCT l.id FROM finance.recurring_payments r, LATERAL finance.fn_recurring_lineage(r.id) l(id)
        WHERE r.amount < 0 AND r.target_account_id IS NULL AND r.status = 'active' AND finance.fn_recurring_owner(r.id) IS NULL
          AND (r.id::text = p_replace OR finance.fn_name_matches(r.name, p_replace, false));
        RETURN;
    END IF;
    RETURN QUERY
    SELECT DISTINCT l.id
    FROM finance.tax_assessments a
    JOIN finance.tax_assessment_payments ap ON ap.tax_assessment_id = a.id
    CROSS JOIN LATERAL finance.fn_recurring_lineage(ap.recurring_payment_id) l(id)
    WHERE a.kind = 'prepayment' AND a.person_id IS NOT DISTINCT FROM p_person_id;
    IF FOUND THEN
        RETURN;
    END IF;
    RETURN QUERY
    SELECT DISTINCT l.id
    FROM finance.recurring_payments r
    JOIN finance.accounts acc ON acc.id = r.account_id
    CROSS JOIN LATERAL finance.fn_recurring_lineage(r.id) l(id)
    WHERE r.amount < 0 AND r.target_account_id IS NULL AND r.status = 'active'
      AND (r.valid_to IS NULL OR (r.valid_to > r.valid_from AND r.valid_to > p_as_of))
      AND r.name ~* 'einkommen\s*steuer|steuer.*vorausz' AND r.name !~* 'nachzahl|umsatz|gewerbe|grund|kfz|kraftfahr|hunde'
      AND (p_person_id IS NULL OR acc.owner_person_id IS NULL OR acc.owner_person_id = p_person_id)
      AND finance.fn_recurring_owner(r.id) IS NULL
      AND NOT EXISTS (SELECT 1 FROM finance.tax_assessment_payments ap WHERE ap.recurring_payment_id = l.id)
      AND NOT EXISTS (
          SELECT 1 FROM finance.fn_schedule_occurrences(r.first_payment_date, r.schedule_interval, r.schedule_unit,
                            r.schedule_day_of_month, r.schedule_days_of_month, r.valid_from,
                            GREATEST(r.valid_from, p_as_of) + 400) o(d)
          WHERE (r.valid_to IS NULL OR o.d < r.valid_to) AND extract(month FROM o.d) NOT IN (3, 6, 9, 12));
END;
$$;
