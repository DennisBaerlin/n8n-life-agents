-- ============================================================
-- finance.fn_app_account_value(p_emoji, p_type, p_name, p_bank) (READ, IMMUTABLE) — Konto-Wert der Mini-App
--   Typisierter Wert {kind:'account', symbol, badge, name} fuer Zeilen- und Detail-Labels und Titel-Parameter
--   (docs/package-contract.md §3.12): der Renderer zeigt ihn als Kachel mit Zeichen und Bank-Kuerzel am Rand.
--   symbol = finance.fn_account_emoji (wie im Chat); beginnt der Name schon mit einem Listen-Zeichen, wird dieses das
--   Zeichen und faellt aus dem Namen (kein zweites, wie fn_account_label). badge = finance.fn_bank_initials, NULL ohne
--   Bank oder wenn der Name das erste tragende Bank-Wort schon als ganzes Wort enthaelt. Spalten statt Konto-ID: bei
--   Krediten kommen Name und Kreditgeber aus finance.loans, nicht vom Kreditkonto. plpgsql, weil fn_bank_* in einer
--   alphabetisch spaeteren R__-Datei entstehen.
--   RUECKGABE: jsonb {kind, symbol, badge, name}
--   Tests: tests/db/finance/test_fn_app_account_value.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_app_account_value(p_emoji text, p_type finance.account_type, p_name text, p_bank text)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, finance, pg_temp
AS $$
DECLARE
    v_rest  text := NULLIF(finance.fn_account_name_without_emoji(p_name), '');
    v_first text := (finance.fn_bank_words(p_bank))[1];
BEGIN
    RETURN jsonb_build_object(
        'kind', 'account',
        'symbol', CASE WHEN v_rest IS NOT NULL THEN left(btrim(p_name), 1) ELSE finance.fn_account_emoji(p_emoji, p_type) END,
        'badge', CASE WHEN v_first IS NULL OR p_name ~* ('\m' || v_first || '\M') THEN NULL ELSE finance.fn_bank_initials(p_bank) END,
        'name', COALESCE(v_rest, p_name));
END;
$$;
