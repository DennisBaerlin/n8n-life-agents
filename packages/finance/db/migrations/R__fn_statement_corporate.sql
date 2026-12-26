-- ============================================================
-- fn_statement_corporate (READ, STABLE, Hilfs-fn von fn_statement_prepare) -- Stornos und Kapitalmassnahmen einer Bank-Datei
--   Laeuft vor der Zuordnung der Zeilen und ruft dafuer fn_statement_trades_booked und fn_statement_replace_shares selbst auf.
--   Storno: hebt sich mit seinem Original auf, beide Zeilen werden kind corporate. Steht das Original schon als Buchung da (und keine
--   andere Zeile der Datei deckt sie), bleibt es erfasst und die Karte bittet, es zurueckzunehmen.
--   Kapitalmassnahme: Summe je Tag, Art und ISIN; ein Storno zaehlt am Tag seines Originals und hebt es so auf. Gebucht wird nur mit
--   Beweis, ein Zweifel haelt nie den ganzen Auszug auf:
--     * SPLIT unter derselben ISIN: Bestand davor und Aenderung ergeben genau ein uebliches Verhaeltnis (fn_split_ratio). Ergibt auch
--       der Bestand ohne die Aenderung eines, koennte der Split schon eingerechnet sein: nur nennen.
--     * SPLIT, ISIN_CHANGE, MERGER mit alter und neuer ISIN: die Bank nimmt genau den ganzen Bestand weg, die neue ISIN fehlt im Depot.
--     * SPIN_OFF, UNBUNDLING: neue Stuecke einer ISIN, die noch nicht im Depot ist, bei genau einem Wertpapier-Depot.
--   Bestand davor = Buchungen vor dem Tag, mit den Stueckzahlen der Bank (share_changes), und die Zeilen dieser Datei vor dem Tag, die
--   wirklich gebucht werden. Passt mit den uebrigen ein anderes Verhaeltnis: nur nennen.
--   Sonst nur nennen, Grund auf der Karte: already (fn_corporate_action_repeat, oder die neue ISIN ist schon da, und die Stuecke der Bank
--   stimmen mit der Buchung ueberein), undo (die Bank storniert eine eingetragene Massnahme: erst zuruecknehmen), takeover (bis zur
--   Bestandsuebernahme), unclear (alles andere, auch eine Geldzeile dazu: Barausgleich).
--   Umleitung: Zeilen unter einer frueheren oder kuenftigen ISIN bekommen die ISIN, die die Position heute hat; eine Massnahme, die nur
--   genannt wird, leitet nichts um.
--   Gesperrt (blocked corporate_action_after): Kauf, Verkauf oder Ertrag aus der Zeit vor einer Massnahme. Seine Stueckzahl gilt nicht mehr.
--   corporate_action_named: die Massnahme steht nur in der Datei und wird nicht gebucht.
--   Eintrag nach, Bankzeile vor einem Split: Steht der Split schon da, wandert beim Buchen nur das Datum (fn_statement_redate), die
--   Stueckzahl bleibt, und die Karte bittet, sie zu pruefen. Steht er in dieser Datei, wird er nur genannt.
--   Eingabe: p_account (Verrechnungskonto), p_rows (alle Zeilen), p_lines (Zeilen, die der Monats-Check bucht), p_cut.
--   Rueckgabe: {lines, pairs, share_changes, actions[] (Eingabe fuer fn_statement_book_corporate), covered (pairs + gesperrte Zeilen,
--   fuer fn_statement_lines_covered), handled[] (row_no, nicht mehr unter den unbekannten Zeilen), card[]}.
--   Tests: tests/db/finance/test_bank_statement_corporate.sql, test_prop_statement_corporate_vs_bank.sql, test_bank_statement_cancelled_trades.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_corporate(p_account int, p_rows jsonb, p_lines jsonb, p_cut date)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_rows   JSONB := p_rows;
    v_lines  JSONB := p_lines;
    v_days   INT   := core.fn_config_require('finance', 'finance', 'corporate_action_repeat_days')::int;
    v_base   JSONB;               -- Umleitung aus gebuchten Massnahmen
    v_map    JSONB;
    v_r      JSONB;               -- umgeleitete Zeilen
    v_l      JSONB;
    v_pairs  JSONB;
    v_shch   JSONB;
    v_c      RECORD;
    v_ev     JSONB;               -- Vorgaenge {d, base, old, new, rows, bad} in Datums-Folge
    v_e      JSONB;
    v_h      finance.depot_holdings%ROWTYPE;
    v_isin   TEXT;
    v_day    DATE;
    v_no     JSONB := '{}'::jsonb;   -- Vorgaenge, die feststehen {Tag+ISIN: Grund}: nur nennen, keine Umleitung
    v_again  BOOLEAN;
    v_held   NUMERIC;
    v_after  NUMERIC;
    v_ratio  NUMERIC[];
    v_why    TEXT;
    v_depot  INT;                 -- das eine Wertpapier-Depot des Kontos, NULL = keines oder mehrere
    v_rep    INT;                 -- gleiche Massnahme, die schon dasteht
    v_left   NUMERIC;             -- Stuecke vor dem Tag, die diese Datei nicht bucht
    v_net    NUMERIC;
    v_min    NUMERIC;
    v_acts   JSONB;
    v_named  JSONB;
    v_block  JSONB;
    v_hand   JSONB := '[]'::jsonb;
    v_done   JSONB := '[]'::jsonb;
