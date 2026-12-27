-- ============================================================
-- fn_statement_card_focus (rein) -- Kontostand-Karte fuer Laien: vorn das Wesentliche, die volle Karte als Einzelheiten
--   Setzt neuen Stand, erkannte Zahlungen, Kaeufe/Verkaeufe, den Rest als eine Summe und den ungeklaerten Teil voran und markiert
--   in der vollen Karte dahinter Routine mit detail:true. Das Bild laesst detail-Zeilen weg (object_picture.js), die Text-Fassung
--   (Knopf "Details zeigen") zeigt alles. Eine unbekannte Zeile bleibt sichtbar: Ausnahmen duerfen nie still verschwinden.
--   Eingabe: p_card = volle Kartenzeilen; p = {currency, balance (typisierter Wert: der Stand, der danach gespeichert ist), after (Buchungen von heute,
--   die erst die naechste Datei bringt; 0, wenn im System von heute schon etwas steht: dann fehlt nichts oder nicht genau das),
--   owner (Stand der App dazu), matched[], trades[], rest, on_the_way, open}.
--   Rueckgabe: jsonb-Array der Kartenzeilen. Tests: tests/db/finance/test_fn_statement_card_focus.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_statement_card_focus(p_card jsonb, p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    c_rows    CONSTANT int := 3;   -- so viele Zeilen zeigt das Bild einzeln, mehr werden Anzahl und Summe; feste Bildaufteilung (cards.list_max_rows gilt fuer Listen)
    c_fields  CONSTANT text[] := ARRAY['statement_period', 'statement_opening', 'statement_closing', 'statement_owner_balance', 'statement_after_period',
        'statement_pending_settled', 'statement_other_diff', 'statement_rest_net', 'statement_rest_in',
        'statement_rest_out', 'statement_rest_other', 'statement_rest_pending', 'statement_unexplained_in', 'statement_unexplained_out', 'statement_everyday', 'statement_everyday_oneoff'];
    c_notes   CONSTANT text[] := ARRAY['statement_lump', 'statement_export_gap_settled', 'statement_export_gap_unexplained', 'expense_hint',
        'statement_insurance_premium_missing'];
    v_cur     text := p->>'currency';
    v_rest    numeric := (p->>'rest')::numeric;
    v_open    numeric := (p->>'open')::numeric;
    v_full    jsonb;
    v_matched jsonb;
    v_trades  jsonb;
    v_top     jsonb;
BEGIN
    WITH l AS (
        SELECT e, o, count(*) FILTER (WHERE e->>'kind' = 'heading') OVER (ORDER BY o) AS grp
        FROM jsonb_array_elements(p_card) WITH ORDINALITY x(e, o)
    ), b AS (
        SELECT e, o, split_part(first_value(e->>'label') OVER (PARTITION BY grp ORDER BY o), '.', 3) AS block,
               split_part(e->>'label', '.', 3) AS label, e->'value'->>'value' AS tpl
        FROM l
    )
    SELECT COALESCE(jsonb_agg(CASE WHEN CASE e->>'kind'
                   WHEN 'heading' THEN false
                   WHEN 'note' THEN split_part(e->>'value', '.', 3) = ANY(c_notes)
                   WHEN 'raw' THEN block IN ('statement_matched', 'statement_trades', 'statement_expenses') OR (block = 'statement_booked' AND tpl = 'finance.tpl.statement_matched_row')
                                   OR tpl = 'finance.tpl.statement_interest_correction_row'
                   ELSE block = 'statement_expenses' OR label = ANY(c_fields) END
               THEN e || '{"detail":true}'::jsonb ELSE e END ORDER BY o), '[]'::jsonb),
           COALESCE(jsonb_agg(e ORDER BY o) FILTER (WHERE block = 'statement_matched' AND e->>'kind' = 'raw'), '[]'::jsonb),
           COALESCE(jsonb_agg(e ORDER BY o) FILTER (WHERE block = 'statement_trades' AND e->>'kind' = 'raw'), '[]'::jsonb)
    INTO v_full, v_matched, v_trades
    FROM b;

    v_top := jsonb_build_array((p->'balance') || '{"label":"finance.label.statement_new_balance"}'::jsonb)
        || CASE WHEN jsonb_array_length(v_matched) <= c_rows
                -- Name links, Betrag rechts; traegt die Zeile mehr (Gebuehr, Stueck), bleibt sie ganz
                THEN (SELECT COALESCE(jsonb_agg(CASE WHEN m->'value'->>'value' NOT IN ('finance.tpl.statement_matched_row', 'finance.tpl.statement_matched_row_new') THEN m
                                                     ELSE (m->'value'->'params'->'amount')
                                                          || CASE WHEN jsonb_typeof(m->'value'->'params'->'name') = 'object' THEN jsonb_build_object('label', m->'value'->'params'->'name'->>'value')
                                                                  ELSE jsonb_build_object('label', m->'value'->'params'->>'name', 'label_fallback', m->'value'->'params'->>'name') END END ORDER BY o), '[]'::jsonb)
                      FROM jsonb_array_elements(v_matched) WITH ORDINALITY x(m, o))
                ELSE (SELECT jsonb_build_array(core.fn_ui_tpl('finance.tpl.statement_count_sum', jsonb_build_object(
                                 'count', count(*), 'amount', core.fn_ui_money(sum((m->>'amount')::numeric), v_cur)))
                             || '{"label":"finance.label.statement_recognised"}'::jsonb)
                      FROM jsonb_array_elements(p->'matched') m) END
        || CASE WHEN jsonb_array_length(v_trades) <= c_rows THEN v_trades
                ELSE (SELECT COALESCE(jsonb_agg(CASE s.kind WHEN 'reward' THEN core.fn_ui_num(s.n)
                                                            ELSE core.fn_ui_tpl('finance.tpl.statement_count_sum', jsonb_build_object(
                                                                     'count', s.n, 'amount', core.fn_ui_money(s.amt, v_cur))) END
                                         || jsonb_build_object('label', CASE s.kind WHEN 'buy' THEN 'finance.label.statement_buys' WHEN 'sell' THEN 'finance.label.statement_sells'
                                                                 WHEN 'reward' THEN 'finance.label.statement_rewards' ELSE 'finance.label.statement_dividends' END) ORDER BY s.kind), '[]'::jsonb)
                      -- jede andere Art bucht apply als Dividende
                      FROM (SELECT CASE WHEN t->>'kind' IN ('buy', 'sell', 'reward') THEN t->>'kind' ELSE 'dividend' END AS kind,
                                   count(*) AS n, sum((t->>'amount')::numeric) AS amt
                            FROM jsonb_array_elements(p->'trades') t GROUP BY 1) s)
                     || (SELECT CASE WHEN sum((t->>'tax')::numeric) <> 0 THEN jsonb_build_array(core.fn_ui_money(sum((t->>'tax')::numeric), v_cur)
                                         || '{"label":"finance.label.statement_trade_tax"}'::jsonb) ELSE '[]'::jsonb END
                         FROM jsonb_array_elements(p->'trades') t) END
        -- ist der ganze Rest ungeklaert, staende derselbe Betrag zweimal da
        || CASE WHEN v_rest <> 0 AND v_rest <> v_open THEN jsonb_build_array(core.fn_ui_money(v_rest, v_cur, true)
                    || '{"label":"finance.label.statement_everything_else"}'::jsonb) ELSE '[]'::jsonb END
        || CASE WHEN (p->>'on_the_way')::numeric <> 0 THEN jsonb_build_array(core.fn_ui_money((p->>'on_the_way')::numeric, v_cur, true)
                    || '{"label":"finance.label.statement_on_the_way"}'::jsonb) ELSE '[]'::jsonb END
        -- sonst wundert sich, wer in der App schon den Stand von heute sieht; zuletzt, sonst wirken die Betraege darueber, als gingen sie davon noch ab
        || CASE WHEN (p->>'after')::numeric <> 0 THEN jsonb_build_array(core.fn_ui_money((p->>'after')::numeric, v_cur, true)
                    || '{"label":"finance.label.statement_after_period"}'::jsonb,
                    core.fn_ui_money((p->>'owner')::numeric, v_cur) || '{"label":"finance.label.statement_owner_balance"}'::jsonb) ELSE '[]'::jsonb END
        || CASE WHEN v_open <> 0 THEN jsonb_build_array(
                    core.fn_ui_money(v_open, v_cur, true) || jsonb_build_object('label', CASE WHEN v_rest <> 0 AND v_rest <> v_open THEN 'finance.label.statement_open_part' ELSE 'finance.label.statement_open' END),
                    jsonb_build_object('kind', 'note', 'value', CASE WHEN v_open > 0 THEN 'finance.note.statement_open_in' ELSE 'finance.note.statement_open_out' END,
                                       'params', jsonb_build_object('amount', core.fn_ui_money(abs(v_open), v_cur)))) ELSE '[]'::jsonb END;
    RETURN v_top || '[{"kind":"heading","label":"finance.label.statement_details","detail":true}]'::jsonb || v_full;
END;
$$;
