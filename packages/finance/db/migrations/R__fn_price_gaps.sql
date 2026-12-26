-- ============================================================
-- fn_price_gaps (READ with side effect, VOLATILE — Kurs-Luecken fuer die taegliche Erinnerung)
--   Eingabe: keine. Liefert die gehaltenen Positionen ohne gueltigen Kurs (status missing|stale aus fn_holding_price_status) samt den
--   Plausi-Referenzen eines Symbol-Kandidaten (letzter Kurs price/price_currency, Einstand avg_price in currency) und
--   die EUR-FX-Saetze (fn_fx_rate_map; Kandidat in anderer Waehrung -> Vergleich in EUR).
--   Feed-Ausfall: hat keine gehaltene Position einen gueltigen Kurs, aber >= 2 hatten schon einen (stale), liefert
--   Yahoo offenbar gar nichts -> feed_down=true, stale_since = juengster Kurs; der Cron sendet dann eine Meldung statt
--   einer Karte je Position (die Symbol-Suche fiele ohnehin aus). Ein alter Hand-Kurs zaehlt dabei nicht: kein Abruf fiel aus.
--   manual = der juengste Kurs stammt vom Nutzer (fn_manual_rate_source()): der Cron fragt dann nur, ob er noch stimmt,
--   statt eine Notierung zu suchen. split_missing: hier fehlt kein Kurs, sondern ein Split; der Cron nennt den.
--   Re-Arm (Seiteneffekt, darum VOLATILE): jede Position ohne Luecke (auch verkaufte) bekommt
--   core.fn_notify_resolve('finance:prices', <id>), ohne Feed-Ausfall auch der Key 'feed_down' -> eine spaeter neu
--   entstehende Luecke meldet sofort. Bewusst nicht core.fn_notify_reconcile: das ist advisor-only (kein Paket-Grant,
--   R__fn_provision_package_roles). Gemeldet (gelatcht) wird erst im Cron je Karte via fn_price_gap_claim, der Feed-Ausfall via
--   fn_feed_down_claim('prices').
--   Rueckgabe: jsonb { feed_down, stale_since, fx:{CCY: rate EUR->CCY, EUR:1},
--     gaps:[{holding_id, name, isin, symbol, feed_symbol, account_name, account_label, currency, status, price, price_currency,
--            price_as_of, avg_price, manual, age_days (Tage seit dem juengsten Kurs, NULL ohne Kurs), split_missing (fn_split_missing)}] }
--   Tests: tests/db/finance/test_fn_price_gaps.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_price_gaps()
RETURNS jsonb
LANGUAGE plpgsql
VOLATILE
AS $$
DECLARE
    v_gaps      jsonb;
    v_ok_cnt    int;
    v_stale_cnt int;
    v_since     date;
    v_feed_down boolean;
    v_fx        jsonb;
    v_id        int;
BEGIN
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'holding_id',     s.holding_id,
               'name',           s.name,
               'isin',           s.isin,
               'symbol',         s.symbol,
               'feed_symbol',    s.feed_symbol,
               'account_name',   s.account_name,
               'account_label',  (SELECT finance.fn_account_label(a.emoji, a.account_type, a.name) FROM finance.depot_holdings h JOIN finance.accounts a ON a.id = h.account_id WHERE h.id = s.holding_id),
               'currency',       s.currency,
               'status',         s.status,
               'price',          s.price,
               'price_currency', s.price_currency,
               'price_as_of',    s.price_as_of,
               'avg_price',      s.avg_price,
               'manual',         s.price_source IS NOT DISTINCT FROM finance.fn_manual_rate_source(),
               'age_days',       current_date - s.price_as_of,
               'split_missing',  finance.fn_split_missing(s.holding_id))
             ORDER BY s.holding_id) FILTER (WHERE s.status NOT IN ('ok', 'pending')), '[]'::jsonb),   -- pending: nach einem Split folgt der Kurs erst
           count(*) FILTER (WHERE s.status = 'ok'),
           count(*) FILTER (WHERE s.status = 'stale' AND s.price_source IS DISTINCT FROM finance.fn_manual_rate_source()),
           max(s.price_as_of)
    INTO v_gaps, v_ok_cnt, v_stale_cnt, v_since
    FROM finance.fn_holding_price_status() s;

    v_feed_down := v_ok_cnt = 0 AND v_stale_cnt >= 2;

    v_fx := finance.fn_fx_rate_map();

    -- Re-Arm behobener Luecken (inkl. verkaufter Positionen)
    FOR v_id IN
        SELECT h.id FROM finance.depot_holdings h
        WHERE NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_gaps) g WHERE (g->>'holding_id')::int = h.id)
    LOOP
        PERFORM core.fn_notify_resolve('finance:prices', v_id::text);
    END LOOP;
    IF NOT v_feed_down THEN
        PERFORM core.fn_notify_resolve('finance:prices', 'feed_down');
    END IF;

    RETURN jsonb_build_object(
        'feed_down',   v_feed_down,
        'stale_since', CASE WHEN v_feed_down THEN v_since END,
        'fx',          v_fx,
        'gaps',        v_gaps);
END;
$$;

-- ============================================================
-- fn_split_missing (READ) -- der Split, der in einem anderen Depot steht und hier fehlt
--   Solange zaehlt fuer diese Position kein Kurs, auch keiner von Hand (fn_holding_prices). Heraus fuehrt, ihn auch hier einzutragen;
--   sind die Stuecke hier schon neue (gekauft zwischen dem ersten Handelstag und dem Tag, an dem die Bank buchte), mit 1:1.
--   Eingabe: p_holding. Rueckgabe: {date, depot (Anzeige-Name), ratio_new, ratio_old, kind, isin_new (NULL = dieselbe ISIN)} des
--   aeltesten (ein spaeterer sperrt jeden Eintrag davor) | NULL.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_split_missing(p_holding int)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT jsonb_build_object('date', c.action_date, 'depot', finance.fn_account_label(a.emoji, a.account_type, a.name),
                       'ratio_new', trim_scale(c.ratio_new), 'ratio_old', trim_scale(c.ratio_old),
                       'kind', c.kind, 'isin_new', c.isin_new)
            FROM finance.fn_split_unrecorded(p_holding) u
            JOIN finance.corporate_actions c ON c.transaction_id = u.transaction_id
            JOIN finance.depot_holdings h ON h.id = c.holding_id
            JOIN finance.accounts a ON a.id = h.account_id
            WHERE u.old_units AND c.ratio_new <> c.ratio_old
            ORDER BY c.action_date, c.transaction_id LIMIT 1);
END;
$$;
