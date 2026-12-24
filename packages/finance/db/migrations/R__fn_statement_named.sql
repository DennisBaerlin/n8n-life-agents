-- ============================================================
-- fn_statement_named (READ, STABLE) -- geaenderter Betrag ohne bekannten Absender: Zuordnung ueber Name und Termin (Stufe F)
--   Schritt von fn_statement_match nach der gierigen Zuordnung und vor fn_statement_combined: uebrige Geldzeilen gegen uebrige offene
--   Vorkommen dieses Kontos. Stufe B verlangt fast den Planbetrag, Stufe A einen gelernten Absender; dazwischen fehlt die
--   Zahlung, die teurer wurde und deren Auszug keinen Absender druckt.
--   Eingabe: p_account_id, p_cut, p_period_end, p_lines, p_matched (Treffer der Zuordnung), p_corrections [{line_idx, head, amount}].
--   Paar = gleiches Vorzeichen, echtes Buchungsdatum 5 Tage vor bis 10 nach dem Termin, ein Wort des Zeilentextes beginnt mit einem Wort
--     des Namens (mindestens 4 Zeichen, fn_holder_tokens; ohne Allerweltswoerter und Namen aus dem Haushalt).
--   Treffer nur, wenn die Zeile genau ein Vorkommen und das Vorkommen genau eine Zeile hat. Gezaehlt wird ohne Blick auf den
--     Betrag, sonst gewaenne die Wasser-Rechnung derselben Stadtwerke. Erst danach gilt die Grenze von 30 % um das Soll.
--   Nie: Uebertrag, Sparplan, Kredit; die Kette kennt einen anderen Absender (Gegen-IBAN, Mandat) oder er gehoert einer anderen
--     Kette; Gegenpart ist eine Person des Haushalts oder das Sammelkonto eines Anbieters (das klaert fn_statement_prepare als
--     Uebertrag); eine Einnahme, solange daneben eine seltene Einnahme offen ist (steckt evtl. mit drin); Korrektur 0.
--   Termin nach dem Auszugsende: nie. Die echte Zahlung steht erst im naechsten Auszug, die Eindeutigkeit ist noch nicht pruefbar.
--   Lernt keinen Absender: ein falscher Treffer wuerde sonst ueber Stufe A dauerhaft.
--   RUECKGABE: p_matched, neue Treffer mit stage F.
--   Tests: tests/db/finance/test_fn_statement_match.sql (N1-N12)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_named(p_account_id int, p_cut date, p_period_end date, p_lines jsonb,
                                                      p_matched jsonb, p_corrections jsonb DEFAULT '[]'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    -- Woerter, die in jedem Buchungstext stehen koennen und deshalb keine Zahlung erkennen (Schreibweise von fn_holder_tokens)
    c_common CONSTANT text[] := ARRAY['beitrag', 'beitraege', 'mitgliedsbeitrag', 'zahlung', 'rechnung', 'abschlag', 'gebuehr', 'gebuehren',
        'gebuhr', 'gebuhren', 'kosten', 'monat', 'monatlich', 'monatliche', 'jaehrlich', 'jahrlich', 'lastschrift', 'abbuchung', 'dauerauftrag',
        'ueberweisung', 'uberweisung', 'gutschrift', 'vertrag', 'konto', 'rate', 'gmbh', 'deutschland', 'germany', 'europe',
        'versicherung', 'versicherungen', 'insurance', 'verein', 'bank', 'service', 'payment', 'monthly', 'yearly', 'invoice', 'subscription', 'membership', 'account'];
    v_house text[];
    v_new   JSONB;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(p_lines, '[]'::jsonb)) WITH ORDINALITY AS o(l, ord)
                   WHERE (o.l->>'date')::date > p_cut AND COALESCE(NULLIF(o.l->>'kind', ''), 'cash') = 'cash'
                     AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) m WHERE (m->>'line_idx')::int = o.ord)) THEN
        RETURN p_matched;
    END IF;
    SELECT COALESCE(array_agg(DISTINCT t), '{}') INTO v_house
    FROM core.fn_household_persons() hp
    CROSS JOIN LATERAL unnest(finance.fn_holder_tokens(hp.full_name, 1) || finance.fn_holder_tokens(hp.full_name, 2)) t;

    WITH lines AS (
        SELECT (o.ord)::int AS idx, (o.l->>'date')::date AS d, COALESCE((o.l->>'booking_date')::date, (o.l->>'date')::date) AS real_d,
               round((o.l->>'amount')::numeric, 2) AS amt, o.l->>'counterparty' AS cp,
               finance.fn_normalize_account_number(o.l->>'counterparty_iban') AS iban,
               CASE WHEN NULLIF(trim(o.l->>'creditor_id'), '') IS NOT NULL AND NULLIF(trim(o.l->>'mandate_ref'), '') IS NOT NULL
                    THEN upper(regexp_replace(o.l->>'creditor_id', '\s', '', 'g')) || '|'
                         || upper(regexp_replace(o.l->>'mandate_ref', '\s', '', 'g')) END AS mkey,
               finance.fn_holder_tokens(concat_ws(' ', o.l->>'counterparty', o.l->>'purpose'), 1)
               || finance.fn_holder_tokens(concat_ws(' ', o.l->>'counterparty', o.l->>'purpose'), 2) AS words
        FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS o(l, ord)
        WHERE (o.l->>'date')::date > p_cut AND COALESCE(NULLIF(o.l->>'kind', ''), 'cash') = 'cash'
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) m WHERE (m->>'line_idx')::int = o.ord)
    ),
    occ AS MATERIALIZED (
        SELECT r.id AS rp, h.id AS head, o.due_date AS due, r.name, r.target_account_id,
               round(COALESCE(finance.fn_recurring_occurrence_amount(r.id, o.due_date), r.amount), 2) AS expected,
               r.amount > 0 AND finance.fn_period_months(r.schedule_interval, r.schedule_unit) > 1 AS rare,
               ARRAY(SELECT t FROM unnest(finance.fn_holder_tokens(r.name, 1) || finance.fn_holder_tokens(r.name, 2)) t
                     WHERE length(t) >= 4 AND t <> ALL (c_common) AND t <> ALL (v_house)) AS words
        -- weiter als das Fenster der Paare: eine seltene Einnahme zaehlt im ganzen Kalendermonat
        FROM finance.fn_recurring_due_open(p_cut - 40, p_period_end + 45) o
        JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id AND r.account_id = p_account_id
        CROSS JOIN LATERAL (SELECT COALESCE(finance.fn_recurring_lineage_head(r.id), r.id) AS id) h
        WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) m
                          WHERE (m->>'recurring_payment_id')::int = r.id AND (m->>'due_date')::date = o.due_date)
    ),
    pairs AS (
        SELECT l.*, o.rp, o.head, o.due, o.name, o.expected, o.target_account_id,
               count(*) OVER (PARTITION BY l.idx) AS per_line, count(*) OVER (PARTITION BY o.rp, o.due) AS per_occ
        FROM lines l
        JOIN occ o ON sign(l.amt) = sign(o.expected) AND (l.real_d - o.due) BETWEEN -5 AND 10
             AND EXISTS (SELECT 1 FROM unnest(l.words) w, unnest(o.words) n WHERE starts_with(w, n))
    )
    SELECT jsonb_agg(jsonb_build_object('line_idx', p.idx, 'stage', 'F', 'kind', 'recurring', 'recurring_payment_id', p.rp,
               'due_date', p.due, 'interest_period_end', NULL, 'transaction_id', NULL, 'group_id', NULL, 'other_account_id', NULL,
               'tx_date', NULL, 'line_date', p.d, 'amount', p.amt, 'expected', p.expected, 'name', p.name, 'side', 'source',
               'learn_mandate', NULL, 'learn_iban', NULL) ORDER BY p.idx)
    INTO v_new
    FROM pairs p
    WHERE p.per_line = 1 AND p.per_occ = 1
      AND abs(p.amt - p.expected) <= abs(p.expected) * 0.3
      AND p.due <= p_period_end
      AND p.target_account_id IS NULL
      AND NOT EXISTS (SELECT 1 FROM finance.savings_plans s WHERE s.recurring_payment_id = p.head)
      AND NOT EXISTS (SELECT 1 FROM finance.loans n WHERE n.recurring_payment_id = p.head)
      AND NOT EXISTS (
          SELECT 1 FROM (VALUES ('counterparty_iban', p.iban), ('sepa_mandate', p.mkey)) x(typ, val)
          CROSS JOIN LATERAL (
              SELECT bool_or(k.key_value = x.val) AS taken, bool_or(q.own) AS has_own, bool_or(q.own AND k.key_value = x.val) AS own_val
              FROM finance.recurring_payment_keys k
              CROSS JOIN LATERAL (SELECT k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p.rp)) AS own) q
              WHERE k.key_type::text = x.typ AND (q.own OR k.key_value = x.val)) z
          WHERE x.val IS NOT NULL AND (z.taken OR z.has_own) AND NOT z.own_val)
      AND NOT COALESCE((finance.fn_match_household_holder(p.cp)->>'matched')::boolean, false)
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_bank_export_profiles()) pr
                      WHERE pr ? 'counterparty_pattern' AND COALESCE(p.cp, '') ~* (pr->>'counterparty_pattern'))
      AND NOT EXISTS (SELECT 1 FROM occ s
                      WHERE p.amt > 0 AND s.rare AND s.head <> p.head
                        AND (abs(p.real_d - s.due) <= 10 OR date_trunc('month', s.due) = date_trunc('month', p.due)))
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_corrections) c
                      WHERE (c->>'line_idx')::int = p.idx AND (c->>'head')::int = p.head AND (c->>'amount')::numeric = 0);
    RETURN p_matched || COALESCE(v_new, '[]'::jsonb);
END;
$$;
