-- ============================================================
-- fn_book_goal_buy_reserve (ATOMIC WRITE) -- Sparziel-Reserve zu einem Sparplan-Kauf fortschreiben
--   Die eine Adresse der Reserve-Zeilen sparplan_buy: fn_book_stock_buy (Ausfuehrung bestaetigt oder importiert) und
--   fn_apply_savings_links (frei eingetragener Kauf, den der Monats-Check der Ausfuehrung zuordnet).
--   Ziel = savings_plans.savings_goal_id am Kopf der Vorgaenger-Kette der Buchung; ohne Ziel kein Write.
--   Append-only Journal, source_tx_id = Kauf: Depot +X; soweit Ziel-Geld auf dem Verrechnungskonto lag, dort -c (Umschichten,
--   konserviert), der Rest ist frisch. delta_native = abgebuchter Betrag in der Depot-Waehrung (gleich der des
--   Verrechnungskontos, das prueft der Aufrufer), value_date = Buchungstag: die View rechnet beide Zeilen mit demselben Kurs um.
--   Der Kauf selbst traegt kein Ziel-Tag. Eingabe: p_tx_id (Kauf mit recurring_payment_id). Rueckgabe: keine.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_book_goal_buy_reserve(p_tx_id int)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
    v    RECORD;
    v_c  NUMERIC;
BEGIN
    SELECT sp.savings_goal_id AS goal, abs(t.amount) AS total, t.transaction_date AS d, t.account_id AS settle,
           h.account_id AS depot, a.currency AS ccy
    INTO v
    FROM finance.transactions t
    JOIN finance.savings_plans sp ON sp.recurring_payment_id = finance.fn_recurring_lineage_head(t.recurring_payment_id)
    JOIN finance.depot_holdings h ON h.id = t.holding_id
    JOIN finance.accounts a ON a.id = h.account_id
    WHERE t.id = p_tx_id AND sp.savings_goal_id IS NOT NULL;
    IF NOT FOUND THEN RETURN; END IF;

    SELECT LEAST(GREATEST(COALESCE(s.share_native, 0), 0), v.total) INTO v_c
    FROM finance.savings_goal_account_share s WHERE s.goal_id = v.goal AND s.account_id = v.settle;
    INSERT INTO finance.savings_goal_reserve_entries
        (savings_goal_id, account_id, delta_native, currency, value_date, source_tx_id, kind)
    SELECT v.goal, x.account_id, x.delta, COALESCE(v.ccy, 'EUR'), v.d, p_tx_id, 'sparplan_buy'
    FROM (VALUES (1, v.depot, v.total), (2, v.settle, -COALESCE(v_c, 0))) AS x(o, account_id, delta)
    WHERE x.delta <> 0 ORDER BY x.o;
END;
$$;

-- ============================================================
-- fn_void_goal_reserve (ATOMIC WRITE) -- Reserve-Zeilen zu Buchungen zuruecknehmen
--   Genutzt von fn_void_transaction (die Buchung wird geloescht) und fn_release_savings_links (die Buchung bleibt, gilt aber
--   nicht mehr als Sparplan-Ausfuehrung). Je Zeile mit source_tx_id eine Gegenzeile kind void (delta = -original, gleiche
--   Waehrung und value_date): current_amount bleibt konserviert, das Journal append-only. Die Originale verlieren
--   source_tx_id wie beim Loeschen der Buchung (FK SET NULL), sonst nahme ein spaeteres Storno sie ein zweites Mal zurueck.
--   Eine manual-Zeile (Buchung aus der Zeit vor einem Abbruch, fn_close_savings_goal) bekommt ihre Gegenzeile ebenfalls als manual:
--   mit void bliebe der Betrag in manual_eur stehen, der Soll-Stand waere zu hoch und das Spartempo zu niedrig.
--   Eingabe: p_tx_ids. Rueckgabe: NULL = erledigt (auch ohne Zeilen) | {ok:false, reason, savings_goal_id, resulting_reserve}
--   ohne Write, wenn ein Anteil (Ziel, Konto) dadurch negativ wuerde (Reserve schon freigegeben). Der Grund nennt den Weg mit
--   fertigen Betraegen: Haelt inzwischen ein anderes Ziel das Geld, ist erst dessen Zuordnung auf dem Konto zu senken (die
--   groesste; reicht sie nicht, nennt der naechste Versuch die naechste). Ein abgebrochenes Ziel
--   haelt nichts mehr: dort lehnt nichts ab, fn_goal_reopen_cut hebt einen negativen Rest beim Wieder-Oeffnen auf 0.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_void_goal_reserve(p_tx_ids int[])
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_bad   RECORD;
    v_other RECORD;   -- das andere Ziel mit dem groessten Anteil auf dem Konto
