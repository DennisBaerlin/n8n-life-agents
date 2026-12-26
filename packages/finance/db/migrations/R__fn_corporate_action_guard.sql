-- ============================================================
-- fn_corporate_action_guard (READ) -- vor einer Kapitalmassnahme nichts mehr aendern
--   Die Stueck-Aenderung eines Splits steht fest in seiner Buchung (Bestand davor x Verhaeltnis). Ein Kauf, Verkauf oder Storno davor
--   machte sie falsch. Gefragt von jeder fn, die Buchungen mit Stuecken schreibt oder loescht, vor ihrem ersten Write.
--   Der Grund nennt den ganzen Rueckweg in Reihenfolge: spaetere Verkaeufe, die ohne die Massnahme nicht gedeckt waeren, dann die
--   Massnahmen, juengste zuerst; danach alles neu buchen. Gedeckt sein muss jeder Verkauf nach jedem Schritt, nicht nur am Ende: Zwei
--   gegenlaeufige Splits heben sich auf, dazwischen liegen aber viel weniger Stuecke im Depot.
--   Eingabe: p_holding (NULL = neue Position, nie gesperrt), p_date (Tag der Buchung), p_void (Buchungen, die geloescht werden).
--   Steht in p_void selbst eine Massnahme der Position, sperren jede spaetere Massnahme und Verkaeufe, die sie brauchen; sonst
--   sperren Massnahmen nach p_date, die den Bestand aendern (nicht Abspaltung, nicht reiner Kennungswechsel).
--   p_names = true (eine Massnahme mit neuer Kennung): auch jede spaetere mit neuer Kennung sperrt, sonst stellte ein Storno in
--   falscher Folge die falsche ISIN wieder her.
--   Rueckgabe: NULL = frei, sonst {ok:false, code:'corporate_action_after', transaction_ids (in Reihenfolge), reason}.
--   Tests: tests/db/finance/test_corporate_action_undo.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_corporate_action_guard(p_holding int, p_date date, p_void int[] DEFAULT '{}', p_names boolean DEFAULT FALSE)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_own   finance.corporate_actions%ROWTYPE;
    v_acts  INT[];
    v_step  INT[];      -- ein Schritt: eine Massnahme samt ihrer Gruppe (Barausgleich), zuletzt p_void
    v_skip  INT[] := '{}';   -- bis zu diesem Schritt weg
    v_sells INT[] := '{}';
    v_run   NUMERIC;
    v_t     RECORD;
    v_ids   INT[];
    v_chain TEXT;
