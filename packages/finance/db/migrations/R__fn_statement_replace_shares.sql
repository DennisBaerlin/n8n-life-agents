-- ============================================================
-- fn_statement_replace_shares (READ, STABLE, RAISE-frei) -- fuer welche schon gebuchten Kaeufe gilt die genaue Stueckzahl der Bank-Datei?
--   Der Betrag stimmt, die Stueckzahl ist geschaetzt (Sparplan) oder von Hand gerundet. Nur Zeilen dieses Auszugs, nur ohne Zweifel am
--   Paar (doubt_rows) und nie eine Bestandsuebernahme oder ein Kauf aus einem Import.
--   ok = mit den neuen Zahlen reicht der Bestand an jedem Tag fuer alles, was verkauft ist und was die Datei noch verkauft (bis auf eine
--   letzte Stelle je Zugang, die fn_statement_sell_all ausgleicht; ein Tag, der schon vorher nicht aufging, darf nur nicht schlechter
--   werden), und kein von Hand gerundeter Verkauf haengt an der Position (sonst bliebe ein Rest stehen). Sonst bleibt jede Stueckzahl
--   der Position.
--   split = ein Split nach dem Kauf hat mit der alten Zahl gerechnet: sie bleibt.
--   Eingabe: p_account (Verrechnungskonto), p_pairs (fn_statement_trades_booked), p_lines (Zeilen, die der Monats-Check bucht;
--   kind corporate_action = ein Split dieser Datei, shares = Stueck-Aenderung der Bank mit Vorzeichen, zaehlt an seinem Tag).
--   Rueckgabe: jsonb-Array {transaction_id, holding_id, name, date, old, new, estimated, split, ok}, Zugaenge zuerst.
--   Tests: tests/db/finance/test_fn_statement_trades_booked.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_replace_shares(p_account int, p_pairs jsonb, p_lines jsonb)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    WITH paar AS (
        SELECT t.id, t.holding_id, t.category::text AS kind, t.transaction_date AS d, t.shares, round((b->>'shares')::numeric, 8) AS bank,
               t.shares_estimated AS est, t.unit_price, t.bank_statement_id, t.group_id, b
        FROM jsonb_array_elements(p_pairs) b JOIN finance.transactions t ON t.id = (b->>'transaction_id')::int
        WHERE t.category::text IN ('buy', 'sell')
    ), c AS (
        SELECT p.id, p.holding_id, p.d, p.shares AS old, p.bank AS new, p.est
        FROM paar p
        WHERE p.kind = 'buy' AND p.bank > 0 AND p.shares <> p.bank AND p.bank_statement_id IS NULL AND p.unit_price IS NULL
          AND jsonb_typeof(p.b->'doubt_rows') IS DISTINCT FROM 'array'
          AND EXISTS (SELECT 1 FROM jsonb_array_elements(p_lines) l WHERE l->'row_no' = p.b->'row_no')
          AND NOT EXISTS (SELECT 1 FROM finance.transactions g WHERE g.group_id = p.group_id AND g.category::text = 'position_takeover')
    ), bew AS (   -- jede Bewegung der Position, bisher und mit den neuen Zahlen; gebucht oder erst durch diese Datei
        SELECT t.holding_id, t.transaction_date AS d, t.shares AS alt, COALESCE(c.new, t.shares) AS neu
        FROM finance.transactions t LEFT JOIN c ON c.id = t.id WHERE t.holding_id IN (SELECT x.holding_id FROM c x) AND t.shares <> 0
        UNION ALL
        SELECT h.id, (l->>'date')::date, z.st, z.st
        FROM jsonb_array_elements(p_lines) l
        JOIN finance.depot_holdings h ON upper(h.isin) = upper(l->>'isin') OR (l->>'isin' IS NULL AND h.isin IS NULL AND upper(h.symbol) = upper(l->>'symbol'))
        JOIN finance.accounts d ON d.id = h.account_id AND d.settlement_account_id = p_account AND d.status = 'active'
        CROSS JOIN LATERAL (SELECT CASE WHEN l->>'kind' = 'sell' THEN -1 ELSE 1 END * (l->>'shares')::numeric AS st) z
        WHERE l->>'kind' IN ('buy', 'sell', 'reward', 'corporate_action')
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_pairs) b WHERE b->'row_no' = l->'row_no')
    ), tag AS (
        SELECT holding_id, sum(sum(alt)) OVER w AS alt, sum(sum(neu)) OVER w AS neu, sum(count(*) FILTER (WHERE neu > 0)) OVER (PARTITION BY holding_id) AS zugaenge
        FROM bew GROUP BY holding_id, d WINDOW w AS (PARTITION BY holding_id ORDER BY d)
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object('transaction_id', c.id, 'holding_id', c.holding_id, 'name', h.name, 'date', c.d, 'old', c.old,
               'new', c.new, 'estimated', c.est, 'split', x.split,
               'ok', NOT x.split AND h.shares + (SELECT sum(k.new - k.old) FROM c k WHERE k.holding_id = c.holding_id) >= 0
                     AND NOT EXISTS (SELECT 1 FROM tag g WHERE g.holding_id = c.holding_id AND g.neu < g.alt
                                     AND g.neu * 10 ^ scale(h.shares::numeric(18,8)) < - g.zugaenge)
                     AND NOT EXISTS (SELECT 1 FROM paar s WHERE s.holding_id = c.holding_id AND s.kind = 'sell' AND abs(s.shares) <> s.bank))
               ORDER BY c.new < c.old, c.id), '[]'::jsonb)
    FROM c JOIN finance.depot_holdings h ON h.id = c.holding_id
    CROSS JOIN LATERAL (SELECT finance.fn_corporate_action_guard(c.holding_id, c.d) IS NOT NULL AS split) x;
