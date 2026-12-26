-- ============================================================
-- fn_statement_corporate_events (READ, STABLE, Hilfs-fn von fn_statement_corporate) -- die Kapitalmassnahmen einer Bank-Datei als Vorgaenge
--   Ein Vorgang = Summe der Stuecke je Tag, Art und ISIN; ein Storno zaehlt am Tag seines Originals. Alte und neue ISIN eines Tages sind ein Paar.
--   Bei einem Storno zaehlt, was die Bank am Ende fuehrt, nicht die einzelne Zeile (known):
--     already  der Eintrag im Depot hat genau die Stuecke, die nach Storno und Neubuchung gelten
--     done     nichts zu tun: gebucht und storniert ohne Eintrag, oder der Eintrag gehoert zu einer anderen, gueltigen Buchung (Neubuchung
--              an einem anderen Tag); der Vorgang entfaellt
--     undo     der Eintrag gehoert zum Stornierten und zu keiner gueltigen Buchung: erst zuruecknehmen. Gilt dann auch fuer die anderen
--              Vorgaenge der Position, denn sie rechnen mit dem falschen Bestand
--     unclear  sonst, wenn das Original in einer frueheren Datei stand oder ein Eintrag nicht passt
--   Stehen Fehlbuchung und Storno beide in dieser Datei, zaehlt ein Eintrag aus einem frueheren Auszug nur als already: Er gehoert zu einer Zeile,
--   die diese Datei nicht mehr zeigt.
--   Eingabe: p_account (Verrechnungskonto), p_rows (alle Zeilen, auch aus frueheren Dateien), p_lines (Zeilen des Monats-Checks), p_days
--   (finance.corporate_action_repeat_days).
--   Rueckgabe: {events [{d, base, isin, name, net (nur neue Zeilen), rows, bad, known, pair {isin, net, name, rows} | null}] in Datums-Folge,
--   handled [row_no]}. bad = ohne Stueckzahl, oder ein Teil stand schon in einer frueheren Datei.
--   Tests: tests/db/finance/test_bank_statement_corporate.sql, test_prop_statement_corporate_vs_bank.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_corporate_events(p_account int, p_rows jsonb, p_lines jsonb, p_days int)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_ev   JSONB;
    v_hand JSONB;