BEGIN
    -- Basis ist der volle Anteil aus savings_goal_account_share (getaggte Transfers + Journal, EUR), nicht nur die
    -- Journal-Summe: sonst wuerde ein zweiter Kauf mit negativer Verrechnungskonto-Zeile faelschlich abgelehnt.
    FOR v_bad IN
        WITH rev AS (
            SELECT e.savings_goal_id, e.account_id,
                   sum(finance.fn_to_eur(e.delta_native, e.currency, e.value_date)) AS removed, sum(e.delta_native) AS removed_native
            FROM finance.savings_goal_reserve_entries e
            WHERE e.source_tx_id = ANY(p_tx_ids)
            GROUP BY e.savings_goal_id, e.account_id
        )
        SELECT g.name AS goal_name, r.savings_goal_id, r.account_id,
               COALESCE(s.share_eur, 0) - COALESCE(r.removed, 0) AS resulting, r.removed_native, a.currency,
               finance.fn_account_label_of(r.account_id) AS account,
               -- fehlt nach dem Freien noch etwas, haelt es ein anderes Ziel (Depot: kein freier Saldo, NULL)
               r.removed_native - COALESCE(s.share_native, 0) - GREATEST(finance.fn_account_free_balance(r.account_id), 0) AS short
        FROM rev r
        JOIN finance.savings_goals g ON g.id = r.savings_goal_id
        JOIN finance.accounts a ON a.id = r.account_id
        LEFT JOIN finance.savings_goal_account_share s ON s.goal_id = r.savings_goal_id AND s.account_id = r.account_id
        WHERE g.status <> 'cancelled'
    LOOP
        IF v_bad.resulting < -0.005 THEN
            SELECT g.name, s.share_native AS share INTO v_other
            FROM finance.savings_goal_account_share s JOIN finance.savings_goals g ON g.id = s.goal_id
            WHERE v_bad.short > 0 AND s.account_id = v_bad.account_id AND s.goal_id <> v_bad.savings_goal_id
              AND s.goal_status = 'active' AND s.share_native > 0
            ORDER BY s.share_native DESC, s.goal_id LIMIT 1;
            RETURN jsonb_build_object('ok', false,
                'reason', 'Voiding this booking would make the reserve of savings goal "' || v_bad.goal_name
                       || '" negative (' || round(v_bad.resulting, 2) || ' EUR) because that reserve was already '
                       || 'released. '
                       || CASE WHEN v_other.name IS NOT NULL THEN
                              'The money on "' || v_bad.account || '" is now earmarked for another goal, so ask the user first; if they agree, lower the earmark of "'
                              || v_other.name || '" there to ' || round(GREATEST(v_other.share - v_bad.short, 0), 2) || ' ' || v_bad.currency || ', then restore'
                          ELSE 'Restore' END
                       || ' the reserve of "' || v_bad.goal_name || '" on "' || v_bad.account || '"'
                       || CASE WHEN v_bad.short IS NOT NULL THEN ' to ' || round(v_bad.removed_native, 2) || ' ' || v_bad.currency ELSE '' END
                       || ' (tool_book_savings_reservation), then void.',
                'savings_goal_id', v_bad.savings_goal_id, 'resulting_reserve', round(v_bad.resulting, 2));
        END IF;
    END LOOP;

    INSERT INTO finance.savings_goal_reserve_entries
        (savings_goal_id, account_id, delta_native, currency, value_date, source_tx_id, kind)
    SELECT savings_goal_id, account_id, -delta_native, currency, value_date, NULL, CASE kind WHEN 'manual' THEN 'manual' ELSE 'void' END
    FROM finance.savings_goal_reserve_entries
    WHERE source_tx_id = ANY(p_tx_ids)
    ORDER BY id;
    UPDATE finance.savings_goal_reserve_entries SET source_tx_id = NULL WHERE source_tx_id = ANY(p_tx_ids);
    RETURN NULL;
END;
$$;
