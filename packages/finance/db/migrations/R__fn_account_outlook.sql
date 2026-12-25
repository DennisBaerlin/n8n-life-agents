-- ============================================================
-- fn_account_outlook (READ, STABLE, RAISE-frei) -- Deckungs-Vorschau eines Kontos
--   "Reicht das Geld bis zum naechsten Geldeingang?" — die eine Rechen-Adresse fuer die Antwort nach dem Monats-Check
--   (fn_apply_bank_statement), die Berater-Warnung account_coverage (fn_advisor_review) und die Bruecke des
--   Mini-App-Bildschirms „Konten“. Die DB rechnet, das LLM formuliert nur. Eingabe: p_account_id (nur cash-Konten).
--   Modell (Einzelumsaetze werden nicht gespeichert, ausser groesseren in statement_expenses -> Alltagsausgaben sind eine Schaetzung):
--     d0 = Tag nach dem bestaetigten Stand (last_reconciled_at, sonst heute).
--     Stand(d) = Tagesreihe des einen Rechenkerns finance.fn_account_projection(konto, d0, Horizont, Alltag je Tag)
--     (Basis = Saldo zum Vortag von d0 + Buchungen + offene Dauerauftrags-Vorkommen; Transfer-Ziel in Zielwaehrung);
--     derselbe Kern rechnet die Spar-Deckung fn_account_funding. Alltagsausgaben je Tag =
--     finance.fn_account_everyday_per_day (festgelegt oder geschaetzt; everyday_source collecting/none = 0, weil unbekannt).
--     Horizont = naechstes Vorkommen der groessten Einnahme auf dieses Konto (Einnahme oder Transfer-Ziel) nach heute,
--     sonst heute + 31. Tiefster Stand ueber [heute, Horizont].
--   statement_age_days = Tage seit dem bestaetigten Stand (NULL ohne Abgleich): der Alltag laeuft ab d0 ohne Obergrenze,
--   ein alter Auszug drueckt die Vorschau also beliebig tief -> fn_advisor_review warnt ab finance.statement_stale_days
--   nicht mehr vor Unterdeckung, sondern meldet den veralteten Auszug.
--   Puffer = accounts.min_balance (Kontowaehrung, buffer_source 'account'); sonst 0 (buffer_source 'none') ohne
--   erwarteten Abgang oder mit Alltag bekannt 0 (festgelegt oder in den Auszuegen gemessen: spends = false), auch wenn Sparplaene
--   oder Dauerauftraege abgehen: der Puffer faengt nur die Alltags-Schaetzung ab, ein Minus bleibt ein Fehlbetrag; mit
--   Alltag oder unbekanntem Alltag und Abgang core.config finance.coverage_buffer_eur (Default 250) in die Kontowaehrung
--   umgerechnet (buffer_source 'default'). outflow_expected = Abgang in der Reihe bis zum Horizont (planned_out + booked_out < 0),
--   Alltagsausgaben (spends, auch waehrend der Sammelphase) oder eine laufende bzw. erfasste kuenftige Abbuchung von diesem
--   Konto (Dauerauftrag, Sparplan, Uebertrag weg, Kreditrate; active_/upcoming_recurring_payments), auch hinter dem Horizont.
--   planned_out / planned_in = noch offene Vorkommen, booked_out / booked_in = seit d0 schon Gebuchtes, beide bis zum Horizont.
--   Bruecke = Teilsummen derselben Reihe von d0 bis min_date: base (Saldo zum Vortag von d0;
--   weicht er vom bestaetigten Stand ab, steht eine rueckdatierte Buchung dazwischen) + booked + out + in + everyday
--   = min_projected exakt. confirmed = bestaetigter Stand (NULL ohne Abgleich).
--   Erste Fehltage ab heute, aus derselben Reihe: short_date = erster Tag unter dem Puffer, negative_date = erster Tag
--   im Minus (je NULL, wenn keiner). Wann das Geld fehlt, steht dort; min_date nennt nur den tiefsten Stand, der bei
--   wiederkehrenden Abgaengen Wochen spaeter liegt.
--   Vorschlag bei Unterschreitung: Umbuchung (auf 50 aufgerundet) bis 2 Tage vor short_date von dem cash-Konto gleicher
--   Waehrung mit dem groessten freien Saldo (account_reserve_status: Saldo - Ruecklage), wenn es den Betrag hat; nie von
--   einem Kinderkonto (Eigentuemer role child, core.fn_household_persons): der Vorschlag geht ohne LLM in Karte/Alert.
--   Konto immer mit Zeichen: account_label / suggestion.from_account_label (finance.fn_account_label) sind die Anzeige-Werte,
--   account_name / from_account die reinen Namen fuer Maschinen.
--   Rueckgabe: {ok, account_id, account_name, account_label, currency, confirmed_balance, confirmed_as_of, statement_age_days, estimated_today,
--   next_income_date, next_income_name, next_income_amount, next_income_rp_id, horizon_end, planned_out, planned_in, booked_out, booked_in, everyday_per_day,
--   everyday_per_month, everyday_source (account|estimate|collecting|none), everyday_days (gezaehlte Auszugstage),
--   everyday_known (false = Alltag fehlt in der Rechnung: kein Auszug oder Schaetzung noch nicht gestartet),
--   everyday_spends (gehen Alltagsausgaben ab, auch vor dem Start der Schaetzung; NULL = unbekannt), has_history, provisional, min_projected, min_date, short_date, negative_date, buffer, buffer_source (account|none|default),
--   outflow_expected, shortfall,
--   bridge:{from, base, confirmed, booked, out, in, everyday, days},
--   suggestion:{amount, by_date, from_account, from_account_label} | null} | {ok:false, reason} (kein cash-Konto)
--   Tests: tests/db/finance/test_fn_account_outlook.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_account_outlook(p_account_id int)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_acct     finance.accounts%ROWTYPE;
    v_today    DATE := CURRENT_DATE;
    v_d0       DATE;
    v_base     NUMERIC;
    v_per_day  NUMERIC := 0;
    v_hist     BOOLEAN;
    v_prov     BOOLEAN;
    v_ev       RECORD;
    v_inc_name TEXT;
    v_inc_amt  NUMERIC;
    v_inc_rp   INT;
    v_horizon  DATE;
    v_inc_date DATE;
    v_min      NUMERIC;
    v_min_date DATE;
    v_est      NUMERIC;
    v_out      NUMERIC;
    v_in       NUMERIC;
    v_bk_out   NUMERIC;
    v_bk_in    NUMERIC;
    v_buffer   NUMERIC;
    v_bsrc     TEXT;
    v_outx     BOOLEAN;
    v_short    NUMERIC;
    v_sugg     JSONB;
    v_bridge   JSONB;
    v_days     DATE[];
    v_bals     NUMERIC[];
    v_short_on DATE;
    v_neg_on   DATE;
