-- ============================================================
-- fn_statement_combined (READ, STABLE) -- Sammelzahlung: eine Auszugszeile enthaelt mehrere erwartete Zahlungen desselben Absenders
--   Letzter Schritt von fn_statement_match, nach der gierigen Zuordnung: teilt eine Geldzeile auf ein Haupt-Vorkommen und
--   hoechstens zwei weitere auf (Gehalt plus Weihnachtsgeld, Miete plus Stellplatz). Die Teile ergeben immer genau die Zeile.
--   Eingabe: p_account_id, p_cut, p_period_end, p_lines, p_matched (Treffer der Zuordnung), p_corrections [{line_idx, head, amount}].
--   Haupt-Vorkommen = Treffer der Zeile (Stufe A/C/E ueber die Gegen-IBAN). Weitere Vorkommen: offen, dieses Konto als Quelle,
--   gleiches Vorzeichen, andere Kette; nie Uebertrag, Sparplan oder Kredit; je Kette der naechste Termin.
--     Sonderzahlung (Einnahme, seltener als monatlich): Termin +-10 Tage zur Zahlung oder im Kalendermonat des Haupt-Termins;
--       dieselbe Gegen-IBAN gelernt, oder gar keine (Annahme: guessed, learn_iban). Das Haupt-Vorkommen behaelt sein Soll, der
--       ganze Mehrbetrag geht an die Sonderzahlung (mehrere: anteilig nach Soll), wenn er mindestens die Haelfte ihres Solls
--       ist. Eine Annahme gilt nur bis zum Doppelten (sonst naehme eine kleine fremde Jahreszahlung einen Gehaltszuschlag
--       und lernte den Arbeitgeber), zwei Zahlungen mit Annahme nur bei passender Summe (2,00).
--     Regelmaessige Zahlung (Stellplatz): nur mit gelernter Gegen-IBAN und passender Summe (2,00, hoechstens 5 % der Zeile);
--       enger als ein ueblicher Preisanstieg, sonst hakte eine Mieterhoehung den Stellplatz ab. Die Cent traegt die Hauptzahlung.
--     Ohne Treffer (Summe ueber 150 % der groessten): genau ein Paar gelernter Vorkommen, centgenau, Termine hoechstens 5 Tage
--       auseinander (ein Zahlungsdienst zieht viele Abos unter einer IBAN ein).
--     Hat eine Sonderzahlung mit gelernter IBAN die Zeile genommen, das Gehalt derselben IBAN ist offen und fuer sie bliebe
--       mindestens die Haelfte, wird ebenso geteilt; bliebe weniger, ist alles Gehalt (bis 150 % seines Solls); passt sie allein
--       auf den Cent, bleibt sie allein.
--   Unter mehreren gueltigen Aufteilungen gilt die kleinste Abweichung vom Soll.
--   Korrektur > 0: fester Anteil ohne Schwellen und ohne Absender-Bedingung (am Haupt-Vorkommen geht der Rest an die anderen, als Annahme nur in deren Grenzen,
--   sonst traegt es den Rest); Betrag = ganze Zeile: nur diese Zahlung. Unmoegliches bleibt ungeteilt, das meldet
--   fn_statement_match_corrected. Korrektur 0: diese Kette nimmt an der Zeile nicht teil.
--   RUECKGABE: p_matched, Teile mit combined=true; weitere Teile stage S, guessed, combined_with {name, due_date, total, rest}
--   (rest = true: der ganze Mehrbetrag ueber dem Soll der Hauptzahlung).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_combined(p_account_id int, p_cut date, p_period_end date, p_lines jsonb,
                                                         p_matched jsonb, p_corrections jsonb DEFAULT '[]'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_out      JSONB := p_matched;
    v_base     JSONB;      -- v_out ohne die Treffer der aktuellen Zeile
    v_occ      JSONB;
    v_l        RECORD;
    v_anchor   JSONB;
    v_main     JSONB;
    v_swap     JSONB;
    v_cands    JSONB;
    v_fix      JSONB;
    v_parts    JSONB;      -- [{occ-Felder, take}]
    v_main_amt NUMERIC;
    v_main_fix NUMERIC;
    v_rest     NUMERIC;
    v_abs      NUMERIC;
    v_is_rest  BOOLEAN;
    v_entries  JSONB;
BEGIN
    IF p_corrections = '[]'::jsonb AND NOT EXISTS (
           SELECT 1 FROM jsonb_array_elements(COALESCE(p_lines, '[]'::jsonb)) l WHERE NULLIF(btrim(l->>'counterparty_iban'), '') IS NOT NULL) THEN
        RETURN p_matched;
    END IF;

    SELECT COALESCE(jsonb_agg(jsonb_build_object('key', r.id || ':' || o.due_date, 'rp', r.id, 'head', h.id, 'due', o.due_date, 'name', r.name,
               'exp', round(COALESCE(finance.fn_recurring_occurrence_amount(r.id, o.due_date), r.amount), 2), 'mon', r.monthly_equivalent,
               'rare', r.amount > 0 AND r.schedule_days_of_month IS NULL AND finance.fn_period_months(r.schedule_interval, r.schedule_unit) > 1,
               'ibans', COALESCE((SELECT jsonb_agg(k.key_value) FROM finance.recurring_payment_keys k
                                  WHERE k.key_type = 'counterparty_iban'
                                    AND k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(r.id))), '[]'::jsonb))), '[]'::jsonb)
    INTO v_occ
    -- "selber Kalendermonat" reicht bis zu einem Monat ueber den Haupt-Termin hinaus
    FROM finance.fn_recurring_due_open(p_cut - 40, p_period_end + 45) o
    JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
    CROSS JOIN LATERAL (SELECT COALESCE(finance.fn_recurring_lineage_head(r.id), r.id) AS id) h
    WHERE r.account_id = p_account_id AND r.target_account_id IS NULL
      AND NOT EXISTS (SELECT 1 FROM finance.savings_plans s WHERE s.recurring_payment_id = h.id)
      AND NOT EXISTS (SELECT 1 FROM finance.loans n WHERE n.recurring_payment_id = h.id);

    FOR v_l IN
        SELECT (o.ord)::int AS idx, (o.l->>'date')::date AS d, COALESCE((o.l->>'booking_date')::date, (o.l->>'date')::date) AS real_d,
               round((o.l->>'amount')::numeric, 2) AS amt, finance.fn_normalize_account_number(o.l->>'counterparty_iban') AS iban
        FROM jsonb_array_elements(COALESCE(p_lines, '[]'::jsonb)) WITH ORDINALITY AS o(l, ord)
        WHERE (o.l->>'date')::date > p_cut AND COALESCE(NULLIF(o.l->>'kind', ''), 'cash') = 'cash' AND round((o.l->>'amount')::numeric, 2) <> 0
        ORDER BY o.ord
    LOOP
        SELECT COALESCE(jsonb_agg(c), '[]'::jsonb) INTO v_fix FROM jsonb_array_elements(p_corrections) c
        WHERE (c->>'line_idx')::int = v_l.idx AND (c->>'amount')::numeric > 0;
        CONTINUE WHEN v_l.iban IS NULL AND v_fix = '[]'::jsonb;
        SELECT m INTO v_anchor FROM jsonb_array_elements(v_out) m WHERE (m->>'line_idx')::int = v_l.idx LIMIT 1;
        v_main := NULL;
        IF v_anchor IS NOT NULL THEN
            CONTINUE WHEN v_anchor->>'kind' <> 'recurring';
            SELECT o INTO v_main FROM jsonb_array_elements(v_occ) o
            WHERE o->'rp' = v_anchor->'recurring_payment_id' AND o->'due' = v_anchor->'due_date';
            -- Uebertrag, Sparplan, Kredit: nie teilen. Ohne Korrektur nur, wenn der Absender der Hauptzahlung bekannt ist
            CONTINUE WHEN v_main IS NULL OR (v_fix = '[]'::jsonb AND NOT COALESCE(v_main->'ibans' ? v_l.iban, false));
        END IF;
        v_abs := abs(v_l.amt);
        SELECT COALESCE(jsonb_agg(m ORDER BY n), '[]'::jsonb) INTO v_base
        FROM jsonb_array_elements(v_out) WITH ORDINALITY AS x(m, n) WHERE (m->>'line_idx')::int <> v_l.idx;

        IF v_fix = '[]'::jsonb AND (v_main->>'rare')::boolean AND abs(v_l.amt - (v_main->>'exp')::numeric) > 0.005 THEN
            SELECT o INTO v_swap FROM jsonb_array_elements(v_occ) o
            WHERE NOT (o->>'rare')::boolean AND (o->>'exp')::numeric > 0 AND o->'ibans' ? v_l.iban
              AND abs(v_l.real_d - (o->>'due')::date) <= 10
              AND v_l.amt >= (o->>'exp')::numeric
              AND (v_l.amt - (o->>'exp')::numeric >= (v_main->>'exp')::numeric * 0.5 OR v_l.amt <= (o->>'exp')::numeric * 1.5)
              AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_base) m
                              WHERE m->'recurring_payment_id' = o->'rp' AND m->'due_date' = o->'due')
              AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_corrections) c
                              WHERE (c->>'line_idx')::int = v_l.idx AND c->'head' = o->'head')
            ORDER BY (o->>'mon')::numeric DESC, abs(v_l.real_d - (o->>'due')::date), o->>'key' LIMIT 1;
            -- fuer die Sonderzahlung bliebe zu wenig: alles ist Gehalt
            IF v_l.amt - (v_swap->>'exp')::numeric < (v_main->>'exp')::numeric * 0.5 THEN
                v_out := v_base || (v_anchor || jsonb_build_object('stage', 'A', 'recurring_payment_id', v_swap->'rp', 'due_date', v_swap->'due',
                             'expected', v_swap->'exp', 'name', v_swap->'name', 'learn_mandate', NULL, 'learn_iban', NULL));
                CONTINUE;
            END IF;
            v_main := COALESCE(v_swap, v_main);
        END IF;

        SELECT COALESCE(jsonb_agg(c), '[]'::jsonb) INTO v_cands FROM (
            SELECT DISTINCT ON (o->>'head') o || jsonb_build_object('known', COALESCE(o->'ibans' ? v_l.iban, false)) AS c
            FROM jsonb_array_elements(v_occ) o
            WHERE sign((o->>'exp')::numeric) = sign(v_l.amt) AND o->'head' IS DISTINCT FROM v_main->'head'
              AND (abs(v_l.real_d - (o->>'due')::date) <= 10
                   OR ((o->>'rare')::boolean
                       AND date_trunc('month', (o->>'due')::date) = date_trunc('month', COALESCE((v_main->>'due')::date, v_l.real_d))))
              AND (COALESCE(o->'ibans' ? v_l.iban, false) OR ((o->>'rare')::boolean AND o->'ibans' = '[]'::jsonb)
                   OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_fix) f WHERE f->'head' = o->'head'))
              AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_base) m
                              WHERE m->'recurring_payment_id' = o->'rp' AND m->'due_date' = o->'due')
              AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_corrections) z
                              WHERE (z->>'line_idx')::int = v_l.idx AND z->'head' = o->'head' AND (z->>'amount')::numeric = 0)
            ORDER BY o->>'head', abs(v_l.real_d - (o->>'due')::date), o->>'due') q;

        v_parts := '[]'::jsonb;
        v_is_rest := false;
        v_main_fix := NULL;
        IF v_fix <> '[]'::jsonb THEN
            SELECT (f->>'amount')::numeric INTO v_main_fix FROM jsonb_array_elements(v_fix) f WHERE f->'head' = v_main->'head' LIMIT 1;
            SELECT COALESCE(jsonb_agg(c || jsonb_build_object('take', f->'amount') ORDER BY (f->>'amount')::numeric DESC, c->>'key'), '[]'::jsonb)
            INTO v_parts
            FROM jsonb_array_elements(v_fix) f JOIN jsonb_array_elements(v_cands) c ON c->'head' = f->'head';
            CONTINUE WHEN jsonb_array_length(v_parts) + (v_main_fix IS NOT NULL)::int <> jsonb_array_length(v_fix);
            v_main_amt := v_abs - (SELECT COALESCE(sum((x->>'take')::numeric), 0) FROM jsonb_array_elements(v_parts) x);
            CONTINUE WHEN v_main_amt < 0 OR (v_main IS NULL AND v_main_amt <> 0);
            IF v_main_fix IS NOT NULL AND v_main_amt <> v_main_fix THEN
                CONTINUE WHEN v_parts <> '[]'::jsonb OR v_main_amt < v_main_fix;
                v_rest := v_main_amt - v_main_fix;
                v_main_amt := v_main_fix;
            ELSE
                v_rest := NULL;   -- alles verteilt
            END IF;
        ELSIF v_main IS NOT NULL THEN
            v_rest := v_abs - abs((v_main->>'exp')::numeric);
        ELSE
            SELECT x.big, jsonb_build_array(x.small || jsonb_build_object('take', x.take))
            INTO v_main, v_parts
            FROM (SELECT a.c AS big, b.c AS small, abs((b.c->>'exp')::numeric) AS take, count(*) OVER () AS n
                  FROM jsonb_array_elements(v_cands) a(c) JOIN jsonb_array_elements(v_cands) b(c)
                    ON (abs((a.c->>'exp')::numeric), a.c->>'key') > (abs((b.c->>'exp')::numeric), b.c->>'key')
                  WHERE (a.c->>'known')::boolean AND (b.c->>'known')::boolean
                    AND v_l.d - (a.c->>'due')::date BETWEEN -5 AND 10 AND v_l.d - (b.c->>'due')::date BETWEEN -5 AND 10
                    AND abs((a.c->>'due')::date - (b.c->>'due')::date) <= 5
                    AND abs(abs((a.c->>'exp')::numeric + (b.c->>'exp')::numeric) - v_abs) <= 0.005) x
            WHERE x.n = 1;
            CONTINUE WHEN v_main IS NULL;
            v_rest := NULL;
            v_main_amt := v_abs - (v_parts->0->>'take')::numeric;
        END IF;

        IF v_rest IS NOT NULL THEN
            WITH c AS (
                SELECT x, abs((x->>'exp')::numeric) AS e, (x->>'rare')::boolean AS rare, (NOT (x->>'known')::boolean)::int AS g, x->>'key' AS k
                FROM jsonb_array_elements(v_cands) x
            ),
            s AS (
                SELECT a.x AS p1, NULL::jsonb AS p2, a.e AS e1, 0::numeric AS e2, a.rare, a.g, a.k, 1 AS n FROM c a
                UNION ALL
                SELECT a.x, b.x, a.e, b.e, a.rare, a.g + b.g, a.k || '+' || b.k, 2 FROM c a JOIN c b ON a.k < b.k AND a.rare = b.rare
            ),
            ok AS (
                SELECT s.*, e1 + e2 AS total, abs(v_rest - e1 - e2) AS dev, rare OR v_main_fix IS NOT NULL AS by_rest
                FROM s
                WHERE v_rest > 0
                  AND CASE WHEN v_main_fix IS NOT NULL AND g = 0 THEN true
                           WHEN rare THEN v_rest >= (e1 + e2) * 0.5
                                          AND (g = 0 OR (v_rest <= (e1 + e2) * 2 AND (n = 1 OR abs(v_rest - e1 - e2) <= 2)))
                           ELSE g = 0 AND abs(v_rest - e1 - e2) <= LEAST(2, v_abs * 0.05)
                                AND abs(v_rest - e1 - e2) < LEAST(e1, COALESCE(NULLIF(e2, 0), e1)) * 0.5 END
                  -- jeder Teil mindestens ein Cent
                  AND (n = 1 OR (round(v_rest * e1 / (e1 + e2), 2) > 0 AND v_rest - round(v_rest * e1 / (e1 + e2), 2) > 0))
            )
            SELECT CASE WHEN n = 1 THEN jsonb_build_array(p1 || jsonb_build_object('take', CASE WHEN by_rest THEN v_rest ELSE e1 END))
                        ELSE jsonb_build_array(p1 || jsonb_build_object('take', CASE WHEN by_rest THEN round(v_rest * e1 / total, 2) ELSE e1 END),
                                               p2 || jsonb_build_object('take', CASE WHEN by_rest THEN v_rest - round(v_rest * e1 / total, 2) ELSE e2 END)) END,
                   by_rest AND v_main_fix IS NULL AND n = 1
            INTO v_parts, v_is_rest
            FROM ok ORDER BY dev, n, k LIMIT 1;
            CONTINUE WHEN v_parts IS NULL;
            v_main_amt := v_abs - (SELECT sum((x->>'take')::numeric) FROM jsonb_array_elements(v_parts) x);
        END IF;

        IF v_main_amt = 0 THEN   -- Korrektur ueber die ganze Zeile: der groesste genannte Teil fuehrt
            v_anchor := NULL;
            v_main := v_parts->0;
            v_main_amt := (v_main->>'take')::numeric;
            v_parts := v_parts - 0;
        END IF;
        SELECT jsonb_agg(CASE WHEN x.n = 0 AND v_anchor->'recurring_payment_id' = x.o->'rp' AND v_anchor->'due_date' = x.o->'due'
                              THEN v_anchor || jsonb_build_object('amount', sign(v_l.amt) * x.take, 'combined', true)
                              ELSE jsonb_build_object('line_idx', v_l.idx, 'stage', 'S', 'kind', 'recurring', 'recurring_payment_id', x.o->'rp',
                                       'due_date', x.o->'due', 'interest_period_end', NULL, 'transaction_id', NULL, 'group_id', NULL,
                                       'other_account_id', NULL, 'tx_date', NULL, 'line_date', v_l.d, 'amount', sign(v_l.amt) * x.take,
                                       'expected', x.o->'exp', 'name', x.o->'name', 'side', 'source', 'learn_mandate', NULL,
                                       'learn_iban', CASE WHEN NOT COALESCE(x.o->'ibans' ? v_l.iban, false) THEN v_l.iban END,
                                       'combined', true, 'guessed', v_l.iban IS NOT NULL AND NOT x.o->'ibans' ? v_l.iban)
                                   || CASE WHEN x.n > 0 THEN jsonb_build_object('combined_with', jsonb_build_object('name', v_main->'name',
                                          'due_date', v_main->'due', 'total', v_abs, 'rest', v_is_rest)) ELSE '{}'::jsonb END END
                         ORDER BY x.n)
        INTO v_entries
        FROM (SELECT 0 AS n, v_main AS o, v_main_amt AS take
              UNION ALL
              SELECT p.n, p.o, (p.o->>'take')::numeric FROM jsonb_array_elements(v_parts) WITH ORDINALITY AS p(o, n)) x;
        v_out := v_base || v_entries;
    END LOOP;
    -- Weit ueber dem Soll und Termin erst nach dem Auszug: ohne offene Sonderzahlung daneben (und ohne Korrektur des Nutzers zu
    -- dieser Zeile) eher eine Erstattung als das naechste Gehalt; sonst faende das echte im naechsten Auszug keinen Termin mehr
    RETURN (SELECT COALESCE(jsonb_agg(m ORDER BY n), '[]'::jsonb) FROM jsonb_array_elements(v_out) WITH ORDINALITY AS x(m, n)
            WHERE NOT (m->>'stage' = 'C' AND (m->>'due_date')::date > p_period_end AND NOT m ? 'combined'
                       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_corrections) c WHERE c->'line_idx' = m->'line_idx')
                       AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_occ) o
                                       WHERE (o->>'rare')::boolean AND date_trunc('month', (o->>'due')::date) = date_trunc('month', (m->>'due_date')::date)
                                         AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_out) t
                                                         WHERE t->'recurring_payment_id' = o->'rp' AND t->'due_date' = o->'due'))));