$$;

-- ============================================================
-- fn_statement_write_shares (ATOMIC WRITE) -- Stueckzahlen ersetzen bzw. beim Zuruecknehmen des Auszugs wiederherstellen
--   Eingabe: p_changes (Eintraege aus fn_statement_replace_shares mit ok, wie in bank_statements.replaced_shares), p_undo (alt statt neu).
--   Rueckgabe: NULL = geschrieben, sonst der Grund: der Bestand fiele unter null, weil seither verkauft wurde, oder ein Split danach
--   rechnet mit der Zahl.
--   Seiteneffekte: transactions.shares und shares_estimated; Bestand und Durchschnittspreis ziehen die Trigger nach.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_write_shares(p_changes jsonb, p_undo boolean DEFAULT FALSE)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    v_name TEXT;
BEGIN
    SELECT h.name INTO v_name
    FROM jsonb_array_elements(p_changes) c
    JOIN finance.transactions t ON t.id = (c->>'transaction_id')::int
    JOIN finance.depot_holdings h ON h.id = t.holding_id
    GROUP BY h.id, h.name, h.shares
    HAVING h.shares + sum(((c->>'new')::numeric - (c->>'old')::numeric) * CASE WHEN p_undo THEN -1 ELSE 1 END) < 0 LIMIT 1;
    IF v_name IS NOT NULL THEN
        RETURN 'The share count of "' || v_name || '" cannot be changed: shares of this position were sold since. Take back that sale first.';
    END IF;
    SELECT finance.fn_corporate_action_guard(t.holding_id, t.transaction_date)->>'reason' INTO v_name
    FROM jsonb_array_elements(p_changes) c JOIN finance.transactions t ON t.id = (c->>'transaction_id')::int
    ORDER BY 1 NULLS LAST LIMIT 1;
    IF v_name IS NOT NULL THEN RETURN v_name; END IF;
    UPDATE finance.transactions t
    SET shares = (c.e->>CASE WHEN p_undo THEN 'old' ELSE 'new' END)::numeric, shares_estimated = p_undo AND (c.e->>'estimated')::boolean
    FROM jsonb_array_elements(p_changes) c(e) WHERE t.id = (c.e->>'transaction_id')::int;
    RETURN NULL;
END;
$$;
