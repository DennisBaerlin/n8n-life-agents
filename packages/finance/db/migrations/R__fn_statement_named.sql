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
--   Uebrige Zeilen, Wortregel und ausgeschlossene Absender teilt sie mit Stufe D: fn_statement_lines_left, fn_statement_names_payee,
--   fn_statement_sender_barred.
--   RUECKGABE: p_matched, neue Treffer mit stage F.
--   Tests: tests/db/finance/test_fn_statement_match.sql (N1-N12)
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_named(p_account_id int, p_cut date, p_period_end date, p_lines jsonb,
                                                      p_matched jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_skip text[];
    v_new  JSONB;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM finance.fn_statement_lines_left(p_cut, p_lines, p_matched)) THEN
        RETURN p_matched;
    END IF;
    v_skip := finance.fn_statement_common_words();

    WITH lines AS (
        SELECT o.idx, o.d, o.real_d, o.amt, o.line, o.iban, o.mkey FROM finance.fn_statement_lines_left(p_cut, p_lines, p_matched) o
    ),
    occ AS MATERIALIZED (
        SELECT o.rp, o.head, o.due, o.name, o.solo, o.expected, o.expected > 0 AND o.rare AS rare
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
             AND finance.fn_statement_names_payee(o.name, l.line, v_skip)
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
      AND NOT finance.fn_statement_sender_barred(p.rp, p.line->>'counterparty', p.iban, p.mkey)
      AND NOT EXISTS (SELECT 1 FROM occ s
                      WHERE p.amt > 0 AND s.rare AND s.head <> p.head
                        AND (abs(p.real_d - s.due) <= 10 OR date_trunc('month', s.due) = date_trunc('month', p.due)));
    RETURN p_matched || COALESCE(v_new, '[]'::jsonb);
END;
$$;

-- fn_statement_other_day (READ, STABLE): gleicher Betrag an einem anderen Tag des Monats (Stufe D), letzter Schritt von fn_statement_match.
--   Die Bank hat den Abbuchungstag verlegt; weiter als das Fenster der anderen Stufen, darum strenger und nach ihnen: ein
--   breiteres Fenster dort naehme der engen Zeile den Termin weg. Eingabe wie fn_statement_named.
--   Paar = Ausgabe, Termin im Kalendermonat des echten Buchungstags, eigenes Mandat oder Name nach der Wortregel von Stufe F und kein
--     ausgeschlossener Absender. Eine bekannte IBAN allein reicht nicht: ein Zahlungsdienst zieht darunter auch Einkaeufe ein.
--   Treffer nur, wenn die Zeile genau ein Vorkommen und das Vorkommen genau eine Zeile hat. Gezaehlt ohne Blick auf den Betrag und samt
--     der Vorkommen, die schon eine Zeile haben, und der Termine desselben Monats, die schon gebucht oder uebersprungen sind: Zwei gleich
--     hohe Beitraege desselben Vereins liessen sich sonst verwechseln.
--     Danach: Betrag auf den Cent, Rhythmus Monat oder Jahr ohne feste Monatstage, kein Uebertrag, Sparplan oder Kredit.
--   Termin nach dem Auszugsende: nur, wenn der vorige der Kette gebucht ist, in diesem Lauf einen Treffer hat oder es keinen gibt.
--     Sonst naehme die Nachholung einer ausgefallenen Zahlung den naechsten Termin weg.
--   Lernt keinen Absender. RUECKGABE: p_matched, neue Treffer mit stage D und booked_on (Buchungstag der Bank, fuer den Kartenhinweis). Tests: tests/db/finance/test_fn_statement_other_day.sql
CREATE OR REPLACE FUNCTION finance.fn_statement_other_day(p_account_id int, p_cut date, p_period_end date, p_lines jsonb,
                                                          p_matched jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_skip text[];
    v_new  JSONB;
BEGIN
    -- clone-lint: ok nur der gemeinsame Aufruf-Kopf der Stufen und der frueheste Ausstieg, die uebrigen Zeilen liefert fn_statement_lines_left
    IF NOT EXISTS (SELECT 1 FROM finance.fn_statement_lines_left(p_cut, p_lines, p_matched) o WHERE o.amt < 0) THEN
        RETURN p_matched;
    END IF;
    v_skip := finance.fn_statement_common_words();

    WITH lines AS (
        SELECT o.* FROM finance.fn_statement_lines_left(p_cut, p_lines, p_matched) o WHERE o.amt < 0
    ),
    occ AS MATERIALIZED (
        SELECT o.rp, o.due, o.name, o.expected,
               r.schedule_unit IN ('month', 'year') AND NOT o.fixed_days AND NOT o.solo
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) m
                               WHERE (m->>'recurring_payment_id')::int = o.rp AND (m->>'due_date')::date = o.due) AS usable
        FROM finance.fn_statement_occurrences(p_account_id, p_cut, p_period_end) o
        JOIN finance.recurring_payments r ON r.id = o.rp
        WHERE o.is_source AND o.expected < 0
        UNION ALL
        -- erledigte Termine: zaehlen mit, sind aber nicht zu haben. Offen ist ein Termin nur, wenn beides fehlt, also steht keiner doppelt da
        SELECT r.id, s.due, r.name, r.amount, false
        FROM finance.recurring_payments r
        JOIN (SELECT t.recurring_payment_id AS rp, t.recurring_due_date AS due FROM finance.transactions t
              UNION SELECT k.recurring_payment_id, k.due_date FROM finance.recurring_payment_skips k) s ON s.rp = r.id
        WHERE r.account_id = p_account_id AND r.amount < 0
          AND EXISTS (SELECT 1 FROM lines l WHERE date_trunc('month', l.real_d) = date_trunc('month', s.due))
    ),
    pairs AS (
        SELECT l.idx, l.d, l.real_d, l.amt, o.*, count(*) OVER (PARTITION BY l.idx) AS per_line, count(*) OVER (PARTITION BY o.rp, o.due) AS per_occ
        FROM lines l
        JOIN occ o ON date_trunc('month', l.real_d) = date_trunc('month', o.due)
             AND (finance.fn_statement_names_payee(o.name, l.line, v_skip)
                  OR EXISTS (SELECT 1 FROM finance.recurring_payment_keys k WHERE k.key_type = 'sepa_mandate' AND k.key_value = l.mkey
                               AND k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(o.rp))))
             AND NOT finance.fn_statement_sender_barred(o.rp, l.line->>'counterparty', l.iban, l.mkey)
    ),
    hits AS MATERIALIZED (
        SELECT * FROM pairs p WHERE p.per_line = 1 AND p.per_occ = 1 AND p.usable AND p.amt = p.expected
    )
    SELECT jsonb_agg(jsonb_build_object('line_idx', h.idx, 'stage', 'D', 'kind', 'recurring', 'recurring_payment_id', h.rp,
               'due_date', h.due, 'interest_period_end', NULL, 'transaction_id', NULL, 'group_id', NULL, 'other_account_id', NULL,
               'tx_date', NULL, 'line_date', h.d, 'booked_on', h.real_d, 'amount', h.amt, 'expected', h.expected, 'name', h.name, 'side', 'source',
               'learn_mandate', NULL, 'learn_iban', NULL) ORDER BY h.idx)
    INTO v_new
    FROM hits h
    WHERE h.due <= p_period_end OR COALESCE((
        SELECT z.done
        FROM (SELECT t.recurring_due_date AS due, true AS done FROM finance.transactions t
              WHERE t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(h.rp))
              UNION ALL
              SELECT s.due_date, false FROM finance.recurring_payment_skips s
              WHERE s.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(h.rp))
              UNION ALL
              SELECT o.due_date, EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) m
                                         WHERE (m->>'recurring_payment_id')::int = o.recurring_payment_id AND (m->>'due_date')::date = o.due_date)
                                 OR EXISTS (SELECT 1 FROM hits x WHERE x.rp = o.recurring_payment_id AND x.due = o.due_date AND x.due <= p_period_end)
              FROM finance.fn_recurring_due_open(DATE '1900-01-01', h.due - 1) o
              WHERE o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(h.rp))) z
        WHERE z.due < h.due ORDER BY z.due DESC, z.done DESC LIMIT 1), true);
    RETURN p_matched || COALESCE(v_new, '[]'::jsonb);
