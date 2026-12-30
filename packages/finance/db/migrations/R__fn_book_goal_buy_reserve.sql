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
--   Eingabe: p_tx_ids. Rueckgabe: NULL = erledigt (auch ohne Zeilen) | {ok:false, reason, savings_goal_id, resulting_reserve,
--   later_transaction_id?} ohne Write, wenn die Ruecknahme einen Anteil (Ziel, Konto) senkt und er dadurch negativ wuerde: eine
--   Einzahlung (getaggte Buchung) oder ein Kauf, dessen Geld schon weiter ist. Geprueft und genannt (resulting_reserve) wird in der
--   Kontowaehrung, im Depot in EUR. Senkte zuletzt eine Buchung den Anteil, nennt der Grund sie (erst sie zurueck); ebenso eine vor der
--   letzten Zuordnung, wenn auf dem Konto zu wenig frei ist und die anderen Ziele es nicht ganz halten. Es zaehlen nur Buchungen nach der
--   zurueckzunehmenden (Tag, dann Anlage): eine aeltere ist richtig und bleibt.
--   War es eine reine Zuordnung ohne Buchung, nennt er die Reserve mit
--   fertigen Betraegen (Depot: in EUR, wie fn_book_savings_reservation dort rechnet): Halten inzwischen andere aktive Ziele das Geld,
--   sind erst deren Zuordnungen auf dem Konto zu senken (die groesste zuerst, so viele wie noetig). Ein erfuelltes Ziel ist dafuer erst
--   wieder zu oeffnen (nur ein aktives nimmt Reserve an). Reichen die anderen Ziele und die eigenen spaeteren Buchungen zusammen nicht,
--   ist das Geld ausgegeben und die Reserve nicht herzustellen: dann nennt er abbrechen, stornieren, wieder oeffnen samt den
--   Folgen, und keinen Schritt, der umsonst waere. Ein abgebrochenes Ziel
--   haelt nichts mehr: dort lehnt nichts ab, fn_goal_reopen_cut hebt einen negativen Rest beim Wieder-Oeffnen auf 0.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_void_goal_reserve(p_tx_ids int[])
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_bad   RECORD;
    v_out   RECORD;   -- juengste Bewegung, die den Anteil senkte
    v_other RECORD;   -- andere aktive Ziele auf dem Konto: total = was sie zusammen halten, steps = so viele senken, bis es reicht
    v_ref   finance.transactions%ROWTYPE;   -- die zurueckzunehmende Buchung (ihr Bein auf dem Konto)
    v_own   NUMERIC;  -- was die eigenen spaeteren Buchungen dem Konto entnahmen
