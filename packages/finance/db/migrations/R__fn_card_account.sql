-- ============================================================
-- finance.fn_card_account(p_account_id) (READ, STABLE) -- ein Konto fuer die Karten-Vorlage notice: Zeichen, Name, darunter die Bank
--   Zeichen und Name wie ueberall (finance.fn_app_account_value: ein Zeichen vorn im Namen ist das Zeichen des Kontos). Ohne Bank fehlt detail,
--   dann zeigt die Karte keine Zeile dafuer (Karten-Regel 2 in docs/reference/ui.md).
--   RUECKGABE: {symbol, name, detail?}; unbekanntes Konto -> NULL.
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