END;
$$;

-- fn_statement_lines_left (READ, STABLE): Geldzeilen des Auszugs, denen noch keine Stufe etwas zugeordnet hat (Stufen F und D).
--   Spalten wie fn_statement_lines; p_matched = bisherige Treffer.
CREATE OR REPLACE FUNCTION finance.fn_statement_lines_left(p_cut date, p_lines jsonb, p_matched jsonb)
RETURNS TABLE (idx int, d date, real_d date, amt numeric, iban text, mkey text, kind text, line jsonb) LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN QUERY
    SELECT o.* FROM finance.fn_statement_lines(p_cut, p_lines) o
    WHERE COALESCE(o.kind, 'cash') = 'cash'
      AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_matched) m WHERE (m->>'line_idx')::int = o.idx);
END;
$$;

-- fn_statement_common_words (READ, STABLE): Woerter, die keine Zahlung erkennen: Allerweltswoerter jedes Buchungstexts und die Namen des
--   Haushalts, in der Schreibweise von fn_holder_tokens. Einmal je Lauf holen und an fn_statement_names_payee geben.
CREATE OR REPLACE FUNCTION finance.fn_statement_common_words()
RETURNS text[] LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN ARRAY['beitrag', 'beitraege', 'mitgliedsbeitrag', 'zahlung', 'rechnung', 'abschlag', 'gebuehr', 'gebuehren',
        'gebuhr', 'gebuhren', 'kosten', 'monat', 'monatlich', 'monatliche', 'jaehrlich', 'jahrlich', 'lastschrift', 'abbuchung', 'dauerauftrag',
        'ueberweisung', 'uberweisung', 'gutschrift', 'vertrag', 'konto', 'rate', 'gmbh', 'deutschland', 'germany', 'europe',
        'versicherung', 'versicherungen', 'insurance', 'verein', 'bank', 'service', 'payment', 'monthly', 'yearly', 'invoice', 'subscription', 'membership', 'account']
        || ARRAY(SELECT DISTINCT t FROM core.fn_household_persons() hp
                 CROSS JOIN LATERAL unnest(finance.fn_holder_tokens(hp.full_name, 1) || finance.fn_holder_tokens(hp.full_name, 2)) t);
