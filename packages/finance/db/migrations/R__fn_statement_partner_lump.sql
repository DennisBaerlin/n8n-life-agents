-- ============================================================
-- fn_statement_partner_lump (READ, STABLE) -- steckt eine eigene Ueberweisung schon im Rest des Gegenkontos? (Monats-Check)
--   Der zuerst eingelesene Auszug kennt das andere Konto noch nicht und bucht die Zeile in seinen Rest; der
--   spaetere Auszug des anderen Kontos erkennt den Transfer und wuerde ihn ein zweites Mal buchen. Einzelzeilen sind nicht
--   gespeichert, die Suche arbeitet nur auf den Aggregaten des Auszugs und seiner Rest-Buchung.
--   Eingabe: p_other = Gegenkonto, p_line_date = Zeilendatum, p_leg = erwartetes Bein auf dem Gegenkonto (signiert),
--   p_used = in dieser Vorschau schon Verrechnetes {"<statement_id>":{"open":n,"other":n}} (je Auszug + Quelle),
--   p_scheduled = die Zeile traf einen Dauerauftrag zwischen beiden Konten.
--   Fenster je Auszug: Bein positiv (Zeile geht hier ab, kommt dort spaeter an) [period_start-5, period_end+1], Bein negativ
--   (Zeile kommt hier an, ging dort frueher ab) [period_start-1, period_end+5]. Eine Ueberweisung nach dem Auszugsende bleibt
--   so eine normale Ueberweisung, auch wenn dort offene Betraege liegen.
--   Groessen: open = unmatched_in (Bein > 0) bzw. unmatched_out (Bein < 0); other aus fn_statement_lump_other.
--   exact: Rest-Buchung vorhanden und (open = Bein oder other = Bein), source open|other. Der Netto-Rest allein ist nie
--   exact: +900/-800 ergibt 100, ohne dass es eine solche Zeile gibt. possible: |Bein| <= |open| und die Zeile liegt <= letzter
--   Abgleich des Gegenkontos; oder other mit passendem Vorzeichen und |Bein| <= |other|; oder ein Saldo-Abgleich ohne Auszug bzw.
--   die Abweichung vor einem Zeitraum (source chat: keine Aggregate, daher nie exact) mit passendem Vorzeichen,
--   |Bein| <= |Buchung|, Stichtag-5 <= Zeile <= Stichtag. Bleibt das Vorzeichen-/Betrags-Bild offen -> NULL (Verhalten wie ohne Fund).
--   Kommt das Geld hier erst nach dem letzten Abgleich des Gegenkontos an, kann der Abgang dort trotzdem schon im Rest stecken:
--   possible, wenn dort eine Ausgabe genau dieser Hoehe steht (statement_expenses), oder wenn der Betrag fuer diese Liste zu klein
--   ist. Der zweite Fall gilt nicht fuer einen Dauerauftrag: den haette der Auszug des Gegenkontos erkannt, und jede kleine
--   Rate bliebe sonst neben gewoehnlichem Alltag fuer immer ungebucht.
--   Auswahl: der Auszug, dessen Zeitraum die Zeile enthaelt, vor anderen; zwei exact ausserhalb -> possible (nie raten).
--   offset_date = Datum des Gegenbeins: im bestaetigten Zeitraum des Auszugs, nie vor seinem Vor-Abgleich bzw. Startsaldo.
--   Bekannte Grenze: heben sich blockierte Zeilen und Fremdbuchungen in other genau auf, sieht die Suche sie nicht; der
--   naechste Auszug des Kontos gleicht das ueber den Rest aus.
--   RUECKGABE: {match, source, statement_id, lump_tx_id, lump_amount, offset_date} | NULL.
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_statement_partner_lump(int, date, numeric, jsonb);
CREATE OR REPLACE FUNCTION finance.fn_statement_partner_lump(p_other int, p_line_date date, p_leg numeric, p_used jsonb DEFAULT '{}'::jsonb,
                                                             p_scheduled boolean DEFAULT FALSE)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_acct     finance.accounts%ROWTYPE;
    v_recon    BOOLEAN;
    v_s        RECORD;
    v_open     NUMERIC;
    v_other    NUMERIC;
    v_hit      JSONB;
    v_exact    JSONB := '[]'::jsonb;
    v_possible JSONB;
