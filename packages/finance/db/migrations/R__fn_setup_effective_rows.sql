-- ============================================================
-- fn_setup_effective_rows (READ, IMMUTABLE) -- Export-Zeilen + Antworten -> wirksame Kauf-/Verkaufs-/Ertragszeilen
--   Ertraege (reward, Staking) zaehlen als Stueck-Zugang ohne Kosten; kanonische shares sind ohne Vorzeichen, die Art
--   entscheidet (buy/reward +, sell -).
--   Quellzeilen bleiben unveraendert, die Antworten liegen getrennt in setup_session.decisions; nur Zeilen bis p_cut zaehlen.
--   Fusion (CORPORATE_ACTION/MERGER): genau ein Paar am Tag (alt negativ, neu positiv) und alte Stueck = Bestand -> die Zeilen
--   der alten ISIN wandern auf die neue, Stueck anteilig, Einstand und Kaufdaten bleiben; ein Rundungsrest landet auf dem
--   letzten Kauf. Sonst open_item merger_unclear, beide ISIN bleiben draussen (excluded).
--   Kauf ohne Betrag mit Kurs: Einstand = Stueck x Kurs (note buy_without_amount); ohne Kurs: open_item.
--   Rueckzahlung (CORPORATE_ACTION REDEMPTION/FINAL_MATURITY/WARRANT_EXERCISE, Stueck negativ) = Abgang ohne Geld (das Geld ist eine
--   eigene CASH-Zeile), note redeemed.
--   Aktiensplit (CORPORATE_ACTION/SPLIT, positiv = zusaetzliche Stueck): die Zeilen davor werden mit dem Verhaeltnis umgerechnet,
--   Einstand und Kaufdaten bleiben; ein Rundungsrest zur Dateisumme landet auf dem letzten Kauf (note split, Zeilen tragen splits).
--   Nur bei genau einem ueblichen Verhaeltnis und vollstaendig bekanntem Bestand davor, sonst Frage.
--   Jede andere Zeile mit Stueckzahl ausser CASH (Dividenden tragen dort Stueck): open_item shares_unclear, eine je Position, sie
--   bleibt draussen (excluded); hebt sich ein Tag auf, nur note zero_sum; ist die Position laengst geschlossen (alle Stueck-Zeilen
--   bekannt, Summe 0, Bestand an keinem Tagesende unter null), nur note closed.
--   Bei Split und Rueckzahlung gilt Stueckzahl 0 wie eine leere Zelle. Die Felder row_date/row_shares heissen absichtlich nicht
--   date/shares: die starten im Werkzeug den Kursabruf. Eine unklare Fusion fragt schon selbst nach der Position.
--   SPIN_OFF, FREE_RECEIPT mit Stueckzahl: open_item, mit Antwort {amount} ein Kauf (origin estimated), mit {skip} weg. Ohne Stueckzahl
--   shares_unclear (ebenso TRADING und DELIVERY ohne Stueckzahl): ein Betrag ersetzt sie nicht. Andere Kapitalmassnahme ohne Stueckzahl:
--   gleich left_out ohne Frage, nur OPTIONAL_DIVIDEND aendert nichts (note). Zieht eine Fusion weniger Stueck um, als die Datei zeigt, bleibt ihr sicherer Teil
--   stehen; der Rest der alten Kennung ist shares_unclear mit moved_to (Name des neuen Papiers).
--   CASH/MERGER und CASH/IPO_SUBSCRIPTION aendern keinen Bestand (nur note): das Geld steckt im Kontostand.
--   RUECKGABE: {rows:[Zeile || {origin, merged_from?}], open_items:[{key, type, date, isin, symbol, name, shares}],
--   notes:[{type, ...}] (left_out = weggelassen: {key, isin, symbol, name, row_type, pos?, missing?:units, moved_to?}), excluded:[ISIN, sonst sym:SYMBOL]}.
--   Einstands-Frage vor einem Split derselben Position: row_date statt date (kein Kursvorschlag).
--   open_item shares_unclear: {key, type, isin, symbol, name, row_type, row_date, row_shares, moved_to?}.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_setup_effective_rows(p_rows jsonb, p_decisions jsonb, p_cut date)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    v_dec   JSONB := COALESCE(p_decisions, '{}'::jsonb);
    v_rows  JSONB := '[]'::jsonb;
    v_open  JSONB := '[]'::jsonb;
    v_notes JSONB := '[]'::jsonb;
    v_excl  JSONB := '[]'::jsonb;
    v_r     JSONB;
    v_key   TEXT;
    v_d     JSONB;
    v_type  TEXT;
    v_m     RECORD;
    v_old   JSONB;
    v_new   JSONB;
    v_held  NUMERIC;
    v_rest  BOOLEAN;
    v_ratio NUMERIC;
    v_net   NUMERIC;
    v_last  INT;
    v_pos   TEXT;
    v_unk   JSONB := '[]'::jsonb;   -- Stueck-Zeilen, die kein Zweig sicher kennt
    v_wait  JSONB := '[]'::jsonb;   -- offene (skip false) und weggelassene Einstands-Fragen je Position und Tag
    v_mov   JSONB;                  -- alle Zeilen, die laut Datei Stueck bewegen: pos, date, type, n (mit Vorzeichen; null = keine Angabe)
    v_left  JSONB;                  -- Zeilen der alten Kennung, deren Stueck eine Fusion nicht mit umzieht
    v_closed JSONB;                 -- laengst geschlossene Positionen: alle Stueck-Zeilen bekannt, Summe 0, nie unter null
    v_add   NUMERIC;
    v_name  TEXT;
