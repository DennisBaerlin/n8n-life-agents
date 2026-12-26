-- ============================================================
-- fn_statement_trades_booked (READ, STABLE) -- welche Wertpapier-Zeilen eines Bank-Exports sind schon gebucht?
--   Die eine Zuordnung Export-Zeile <-> vorhandene Buchung fuer den Monats-Check (fn_statement_prepare) und das Ersetzen einer
--   Bestandsuebernahme (fn_replace_takeover_with_lots). Alle Zeilen der Datei werden zusammen betrachtet, auch die bis zum
--   Schnitt: jede Buchung deckt hoechstens eine Zeile, sonst verschwaende von zwei gleich grossen Kaeufen der zweite.
--   Passend: dieselbe Position (ISIN, Krypto per Symbol) in einem aktiven Depot des Verrechnungskontos, gleiche Art, gleiche
--   Stueck (Dividende: gleicher Betrag; Sparplan-Kauf mit geschaetzten Stueck: gleicher Betrag; Kauf und Verkauf am selben Tag mit
--   gleichem Betrag auch, wenn der Eintrag die Stueck der Datei gerundet oder abgeschnitten nennt), hoechstens 5 Tage auseinander
--   (Ertrag nur am selben Tag: gleich grosse Ertraege im Wochentakt sind verschiedene Zeilen).
--   Nie ein Paar:
--     * eine Buchung, die ihre Bankzeile schon hatte (bis zum Schnitt aus einem Import gebucht oder in
--       bank_statements.checked_tx_ids abgehakt), mit einer neuen Zeile;
--     * eine Zeile bis zum Schnitt mit einer Buchung danach;
--     * eine Uebernahme (auch ihre Einzelkaeufe) mit einer Zeile nach ihrem Tag;
--     * eine Zeile im uebernommenen Bestand (ausser Dividende) oder bis zum Kontobeginn mit einer Buchung danach.
--   Bei mehreren Moeglichkeiten zuerst: schon abgehakte Buchung (an ihre alte Zeile), genau gleiche Stueck, selber Tag, gleicher Betrag, naechster
--   Tag, neue Zeile (Muster Schluss-Schleife in fn_statement_match). Bleibt dabei eine neue Zeile frei, obwohl Umhaengen sie
--   decken koennte (ihre einzige Buchung haelt eine Zeile, die auch eine andere nehmen kann), wird die kuerzeste solche Kette
--   umgehaengt: es gelten dieselben Verbote, und jede gedeckte Zeile bleibt gedeckt. Eine Zeile bis zum Schnitt loest das nie
--   aus: gebucht wird sie ohnehin nicht, sie naehme nur einem Eintrag die Bankzeile weg, auf die er noch wartet.
--   Eingabe: p_account (Verrechnungskonto), p_rows (alle Zeilen aus fn_bank_export_load), p_lines (die Zeilen, die der
--   Monats-Check bucht, samt spaeten; NULL = nur das Datum entscheidet), p_cut (Schnitt; NULL = alle Zeilen neu, keine Buchung
--   gilt als abgehakt), p_skip_group (Gruppe, die nicht zaehlt: die Uebernahme, die gerade ersetzt wird).
--   Rueckgabe: jsonb-Array {row_no, transaction_id, tx_date, amount, shares (laut Datei), recurring_payment_id|null, doubt_rows|null}, je row_no
--   und je transaction_id hoechstens ein Eintrag.
--   doubt_rows: Eine Buchung, deren Bankzeile in den 5 Tagen davor auch an einem Tag liegen kann, den keine Datei zeigte (diese erst ab
--   ihrer ersten Zeile, ein frueherer Auszug ohne Luecke seinen Zeitraum, sonst ab file_from); dann ist eine der gedeckten Zeilen neu.
--   Genannt sind alle row_no, die es sein koennen: ihre eigene und jede, die beim Aufruecken der uebrigen gepaarten Buchungen frei
--   wird. Freie Buchungen zaehlen nicht mit, denn deren eigene Zeile kann noch kommen. Kein Zweifel bei einer aus einem Import
--   gebuchten Buchung, bei einem Sparplan-Kauf mit genau einer passenden Zeile, wenn jeder gleiche Eintrag des Tages dort seine Zeile hat, oder nach dem Abhaken durch einen Auszug, dessen Datei
--   spaetestens an ihrem Tag beginnt; sonst hat er ihre Zeile womoeglich selbst nur vermutet.
--   null = kein Zweifel, oder alle diese Zeilen liegen bis zum Schnitt und werden ohnehin nicht gebucht.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_trades_booked(p_account int, p_rows jsonb, p_lines jsonb, p_cut date,
                                                              p_skip_group uuid DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_c     RECORD;
    v_rows  INT[] := '{}';   -- Paare: v_rows[i] gehoert zu v_tx[i]
    v_tx    INT[] := '{}';
    v_doubt INT[] := '{}';   -- Buchungen, deren Bankzeile auch vor der Datei liegen kann
    v_e_row INT[] := '{}';   -- alle erlaubten Paare in der Reihenfolge der Wahl
    v_e_tx  INT[] := '{}';
    v_open  INT[] := '{}';
    v_queue INT[];           -- Suche nach der Kette: Zeilen, die eine andere Buchung brauchen
    v_seen  INT[];           -- dabei gefundene Buchungen; v_from[i] = die Zeile, die v_seen[i] naehme
    v_from  INT[];
    v_row   INT;
    v_new   INT;
    v_i     INT;
    v_first DATE  := (SELECT min((e->>'date')::date) FROM jsonb_array_elements(p_rows) e);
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
                   -- abgehakt heisst nicht gesehen: begann die Datei erst nach der Buchung, war schon der Haken nur eine Vermutung.
                   -- Auszuege ohne file_from: period_start, und dass ihrer Datei Zeilen fehlen, zeigt nur die Luecke
                   t.bank_statement_id IS NOT NULL
                       OR EXISTS (SELECT 1 FROM finance.bank_statements s
                                  WHERE s.account_id = p_account AND t.id = ANY(s.checked_tx_ids)
                                    AND COALESCE(s.file_from, CASE WHEN COALESCE(s.export_gap, 0) = 0 THEN s.period_start END) <= t.transaction_date)
                       OR (SELECT count(*) FROM r JOIN h ON h.isin = r.isin OR (r.isin IS NULL AND h.isin IS NULL AND h.sym = r.sym)
                           WHERE h.id = t.holding_id AND r.kind = t.category::text AND r.d = t.transaction_date
                             AND (r.sh = abs(t.shares) OR (r.kind = 'buy' AND t.recurring_payment_id IS NOT NULL)
                                  OR (r.kind IN ('buy', 'sell') AND abs(t.shares) IN (round(r.sh, scale(trim_scale(t.shares))), trunc(r.sh, scale(trim_scale(t.shares))))))
                             AND round(r.amt - t.amount, 2) = 0)
                          >= (SELECT count(*) FROM finance.transactions g
                              WHERE g.holding_id = t.holding_id AND g.category = t.category AND g.transaction_date = t.transaction_date
                                AND g.shares = t.shares AND g.amount = t.amount)
                       -- Sparplan per Knopf: gebucht am Termin, die Bank am naechsten Boersentag. Ein Eintrag, eine Zeile: das ist sie
                       OR (t.recurring_payment_id IS NOT NULL
                           AND (SELECT count(*) FROM r JOIN h ON h.isin = r.isin OR (r.isin IS NULL AND h.isin IS NULL AND h.sym = r.sym)
                                WHERE h.id = t.holding_id AND r.kind = t.category::text AND round(r.amt - t.amount, 2) = 0
                                  AND r.d BETWEEN t.transaction_date - 5 AND t.transaction_date + 5) = 1
                           AND (SELECT count(*) FROM finance.transactions g
                                WHERE g.holding_id = t.holding_id AND g.category = t.category AND g.amount = t.amount
                                  AND g.transaction_date BETWEEN t.transaction_date - 5 AND t.transaction_date + 5) = 1) AS sure,
                   t.group_id IS NOT NULL
                       AND (EXISTS (SELECT 1 FROM finance.transactions g
                                    WHERE g.group_id = t.group_id AND g.category::text = 'position_takeover')
                            OR EXISTS (SELECT 1 FROM finance.transaction_audit a WHERE a.replaced_by_group = t.group_id)) AS taken
            FROM finance.transactions t
            WHERE t.account_id = p_account AND t.holding_id IS NOT NULL
              AND (p_skip_group IS NULL OR t.group_id IS DISTINCT FROM p_skip_group)
        )
        SELECT r.no, t.id, r.open,
               p_cut IS NOT NULL AND NOT t.sure AND EXISTS (
                   SELECT 1 FROM generate_series(t.d - 5, v_first - 1, interval '1 day') AS g(tag)
                   WHERE g.tag > COALESCE(v_begin, '-infinity')
                     AND NOT EXISTS (SELECT 1 FROM finance.bank_statements s
                                     WHERE s.account_id = p_account AND g.tag <= s.period_end
                                       -- ohne Luecke zeigte die Datei auch die stillen Tage vor ihrer ersten Zeile; fuer eine Buchung, die sie
                                       -- vor dieser Zeile abhakte, beweist das nichts: dort kann sich Fehlendes aufheben
                                       AND g.tag >= CASE WHEN COALESCE(s.export_gap, 0) = 0 AND NOT (t.id = ANY(s.checked_tx_ids) AND COALESCE(s.file_from > t.d, false))
                                                         THEN s.period_start ELSE s.file_from END)) AS doubt
        FROM r
        JOIN h ON h.isin = r.isin OR (r.isin IS NULL AND h.isin IS NULL AND h.sym = r.sym)
        JOIN t ON t.holding_id = h.id AND t.kind = r.kind
        CROSS JOIN LATERAL (SELECT abs(t.amount - r.amt) <= 0.005 AS same_amt, abs(t.d - r.d) AS days) x
        WHERE x.days <= CASE WHEN r.kind = 'reward' THEN 0 ELSE 5 END
          AND (CASE WHEN r.kind = 'dividend' THEN x.same_amt ELSE t.sh = r.sh END
               OR (r.kind = 'buy' AND t.rp IS NOT NULL AND x.same_amt)
               -- von Hand gekuerzt eingetragen: die Stueck der Datei ergeben auf dessen Stellen gerundet oder abgeschnitten den Eintrag
               OR (r.kind IN ('buy', 'sell') AND x.same_amt AND x.days = 0 AND NOT t.taken
                   AND t.sh IN (round(r.sh, scale(trim_scale(t.sh))), trunc(r.sh, scale(trim_scale(t.sh))))))
          AND NOT (t.done AND r.open)
          AND (r.open OR t.d <= p_cut)
          AND NOT (t.taken AND r.d > t.d)
          AND NOT COALESCE(r.kind <> 'dividend' AND r.d <= h.tday AND t.d > h.tday, false)
          AND NOT COALESCE(r.d <= v_begin AND t.d > v_begin, false)
        ORDER BY t.done DESC, (t.sh = r.sh) DESC NULLS LAST, (x.days = 0) DESC, x.same_amt DESC, x.days, r.open DESC, r.d, r.no, t.id
    LOOP
        v_e_row := v_e_row || v_c.no;
        v_e_tx  := v_e_tx || v_c.id;
        IF v_c.open THEN v_open := v_open || v_c.no; END IF;
        IF v_c.doubt THEN v_doubt := v_doubt || v_c.id; END IF;
        CONTINUE WHEN v_c.no = ANY(v_rows) OR v_c.id = ANY(v_tx);
        v_rows := v_rows || v_c.no;
        v_tx   := v_tx || v_c.id;
    END LOOP;

    FOR v_row IN SELECT DISTINCT o FROM unnest(v_open) o WHERE o <> ALL(v_rows) ORDER BY o LOOP
        v_queue := ARRAY[v_row];
        v_seen  := '{}';
        v_from  := '{}';
        v_new   := NULL;
        v_i     := 1;
        WHILE v_new IS NULL AND v_i <= cardinality(v_queue) LOOP
            FOR v_c IN SELECT e.id FROM unnest(v_e_row, v_e_tx) WITH ORDINALITY AS e(no, id, o)
                       WHERE e.no = v_queue[v_i] AND e.id <> ALL(v_seen) ORDER BY e.o LOOP
                v_seen := v_seen || v_c.id;
                v_from := v_from || v_queue[v_i];
                IF v_c.id <> ALL(v_tx) THEN v_new := v_c.id; EXIT; END IF;   -- freie Buchung: Kette gefunden
                v_queue := v_queue || v_rows[array_position(v_tx, v_c.id)];
            END LOOP;
            v_i := v_i + 1;
        END LOOP;
        WHILE v_new IS NOT NULL LOOP   -- von der freien Buchung zurueck: jede Zeile gibt ihre bisherige an die davor ab
            v_row := v_from[array_position(v_seen, v_new)];
            v_i   := COALESCE(array_position(v_rows, v_row), cardinality(v_rows) + 1);
            v_c.id := v_tx[v_i];
            v_rows[v_i] := v_row;
            v_tx[v_i]   := v_new;
            v_new := v_c.id;
        END LOOP;
    END LOOP;

    RETURN (WITH RECURSIVE p AS (
                SELECT u.no, u.id FROM unnest(v_rows, v_tx) AS u(no, id)
            ), d AS (   -- je zweifelhafter Buchung die Zeilen, die ohne sie frei bleiben koennen
                SELECT p.id, p.no FROM p WHERE p.id = ANY(v_doubt)
                UNION
                SELECT d.id, p.no FROM d JOIN unnest(v_e_row, v_e_tx) AS e(no, id) ON e.no = d.no JOIN p ON p.id = e.id
            )
            SELECT COALESCE(jsonb_agg(jsonb_build_object('row_no', p.no, 'transaction_id', t.id, 'tx_date', t.transaction_date,
                                                         'amount', t.amount, 'recurring_payment_id', t.recurring_payment_id,
                                                         'shares', (SELECT (e->>'shares')::numeric FROM jsonb_array_elements(p_rows) e WHERE (e->>'row_no')::int = p.no),
                                                         'doubt_rows', (SELECT jsonb_agg(d.no ORDER BY d.no) FROM d WHERE d.id = p.id
                                                                        HAVING bool_or(d.no = ANY(v_open)))) ORDER BY p.no), '[]'::jsonb)
            FROM p JOIN finance.transactions t ON t.id = p.id);