END;
$$;

-- fn_statement_match_notes (READ, STABLE): Kartenhinweise zu aufgeteilten und am Namen erkannten Zeilen (fn_statement_prepare, unter "Abgehakt").
--   Eingabe: zu buchende Treffer, Waehrung. RUECKGABE: [{kind:'note', value, params}] je weiterem Teil (statement_combined_extra =
--   Mehrbetrag, _split = sonst), dann je geratenem Absender statement_combined_guess, dann je Stufe F statement_named.
CREATE OR REPLACE FUNCTION finance.fn_statement_match_notes(p_matched jsonb, p_currency text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN COALESCE((
        SELECT jsonb_agg(q.note ORDER BY q.part, q.idx, q.name)
        FROM (SELECT 1 AS part, (m->>'line_idx')::int AS idx, m->>'name' AS name, jsonb_build_object('kind', 'note',
                     'value', CASE WHEN (m->'combined_with'->>'rest')::boolean THEN 'finance.note.statement_combined_extra'
                                   ELSE 'finance.note.statement_combined_split' END,
                     'params', jsonb_build_object('main', m->'combined_with'->>'name', 'extra', m->>'name',
                         'total', core.fn_ui_money((m->'combined_with'->>'total')::numeric, p_currency),
                         'main_due', core.fn_ui_date((m->'combined_with'->>'due_date')::date), 'extra_due', core.fn_ui_date((m->>'due_date')::date))) AS note
              FROM jsonb_array_elements(p_matched) m WHERE m ? 'combined_with'
              UNION ALL
              SELECT 2, (m->>'line_idx')::int, m->>'name', jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_combined_guess',
                         'params', jsonb_build_object('extra', m->>'name'))
              FROM jsonb_array_elements(p_matched) m WHERE (m->>'guessed')::boolean
              UNION ALL
              SELECT 3, (m->>'line_idx')::int, m->>'name', jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_named',
                         'params', jsonb_build_object('name', m->>'name', 'due', core.fn_ui_date((m->>'due_date')::date)))
              FROM jsonb_array_elements(p_matched) m WHERE m->>'stage' = 'F') q), '[]'::jsonb);
END;
$$;
