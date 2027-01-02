-- ============================================================
-- finance.fn_card_account(p_account_id) (READ, STABLE) -- ein Konto fuer die Karten-Vorlage notice: Zeichen, Name, darunter die Bank
--   Zeichen und Name wie ueberall (finance.fn_app_account_value: ein Zeichen vorn im Namen ist das Zeichen des Kontos). Ohne Bank fehlt detail,
--   dann zeigt die Karte keine Zeile dafuer (Karten-Regel 2 in docs/reference/ui.md).
--   RUECKGABE: {symbol, name, detail?}; unbekanntes Konto -> NULL.
--   Familie: fn_card_month_day(p_day) (READ) = Monatstag eines monatlichen Auftrags als Textbaustein („am 1. jedes Monats“, „am Monatsende“); p_day wie
--   schedule_day_of_month, ohne festen Tag gibt der Aufrufer den Tag des Ankers (first_payment_date).
--   Familie: fn_card_change(p_before, p_after) (READ) = Vorher/Nachher-Paar der Karten-Vorlage notice; Werte als Text oder Textbaustein.
--   Tests: tests/db/finance/test_fn_card_account.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_card_account(p_account_id int)
RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT jsonb_strip_nulls(jsonb_build_object('symbol', v.a->>'symbol', 'name', v.a->>'name', 'detail', NULLIF(btrim(a.bank), '')))
      FROM finance.accounts a CROSS JOIN LATERAL finance.fn_app_account_value(a.emoji, a.account_type, a.name, a.bank) v(a)
     WHERE a.id = p_account_id;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_account(int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_month_day(p_day int)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN CASE WHEN p_day > 0 AND core.fn_ui_month_day(p_day) <> core.fn_ui_month_day(-1) THEN core.fn_ui_tpl('finance.card.every_month_day', jsonb_build_object('day', p_day::text))
                ELSE core.fn_ui_month_day(p_day) END;
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_month_day(int) FROM public;

CREATE OR REPLACE FUNCTION finance.fn_card_change(p_before jsonb, p_after jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN jsonb_build_object('change', jsonb_build_object(
        'before', jsonb_build_object('label', core.fn_ui_tpl('finance.card.before'), 'value', p_before),
        'after', jsonb_build_object('label', core.fn_ui_tpl('finance.card.after'), 'value', p_after)));
END;
$$;
REVOKE ALL ON FUNCTION finance.fn_card_change(jsonb, jsonb) FROM public;
