-- ============================================================
-- fn_statement_named (READ, STABLE) -- geaenderter Betrag ohne bekannten Absender: Zuordnung ueber Name und Termin (Stufe F)
--   Schritt von fn_statement_match nach der gierigen Zuordnung und vor fn_statement_combined: uebrige Geldzeilen gegen uebrige offene
--   Vorkommen dieses Kontos. Stufe B verlangt fast den Planbetrag, Stufe A einen gelernten Absender; dazwischen fehlt die
--   Zahlung, die teurer wurde und deren Auszug keinen Absender druckt.
--   Eingabe: p_account_id, p_cut, p_period_end, p_lines, p_matched (Treffer der Zuordnung).
--   Paar = gleiches Vorzeichen, echtes Buchungsdatum 5 Tage vor bis 10 nach dem Termin, ein Wort des Zeilentextes beginnt mit einem Wort
--     des Namens (mindestens 4 Zeichen, fn_holder_tokens; ohne Allerweltswoerter und Namen aus dem Haushalt).
--   Treffer nur, wenn die Zeile genau ein Vorkommen und das Vorkommen genau eine Zeile hat. Gezaehlt wird ohne Blick auf den
--     Betrag, sonst gewaenne die Wasser-Rechnung derselben Stadtwerke. Erst danach gilt die Grenze von 30 % um das Soll.
--   Nie: Uebertrag, Sparplan, Kredit; die Kette kennt einen anderen Absender (Gegen-IBAN, Mandat) oder er gehoert einer anderen
--     Kette; Gegenpart ist eine Person des Haushalts oder das Sammelkonto eines Anbieters (das klaert fn_statement_prepare als
--     Uebertrag); eine Einnahme, solange daneben eine seltene Einnahme offen ist (steckt evtl. mit drin); die erwartete
--     Steuererstattung (nur fn_statement_tax_refund, auch als seltene Einnahme zaehlt sie hier nicht).
--   Termin nach dem Auszugsende: nie. Die echte Zahlung steht erst im naechsten Auszug, die Eindeutigkeit ist noch nicht pruefbar.
--   Lernt keinen Absender: ein falscher Treffer wuerde sonst ueber Stufe A dauerhaft.
--   RUECKGABE: p_matched, neue Treffer mit stage F.
--   Tests: tests/db/finance/test_fn_statement_match.sql (N1-N12)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_named(p_account_id int, p_cut date, p_period_end date, p_lines jsonb,
                                                      p_matched jsonb)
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
    IF NOT EXISTS (SELECT 1 FROM finance.fn_statement_lines(p_cut, p_lines) o
                   WHERE COALESCE(o.kind, 'cash') = 'cash'
                     AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) m WHERE (m->>'line_idx')::int = o.idx)) THEN
        RETURN p_matched;
    END IF;
    SELECT COALESCE(array_agg(DISTINCT t), '{}') INTO v_house
    FROM core.fn_household_persons() hp
    CROSS JOIN LATERAL unnest(finance.fn_holder_tokens(hp.full_name, 1) || finance.fn_holder_tokens(hp.full_name, 2)) t;

    WITH lines AS (
        SELECT o.idx, o.d, o.real_d, o.amt, o.line->>'counterparty' AS cp, o.iban, o.mkey,
               finance.fn_holder_tokens(concat_ws(' ', o.line->>'counterparty', o.line->>'purpose'), 1)
               || finance.fn_holder_tokens(concat_ws(' ', o.line->>'counterparty', o.line->>'purpose'), 2) AS words
        FROM finance.fn_statement_lines(p_cut, p_lines) o
        WHERE COALESCE(o.kind, 'cash') = 'cash'
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) m WHERE (m->>'line_idx')::int = o.idx)
    ),
    occ AS MATERIALIZED (
        SELECT o.rp, o.head, o.due, o.name, o.solo, o.expected, o.expected > 0 AND o.rare AS rare,
               ARRAY(SELECT t FROM unnest(finance.fn_holder_tokens(o.name, 1) || finance.fn_holder_tokens(o.name, 2)) t
                     WHERE length(t) >= 4 AND t <> ALL (c_common) AND t <> ALL (v_house)) AS words
        FROM finance.fn_statement_occurrences(p_account_id, p_cut, p_period_end) o
        WHERE o.is_source AND NOT finance.fn_tax_refund_expected(o.rp)
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) m
                          WHERE (m->>'recurring_payment_id')::int = o.rp AND (m->>'due_date')::date = o.due)
    ),
    pairs AS (
        SELECT l.*, o.rp, o.head, o.due, o.name, o.expected, o.solo,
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
      AND NOT p.solo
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
                        AND (abs(p.real_d - s.due) <= 10 OR date_trunc('month', s.due) = date_trunc('month', p.due)));
    RETURN p_matched || COALESCE(v_new, '[]'::jsonb);