BEGIN
    IF COALESCE(p_leg, 0) = 0 THEN RETURN NULL; END IF;
    SELECT * INTO v_acct FROM finance.accounts WHERE id = p_other;
    v_recon := finance.fn_reconciled_reason(p_other, p_line_date) IS NOT NULL;

    FOR v_s IN
        SELECT s.id, s.period_start, s.period_end, s.unmatched_in, s.unmatched_out, s.expense_threshold, s.prev_last_reconciled_at,
               p_line_date BETWEEN s.period_start AND s.period_end AS inside, l.lump_tx_id AS lump_id, l.lump_amount AS lump, l.other
        FROM finance.bank_statements s
        CROSS JOIN LATERAL finance.fn_statement_lump_other(s.id) l
        WHERE s.account_id = p_other
          AND p_line_date BETWEEN s.period_start - CASE WHEN p_leg > 0 THEN 5 ELSE 1 END
                              AND s.period_end   + CASE WHEN p_leg > 0 THEN 1 ELSE 5 END
        ORDER BY (p_line_date BETWEEN s.period_start AND s.period_end) DESC, s.period_end DESC
    LOOP
        v_open  := CASE WHEN p_leg > 0 THEN v_s.unmatched_in ELSE v_s.unmatched_out END
                   - COALESCE((p_used->(v_s.id::text)->>'open')::numeric, 0);
        v_other := v_s.other - COALESCE((p_used->(v_s.id::text)->>'other')::numeric, 0);
        v_hit := jsonb_build_object('statement_id', v_s.id, 'lump_tx_id', v_s.lump_id, 'lump_amount', v_s.lump,
                     'offset_date', LEAST(GREATEST(p_line_date, v_s.period_start, v_s.prev_last_reconciled_at + 1,
                                                   v_acct.opening_balance_date + 1), v_s.period_end));
        IF v_s.lump_id IS NOT NULL AND (v_open = p_leg OR v_other = p_leg) THEN
            v_exact := v_exact || (v_hit || jsonb_build_object('match', 'exact', 'inside', v_s.inside,
                           'source', CASE WHEN v_open = p_leg THEN 'open' ELSE 'other' END));
        ELSIF v_possible IS NULL
              AND ((sign(v_open) = sign(p_leg) AND abs(p_leg) <= abs(v_open)
                    AND (v_recon
                         OR (p_leg < 0 AND NOT p_scheduled AND (v_s.expense_threshold IS NULL OR -p_leg < v_s.expense_threshold))
                         OR (p_leg < 0 AND EXISTS (SELECT 1 FROM finance.statement_expenses e WHERE e.statement_id = v_s.id
                                                   AND e.amount = p_leg AND e.expense_date BETWEEN p_line_date - 5 AND p_line_date))))
                   OR (sign(v_other) = sign(p_leg) AND abs(p_leg) <= abs(v_other))) THEN
            v_possible := v_hit || jsonb_build_object('match', 'possible',
                              'source', CASE WHEN sign(v_other) = sign(p_leg) AND abs(p_leg) <= abs(v_other) THEN 'other' ELSE 'open' END);
        END IF;
    END LOOP;

    IF jsonb_array_length(v_exact) = 1 OR (v_exact->0->>'inside')::boolean THEN
        RETURN (v_exact->0) - 'inside';
    ELSIF jsonb_array_length(v_exact) > 1 THEN
        RETURN (v_exact->0) - 'inside' || jsonb_build_object('match', 'possible');
    END IF;
    IF v_possible IS NOT NULL THEN RETURN v_possible; END IF;

    SELECT jsonb_build_object('match', 'possible', 'source', 'chat', 'lump_tx_id', t.id, 'lump_amount', t.amount) INTO v_possible
    FROM finance.transactions t
    WHERE t.account_id = p_other AND t.category::text = 'reconciliation'
      -- mit Auszug: nur die Abweichung vor dem Zeitraum (den Rest am period_end prueft die Schleife oben)
      AND (t.bank_statement_id IS NULL
           OR t.transaction_date < (SELECT s.period_end FROM finance.bank_statements s WHERE s.id = t.bank_statement_id))
      AND sign(t.amount) = sign(p_leg) AND abs(p_leg) <= abs(t.amount)
      AND p_line_date BETWEEN t.transaction_date - 5 AND t.transaction_date
    ORDER BY t.transaction_date DESC, t.id DESC LIMIT 1;
    RETURN v_possible;
