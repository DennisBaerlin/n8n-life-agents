-- ============================================================
-- fn_handoff_item (READ, STABLE) -- eine Zeile der Eintrags-Liste im Bild
--   Gedacht fuer das Registry-Feld core.advisors.handoff_item_fn (Signatur (jsonb) -> jsonb): Core malt die offenen
--   vereinbarten Plan-Aufgaben als Bild (Vorlage list) und kennt dafuer weder Werkzeuge noch Konten; diese fn macht aus einer
--   Aufgabe eine Zeile in der Zeilenform der Listen-Karte v1 (core.fn_list_card): {symbol, name, detail:[...], value, note}.
--   Name, Betrag, Rhythmus, Datum und Konto kommen allein aus dem geprueften Aufruf wanted.input (Werkzeug-Eingaben), nie aus
--   dem Freitext der Aufgabe (der Berater formuliert ihn, das Bild rechnet nichts nach); nur eine Aufgabe ohne Aufruf nimmt
--   ihren Text (auf 60 Zeichen gekuerzt) als Namen. Ein Betrag als Text zaehlt wie beim Buchen (fn_parse_numeric_or_null: "1.200" =
--   1200). Fehlt der Betrag oder ist er keine Zahl: value fehlt, note =
--   finance.handoff.amount_open ("Betrag fehlt noch"), nie eine erfundene Zahl. Waehrung = die des Kontos aus wanted.input
--   (exakter Name), sonst EUR; keine Umrechnung. Rhythmus als Baustein finance.price_up.per_* (Eintraege mit schedule_unit,
--   ein Sparziel mit monthly_savings_rate gilt als monatlich).
--   Eingabe p: {kind, text, wanted?: {tool, input}}. Rueckgabe: jsonb-Zeile, Werte als typisierte UI-Werte (core.fn_ui_money,
--   core.fn_ui_date, core.fn_ui_tpl), gerendert beim Senden in der Sprache des Empfaengers. Wirft nie.
--   Symbol: je Werkzeug-Art ein Zeichen aus dem Satz des Bild-Malers (core.fn_picture_emoji); eine Aufgabe ohne Aufruf oder mit unbekannter Art
--   bekommt das neutrale Zeichen von finance.fn_list_symbol, nie ein leeres Feld.
--   Tests: tests/db/finance/test_fn_handoff_item.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_handoff_item(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_in     jsonb := CASE WHEN jsonb_typeof(p->'wanted'->'input') = 'object' THEN p->'wanted'->'input' ELSE '{}'::jsonb END;
    v_name   text;
    v_amt_k  text;
    v_amt    numeric;
    v_acc    finance.accounts%ROWTYPE;
    v_acc_nm text;
    v_unit   text;
    v_date   date;
    v_symbol text;
BEGIN
    v_name := left(COALESCE(
        NULLIF(btrim(COALESCE(v_in->>'goal_name', v_in->>'plan_name', v_in->>'name', v_in->>'payment_name',
                              v_in->>'savings_plan_name', v_in->>'pension_name', '')), ''),
        NULLIF(btrim(COALESCE(p->>'text', '')), ''), '?'), 60);

    v_amt_k := (SELECT k FROM unnest(ARRAY['amount', 'new_amount', 'target_amount', 'monthly_savings_rate', 'contribution_amount'])
                              WITH ORDINALITY AS u(k, n) WHERE v_in->>k IS NOT NULL ORDER BY n LIMIT 1);
    v_amt := finance.fn_parse_numeric_or_null(v_in, v_amt_k, true);
    IF v_amt < 0 THEN v_amt := NULL; END IF;

    v_acc_nm := COALESCE(v_in->>'account_name', v_in->>'from_account_name', v_in->>'debit_account_name',
                         v_in->>'reserve_account_name', v_in->>'depot_name');
    IF v_acc_nm IS NOT NULL THEN
        SELECT * INTO v_acc FROM finance.accounts a WHERE lower(a.name) = lower(btrim(v_acc_nm)) LIMIT 1;
    END IF;

    v_unit := CASE WHEN v_in->>'schedule_unit' IN ('week', 'month', 'quarter', 'year') THEN v_in->>'schedule_unit'
                   WHEN v_in->>'monthly_savings_rate' IS NOT NULL THEN 'month' END;
    IF COALESCE(v_in->>'first_payment_date', '') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN
        BEGIN v_date := (v_in->>'first_payment_date')::date; EXCEPTION WHEN OTHERS THEN v_date := NULL; END;
    END IF;

    v_symbol := CASE p->'wanted'->>'tool'
        WHEN 'create_savings_goal' THEN '🎯' WHEN 'set_savings_goal' THEN '🎯'
        WHEN 'create_savings_plan' THEN '📈' WHEN 'set_savings_plan' THEN '📈'
        WHEN 'create_recurring_transfer' THEN '🐷'
        WHEN 'create_recurring_payment' THEN finance.fn_list_symbol('recurring', CASE WHEN v_in->>'direction' = 'income' THEN 'income' ELSE 'expense' END)
        WHEN 'set_recurring_payment' THEN finance.fn_list_symbol('recurring', 'expense')
        WHEN 'create_pension' THEN finance.fn_list_symbol('pension', NULL) WHEN 'set_pension' THEN finance.fn_list_symbol('pension', NULL)
        ELSE CASE p->>'kind'
            WHEN 'savings_goal' THEN '🎯' WHEN 'savings_plan' THEN '📈' WHEN 'recurring_transfer' THEN '🐷'
            WHEN 'recurring_payment' THEN finance.fn_list_symbol('recurring', 'expense')
            ELSE finance.fn_list_symbol(COALESCE(p->>'kind', ''), NULL) END END;

    RETURN jsonb_build_object(
        'symbol', v_symbol,
        'name', v_name,
        'detail', COALESCE(core.fn_list_parts(
            CASE WHEN v_date IS NOT NULL THEN core.fn_ui_tpl('core.list.from', jsonb_build_object('date', core.fn_ui_date(v_date))) END,
            CASE WHEN v_acc.id IS NOT NULL THEN to_jsonb(finance.fn_account_label(v_acc.emoji, v_acc.account_type, v_acc.name)) END),
            '[]'::jsonb),
        'value', CASE WHEN v_amt IS NOT NULL THEN core.fn_ui_money(v_amt, COALESCE(v_acc.currency, 'EUR')) END,
        'note', CASE WHEN v_amt IS NULL THEN core.fn_ui_tpl('finance.handoff.amount_open')
                     WHEN v_unit IS NOT NULL THEN core.fn_ui_tpl(finance.fn_price_up_per_key(v_unit)) END);
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('symbol', finance.fn_list_symbol('other', NULL), 'name', left(COALESCE(p->>'text', '?'), 60),
                              'detail', '[]'::jsonb, 'note', core.fn_ui_tpl('finance.handoff.amount_open'));
END;
$$;
