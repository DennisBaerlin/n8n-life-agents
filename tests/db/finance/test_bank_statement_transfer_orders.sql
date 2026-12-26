-- ============================================================
-- test_bank_statement_transfer_orders -- Uebertraege zwischen zwei eigenen Konten, Auszuege in jeder Reihenfolge
--   pg_temp.lauf(fall) spielt einen Fall durch (Vorschau + Buchen je Auszug) und prueft nach JEDEM Auszug gegen das, was die Bank
--   wirklich gebucht hat: bestaetigter Stand = Endstand; heutiger Stand hoechstens um Geld daneben, das der Auszug noch nicht
--   zeigen konnte; kein Bein doppelt; jede erkannte, nicht gebuchte Zeile hat einen Grund, und bei einem Dauerauftrag stimmt der
--   Grund auch (das Geld steckt wirklich im Rest eines Kontos). Am Ende: jeder Termin gebucht und nicht uebersprungen, ausser so ein
--   Grund nahm ihn. Ergebnis 'OK <Uebertragsbeine>' oder die Abweichung.
--   Zwei Auszuege hintereinander brauchen verschiedene "heute": core.fn_today liest hier einen Wert der Transaktion
--   (der ROLLBACK nimmt das zurueck). Werte erfunden.
--   Fall: ord (A = Haushalt, B = Polster), ae/be (Endtage), mode none|rp|chat|chat_rp|free_a|free_b, legs [{amt, da, db, due}],
--   ia/ib (Gegen-IBAN gedruckt), alltag (offene kleine Ausgaben im ersten Auszug), ovl (Auszuege ueberlappen um n Tage),
--   asrc print|app (Haushalt als Datei mit App-Stand), pend (Kartenzahlung, die der erste App-Stand schon enthaelt, die Datei nicht).
-- ============================================================
BEGIN;
CREATE OR REPLACE FUNCTION core.fn_today(p_at timestamptz DEFAULT pg_catalog.now()) RETURNS date LANGUAGE sql STABLE AS $$
    SELECT COALESCE(NULLIF(current_setting('t_to.today', true), '')::date,
                    (p_at AT TIME ZONE pg_catalog.current_setting('TimeZone'))::date) $$;

CREATE FUNCTION pg_temp.lauf(c jsonb) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE
    c_iban_a CONSTANT text := 'DE89370400440532013000'; c_iban_b CONSTANT text := 'DE09000000000000000001';
    v_app boolean := c->>'asrc' = 'app'; v_mode text := c->>'mode'; v_ovl int := COALESCE((c->>'ovl')::int, 0);
    v_alltag numeric := COALESCE((c->>'alltag')::numeric, 0); v_pend boolean := COALESCE((c->>'pend')::boolean, false);
    a int; b int; acct int; y int; i int := 0; na int := 0; nb int := 0; n int; k int;
    v_ck int := CASE WHEN v_mode = 'rp_chat' THEN 1 ELSE 0 END;   -- das im Chat gebuchte Bein; rp_chat: ein freier Uebertrag neben dem Dauerauftrag
    -- beide gleich hoch: welche Zeile zu welchem gehoert, ist nicht zu erkennen. Dann zaehlt nur der Stand; zieht die App den Betrag schon ab,
    -- stimmt er erst wieder nach dem naechsten Auszug beider Konten
    v_gleich boolean := v_mode = 'rp_chat' AND c->'legs'->0->'amt' = c->'legs'->1->'amt';
    v_leg jsonb; v_legs jsonb := '[]'; r jsonb; v_st jsonb; v_ln jsonb; v_rows jsonb; v_side text; v_iban text; v_x jsonb;
    v_ps date; v_pe date; v_heute date; v_pday date; v_d date; v_amt numeric; v_op numeric; v_cl numeric; v_bal numeric; v_soll numeric;
    v_d0 date; v_stat text; v_in boolean; v_out text; v_err text;
    v_conf jsonb := '{}';    -- je Konto {c: Endstand, e: Endtag, drin: Beine, die er enthaelt}
    v_seen jsonb := '{}';    -- je Konto und Bein: 'gebucht' | 'rest' (Zeile bzw. App-Stand gesehen, nicht als Uebertrag gebucht)
    v_sperre jsonb := '{}';  -- Bein -> Grund, warum es nicht gebucht wurde
    hdr CONSTANT jsonb := '["datetime","date","account_type","category","type","asset_class","name","symbol","shares","price","amount","fee","tax","currency","original_amount","original_currency","fx_rate","description","transaction_id","counterparty_name","counterparty_iban","payment_reference","mcc_code"]';