BEGIN
    SELECT CASE WHEN count(*) = 1 THEN min(d.id) END INTO v_depot FROM finance.accounts d
    WHERE d.settlement_account_id = p_account AND d.status = 'active' AND d.account_type::text = 'stocks_depot';
    SELECT COALESCE(jsonb_object_agg(i.isin, m.cur), '{}'::jsonb) INTO v_base
    FROM (SELECT DISTINCT upper(e->>'isin') AS isin FROM jsonb_array_elements(p_rows) e
          WHERE e->>'kind' IN ('buy', 'sell', 'dividend', 'reward') AND e->>'isin' IS NOT NULL) i
    CROSS JOIN LATERAL (SELECT min(upper(finance.fn_current_isin(d.id, i.isin))) FILTER (WHERE upper(finance.fn_current_isin(d.id, i.isin)) <> i.isin) AS cur
                        FROM finance.accounts d WHERE d.settlement_account_id = p_account AND d.status = 'active') m
    WHERE m.cur IS NOT NULL AND finance.fn_statement_holding(p_account, i.isin, NULL) IS NOT NULL
      AND NOT EXISTS (SELECT 1 FROM finance.depot_holdings h JOIN finance.accounts d ON d.id = h.account_id
                      WHERE d.settlement_account_id = p_account AND d.status = 'active' AND upper(h.isin) = i.isin);

    -- ---------- Stornos von Kauf und Verkauf ----------
    v_block := finance.fn_statement_cancelled(p_rows);
    IF jsonb_array_length(v_block) > 0 THEN
        -- ein Storno nach dem Zeitraum gehoert in die naechste Datei: bis dahin ist der Kauf gebucht
        SELECT COALESCE(jsonb_agg(c), '[]'::jsonb) INTO v_block FROM jsonb_array_elements(v_block) c
        WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(p_lines) l WHERE l->'row_no' = c->'cancel')
           OR NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_lines) l WHERE l->'row_no' = c->'origin');
        SELECT COALESCE(jsonb_agg(e), '[]'::jsonb) INTO v_rows FROM jsonb_array_elements(p_rows) e
        WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_block) c WHERE e->'row_no' IN (c->'cancel', c->'origin'));
        v_pairs := finance.fn_statement_trades_booked(p_account, finance.fn_statement_map_isin(v_rows, v_base), p_lines, p_cut);
        SELECT finance.fn_statement_trades_booked(p_account, finance.fn_statement_map_isin(COALESCE(jsonb_agg(e), '[]'::jsonb), v_base), p_lines, p_cut) INTO v_shch
        FROM jsonb_array_elements(p_rows) e WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(v_block) c WHERE e->'row_no' = c->'origin');
        FOR v_c IN SELECT c->'cancel' AS cancel, c->'origin' AS origin,
                          EXISTS (SELECT 1 FROM jsonb_array_elements(v_shch) b WHERE b->'row_no' = c->'origin'
                                    AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_pairs) q WHERE q->'transaction_id' = b->'transaction_id')) AS booked,
                          EXISTS (SELECT 1 FROM jsonb_array_elements(p_lines) l WHERE l->'row_no' = c->'cancel') AS here,
                          EXISTS (SELECT 1 FROM jsonb_array_elements(p_lines) l WHERE l->'row_no' = c->'origin') AS both_here
                   FROM jsonb_array_elements(v_block) c LOOP
            IF v_c.booked THEN
                v_rows := v_rows || (SELECT jsonb_agg(e) FROM jsonb_array_elements(p_rows) e WHERE e->'row_no' = v_c.origin);
            END IF;
            CONTINUE WHEN NOT v_c.here OR NOT (v_c.booked OR v_c.both_here);
            v_hand := v_hand || jsonb_build_array(v_c.cancel);
            SELECT jsonb_agg(CASE WHEN l->'row_no' = v_c.cancel OR (l->'row_no' = v_c.origin AND NOT v_c.booked)
                                  THEN l || '{"kind":"corporate"}'::jsonb ELSE l END ORDER BY o)
            INTO v_lines FROM jsonb_array_elements(v_lines) WITH ORDINALITY AS x(l, o);
            IF v_c.booked THEN
                v_done := v_done || (SELECT jsonb_agg(jsonb_build_object('d', e->'date', 'name', COALESCE(e->>'name', e->>'isin', e->>'symbol'),
                                                                         'what', 'finance.value.corporate_cancelled', 'why', 'cancelled'))
                                     FROM jsonb_array_elements(p_rows) e WHERE e->'row_no' = v_c.cancel);
            END IF;
        END LOOP;
    END IF;

    -- ---------- Vorgaenge: je Tag, Art und ISIN die Summe der Stuecke ----------
    WITH roh AS (
        SELECT (e->>'date')::date AS d, regexp_replace(e->>'type', '_CANCELLED$', '') AS base, e->>'type' LIKE '%_CANCELLED' AS st, upper(e->>'isin') AS isin,
               e->>'name' AS name, (e->>'shares_signed')::numeric AS n, e->'row_no' AS no, (e->>'cash_amount')::numeric AS cash,
               EXISTS (SELECT 1 FROM jsonb_array_elements(p_lines) l WHERE l->'row_no' = e->'row_no') AS here
        FROM jsonb_array_elements(p_rows) e
        WHERE e->>'category' = 'CORPORATE_ACTION' AND e->>'kind' = 'unknown' AND e->>'isin' IS NOT NULL AND e->>'type' IS NOT NULL
    ), z AS (   -- ein Storno zaehlt am Tag seines Originals
        SELECT COALESCE(o.d, r.d) AS d, r.base, r.isin, r.name, r.n, r.no, r.cash, r.here, r.st, r.st AND r.here AND o.here IS NOT TRUE AS undo
        FROM roh r LEFT JOIN LATERAL (SELECT x.d, x.here FROM roh x WHERE r.st AND NOT x.st AND x.base = r.base AND x.isin = r.isin AND x.n = -r.n
                                      ORDER BY x.here DESC, abs(x.d - r.d), x.no LIMIT 1) o ON true
    ), g AS (
        SELECT d, base, isin, max(name) AS name, round(sum(n) FILTER (WHERE here), 8) AS net,
               COALESCE(jsonb_agg(no) FILTER (WHERE here AND cash = 0), '[]'::jsonb) AS nos,
               bool_or(n IS NULL OR NOT here) AS bad,   -- ohne Stueckzahl, oder ein Teil stand schon in einer frueheren Datei
               bool_or(undo) AS undo,                   -- storniert, was nicht in dieser Datei steht
               bool_or(st) AS st
        FROM z GROUP BY d, base, isin HAVING bool_or(here)
    ), t AS (
        SELECT d, base, count(*) FILTER (WHERE net < 0) AS n_old, count(*) FILTER (WHERE net > 0) AS n_new, bool_or(bad) AS bad, bool_or(undo) AS undo FROM g GROUP BY d, base
    )
    SELECT COALESCE((SELECT jsonb_agg(v ORDER BY v->>'d', v->>'base', v->>'isin') FROM (
               SELECT jsonb_build_object('d', g.d, 'base', g.base, 'isin', g.isin, 'name', g.name, 'net', g.net, 'rows', g.nos, 'bad', g.bad, 'undo', t.undo,
                          'pair', CASE WHEN t.n_old = 1 AND t.n_new = 1 AND g.base IN ('SPLIT', 'ISIN_CHANGE', 'MERGER') AND NOT t.bad
                                       THEN (SELECT jsonb_build_object('isin', x.isin, 'net', x.net, 'name', x.name, 'rows', x.nos)
                                             FROM g x WHERE x.d = g.d AND x.base = g.base AND sign(x.net) = -sign(g.net)) END) AS v
               FROM g JOIN t USING (d, base)
               WHERE (g.net <> 0 OR g.undo OR g.st) AND g.base IN ('SPLIT', 'ISIN_CHANGE', 'MERGER', 'SPIN_OFF', 'UNBUNDLING')) q), '[]'::jsonb),
           v_hand || COALESCE((SELECT jsonb_agg(n) FROM g, jsonb_array_elements(g.nos) n WHERE g.net = 0 AND NOT g.bad AND NOT g.undo), '[]'::jsonb)
    INTO v_ev, v_hand;
    -- Paar: beide Seiten einmal, die alte fuehrt; stehen beide ISIN im Depot, sind es zwei getrennte Vorgaenge am selben Tag
    SELECT COALESCE(jsonb_agg(CASE WHEN p.two THEN e - 'pair' ELSE e END ORDER BY o), '[]'::jsonb) INTO v_ev
    FROM jsonb_array_elements(v_ev) WITH ORDINALITY AS x(e, o)
    CROSS JOIN LATERAL (SELECT jsonb_typeof(e->'pair') = 'object' AND finance.fn_statement_holding(p_account, e->>'isin', NULL)
                               <> finance.fn_statement_holding(p_account, e->'pair'->>'isin', NULL) IS TRUE AS two) p
    WHERE p.two OR jsonb_typeof(e->'pair') IS DISTINCT FROM 'object' OR (e->>'net')::numeric < 0;

    SELECT COALESCE(jsonb_object_agg((e->>'d') || (e->>'isin'), 'undo'), '{}'::jsonb) INTO v_no FROM jsonb_array_elements(v_ev) e WHERE (e->>'undo')::boolean;

    LOOP
        v_again := false;
        v_acts  := '[]'::jsonb;
        v_named := v_done;
        v_map   := v_base;
        FOR v_e IN SELECT e FROM jsonb_array_elements(v_ev) e WHERE jsonb_typeof(e->'pair') = 'object' AND NOT v_no ? ((e->>'d') || (e->>'isin')) LOOP
            v_isin := upper((SELECT h.isin FROM finance.depot_holdings h WHERE h.id = finance.fn_statement_holding(p_account, v_e->'pair'->>'isin', NULL)));
            IF v_isin IS NOT NULL THEN   -- von Hand geaendert oder schon gebucht: die alte ISIN meint die neue Position
                v_map := v_map || jsonb_build_object(v_e->>'isin', v_isin);
            ELSE
                v_map := v_map || jsonb_build_object(v_e->'pair'->>'isin', COALESCE(v_map->>(v_e->>'isin'), v_e->>'isin'));
            END IF;
        END LOOP;
        v_r     := finance.fn_statement_map_isin(v_rows, v_map);
        v_l     := finance.fn_statement_map_isin(v_lines, v_map);
        v_pairs := finance.fn_statement_trades_booked(p_account, v_r, v_l, p_cut);
        -- die Aenderung der Bank zaehlt an ihrem Tag mit: ein Verkauf danach nennt neue Stuecke
        SELECT finance.fn_statement_replace_shares(p_account, v_pairs, v_l || COALESCE(jsonb_agg(jsonb_build_object('kind', 'corporate_action', 'date', e->'d',
                   'isin', COALESCE(v_map->>(e->>'isin'), e->>'isin'), 'shares', (e->>'net')::numeric + COALESCE((e->'pair'->>'net')::numeric, 0))), '[]'::jsonb))
        INTO v_shch FROM jsonb_array_elements(v_ev) e
        WHERE NOT EXISTS (SELECT 1 FROM finance.corporate_actions c   -- schon eingetragen: steht in den Buchungen
                          WHERE c.holding_id = finance.fn_statement_holding(p_account, COALESCE(v_map->>(e->>'isin'), e->>'isin'), NULL)
                            AND abs(c.action_date - (e->>'d')::date) <= v_days);
        SELECT COALESCE(jsonb_agg(l->'row_no'), '[]'::jsonb) INTO v_block
        FROM jsonb_array_elements(v_l) l
        WHERE l->>'kind' IN ('buy', 'sell', 'reward')
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_pairs) b WHERE b->'row_no' = l->'row_no')
          AND (finance.fn_corporate_action_guard(finance.fn_statement_holding(p_account, l->>'isin', l->>'symbol'), (l->>'booking_date')::date) IS NOT NULL
               OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_ev) e
                          WHERE (e->>'d')::date > (l->>'booking_date')::date AND (e->>'d')::date <= (l->>'date')::date
                            AND l->>'isin' IN (COALESCE(v_map->>(e->>'isin'), e->>'isin'), COALESCE(v_map->>(e->'pair'->>'isin'), e->'pair'->>'isin'))));

        FOR v_e IN SELECT e FROM jsonb_array_elements(v_ev) e LOOP
            v_day  := (v_e->>'d')::date;
            v_isin := COALESCE(v_map->>(v_e->>'isin'), v_e->>'isin');
            v_h    := NULL;
            SELECT * INTO v_h FROM finance.depot_holdings WHERE id = finance.fn_statement_holding(p_account, v_isin, NULL);
            -- Bestand davor: nur was wirklich gebucht ist oder wird; v_min = tiefster Stand unterwegs
            WITH l AS (
                SELECT (e->>'date')::date AS d, CASE WHEN e->>'kind' = 'sell' THEN -1 ELSE 1 END * (e->>'shares')::numeric AS n,
                       NOT v_block @> jsonb_build_array(e->'row_no') AND NOT finance.fn_statement_trade_unbookable(e) AND COALESCE(v_h.id, v_depot) IS NOT NULL AS ok
                FROM jsonb_array_elements(v_l) e
                WHERE e->>'kind' IN ('buy', 'sell', 'reward') AND e->>'isin' = v_isin AND LEAST((e->>'date')::date, (e->>'booking_date')::date) < v_day
                  AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_pairs) b WHERE b->'row_no' = e->'row_no')
                  AND (v_h.id IS NULL OR finance.fn_holding_takeover_reason(v_h.id, e->>'kind', (e->>'booking_date')::date) IS NULL)
            ), b AS (
                SELECT t.transaction_date AS d, t.shares AS n FROM finance.transactions t WHERE t.holding_id = v_h.id AND t.transaction_date < v_day AND t.shares IS NOT NULL
                UNION ALL SELECT (c->>'date')::date, (c->>'new')::numeric - (c->>'old')::numeric FROM jsonb_array_elements(v_shch) c
                          WHERE (c->>'ok')::boolean AND (c->>'holding_id')::int = v_h.id AND (c->>'date')::date < v_day
                UNION ALL SELECT l.d, l.n FROM l WHERE l.ok AND l.d < v_day
                UNION ALL SELECT (a->>'date')::date, (a->>'shares')::numeric FROM jsonb_array_elements(v_acts) a WHERE a->>'isin' = v_isin
            )
            SELECT COALESCE((SELECT sum(b.n) FROM b), 0), (SELECT min(x.run) FROM (SELECT sum(sum(b.n)) OVER (ORDER BY b.d) AS run FROM b GROUP BY b.d) x),
                   COALESCE((SELECT sum(l.n) FROM l WHERE NOT l.ok OR l.d >= v_day), 0)
            INTO v_held, v_min, v_left;
            v_net   := (v_e->>'net')::numeric;
            v_rep   := finance.fn_corporate_action_repeat(v_h.id, CASE WHEN v_e->>'base' = 'SPLIT' THEN 'split' WHEN v_e->>'base' IN ('SPIN_OFF', 'UNBUNDLING') THEN 'spin_off' ELSE 'isin_change' END,
                           v_day, CASE WHEN v_e->>'base' = 'SPLIT' THEN 2 ELSE (v_e->'pair'->>'net')::numeric END, CASE WHEN v_e->>'base' = 'SPLIT' THEN 1 ELSE -v_net END, v_isin, v_h.id);
            v_after := NULL;
            v_ratio := NULL;
            -- Buchung und Storno in dieser Datei: es bleibt nichts, ausser hier steht die Massnahme schon
            CONTINUE WHEN v_net = 0 AND NOT (v_e->>'undo')::boolean AND (v_rep IS NULL OR v_h.id IS NULL);
            v_why := CASE
                WHEN v_net = 0 AND NOT (v_e->>'undo')::boolean THEN 'undo'
                WHEN v_no->>((v_e->>'d') || (v_e->>'isin')) <> 'undo' THEN v_no->>((v_e->>'d') || (v_e->>'isin'))
                -- die Bank hat storniert, was hier schon steht (oder danach neu gebucht): erst zuruecknehmen
                WHEN (v_no ? ((v_e->>'d') || (v_e->>'isin')) OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_named) a WHERE a->>'isin' = v_isin AND a->>'why' = 'undo'))
                     AND EXISTS (SELECT 1 FROM finance.corporate_actions c WHERE c.holding_id = v_h.id AND c.action_date <= v_day + v_days) THEN 'undo'
                WHEN v_no ? ((v_e->>'d') || (v_e->>'isin')) THEN 'unclear'
                -- schon da nur, wenn auch die Stuecke passen: mit einer gebuchten Massnahme, oder die Kennung ist von Hand gewechselt
                WHEN v_rep IS NOT NULL THEN CASE WHEN round((SELECT sum(t.shares) FROM finance.transactions t WHERE t.holding_id = v_h.id
                              AND t.group_id = (SELECT x.group_id FROM finance.transactions x WHERE x.id = v_rep)) - v_net - COALESCE((v_e->'pair'->>'net')::numeric, 0), 5) = 0
                         THEN 'already' ELSE 'unclear' END
                WHEN jsonb_typeof(v_e->'pair') = 'object' AND v_h.id = finance.fn_statement_holding(p_account, v_e->'pair'->>'isin', NULL)
                    THEN CASE WHEN v_net + (v_e->'pair'->>'net')::numeric = 0 THEN 'already' ELSE 'unclear' END
                -- eine Geldzeile dazu (Barausgleich, Abfindung): aus den Stuecken allein folgt dann kein Verhaeltnis
                WHEN v_e->>'base' NOT IN ('SPIN_OFF', 'UNBUNDLING') AND EXISTS (SELECT 1 FROM jsonb_array_elements(p_rows) r WHERE (r->>'cash_amount')::numeric <> 0 AND r->>'kind' NOT IN ('buy', 'sell', 'dividend', 'reward', 'tax')
                               AND upper(r->>'isin') IN (v_e->>'isin', v_e->'pair'->>'isin') AND abs((r->>'date')::date - v_day) <= v_days) THEN 'unclear'
                -- dieselbe ISIN in zwei Depots: welche Stuecke meint die Bank?
                WHEN (SELECT count(*) FROM finance.depot_holdings h JOIN finance.accounts d ON d.id = h.account_id
                      WHERE d.settlement_account_id = p_account AND d.status = 'active' AND upper(h.isin) = v_isin AND h.shares <> 0) > 1 THEN 'unclear'
                WHEN v_min < 0 THEN 'unclear'
                WHEN (v_e->>'bad')::boolean THEN 'unclear'
                WHEN v_h.id IS NOT NULL AND finance.fn_holding_takeover_reason(v_h.id, 'buy', v_day) IS NOT NULL THEN 'takeover'
                WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(v_acts) a WHERE a->>'isin' = v_isin AND v_day - (a->>'date')::date <= v_days) THEN 'unclear'
                WHEN finance.fn_corporate_action_guard(v_h.id, v_day, '{}', true) IS NOT NULL THEN 'unclear'
                -- ein Kauf, den die Bank vor und der Eintrag nach diesem Tag fuehrt (oder umgekehrt): in alten oder neuen Stuecken?
                WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(v_pairs) b JOIN jsonb_array_elements(v_r) l ON l->'row_no' = b->'row_no'
                             WHERE l->>'isin' = v_isin AND l->>'kind' <> 'dividend' AND ((l->>'date')::date < v_day) <> ((b->>'tx_date')::date < v_day)) THEN 'unclear' END;
            IF v_why IS NULL AND v_e->>'base' IN ('SPIN_OFF', 'UNBUNDLING') THEN
                v_after := (v_e->>'net')::numeric;
                IF v_h.id IS NOT NULL OR v_held <> 0 OR v_depot IS NULL OR v_after < 0 OR v_e->>'name' IS NULL
                   -- im Chat ohne ISIN eingetragen: womoeglich dieselbe Tochter
                   OR EXISTS (SELECT 1 FROM finance.corporate_actions c JOIN finance.depot_holdings h ON h.id = c.holding_id
                              WHERE h.account_id = v_depot AND h.isin IS NULL AND c.kind = 'spin_off' AND abs(c.action_date - v_day) <= v_days)
                   -- eine neue Aktie kann davor nicht bewegt worden sein
                   OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_ev) x WHERE x->>'d' < v_e->>'d' AND v_isin IN (x->>'isin', x->'pair'->>'isin'))
                   OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_ev) x WHERE x->'d' = v_e->'d' AND x->'base' = v_e->'base' AND (x->>'net')::numeric < 0) THEN
                    v_why := 'unclear';
                END IF;
            ELSIF v_why IS NULL THEN
                IF v_held <= 0 THEN
                    v_why := 'unclear';
                ELSIF jsonb_typeof(v_e->'pair') = 'object' THEN
                    v_after := (v_e->'pair'->>'net')::numeric;
                    v_ratio := ARRAY[v_after, -(v_e->>'net')::numeric];
                    IF round(v_held + v_net, 6) <> 0 OR (v_ratio[1] <> v_ratio[2] AND finance.fn_split_ratio(v_ratio[2], v_ratio[1]) IS NULL) THEN v_why := 'unclear'; END IF;
                ELSE
                    v_ratio := CASE WHEN v_e->>'base' = 'SPLIT' THEN finance.fn_split_ratio(v_held, v_held + v_net) END;
                    v_after := round(v_held * v_ratio[1] / v_ratio[2], 8);
                    IF v_ratio IS NULL OR finance.fn_split_ratio(v_held - v_net, v_held) IS NOT NULL
                       -- mit den Stuecken davor, die diese Datei nicht bucht, ergibt sich ein anderes Verhaeltnis
                       OR (v_left <> 0 AND finance.fn_split_ratio(v_held + v_left, v_held + v_left + v_net) IS NOT NULL)
                       -- am selben Tag gehandelt: ob davor oder danach, zeigt die Datei nicht
                       OR EXISTS (SELECT 1 FROM finance.transactions t WHERE t.holding_id = v_h.id AND t.transaction_date = v_day AND t.shares IS NOT NULL)
                       OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_l) l WHERE l->>'kind' IN ('buy', 'sell', 'reward') AND l->>'isin' = v_isin AND (l->>'booking_date')::date = v_day) THEN
                        v_why := 'unclear';
                    END IF;
                END IF;
                IF v_why IS NULL AND EXISTS (SELECT 1 FROM (SELECT v_after + sum(t.shares) OVER (ORDER BY t.transaction_date, t.id) AS run
                                                            FROM finance.transactions t WHERE t.holding_id = v_h.id AND t.transaction_date >= v_day AND t.shares IS NOT NULL) s
                                             WHERE s.run < 0) THEN
                    v_why := 'unclear';
                END IF;
            END IF;

            IF v_why IS NOT NULL THEN
                v_named := v_named || jsonb_build_object('d', v_day, 'name', COALESCE(v_h.name, v_e->>'name', v_e->>'isin'), 'isin', v_isin, 'why', v_why, 'rows', v_e->'rows',
                    'pair_rows', v_e->'pair'->'rows', 'what', CASE WHEN v_e->>'base' = 'SPLIT' THEN 'finance.value.corporate_split'
                        WHEN v_e->>'base' IN ('SPIN_OFF', 'UNBUNDLING') THEN 'finance.value.corporate_spin_off' ELSE 'finance.value.corporate_isin_change' END);
                IF jsonb_typeof(v_e->'pair') = 'object' AND v_why <> 'already' AND NOT v_no ? ((v_e->>'d') || (v_e->>'isin')) THEN
                    v_no := v_no || jsonb_build_object((v_e->>'d') || (v_e->>'isin'), v_why);   -- ohne diese Umleitung noch einmal von vorn
                    v_again := true;
                    EXIT;
                END IF;
                CONTINUE;
            END IF;
            v_acts := v_acts || jsonb_build_object('kind', 'corporate_action', 'date', v_day, 'holding_id', v_h.id, 'depot_id', v_depot, 'isin', v_isin,
                'action', CASE WHEN v_ratio IS NULL THEN 'spin_off' WHEN v_e->>'base' = 'SPLIT' AND v_ratio[1] <> v_ratio[2] THEN 'split' ELSE 'isin_change' END,
                'name', COALESCE(v_h.name, v_e->>'name'), 'before', CASE WHEN v_ratio IS NOT NULL THEN v_held END, 'after', v_after,
                'shares', v_after - CASE WHEN v_ratio IS NULL THEN 0 ELSE v_held END, 'ratio_new', v_ratio[1], 'ratio_old', v_ratio[2],
                'new_isin', CASE WHEN v_ratio IS NULL THEN v_isin ELSE v_e->'pair'->>'isin' END,
                'new_name', CASE WHEN v_ratio IS NULL THEN v_e->>'name' ELSE v_e->'pair'->>'name' END,
                'rows', (v_e->'rows') || COALESCE(v_e->'pair'->'rows', '[]'::jsonb), 'amount', 0);
        END LOOP;
        EXIT WHEN NOT v_again;
    END LOOP;

    RETURN jsonb_build_object(
        'lines', (SELECT COALESCE(jsonb_agg(CASE WHEN v_block @> jsonb_build_array(l->'row_no') THEN l || jsonb_build_object('blocked',
                             -- steht die Massnahme schon da oder wird sie gleich eingetragen? Sonst nennt die Datei sie nur
                             CASE WHEN finance.fn_corporate_action_guard(finance.fn_statement_holding(p_account, l->>'isin', l->>'symbol'), (l->>'booking_date')::date) IS NOT NULL
                                    OR EXISTS (SELECT 1 FROM jsonb_array_elements(v_acts) a WHERE a->>'isin' = l->>'isin' AND (a->>'date')::date > (l->>'booking_date')::date)
                                  THEN 'corporate_action_after' ELSE 'corporate_action_named' END) ELSE l END ORDER BY o), '[]'::jsonb)
                  FROM jsonb_array_elements(v_l) WITH ORDINALITY AS x(l, o)),
        'pairs', v_pairs, 'share_changes', v_shch, 'actions', v_acts,
        'covered', v_pairs || (SELECT COALESCE(jsonb_agg(jsonb_build_object('row_no', n)), '[]'::jsonb) FROM jsonb_array_elements(v_block) n),
        'handled', v_hand || (SELECT COALESCE(jsonb_agg(n), '[]'::jsonb) FROM jsonb_array_elements(v_acts || v_named) a,
                                     jsonb_array_elements(COALESCE(a->'rows', '[]'::jsonb) || COALESCE(NULLIF(a->'pair_rows', 'null'::jsonb), '[]'::jsonb)) n),
        'card', COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_booked_over_split', 'params', jsonb_build_object(
                       'name', h.name, 'date', core.fn_ui_date(t.transaction_date), 'line', core.fn_ui_date((l->>'date')::date), 'split', core.fn_ui_date(c.day))) ORDER BY t.id)
                   FROM jsonb_array_elements(v_pairs) b
                   JOIN jsonb_array_elements(v_l) l ON l->'row_no' = b->'row_no' AND l->>'kind' <> 'dividend'
                   JOIN finance.transactions t ON t.id = (b->>'transaction_id')::int
                   JOIN finance.depot_holdings h ON h.id = t.holding_id
                   CROSS JOIN LATERAL (SELECT finance.fn_split_between(t.holding_id, (l->>'date')::date, t.transaction_date) AS day) c
                   WHERE c.day IS NOT NULL), '[]'::jsonb)
            || CASE WHEN jsonb_array_length(v_acts || v_named) = 0 THEN '[]'::jsonb ELSE
            jsonb_build_array(jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_corporate'))
            || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value', core.fn_ui_tpl(
                       CASE WHEN a->>'action' = 'spin_off' THEN 'finance.tpl.statement_corporate_new' ELSE 'finance.tpl.statement_corporate_row' END,
                       jsonb_build_object('name', a->>'name', 'date', core.fn_ui_date((a->>'date')::date),
                           'what', jsonb_build_object('kind', 'key', 'value', CASE WHEN a->>'action' = 'split' AND (a->>'after')::numeric < (a->>'before')::numeric THEN 'finance.value.corporate_merge'
                                       WHEN a->>'action' = 'split' THEN 'finance.value.corporate_split' WHEN a->>'action' = 'spin_off' THEN 'finance.value.corporate_spin_off'
                                       ELSE 'finance.value.corporate_isin_change' END),
                           'old', core.fn_ui_num((a->>'before')::numeric, 8), 'new', core.fn_ui_num((a->>'after')::numeric, 8)))) ORDER BY o)
                   FROM jsonb_array_elements(v_acts) WITH ORDINALITY AS x(a, o)), '[]'::jsonb)
            || CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(v_acts) a WHERE a->>'action' <> 'spin_off' AND a->'ratio_new' <> a->'ratio_old')
                    THEN jsonb_build_array(jsonb_build_object('kind', 'note', 'value', 'finance.note.corporate_price_follows')) ELSE '[]'::jsonb END
            || COALESCE((SELECT jsonb_agg(jsonb_build_object('kind', 'raw', 'value', core.fn_ui_tpl('finance.tpl.statement_corporate_named',
                       jsonb_build_object('name', a->>'name', 'date', core.fn_ui_date((a->>'d')::date), 'what', jsonb_build_object('kind', 'key', 'value', a->>'what'),
                           'why', jsonb_build_object('kind', 'key', 'value', CASE a->>'why' WHEN 'already' THEN 'finance.value.corporate_why_already'
                                      WHEN 'takeover' THEN 'finance.value.corporate_why_takeover' WHEN 'cancelled' THEN 'finance.value.corporate_why_cancelled'
                                      WHEN 'undo' THEN 'finance.value.corporate_why_undo'
                                      ELSE 'finance.value.corporate_why_unclear' END)))) ORDER BY o)
                   FROM jsonb_array_elements(v_named) WITH ORDINALITY AS x(a, o)), '[]'::jsonb) END);