END;
$$;

-- ============================================================
-- fn_statement_lines_covered (READ, Hilfs-fn von fn_statement_prepare) -- gedeckte Zeilen vor der Dauerauftrags-Zuordnung kennzeichnen
--   fn_statement_match kennt nur Dauerauftrags-Buchungen nach dem Schnitt mit gleichem Betrag. Eine Zeile, die eine andere
--   Buchung schon deckt (frei eingetragen, bis zum Schnitt gebucht, anderer Betrag), traefe dort die offene
--   Sparplan-Ausfuehrung und wuerde ein zweites Mal gebucht.
--   Eine Dauerauftrags-Buchung, die fn_statement_match kennt, ordnet dessen Stufe 0 zu (sie liefert Plan und Termin); booked_tx
--   gibt ihr die Buchung vor, sonst verteilte sie nach dem naechsten Tag neu und eine Zeile bliebe ohne ihre Buchung.
--   Eingabe: p_lines, p_pairs (fn_statement_trades_booked), p_cut. Rueckgabe: p_lines, gedeckte Zeilen mit kind trade_booked
--   (trifft in fn_statement_match nichts) oder mit booked_tx.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_lines_covered(p_lines jsonb, p_pairs jsonb, p_cut date)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(jsonb_agg(x.l || CASE
               WHEN b.e IS NULL THEN '{}'::jsonb
               WHEN b.e->>'recurring_payment_id' IS NULL OR (b.e->>'tx_date')::date <= p_cut
                    OR (b.e->>'amount')::numeric <> (x.l->>'amount')::numeric THEN '{"kind":"trade_booked"}'::jsonb
               ELSE jsonb_build_object('booked_tx', b.e->'transaction_id') END ORDER BY x.o), '[]'::jsonb)
    FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS x(l, o)
    LEFT JOIN jsonb_array_elements(p_pairs) AS b(e) ON (b.e->>'row_no')::int = (x.l->>'row_no')::int;