BEGIN
    SELECT * INTO v_own FROM finance.corporate_actions c
    WHERE c.holding_id = p_holding AND c.transaction_id = ANY(p_void) ORDER BY c.action_date, c.transaction_id LIMIT 1;
    IF FOUND THEN
        SELECT COALESCE(array_agg(c.transaction_id), '{}') INTO v_acts FROM finance.corporate_actions c
        WHERE c.holding_id = p_holding AND c.kind <> 'spin_off' AND c.transaction_id <> ALL (p_void)
          AND (c.action_date, c.transaction_id) > (v_own.action_date, v_own.transaction_id);
    ELSE
        SELECT array_agg(c.transaction_id) INTO v_acts FROM finance.corporate_actions c
        WHERE c.holding_id = p_holding AND c.action_date > p_date AND c.kind <> 'spin_off'
          AND (c.kind = 'write_off' OR c.ratio_new <> c.ratio_old
               OR (p_names AND COALESCE(c.isin_new, c.name_new, c.provider_symbol_new) IS NOT NULL));
        IF v_acts IS NULL THEN RETURN NULL; END IF;
    END IF;

    FOR v_step IN
        SELECT x.ids FROM (
            SELECT c.action_date AS d, c.transaction_id AS id, ARRAY(SELECT g.id FROM finance.transactions g WHERE g.group_id = t.group_id) AS ids
            FROM finance.corporate_actions c JOIN finance.transactions t ON t.id = c.transaction_id WHERE c.transaction_id = ANY(v_acts)
            UNION ALL SELECT '-infinity', 0, p_void) x
        ORDER BY x.d DESC, x.id DESC
    LOOP
        v_skip := v_skip || v_step;
        v_run  := 0;
        FOR v_t IN SELECT t.id, t.shares, t.transaction_date FROM finance.transactions t
                   LEFT JOIN finance.corporate_actions c ON c.transaction_id = t.id
                   WHERE t.holding_id = p_holding AND t.shares IS NOT NULL AND t.id <> ALL (v_skip || v_sells)
                   -- am selben Tag: Massnahme vor Kauf und Verkauf, wertlos ausgebucht zuletzt (nimmt den ganzen Tag mit)
                   ORDER BY t.transaction_date, (c.kind = 'write_off') IS TRUE, (t.category::text = 'corporate_action') DESC, t.id LOOP
            IF v_run + v_t.shares < 0 AND v_t.transaction_date >= COALESCE(v_own.action_date, p_date) THEN
                v_sells := v_sells || v_t.id;
            ELSE
                v_run := v_run + v_t.shares;
            END IF;
        END LOOP;
    END LOOP;
    v_ids := ARRAY(SELECT t.id FROM finance.transactions t WHERE t.id = ANY(v_sells || v_acts)
                   ORDER BY t.transaction_date DESC, (t.category::text = 'corporate_action'), t.id DESC);
    IF cardinality(v_ids) = 0 THEN RETURN NULL; END IF;

    SELECT string_agg(o || '. ' || CASE COALESCE(c.kind, '') WHEN '' THEN 'sale' WHEN 'split' THEN 'stock split' WHEN 'isin_change' THEN 'ISIN change'
                                        ELSE 'write-off' END || ' of ' || t.transaction_date || ' (transaction id ' || t.id || ')', ', ' ORDER BY o)
    INTO v_chain
    FROM unnest(v_ids) WITH ORDINALITY AS x(id, o)
    JOIN finance.transactions t ON t.id = x.id
    LEFT JOIN finance.corporate_actions c ON c.transaction_id = t.id;
    RETURN jsonb_build_object('ok', false, 'code', 'corporate_action_after', 'transaction_ids', to_jsonb(v_ids),
        'reason', 'Nothing was changed: later bookings of this position build on this one. Void them in this order with tool_void_transaction: '
               || v_chain || '. Then do this, and afterwards book the voided ones again, oldest first. Tell the user all steps before you start.');
END;
$$;

-- ============================================================
-- fn_undo_corporate_actions (WRITE-Baustein von fn_void_transaction) -- Kennungen vor der Massnahme wiederherstellen
--   Laeuft vor dem Loeschen der Buchungen. Zurueck geht nur, was noch so dasteht, wie die Massnahme es gesetzt hat: Eine spaetere
--   Aenderung von Hand bleibt. Die Stuecke und den Einstand rechnen die Trigger.
--   Eingabe: p_tx_ids. p_check true = nur pruefen. Rueckgabe: NULL = ok, sonst {ok:false, code:'isin_taken', reason}: Die alte ISIN
--   gehoert inzwischen einer anderen Position des Depots.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_undo_corporate_actions(p_tx_ids int[], p_check boolean)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_isin TEXT;
BEGIN
    SELECT c.isin_old INTO v_isin
    FROM finance.corporate_actions c
    JOIN finance.depot_holdings h ON h.id = c.holding_id AND h.isin = c.isin_new
    JOIN finance.depot_holdings x ON x.account_id = h.account_id AND x.id <> h.id AND upper(x.isin) = upper(c.isin_old)
    WHERE c.transaction_id = ANY(p_tx_ids) LIMIT 1;
    IF FOUND THEN
        RETURN jsonb_build_object('ok', false, 'code', 'isin_taken',
            'reason', 'The old ISIN ' || v_isin || ' now belongs to another position of this depot, so it cannot be restored. '
                   || 'Void the bookings of that position and delete it first (tool_void_transaction, tool_delete_holding), then void this one.');
    END IF;
    IF p_check THEN RETURN NULL; END IF;
    UPDATE finance.savings_plans s SET isin = c.isin_old
    FROM finance.corporate_actions c
    WHERE c.transaction_id = ANY(p_tx_ids) AND s.id = ANY(c.savings_plan_ids) AND s.isin = c.isin_new;
    UPDATE finance.depot_holdings h SET
        isin            = CASE WHEN c.isin_new IS NOT NULL AND h.isin = c.isin_new THEN c.isin_old ELSE h.isin END,
        name            = CASE WHEN h.name = c.name_new THEN c.name_old ELSE h.name END,
        provider_symbol = CASE WHEN h.isin = c.isin_new OR h.provider_symbol = c.provider_symbol_new THEN c.provider_symbol_old ELSE h.provider_symbol END,
        updated_at      = now()
    FROM finance.corporate_actions c
    WHERE c.transaction_id = ANY(p_tx_ids) AND c.holding_id = h.id AND c.kind <> 'spin_off';
    RETURN NULL;