BEGIN
    WITH roh AS (
        SELECT (e->>'date')::date AS d, regexp_replace(e->>'type', '_CANCELLED$', '') AS base, e->>'type' LIKE '%\_CANCELLED' AS st, upper(e->>'isin') AS isin,
               e->>'name' AS name, (e->>'shares_signed')::numeric AS n, e->'row_no' AS no, (e->>'cash_amount')::numeric AS cash,
               EXISTS (SELECT 1 FROM jsonb_array_elements(p_lines) l WHERE l->'row_no' = e->'row_no') AS here
        FROM jsonb_array_elements(p_rows) e
        WHERE e->>'category' = 'CORPORATE_ACTION' AND e->>'kind' = 'unknown' AND e->>'isin' IS NOT NULL AND e->>'type' IS NOT NULL
    ), z AS (
        SELECT COALESCE(o.d, r.d) AS d, r.base, r.isin, r.name, r.n, r.no, r.cash, r.here, r.st, r.st AND o.d IS NULL AS lone, r.st AND r.here AND o.here IS NOT TRUE AS undo
        FROM roh r LEFT JOIN LATERAL (SELECT x.d, x.here FROM roh x WHERE r.st AND NOT x.st AND x.base = r.base AND x.isin = r.isin AND x.n = -r.n
                                      ORDER BY abs(x.d - r.d), x.here DESC, x.no LIMIT 1) o ON true
    ), g AS (
        SELECT z.d, z.base, z.isin, max(z.name) AS name, round(sum(z.n) FILTER (WHERE z.here), 8) AS net,
               COALESCE(round(sum(z.n) FILTER (WHERE NOT z.lone), 8), 0) AS total,          -- gilt nach allen Zeilen; ein Storno ohne Original nimmt nichts weg
               COALESCE(round(-sum(z.n) FILTER (WHERE z.st AND z.here), 8), 0) AS gone,     -- in dieser Datei storniert
               COALESCE(jsonb_agg(z.no) FILTER (WHERE z.here AND z.cash = 0), '[]'::jsonb) AS nos,
               bool_or(z.n IS NULL OR NOT z.here) AS bad, bool_or(z.undo) AS undo, bool_or(z.st AND z.here) AS st, bool_or(z.here) AS here,
               finance.fn_statement_holding(p_account, z.isin, NULL) AS hid
        FROM z WHERE z.base IN ('SPLIT', 'ISIN_CHANGE', 'MERGER', 'SPIN_OFF', 'UNBUNDLING') GROUP BY z.d, z.base, z.isin
    ), k AS (   -- je Position: alte und neue ISIN zusammen, wie die Buchung im Depot
        SELECT g.d, g.base, g.hid, sum(g.total) AS total, sum(g.gone) AS gone, bool_or(g.total <> 0) AS alive, bool_or(g.st) AS st, bool_or(g.undo) AS undo,
               g.base IN ('SPIN_OFF', 'UNBUNDLING') AS spin
        FROM g WHERE g.hid IS NOT NULL GROUP BY g.d, g.base, g.hid
    ), c AS (
        SELECT c.holding_id AS hid, c.action_date AS d, t.shares AS n, c.kind = 'spin_off' AS spin, t.bank_statement_id IS NOT NULL AS stmt,
               EXISTS (SELECT 1 FROM k WHERE k.hid = c.holding_id AND k.alive AND k.spin = (c.kind = 'spin_off') AND round(k.total - t.shares, 5) = 0
                                         AND abs(k.d - c.action_date) <= p_days) AS fits
        FROM finance.corporate_actions c JOIN finance.transactions t ON t.id = c.transaction_id
        WHERE c.kind <> 'write_off' AND c.holding_id IN (SELECT k.hid FROM k)
    ), w AS (
        SELECT k.*, CASE
                   WHEN NOT k.st THEN NULL
                   WHEN k.alive AND e.same THEN 'already'
                   WHEN e.wrong THEN 'undo'
                   WHEN NOT k.alive AND (e.fits OR NOT k.undo AND e.fits IS NULL) THEN 'done'
                   WHEN k.undo OR e.fits IS NOT NULL THEN 'unclear' END AS known
        FROM k LEFT JOIN LATERAL (
            SELECT bool_and(c.fits) AS fits, bool_or(round(c.n - k.total, 5) = 0) AS same,
                   bool_or(NOT c.fits AND (round(c.n - k.gone, 5) = 0
                                           OR NOT EXISTS (SELECT 1 FROM k o WHERE o.hid = k.hid AND o.alive AND o.spin = k.spin AND abs(o.d - c.d) <= p_days))) AS wrong
            FROM c WHERE c.hid = k.hid AND c.spin = k.spin AND abs(c.d - k.d) <= p_days
              AND (c.n <> 0) = (CASE WHEN k.alive THEN k.total ELSE k.gone END <> 0)
              AND (k.undo OR NOT c.stmt OR round(c.n - k.total, 5) = 0)) e ON true
    ), v AS (
        SELECT g.*, CASE WHEN w.known IS DISTINCT FROM 'already' AND w.known IS DISTINCT FROM 'done' AND EXISTS (
                                  SELECT 1 FROM w u WHERE u.hid = g.hid AND u.known = 'undo' AND (g.d >= u.d OR g.d >= u.d - p_days
                                      AND NOT EXISTS (SELECT 1 FROM c WHERE c.hid = g.hid AND round(c.n - w.total, 5) = 0 AND abs(c.d - g.d) <= p_days))) THEN 'undo'
                         WHEN w.known IS NULL AND g.undo THEN 'unclear' ELSE w.known END AS known
        FROM g LEFT JOIN w ON w.d = g.d AND w.base = g.base AND w.hid = g.hid
        WHERE g.here
    ), t AS (
        SELECT v.d, v.base, count(*) FILTER (WHERE v.net < 0) = 1 AND count(*) FILTER (WHERE v.net > 0) = 1 AND NOT bool_or(v.bad)
                            AND v.base IN ('SPLIT', 'ISIN_CHANGE', 'MERGER') AS pair FROM v GROUP BY v.d, v.base
    )
    SELECT (SELECT jsonb_agg(jsonb_build_object('d', v.d, 'base', v.base, 'isin', v.isin, 'name', v.name, 'net', v.net, 'rows', v.nos, 'bad', v.bad, 'known', v.known,
                       'pair', CASE WHEN t.pair THEN (SELECT jsonb_build_object('isin', x.isin, 'net', x.net, 'name', x.name, 'rows', x.nos)
                                                      FROM v x WHERE x.d = v.d AND x.base = v.base AND sign(x.net) = -sign(v.net)) END) ORDER BY v.d, v.base, v.isin)
            FROM v JOIN t USING (d, base) WHERE v.known IS DISTINCT FROM 'done' AND (v.net <> 0 OR v.known IS NOT NULL)),
           (SELECT jsonb_agg(n) FROM v, jsonb_array_elements(v.nos) n WHERE v.known = 'done' OR (v.known IS NULL AND v.net = 0 AND NOT v.bad))
    INTO v_ev, v_hand;
    -- Paar: beide Seiten einmal, die alte fuehrt; stehen beide ISIN im Depot, sind es zwei getrennte Vorgaenge am selben Tag
    RETURN jsonb_build_object('handled', COALESCE(v_hand, '[]'::jsonb), 'events', (
        SELECT COALESCE(jsonb_agg(CASE WHEN p.two THEN e - 'pair' ELSE e END ORDER BY o), '[]'::jsonb)
        FROM jsonb_array_elements(v_ev) WITH ORDINALITY AS x(e, o)
        CROSS JOIN LATERAL (SELECT jsonb_typeof(e->'pair') = 'object' AND finance.fn_statement_holding(p_account, e->>'isin', NULL)
                                   <> finance.fn_statement_holding(p_account, e->'pair'->>'isin', NULL) IS TRUE AS two) p
        WHERE p.two OR jsonb_typeof(e->'pair') IS DISTINCT FROM 'object' OR (e->>'net')::numeric < 0));
