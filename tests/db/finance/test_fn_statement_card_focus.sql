-- ============================================================
-- test_fn_statement_card_focus -- kurze Kontostand-Karte: vorn das Wesentliche, Routine als detail, Ausnahmen bleiben sichtbar
--   C1 zwei Zahlungen: Name links, Betrag rechts (Name ist kein Katalog-Schluessel, darum label_fallback); mit Gebuehr die ganze Zeile; C2 vier: Anzahl und Summe; C3 viele Kaeufe je Art; C4 nichts offen: kein Wort davon;
--   C5 mehr Geld / weniger Geld: je eigener Satz; C6 offen = ganzer Rest: nur einmal genannt; C7 Ausnahmen sichtbar;
--   C8 nichts entfaellt: jede Zeile der vollen Karte steht noch da, in derselben Reihenfolge
-- ============================================================
BEGIN;
CREATE FUNCTION pg_temp.eq(p_t text, p_is text, p_soll text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN IF p_is IS DISTINCT FROM p_soll THEN RAISE EXCEPTION E'FAIL [%]:\n  ist  %\n  soll %', p_t, p_is, p_soll; END IF; END $$;
CREATE FUNCTION pg_temp.h(p_label text) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object('kind', 'heading', 'label', 'finance.label.statement_' || p_label) $$;
CREATE FUNCTION pg_temp.row(p_tpl text, p_name text) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object('kind', 'raw', 'value', core.fn_ui_tpl('finance.tpl.statement_' || p_tpl, jsonb_build_object('name', p_name, 'amount', core.fn_ui_money(length(p_name), 'EUR')))) $$;
CREATE FUNCTION pg_temp.f(p_label text, p_amt numeric) RETURNS jsonb LANGUAGE sql AS $$
    SELECT core.fn_ui_money(p_amt, 'EUR') || jsonb_build_object('label', 'finance.label.statement_' || p_label) $$;
CREATE FUNCTION pg_temp.n(p_note text) RETURNS jsonb LANGUAGE sql AS $$
    SELECT jsonb_build_object('kind', 'note', 'value', 'finance.note.' || p_note) $$;
-- sichtbare Zeilen, die das Bild zeigt: Ueberschriften nur, wenn darunter etwas Sichtbares steht
CREATE FUNCTION pg_temp.seen(p_lines jsonb) RETURNS text LANGUAGE sql AS $$
    SELECT string_agg(CASE WHEN e->>'kind' = 'note' THEN '!' || replace(e->>'value', 'finance.note.', '')
                           WHEN e->>'kind' = 'raw' THEN e->'value'->'params'->>'name'
                           ELSE replace(e->>'label', 'finance.label.statement_', '') || '='
                                || COALESCE((e->'params'->>'count') || '/' || (e->'params'->'amount'->>'value'), e->>'value') END, ' ' ORDER BY o)
    FROM jsonb_array_elements(p_lines) WITH ORDINALITY x(e, o)
    WHERE (e->>'detail')::boolean IS NOT TRUE AND e->>'kind' <> 'heading' $$;
CREATE FUNCTION pg_temp.focus(p_card jsonb, p jsonb) RETURNS jsonb LANGUAGE sql AS $$
    SELECT finance.fn_statement_card_focus(p_card, jsonb_build_object('currency', 'EUR', 'balance', core.fn_ui_money(1240, 'EUR'),
        'matched', '[]'::jsonb, 'trades', '[]'::jsonb, 'rest', 0, 'on_the_way', 0, 'open', 0) || p) $$;
DO $$
DECLARE
    v_two  jsonb := '[{"amount":500},{"amount":-80}]';
    v_four jsonb := '[{"amount":500},{"amount":-80},{"amount":-20},{"amount":-700}]';
    v_card jsonb := jsonb_build_array(pg_temp.f('owner_balance', 1240), pg_temp.h('matched'), pg_temp.row('matched_row', 'Kindergeld'), pg_temp.row('matched_row', 'Strom'),
                        pg_temp.h('booked'), pg_temp.row('matched_row', 'Miete'), pg_temp.h('other_heading'), pg_temp.f('rest_net', 600), pg_temp.f('rest_in', 700),
                        pg_temp.f('rest_out', -100), pg_temp.h('expenses'),
                        core.fn_ui_tpl('finance.tpl.statement_matched_row', '{"name":"Werkstatt"}') || '{"label":"finance.label.expense_everyday"}'::jsonb,
                        pg_temp.n('expense_hint'), pg_temp.n('statement_lump'));
    v_out  jsonb;
    v_exc  jsonb;
BEGIN
    v_out := pg_temp.focus(v_card, jsonb_build_object('matched', v_two, 'rest', 600));
    PERFORM pg_temp.eq('C1', pg_temp.seen(v_out), 'new_balance=1240.00 Kindergeld=10.00 Strom=5.00 everything_else=600.00');
    PERFORM pg_temp.eq('C1 Name', (SELECT string_agg(e->>'label_fallback', ',') FROM jsonb_array_elements(v_out) e), 'Kindergeld,Strom');
    PERFORM pg_temp.eq('C1 Gebuehr', pg_temp.seen(pg_temp.focus(jsonb_build_array(pg_temp.h('matched'), pg_temp.row('transfer_fee_row', 'Tagesgeld')), '{"matched":[{"amount":-9}]}')),
        'new_balance=1240.00 Tagesgeld');
    PERFORM pg_temp.eq('C4', (v_out::text LIKE '%statement_open%' OR v_out::text LIKE '%on_the_way%')::text, 'false');

    -- 500 - 80 - 20 - 700 = -300
    v_out := pg_temp.focus(jsonb_build_array(pg_temp.h('matched'), pg_temp.row('matched_row', 'A'), pg_temp.row('matched_row', 'B'), pg_temp.row('matched_row', 'C'), pg_temp.row('matched_row', 'D')),
                           jsonb_build_object('matched', v_four));
    PERFORM pg_temp.eq('C2', pg_temp.seen(v_out), 'new_balance=1240.00 recognised=4/-300.00');

    -- Kaeufe 100 + 150 + 50 = 300, ein Verkauf 90, Steuer darauf 5
    v_out := pg_temp.focus(jsonb_build_array(pg_temp.h('trades'), pg_temp.row('trade_row', 'A'), pg_temp.row('trade_row', 'B'), pg_temp.row('trade_row', 'C'), pg_temp.row('trade_row', 'D')),
                 '{"trades":[{"kind":"buy","amount":-100},{"kind":"buy","amount":-150},{"kind":"buy","amount":-50},{"kind":"sell","amount":90,"tax":-5}]}');
    PERFORM pg_temp.eq('C3', pg_temp.seen(v_out), 'new_balance=1240.00 buys=3/-300.00 sells=1/90.00 trade_tax=-5.00');

    v_out := pg_temp.focus('[]', '{"rest":600,"open":38.50}');
    PERFORM pg_temp.eq('C5 mehr', pg_temp.seen(v_out), 'new_balance=1240.00 everything_else=600.00 open_part=38.50 !statement_open_in');
    v_out := pg_temp.focus('[]', '{"rest":-600,"open":-38.50,"on_the_way":-90}');
    PERFORM pg_temp.eq('C5 weniger', pg_temp.seen(v_out), 'new_balance=1240.00 everything_else=-600.00 on_the_way=-90.00 open_part=-38.50 !statement_open_out');
    PERFORM pg_temp.eq('C5 Betrag im Satz ohne Vorzeichen', (SELECT e->'params'->'amount'->>'value' FROM jsonb_array_elements(v_out) e WHERE e->>'kind' = 'note'), '38.50');
    v_out := pg_temp.focus('[]', '{"rest":38.50,"open":38.50}');
    PERFORM pg_temp.eq('C6', pg_temp.seen(v_out), 'new_balance=1240.00 open=38.50 !statement_open_in');

    v_exc := jsonb_build_array(pg_temp.f('drift', 30), pg_temp.n('statement_drift'), pg_temp.h('changed'), pg_temp.row('changed_row', 'Strom teurer'),
                 pg_temp.h('booked'), pg_temp.row('matched_row', 'Miete'), pg_temp.row('transfer_fee_row', 'Gebuehr nachgebucht'),
                 pg_temp.h('missing'), pg_temp.row('missing_row', 'Verein fehlt'), pg_temp.h('not_booked'), pg_temp.row('matched_row', 'Sparplan offen'),
                 pg_temp.h('unknown'), pg_temp.row('matched_row', 'Fremde Lastschrift'), pg_temp.h('trades_blocked'), pg_temp.row('trade_blocked_row', 'Verkauf offen'),
                 pg_temp.h('export_unknown'), pg_temp.row('export_unknown_row', 'Unbekannte Art'), pg_temp.h('other_heading'), pg_temp.f('interest_correction', 2),
                 pg_temp.f('everyday', -100), pg_temp.n('statement_export_starts_late'), pg_temp.n('statement_lump'), pg_temp.n('iban_learned'), pg_temp.n('zz_neuer_hinweis'));
    v_out := pg_temp.focus(v_exc, '{}');
    PERFORM pg_temp.eq('C7', pg_temp.seen(v_out), 'new_balance=1240.00 drift=30.00 !statement_drift Strom teurer Gebuehr nachgebucht Verein fehlt Sparplan offen '
        || 'Fremde Lastschrift Verkauf offen Unbekannte Art interest_correction=2.00 !statement_export_starts_late !iban_learned !zz_neuer_hinweis');

    PERFORM pg_temp.eq('C8', (SELECT jsonb_agg(e - 'detail' ORDER BY o) FROM jsonb_array_elements(v_out) WITH ORDINALITY x(e, o)
                              WHERE o > jsonb_array_length(v_out) - jsonb_array_length(v_exc))::text, v_exc::text);
    RAISE NOTICE 'PASS [C1-C8 kurze Kontostand-Karte]';
END $$;
ROLLBACK;