END;
$$;

-- fn_statement_key_rank (READ, STABLE): Reihenfolge von fn_statement_match in Stufe A, wenn mehrere gleich hohe Zahlungen desselben
--   Empfaengers zu einer Zeile passen (p_rivals = die anderen). 0 = Mandat, 1 = Name, NULL = keins (hinten), dann zaehlt der Tag.
--   Ein Mandat gehoert laut SEPA zu einem Vertrag und ist nur bei einer Kette gespeichert, auch wenn der Empfaenger zwei damit
--   abbucht. Gegen eine andere Zahlung ohne eigenes Mandat zaehlt es darum nicht, wenn es mehrere Zeilen tragen (p_repeated) oder
--   die Zeile nur die andere nennt; zwei Steuerzahlungen teilen es sich immer.
--   Ein Wort, das im Namen des Empfaengers auf allen Zeilen dieser IBAN steht (p_payees), unterscheidet seine Zahlungen nicht; ein
--   Zahlungsdienst zieht dagegen fuer verschiedene ein. Nennt die Zeile auch eine andere, entscheidet der Name nicht. Nur mit
--   Rang ist die Zuordnung sicher genug, um ein Mandat zu lernen. p_named = Name steht im Zeilentext.
CREATE OR REPLACE FUNCTION finance.fn_statement_key_rank(p_rp int, p_named boolean, p_mandate text, p_repeated boolean,
                                                         p_payees text[], p_text text, p_rivals int[])
RETURNS int LANGUAGE plpgsql STABLE AS $$   -- plpgsql: fn_is_tax_payment wird erst danach geladen
BEGIN
    RETURN (WITH z AS (
        SELECT r.id, EXISTS (SELECT 1 FROM regexp_split_to_table(r.name, '\s+') w
                             WHERE finance.fn_statement_names(w, p_text)
                               AND COALESCE((SELECT bool_or(NOT finance.fn_statement_names(w, c)) FROM unnest(p_payees) c WHERE c IS NOT NULL), true)) AS genannt,
               ARRAY(SELECT k.key_value FROM finance.recurring_payment_keys k
                     WHERE k.key_type = 'sepa_mandate' AND k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(r.id))) AS mandate
        FROM finance.recurring_payments r WHERE r.id = p_rp OR r.id = ANY (p_rivals)
    )
    SELECT CASE WHEN p_mandate = ANY (e.mandate)
                     AND NOT EXISTS (SELECT 1 FROM z a WHERE a.id <> p_rp AND a.mandate = '{}'
                                       AND (p_repeated OR (a.genannt AND NOT e.genannt) OR (finance.fn_is_tax_payment(e.id) AND finance.fn_is_tax_payment(a.id)))) THEN 0
                WHEN p_named AND (p_rivals = '{}' OR (e.genannt AND NOT EXISTS (SELECT 1 FROM z a WHERE a.id <> p_rp AND a.genannt))) THEN 1 END
    FROM z e WHERE e.id = p_rp);
END;
$$;