BEGIN
  BEGIN
    PERFORM set_config('t_to.today', '2026-10-01', true); v_heute := '2026-10-01';
    r := finance.fn_create_account(jsonb_strip_nulls(jsonb_build_object('name', 'Haushalt', 'account_type', 'cash', 'currency', 'EUR',
             'account_number', c_iban_a, 'opening_balance', '2100', 'opening_balance_date', '2026-09-30', 'bank', CASE WHEN v_app THEN 'Trade Republic' END)));
    a := (r->>'account_id')::int;
    r := finance.fn_create_account(jsonb_build_object('name', 'Polster', 'account_type', 'cash', 'currency', 'EUR',
             'account_number', c_iban_b, 'opening_balance', '4000', 'opening_balance_date', '2026-09-30'));
    b := (r->>'account_id')::int;
    FOR v_leg IN SELECT e FROM jsonb_array_elements(c->'legs') e LOOP
        k := jsonb_array_length(v_legs);
        IF v_mode IN ('rp', 'chat_rp', 'rp_chat') AND v_leg ? 'due' THEN
            r := finance.fn_create_recurring_transfer(jsonb_build_object('name', (ARRAY['Umzug Polster', 'Ruecklage Dach'])[k + 1],
                     'from_account_id', a, 'to_account_id', b, 'amount', v_leg->>'amt', 'schedule_interval', '1', 'schedule_unit', 'month',
                     'schedule_day_of_month', CASE WHEN right(v_leg->>'due', 2) = '31' THEN '-1' ELSE right(v_leg->>'due', 2)::int::text END,
                     'first_payment_date', v_leg->>'due'));
            IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RETURN 'SETUP ' || r; END IF;
            v_leg := v_leg || jsonb_build_object('rp', r->'recurring_payment_id');
        END IF;
        v_legs := v_legs || (v_leg || jsonb_build_object('k', k));
    END LOOP;

    -- vorher im Chat gebucht
    v_leg := v_legs->v_ck; v_amt := (v_leg->>'amt')::numeric;
    v_d0 := COALESCE((c->>'chat')::date, (v_leg->>'da')::date);
    PERFORM set_config('t_to.today', GREATEST(DATE '2026-11-01', v_d0, CASE WHEN v_mode = 'free_b' THEN (v_leg->>'db')::date END)::text, true);
    r := CASE replace(v_mode, 'rp_chat', 'chat')
        WHEN 'chat' THEN finance.fn_book_transfer(jsonb_build_object('from_account_id', a, 'to_account_id', b, 'amount', v_amt,
                             'transaction_date', v_d0, 'from_account_name', 'Haushalt', 'to_account_name', 'Polster'))
        WHEN 'chat_rp' THEN finance.fn_book_recurring_occurrence(jsonb_build_object('recurring_payment_id', v_leg->'rp',
                             'due_date', v_leg->>'due', 'amount', v_amt, 'transaction_date', v_d0))
        WHEN 'free_a' THEN finance.fn_book_transaction(jsonb_build_object('account_id', a, 'amount', v_amt, 'direction', 'outflow',
                             'transaction_date', v_leg->>'da', 'description', 'Abgang'))
        WHEN 'free_b' THEN finance.fn_book_transaction(jsonb_build_object('account_id', b, 'amount', v_amt, 'direction', 'inflow',
                             'transaction_date', v_leg->>'db', 'description', 'Einzahlung')) END;
    IF (r->>'ok')::boolean IS FALSE THEN RETURN 'SETUP vorab ' || r; END IF;

    FOREACH v_side IN ARRAY string_to_array(c->>'ord', NULL) LOOP
        i := i + 1; v_ln := '[]';
        IF v_side = 'A' THEN
            na := na + 1; acct := a; v_pe := (c->'ae'->>(na - 1))::date; v_iban := CASE WHEN (c->>'ia')::boolean THEN c_iban_b ELSE '' END;
            v_ps := CASE WHEN na = 1 THEN DATE '2026-10-01' ELSE (c->'ae'->>(na - 2))::date + 1 - v_ovl END;
        ELSE
            nb := nb + 1; acct := b; v_pe := (c->'be'->>(nb - 1))::date; v_iban := CASE WHEN (c->>'ib')::boolean THEN c_iban_a ELSE '' END;
            v_ps := CASE WHEN nb = 1 THEN DATE '2026-10-01' ELSE (c->'be'->>(nb - 2))::date + 1 - v_ovl END;
        END IF;
        v_heute := GREATEST(v_heute, v_pe + 1);
        IF v_side = 'A' AND v_app THEN v_pe := v_heute - 1; END IF;
        PERFORM set_config('t_to.today', v_heute::text, true);
        IF v_side = 'A' AND na = 1 THEN v_pday := v_heute; END IF;
        -- was die Bank auf diesem Konto gebucht hat: Alltag, Vormerkung, Beine
        SELECT COALESCE(jsonb_agg(z ORDER BY z->>'date'), '[]') INTO v_ln FROM (
            SELECT jsonb_build_object('date', DATE '2026-10-05' + g, 'amount', -LEAST(75, v_alltag - g * 75), 'counterparty', 'Markt ' || g, 'k', -1) AS z
            FROM generate_series(0, 20) g WHERE v_side = 'A' AND v_alltag - g * 75 > 0
            UNION ALL SELECT jsonb_build_object('date', v_pday, 'amount', -100, 'counterparty', 'Werkstatt', 'k', -1) WHERE v_side = 'A' AND v_pend
            UNION ALL SELECT jsonb_build_object('date', l->>CASE v_side WHEN 'A' THEN 'da' ELSE 'db' END, 'counterparty', 'Eigen', 'counterparty_iban', v_iban,
                             'amount', CASE v_side WHEN 'A' THEN -1 ELSE 1 END * (l->>'amt')::numeric, 'k', l->'k') FROM jsonb_array_elements(v_legs) l) s;
        v_op := CASE v_side WHEN 'A' THEN 2100 ELSE 4000 END + COALESCE((SELECT sum((l->>'amount')::numeric) FROM jsonb_array_elements(v_ln) l WHERE (l->>'date')::date < v_ps), 0);
        v_cl := CASE v_side WHEN 'A' THEN 2100 ELSE 4000 END + COALESCE((SELECT sum((l->>'amount')::numeric) FROM jsonb_array_elements(v_ln) l WHERE (l->>'date')::date <= v_pe), 0);
        IF v_side = 'A' AND v_app THEN
            -- die Datei beginnt immer am Anfang; die App zieht Vormerkung und beauftragten Uebertrag sofort ab
            SELECT COALESCE(jsonb_agg(jsonb_build_array((l->>'date') || 'T10:00:00Z', l->>'date', 'DEFAULT', 'CASH',
                       CASE WHEN (l->>'k')::int < 0 THEN 'CARD_TRANSACTION' ELSE 'TRANSFER_OUTBOUND' END, '', '', '', '', '', l->>'amount', '', '', 'EUR',
                       '', '', '', l->>'counterparty', 'to-' || (l->>'k') || '-' || (l->>'date'), l->>'counterparty', COALESCE(l->>'counterparty_iban', ''), '', '')), '[]')
            INTO v_rows FROM jsonb_array_elements(v_ln) l
            WHERE (l->>'date')::date <= v_heute AND NOT ((l->>'k')::int < 0 AND l->>'counterparty' = 'Werkstatt' AND na = 1);
            IF jsonb_array_length(v_rows) = 0 THEN
                v_rows := jsonb_build_array(jsonb_build_array('2026-10-02T10:00:00Z', '2026-10-02', 'DEFAULT', 'CASH', 'CARD_TRANSACTION', '', '', '', '', '',
                              '0.00', '', '', 'EUR', '', '', '', 'Null', 'to-null', '', '', '', ''));
            END IF;
            v_cl := 2100 + COALESCE((SELECT sum((l->>'amount')::numeric) FROM jsonb_array_elements(v_ln) l
                        WHERE (l->>'date')::date <= v_heute
                           OR ((l->>'k')::int = v_ck AND v_mode IN ('chat', 'chat_rp', 'rp_chat') AND v_d0 <= v_heute)), 0);
            v_st := jsonb_build_object('source', 'file', 'account_name', 'Haushalt', 'closing_balance', v_cl::text,
                        'table', jsonb_build_object('rows', jsonb_build_array(hdr) || v_rows));
            -- Zeilen von heute gehoeren noch nicht zum Zeitraum
            v_cl := v_cl - COALESCE((SELECT sum((x->>10)::numeric) FROM jsonb_array_elements(v_rows) x WHERE (x->>1)::date > v_pe), 0);
        ELSE
            v_st := jsonb_build_object('account_name', CASE v_side WHEN 'A' THEN 'Haushalt' ELSE 'Polster' END, 'currency', 'EUR',
                        'period_start', v_ps, 'period_end', v_pe, 'opening_balance', v_op, 'closing_balance', v_cl,
                        'lines', (SELECT COALESCE(jsonb_agg(l - 'k'), '[]') FROM jsonb_array_elements(v_ln) l WHERE (l->>'date')::date BETWEEN v_ps AND v_pe));
        END IF;
        r := finance.fn_statement_prepare(v_st);
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN v_err := 'Vorschau ' || COALESCE(r->>'code', '') || ' ' || (r->>'reason'); EXIT; END IF;

        -- wie wurde jedes Bein behandelt, das dieser Auszug zeigt (oder der App-Stand schon enthaelt)?
        FOR v_leg IN SELECT e FROM jsonb_array_elements(v_legs) e LOOP
            v_amt := CASE v_side WHEN 'A' THEN -1 ELSE 1 END * (v_leg->>'amt')::numeric;
            v_d   := (v_leg->>CASE v_side WHEN 'A' THEN 'da' ELSE 'db' END)::date;
            -- im vorigen App-Stand schon enthalten: gebucht ist es, die spaete Zeile gleicht nur die Luecke aus
            CONTINUE WHEN v_seen ? (v_side || (v_leg->>'k')) OR v_d > v_pe OR v_d < v_ps OR COALESCE(v_conf->acct::text->'drin' @> (v_leg->'k'), false);
            SELECT x INTO v_x FROM jsonb_array_elements((r->'matched') || (r->'already_booked')) x
             WHERE (x->>'line_date')::date = v_d AND (x->>'amount')::numeric = v_amt LIMIT 1;
            IF v_x IS NOT NULL THEN
                v_stat := CASE WHEN v_x->>'kind' = 'booked' AND v_mode IN ('free_a', 'free_b') AND NOT v_x ? 'group_id' THEN 'rest' ELSE 'gebucht' END;
            ELSE
                v_stat := 'rest';
                SELECT x INTO v_x FROM jsonb_array_elements(r->'blocked') x WHERE (x->>'line_date')::date = v_d AND (x->>'amount')::numeric = v_amt LIMIT 1;
                IF v_x IS NOT NULL AND v_x->>'reason' IS NULL THEN v_err := concat_ws('; ', v_err, 'OHNE GRUND Bein ' || (v_leg->>'k')); END IF;
                IF v_x IS NULL AND (v_leg ? 'rp' OR v_iban <> '') AND NOT v_gleich THEN v_err := concat_ws('; ', v_err, 'NICHT ERKANNT Bein ' || (v_leg->>'k')); END IF;
                -- ein Uebertrag bleibt nur liegen, wenn das Geld drueben wirklich schon im Rest steckt. Ein freier auch im echten Zweifel:
                -- von Hand eingetragen, der Rest drueben koennte ihn enthalten, oder ein anderer freier Uebertrag ist noch offen
                IF v_x IS NOT NULL AND v_seen->>(CASE v_side WHEN 'A' THEN 'B' ELSE 'A' END || (v_leg->>'k')) IS DISTINCT FROM 'rest'
                   AND NOT v_gleich AND (v_leg ? 'rp' OR NOT CASE v_x->>'reason'
                           WHEN 'hand_booked' THEN v_mode IN ('free_a', 'free_b')
                           WHEN 'partner_lump_possible' THEN v_side = 'B' AND (v_alltag > 0 OR v_pend)
                           WHEN 'pending_pair' THEN v_mode = 'rp_chat' AND (v_leg->>'k')::int <> v_ck
                           ELSE false END) THEN
                    v_err := concat_ws('; ', v_err, 'ZU VORSICHTIG Bein ' || (v_leg->>'k') || ' ' || (v_x->>'reason'));
                END IF;
                IF v_x IS NOT NULL THEN v_sperre := v_sperre || jsonb_build_object(v_leg->>'k', v_x->>'reason'); END IF;
            END IF;
            v_seen := v_seen || jsonb_build_object(v_side || (v_leg->>'k'), v_stat);
        END LOOP;
        IF v_err IS NOT NULL THEN EXIT; END IF;

        r := finance.fn_apply_bank_statement(v_st || jsonb_build_object('fingerprint', r->>'fingerprint'));
        IF (r->>'ok')::boolean IS DISTINCT FROM true THEN v_err := 'Buchen ' || (r->>'reason'); EXIT; END IF;
        v_conf := v_conf || jsonb_build_object(acct::text, jsonb_build_object('c', v_cl, 'e', v_pe,
                      'drin', (SELECT COALESCE(jsonb_agg(l->'k'), '[]') FROM jsonb_array_elements(v_ln) l WHERE (l->>'date')::date <= v_pe
                                  OR (v_side = 'A' AND v_app AND v_mode IN ('chat', 'chat_rp', 'rp_chat') AND (l->>'k')::int = v_ck AND v_d0 <= v_heute AND (l->>'date')::date > v_heute))));

        FOREACH y IN ARRAY ARRAY[a, b] LOOP
            v_bal  := finance.fn_get_balance(y);
            v_soll := COALESCE((v_conf->y::text->>'c')::numeric, CASE WHEN y = a THEN 2100 ELSE 4000 END);
            -- Beine, die der letzte Auszug dieses Kontos noch nicht enthielt, duerfen (einmal) schon gebucht sein
            v_in := v_bal = v_soll OR v_bal - v_soll IN (SELECT (CASE WHEN y = a THEN -1 ELSE 1 END) * z.x FROM (
                        SELECT sum((l->>'amt')::numeric) AS x FROM jsonb_array_elements(v_legs) WITH ORDINALITY AS q(l, o)
                        CROSS JOIN generate_series(1, 3) m
                        WHERE (m::bit(2) & (o::int)::bit(2)) <> B'00'
                          AND NOT COALESCE(v_conf->y::text->'drin' @> (l->'k'), false)
                        GROUP BY m) z);
            IF NOT v_in AND NOT (v_gleich AND v_app AND i < length(c->>'ord')) THEN v_err := concat_ws('; ', v_err, 'HEUTE ' || CASE WHEN y = a THEN 'A ' ELSE 'B ' END || v_bal || ' statt ' || v_soll); END IF;
            IF v_conf ? y::text AND finance.fn_get_balance_as_of(y, (v_conf->y::text->>'e')::date) <> v_soll THEN
                v_err := concat_ws('; ', v_err, 'BESTAETIGT ' || CASE WHEN y = a THEN 'A ' ELSE 'B ' END
                             || finance.fn_get_balance_as_of(y, (v_conf->y::text->>'e')::date) || ' statt ' || v_soll);
            END IF;
            FOR v_amt, n IN SELECT (l->>'amt')::numeric, count(*) FROM jsonb_array_elements(v_legs) l GROUP BY 1 LOOP
                IF (SELECT count(*) FROM finance.transactions t WHERE t.account_id = y AND t.category::text <> 'reconciliation'
                      AND t.amount = CASE WHEN y = a THEN -v_amt ELSE v_amt END) > n THEN
                    v_err := concat_ws('; ', v_err, 'DOPPELT ' || CASE WHEN y = a THEN 'A ' ELSE 'B ' END || v_amt);
                END IF;
            END LOOP;
        END LOOP;
        IF v_err IS NOT NULL THEN EXIT; END IF;
    END LOOP;

    IF v_err IS NOT NULL THEN v_out := 'S' || i || v_side || ' ' || v_err;
    ELSE
        FOR v_leg IN SELECT e FROM jsonb_array_elements(v_legs) e WHERE e ? 'rp' LOOP
            IF NOT v_sperre ? (v_leg->>'k') AND NOT EXISTS (SELECT 1 FROM finance.transactions t
                   WHERE t.recurring_payment_id = (v_leg->>'rp')::int AND t.recurring_due_date = (v_leg->>'due')::date) THEN
                v_out := concat_ws('; ', v_out, 'TERMIN NICHT GEBUCHT Bein ' || (v_leg->>'k'));
            END IF;
            IF NOT v_sperre ? (v_leg->>'k') AND EXISTS (SELECT 1 FROM finance.recurring_payment_skips s
                   WHERE s.recurring_payment_id = (v_leg->>'rp')::int AND s.due_date = (v_leg->>'due')::date) THEN
                v_out := concat_ws('; ', v_out, 'UEBERSPRUNGEN Bein ' || (v_leg->>'k'));
            END IF;
        END LOOP;
        IF v_out IS NULL THEN
            SELECT 'OK ' || count(*) INTO v_out FROM finance.transactions t WHERE t.category::text = 'transfer'
               AND abs(t.amount) IN (SELECT (l->>'amt')::numeric FROM jsonb_array_elements(v_legs) l);
            v_out := v_out || COALESCE((SELECT ' ' || string_agg(DISTINCT value, ',' ORDER BY value) FROM jsonb_each_text(v_sperre)), '');
        END IF;
    END IF;
    RAISE EXCEPTION USING ERRCODE = 'ZZ001', MESSAGE = v_out;
  EXCEPTION WHEN SQLSTATE 'ZZ001' THEN RETURN SQLERRM;
            WHEN OTHERS THEN RETURN 'HART ' || SQLSTATE || ' ' || SQLERRM;
  END;