BEGIN
    FOR v_r IN
        SELECT e FROM jsonb_array_elements(COALESCE(p_rows, '[]'::jsonb)) e
        WHERE (e->>'date')::date <= p_cut ORDER BY (e->>'date')::date, (e->>'row_no')::int
    LOOP
        v_key := COALESCE(v_r->>'ext_ref', 'row' || (v_r->>'row_no'));
        v_type := NULL;
        v_pos := COALESCE(v_r->>'isin', 'sym:' || upper(v_r->>'symbol'));
        IF v_r->>'kind' IN ('buy', 'sell', 'reward') THEN
            v_rows := v_rows || jsonb_build_array(v_r || '{"origin":"export"}'::jsonb);
        ELSIF v_r->>'category' = 'TRADING' AND v_r->>'type' = 'BUY' AND v_r->>'reason' = 'no_cash_amount'
              AND (v_r->>'shares')::numeric > 0 THEN
            IF (v_r->>'price')::numeric > 0 THEN
                v_rows := v_rows || jsonb_build_array(v_r || jsonb_build_object('kind', 'buy', 'origin', 'export',
                    'gross', round((v_r->>'shares')::numeric * (v_r->>'price')::numeric, 2), 'fee', 0));
                v_notes := v_notes || jsonb_build_object('type', 'buy_without_amount', 'isin', v_r->>'isin', 'date', v_r->>'date');
            ELSE
                v_type := 'buy_without_amount';
            END IF;
        ELSIF ((v_r->>'category' = 'CORPORATE_ACTION' AND v_r->>'type' = 'SPIN_OFF')
               OR (v_r->>'category' = 'DELIVERY' AND v_r->>'type' = 'FREE_RECEIPT'))
              AND COALESCE((v_r->>'shares_signed')::numeric, 0) >= 0 THEN
            IF (v_r->>'shares')::numeric > 0 THEN
                v_type := lower(v_r->>'type');
            ELSE
                v_unk := v_unk || jsonb_build_array(v_r || '{"shares_signed":null}'::jsonb);
            END IF;
        ELSIF v_r->>'category' = 'CASH' AND v_r->>'type' IN ('MERGER', 'IPO_SUBSCRIPTION') THEN
            v_notes := v_notes || jsonb_build_object('type', lower(v_r->>'type'), 'isin', v_r->>'isin', 'date', v_r->>'date');
        ELSIF v_r->>'category' = 'CORPORATE_ACTION' AND v_r->>'type' IN ('SPLIT', 'MERGER') THEN
            NULL;   -- unten, in Datums-Folge
        ELSIF v_r->>'category' = 'CORPORATE_ACTION' AND v_r->>'type' IN ('REDEMPTION', 'FINAL_MATURITY', 'WARRANT_EXERCISE') THEN
            IF (v_r->>'shares_signed')::numeric < 0 THEN
                -- reason leer: no_cash_amount hiesse auf der Karte "Kauf ohne Betrag"
                v_rows := v_rows || jsonb_build_array(v_r || '{"kind":"sell","origin":"export","gross":0,"fee":0,"reason":null}'::jsonb);
                v_notes := v_notes || jsonb_build_object('type', 'redeemed', 'isin', v_r->>'isin', 'name', v_r->>'name', 'date', v_r->>'date');
            ELSE
                -- Stueckzahl 0 ist hier keine Angabe, sondern fehlt: sonst gaelte der Tag als aufgehoben
                v_unk := v_unk || jsonb_build_array(v_r || jsonb_build_object('shares_signed', NULLIF((v_r->>'shares_signed')::numeric, 0)));
            END IF;
        ELSIF v_r->>'category' IS DISTINCT FROM 'CASH' AND (v_r->>'shares_signed')::numeric <> 0 THEN
            v_unk := v_unk || jsonb_build_array(v_r);
        ELSIF v_r->>'category' IN ('TRADING', 'DELIVERY') THEN
            v_unk := v_unk || jsonb_build_array(v_r || '{"shares_signed":null}'::jsonb);
        ELSIF v_r->>'category' = 'CORPORATE_ACTION' AND v_r->>'type' IS DISTINCT FROM 'OPTIONAL_DIVIDEND' AND v_pos IS NOT NULL THEN
            -- quiet: ohne Frage draussen und am Schluss genannt
            v_unk := v_unk || jsonb_build_array(v_r || '{"shares_signed":null,"quiet":true}'::jsonb);
        ELSIF v_r->>'category' = 'CORPORATE_ACTION' THEN
            v_notes := v_notes || jsonb_build_object('type', 'no_share_change', 'row_type', v_r->>'type', 'isin', v_r->>'isin', 'date', v_r->>'date');
        END IF;

        IF v_type IS NOT NULL THEN
            v_d := v_dec->v_key;
            IF (v_d->>'amount')::numeric > 0 THEN
                v_rows := v_rows || jsonb_build_array(v_r || jsonb_build_object('kind', 'buy', 'origin', 'estimated',
                    'gross', (v_d->>'amount')::numeric, 'fee', 0, 'reason', NULL));
                v_notes := v_notes || jsonb_build_object('type', v_type, 'isin', v_r->>'isin', 'date', v_r->>'date');
            ELSIF (v_d->>'skip')::boolean IS DISTINCT FROM true THEN
                -- Yahoo rechnet Kurse vor einem Split auf die neue Stueckzahl um, die Zeile zaehlt noch alte Stueck: dann row_date
                -- statt date, das Werkzeug holt keinen Kurs
                v_open := v_open || jsonb_build_object('key', v_key, 'type', v_type,
                    CASE WHEN EXISTS (SELECT 1 FROM jsonb_array_elements(p_rows) e
                                      WHERE e->>'category' = 'CORPORATE_ACTION' AND e->>'type' = 'SPLIT' AND (e->>'date')::date >= (v_r->>'date')::date
                                        AND COALESCE(e->>'isin', 'sym:' || upper(e->>'symbol')) = v_pos) THEN 'row_date' ELSE 'date' END, v_r->>'date',
                    'isin', v_r->>'isin', 'symbol', v_r->>'symbol', 'name', v_r->>'name', 'shares', (v_r->>'shares')::numeric);
                v_wait := v_wait || jsonb_build_object('pos', v_pos, 'date', v_r->>'date', 'skip', false);
            ELSE
                v_notes := v_notes || jsonb_build_object('type', 'left_out', 'key', v_key, 'isin', v_r->>'isin', 'symbol', v_r->>'symbol',
                                                         'name', v_r->>'name', 'row_type', v_r->>'type');
                v_wait := v_wait || jsonb_build_object('pos', v_pos, 'date', v_r->>'date', 'skip', true);
            END IF;
        END IF;
    END LOOP;

    -- nur die Wahldividende bewegt ohne Stueckzahl nichts (note no_share_change)
    SELECT COALESCE(jsonb_agg(jsonb_build_object('pos', COALESCE(e->>'isin', 'sym:' || upper(e->>'symbol')), 'date', e->>'date', 'type', e->>'type',
               'n', NULLIF(CASE WHEN e->>'category' = 'TRADING' AND e->>'type' = 'BUY' THEN abs((e->>'shares_signed')::numeric)
                                WHEN e->>'category' = 'TRADING' AND e->>'type' = 'SELL' THEN -abs((e->>'shares_signed')::numeric)
                                ELSE (e->>'shares_signed')::numeric END, 0))), '[]'::jsonb) INTO v_mov
    FROM jsonb_array_elements(COALESCE(p_rows, '[]'::jsonb)) e
    WHERE (e->>'date')::date <= p_cut AND e->>'category' IS DISTINCT FROM 'CASH' AND COALESCE(e->>'isin', e->>'symbol') IS NOT NULL
      AND NOT (e->>'category' IS NOT DISTINCT FROM 'CORPORATE_ACTION' AND COALESCE((e->>'shares_signed')::numeric, 0) = 0
               AND e->>'type' IS NOT DISTINCT FROM 'OPTIONAL_DIVIDEND');

    -- Splits und Fusionen in Datums-Folge: jede setzt auf dem Bestand nach der vorigen auf
    FOR v_m IN
        SELECT (e->>'date')::date AS d, e->>'type' AS typ,
               CASE WHEN e->>'type' = 'SPLIT' THEN COALESCE(e->>'isin', 'sym:' || upper(e->>'symbol'), 'row' || (e->>'row_no')) END AS pos,
               jsonb_agg(e ORDER BY (e->>'row_no')::int) AS evs,
               jsonb_agg(e) FILTER (WHERE (e->>'shares_signed')::numeric < 0) AS olds,
               jsonb_agg(e) FILTER (WHERE (e->>'shares_signed')::numeric > 0) AS news
        FROM jsonb_array_elements(COALESCE(p_rows, '[]'::jsonb)) e
        WHERE e->>'category' = 'CORPORATE_ACTION' AND e->>'type' IN ('SPLIT', 'MERGER') AND (e->>'date')::date <= p_cut
        GROUP BY 1, 2, 3 ORDER BY 1, 2 DESC, 3
    LOOP
        IF v_m.typ = 'SPLIT' THEN
            -- erst die Einstands-Frage davor: mit Antwort ist der Split wieder sicher (nicht am selben Tag, nicht neben Weggelassenem)
            CONTINUE WHEN (SELECT bool_and(NOT (w->>'skip')::boolean AND (w->>'date')::date < v_m.d) FROM jsonb_array_elements(v_wait) w
                           WHERE w->>'pos' = v_m.pos AND (w->>'date')::date <= v_m.d);
            v_ratio := NULL;
            v_add := (v_m.evs->0->>'shares_signed')::numeric;
            -- ungerundet: je Zeile gerundet summierte sich der Fehler vieler Bruchstueck-Kaeufe mit dem Verhaeltnis auf
            SELECT sum(CASE WHEN x->>'kind' IN ('buy', 'reward') THEN 1 ELSE -1 END * (x->>'shares')::numeric),
                   max(o - 1) FILTER (WHERE x->>'kind' = 'buy')
            INTO v_held, v_last
            FROM jsonb_array_elements(v_rows) WITH ORDINALITY AS t(x, o)
            WHERE COALESCE(x->>'isin', 'sym:' || upper(x->>'symbol')) = v_m.pos AND (x->>'date')::date < v_m.d;
            IF jsonb_array_length(v_m.evs) = 1 AND v_add > 0 AND v_held > 0 AND v_last IS NOT NULL
               AND NOT v_excl ? v_m.pos
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_wait) w WHERE w->>'pos' = v_m.pos AND (w->>'date')::date <= v_m.d)
               -- unbekannte Stueck-Zeile davor; ein Tag, der sich aufhebt, zaehlt als eingerechnet
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_unk) u
                               WHERE COALESCE(u->>'isin', 'sym:' || upper(u->>'symbol')) = v_m.pos AND (u->>'date')::date < v_m.d
                               GROUP BY u->>'date'
                               HAVING sum((u->>'shares_signed')::numeric) <> 0 OR bool_or(u->>'shares_signed' IS NULL))
               -- am selben Tag steht die Reihenfolge nicht in der Datei
               AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p_rows) e
                               WHERE COALESCE(e->>'isin', 'sym:' || upper(e->>'symbol')) = v_m.pos AND (e->>'date')::date = v_m.d
                                 AND e->>'category' IS DISTINCT FROM 'CASH' AND e->>'type' IS DISTINCT FROM 'SPLIT'
                                 AND (e->>'shares')::numeric <> 0) THEN
                SELECT CASE WHEN count(*) = 1 THEN min(k::numeric / m) END, min(k || ':' || m) INTO v_ratio, v_name
                FROM (VALUES (2, 1), (3, 1), (4, 1), (5, 1), (6, 1), (7, 1), (8, 1), (10, 1), (15, 1), (20, 1), (25, 1), (30, 1), (50, 1),
                             (3, 2), (4, 3), (5, 4), (5, 2)) AS q(k, m)
                WHERE abs(v_held + v_add - v_held * k / m) <= 0.000001;
            END IF;
            IF v_ratio IS NULL THEN
                v_unk := v_unk || (SELECT jsonb_agg(e || jsonb_build_object('shares_signed', NULLIF((e->>'shares_signed')::numeric, 0)) ORDER BY o)
                                   FROM jsonb_array_elements(v_m.evs) WITH ORDINALITY AS t(e, o));
                CONTINUE;
            END IF;
            SELECT jsonb_agg(CASE WHEN COALESCE(x->>'isin', 'sym:' || upper(x->>'symbol')) = v_m.pos AND (x->>'date')::date < v_m.d
                    -- erst mal Verhaeltnis, dann runden: sonst waechst der Rundungsfehler jeder Zeile mit
                    THEN x || jsonb_build_object('shares', round((x->>'shares')::numeric * v_ratio, 8),
                             'splits', COALESCE(x->'splits', '[]'::jsonb) || jsonb_build_object('date', v_m.d, 'ratio', v_name))
                    ELSE x END ORDER BY o)
            INTO v_rows FROM jsonb_array_elements(v_rows) WITH ORDINALITY AS t(x, o);
            SELECT sum(CASE WHEN x->>'kind' IN ('buy', 'reward') THEN 1 ELSE -1 END * (x->>'shares')::numeric) INTO v_net
            FROM jsonb_array_elements(v_rows) x
            WHERE COALESCE(x->>'isin', 'sym:' || upper(x->>'symbol')) = v_m.pos AND (x->>'date')::date < v_m.d;
            v_rows := jsonb_set(v_rows, ARRAY[v_last::text, 'shares'],
                          to_jsonb((v_rows->v_last->>'shares')::numeric + round(v_held + v_add, 8) - v_net));
            v_notes := v_notes || jsonb_build_object('type', 'split', 'isin', v_m.evs->0->>'isin', 'name', v_m.evs->0->>'name',
                                                     'date', v_m.d, 'ratio', v_name);
            CONTINUE;
        END IF;

        v_old := v_m.olds->0;
        v_new := v_m.news->0;
        v_key := 'merger:' || v_m.d;
        v_held := NULL;
        IF jsonb_array_length(COALESCE(v_m.olds, '[]'::jsonb)) = 1 AND jsonb_array_length(COALESCE(v_m.news, '[]'::jsonb)) = 1 THEN
            -- passt der Bestand nur ohne die Zeilen mit genanntem Einstand, sind deren Stueck nicht mit umgezogen (zweite Wahl)
            SELECT q.h, q.o = 2 INTO v_held, v_rest
            FROM (SELECT sum(n.v) AS a, sum(n.v) FILTER (WHERE n.org IS DISTINCT FROM 'estimated') AS b
                  FROM (SELECT CASE WHEN x->>'kind' IN ('buy', 'reward') THEN 1 ELSE -1 END * round((x->>'shares')::numeric, 8) AS v, x->>'origin' AS org
                        FROM jsonb_array_elements(v_rows) x WHERE x->>'isin' = v_old->>'isin' AND (x->>'date')::date <= v_m.d) n) t,
                 LATERAL (VALUES (1, t.a), (2, t.b)) AS q(o, h)
            WHERE q.h > 0 AND abs(q.h - round(abs((v_old->>'shares_signed')::numeric), 8)) <= 0.00000002
            ORDER BY q.o LIMIT 1;
        END IF;
        IF v_held IS NULL THEN
            -- mehrere Fusionen am Tag lassen sich nicht paaren: alle betroffenen Papiere nennen
            SELECT string_agg(z.n, ', ' ORDER BY z.o) INTO v_name
            FROM (SELECT COALESCE(e->>'name', e->>'isin', e->>'symbol') AS n, min(o) AS o
                  FROM jsonb_array_elements(v_m.evs) WITH ORDINALITY AS t(e, o) GROUP BY 1) z;
            IF (v_dec->v_key->>'skip')::boolean IS DISTINCT FROM true THEN
                v_open := v_open || jsonb_build_object('key', v_key, 'type', 'merger_unclear', 'date', v_m.d,
                    'isin', v_old->>'isin', 'name', v_name);
            ELSE
                v_notes := v_notes || jsonb_build_object('type', 'left_out', 'key', v_key, 'isin', COALESCE(v_new->>'isin', v_old->>'isin'),
                                                         'name', v_name, 'row_type', 'MERGER',
                    'pos', (SELECT jsonb_agg(DISTINCT COALESCE(e->>'isin', 'sym:' || upper(e->>'symbol'))) FROM jsonb_array_elements(COALESCE(v_m.news, v_m.olds, '[]'::jsonb)) e));
            END IF;
            v_excl := v_excl || COALESCE((SELECT jsonb_agg(DISTINCT z.i) FILTER (WHERE z.i IS NOT NULL) FROM (
                          SELECT COALESCE(e->>'isin', 'sym:' || upper(e->>'symbol')) AS i FROM jsonb_array_elements(COALESCE(v_m.olds, '[]'::jsonb) || COALESCE(v_m.news, '[]'::jsonb)) e) z), '[]'::jsonb);
            CONTINUE;
        END IF;

        v_left := '[]'::jsonb;
        IF v_rest THEN
            SELECT COALESCE(jsonb_agg(x ORDER BY o) FILTER (WHERE q.l), '[]'::jsonb), COALESCE(jsonb_agg(x ORDER BY o) FILTER (WHERE NOT q.l), '[]'::jsonb)
            INTO v_left, v_rows
            FROM jsonb_array_elements(v_rows) WITH ORDINALITY AS t(x, o),
                 LATERAL (SELECT x->>'origin' = 'estimated' AND x->>'isin' IS NOT DISTINCT FROM v_old->>'isin' AND (x->>'date')::date <= v_m.d AS l) q;
        END IF;
        v_ratio := (v_new->>'shares_signed')::numeric / v_held;
        SELECT jsonb_agg(CASE WHEN x->>'isin' = v_old->>'isin' AND (x->>'date')::date <= v_m.d
                THEN x || jsonb_build_object('isin', v_new->>'isin', 'symbol', v_new->>'symbol', 'name', v_new->>'name',
                         'shares', round(round((x->>'shares')::numeric, 8) * v_ratio, 8), 'merged_from', v_old->>'isin', 'merged_on', v_m.d)
                ELSE x END ORDER BY o)
        INTO v_rows FROM jsonb_array_elements(v_rows) WITH ORDINALITY AS t(x, o);

        -- Rundungsrest: die Summe der neuen Stueck muss exakt der Datei entsprechen; merged_on, weil dieselbe alte Kennung an einem
        -- anderen Tag schon einmal in dasselbe Papier gewandert sein kann
        SELECT COALESCE(sum(CASE WHEN x->>'kind' IN ('buy', 'reward') THEN 1 ELSE -1 END * (x->>'shares')::numeric), 0),
               max(o - 1) FILTER (WHERE x->>'kind' = 'buy')
        INTO v_net, v_last
        FROM jsonb_array_elements(v_rows) WITH ORDINALITY AS t(x, o)
        WHERE x->>'merged_from' = v_old->>'isin' AND (x->>'merged_on')::date = v_m.d;
        v_rows := jsonb_set(v_rows, ARRAY[v_last::text, 'shares'],
                      to_jsonb((v_rows->v_last->>'shares')::numeric + round((v_new->>'shares_signed')::numeric, 8) - v_net));
        v_notes := v_notes || jsonb_build_object('type', 'merger', 'from_isin', v_old->>'isin', 'to_isin', v_new->>'isin',
                                                 'date', v_m.d, 'name', v_new->>'name');
        -- Einstands-Fragen der alten Kennung bis hierher sind hinfaellig: ihr Einstand steckt nicht im umgezogenen Bestand. v_wait mit
        -- leeren, sonst wartete ein spaeterer Split der alten Kennung auf eine Frage, die es nicht mehr gibt.
        SELECT v_left || COALESCE(jsonb_agg(e ORDER BY (e->>'date')::date, (e->>'row_no')::int), '[]'::jsonb) INTO v_left
        FROM jsonb_array_elements(p_rows) e
        WHERE COALESCE(e->>'ext_ref', 'row' || (e->>'row_no')) IN (
            SELECT u->>'key' FROM jsonb_array_elements(v_open) u
            WHERE u->>'type' IN ('spin_off', 'free_receipt', 'buy_without_amount') AND u->>'isin' IS NOT DISTINCT FROM v_old->>'isin'
              AND COALESCE(u->>'date', u->>'row_date')::date <= v_m.d);
        SELECT COALESCE(jsonb_agg(u ORDER BY o), '[]'::jsonb) INTO v_open FROM jsonb_array_elements(v_open) WITH ORDINALITY AS t(u, o)
        WHERE NOT (u->>'type' IN ('spin_off', 'free_receipt', 'buy_without_amount') AND u->>'isin' IS NOT DISTINCT FROM v_old->>'isin'
                   AND COALESCE(u->>'date', u->>'row_date')::date <= v_m.d);
        SELECT COALESCE(jsonb_agg(w ORDER BY o), '[]'::jsonb) INTO v_wait FROM jsonb_array_elements(v_wait) WITH ORDINALITY AS t(w, o)
        WHERE NOT (w->>'pos' IS NOT DISTINCT FROM v_old->>'isin' AND (w->>'date')::date <= v_m.d);
        -- ergeben alle Zeilen der alten Kennung zusammen genau die umgezogene Stueckzahl, bestaetigt die Datei den Bestand: erledigt.
        -- Sonst (auch bei fehlender Stueckzahl) bleibt vielleicht ein Rest: eine Frage dazu, der sichere Teil steht schon.
        IF (SELECT bool_and(q->>'n' IS NOT NULL) AND round(sum((q->>'n')::numeric), 8) = round(abs((v_old->>'shares_signed')::numeric), 8)
            FROM jsonb_array_elements(v_mov) q
            WHERE q->>'pos' = v_old->>'isin' AND (q->>'date')::date <= v_m.d AND NOT (q->>'type' = 'MERGER' AND (q->>'date')::date = v_m.d)) THEN
            SELECT COALESCE(jsonb_agg(u ORDER BY o), '[]'::jsonb) INTO v_unk FROM jsonb_array_elements(v_unk) WITH ORDINALITY AS t(u, o)
            WHERE NOT (u->>'isin' IS NOT DISTINCT FROM v_old->>'isin' AND (u->>'date')::date <= v_m.d);
        ELSE
            SELECT COALESCE(jsonb_agg(CASE WHEN u->>'isin' IS NOT DISTINCT FROM v_old->>'isin' AND (u->>'date')::date <= v_m.d
                                           THEN u || jsonb_build_object('moved_to', COALESCE(v_new->>'name', v_new->>'isin')) ELSE u END ORDER BY o), '[]'::jsonb)
            INTO v_unk FROM jsonb_array_elements(v_unk || v_left) WITH ORDINALITY AS t(u, o);
        END IF;
    END LOOP;

    -- laengst geschlossen: Summe 0 und an keinem Tagesende unter null (sonst fehlen Zeilen am Anfang der Datei); Fusionen klaert ihr
    -- eigener Zweig. run zaehlt alle Zeilen eines Tages zusammen, die Reihenfolge am selben Tag steht nicht in der Datei.
    SELECT COALESCE(jsonb_agg(to_jsonb(z.pos)), '[]'::jsonb) INTO v_closed
    FROM (SELECT r.pos
          FROM (SELECT q->>'pos' AS pos, q->>'type' AS typ, (q->>'n')::numeric AS n,
                       sum((q->>'n')::numeric) OVER (PARTITION BY q->>'pos' ORDER BY (q->>'date')::date) AS run
                FROM jsonb_array_elements(v_mov) q) r
          GROUP BY 1
          HAVING bool_and(r.n IS NOT NULL) AND NOT bool_or(r.typ IS NOT DISTINCT FROM 'MERGER')
             AND round(sum(r.n), 8) = 0 AND min(round(r.run, 8)) >= 0) z;
    -- davon nur, was sonst eine Frage ausloeste: draussen, ohne Frage und ohne left_out (es gibt nichts nachzutragen)
    FOR v_m IN
        SELECT z.pos, min(z.isin) AS isin, min(z.name) AS name
        FROM (SELECT COALESCE(i->>'isin', 'sym:' || upper(i->>'symbol')) AS pos, i->>'isin' AS isin, i->>'name' AS name
              FROM jsonb_array_elements(v_unk || v_open) i) z
        WHERE v_closed ? z.pos GROUP BY 1 ORDER BY 1
    LOOP
        v_excl := v_excl || to_jsonb(v_m.pos);
        v_notes := v_notes || jsonb_build_object('type', 'closed', 'isin', v_m.isin, 'name', v_m.name);
        SELECT COALESCE(jsonb_agg(o ORDER BY i), '[]'::jsonb) INTO v_open FROM jsonb_array_elements(v_open) WITH ORDINALITY AS t(o, i)
        WHERE COALESCE(o->>'isin', 'sym:' || upper(o->>'symbol'), '') <> v_m.pos;
    END LOOP;

    -- je Position eine Frage zur ersten Zeile, deren Tag sich nicht aufhebt
    FOR v_m IN
        SELECT z.pos, bool_and(z.zero) AS zero, bool_and(z.zero OR z.u ? 'quiet') AS quiet, (array_agg(z.u ORDER BY z.zero, (z.u->>'date')::date, (z.u->>'row_no')::int))[1] AS u
        FROM (SELECT u, p.pos,
                     COALESCE(sum((u->>'shares_signed')::numeric) OVER w = 0 AND NOT bool_or(u->>'shares_signed' IS NULL) OVER w, false) AS zero
              FROM jsonb_array_elements(v_unk) u,
                   LATERAL (SELECT COALESCE(u->>'isin', 'sym:' || upper(u->>'symbol'), 'row' || (u->>'row_no')) AS pos) p
              WINDOW w AS (PARTITION BY p.pos, u->>'date')) z
        GROUP BY z.pos ORDER BY z.pos
    LOOP
        CONTINUE WHEN v_excl ? v_m.pos;
        v_r := v_m.u;
        v_key := 'shares:' || v_m.pos;
        IF v_m.zero THEN
            v_notes := v_notes || jsonb_build_object('type', 'zero_sum', 'row_type', v_r->>'type', 'isin', v_r->>'isin', 'date', v_r->>'date');
            CONTINUE;
        END IF;
        -- ohne Papier (weder Kennung noch Name) koennte niemand antworten: nur nennen
        IF NOT v_m.quiet AND COALESCE(v_r->>'isin', v_r->>'symbol', v_r->>'name') IS NOT NULL
           AND (v_dec->v_key->>'skip')::boolean IS DISTINCT FROM true THEN
            v_open := v_open || (jsonb_build_object('key', v_key, 'type', 'shares_unclear', 'isin', v_r->>'isin', 'symbol', v_r->>'symbol',
                'name', v_r->>'name', 'row_type', v_r->>'type', 'row_date', v_r->>'date', 'row_shares', (v_r->>'shares_signed')::numeric)
                || CASE WHEN v_r ? 'moved_to' THEN jsonb_build_object('moved_to', v_r->'moved_to') ELSE '{}'::jsonb END);
        ELSE
            v_notes := v_notes || (jsonb_build_object('type', 'left_out', 'key', v_key, 'isin', v_r->>'isin', 'symbol', v_r->>'symbol',
                                                     'name', v_r->>'name', 'row_type', v_r->>'type', 'missing', 'units')
                || CASE WHEN v_r ? 'moved_to' THEN jsonb_build_object('moved_to', v_r->'moved_to') ELSE '{}'::jsonb END);
        END IF;
        IF COALESCE(v_r->>'isin', v_r->>'symbol') IS NOT NULL THEN
            v_excl := v_excl || to_jsonb(v_m.pos);
            -- die Position bleibt ohnehin draussen: keine zweite Frage nach dem Einstand einer ihrer Zeilen
            SELECT COALESCE(jsonb_agg(o ORDER BY i), '[]'::jsonb) INTO v_open FROM jsonb_array_elements(v_open) WITH ORDINALITY AS t(o, i)
            WHERE NOT (o->>'type' IN ('spin_off', 'free_receipt', 'buy_without_amount')
                       AND COALESCE(o->>'isin', 'sym:' || upper(o->>'symbol'), '') = v_m.pos);
        END IF;
    END LOOP;

    RETURN jsonb_build_object('rows', v_rows, 'open_items', v_open, 'notes', v_notes, 'excluded', v_excl);
END;
$$;
