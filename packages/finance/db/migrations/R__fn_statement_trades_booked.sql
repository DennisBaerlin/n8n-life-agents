-- ============================================================
-- fn_statement_trades_booked (READ, STABLE) -- welche Wertpapier-Zeilen eines Bank-Exports sind schon gebucht?
--   Die eine Zuordnung Export-Zeile <-> vorhandene Buchung fuer den Monats-Check (fn_statement_prepare) und das Ersetzen einer
--   Bestandsuebernahme (fn_replace_takeover_with_lots). Alle Zeilen der Datei werden zusammen betrachtet, auch die bis zum
--   Schnitt: jede Buchung deckt hoechstens eine Zeile, sonst verschwaende von zwei gleich grossen Kaeufen der zweite.
--   Passend: dieselbe Position (ISIN, Krypto per Symbol) in einem aktiven Depot des Verrechnungskontos, gleiche Art, gleiche
--   Stueck (Dividende: gleicher Betrag; Sparplan-Kauf mit geschaetzten Stueck: gleicher Betrag), hoechstens 5 Tage auseinander
--   (Ertrag nur am selben Tag: gleich grosse Ertraege im Wochentakt sind verschiedene Zeilen).
--   Nie ein Paar:
--     * eine Buchung, die ihre Bankzeile schon hatte (bis zum Schnitt aus einem Import gebucht oder in
--       bank_statements.checked_tx_ids abgehakt), mit einer neuen Zeile;
--     * eine Zeile bis zum Schnitt mit einer Buchung danach;
--     * eine Uebernahme (auch ihre Einzelkaeufe) mit einer Zeile nach ihrem Tag;
--     * eine Zeile im uebernommenen Bestand (ausser Dividende) oder bis zum Kontobeginn mit einer Buchung danach.
--   Bei mehreren Moeglichkeiten zuerst: schon abgehakte Buchung (an ihre alte Zeile), selber Tag, gleicher Betrag, naechster
--   Tag, neue Zeile (Muster Schluss-Schleife in fn_statement_match).
--   Eingabe: p_account (Verrechnungskonto), p_rows (alle Zeilen aus fn_bank_export_load), p_lines (die Zeilen, die der
--   Monats-Check bucht, samt spaeten; NULL = nur das Datum entscheidet), p_cut (Schnitt; NULL = alle Zeilen neu, keine Buchung
--   gilt als abgehakt), p_skip_group (Gruppe, die nicht zaehlt: die Uebernahme, die gerade ersetzt wird).
--   Rueckgabe: jsonb-Array {row_no, transaction_id, tx_date, amount, recurring_payment_id|null}, je row_no und je
--   transaction_id hoechstens ein Eintrag.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_trades_booked(p_account int, p_rows jsonb, p_lines jsonb, p_cut date,
                                                              p_skip_group uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_c     RECORD;
    v_rows  INT[] := '{}';
    v_tx    INT[] := '{}';
    v_out   JSONB := '[]'::jsonb;
    v_begin DATE  := (SELECT a.opening_balance_date FROM finance.accounts a WHERE a.id = p_account);
BEGIN
    FOR v_c IN
        WITH r AS (
            SELECT (e->>'row_no')::int AS no, (e->>'date')::date AS d, e->>'kind' AS kind, upper(e->>'isin') AS isin,
                   upper(e->>'symbol') AS sym, (e->>'shares')::numeric AS sh,
                   COALESCE((e->>'date')::date > p_cut, true)
                       OR EXISTS (SELECT 1 FROM jsonb_array_elements(p_lines) l WHERE (l->>'row_no')::int = (e->>'row_no')::int) AS open,
                   CASE e->>'kind' WHEN 'buy'  THEN -((e->>'gross')::numeric + COALESCE((e->>'fee')::numeric, 0))
                                   WHEN 'sell' THEN (e->>'gross')::numeric - COALESCE((e->>'fee')::numeric, 0)
                                   ELSE (e->>'cash_amount')::numeric END AS amt
            FROM jsonb_array_elements(p_rows) e WHERE e->>'kind' IN ('buy', 'sell', 'dividend', 'reward')
        ), h AS (
            SELECT h.id, upper(h.isin) AS isin, upper(h.symbol) AS sym, finance.fn_holding_takeover_day(h.id) AS tday
            FROM finance.depot_holdings h JOIN finance.accounts d ON d.id = h.account_id
            WHERE d.settlement_account_id = p_account AND d.status = 'active'
        ), t AS (
            SELECT t.id, t.holding_id, t.category::text AS kind, t.transaction_date AS d, t.amount, abs(t.shares) AS sh,
                   t.recurring_payment_id AS rp,
                   COALESCE(t.bank_statement_id IS NOT NULL AND t.transaction_date <= p_cut, false)
                       OR p_cut IS NOT NULL AND EXISTS (SELECT 1 FROM finance.bank_statements s
                                                        WHERE s.account_id = p_account AND t.id = ANY(s.checked_tx_ids)) AS done,
                   t.group_id IS NOT NULL
                       AND (EXISTS (SELECT 1 FROM finance.transactions g
                                    WHERE g.group_id = t.group_id AND g.category::text = 'position_takeover')
                            OR EXISTS (SELECT 1 FROM finance.transaction_audit a WHERE a.replaced_by_group = t.group_id)) AS taken
            FROM finance.transactions t
            WHERE t.account_id = p_account AND t.holding_id IS NOT NULL
              AND (p_skip_group IS NULL OR t.group_id IS DISTINCT FROM p_skip_group)
        )
        SELECT r.no, t.id, t.d, t.amount, t.rp
        FROM r
        JOIN h ON h.isin = r.isin OR (r.isin IS NULL AND h.isin IS NULL AND h.sym = r.sym)
        JOIN t ON t.holding_id = h.id AND t.kind = r.kind
        CROSS JOIN LATERAL (SELECT abs(t.amount - r.amt) <= 0.005 AS same_amt, abs(t.d - r.d) AS days) x
        WHERE x.days <= CASE WHEN r.kind = 'reward' THEN 0 ELSE 5 END
          AND (CASE WHEN r.kind = 'dividend' THEN x.same_amt ELSE t.sh = r.sh END
               OR (r.kind = 'buy' AND t.rp IS NOT NULL AND x.same_amt))
          AND NOT (t.done AND r.open)
          AND (r.open OR t.d <= p_cut)
          AND NOT (t.taken AND r.d > t.d)
          AND NOT COALESCE(r.kind <> 'dividend' AND r.d <= h.tday AND t.d > h.tday, false)
          AND NOT COALESCE(r.d <= v_begin AND t.d > v_begin, false)
        ORDER BY t.done DESC, (x.days = 0) DESC, x.same_amt DESC, x.days, r.open DESC, r.d, r.no, t.id
    LOOP
        CONTINUE WHEN v_c.no = ANY(v_rows) OR v_c.id = ANY(v_tx);
        v_rows := v_rows || v_c.no;
        v_tx   := v_tx || v_c.id;
        v_out  := v_out || jsonb_build_object('row_no', v_c.no, 'transaction_id', v_c.id, 'tx_date', v_c.d,
                                              'amount', v_c.amount, 'recurring_payment_id', v_c.rp);
    END LOOP;
    RETURN v_out;
END;
$$;

-- ============================================================
-- fn_statement_lines_covered (READ, Hilfs-fn von fn_statement_prepare) -- gedeckte Kaufzeilen vor der Dauerauftrags-Zuordnung kennzeichnen
--   fn_statement_match kennt nur Dauerauftrags-Buchungen nach dem Schnitt mit gleichem Betrag. Eine Zeile, die eine andere
--   Buchung schon deckt (frei eingetragen, bis zum Schnitt gebucht, anderer Betrag), traefe dort die offene
--   Sparplan-Ausfuehrung und wuerde ein zweites Mal gebucht.
--   Eingabe: p_lines, p_pairs (fn_statement_trades_booked), p_cut. Rueckgabe: p_lines, gedeckte Zeilen mit kind trade_booked
--   (trifft in fn_statement_match nichts).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_lines_covered(p_lines jsonb, p_pairs jsonb, p_cut date)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(jsonb_agg(CASE WHEN EXISTS (
               SELECT 1 FROM jsonb_array_elements(p_pairs) b
               WHERE (b->>'row_no')::int = (x.l->>'row_no')::int
                 AND (b->>'recurring_payment_id' IS NULL OR (b->>'tx_date')::date <= p_cut
                      OR (b->>'amount')::numeric <> (x.l->>'amount')::numeric))
           THEN x.l || '{"kind":"trade_booked"}'::jsonb ELSE x.l END ORDER BY x.o), '[]'::jsonb)
    FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS x(l, o);
$$;

-- ============================================================
-- fn_holding_takeover_day (READ, STABLE) -- bis zu welchem Tag ist der Bestand einer Position uebernommen?
--   Tag der juengsten Bestandsuebernahme (Kauf mit position_takeover-Gegenbuchung), nach dem Ersetzen durch Einzelkaeufe der
--   Tag der ersetzten Uebernahme aus transaction_audit (die Einzelkaeufe liegen meist davor), solange Einzelkaeufe da sind.
--   Eingabe: p_holding. Rueckgabe: date, NULL = nie uebernommen.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_holding_takeover_day(p_holding int)
RETURNS date LANGUAGE sql STABLE AS $$
    SELECT GREATEST(
        (SELECT max(t.transaction_date) FROM finance.transactions t
         WHERE t.holding_id = p_holding AND t.category::text = 'buy'
           AND EXISTS (SELECT 1 FROM finance.transactions g
                       WHERE g.group_id = t.group_id AND g.category::text = 'position_takeover')),
        (SELECT max((a.payload->>'transaction_date')::date) FROM finance.transaction_audit a
         WHERE a.reason = 'replaced_by_lots' AND (a.payload->>'holding_id')::int = p_holding AND a.payload->>'category' = 'buy'
           AND EXISTS (SELECT 1 FROM finance.transactions t JOIN finance.transaction_audit b ON b.replaced_by_group = t.group_id
                       WHERE t.holding_id = p_holding)));
$$;

-- ============================================================
-- fn_holding_takeover_reason (READ, STABLE) -- warum eine Export-Zeile wegen einer Bestandsuebernahme nicht gebucht wird
--   Bis zum Tag der Uebernahme steckt jeder Kauf, Ertrag und Verkauf schon im uebernommenen Bestand; eine Dividende ist Geld
--   und steckt nie darin.
--   Eingabe: p_holding, p_kind (buy|sell|reward|dividend), p_date (Tag der Zeile).
--   Rueckgabe: covered_by_takeover (Kauf/Ertrag, die Uebernahme laesst sich noch durch Einzelkaeufe ersetzen) |
--   takeover_day_unclear (Verkauf genau am Tag einer nicht ersetzten Uebernahme: davor oder danach ist offen) |
--   before_takeover (sonst) | NULL = kein Hindernis.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_holding_takeover_reason(p_holding int, p_kind text, p_date date)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN p_kind = 'dividend' OR k.day IS NULL OR p_date > k.day THEN NULL
                WHEN p_kind <> 'sell' AND k.whole THEN 'covered_by_takeover'
                WHEN p_kind = 'sell' AND k.whole AND p_date = k.day THEN 'takeover_day_unclear'
                ELSE 'before_takeover' END
    FROM (SELECT finance.fn_holding_takeover_day(p_holding) AS day,
                 EXISTS (SELECT 1 FROM finance.transactions t
                         WHERE t.holding_id = p_holding AND t.category::text = 'buy' AND t.transaction_date >= p_date
                           AND EXISTS (SELECT 1 FROM finance.transactions g
                                       WHERE g.group_id = t.group_id AND g.category::text = 'position_takeover')
                           AND NOT EXISTS (SELECT 1 FROM finance.transaction_audit a WHERE a.replaced_by_group = t.group_id)) AS whole) k;
$$;

-- ============================================================
-- fn_statement_trade_reason_text (READ, Hilfs-fn von fn_statement_prepare) -- Kartentext zum Grund einer nicht gebuchten Wertpapier-Zeile
--   Eingabe: p_reason (trades_blocked[].reason). Rueckgabe: jsonb (core.fn_ui_tpl), Unbekanntes wie security_unknown.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_trade_reason_text(p_reason text)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN core.fn_ui_tpl(CASE p_reason
        WHEN 'covered_by_takeover'  THEN 'finance.tpl.statement_trade_covered_by_takeover'
        WHEN 'before_takeover'      THEN 'finance.tpl.statement_trade_before_takeover'
        WHEN 'takeover_day_unclear' THEN 'finance.tpl.statement_trade_takeover_day_unclear'
        WHEN 'oversell'             THEN 'finance.tpl.statement_trade_oversell'
        WHEN 'not_bookable'         THEN 'finance.tpl.statement_trade_not_bookable'
        ELSE 'finance.tpl.statement_trade_security_unknown' END, '{}'::jsonb);
END;
$$;