END $f$;

-- Feste Auswahl: jede Reihenfolge x jede Vorgeschichte x gedruckt/App; dazu Faelle, die einzeln schon einmal falsch waren.
-- Die volle Menge laeuft nicht hier (Stunden): pg_temp.lauf nimmt jeden Fall.
DO $$
DECLARE
    v_std CONSTANT jsonb := '{"legs":[{"amt":300,"da":"2026-10-31","db":"2026-11-02"}],"ae":["2026-10-31","2026-11-29"],"be":["2026-10-31","2026-11-29"],
                              "ord":"ABAB","mode":"none","ia":true,"ib":true,"alltag":100,"asrc":"print"}';
    v_due CONSTANT jsonb := '[{"amt":300,"da":"2026-10-31","db":"2026-11-02","due":"2026-10-31"}]';
    c jsonb; o text; m text; src text; v text; x record;
BEGIN
    FOREACH src IN ARRAY ARRAY['print', 'app'] LOOP
        FOREACH o IN ARRAY ARRAY['AABB', 'ABAB', 'ABBA', 'BAAB', 'BABA', 'BBAA'] LOOP
            CONTINUE WHEN src = 'app' AND o IN ('AABB', 'BBAA');   -- ein Export endet immer gestern
            FOREACH m IN ARRAY ARRAY['none', 'rp', 'chat', 'chat_rp', 'free_a', 'free_b'] LOOP
                c := v_std || jsonb_build_object('ord', o, 'mode', m, 'asrc', src)
                     || CASE WHEN m IN ('rp', 'chat_rp') THEN jsonb_build_object('legs', v_due) ELSE '{}'::jsonb END;
                v := pg_temp.lauf(c);
                IF v NOT LIKE 'OK %' THEN RAISE EXCEPTION 'FAIL [% % %]: %', o, m, src, v; END IF;
            END LOOP;
        END LOOP;
    END LOOP;
    RAISE NOTICE 'PASS [Reihenfolgen]';

    FOR x IN SELECT * FROM (VALUES
        -- Dauerauftrag, Gegenkonto zuerst abgeglichen
        ('B Okt, A Okt, B Nov: Termin beim ersten Mal gebucht', '{"mode":"rp","ord":"BABA"}', NULL, 'OK 2'),
        ('kurzer Folge-Auszug: das schon gebuchte Bein wird erkannt', '{"mode":"rp","ord":"BBAA","be":["2026-10-31","2026-11-03"]}', NULL, 'OK 2'),
        -- App-Stand enthaelt den Auftrag, die Datei noch nicht
        ('App-Stand kennt den Uebertrag schon', '{"mode":"chat","ord":"ABAB","asrc":"app","chat":"2026-10-31","ae":["2026-10-31","2026-11-04"],"be":["2026-10-31","2026-11-04"]}',
            '[{"amt":300,"da":"2026-11-02","db":"2026-11-02"}]', 'OK 2'),
        ('dazu eine Vormerkung im vorigen App-Stand', '{"mode":"chat","ord":"AABAB","asrc":"app","pend":true,"chat":"2026-10-31","ae":["2026-10-20","2026-10-31","2026-11-04"],"be":["2026-10-31","2026-11-04"]}',
            '[{"amt":300,"da":"2026-11-02","db":"2026-11-02"}]', 'OK 2'),
        -- ein freier Uebertrag im Chat neben dem Dauerauftrag zum selben Konto: zwei Zahlungen
        ('im Chat 100, der Auftrag 300, die Bank bucht die 100 spaeter', '{"mode":"rp_chat","ord":"ABBA","alltag":0,"chat":"2026-10-30"}',
            '[{"amt":300,"da":"2026-10-31","db":"2026-11-02","due":"2026-10-31"},{"amt":100,"da":"2026-11-02","db":"2026-11-02"}]', 'OK 4'),
        ('ebenso, Gegenkonto zuerst', '{"mode":"rp_chat","ord":"BAAB","chat":"2026-10-30"}',
            '[{"amt":300,"da":"2026-10-31","db":"2026-10-31","due":"2026-10-31"},{"amt":100,"da":"2026-11-02","db":"2026-11-02"}]', 'OK 4'),
        -- kleine Rate neben gewoehnlichem Alltag: der offene Alltag drueben ist kein Grund, sie liegen zu lassen
        ('Rate 50 neben 640 Alltag', '{"mode":"rp","ord":"ABBA","alltag":640}', '[{"amt":50,"da":"2026-11-01","db":"2026-11-01","due":"2026-11-01"}]', 'OK 2'),
        ('zwei Raten 50 und 80 am selben Tag', '{"mode":"rp","ord":"ABBA","alltag":640}',
            '[{"amt":50,"da":"2026-11-01","db":"2026-11-01","due":"2026-11-01"},{"amt":80,"da":"2026-11-01","db":"2026-11-01","due":"2026-11-01"}]', 'OK 4'),
        ('frei ueberwiesen: im Zweifel erst, wenn der andere Auszug es klaert', '{"mode":"none","ord":"ABBA","alltag":640}', '[{"amt":50,"da":"2026-11-01","db":"2026-11-01"}]', 'OK 2 partner_lump_possible'),
        -- zwei gleich hohe Uebertraege
        ('zwei gleich hohe', '{"mode":"none","ord":"BAAB"}', '[{"amt":300,"da":"2026-10-30","db":"2026-10-30"},{"amt":300,"da":"2026-10-31","db":"2026-11-02"}]', 'OK 4'),
        -- von Hand als einfache Buchung eingetragen
        ('Abgang schon eingetragen', '{"mode":"free_a","ord":"BABA"}', NULL, 'OK 0 hand_booked')
        ) AS t(name, plus, legs, soll) LOOP
        c := v_std || x.plus::jsonb || jsonb_build_object('legs', COALESCE(x.legs::jsonb, CASE WHEN x.plus::jsonb->>'mode' = 'rp' THEN v_due ELSE v_std->'legs' END));
        v := pg_temp.lauf(c);
        IF v IS DISTINCT FROM x.soll THEN RAISE EXCEPTION 'FAIL [%]: % statt %', x.name, v, x.soll; END IF;
    END LOOP;
    RAISE NOTICE 'PASS [benannte Faelle]';
