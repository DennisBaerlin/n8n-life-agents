-- ============================================================
-- fn_setup_session_cutoff (READ, STABLE) -- Zeitpunkt, vor dem eine Einrichtungs-Sitzung abgelaufen ist
--   Eine Frist fuer jede Stelle, die eine offene finance.setup_session sucht (created_at > Grenze) oder abgelaufene
--   loescht (created_at <= Grenze): fn_setup_begin, fn_setup_answer, fn_setup_next, fn_setup_reanchor,
--   fn_import_positions_from_export, das Sitzungs-Angebot in fn_opening_balance_origin. Tage aus finance.setup_session_days.
--   Eingabe: keine. Rueckgabe: timestamptz = now() - setup_session_days.
--   Tests: tests/db/finance/test_fn_setup_session_cutoff.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_setup_session_cutoff()
RETURNS timestamptz LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN now() - make_interval(days => core.fn_config_require('finance', 'finance', 'setup_session_days')::int);
END;
$$;
