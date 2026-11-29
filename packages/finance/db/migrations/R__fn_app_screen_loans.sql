-- ============================================================
-- finance.fn_app_screen_loans(p jsonb) — Mini-App-Bildschirm „Kredite“ (READ, View-Modell v1)
--   Handler der Registry app_screens (docs/package-contract.md §3.12), Vertrag wie finance.fn_app_screen_overview.
--   Abschnitt finance.app.loans.section: Frage: Was schulden wir wem, und wann sind wir es los?
--   Abschnitt finance.app.loans.section_kids: Frage: Was schulden die Kinder wem, und wann sind sie es los?
--   Quelle finance.loan_overview, nur ausstehende Kredite (finance.fn_loan_is_outstanding = active + paused). Je Kredit:
--   Konto-Wert als Name, Restschuld positiv in Kontowaehrung, Untertitel „Zins · Rate · schuldenfrei {Jahr}" bzw. „· Schlussrate
--   {Betrag} am {Datum}" (aktiver Kredit, zum kuenftigen Laufzeitende bleibt Restschuld; pausiert rechnet die
--   Projektion ohne Raten, ein vergangenes Laufzeitende begrenzt die Hochrechnung nicht mehr), gap wie loan_summary
--   (Restschuld ohne Kurs), Balken „getilgt" (neutral) nur mit Kreditbetrag (Prozent rechnet die DB).
--   HERO = Restschuld gesamt in EUR; Note „Raten im Monat · davon Zins" (EUR-Summen der aktiven Kredite). Haushalts-
--     Betrachter: Kredite eines Kindes (Kreditnehmer role = 'child') zaehlen nicht (Uebersicht R3, wie die Vermoegen-
--     Seite) und stehen im Abschnitt „Kredite der Kinder" (Summe erst ab zwei Krediten, nie bei fehlendem Wechselkurs;
--     Mini-App-UX-Gesamtkonzept P5/P10). Die Vermoegen-Zeile „Kredite" (networth_by_asset_class, Kreditkonto-Besitzer =
--     Kreditnehmer) ist dieselbe Zahl, solange das Kreditkonto eines ausstehenden Kredits aktiv ist (Randfall: dort
--     zaehlt das Kreditkonto, hier der Kreditstatus). Der Hauptabschnitt hat keine Summe (sie waere der Hero).
--   Pille nur bei Handlungsbedarf (Gesamtkonzept P3, nie ok; warn vor neutral): Zinsbindung endet in [heute, heute +
--   finance.fixed_rate_warn_months, finance.fn_loan_fixed_rate_warn) -> warn „Zinsbindung endet" + Banner (mit voraussichtlicher Restschuld zum Bindungsende,
--   wenn loan_overview sie kennt), auch wenn pausiert; Bindung schon abgelaufen -> warn „abgelaufen" ohne Banner
--   (Anschluss oder Datum nachpflegen); pausiert -> neutral; Datum und Grund in der Erklaerzeile. „schuldenfrei {Jahr}" (payoff_date_projected, nur wenn die
--   Tilgung bis zum Laufzeitende fertig ist) steht als Fakt im Untertitel; das Jahr ist Klartext (fn_ui_num setzte
--   Tausenderpunkte).
--   Aufklappen (details, NULL-Zeilen entfallen, hoechstens 8): Bank, Kreditnehmer (nur Haushalt), Kreditbetrag +
--   Auszahlung, getilgt, Zins/Tilgung der Rate, „Zinsbindung bis" + Restschuld dann, dann entweder „Laufzeitende" +
--   Restschuld dann (weder Payoff noch Schlussrate) oder schuldenfrei voraussichtlich + Zinsen bis dahin (nur bei
--   Payoff bis zum Laufzeitende). Bei Schlussrate keine Projektion ueber das Laufzeitende hinaus (Bug B4) und kein Fakt
--   doppelt: Betrag und Datum stehen im Untertitel, die Restschuld zum Bindungsende entfaellt, wenn die Bindung erst mit
--   dem Laufzeitende endet.
--   Der Kreditgeber (lender) ist fuer Haushalts-Betrachter keine schutzwuerdige Information (Owner 2026-10-28; ein Kind
--   sieht ohnehin nur eigene Kredite); er steht im Aufklappen und als Kuerzel am Zeilennamen (Konto-Wert
--   finance.fn_app_account_value mit dem Zeichen des Kreditkontos). Keine Kontonamen; eine ID nur im Tipp-Feld tap
--   (Kreditkonto, nur wer das Zeichen aendern darf: core.fn_app_can_act), dann auch symbol_choices.
--   ZERO-TRUST-SICHTBARKEIT (core.fn_app_sees_household): owner/partner sehen alle; sonst nur borrower_person_id = ich
--   (Haushaltskredit mit NULL bleibt unsichtbar).
--   params.probe = true -> {ok, empty, banners} (eigene schlanke Abfrage: ohne Details und Tilgungs-Simulation).
--   Summen (Raten-Note, Kinder-Summe) entfallen bei fehlendem Wechselkurs, statt still zu niedrig zu sein.
--   Fehler als Daten, nie RAISE (forbidden / bad_request).
--   SECURITY DEFINER + gepinnter search_path + REVOKE PUBLIC (Muster overview).
--   Tests: tests/db/finance/test_fn_app_screen_loans.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_app_screen_loans(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, finance, core, pg_temp
AS $$
DECLARE
    v_pid      text;
    v_hh       boolean;
    v_tap      boolean;                 -- darf das Konto-Zeichen aus der App aendern (core.fn_app_can_act)
    v_today    date := CURRENT_DATE;
    v_items    jsonb;
    v_kids     jsonb;
    v_kid_sum  numeric;
    v_banners  jsonb;
    v_total    numeric;
    v_gap      boolean;
    v_rate     numeric;
    v_interest numeric;
    v_sections jsonb;
    v_curs     text[];    -- Waehrungen der gezeigten Kredite (Quellen-Hinweis, finance.fn_app_fx_footer)
BEGIN
    IF core.fn_is_free_sql_session() THEN
        RETURN jsonb_build_object('ok', false, 'code', 'forbidden');
    END IF;
    IF jsonb_typeof(p) IS DISTINCT FROM 'object' OR jsonb_typeof(p -> 'person_id') IS DISTINCT FROM 'string' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'bad_request');
    END IF;
    v_pid     := p ->> 'person_id';
    v_hh      := core.fn_app_sees_household(v_pid);
    v_tap     := core.fn_app_can_act(v_pid, 'acem');

    -- probe (jeder App-Start): nur Existenz + Bindungs-Banner, ohne Details und ohne Tilgungs-Simulation
    IF p -> 'params' -> 'probe' = 'true'::jsonb THEN
        SELECT jsonb_build_object('ok', true, 'empty', count(*) = 0,
                   'banners', COALESCE(jsonb_agg(jsonb_build_object(
                       'state', 'warn', 'icon', 'calendar',
                       'text', CASE WHEN lo.balance_at_fixed_until_projected IS NOT NULL
                           THEN core.fn_ui_tpl('finance.app.loans.banner_fixed_ends_rest', jsonb_build_object(
                                    'name', lo.name, 'date', core.fn_ui_date(lo.interest_rate_fixed_until),
                                    'rest', core.fn_ui_money(abs(lo.balance_at_fixed_until_projected), lo.currency)))
                           ELSE core.fn_ui_tpl('finance.app.loans.banner_fixed_ends', jsonb_build_object(
                                    'name', lo.name, 'date', core.fn_ui_date(lo.interest_rate_fixed_until))) END,
                       'target', jsonb_build_object('screen', 'loans', 'params', '{}'::jsonb))
                     ORDER BY lo.interest_rate_fixed_until, lo.name)
                     FILTER (WHERE finance.fn_loan_fixed_rate_warn(lo.interest_rate_fixed_until)),
                     '[]'::jsonb))
          INTO v_banners
          FROM finance.loan_overview lo
         WHERE finance.fn_loan_is_outstanding(lo.status)
           AND (v_hh OR lo.borrower_person_id = v_pid);
        RETURN v_banners;
    END IF;

    WITH l AS (
        SELECT lo.*,
               (v_hh AND hp.role IS NOT DISTINCT FROM 'child') AS kid,
               hp.full_name AS borrower_name,
               -- warn vor neutral: auch ein pausierter Kredit braucht die Anschlussfinanzierung
               CASE WHEN finance.fn_loan_fixed_rate_warn(lo.interest_rate_fixed_until) THEN 'ends'
                    WHEN lo.interest_rate_fixed_until < v_today THEN 'ended'
                    WHEN lo.status = 'paused' THEN 'paused' END AS flag,
               -- ein schon vergangenes Laufzeitende begrenzt die Hochrechnung nicht mehr (die Restschuld ist offen)
               (lo.payoff_date_projected IS NOT NULL
                AND (lo.term_end_date IS NULL OR lo.term_end_date < v_today
                     OR lo.payoff_date_projected <= lo.term_end_date)) AS payoff_ok,
               -- Schlussrate: ein aktiver Kredit, bei dem zum kuenftigen Laufzeitende eine Restschuld bleibt (Tilgung erst
               -- danach fertig). Pausiert rechnet die Projektion ohne Raten (Restschuld = heute) -> keine Schlussrate.
               (lo.status = 'active' AND lo.term_end_date >= v_today AND lo.balance_at_term_end_projected IS NOT NULL
                AND abs(lo.balance_at_term_end_projected) > 0
                AND (lo.payoff_date_projected IS NULL OR lo.payoff_date_projected > lo.term_end_date)) AS final_rate
          FROM finance.loan_overview lo
          LEFT JOIN core.fn_household_persons() hp ON hp.person_id = lo.borrower_person_id
         WHERE finance.fn_loan_is_outstanding(lo.status)
           AND (v_hh OR lo.borrower_person_id = v_pid)
    ), it AS (
        SELECT l.*, jsonb_build_object(
               -- Konto-Wert: Zeichen des Kreditkontos, Kredit-Name, Kuerzel aus dem Kreditgeber (auch eine Person)
               'label', finance.fn_app_account_value(la.emoji, 'loan', l.name, l.lender, CASE WHEN v_tap THEN la.id END),
               -- Untertitel „Zins · Rate · schuldenfrei {Jahr}" bzw. „· Schlussrate {Betrag} am {Datum}" (Fakten, keine
               -- Pille), die Bank steht im Aufklappen
               'sub', CASE WHEN l.payoff_ok
                           THEN core.fn_ui_tpl('finance.app.loans.rate_line_payoff', jsonb_build_object(
                                    'interest', core.fn_ui_num(l.interest_rate, 2),
                                    'rate', core.fn_ui_money(l.monthly_annuity, l.currency),
                                    'year', to_char(l.payoff_date_projected, 'YYYY')))
                           WHEN l.final_rate
                           THEN core.fn_ui_tpl('finance.app.loans.rate_line_final', jsonb_build_object(
                                    'interest', core.fn_ui_num(l.interest_rate, 2),
                                    'rate', core.fn_ui_money(l.monthly_annuity, l.currency),
                                    'final', core.fn_ui_money(abs(l.balance_at_term_end_projected), l.currency),
                                    'date', core.fn_ui_date(l.term_end_date)))
                           ELSE core.fn_ui_tpl('finance.app.loans.rate_line', jsonb_build_object(
                                    'interest', core.fn_ui_num(l.interest_rate, 2),
                                    'rate', core.fn_ui_money(l.monthly_annuity, l.currency))) END,
               'value', core.fn_ui_money(abs(l.current_remaining_debt), l.currency),
               'gap', COALESCE(l.current_remaining_debt <> 0 AND l.current_remaining_debt_eur IS NULL, false),
               'pill', CASE l.flag
                   WHEN 'paused' THEN jsonb_build_object('state', 'neutral', 'icon', 'pause',
                                          'text', core.fn_ui_tpl('finance.app.loans.paused'))
                   WHEN 'ends'   THEN jsonb_build_object('state', 'warn', 'icon', 'calendar',
                                          'text', core.fn_ui_tpl('finance.app.loans.fixed_ends'))
                   WHEN 'ended'  THEN jsonb_build_object('state', 'warn', 'icon', 'calendar',
                                          'text', core.fn_ui_tpl('finance.app.loans.fixed_ended'))
                   END,
               'progress', CASE WHEN l.original_amount > 0 AND l.current_remaining_debt IS NOT NULL THEN
                   jsonb_build_object('pct', round(100 * GREATEST(l.original_amount - abs(l.current_remaining_debt), 0)
                                                   / l.original_amount, 1), 'state', 'neutral') END,
               'target', NULL,
               'details', (SELECT COALESCE(jsonb_agg(x.d ORDER BY x.o), '[]'::jsonb) FROM (
                   SELECT -2 AS o, jsonb_build_object('label', core.fn_ui_tpl(CASE l.flag WHEN 'paused' THEN 'finance.app.loans.i_paused'
                                                                                     WHEN 'ends' THEN 'finance.app.loans.i_ends'
                                                                                     ELSE 'finance.app.loans.i_ended' END,
                              CASE WHEN l.flag = 'paused' THEN '{}'::jsonb
                                   ELSE jsonb_build_object('date', core.fn_ui_date(l.interest_rate_fixed_until)) END),
                              'value', NULL, 'kind', 'info') AS d
                    WHERE l.flag IS NOT NULL
                   UNION ALL
                   SELECT -1, jsonb_build_object('label', core.fn_ui_tpl(CASE l.flag WHEN 'ends' THEN 'finance.app.loans.todo_ends' ELSE 'finance.app.loans.todo_ended' END),
                              'value', NULL, 'kind', 'todo',
                              'ask', core.fn_ui_tpl(CASE l.flag WHEN 'ends' THEN 'finance.app.loans.ask_ends' ELSE 'finance.app.loans.ask_ended' END,
                                         jsonb_build_object('name', l.name)))
                    WHERE l.flag IN ('ends', 'ended')
                   UNION ALL
                   SELECT 0, jsonb_build_object('label', core.fn_ui_tpl('finance.app.loans.d_lender'),
                              'value', l.lender) AS d
                    WHERE l.lender IS NOT NULL
                   UNION ALL
                   SELECT 1, jsonb_build_object('label', core.fn_ui_tpl('finance.app.loans.d_borrower'),
                              'value', COALESCE(to_jsonb(l.borrower_name), core.fn_ui_tpl('finance.app.common.joint')))
                    WHERE v_hh
                   UNION ALL
                   SELECT 2, jsonb_build_object('label', core.fn_ui_tpl('finance.app.loans.d_amount'),
                              'value', CASE WHEN l.disbursement_date IS NOT NULL
                                            THEN core.fn_ui_tpl('finance.app.loans.d_amount_paid_out', jsonb_build_object(
                                                     'amount', core.fn_ui_money(l.original_amount, l.currency),
                                                     'date', core.fn_ui_date(l.disbursement_date)))
                                            ELSE core.fn_ui_money(l.original_amount, l.currency) END)
                    WHERE l.original_amount IS NOT NULL
                   UNION ALL
                   SELECT 3, jsonb_build_object('label', core.fn_ui_tpl('finance.app.loans.d_repaid'),
                              'value', core.fn_ui_tpl('finance.app.loans.d_repaid_value', jsonb_build_object(
                                  'pct', core.fn_ui_num(round(100 * GREATEST(l.original_amount - abs(l.current_remaining_debt), 0)
                                                              / l.original_amount, 1), 1),
                                  'amount', core.fn_ui_money(GREATEST(l.original_amount - abs(l.current_remaining_debt), 0),
                                                             l.currency))))
                    WHERE l.original_amount > 0 AND l.current_remaining_debt IS NOT NULL
                   UNION ALL
                   SELECT 4, jsonb_build_object('label', core.fn_ui_tpl('finance.app.loans.d_split'),
                              'value', core.fn_ui_tpl('finance.app.loans.d_split_value', jsonb_build_object(
                                  'interest', core.fn_ui_money(LEAST(l.monthly_interest_current, l.monthly_annuity), l.currency),
                                  'principal', core.fn_ui_money(GREATEST(l.monthly_principal_current, 0), l.currency))))
                    WHERE l.status = 'active' AND l.monthly_annuity IS NOT NULL AND l.monthly_interest_current IS NOT NULL
                   UNION ALL
                   -- Label immer „Zinsbindung bis" (die abgelaufene Bindung nennt schon die Pille); die Restschuld dann
                   -- entfaellt, wenn sie die Schlussrate aus dem Untertitel waere (Bindung endet erst mit der Laufzeit)
                   SELECT 5, jsonb_build_object(
                              'label', core.fn_ui_tpl('finance.app.loans.d_fixed', jsonb_build_object(
                                           'date', core.fn_ui_date(l.interest_rate_fixed_until))),
                              'value', CASE WHEN l.balance_at_fixed_until_projected IS NOT NULL
                                             AND NOT (l.final_rate AND l.interest_rate_fixed_until >= l.term_end_date)
                                            THEN core.fn_ui_tpl('finance.app.loans.d_rest', jsonb_build_object(
                                                     'rest', core.fn_ui_money(abs(l.balance_at_fixed_until_projected), l.currency))) END)
                    WHERE l.interest_rate_fixed_until IS NOT NULL
                   UNION ALL
                   -- Laufzeitende nur ohne Payoff und ohne Schlussrate (die Schlussrate steht im Untertitel)
                   SELECT 6, jsonb_build_object(
                              'label', core.fn_ui_tpl('finance.app.loans.d_term', jsonb_build_object(
                                           'date', core.fn_ui_date(l.term_end_date))),
                              'value', CASE WHEN l.balance_at_term_end_projected IS NOT NULL
                                            THEN core.fn_ui_tpl('finance.app.loans.d_rest', jsonb_build_object(
                                                     'rest', core.fn_ui_money(abs(l.balance_at_term_end_projected), l.currency))) END)
                    WHERE l.term_end_date IS NOT NULL AND NOT l.payoff_ok AND NOT l.final_rate
                   UNION ALL
                   -- schuldenfrei + Zinsen bis dahin nur, wenn die Tilgung bis zum Laufzeitende fertig ist (Bug B4)
                   SELECT 7, jsonb_build_object('label', core.fn_ui_tpl('finance.app.loans.d_payoff'),
                              'value', core.fn_ui_date(l.payoff_date_projected))
                    WHERE l.payoff_ok
                   UNION ALL
                   SELECT 8, jsonb_build_object('label', core.fn_ui_tpl('finance.app.loans.d_interest_left'),
                              'value', core.fn_ui_tpl('finance.app.loans.d_approx', jsonb_build_object(
                                  'amount', core.fn_ui_money(l.interest_remaining_projected, l.currency))))
                    WHERE l.payoff_ok AND l.interest_remaining_projected IS NOT NULL) x)
            ) AS item
          FROM l
          LEFT JOIN finance.accounts la ON la.id = l.loan_account_id
    )
    SELECT COALESCE(jsonb_agg(it.item ORDER BY abs(it.current_remaining_debt_eur) DESC NULLS LAST, it.name)
                    FILTER (WHERE NOT it.kid), '[]'::jsonb),
           COALESCE(jsonb_agg(it.item ORDER BY abs(it.current_remaining_debt_eur) DESC NULLS LAST, it.name)
                    FILTER (WHERE it.kid), '[]'::jsonb),
           COALESCE(abs(sum(it.current_remaining_debt_eur) FILTER (WHERE NOT it.kid)), 0),
           COALESCE(bool_or(it.current_remaining_debt <> 0 AND it.current_remaining_debt_eur IS NULL)
                    FILTER (WHERE NOT it.kid), false),
           -- Summen nur ohne fehlenden Wechselkurs (sonst waeren sie still zu niedrig): NULL -> entfaellt
           CASE WHEN NOT COALESCE(bool_or(it.current_remaining_debt <> 0 AND it.current_remaining_debt_eur IS NULL)
                                  FILTER (WHERE it.kid), false)
                THEN abs(sum(it.current_remaining_debt_eur) FILTER (WHERE it.kid)) END,
           CASE WHEN NOT COALESCE(bool_or(finance.fn_to_eur(it.monthly_annuity, it.currency) IS NULL)
                                  FILTER (WHERE NOT it.kid AND it.status = 'active'), false)
                THEN sum(finance.fn_to_eur(it.monthly_annuity, it.currency)) FILTER (WHERE NOT it.kid AND it.status = 'active') END,
           sum(finance.fn_to_eur(LEAST(it.monthly_interest_current, it.monthly_annuity), it.currency))
               FILTER (WHERE NOT it.kid AND it.status = 'active'),
           array_agg(DISTINCT it.currency::text)
      INTO v_items, v_kids, v_total, v_gap, v_kid_sum, v_rate, v_interest, v_curs
      FROM it;

    v_sections := jsonb_build_array(jsonb_build_object(
        'title', core.fn_ui_tpl('finance.app.loans.section'),
        'value', NULL,
        'empty', core.fn_ui_tpl('finance.app.loans.empty'), 'items', v_items));
    IF jsonb_array_length(v_kids) > 0 THEN
        v_sections := v_sections || jsonb_build_object(
            'title', core.fn_ui_tpl('finance.app.loans.section_kids'),
            -- Summe erst ab zwei Kinder-Krediten (nie ueber einer Zeile) und nur ohne fehlenden Wechselkurs
            'value', CASE WHEN v_kid_sum IS NOT NULL AND jsonb_array_length(v_kids) >= 2
                          THEN core.fn_ui_money(v_kid_sum, 'EUR') END,
            'empty', core.fn_ui_tpl('finance.app.loans.empty'), 'items', v_kids);
    END IF;

    RETURN jsonb_build_object(
        'ok', true,
        'gap_note', core.fn_ui_tpl('finance.app.gap'),
        'title', core.fn_ui_tpl('finance.app.loans.title'),
        'hero', jsonb_build_object(
            'label', core.fn_ui_tpl('finance.app.loans.hero'),
            'value', core.fn_ui_money(v_total, 'EUR'),
            'gap', v_gap,
            'note', CASE WHEN v_rate > 0 AND v_interest IS NOT NULL THEN core.fn_ui_tpl('finance.app.loans.hero_note', jsonb_build_object(
                             'rate', core.fn_ui_money(v_rate, 'EUR'),
                             'interest', core.fn_ui_money(v_interest, 'EUR'))) END),
        'banners', '[]'::jsonb,
        'footer', finance.fn_app_fx_footer(v_curs),
        'symbol_choices', CASE WHEN v_tap THEN to_jsonb(finance.fn_account_emoji_choices()) END,
        'sections', v_sections);
END;
$$;

REVOKE ALL ON FUNCTION finance.fn_app_screen_loans(jsonb) FROM public;
-- EXECUTE an finance_rw: core.fn_provision_package_roles (Bulk); finance_ro/core_ro bekommen ihn nicht (DEFINER).