END;
$$;

-- ============================================================
-- fn_statement_cancelled (READ, IMMUTABLE) -- stornierte Kaeufe und Verkaeufe der Bank-Datei mit ihrem Original paaren
--   Je Storno (TRADING BUY_CANCELLED/SELL_CANCELLED) genau eine Zeile derselben Art, ISIN, Stueckzahl und Hoehe: die am naechsten Tag,
--   bei Gleichstand die fruehere Zeile. Die Neubuchung bleibt so stehen.
--   Eingabe: p_rows (fn_bank_export_load). Rueckgabe: jsonb-Array {cancel, origin} (row_no).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_cancelled(p_rows jsonb)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_c    JSONB;
    v_no   INT;
    v_used INT[] := '{}';
    v_out  JSONB := '[]'::jsonb;
BEGIN
    FOR v_c IN SELECT e FROM jsonb_array_elements(p_rows) e
               WHERE e->>'category' = 'TRADING' AND e->>'type' IN ('BUY_CANCELLED', 'SELL_CANCELLED')
               ORDER BY e->>'date', (e->>'row_no')::int LOOP
        SELECT (r->>'row_no')::int INTO v_no
        FROM jsonb_array_elements(p_rows) r
        WHERE r->>'kind' = lower(split_part(v_c->>'type', '_', 1)) AND COALESCE(r->>'isin', r->>'symbol') = COALESCE(v_c->>'isin', v_c->>'symbol')
          AND r->'shares' = v_c->'shares' AND r->'gross' = v_c->'gross' AND (r->>'row_no')::int <> ALL (v_used)
        ORDER BY abs((r->>'date')::date - (v_c->>'date')::date), (r->>'row_no')::int LIMIT 1;
        CONTINUE WHEN NOT FOUND;
        v_used := v_used || v_no;
        v_out  := v_out || jsonb_build_object('cancel', v_c->'row_no', 'origin', v_no);
    END LOOP;
    RETURN v_out;