END;
$$;

-- ============================================================
-- fn_current_isin (READ) -- eine fruehere ISIN auf die heutige der Position fuehren
--   Nach einem Kennungswechsel nennen alte Auszuege, die Bank-Datei und der Nutzer noch die alte ISIN; ohne das entstuende eine
--   zweite Position. Die eine Adresse aller Such-Stellen (Kauf, Positionssuche, Bank-Datei).
--   Eingabe: p_depot, p_isin (Schreibweise egal). Rueckgabe: p_isin selbst, wenn eine Position des Depots sie traegt oder keine sie je
--   trug; sonst die heutige ISIN der Position, die sie trug. NULL bleibt NULL.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_current_isin(p_depot int, p_isin text)
RETURNS text LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN COALESCE(
        (SELECT p_isin FROM finance.depot_holdings h WHERE h.account_id = p_depot AND upper(h.isin) = upper(btrim(p_isin)) LIMIT 1),
        (SELECT h.isin FROM finance.corporate_actions c JOIN finance.depot_holdings h ON h.id = c.holding_id
          WHERE h.account_id = p_depot AND upper(c.isin_old) = upper(btrim(p_isin))
          ORDER BY c.action_date DESC, c.transaction_id DESC LIMIT 1),
        p_isin);
END;
$$;

-- ============================================================
-- fn_split_ratio (READ, IMMUTABLE) -- das uebliche Verhaeltnis hinter einer Stueck-Aenderung
--   Eingabe: p_before, p_after (Stuecke davor und danach), p_whole = true: das Bruchstueck kann ausgezahlt sein, dann passt auch jedes
--   Verhaeltnis mit denselben ganzen Stuecken. Rueckgabe: ARRAY[neu, alt], NULL = keines oder mehrere passen.
-- ============================================================
DROP FUNCTION IF EXISTS finance.fn_split_ratio(numeric, numeric);
CREATE OR REPLACE FUNCTION finance.fn_split_ratio(p_before numeric, p_after numeric, p_whole boolean DEFAULT FALSE)
RETURNS numeric[] LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN count(*) = 1 AND p_before > 0 AND p_after > 0 THEN min(ARRAY[r.k, r.m]) END
    FROM (VALUES (2, 1), (3, 1), (4, 1), (5, 1), (6, 1), (7, 1), (8, 1), (10, 1), (15, 1), (20, 1), (25, 1), (30, 1), (50, 1),
                 (3, 2), (4, 3), (5, 4), (5, 2)) AS q(hi, lo)
    CROSS JOIN LATERAL (VALUES (q.hi::numeric, q.lo::numeric), (q.lo::numeric, q.hi::numeric)) AS r(k, m)
    WHERE round(p_after - p_before * r.k / r.m, 5) = 0   -- Dateien mit 6 Nachkommastellen
       OR (p_whole AND trunc(p_before * r.k / r.m) = p_after);
$$;