END;
$$;

-- fn_statement_lump_other (READ, STABLE): was im Rest eines Auszugs weder offene Zeile noch Vormerkung ist: blockierte Zeilen (erkannte, aber nicht buchbare
--   eigene Uebertraege) und Fremdbuchungen, als Netto-Summe. other = Rest - unmatched_in - unmatched_out - export_gap; anders als das Rueckgabefeld rest_other
--   nie Vormerkungen. Gegenlaeufiges hebt sich darin auf. Einzelzeilen speichert der Auszug nicht.
--   Eingabe: p_statement_id. Rueckgabe: (lump_tx_id, lump_amount, other), die ersten beiden NULL ohne Rest-Buchung; unbekannter Auszug: keine Zeile.
--   Konsumenten: fn_statement_partner_lump, fn_balance_order_findings. Tests: tests/db/finance/test_fn_statement_partner_lump.sql
CREATE OR REPLACE FUNCTION finance.fn_statement_lump_other(p_statement_id int)
RETURNS TABLE(lump_tx_id int, lump_amount numeric, other numeric) LANGUAGE sql STABLE AS $$
    SELECT l.id, l.amount, COALESCE(l.amount, 0) - s.unmatched_in - s.unmatched_out - COALESCE(s.export_gap, 0)
      FROM finance.bank_statements s
      LEFT JOIN LATERAL (SELECT t.id, t.amount FROM finance.transactions t
                          WHERE t.bank_statement_id = s.id AND t.account_id = s.account_id
                            AND t.category::text = 'reconciliation' AND t.transaction_date = s.period_end
                          ORDER BY t.id DESC LIMIT 1) l ON true
     WHERE s.id = p_statement_id;
$$;

-- fn_statement_lump_used (READ, IMMUTABLE): merkt eine Verrechnung in p_used vor (Eingabe p_used von fn_statement_partner_lump), damit
--   zwei Uebertraege desselben Auszugs nicht denselben Teil des Rests nehmen. p_leg = Gegenbein; ohne match exact bleibt p_used gleich.
CREATE OR REPLACE FUNCTION finance.fn_statement_lump_used(p_used jsonb, p_lump jsonb, p_leg numeric)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN p_lump->>'match' = 'exact' THEN jsonb_set(p_used, ARRAY[p_lump->>'statement_id'],
               COALESCE(p_used->(p_lump->>'statement_id'), '{}'::jsonb) || jsonb_build_object(p_lump->>'source',
                   COALESCE((p_used->(p_lump->>'statement_id')->>(p_lump->>'source'))::numeric, 0) + p_leg)) ELSE p_used END;
$$;

-- fn_statement_partner_fields (READ, STABLE): was ein Uebertrag fuer das Gegenkonto traegt, wenn dessen Tag schon bestaetigt ist, {} sonst.
--   Steckt er in dessen Rest (match exact): partner_lump, leg, book_date (fn_book_transfer bucht nicht in bestaetigte Tage; apply legt
--   das Gegenbein danach auf offset_date und mindert den Rest, nie "unterwegs"). Sonst partner_date = der Tag nach dem Abgleich.
CREATE OR REPLACE FUNCTION finance.fn_statement_partner_fields(p_other int, p_line_date date, p_leg numeric, p_lump jsonb)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN p_lump->>'match' = 'exact'
                    THEN jsonb_build_object('partner_lump', p_lump, 'leg', p_leg, 'book_date', GREATEST(p_line_date, a.last_reconciled_at + 1))
                WHEN finance.fn_reconciled_reason(p_other, p_line_date) IS NOT NULL
                    THEN jsonb_build_object('partner_date', a.last_reconciled_at + 1)
                ELSE '{}'::jsonb END
    FROM finance.accounts a WHERE a.id = p_other;
$$;