BEGIN
    -- Basis ist der volle Anteil aus savings_goal_account_share (getaggte Transfers + Journal, EUR), nicht nur die
    -- Journal-Summe: sonst wuerde ein zweiter Kauf mit negativer Verrechnungskonto-Zeile faelschlich abgelehnt.
    FOR v_bad IN
        WITH rev AS (
            SELECT x.savings_goal_id, x.account_id, sum(x.eur) AS removed, sum(x.native) AS removed_native
            FROM (SELECT e.savings_goal_id, e.account_id, e.delta_native AS native, finance.fn_to_eur(e.delta_native, e.currency, e.value_date) AS eur
                  FROM finance.savings_goal_reserve_entries e WHERE e.source_tx_id = ANY(p_tx_ids)
                  UNION ALL
                  SELECT t.savings_goal_id, t.account_id, t.amount, finance.fn_to_eur(t.amount, a.currency, t.transaction_date)
                  FROM finance.transactions t JOIN finance.accounts a ON a.id = t.account_id
                  WHERE t.id = ANY(p_tx_ids) AND t.savings_goal_id IS NOT NULL) x
            GROUP BY x.savings_goal_id, x.account_id
        )
        SELECT g.name AS goal_name, g.status, r.savings_goal_id, r.account_id,
               u.resulting, u.removed, u.unit, a.currency,
               finance.fn_account_label_of(r.account_id) AS account,
               -- fehlt nach dem Freien noch etwas, haelt es ein anderes Ziel, oder es ist ausgegeben (Depot: kein freier Saldo, NULL)
               -- (ein erfuelltes Ziel zaehlt im freien Saldo nicht mit, sein Rest steckt also schon darin; ein ueberplantes Konto
               -- hat einen negativen freien Saldo, auch der muss gedeckt sein)
               r.removed_native - CASE WHEN g.status = 'active' THEN COALESCE(s.share_native, 0) ELSE 0 END - f.free AS short
        FROM rev r
        JOIN finance.savings_goals g ON g.id = r.savings_goal_id
        JOIN finance.accounts a ON a.id = r.account_id
        LEFT JOIN finance.savings_goal_account_share s ON s.goal_id = r.savings_goal_id AND s.account_id = r.account_id
        CROSS JOIN LATERAL (SELECT finance.fn_account_free_balance(r.account_id) AS free) f
        -- eine Waehrung fuer Pruefung und Rat: die des Kontos (in EUR ginge es nach einer Kursaenderung nicht auf), im Depot EUR
        CROSS JOIN LATERAL (SELECT COALESCE(s.share_native, 0) - r.removed_native AS resulting, r.removed_native AS removed, a.currency AS unit WHERE f.free IS NOT NULL
                            UNION ALL SELECT COALESCE(s.share_eur, 0) - r.removed, r.removed, 'EUR' WHERE f.free IS NULL) u
        WHERE g.status <> 'cancelled' AND u.removed > 0
    LOOP
        IF v_bad.resulting < -0.005 THEN
            SELECT COALESCE(sum(o.share), 0) AS total,
                   string_agg('"' || o.name || '" there to ' || round(GREATEST(o.upto - v_bad.short, 0), 2) || ' ' || v_bad.currency, ' and of ' ORDER BY o.upto)
                       FILTER (WHERE o.upto - o.share < v_bad.short) AS steps
              INTO v_other
            FROM (SELECT g.name, s.share_native AS share, sum(s.share_native) OVER (ORDER BY s.share_native DESC, s.goal_id) AS upto
                    FROM finance.savings_goal_account_share s JOIN finance.savings_goals g ON g.id = s.goal_id
                   WHERE v_bad.short > 0 AND s.account_id = v_bad.account_id AND s.goal_id <> v_bad.savings_goal_id
                     AND s.goal_status = 'active' AND s.share_native > 0) o;
            SELECT * INTO v_ref FROM finance.transactions t WHERE t.id = ANY(p_tx_ids)
            ORDER BY (t.account_id = v_bad.account_id) DESC, t.transaction_date DESC, t.created_at DESC, t.id DESC LIMIT 1;
            SELECT COALESCE(-sum(t.amount), 0) INTO v_own
            FROM finance.transactions t
            WHERE t.account_id = v_bad.account_id AND t.amount < 0 AND t.id <> ALL(p_tx_ids)
              AND (t.transaction_date, t.created_at, t.id) > (v_ref.transaction_date, v_ref.created_at, v_ref.id)
              AND (t.savings_goal_id = v_bad.savings_goal_id
                   OR EXISTS (SELECT 1 FROM finance.savings_goal_reserve_entries e WHERE e.source_tx_id = t.id AND e.delta_native < 0
                                 AND e.savings_goal_id = v_bad.savings_goal_id AND e.account_id = v_bad.account_id));
            IF v_bad.short > v_other.total + v_own THEN
                RETURN jsonb_build_object('ok', false,
                    'reason', 'Part of this money already left savings goal "' || v_bad.goal_name || '" and was spent from "' || v_bad.account
                           || '", so its reserve there cannot be restored. Nothing was changed. The way out, only if the user agrees: cancel savings goal "'
                           || v_bad.goal_name || '" (tool_close_savings_goal, outcome cancelled), void this booking, then re-open the goal (tool_set_savings_goal, status active)'
                           || CASE WHEN v_bad.status = 'completed' THEN ' and complete it again (tool_close_savings_goal, outcome completed)' ELSE '' END
                           || CASE WHEN EXISTS (SELECT 1 FROM finance.savings_goals g WHERE g.status = 'active' AND g.id <> v_bad.savings_goal_id AND finance.fn_name_matches(g.name, v_bad.goal_name, false))
                                   THEN '. IMPORTANT: another active goal has the same name and would be cancelled instead - first rename that one (tool_set_savings_goal, new_name)' ELSE '' END
                           || '. Tell the user all steps and the side effects before you start: cancelling ends its monthly rate and unlinks its savings plans; when it is '
                           || 're-opened, the rate starts again from that day, and the savings plans have to be linked again (link_savings_plan_name).',
                    'savings_goal_id', v_bad.savings_goal_id, 'resulting_reserve', round(v_bad.resulting, 2));
            END IF;
            -- war es eine Buchung, die das Geld weiterbewegt hat, muss sie zuerst zurueck; nach einer reinen Zuordnung reicht die Reserve,
            -- ausser es fehlt Geld auf dem Konto, das die anderen Ziele nicht halten: dann zaehlen nur Buchungen
            SELECT * INTO v_out FROM (
                SELECT t.id AS tx_id, t.amount, t.transaction_date AS d, t.created_at
                FROM finance.transactions t
                WHERE t.savings_goal_id = v_bad.savings_goal_id AND t.account_id = v_bad.account_id AND t.amount < 0 AND t.id <> ALL(p_tx_ids)
                  AND (t.transaction_date, t.created_at, t.id) > (v_ref.transaction_date, v_ref.created_at, v_ref.id)
                UNION ALL
                SELECT e.source_tx_id, e.delta_native, e.value_date, e.created_at
                FROM finance.savings_goal_reserve_entries e LEFT JOIN finance.transactions t ON t.id = e.source_tx_id
                WHERE e.savings_goal_id = v_bad.savings_goal_id AND e.account_id = v_bad.account_id AND e.delta_native < 0
                  AND (e.kind = 'manual' OR e.source_tx_id <> ALL(p_tx_ids))
                  AND (t.id IS NULL OR (t.transaction_date, t.created_at, t.id) > (v_ref.transaction_date, v_ref.created_at, v_ref.id))) x
            ORDER BY (x.tx_id IS NULL AND COALESCE(v_bad.short, 0) > v_other.total), x.d DESC, x.created_at DESC, x.tx_id DESC NULLS LAST LIMIT 1;
            IF v_out.tx_id IS NOT NULL THEN
                RETURN jsonb_build_object('ok', false,
                    'reason', 'This money already left savings goal "' || v_bad.goal_name || '" on "' || v_bad.account || '" again: '
                           || to_char(abs(v_out.amount), 'FM999999990D00') || ' ' || v_bad.currency || ' on ' || v_out.d || ' (transaction id ' || v_out.tx_id
                           || '). Void that later booking first, then this one. Tell the user both steps before you start. Nothing was changed.',
                    'later_transaction_id', v_out.tx_id, 'savings_goal_id', v_bad.savings_goal_id, 'resulting_reserve', round(v_bad.resulting, 2));
            END IF;
            RETURN jsonb_build_object('ok', false,
                'reason', 'Voiding this booking would make the reserve of savings goal "' || v_bad.goal_name
                       || '" negative (' || round(v_bad.resulting, 2) || ' ' || v_bad.unit || ') because that reserve was already '
                       || 'released. '
                       || CASE WHEN v_bad.status <> 'active' THEN 'That goal is ' || v_bad.status || ': re-open "' || v_bad.goal_name
                              || '" first (tool_set_savings_goal, status active). ' ELSE '' END
                       || CASE WHEN v_other.steps IS NOT NULL THEN
                              'The money on "' || v_bad.account || '" is now earmarked for another goal, so ask the user first; if they agree, lower the earmark of '
                              || v_other.steps || ', then restore'
                          ELSE 'Restore' END
                       || ' the reserve of "' || v_bad.goal_name || '" on "' || v_bad.account || '"'
                       || ' to ' || round(v_bad.removed, 2) || ' ' || v_bad.unit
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