-- ============================================================
-- fn_split_since (READ) -- gab es ab diesem Tag eine Massnahme, die die Stueckzahl einer Position aendert?
--   Fuer die geschaetzte Stueckzahl eines Sparplan-Kaufs: Tag der Zahlung und Tag des Kurses muessen beide danach liegen. Liegt die
--   Massnahme nach der Zahlung, lehnt die Buchung ohnehin ab.
--   Eingabe: p_depot, p_isin, p_symbol (des Sparplans), p_since (der fruehere der beiden Tage).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_split_since(p_depot int, p_isin text, p_symbol text, p_since date)
RETURNS boolean LANGUAGE sql STABLE AS $$
    SELECT EXISTS (SELECT 1 FROM finance.corporate_actions c JOIN finance.depot_holdings h ON h.id = c.holding_id
                   WHERE h.account_id = p_depot AND (upper(h.isin) = upper(p_isin) OR upper(h.symbol) = upper(p_symbol))
                     AND c.action_date >= p_since AND (c.kind = 'write_off' OR c.ratio_new <> c.ratio_old));
$$;

-- ============================================================
-- fn_split_between (READ) -- Tag des ersten Splits einer Position nach p_from und bis p_to, NULL = keiner
--   Wandert eine Buchung ueber diesen Tag, wechselt sie zwischen alten und neuen Stuecken; ihre Stueckzahl rechnet niemand um.
--   Eingabe: p_holding, p_from (ausschliesslich), p_to (einschliesslich: am Tag selbst zaehlen schon neue Stuecke).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_split_between(p_holding int, p_from date, p_to date)
RETURNS date LANGUAGE sql STABLE AS $$
    SELECT min(c.action_date) FROM finance.corporate_actions c
    WHERE c.holding_id = p_holding AND c.action_date > p_from AND c.action_date <= p_to AND (c.kind = 'write_off' OR c.ratio_new <> c.ratio_old);
$$;

-- ============================================================
-- fn_corporate_action_repeat (READ) -- steht dieselbe Massnahme schon da? Die eine Regel fuer Chat und Bank-Datei
--   Gleiche Art an der Position binnen finance.corporate_action_repeat_days, auch bei anderem Verhaeltnis; zwei Arten sind dieselbe,
--   wenn beide die Stueckzahl aendern (Split mit neuer ISIN = Umtausch mit Verhaeltnis; ein Split 1:1 steht fuer einen).
--   Abspaltung: dieselbe neue Position, oder von
--   derselben alten, wenn einer Seite die ISIN fehlt. Zwei Toechter mit eigener ISIN sind zwei Massnahmen.
--   Eingabe: p_holding (bei spin_off die alte Position, NULL = unbekannt), p_kind, p_day, p_new, p_old (Verhaeltnis, NULL = keines),
--   p_isin und p_target (nur spin_off: ISIN und, wenn es sie gibt, Position der Tochter). Rueckgabe: transaction_id | NULL.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_corporate_action_repeat(p_holding int, p_kind text, p_day date, p_new numeric, p_old numeric,
    p_isin text DEFAULT NULL, p_target int DEFAULT NULL)
RETURNS int LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_days int := core.fn_config_require('finance', 'finance', 'corporate_action_repeat_days')::int;   -- einmal, nicht je Zeile
BEGIN
    RETURN (SELECT c.transaction_id
            FROM finance.corporate_actions c JOIN finance.depot_holdings h ON h.id = c.holding_id
            WHERE CASE WHEN p_kind = 'spin_off' THEN c.kind = 'spin_off' AND (c.holding_id = p_target OR (c.source_holding_id = p_holding AND (h.isin IS NULL OR p_isin IS NULL)))
                       ELSE c.holding_id = p_holding AND c.kind <> 'spin_off' AND (c.kind = p_kind OR ((c.kind = 'split' OR c.ratio_new <> c.ratio_old) AND p_new <> p_old)) END
              AND abs(c.action_date - p_day) <= v_days
            ORDER BY abs(c.action_date - p_day), c.transaction_id LIMIT 1);
END;
$$;
