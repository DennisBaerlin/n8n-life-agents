-- ============================================================
-- finance.fn_app_account_value(p_emoji, p_type, p_name, p_bank, p_tap_id) (READ, IMMUTABLE) — Konto-Wert der Mini-App
--   Typisierter Wert {kind:'account', symbol, badge, name} fuer Zeilen- und Detail-Labels und Titel-Parameter
--   (docs/package-contract.md §3.12): der Renderer zeigt ihn als Kachel mit Zeichen und Bank-Kuerzel am Rand.
--   Eingabe: p_emoji/p_type (accounts.emoji, account_type), p_name (Anzeigename), p_bank (Bank bzw. Kreditgeber).
--   symbol = finance.fn_account_emoji (wie im Chat); beginnt der Name schon mit einem Listen-Zeichen, wird dieses das
--   Zeichen und faellt aus dem Namen (kein zweites, wie fn_account_label; besteht der Name nur aus dem Zeichen, bleibt er
--   stehen). badge = finance.fn_bank_initials; NULL ohne Bank oder wenn der Name das erste tragende Bank-Wort schon als
--   ganzes Wort enthaelt. Spalten statt Konto-ID: bei
--   Krediten kommen Name und Kreditgeber aus finance.loans, nicht vom Kreditkonto. plpgsql, weil fn_bank_* in einer
--   alphabetisch spaeteren R__-Datei entstehen.
--   p_tap_id (optional): Konto-ID, deren Zeichen die Person aus der App aendern darf (die Bildschirm-fn setzt sie nur nach
--   core.fn_app_can_act) -> Feld tap = „acem:<id>“, die Seite haengt beim Tipp „:<zeichen>“ an. Ohne ID kein tap, und
--   keins bei einem Namen mit Zeichen vorn: das gespeicherte Zeichen bliebe vom Namen verdeckt (Wahl ohne Wirkung).
--   RUECKGABE: jsonb {kind, symbol, badge, name[, tap]}
--   Tests: tests/db/finance/test_fn_app_account_value.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_app_account_value(p_emoji text, p_type finance.account_type, p_name text, p_bank text,
                                                        p_tap_id int DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, finance, pg_temp
AS $$
DECLARE
    v_rest  text := finance.fn_account_name_without_emoji(p_name);
    v_first text := (finance.fn_bank_words(p_bank))[1];
BEGIN
    RETURN jsonb_build_object(
        'kind', 'account',
        'symbol', CASE WHEN v_rest IS NOT NULL THEN left(btrim(p_name), 1) ELSE finance.fn_account_emoji(p_emoji, p_type) END,
        'badge', CASE WHEN v_first IS NULL OR p_name ~* ('\m' || v_first || '\M') THEN NULL ELSE finance.fn_bank_initials(p_bank) END,
        'name', COALESCE(NULLIF(v_rest, ''), p_name))
        || CASE WHEN p_tap_id IS NULL OR v_rest IS NOT NULL THEN '{}'::jsonb ELSE jsonb_build_object('tap', 'acem:' || p_tap_id) END;
END;
$$;

-- fn_app_account_ref: Konto-Wert eines Kontos ueber seine ID (Name, Zeichen, Bank vom Konto selbst); unbekannt -> NULL.
CREATE OR REPLACE FUNCTION finance.fn_app_account_ref(p_account_id int)
RETURNS jsonb LANGUAGE sql STABLE
SET search_path = pg_catalog, finance, pg_temp
AS $$
    SELECT finance.fn_app_account_value(a.emoji, a.account_type, a.name, a.bank) FROM finance.accounts a WHERE a.id = p_account_id;
$$;
