-- ============================================================
-- core.fn_currency_rate (READ-ONLY) — Wechselkurs ueber die Anbieter-Registry, die eine Rechenstelle
--   Eingabe: p_base, p_quote (ISO-4217-Code, drei Grossbuchstaben).
--   Fragt die Anbieter der Registry core.rate_providers (Manifest-Block rate_providers, §3.14) der Reihe nach (nach Paket),
--   ueberspringt inaktive Pakete und fns, die es nicht gibt (to_regprocedure-Guard), und nimmt den ersten Treffer mit Kurs.
--   Ein Fehler im Anbieter zaehlt wie "kein Kurs" (naechster Anbieter): die Waehrungs-Anzeige darf nie eine Meldung kippen.
--   Rueckgabe: {rate, as_of} (rate = Einheiten p_quote je 1 p_base, as_of = Datum des Kurses; rate numeric auf 6 Stellen
--   gerundet) oder NULL (kein Anbieter, kein Kurs, ungueltiger Code). Gleiche Waehrung -> {rate 1, as_of heute}.
--   SECURITY INVOKER: Aufrufer ist ein DEFINER-Fenster (core.fn_get_llm_cost_report) unter dem Besitzer; kein Grant an Rollen.
--   Tests: tests/db/core/test_fn_currency_rate.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_currency_rate(p_base text, p_quote text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = pg_catalog, core
AS $$
DECLARE
    v_p    record;
    v_rate numeric;
    v_asof date;
BEGIN
    IF p_base IS NULL OR p_quote IS NULL OR p_base !~ '^[A-Z]{3}$' OR p_quote !~ '^[A-Z]{3}$' THEN
        RETURN NULL;
    END IF;
    IF p_base = p_quote THEN
        RETURN jsonb_build_object('rate', 1, 'as_of', current_date);
    END IF;
    FOR v_p IN SELECT r.package, r.rate_fn FROM core.rate_providers r ORDER BY r.package LOOP
        CONTINUE WHEN NOT core.fn_package_active(v_p.package)
                   OR to_regprocedure(v_p.rate_fn || '(text,text,date)') IS NULL;
        BEGIN
            EXECUTE format('SELECT rate, as_of FROM %s($1, $2, $3)', v_p.rate_fn)
               INTO v_rate, v_asof USING p_base, p_quote, current_date;
        EXCEPTION WHEN OTHERS THEN
            CONTINUE;
        END;
        IF v_rate IS NOT NULL AND v_rate > 0 AND v_asof IS NOT NULL THEN
            RETURN jsonb_build_object('rate', round(v_rate, 6), 'as_of', v_asof);
        END IF;
    END LOOP;
    RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION core.fn_currency_rate(text, text) FROM public;
DO $$ BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'context_ro') THEN
        REVOKE ALL ON FUNCTION core.fn_currency_rate(text, text) FROM context_ro;
    END IF;
END $$;