END;
$$;

-- ============================================================
-- fn_statement_map_isin (READ, IMMUTABLE, Hilfs-fn von fn_statement_corporate) -- Wertpapier-Zeilen auf die ISIN ihrer Position fuehren
--   Eingabe: p_rows, p_map {ISIN der Datei: ISIN der Position}. Rueckgabe: p_rows in gleicher Folge.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_map_isin(p_rows jsonb, p_map jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(jsonb_agg(CASE WHEN e->>'kind' IN ('buy', 'sell', 'dividend', 'reward') AND p_map ? upper(e->>'isin')
                                   THEN e || jsonb_build_object('isin', p_map->>upper(e->>'isin')) ELSE e END ORDER BY o), '[]'::jsonb)
    FROM jsonb_array_elements(p_rows) WITH ORDINALITY AS x(e, o);
$$;

-- ============================================================
-- fn_statement_holding (READ) -- die Position eines Verrechnungskontos zu ISIN oder Symbol, auch unter einer frueheren ISIN
--   Eingabe: p_account (Verrechnungskonto), p_isin, p_symbol (nur ohne ISIN). Rueckgabe: holding_id | NULL.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_holding(p_account int, p_isin text, p_symbol text)
RETURNS int LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT min(h.id) FROM finance.depot_holdings h JOIN finance.accounts d ON d.id = h.account_id
            WHERE d.settlement_account_id = p_account AND d.status = 'active'
              AND (upper(h.isin) = upper(finance.fn_current_isin(d.id, p_isin))
                   OR (p_isin IS NULL AND h.isin IS NULL AND upper(h.symbol) = upper(p_symbol))));
END;
$$;