END;
$$;

-- fn_statement_names_payee (READ, IMMUTABLE): Wortregel der Stufen F und D: ein Wort der Auszugszeile p_line (Gegenpart, Zweck) beginnt
--   mit einem Wort des Zahlungsnamens p_name (mindestens 4 Zeichen, nicht in p_skip = fn_statement_common_words).
CREATE OR REPLACE FUNCTION finance.fn_statement_names_payee(p_name text, p_line jsonb, p_skip text[])
RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_text text := concat_ws(' ', p_line->>'counterparty', p_line->>'purpose');
BEGIN
    RETURN EXISTS (SELECT 1 FROM unnest(finance.fn_holder_tokens(p_name, 1) || finance.fn_holder_tokens(p_name, 2)) n
                   JOIN unnest(finance.fn_holder_tokens(v_text, 1) || finance.fn_holder_tokens(v_text, 2)) w ON starts_with(w, n)
                   WHERE length(n) >= 4 AND n <> ALL (p_skip));
END;
$$;

-- fn_statement_sender_barred (READ, STABLE): kann der Absender einer Zeile nicht zu dieser Kette gehoeren (Stufen F und D)? Die Kette
--   kennt eine andere Gegen-IBAN bzw. ein anderes Mandat, der Wert gehoert einer anderen Kette, oder der Gegenpart ist eine Person
--   des Haushalts oder das Sammelkonto eines Anbieters (das klaert fn_statement_prepare als Uebertrag).
CREATE OR REPLACE FUNCTION finance.fn_statement_sender_barred(p_rp int, p_counterparty text, p_iban text, p_mandate text)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN EXISTS (
          SELECT 1 FROM (VALUES ('counterparty_iban', p_iban), ('sepa_mandate', p_mandate)) x(typ, val)
          CROSS JOIN LATERAL (
              SELECT bool_or(k.key_value = x.val) AS taken, bool_or(q.own) AS has_own, bool_or(q.own AND k.key_value = x.val) AS own_val
              FROM finance.recurring_payment_keys k
              CROSS JOIN LATERAL (SELECT k.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(p_rp)) AS own) q
              WHERE k.key_type::text = x.typ AND (q.own OR k.key_value = x.val)) z
          WHERE x.val IS NOT NULL AND (z.taken OR z.has_own) AND NOT z.own_val)
      OR COALESCE((finance.fn_match_household_holder(p_counterparty)->>'matched')::boolean, false)
      OR EXISTS (SELECT 1 FROM jsonb_array_elements(finance.fn_bank_export_profiles()) pr
                 WHERE pr ? 'counterparty_pattern' AND COALESCE(p_counterparty, '') ~* (pr->>'counterparty_pattern'));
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
