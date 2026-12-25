-- ============================================================
-- fn_account_everyday_per_day (READ, STABLE) -- Alltagsausgaben eines Kontos je Tag und Monat, mit Herkunft
--   Die eine Rechen-Adresse: Kontovorschau, Spar-Deckung, View und Haushalts-Rechnungen lesen nur hier.
--   source = 'account'    vom Nutzer festgelegt (accounts.everyday_monthly); hat immer Vorrang, 0 ist erlaubt
--            'estimate'   Schaetzung aus den gezaehlten Auszuegen (finance.fn_account_everyday_basis, die Auswahl-Regel),
--                         sobald sie finance.everyday_min_months x fn_everyday_month_days Tage abdecken
--            'collecting' Auszuege da, aber noch zu wenige Tage: alle Werte 0. Das heisst „fehlt noch“, nicht „keine
--                         Ausgaben“ (Texte und Zaehlungen muessen es unterscheiden)
--            'none'       kein Auszug, alle Werte 0
--   per_day     = Abgaenge ohne einmalige Grossausgaben je Tag (Kontovorschau bis zum naechsten Geldeingang)
--   per_day_net = (Abgaenge + nicht zugeordnete Eingaenge) je Tag, hoechstens 0 (Spar-Deckung ueber 24 Monate: ohne die
--                 Eingaenge faerbte die lineare Hochrechnung jedes Konto rot); einmalige Grossausgaben zaehlen hier
--                 bewusst mit (ueber 24 Monate kommen sie wieder). Bei 'account' gleich per_day.
--   per_month / per_month_net = Monatswert, einmal gerundet; bei 'account' genau der festgelegte Betrag.
--   provisional = Schaetzung, deren Auszuege das Fenster (finance.everyday_window_months) noch nicht fuellen.
--   spends      = gehen Alltagsausgaben ab? festgelegt > 0 bzw. in den Auszuegen gemessen (in der Sammelphase notfalls am
--                 fruehsten); NULL = unbekannt (kein Auszugstag). false heisst „bekannt 0“ -> kein Standard-Puffer.
--   has_history = mindestens ein Auszug (unabhaengig von source); days_counted = gezaehlte Auszugstage.
--   Rueckgabe: (per_day <= 0, per_day_net <= 0, has_history, provisional, source, per_month <= 0, per_month_net <= 0,
--   days_counted, spends)
--   Eine Aenderung des Rueckgabetyps braucht ein DROP der fn, das die View account_everyday_spending mitreisst; es
--   steht in einer V-Migration, nie hier (sonst verlaere jede spaetere Aenderung dieser Datei die
--   View still) — dazu die View-Datei mit aendern.
--   Tests: tests/db/finance/test_fn_account_everyday_per_day.sql, tests/db/finance/test_fn_account_everyday_source.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_account_everyday_per_day(p_account_id int)
RETURNS TABLE(per_day numeric, per_day_net numeric, has_history boolean, provisional boolean, source text,
              per_month numeric, per_month_net numeric, days_counted int, spends boolean)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_month_days INT := finance.fn_everyday_month_days();
    v_fixed      NUMERIC;
    v_out        NUMERIC;
    v_net        NUMERIC;
    v_early      NUMERIC;
    v_early_days INT;
BEGIN
    SELECT a.everyday_monthly INTO v_fixed FROM finance.accounts a WHERE a.id = p_account_id;
    SELECT COALESCE(sum(b.unmatched_out - b.oneoff_out) FILTER (WHERE b.counted), 0),
           COALESCE(sum(b.unmatched_out + b.unmatched_in) FILTER (WHERE b.counted), 0),
           COALESCE(sum(GREATEST(b.days, 0)) FILTER (WHERE b.counted), 0)::int,
           COALESCE(sum(b.unmatched_out - b.oneoff_out) FILTER (WHERE NOT b.counted), 0),
           COALESCE(sum(GREATEST(b.days, 0)) FILTER (WHERE NOT b.counted), 0)::int,
           count(*) > 0
    INTO v_out, v_net, days_counted, v_early, v_early_days, has_history
    FROM finance.fn_account_everyday_basis(p_account_id) b;

    per_day := 0; per_day_net := 0; per_month := 0; per_month_net := 0; provisional := false;
    IF v_fixed IS NOT NULL THEN
        source        := 'account';
        per_month     := -v_fixed;
        per_month_net := -v_fixed;
        per_day       := round(-v_fixed / finance.fn_days_per_month(), 2);
        per_day_net   := per_day;
        spends        := v_fixed > 0;
    ELSE
        spends := CASE WHEN days_counted > 0 THEN v_out < 0 WHEN v_early_days > 0 THEN v_early < 0 END;
        IF NOT has_history THEN
            source := 'none';
        ELSIF days_counted < core.fn_config_require('finance', 'finance', 'everyday_min_months')::int * v_month_days THEN
            source := 'collecting';
        ELSE
            source        := 'estimate';
            per_day       := round(v_out / days_counted, 2);
            per_day_net   := LEAST(round(v_net / days_counted, 2), 0);
            per_month     := round(v_out / days_counted * finance.fn_days_per_month(), 2);
            per_month_net := LEAST(round(v_net / days_counted * finance.fn_days_per_month(), 2), 0);
            provisional   := days_counted < core.fn_config_require('finance', 'finance', 'everyday_window_months')::int * v_month_days;
        END IF;
    END IF;
    RETURN NEXT;
END;
$$;