BEGIN
    SELECT * INTO v_acct FROM finance.accounts WHERE id = p_account_id;
    IF NOT FOUND OR v_acct.account_type <> 'cash' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'Outlook is only available for cash accounts.');
    END IF;
    v_d0   := COALESCE(v_acct.last_reconciled_at + 1, v_today);
    v_base := COALESCE(finance.fn_get_balance_as_of(p_account_id, v_d0 - 1), 0);

    SELECT * INTO v_ev FROM finance.fn_account_everyday_per_day(p_account_id);
    v_per_day := v_ev.per_day;
    v_hist    := v_ev.has_history;
    v_prov    := v_ev.provisional;

    -- groesste Einnahme auf dieses Konto (Einnahme-rp oder Transfer-Ziel), naechstes offenes Vorkommen nach heute.
    -- Quelle = fn_recurring_due_open (kennt Status/Gueltigkeit; ein erst kuenftig startendes Gehalt zaehlt mit).
    SELECT o.due_date, r.name, r.id INTO v_inc_date, v_inc_name, v_inc_rp
    FROM finance.fn_recurring_due_open(v_today + 1, v_today + 400) o
    JOIN finance.recurring_payments r ON r.id = o.recurring_payment_id
    WHERE ((r.account_id = p_account_id AND r.amount > 0 AND r.target_account_id IS NULL) OR r.target_account_id = p_account_id)
      AND NOT finance.fn_tax_refund_expected(r.id)
    ORDER BY abs(r.monthly_equivalent) DESC, o.due_date, r.id LIMIT 1;
    v_horizon := COALESCE(v_inc_date, v_today + 31);

    WITH s AS (
        SELECT * FROM finance.fn_account_projection(p_account_id, v_d0, v_horizon, v_per_day)
    )
    SELECT (SELECT s.bal FROM s WHERE s.day = GREATEST(v_today, v_d0)),
           (SELECT s.bal FROM s WHERE s.day >= v_today ORDER BY s.bal, s.day LIMIT 1),
           (SELECT s.day FROM s WHERE s.day >= v_today ORDER BY s.bal, s.day LIMIT 1),
           (SELECT COALESCE(sum(s.planned_out), 0) FROM s),
           (SELECT COALESCE(sum(s.planned_in), 0) FROM s),
           (SELECT COALESCE(sum(s.outflow - s.planned_out), 0) FROM s),
           (SELECT COALESCE(sum(s.inflow - s.planned_in), 0) FROM s),
           (SELECT array_agg(s.day ORDER BY s.day) FROM s WHERE s.day >= v_today),
           (SELECT array_agg(round(s.bal, 2) ORDER BY s.day) FROM s WHERE s.day >= v_today)
    INTO v_est, v_min, v_min_date, v_out, v_in, v_bk_out, v_bk_in, v_days, v_bals;

    -- Bruecke bis zum Tief: dieselbe Reihe, Teilsummen d0..min_date (Alltag = per_day x Tage, wie im Kern); ohne Tief
    -- (leere Reihe) keine Bruecke
    IF v_min_date IS NOT NULL THEN
    WITH s AS (
        SELECT * FROM finance.fn_account_projection(p_account_id, v_d0, v_min_date, v_per_day)
    )
    SELECT jsonb_build_object(
               'from', v_d0, 'base', round(v_base, 2), 'confirmed', v_acct.last_reconciled_balance,
               'booked', round(COALESCE(sum(s.booked), 0), 2),
               'out', round(COALESCE(sum(s.planned_out), 0), 2),
               'in', round(COALESCE(sum(s.planned_in), 0), 2),
               'everyday', round(COALESCE(v_per_day, 0) * count(*), 2),
               'days', count(*))
    INTO v_bridge
    FROM s;
    END IF;

    -- Betrag des naechsten Geldeingangs (dieselbe Quelle wie die Reihe: Zielwaehrung, Kredit-Schlussrate)
    SELECT sum(pf.amount) INTO v_inc_amt
    FROM finance.fn_account_planned_flows(p_account_id, v_inc_date, v_inc_date) pf
    WHERE v_inc_date IS NOT NULL AND pf.recurring_payment_id = v_inc_rp;

    -- Abgang erwartet: Abgang in der Reihe bis zum Horizont (inkl. ueberfaelliger und gebuchter seit d0), Alltag
    -- (auch gemessener, dessen Schaetzung noch nicht gestartet ist), oder eine laufende bzw. erfasste kuenftige Abbuchung von diesem Konto. Die Reihe allein reicht nicht:
    -- beim Verrechnungskonto liegt die Sparplan-Abbuchung oft einen Tag nach dem Zubringer (= Horizont) -> der Puffer
    -- spraenge im Monat zwischen 0 und Standard. Views statt Vorkommen-Hochrechnung: dieselbe Frage ohne Zeitfenster.
    v_outx := COALESCE(v_out + v_bk_out, 0) < 0 OR COALESCE(v_ev.spends, false)
              OR EXISTS (SELECT 1 FROM finance.active_recurring_payments r WHERE r.account_id = p_account_id AND r.amount < 0)
              OR EXISTS (SELECT 1 FROM finance.upcoming_recurring_payments r WHERE r.account_id = p_account_id AND r.amount < 0);

    IF v_acct.min_balance IS NOT NULL THEN
        v_buffer := v_acct.min_balance;
        v_bsrc   := 'account';
    ELSIF NOT v_outx OR v_ev.spends IS FALSE THEN
        -- nichts geht ab, oder Alltag bekannt 0: der Standard-Puffer faengt nur die Alltags-Schaetzung ab, geplante
        -- Abgaenge stehen exakt in der Reihe; ein Minus bleibt ein Fehlbetrag (shortfall > 0)
        v_buffer := 0;
        v_bsrc   := 'none';
    ELSE
        v_bsrc   := 'default';
        -- Kontowaehrung zum heutigen Kurs (fn_config_eur_in_currency); ohne Kurs der EUR-Wert (bisherige Rueckfallebene)
        v_buffer := COALESCE(finance.fn_config_eur_in_currency('coverage_buffer_eur', v_acct.currency, CURRENT_DATE),
                             finance.fn_config_eur_in_currency('coverage_buffer_eur', 'EUR', CURRENT_DATE));
    END IF;
    v_short := GREATEST(v_buffer - round(COALESCE(v_min, v_base), 2), 0);
    -- erst hier, weil der Puffer aus der Reihe selbst folgt (outflow_expected)
    SELECT min(u.d) FILTER (WHERE u.b < v_buffer), min(u.d) FILTER (WHERE u.b < 0)
    INTO v_short_on, v_neg_on
    FROM unnest(v_days, v_bals) AS u(d, b);

    IF v_short > 0 THEN
        SELECT jsonb_build_object('amount', ceil(v_short / 50) * 50, 'by_date', GREATEST(COALESCE(v_short_on, v_min_date) - 2, v_today),
                                  'from_account', s.account_name,
                                  'from_account_label', finance.fn_account_label(a.emoji, a.account_type, a.name))
        INTO v_sugg
        FROM finance.account_reserve_status s
        JOIN finance.accounts a ON a.id = s.account_id
        WHERE s.account_id <> p_account_id AND a.account_type = 'cash' AND a.status = 'active'
          AND a.currency = v_acct.currency
          AND NOT EXISTS (SELECT 1 FROM core.fn_household_persons() hp
                          WHERE hp.person_id = a.owner_person_id AND hp.role = 'child')
          AND s.balance - GREATEST(s.reserved, 0) >= ceil(v_short / 50) * 50
        ORDER BY s.balance - GREATEST(s.reserved, 0) DESC, s.account_id LIMIT 1;
    END IF;

    RETURN jsonb_build_object('ok', true,
        'account_id', p_account_id, 'account_name', v_acct.name,
        'account_label', finance.fn_account_label(v_acct.emoji, v_acct.account_type, v_acct.name), 'currency', v_acct.currency,
        'confirmed_balance', v_acct.last_reconciled_balance, 'confirmed_as_of', v_acct.last_reconciled_at,
        'statement_age_days', v_today - v_acct.last_reconciled_at,
        'estimated_today', round(v_est, 2),
        'next_income_date', v_inc_date, 'next_income_name', v_inc_name, 'next_income_amount', v_inc_amt,
        'next_income_rp_id', v_inc_rp,
        'horizon_end', v_horizon,
        'planned_out', round(v_out, 2), 'planned_in', round(v_in, 2),
        'booked_out', round(v_bk_out, 2), 'booked_in', round(v_bk_in, 2),
        'everyday_per_day', v_per_day, 'everyday_per_month', v_ev.per_month, 'everyday_source', v_ev.source,
        'everyday_days', v_ev.days_counted,
        'everyday_known', v_ev.source IN ('account', 'estimate') OR COALESCE(NOT v_ev.spends, false),
        'everyday_spends', v_ev.spends, 'has_history', COALESCE(v_hist, false), 'provisional', COALESCE(v_prov, false),
        'min_projected', round(v_min, 2), 'min_date', v_min_date,
        'short_date', v_short_on, 'negative_date', v_neg_on,
        'buffer', v_buffer, 'buffer_source', v_bsrc, 'outflow_expected', v_outx, 'shortfall', v_short,
        'bridge', v_bridge, 'suggestion', v_sugg);
END;
$$;
