-- ============================================================
-- fn_liquidity_snapshot (READ, STABLE — Provider-Lesefenster fuer die career-Runway-Bruecke)
--   Publizierte, provider-eigene Lese-fn (docs/package-contract.md "Cross-package reads / provides.reads"):
--   liefert das freie Cash + die monatlichen Pflichtausgaben/Einnahmen, aus denen der career-Renderer die
--   Runway ("kann ich mir den Jobwechsel leisten?") rechnet. finance besitzt die Berechnung (Domaene),
--   career besitzt die Runway-Mathe (career.fn_runway). Auch fn_advisor_review liest Notreserve-Cash + Monatsbasis
--   hier (eine Adresse statt zwei Summen).
--
--   Eingabe: keine.
--   Plain STABLE, kein SECURITY DEFINER, kein Grant: career liest sie nicht unter career_ro, sondern der
--   career-Renderer (career.fn_render_career_planning -> career.fn_runway) ruft sie render-at-fetch im
--   core.fn_fetch_context-DEFINER-Kontext (Owner=Superuser) auf -> Schema-Read ohne neuen Grant. Eine interaktive
--   Variante (Tool unter career_ro) muesste dieselbe fn als SECURITY DEFINER + Grant exponieren.
--
--   RAISE-frei und alles COALESCE'd: die fn laeuft im Render-Fetch, ein RAISE braeche den ganzen
--   load_context-Abruf ab. Die Summary-Views sind bare Aggregate (immer 1 Zeile).
--
--   Freies Cash (Notreserve gehoert aufs Tagesgeld, nicht in Aktien): aktive Konten der Art cash und wallet (Bargeld) ohne
--   kind-besessene (core.fn_household_persons(), publiziertes Fenster), je Konto abzueglich der fuer aktive Sparziele
--   reservierten Summe (account_reserve_status.reserved), hoechstens bis zum positiven Saldo:
--   balance - LEAST(GREATEST(reserved,0), GREATEST(balance,0)). reserved = Ziel-Anteile (getaggt + zugeordnet,
--   savings_goal_account_share); ein negativer Anteil zaehlt 0 -> blaeht das freie Cash nie auf.
--   earmarked_eur = Summe des Abgezogenen. Notreserve (Ruecklage kind emergency_reserve): ihr gedecktes Geld
--   (finance.fn_emergency_reserve_covered, Rang nach den anderen Zielen) zaehlt wieder zum freien Cash — im Notfall
--   ist es verfuegbar (Runway) — und steht zusaetzlich als emergency_eur im Ergebnis. Umbuchungs-Vorschlaege sperren es
--   weiter (account_reserve_status zaehlt alle Ziele). Der Notreserve-Check selbst liest fn_emergency_reserve_status.
--
--   Pflicht-Basis: monthly_expenses_eur (Key consumer-stabil fuer career.fn_runway) = fixed_expenses_eur +
--   everyday_eur. fixed = |monthly_obligations| aus parent_cashflow_summary = Konsum + Kreditrate (inkl. Tilgung;
--   laeuft im Notfall weiter), ohne Sparraten (ruhend stellbar). everyday = Alltagsausgaben je Monat, festgelegt
--   oder geschaetzt (finance.fn_household_everyday_month; 0, solange nichts bekannt ist), damit Einkauf/Karte nicht fehlen und
--   Notreserve-Ziel/Runway nicht zu rosig wirken. Eltern-Blick = derselbe Scope wie das freie Cash ohne Kinderkonten.
--
--   Rueckgabe: jsonb { cash_eur, earmarked_eur, emergency_eur, monthly_expenses_eur (>=0, ABS), fixed_expenses_eur,
--   everyday_eur, everyday_accounts, everyday_fixed_accounts, everyday_collecting_accounts, everyday_missing (Alltag fehlt ganz oder teilweise), everyday_provisional, monthly_income_eur, has_data, has_fx_gap }. has_fx_gap =
--   true, wenn ein aktives Cash-Konto mit Guthaben in einer Fremdwaehrung ohne FX-Kurs liegt (balance_eur IS NULL ->
--   still 0) oder ein laufender Dauerauftrag bzw. eine Alltags-Schaetzung ohne Kurs in der Pflicht-Basis fehlt.
--   career.fn_runway reicht das Flag durch, der Renderer warnt.
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_liquidity_snapshot()
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'cash_eur',             c.cash_eur + em.emergency_eur,
        'earmarked_eur',        c.earmarked_eur - em.emergency_eur,
        'emergency_eur',        em.emergency_eur,
        'monthly_expenses_eur', m.monthly_expenses_eur + abs(e.monthly_everyday),
        'fixed_expenses_eur',   m.monthly_expenses_eur,
        'everyday_eur',         abs(e.monthly_everyday),
        'everyday_accounts',    e.accounts,
        'everyday_fixed_accounts',      e.fixed_accounts,
        'everyday_collecting_accounts', e.collecting_accounts,
        'everyday_missing',     e.accounts = 0 OR e.collecting_accounts > 0,
        'everyday_provisional', e.provisional,
        'monthly_income_eur',   m.monthly_income_eur,
        'has_data',             (c.cash_eur > 0 OR m.monthly_income_eur > 0 OR m.monthly_expenses_eur > 0),
        'has_fx_gap',           (c.has_fx_gap OR m.has_fx_gap OR e.has_fx_gap)
    )
    FROM (
        SELECT COALESCE(sum(finance.fn_to_eur(x.balance - x.held, x.currency)), 0) AS cash_eur,
               COALESCE(sum(finance.fn_to_eur(x.held, x.currency)), 0)             AS earmarked_eur,
               COALESCE(bool_or(x.currency <> 'EUR' AND x.balance <> 0 AND x.balance_eur IS NULL), false) AS has_fx_gap
        FROM (
            SELECT a.currency,
                   COALESCE(a.balance, 0) AS balance,
                   a.balance_eur,
                   LEAST(GREATEST(COALESCE(r.reserved, 0), 0), GREATEST(COALESCE(a.balance, 0), 0)) AS held
            FROM finance.account_overview a
            LEFT JOIN finance.account_reserve_status r ON r.account_id = a.id
            LEFT JOIN core.fn_household_persons() hp ON hp.person_id = a.owner_person_id
            WHERE a.status = 'active' AND a.account_type IN ('cash', 'wallet')   -- Bargeld ist sofort verfuegbar
              AND hp.role IS DISTINCT FROM 'child'
        ) x
    ) c
    CROSS JOIN (
        -- bares Aggregat -> immer genau 1 Zeile (Summen COALESCE'd in der View); Pflichtausgaben ABS (>=0)
        SELECT ABS(monthly_obligations) AS monthly_expenses_eur,
               monthly_income           AS monthly_income_eur,
               has_fx_gap
        FROM finance.parent_cashflow_summary
    ) m
    CROSS JOIN finance.fn_household_everyday_month() e
    CROSS JOIN (
        -- gedeckte Notreserve auf Eltern-Konten (Rang nach den anderen Zielen -> genau der Teil von held, der Notreserve ist)
        SELECT COALESCE(sum(ec.covered_eur), 0) AS emergency_eur
          FROM finance.fn_emergency_reserve_covered() ec
          JOIN finance.accounts a ON a.id = ec.account_id
          LEFT JOIN core.fn_household_persons() hp ON hp.person_id = a.owner_person_id
         WHERE hp.role IS DISTINCT FROM 'child'
    ) em;
$$;
