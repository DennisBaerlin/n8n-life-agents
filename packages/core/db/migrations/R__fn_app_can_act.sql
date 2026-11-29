-- ============================================================
-- core.fn_app_can_act(p_person_id, p_prefix) (READ) — darf diese Person diesen Callback-Prefix aus der Mini-App tippen?
--   Die eine Antwort fuer Anzeige (Tipp-Feld tap im Konto-Wert, finance.fn_app_account_value) und Eingang
--   (core.fn_app_action): Prefix in core.callback_handlers mit app_allowed UND Paket aktiv (core.fn_package_active, wie
--   ein Bildschirm) UND (Rolle owner ODER member_permeable).
--   Dispatcher (core.fn_dispatch_callback) und Handler pruefen danach selbst noch einmal (Zero-Trust).
--   Unbekannte Person, unbekannter Prefix oder NULL -> false. plpgsql, weil core.fn_household_persons in einer
--   alphabetisch spaeteren R__-Datei entsteht. DEFINER: die Bildschirm-fns der Pakete rufen sie unter ihrer Rolle.
--   RUECKGABE: boolean
--   Tests: tests/db/finance/test_fn_app_action.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_app_can_act(p_person_id text, p_prefix text)
RETURNS boolean
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN COALESCE((SELECT h.app_allowed AND core.fn_package_active(h.package) AND (h.member_permeable OR hp.role = 'owner')
                       FROM core.callback_handlers h
                       JOIN core.fn_household_persons() hp ON hp.person_id = p_person_id
                      WHERE h.prefix = p_prefix), false);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_app_can_act(text, text) FROM public;
