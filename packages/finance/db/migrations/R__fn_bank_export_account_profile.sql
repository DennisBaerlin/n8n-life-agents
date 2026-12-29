-- ============================================================
-- fn_bank_export_account_profile (READ, STABLE) -- Datei-Import-Profil eines Kontos oder NULL
--   Ein Konto "kann Datei-Import", wenn seine Bank (sonst sein Name) zum bank_pattern eines Profils aus
--   fn_bank_export_profiles passt. Leser: fn_statements_due, fn_setup_next, fn_statement_prepare, fn_bank_export_resolve_account.
--   plpgsql (late-bound): fn_bank_export_profiles liegt alphabetisch spaeter.
--   Eingabe: p_account_id. Rueckgabe: Profil-key (text) | NULL (auch bei unbekannter Konto-id).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_bank_export_account_profile(p_account_id int)
RETURNS text LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN (SELECT pr->>'key'
            FROM finance.accounts a
            CROSS JOIN LATERAL jsonb_array_elements(finance.fn_bank_export_profiles()) pr
            WHERE a.id = p_account_id
              AND COALESCE(NULLIF(trim(a.bank), ''), a.name) ~* (pr->>'bank_pattern')
            LIMIT 1);
END;
$$;