END $$;

-- Karte: ein Dauerauftrag heisst anders als das Gegenkonto; die Hinweise nennen das Konto. Der Auftrag kommt erst nach dem ersten
-- Auszug dazu, der Abgang steckt dort im Rest (genau: verrechnet; neben Alltag: unklar).
DO $$
DECLARE a int; b int; r jsonb; v_st jsonb; v_note jsonb; v_lbl text; v_alltag numeric;
BEGIN
    FOREACH v_alltag IN ARRAY ARRAY[0, 640] LOOP
        BEGIN
            PERFORM set_config('t_to.today', '2026-10-01', true);
            a := (finance.fn_create_account('{"name":"Haushalt","account_type":"cash","currency":"EUR","opening_balance":"2100","opening_balance_date":"2026-09-30"}')->>'account_id')::int;
            b := (finance.fn_create_account('{"name":"Polster","account_type":"cash","currency":"EUR","opening_balance":"4000","opening_balance_date":"2026-09-30"}')->>'account_id')::int;
            PERFORM set_config('t_to.today', '2026-11-01', true);
            v_st := jsonb_build_object('account_name', 'Haushalt', 'currency', 'EUR', 'period_start', '2026-10-01', 'period_end', '2026-10-31', 'opening_balance', 2100,
                        'closing_balance', 1800 - v_alltag, 'lines', jsonb_build_array(jsonb_build_object('date', '2026-10-30', 'amount', -300, 'counterparty', 'Eigen'))
                        || CASE WHEN v_alltag > 0 THEN jsonb_build_array(jsonb_build_object('date', '2026-10-12', 'amount', -v_alltag, 'counterparty', 'Markt')) ELSE '[]'::jsonb END);
            r := finance.fn_apply_bank_statement(v_st || jsonb_build_object('fingerprint', finance.fn_statement_prepare(v_st)->>'fingerprint'));
            IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Auszug: %', r; END IF;
            r := finance.fn_create_recurring_transfer(jsonb_build_object('name', 'Umzug Polster', 'from_account_id', a, 'to_account_id', b, 'amount', '300',
                     'schedule_interval', '1', 'schedule_unit', 'month', 'schedule_day_of_month', '-1', 'first_payment_date', '2026-11-30'));
            IF (r->>'ok')::boolean IS DISTINCT FROM true THEN RAISE EXCEPTION 'SETUP Auftrag: %', r; END IF;
            UPDATE finance.recurring_payments SET first_payment_date = '2026-10-31', valid_from = '2026-10-01' WHERE id = (r->>'recurring_payment_id')::int;
            v_st := jsonb_build_object('account_name', 'Polster', 'currency', 'EUR', 'period_start', '2026-10-01', 'period_end', '2026-10-31', 'opening_balance', 4000,
                        'closing_balance', 4300, 'lines', jsonb_build_array(jsonb_build_object('date', '2026-10-30', 'amount', 300, 'counterparty', 'Eigen')));
            r := finance.fn_statement_prepare(v_st);
            v_lbl := finance.fn_account_label(emoji, account_type, name) FROM finance.accounts WHERE id = a;
            SELECT e INTO v_note FROM jsonb_array_elements(r->'card_lines') e
             WHERE e->>'value' = CASE WHEN v_alltag = 0 THEN 'finance.note.statement_lump_offset' ELSE 'finance.note.statement_partner_lump_possible' END;
            IF v_note->'params'->>'account' IS DISTINCT FROM v_lbl THEN RAISE EXCEPTION 'FAIL [Karte nennt das Gegenkonto, Alltag %]: % / %', v_alltag, v_note, r->'blocked'; END IF;
            r := finance.fn_apply_bank_statement(v_st || jsonb_build_object('fingerprint', r->>'fingerprint'));
            IF v_alltag > 0 AND (r->'transfers_unclear'->0->>'account_name' IS DISTINCT FROM 'Haushalt' OR r->'transfers_unclear'->0->>'account_label' IS DISTINCT FROM v_lbl) THEN
                RAISE EXCEPTION 'FAIL [Antwort nennt das Gegenkonto, unklar]: %', r->'transfers_unclear'; END IF;
            IF v_alltag = 0 THEN
                IF NOT jsonb_path_exists(r, '$.** ? (@.account_name == "Haushalt" && @.amount == 300)') THEN RAISE EXCEPTION 'FAIL [Antwort nennt das Gegenkonto]: %', r; END IF;
                IF finance.fn_get_balance(a) <> 1800 OR finance.fn_get_balance(b) <> 4300 THEN
                    RAISE EXCEPTION 'FAIL [verrechnet]: % / %', finance.fn_get_balance(a), finance.fn_get_balance(b);
                END IF;
            END IF;
            RAISE EXCEPTION USING ERRCODE = 'ZZ001';
        EXCEPTION WHEN SQLSTATE 'ZZ001' THEN NULL; END;
    END LOOP;
    RAISE NOTICE 'PASS [Kontoname auf der Karte]';