END;
$$;

-- ============================================================
-- fn_statement_corporate_others (READ, STABLE, Hilfs-fn von fn_statement_corporate) -- Karten-Hinweis: dasselbe Papier in anderen Depots
--   Die Datei traegt eine Massnahme nur in ihrem Depot ein. Wen sie sonst trifft, sagt fn_split_hits; dort zaehlt bis dahin kein Kurs.
--   Eingabe: p_actions (actions[] von fn_statement_corporate). Rueckgabe: jsonb-Array, je Papier hoechstens ein Hinweis.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_corporate_others(p_actions jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT COALESCE(jsonb_agg(jsonb_build_object('kind', 'note', 'value', 'finance.note.statement_corporate_other_depots',
                       'params', jsonb_build_object('name', y.name, 'names', y.names)) ORDER BY y.name, y.names), '[]'::jsonb)
            FROM (SELECT x.name, string_agg(DISTINCT finance.fn_account_label(d.emoji, d.account_type, d.name), ', ') AS names
                  FROM (SELECT a->>'name' AS name, (a->>'holding_id')::int AS holding_id, (a->>'date')::date AS d,
                               a->>'action' AS kind, (a->>'ratio_new')::numeric AS rn, (a->>'ratio_old')::numeric AS ro,
                               -- eine fruehere Zeile derselben Datei kann die Kennung schon geaendert haben
                               COALESCE((SELECT p->>'new_isin' FROM jsonb_array_elements(p_actions) p
                                         WHERE p->'holding_id' = a->'holding_id' AND p->>'new_isin' IS NOT NULL AND p->>'date' < a->>'date'
                                         ORDER BY p->>'date' DESC LIMIT 1), a->>'isin') AS isin
                        FROM jsonb_array_elements(p_actions) a WHERE a->>'action' <> 'spin_off') x
                  JOIN finance.depot_holdings o ON o.id IS DISTINCT FROM x.holding_id AND finance.fn_split_hits(o.id, x.isin, NULL, x.d, x.kind, x.rn, x.ro) IS NOT NULL
                  JOIN finance.accounts d ON d.id = o.account_id AND d.status = 'active'
                  GROUP BY x.holding_id, x.name) y);
END;
$$;