$$;

-- ============================================================
-- fn_statement_sell_all (READ, STABLE, Hilfs-fn von fn_statement_prepare) -- Verkauf der ganzen Position trotz Rundung
--   Die Datei nennt mehr als 8 Nachkommastellen, gebucht wird jeder Kauf einzeln auf 8 gerundet: die verkaufte Summe weicht vom
--   Bestand um hoechstens eine letzte Stelle je Zugang ab (nach einem Split mal dessen Verhaeltnis). Dann gilt der Bestand, sonst bliebe ein Rest oder der Verkauf gesperrt.
--   Eingabe: p_line (Export-Zeile), p_holding (NULL = entsteht erst in diesem Import), p_avail (Bestand samt Zugaengen dieses
--   Imports), p_new (Buchungen dieses Imports). Rueckgabe: p_line, beim Verkauf der ganzen Position mit shares = p_avail.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_sell_all(p_line jsonb, p_holding int, p_avail numeric, p_new jsonb)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN p_line->>'kind' = 'sell' AND p_avail > 0
                 AND abs(p_avail - (p_line->>'shares')::numeric) * 10 ^ scale(p_avail::numeric(18,8)) <= (   -- in letzten Stellen der Spalte shares
                     (SELECT count(*) FROM finance.transactions t WHERE t.holding_id = p_holding AND t.category::text IN ('buy', 'reward', 'corporate_action'))
                     + (SELECT count(*) FROM jsonb_array_elements(p_new) x WHERE x->>'kind' IN ('buy', 'reward', 'savings_plan', 'corporate_action')))
                     * (SELECT COALESCE(ceil(exp(sum(ln(r.n / r.o)))), 1)   -- ein Split vervielfacht den Rest der Kaeufe davor
                        FROM (SELECT c.ratio_new AS n, c.ratio_old AS o FROM finance.corporate_actions c WHERE c.holding_id = p_holding AND c.ratio_new > c.ratio_old
                              UNION ALL
                              SELECT (x->>'ratio_new')::numeric, (x->>'ratio_old')::numeric FROM jsonb_array_elements(p_new) x
                              WHERE x->>'kind' = 'corporate_action' AND x->>'isin' = p_line->>'isin' AND (x->>'ratio_new')::numeric > (x->>'ratio_old')::numeric) r)
                THEN p_line || jsonb_build_object('shares', p_avail) ELSE p_line END;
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
        WHEN 'corporate_action_after' THEN 'finance.tpl.statement_trade_corporate_after'
        WHEN 'corporate_action_named' THEN 'finance.tpl.statement_trade_corporate_named'
        WHEN 'oversell'             THEN 'finance.tpl.statement_trade_oversell'
        WHEN 'not_bookable'         THEN 'finance.tpl.statement_trade_not_bookable'
        ELSE 'finance.tpl.statement_trade_security_unknown' END, '{}'::jsonb);
END;
$$;

-- ============================================================
-- fn_statement_trade_unbookable (READ, Hilfs-fn von fn_statement_prepare und fn_statement_corporate) -- laesst sich Kauf oder Verkauf aus
--   den Werten der Datei gar nicht buchen? Stueckpreis unter 5e-9, Betrag unter 1 Cent oder mehr als 8 Nachkommastellen.
--   Eingabe: p_line. Rueckgabe: boolean (andere Zeilen: false).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_trade_unbookable(p_line jsonb)
RETURNS boolean LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN p_line->>'kind' IN ('buy', 'sell')
       AND (COALESCE(finance.fn_unit_price_from_total((p_line->>'gross')::numeric, (p_line->>'shares')::numeric), 0) <= 0
            -- Betrag aus Sicht des Kontos: Kauf wird abgebucht, Verkauf gutgeschrieben; beide muessen > 0 sein
            OR finance.fn_trade_amount_reason((p_line->>'shares')::numeric, (p_line->>'gross')::numeric
                   + CASE WHEN p_line->>'kind' = 'buy' THEN 1 ELSE -1 END * COALESCE((p_line->>'fee')::numeric, 0)) IS NOT NULL);
END;
$$;