END $$;

-- Uebertrag, der schon erfasst sein kann oder drueben in einem bestaetigten Zeitraum laege: der Hinweis nennt Konto, Betrag und Tag
DO $$
DECLARE r jsonb; g text; i int := 0;
BEGIN
    r := finance.fn_statement_exception_notes('{"blocked":[{"reason":"hand_booked","line_idx":2,"name":"Polster","amount":-300,"line_date":"2026-10-31"},
             {"reason":"pending_pair","line_idx":3,"name":"Umzug","other_account_label":"Polster","amount":-300,"line_date":"2026-10-31"},
             {"reason":"partner_reconciled","line_idx":4,"name":"Polster","amount":300,"line_date":"2026-10-31"},{"reason":"not_bookable","line_idx":5,"amount":-5}]}', 'EUR');
    FOREACH g IN ARRAY ARRAY['hand_booked', 'pending_pair', 'partner_reconciled'] LOOP
        IF r->i->>'value' IS DISTINCT FROM 'finance.note.statement_' || g OR r->i->'params'->>'name' <> 'Polster'
           OR r->i->'params'->'amount' <> core.fn_ui_money(300, 'EUR') OR r->i->'params'->'date' <> core.fn_ui_date('2026-10-31') THEN
            RAISE EXCEPTION 'FAIL [Hinweis %]: %', g, r;
        END IF;
        i := i + 1;
    END LOOP;
    IF jsonb_array_length(r) <> 3 THEN RAISE EXCEPTION 'FAIL [Hinweise]: %', r; END IF;
    RAISE NOTICE 'PASS [Hinweise zu nicht gebuchten Uebertraegen]';
END $$;
ROLLBACK;
