-- ============================================================
-- finance.fn_app_screen_goals(p jsonb) — Mini-App-Bildschirm „Ziele" (READ, View-Modell v1)
--   Handler der Registry app_screens (docs/package-contract.md §3.12, Design-Regeln dort), Muster
--   finance.fn_app_screen_overview. Frage der Seite: „Kommen wir mit dem Sparen voran, und was laeuft
--   automatisch?" Je Abschnitt EINE Frage; eine Zeile gehoert nur hinein, wenn sie genau diese Frage beantwortet:
--   Abschnitt finance.app.goals.section_reserves: Frage: Sind die Ruecklagen voll, und wird genug zurueckgelegt?
--   Abschnitt finance.app.goals.section_goals: Frage: Wie weit ist jedes Sparziel, und woher kommt seine Rate?
--   Abschnitt finance.app.goals.section_plans: Frage: Was wird automatisch ins Depot gespart?
--   Kontostaende, „frei", Dauerauftraege und Konto-Hinweise haben ihre Heimat im Bildschirm Konten (ein Fakt, ein Platz).
--   Konten stehen als Konto-Wert (fn_app_account_ref); Saetze, Sammelzeile und fremdes Konto bleiben ohne Zeichen.
--   Quellen: savings_goal_progress (Ziele; Ampel = finance.fn_savings_goal_pace, die EINE Regel, die auch der Berater
--   nutzt; Rueckstand behind_amount), savings_goal_account_share (wo liegt das Geld), finance.fn_depot_cover_state
--   (Kurswert eines Depots gegen das Ziel-Geld darin), finance.fn_savings_goal_sources (Quelle der Rate),
--   fn_emergency_reserve_status (Notreserve), maintenance_reserve_status (Instandhaltung + Richtwert nach II. BV),
--   savings_plan_overview (Sparplaene), fn_account_low_state (Zustand des Abbuchungskontos), fn_app_order_line
--   (Betrag · Rhythmus). Die Seite rechnet nichts.
--   PILLE = HANDLUNGSBEDARF (§3.12): kurz, nur warn/alert oder neutral „pausiert"/„nicht messbar"; Betrag und Grund stehen
--   in der Erklaerzeile (details[0] kind info), bei einem Problem dahinter „Das kannst du tun" (kind todo); NIE ok, auch
--   kein ok-Balken (Balken auf Kurs = neutral/Akzent).
--   KINDER (Haushalts-Sicht, Begünstigte role child): Zeilen bleiben in Sparziele/Sparplaene, stehen zuletzt, tragen Name
--     im Untertitel + marked und zaehlen in keine Summe; hero.hint erklaert das.
--   Hero „Zurueckgelegt" = Sparziele + Ruecklagen (Notreserve gedeckt + Instandhaltung); Note „jeden Monat kommen x
--     dazu" = Summe fn_savings_goal_sources.monthly_eur der sichtbaren aktiven Ziele inkl. Ruecklagen (entfaellt bei 0 oder
--     fx-Luecke und wenn sie = „zusammen … im Monat" der Sparplaene waere). Ruecklagen und Sparziele tragen ihre Summe als
--     section.value (Renderer: „zusammen"), nur wenn der andere Abschnitt Geld traegt (sonst = Hero), ab 2 Zeilen und
--     ohne fx-Luecke. Keine
--     Doppelzaehlung: Instandhaltung hat per Form-CHECK keinen Zielbetrag, die Notreserve ist aus der Ziel-Liste ausgeschlossen.
--   1 Ruecklagen (Notreserve nur fuer Haushalts-Betrachter, Zero-Trust; Reihenfolge gelb -> uebrige -> volle Notreserve):
--     Notreserve: Wert gedeckt, „Ziel x" + Balken + warn „nicht voll" solange unvollstaendig; voll -> „Ziel x erreicht",
--     keine Pille, voller Balken (wie ein erreichtes Sparziel); neutral (Ausgaben unbekannt) ohne Pille. Aufklappen = bei warn
--     Fehlbetrag + „Das kannst du tun", Herleitung (nur Monats-Ziel), Rate wie bei den Sparzielen (voll ohne Rate: keine Zeile), Geld
--     je Konto. Instandhaltung: „x im Monat", warn „x im Monat unter Richtwert" (aktive Immobilie mit Richtwert), kein
--     Balken; Aufklappen = Rate wie bei den Sparzielen („Rate von <Konto>" = Betrag · Rhythmus des heute gueltigen
--     Glieds), „Richtwert nach II. BV" (Monat aus Flaeche x Satz) bzw. „fehlen Wohnflaeche oder Baujahr", Immobilie.
--   2 Sparziele (aktiv, mit Zielbetrag): alert -> warn -> uebrige nach Datum/Prioritaet/Name -> erreicht. Untertitel „von x
--     · bis <Monat>" bzw. „x erreicht · geplant fuer <Datum>" (dann voller Balken). Pille nach Rang: alert „<Depot>: Kurswert x unter dem
--     Zurueckgelegten" (ein fuer den Betrachter SICHTBARES Depot mit Ziel-Geld im Zustand short; eine Delle (dip) zeigt
--     nichts; mehrere Ziele auf einem Depot tragen dieselbe Pille, der Depot-Name sagt, wen sie betrifft) > warn „hinter
--     Plan · fehlen x" (behind_amount > 0; bei fx-Luecke liefert fn_savings_goal_pace nie behind, sondern unknown ->
--     keine Pille, nur gap)
--     > neutral pausiert / nicht messbar. gap auch bei einem sichtbaren Depot ohne Kurs (unknown) und bei einer
--     Plan-Rate ohne Kurs. Aufklappen (<= 8 Zeilen): Rate je Quellen-Art (Sparplaene mit Namen — fuer das Kind nur die
--     sichtbaren, der Betrag zaehlt alle; Dauerauftrag „Rate von <Konto>" = Betrag · Rhythmus; sonst „Rate: zurzeit
--     keine" (Plan-Name ohne fuehrendes „Sparplan"), nicht bei erreicht), „liegt auf <Konto>" je Anteil (groesste zuerst; ueber fuenf: vier + „n weiteren Konten"
--     mit dem Rest), Zieldatum (nicht bei erreicht).
--   3 Sparplaene: alert -> warn -> aktiv -> pausiert, je Name. Wert = Monatsbetrag; Untertitel aus dem HEUTE gueltigen
--     Glied: feste Tage „n× monatlich je x · naechste", eine Ausfuehrung je Monat „naechste", sonst Betrag · Rhythmus.
--     Summe der aktiven Plaene als section.value (der Renderer setzt „zusammen" davor) nur ab 2 aktiven Plaenen und ohne
--     gap an einer Zeile. Pille = Spiegel des sichtbaren Abbuchungskontos (fn_funding_accounts kind 'plan'): dasselbe
--     Urteil wie die Konten-Zeile (fn_account_low_state + fn_app_low_state_pill: knapp / unter dem Puffer / wird knapp /
--     Luecke; Kurs fehlt -> gap), Monat und Tag nur in der Erklaerzeile; sonst neutral „pausiert".
--     Aufklappen: Wertpapier (Name), „Liegt in", Abbuchung von + Fuer (Haushalt), Sparziel, Aenderung (Betrag · ab).
--   ZERO-TRUST-SICHTBARKEIT (Rolle loest der Handler selbst auf, core.fn_app_sees_household): owner/partner sehen den
--     Haushalt, alle anderen nur Ziel/Ruecklage mit beneficiary_person_id = ich, Sparplaene mit beneficiary = ich UND
--     eigenem Depot, Konten/Depots mit owner_person_id = ich (IS NOT DISTINCT FROM: ein Haushaltskonto ohne Besitzer ist
--     verborgen). Ein fremdes Konto heisst neutral „Haushaltskonto"; ein fremdes Depot gibt keine Pille und keinen Betrag.
--   params.probe = true -> {ok, empty, banners}: Banner „hinter Plan" je sichtbarem Ziel mit Pille (behind ohne
--     fx-Luecke), target = goals. Kein Notreserve-Banner (Dauerzustand). Konto-Hinweise kommen
--     vom probe des Bildschirms Konten — ausser fuer Deckungs-Konten (fn_funding_accounts), die der Konten-Tab dieser
--     Person nicht zeigt (finance.fn_app_accounts_listed; Kinder-Konten in der Haushalts-Sicht): fuer sie hier derselbe
--     Banner wie dort (fn_account_low_state mit p_alert_only, Satz + Umbuchungs-Vorschlag fn_app_low_state_banner),
--     target = goals. probe laeuft bei jedem App-Start -> nur Ziele + Ampel + dieses alert-Fenster, Rest per EXISTS.
--   Fehler als Daten, nie RAISE: Frei-SQL-Sitzung -> forbidden, kaputte Eingabe -> bad_request. Keine IDs in der Antwort.
--   SECURITY DEFINER + gepinnter search_path + REVOKE PUBLIC (EXECUTE nur finance_rw/Host, nie *_ro).
--   Tests: tests/db/finance/test_fn_app_screen_goals.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_app_screen_goals(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, finance, core, pg_temp
AS $$
DECLARE
    v_pid       text;
    v_hh        boolean;
    v_probe     boolean;
    v_hh_acct   jsonb := core.fn_ui_tpl('finance.app.common.household_account');
    v_goals     jsonb;
    v_total     numeric;
    v_gap       boolean;
    v_goals_n   int;       -- Sparziele ohne Kinder (ab 2 steht „zusammen“)
    v_has_kids  boolean;
    v_reserves  jsonb;
    v_res_total numeric;
    v_res_gap   boolean;
    v_res_warn  int;       -- Instandhaltungs-Zeilen mit gelber Pille (Reihenfolge der Notreserve)
    v_plans     jsonb;
    v_plans_sum numeric;
    v_plan_kids boolean;
    v_monthly   numeric;   -- Hero-Note: je Monat in Ruecklagen + Sparziele (fn_savings_goal_sources.monthly_eur)
    v_month_gap boolean;
    v_sections  jsonb := '[]'::jsonb;
    v_es        jsonb;     -- finance.fn_emergency_reserve_status() (Notreserve, nur Haushalts-Sicht)
    v_emerg     jsonb;     -- Zeile Notreserve
    v_plan_accts int[];                 -- sichtbare Abbuchungskonten aktiver Sparplaene
    v_acc_ban   jsonb := '[]'::jsonb;   -- probe: alert-Banner der Kinder-Konten (nicht auf dem Konten-Tab)
    v_fund      jsonb := '{}'::jsonb;   -- je Abbuchungskonto {pill, fx_gap}
    v_dep       jsonb := '{}'::jsonb;   -- je sichtbarem Depot mit Ziel-Geld fn_depot_cover_state + name
    v_rates     jsonb := '{}'::jsonb;   -- je Ziel {lines, none, fx_gap} aus fn_savings_goal_sources
BEGIN
    IF core.fn_is_free_sql_session() THEN
        RETURN jsonb_build_object('ok', false, 'code', 'forbidden');
    END IF;
    IF jsonb_typeof(p) IS DISTINCT FROM 'object' OR jsonb_typeof(p -> 'person_id') IS DISTINCT FROM 'string' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'bad_request');
    END IF;
    v_pid   := p ->> 'person_id';
    v_hh    := core.fn_app_sees_household(v_pid);
    v_probe := COALESCE(p -> 'params' -> 'probe' = 'true'::jsonb, false);

    -- Notreserve: Ruecklage des Haushalts -> nur fuer Haushalts-Betrachter (Zero-Trust); Rechnung allein in
    -- finance.fn_emergency_reserve_status (Ziel, Basis, Deckung je Konto)
    v_es := CASE WHEN v_hh THEN finance.fn_emergency_reserve_status() ELSE jsonb_build_object('exists', false) END;

    -- probe (jeder App-Start): „hinter Plan" (dieselbe Bedingung wie die Pille) + Konto-Banner fuer Deckungs-Konten
    -- (fn_funding_accounts, jede Art), die der Konten-Tab dieser Person NICHT zeigt (Kinder-Konten in der Haushalts-
    -- Sicht; alle anderen meldet sein probe). Derselbe Satz + Vorschlag wie dort (fn_app_low_state_banner); erst die
    -- billige Konten-Auswahl, die Deckungs-Regel laeuft nur, wenn es ein ungelistetes Geld-Konto gibt.
    IF v_probe THEN
        SELECT COALESCE(jsonb_agg(b.banner || jsonb_build_object('target', jsonb_build_object('screen', 'goals', 'params', '{}'::jsonb))
                                  ORDER BY b.banner ->> 'state' = 'alert' DESC, b.name, b.id), '[]'::jsonb)
          INTO v_acc_ban
          FROM (SELECT a.id, a.name, finance.fn_app_low_state_banner(l.ls, a.name,
                       CASE WHEN v_hh AND l.ls ->> 'state' = 'alert' AND l.ls ->> 'verdict' = 'buffer'
                            THEN finance.fn_account_outlook(a.id) -> 'suggestion' END) AS banner
                  FROM finance.accounts a
                  CROSS JOIN LATERAL (SELECT finance.fn_account_low_state(a.id, true) AS ls) l
                 WHERE a.status = 'active' AND a.account_type::text IN ('cash', 'fixed_deposit', 'p2p')
                   AND (v_hh OR a.owner_person_id IS NOT DISTINCT FROM v_pid)
                   AND a.id NOT IN (SELECT finance.fn_app_accounts_listed(v_pid))
                   AND a.id IN (SELECT fa.account_id FROM finance.fn_funding_accounts() fa)) b
         WHERE b.banner IS NOT NULL;
        RETURN (
            WITH g AS (
                SELECT sg.name, sg.target_date, sg.priority, sg.behind_amount,
                       finance.fn_savings_goal_pace(sg.id) AS pace
                  FROM finance.savings_goal_progress sg
                 WHERE sg.status = 'active' AND sg.target_amount IS NOT NULL
                   AND sg.id NOT IN (SELECT e.id FROM finance.savings_goals e WHERE e.kind = 'emergency_reserve')
                   AND (v_hh OR sg.beneficiary_person_id = v_pid)
            )
            SELECT jsonb_build_object('ok', true,
                       'empty', count(*) = 0
                                AND NOT EXISTS (SELECT 1 FROM finance.savings_goals sg
                                                 WHERE sg.status = 'active' AND sg.kind = 'maintenance_reserve'
                                                   AND (v_hh OR sg.beneficiary_person_id = v_pid))
                                AND NOT COALESCE((v_es->>'exists')::boolean, false)
                                AND NOT EXISTS (SELECT 1 FROM finance.savings_plans s
                                                  JOIN finance.accounts d ON d.id = s.depot_id
                                                 WHERE v_hh OR (s.beneficiary_person_id = v_pid AND d.owner_person_id = v_pid)),
                       'banners', COALESCE(jsonb_agg(jsonb_build_object(
                           'state', 'warn', 'icon', 'alert',
                           'text', core.fn_ui_tpl('finance.app.goals.banner_behind', jsonb_build_object('name', g.name)),
                           'target', jsonb_build_object('screen', 'goals', 'params', '{}'::jsonb))
                         ORDER BY g.target_date, g.priority NULLS LAST, g.name)
                         FILTER (WHERE g.pace = 'behind' AND g.behind_amount > 0), '[]'::jsonb)
                       || v_acc_ban)
              FROM g);
    END IF;

    -- Abbuchungskonten sichtbarer Sparplaene (die EINE Konten-Regel fn_funding_accounts, kind 'plan'), nur sichtbare Konten
    SELECT COALESCE(array_agg(DISTINCT fa.account_id), '{}')
      INTO v_plan_accts
      FROM finance.fn_funding_accounts() fa
      JOIN finance.accounts a ON a.id = fa.account_id
     WHERE fa.kind = 'plan'
       AND (v_hh OR (a.owner_person_id IS NOT DISTINCT FROM v_pid
                     AND fa.beneficiary_person_id = v_pid AND fa.depot_owner_person_id = v_pid));

    -- Spiegel-Pille der Sparplaene: dasselbe Urteil + dieselbe Pille wie die Konten-Zeile „Tiefster Stand"
    -- (finance.fn_account_low_state + finance.fn_app_low_state_pill); gap = Kurs der Kontowaehrung fehlt
    SELECT COALESCE(jsonb_object_agg(x.id::text, jsonb_build_object(
               'fx_gap', COALESCE((x.ls ->> 'gap')::boolean, false),
               'pill', finance.fn_app_low_state_pill(x.ls),
               'notes', finance.fn_app_low_state_explain(x.ls, x.name))), '{}'::jsonb)
      INTO v_fund
      FROM (SELECT u.id, a.name, finance.fn_account_low_state(u.id, false) AS ls
              FROM unnest(v_plan_accts) u(id) JOIN finance.accounts a ON a.id = u.id) x;

    -- Depot-Deckung je fuer den Betrachter sichtbarem Depot mit Ziel-Geld (ein fremdes Depot gibt nichts her)
    SELECT COALESCE(jsonb_object_agg(x.id::text, finance.fn_depot_cover_state(x.id) || jsonb_build_object('name', x.name)), '{}'::jsonb)
      INTO v_dep
      FROM (SELECT DISTINCT a.id, a.name
              FROM finance.savings_goal_account_share s
              JOIN finance.accounts a ON a.id = s.account_id
             WHERE s.goal_status = 'active' AND a.account_type IN ('stocks_depot', 'crypto_depot')
               AND (COALESCE(s.share_native, s.share_eur, 0) <> 0 OR s.has_fx_gap)
               AND (v_hh OR a.owner_person_id IS NOT DISTINCT FROM v_pid)) x;

    -- Quelle der Rate je sichtbarem Ziel/Ruecklage (eine Adresse: fn_savings_goal_sources): fertige Aufklapp-Zeilen
    WITH src AS (
        SELECT sg.id, finance.fn_savings_goal_sources(sg.id) AS s
          FROM finance.savings_goals sg
         WHERE sg.status = 'active'
           AND (v_hh OR sg.beneficiary_person_id = v_pid)
    ), pl AS (
        SELECT src.id,
               jsonb_array_length(src.s -> 'plans') AS n,
               string_agg(regexp_replace(e.pl ->> 'name', '^\s*sparplan\s+(?=\S)', '', 'i'), ', ' ORDER BY e.o)
                 FILTER (WHERE v_hh OR (e.pl ->> 'beneficiary_person_id' = v_pid AND e.pl ->> 'depot_owner_person_id' = v_pid)) AS names
          FROM src
          CROSS JOIN LATERAL jsonb_array_elements(src.s -> 'plans') WITH ORDINALITY AS e(pl, o)
         GROUP BY src.id, src.s
    ), l AS (
        SELECT src.id, (src.s ->> 'plans_fx_gap')::boolean AS fx_gap,
               -- Sparplaene
               CASE WHEN pl.n > 0 THEN jsonb_build_object(
                   'label', core.fn_ui_tpl('finance.app.goals.d_rate'),
                   'value', CASE WHEN (src.s ->> 'plans_fx_gap')::boolean AND pl.names IS NULL
                                 THEN core.fn_ui_tpl('finance.app.goals.d_rate_plans_anon_nofx')
                                 WHEN (src.s ->> 'plans_fx_gap')::boolean
                                 THEN core.fn_ui_tpl('finance.app.goals.d_rate_plans_nofx', jsonb_build_object(
                                          'plans', pl.names))
                                 WHEN pl.names IS NULL
                                 THEN core.fn_ui_tpl('finance.app.goals.d_rate_plans_anon', jsonb_build_object(
                                          'rate', core.fn_ui_money((src.s ->> 'plans_monthly_eur')::numeric, 'EUR')))
                                 ELSE core.fn_ui_tpl(CASE WHEN pl.n = 1 THEN 'finance.app.goals.d_rate_plan'
                                                          ELSE 'finance.app.goals.d_rate_plans' END, jsonb_build_object(
                                          'rate', core.fn_ui_money((src.s ->> 'plans_monthly_eur')::numeric, 'EUR'),
                                          'plans', pl.names)) END) END AS plan_line,
               -- Dauerauftrag (Raten-Kette)
               CASE WHEN jsonb_typeof(src.s -> 'transfer') = 'object' THEN jsonb_build_object(
                   'label', core.fn_ui_tpl('finance.app.goals.d_rate_from', jsonb_build_object('account',
                                CASE WHEN v_hh OR src.s -> 'transfer' ->> 'account_owner_person_id' = v_pid
                                     THEN (SELECT finance.fn_app_account_ref(tr.account_id) FROM finance.recurring_payments tr
                                            WHERE tr.id = (src.s -> 'transfer' ->> 'rp_id')::int) ELSE v_hh_acct END)),
                   'value', finance.fn_app_order_line((src.s -> 'transfer' ->> 'rp_id')::int)) END AS transfer_line
          FROM src
          LEFT JOIN pl ON pl.id = src.id
    )
    SELECT COALESCE(jsonb_object_agg(l.id::text, jsonb_build_object(
               'fx_gap', COALESCE(l.fx_gap, false),
               'none', l.plan_line IS NULL AND l.transfer_line IS NULL,
               'lines', CASE WHEN l.plan_line IS NULL AND l.transfer_line IS NULL
                             THEN jsonb_build_array(jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_rate'),
                                                                       'value', core.fn_ui_tpl('finance.app.goals.d_rate_none')))
                             ELSE (SELECT jsonb_agg(x ORDER BY o) FROM (VALUES (1, l.plan_line), (2, l.transfer_line)) v(o, x)
                                    WHERE x IS NOT NULL) END)), '{}'::jsonb)
      INTO v_rates
      FROM l;

    -- 2 Sparziele (aktiv, mit Zielbetrag)
    WITH g AS (
        SELECT sg.id, sg.name, sg.target_amount, sg.target_date, sg.current_amount, sg.progress_percent, sg.priority,
               sg.has_fx_gap, sg.behind_amount, finance.fn_savings_goal_pace(sg.id) AS pace,
               (v_hh AND hp.role IS NOT DISTINCT FROM 'child') AS kid, split_part(hp.full_name, ' ', 1) AS kid_name,
               -- Einbruch: das sichtbare Depot des Ziels mit dem groessten Fehlbetrag im Zustand short
               (SELECT v_dep -> s.account_id::text
                  FROM finance.savings_goal_account_share s
                 WHERE s.goal_id = sg.id AND v_dep -> s.account_id::text ->> 'state' = 'short'
                   AND COALESCE(s.share_native, s.share_eur, 0) <> 0
                 ORDER BY (v_dep -> s.account_id::text ->> 'gap')::numeric DESC, s.account_id LIMIT 1) AS dep_short,
               EXISTS (SELECT 1 FROM finance.savings_goal_account_share s
                        WHERE s.goal_id = sg.id AND v_dep -> s.account_id::text ->> 'state' = 'unknown'
                          AND (COALESCE(s.share_native, s.share_eur, 0) <> 0 OR s.has_fx_gap)) AS dep_unknown
          FROM finance.savings_goal_progress sg
          LEFT JOIN core.fn_household_persons() hp ON hp.person_id = sg.beneficiary_person_id
         WHERE sg.status = 'active' AND sg.target_amount IS NOT NULL
           AND sg.id NOT IN (SELECT e.id FROM finance.savings_goals e WHERE e.kind = 'emergency_reserve')
           AND (v_hh OR sg.beneficiary_person_id = v_pid)
    ), gp AS (
        SELECT g.*,
               -- rot nur, wenn das Ziel so nah ist, dass sich der Kurs kaum noch erholen kann
               CASE WHEN g.dep_short IS NOT NULL
                    THEN jsonb_build_object('state', CASE WHEN finance.fn_goal_in_derisk_window(g.id) THEN 'alert' ELSE 'warn' END, 'icon', 'alert',
                             'text', core.fn_ui_tpl('finance.app.goals.cover_short'))
                    WHEN g.pace = 'behind' AND g.behind_amount > 0
                    THEN jsonb_build_object('state', 'warn', 'icon', 'alert',
                             'text', core.fn_ui_tpl('finance.app.goals.pace.behind_gap'))
                    WHEN g.pace = 'paused'
                    THEN jsonb_build_object('state', 'neutral', 'icon', 'pause',
                             'text', core.fn_ui_tpl('finance.app.goals.pace.paused'))
                    WHEN g.pace = 'unmeasurable'
                    THEN jsonb_build_object('state', 'neutral', 'icon', 'info',
                             'text', core.fn_ui_tpl('finance.app.goals.pace.unmeasurable')) END AS pill,
               -- Erklaerzeile zur Pille, bei einem Problem dazu „Das kannst du tun“
               CASE WHEN g.dep_short IS NOT NULL
                    THEN jsonb_build_array(
                             jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.i_cover_short', jsonb_build_object(
                                 'depot', g.dep_short ->> 'name', 'gap', core.fn_ui_money((g.dep_short ->> 'gap')::numeric, 'EUR'))),
                                 'value', NULL, 'kind', 'info'),
                             jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.todo_cover'), 'value', NULL, 'kind', 'todo',
                                 'ask', core.fn_ui_tpl('finance.app.goals.ask_cover', jsonb_build_object('goal', g.name))))
                    WHEN g.pace = 'behind' AND g.behind_amount > 0
                    THEN jsonb_build_array(
                             jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.i_behind', jsonb_build_object(
                                 'gap', core.fn_ui_money(g.behind_amount, 'EUR'))), 'value', NULL, 'kind', 'info'),
                             jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.todo_behind'), 'value', NULL, 'kind', 'todo',
                                 'ask', core.fn_ui_tpl('finance.app.goals.ask_behind', jsonb_build_object('goal', g.name))))
                    WHEN g.pace = 'paused'
                    THEN jsonb_build_array(jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.i_paused'), 'value', NULL, 'kind', 'info'))
                    WHEN g.pace = 'unmeasurable'
                    THEN jsonb_build_array(jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.i_unmeasurable'), 'value', NULL, 'kind', 'info'))
                    ELSE '[]'::jsonb END AS notes,
               CASE WHEN g.pace = 'reached'
                    THEN core.fn_ui_tpl('finance.app.goals.goal_sub_reached', jsonb_build_object(
                             'target', core.fn_ui_money(g.target_amount, 'EUR'), 'date', core.fn_ui_date(g.target_date)))
                    ELSE core.fn_ui_tpl('finance.app.goals.goal_sub', jsonb_build_object(
                             'target', core.fn_ui_money(g.target_amount, 'EUR'), 'date', core.fn_ui_month(g.target_date))) END AS base_sub,
               g.has_fx_gap OR g.dep_unknown OR COALESCE((v_rates -> g.id::text ->> 'fx_gap')::boolean, false) AS row_gap
          FROM g
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'label', gp.name,
               'sub', CASE WHEN gp.kid THEN core.fn_ui_tpl('finance.app.goals.kid_sub', jsonb_build_object('name', gp.kid_name, 'sub', gp.base_sub))
                           ELSE gp.base_sub END,
               'marked', gp.kid,
               'value', core.fn_ui_money(gp.current_amount, 'EUR'),
               'gap', gp.row_gap,
               'pill', gp.pill,
               -- Balken = Fortschritt zum Zielbetrag: auf Kurs neutral (Akzent), sonst die Farbe der Pille; erreicht -> voll
               -- (jedes Ziel traegt seinen Balken)
               'progress', CASE WHEN gp.pace = 'reached' THEN jsonb_build_object('pct', 100, 'state', 'neutral')
                                WHEN gp.progress_percent IS NOT NULL THEN jsonb_build_object(
                               'pct', round(LEAST(GREATEST(gp.progress_percent, 0), 100), 1),
                               'state', CASE WHEN gp.pill ->> 'state' IN ('warn', 'alert') THEN gp.pill ->> 'state'
                                             ELSE 'neutral' END) END,
               'target', NULL,
               -- ein erreichtes Ziel ohne Rate braucht keine Zeile „keine laufende Rate" (weglassen vor erklaeren)
               'details', gp.notes
                          || CASE WHEN gp.pace = 'reached' AND (v_rates -> gp.id::text ->> 'none')::boolean THEN '[]'::jsonb
                               ELSE COALESCE(v_rates -> gp.id::text -> 'lines', '[]'::jsonb) END
                          || (SELECT COALESCE(jsonb_agg(x.d ORDER BY x.o, x.k), '[]'::jsonb) FROM (
                   SELECT 1 AS o, s.rn AS k, jsonb_build_object(
                              'label', core.fn_ui_tpl('finance.app.goals.d_on_account', jsonb_build_object(
                                  'account', CASE WHEN s.vis THEN finance.fn_app_account_ref(s.account_id) ELSE v_hh_acct END)),
                              'value', CASE WHEN s.share_native IS NOT NULL THEN core.fn_ui_money(s.share_native, s.account_currency)
                                            ELSE core.fn_ui_money(s.share_eur, 'EUR') END) AS d
                     FROM (SELECT sh.*, (v_hh OR sa.owner_person_id IS NOT DISTINCT FROM v_pid) AS vis,
                                  row_number() OVER (ORDER BY sh.share_eur DESC NULLS LAST, sh.account_name, sh.account_id) AS rn,
                                  count(*) OVER () AS cnt
                             FROM finance.savings_goal_account_share sh
                             JOIN finance.accounts sa ON sa.id = sh.account_id
                            WHERE sh.goal_id = gp.id AND COALESCE(sh.share_native, sh.share_eur, 0) <> 0) s
                    WHERE s.cnt <= 5 OR s.rn <= 4
                   UNION ALL
                   SELECT 1, 5, jsonb_build_object(
                              'label', core.fn_ui_tpl('finance.app.goals.d_on_more', jsonb_build_object('n', core.fn_ui_num(count(*)))),
                              'value', CASE WHEN bool_and(s.share_eur IS NOT NULL) THEN core.fn_ui_money(sum(s.share_eur), 'EUR') END)
                     FROM (SELECT sh.share_eur, count(*) OVER () AS cnt,
                                  row_number() OVER (ORDER BY sh.share_eur DESC NULLS LAST, sh.account_name, sh.account_id) AS rn
                             FROM finance.savings_goal_account_share sh
                            WHERE sh.goal_id = gp.id AND COALESCE(sh.share_native, sh.share_eur, 0) <> 0) s
                    WHERE s.cnt > 5 AND s.rn > 4
                   HAVING count(*) > 0
                   UNION ALL
                   SELECT 2, 0, jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_target_date'),
                                                   'value', core.fn_ui_date(gp.target_date))
                    WHERE gp.pace IS DISTINCT FROM 'reached') x))
             ORDER BY gp.kid, CASE gp.pill ->> 'state' WHEN 'alert' THEN 0 WHEN 'warn' THEN 1 ELSE 2 END,
                      (gp.pace = 'reached'), gp.target_date, gp.priority NULLS LAST, gp.name), '[]'::jsonb),
           COALESCE(sum(gp.current_amount) FILTER (WHERE NOT gp.kid), 0),
           COALESCE(bool_or(gp.has_fx_gap) FILTER (WHERE NOT gp.kid), false),
           count(*) FILTER (WHERE NOT gp.kid),
           COALESCE(bool_or(gp.kid), false)
      INTO v_goals, v_total, v_gap, v_goals_n, v_has_kids
      FROM gp;

    -- 1 Ruecklagen: Notreserve (nur Haushalt) + Instandhaltung
    IF (v_es->>'exists')::boolean THEN
        v_emerg := jsonb_build_object(
            'label', v_es->>'name',
            'sub', CASE WHEN v_es->>'state' = 'ok'
                        THEN core.fn_ui_tpl('finance.app.goals.emergency_sub_reached', jsonb_build_object(
                                 'target', core.fn_ui_money((v_es->>'target_eur')::numeric, 'EUR')))
                        WHEN v_es->>'target_kind' = 'months' AND v_es->'target_eur' <> 'null'::jsonb
                        THEN core.fn_ui_tpl((ARRAY['finance.app.goals.emergency_sub_months', 'finance.app.goals.emergency_sub_months_one'])[1 + ((v_es->>'months')::numeric = 1)::int], jsonb_build_object(
                                 'target', core.fn_ui_money((v_es->>'target_eur')::numeric, 'EUR'),
                                 'months', core.fn_ui_num((v_es->>'months')::numeric, 1)))
                        WHEN v_es->>'target_kind' = 'months'
                        THEN core.fn_ui_tpl((ARRAY['finance.app.goals.emergency_sub_unknown', 'finance.app.goals.emergency_sub_unknown_one'])[1 + ((v_es->>'months')::numeric = 1)::int], jsonb_build_object(
                                 'months', core.fn_ui_num((v_es->>'months')::numeric, 1)))
                        ELSE core.fn_ui_tpl('finance.app.goals.emergency_sub_amount', jsonb_build_object(
                                 'target', core.fn_ui_money((v_es->>'target_eur')::numeric, 'EUR'))) END,
            'value', core.fn_ui_money((v_es->>'covered_eur')::numeric, 'EUR'),
            'gap', (v_es->>'has_fx_gap')::boolean,
            'pill', CASE WHEN v_es->>'state' = 'warn' THEN jsonb_build_object('state', 'warn', 'icon', 'alert',
                                 'text', core.fn_ui_tpl('finance.app.goals.missing')) END,
            -- Balken = Fortschritt zum Ziel; voll -> voller Balken (wie ein erreichtes Sparziel)
            'progress', CASE WHEN v_es->>'state' = 'ok' THEN jsonb_build_object('pct', 100, 'state', 'neutral')
                             WHEN (v_es->>'target_eur')::numeric > 0 THEN jsonb_build_object(
                            'pct', round(LEAST(100 * (v_es->>'covered_eur')::numeric / (v_es->>'target_eur')::numeric, 100), 1),
                            'state', CASE WHEN v_es->>'state' = 'warn' THEN 'warn' ELSE 'neutral' END) END,
            'target', NULL,
            'details', CASE WHEN v_es->>'state' = 'warn' THEN jsonb_build_array(
                           jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.i_emergency_missing', jsonb_build_object(
                               'gap', core.fn_ui_money((v_es->>'gap_eur')::numeric, 'EUR'))), 'value', NULL, 'kind', 'info'),
                           jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.todo_emergency_missing'), 'value', NULL, 'kind', 'todo',
                               'ask', core.fn_ui_tpl('finance.app.goals.ask_emergency_missing', jsonb_build_object('goal', v_es->>'name'))))
                           ELSE '[]'::jsonb END
                       || CASE WHEN v_es->>'target_kind' = 'months' THEN jsonb_build_array(
                           jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_emergency_fixed'),
                                              'value', core.fn_ui_money((v_es->'basis'->>'fixed_eur')::numeric, 'EUR')),
                           jsonb_build_object('label', core.fn_ui_tpl(CASE WHEN (v_es->'basis'->>'everyday_accounts')::int = 0 THEN 'finance.app.goals.d_emergency_everyday_missing' WHEN (v_es->'basis'->>'everyday_missing')::boolean THEN 'finance.app.goals.d_emergency_everyday_partial'
                                               WHEN v_es->'basis'->'everyday_fixed_accounts' = v_es->'basis'->'everyday_accounts' THEN 'finance.app.goals.d_emergency_everyday_fixed' WHEN (v_es->'basis'->>'everyday_fixed_accounts')::int > 0 THEN 'finance.app.goals.d_emergency_everyday_mixed'
                                               WHEN (v_es->'basis'->>'everyday_provisional')::boolean THEN 'finance.app.goals.d_emergency_everyday_provisional' ELSE 'finance.app.goals.d_emergency_everyday' END),
                                              'value', core.fn_ui_money((v_es->'basis'->>'everyday_eur')::numeric, 'EUR')),
                           jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_emergency_monthly'), 'value', core.fn_ui_money((v_es->'basis'->>'monthly_eur')::numeric, 'EUR')))
                           ELSE '[]'::jsonb END
                       -- eine volle Notreserve ohne Rate braucht keine Zeile „keine laufende Rate" (wie ein erreichtes Sparziel)
                       || CASE WHEN v_es->>'state' = 'ok' AND (v_rates -> (v_es->>'goal_id') ->> 'none')::boolean THEN '[]'::jsonb
                               ELSE COALESCE(v_rates -> (v_es->>'goal_id') -> 'lines', '[]'::jsonb) END
                       || COALESCE((SELECT jsonb_agg(jsonb_build_object(
                              'label', core.fn_ui_tpl('finance.app.goals.d_on_account',
                                  jsonb_build_object('account', finance.fn_app_account_ref((a.x->>'account_id')::int))),
                              'value', core.fn_ui_money((a.x->>'eur')::numeric, 'EUR')) ORDER BY a.o)
                            FROM jsonb_array_elements(v_es->'accounts') WITH ORDINALITY a(x, o)), '[]'::jsonb));
    END IF;

    SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'label', m.goal_name,
               'sub', CASE WHEN m.running_monthly_eur IS NOT NULL
                           THEN core.fn_ui_tpl('finance.app.goals.reserve_rate', jsonb_build_object(
                                    'rate', core.fn_ui_money(m.running_monthly_eur, 'EUR'))) END,
               'value', core.fn_ui_money(m.saved_eur, 'EUR'),
               'gap', COALESCE(sg.has_fx_gap, false),
               'pill', CASE WHEN m.property_status = 'active' AND m.gap_monthly_eur > 0
                            THEN jsonb_build_object('state', 'warn', 'icon', 'alert',
                                     'text', core.fn_ui_tpl('finance.app.goals.reserve_low')) END,
               -- kein Balken: eine Ruecklage hat kein Betragsziel
               'progress', NULL,
               'target', NULL,
               'details', CASE WHEN m.property_status = 'active' AND m.gap_monthly_eur > 0
                               THEN jsonb_build_array(
                                        jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.i_reserve_low', jsonb_build_object(
                                            'gap', core.fn_ui_money(m.gap_monthly_eur, 'EUR'))), 'value', NULL, 'kind', 'info'),
                                        jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.todo_reserve_low'), 'value', NULL, 'kind', 'todo',
                                 'ask', core.fn_ui_tpl('finance.app.goals.ask_reserve_low', jsonb_build_object('goal', m.goal_name))))
                               ELSE '[]'::jsonb END
                          || COALESCE(v_rates -> m.goal_id::text -> 'lines', '[]'::jsonb)
                          || (SELECT COALESCE(jsonb_agg(x.d ORDER BY x.o), '[]'::jsonb) FROM (
                   SELECT 1 AS o, jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_guide'),
                              'more', core.fn_ui_tpl('finance.app.goals.d_guide_more'),
                              'value', core.fn_ui_tpl('finance.app.goals.d_guide_value', jsonb_build_object(
                                  'monthly', core.fn_ui_money(m.recommended_monthly, 'EUR'),
                                  'area', core.fn_ui_num(m.living_area_m2, scale(trim_scale(m.living_area_m2))),
                                  'rate', core.fn_ui_money(m.rate_eur_m2, 'EUR')))) AS d
                    WHERE m.recommended_monthly IS NOT NULL
                   UNION ALL
                   SELECT 1, jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_missing'), 'value', NULL)
                    WHERE m.recommended_monthly IS NULL AND (m.living_area_m2 IS NULL OR m.year_built IS NULL)
                   UNION ALL
                   SELECT 2, jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_property'),
                              'value', m.real_estate_name)) x))
             ORDER BY COALESCE(m.gap_monthly_eur > 0 AND m.property_status = 'active', false) DESC, m.goal_name), '[]'::jsonb),
           COALESCE(sum(m.saved_eur), 0),
           COALESCE(bool_or(sg.has_fx_gap), false),
           count(*) FILTER (WHERE m.gap_monthly_eur > 0 AND m.property_status = 'active')
      INTO v_reserves, v_res_total, v_res_gap, v_res_warn
      FROM finance.maintenance_reserve_status m
      JOIN finance.savings_goals g ON g.id = m.goal_id
      LEFT JOIN finance.savings_goal_progress sg ON sg.id = m.goal_id
     WHERE v_hh OR g.beneficiary_person_id = v_pid;

    -- Notreserve nach der Reihenfolge-Regel (Abweichung zuerst, Erledigtes zuletzt): gelb ganz oben, voll ganz unten,
    -- neutral nach den gelben Instandhaltungs-Zeilen
    IF v_emerg IS NOT NULL THEN
        v_reserves := CASE v_es->>'state'
            WHEN 'warn' THEN jsonb_build_array(v_emerg) || v_reserves
            WHEN 'ok'   THEN v_reserves || jsonb_build_array(v_emerg)
            ELSE COALESCE((SELECT jsonb_agg(x ORDER BY o) FROM jsonb_array_elements(v_reserves) WITH ORDINALITY t(x, o) WHERE o <= v_res_warn), '[]'::jsonb)
                 || jsonb_build_array(v_emerg)
                 || COALESCE((SELECT jsonb_agg(x ORDER BY o) FROM jsonb_array_elements(v_reserves) WITH ORDINALITY t(x, o) WHERE o > v_res_warn), '[]'::jsonb) END;
        v_res_total := v_res_total + COALESCE((v_es->>'covered_eur')::numeric, 0);
        v_res_gap := v_res_gap OR COALESCE((v_es->>'has_fx_gap')::boolean, false);
    END IF;

    -- 3 Sparplaene: Untertitel aus dem HEUTE gueltigen Glied (current_rp_id + days_of_month der View)
    WITH sp0 AS (
        SELECT s.*, bp.full_name AS beneficiary_name,
               finance.fn_app_account_ref(s.depot_id) AS depot_value, finance.fn_app_account_ref(s.settlement_account_id) AS debit_value,
               (v_hh AND bp.role IS NOT DISTINCT FROM 'child') AS kid,
               CASE WHEN s.status = 'paused'
                    THEN jsonb_build_array(jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.i_plan_paused'), 'value', NULL, 'kind', 'info'))
                    WHEN s.status = 'active' THEN COALESCE(v_fund -> s.settlement_account_id::text -> 'notes', '[]'::jsonb)
                    ELSE '[]'::jsonb END AS notes,
               CASE WHEN s.status = 'active' THEN v_fund -> s.settlement_account_id::text -> 'pill' END AS fund_pill,
               COALESCE(s.status = 'active' AND (v_fund -> s.settlement_account_id::text ->> 'fx_gap')::boolean, false) AS row_gap
          FROM finance.savings_plan_overview s
          JOIN finance.accounts d ON d.id = s.depot_id
          LEFT JOIN core.fn_household_persons() bp ON bp.person_id = s.beneficiary_person_id
         WHERE v_hh OR (s.beneficiary_person_id = v_pid AND d.owner_person_id = v_pid)
    ), sq AS (
        SELECT p0.*,
               CASE WHEN p0.status <> 'active' THEN NULL
                    WHEN cardinality(p0.days_of_month) >= 2 AND p0.next_execution IS NOT NULL
                    THEN core.fn_ui_tpl('finance.app.goals.plan_days_next', jsonb_build_object(
                             'n', core.fn_ui_num(cardinality(p0.days_of_month)),
                             'amount', core.fn_ui_money(p0.amount_per_execution, p0.currency),
                             'date', core.fn_ui_date(p0.next_execution)))
                    WHEN p0.amount_per_execution = p0.monthly_amount AND p0.next_execution IS NOT NULL
                    THEN core.fn_ui_tpl('finance.app.goals.plan_next', jsonb_build_object(
                             'date', core.fn_ui_date(p0.next_execution)))
                    ELSE finance.fn_app_order_line(p0.current_rp_id) END AS base_sub
          FROM sp0 p0
    )
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'label', sp.name,
               'sub', CASE WHEN sp.kid AND sp.base_sub IS NOT NULL
                           THEN core.fn_ui_tpl('finance.app.goals.kid_sub', jsonb_build_object('name', split_part(sp.beneficiary_name, ' ', 1), 'sub', sp.base_sub))
                           WHEN sp.kid THEN to_jsonb(split_part(sp.beneficiary_name, ' ', 1))
                           ELSE sp.base_sub END,
               'marked', sp.kid,
               'value', core.fn_ui_money(sp.monthly_amount, sp.currency),
               'gap', sp.row_gap,
               'pill', CASE WHEN sp.status = 'paused'
                            THEN jsonb_build_object('state', 'neutral', 'icon', 'pause',
                                     'text', core.fn_ui_tpl('finance.app.goals.pace.paused'))
                            ELSE sp.fund_pill END,
               'progress', NULL,
               'target', NULL,
               'details', sp.notes || (SELECT COALESCE(jsonb_agg(x.d ORDER BY x.o), '[]'::jsonb) FROM (
                   SELECT 1 AS o, jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_security'),
                              'value', COALESCE(sp.security_name, sp.symbol)) AS d
                    WHERE COALESCE(sp.security_name, sp.symbol) IS NOT NULL
                   UNION ALL
                   SELECT 2, jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_depot'), 'value', sp.depot_value)
                   UNION ALL
                   SELECT 3, jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_from'),
                              'value', sp.debit_value)
                    WHERE v_hh
                   UNION ALL
                   SELECT 4, jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_for'), 'value', sp.beneficiary_name)
                    WHERE v_hh AND sp.beneficiary_name IS NOT NULL
                   UNION ALL
                   SELECT 5, jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_goal'),
                              'value', sp.savings_goal_name)
                    WHERE sp.savings_goal_name IS NOT NULL
                   UNION ALL
                   -- geplante Aenderung: das kuenftige Kopf-Glied als Betrag · Rhythmus · ab Datum
                   SELECT 6, jsonb_build_object('label', core.fn_ui_tpl('finance.app.goals.d_change'),
                              'value', finance.fn_app_order_line(sp.head_rp_id))
                    WHERE sp.change_from IS NOT NULL) x))
             ORDER BY sp.kid, CASE sp.fund_pill ->> 'state' WHEN 'alert' THEN 0 WHEN 'warn' THEN 1 ELSE 2 END,
                      (sp.status = 'active') DESC, sp.name), '[]'::jsonb),
           -- Summe nur ab 2 aktiven Plaenen der Eltern, ohne fehlenden Wechselkurs und ohne gap an einer Zeile (sonst NULL)
           CASE WHEN count(*) FILTER (WHERE sp.status = 'active' AND NOT sp.kid) >= 2
                 AND NOT COALESCE(bool_or(finance.fn_to_eur(sp.monthly_amount, sp.currency) IS NULL)
                                  FILTER (WHERE sp.status = 'active' AND NOT sp.kid), false)
                 AND NOT COALESCE(bool_or(sp.row_gap) FILTER (WHERE NOT sp.kid), false)
                THEN sum(finance.fn_to_eur(sp.monthly_amount, sp.currency)) FILTER (WHERE sp.status = 'active' AND NOT sp.kid) END,
           COALESCE(bool_or(sp.kid), false)
      INTO v_plans, v_plans_sum, v_plan_kids
      FROM sq sp;

    -- was HEUTE je Monat in Ruecklagen + Sparziele fliesst (Hero-Note), aus der einen Raten-Adresse fn_savings_goal_sources;
    -- dieselbe Sicht wie die Zeilen (Notreserve nur im Haushalt); ein Kurs fehlt -> keine Note
    SELECT COALESCE(sum((x.s ->> 'monthly_eur')::numeric), 0), COALESCE(bool_or(x.s -> 'monthly_eur' = 'null'::jsonb), false)
      INTO v_monthly, v_month_gap
      FROM (SELECT finance.fn_savings_goal_sources(sg.id) AS s
              FROM finance.savings_goals sg
              LEFT JOIN core.fn_household_persons() hp ON hp.person_id = sg.beneficiary_person_id
             WHERE sg.status = 'active'
               AND NOT (v_hh AND hp.role IS NOT DISTINCT FROM 'child')
               AND (v_hh OR (sg.beneficiary_person_id = v_pid AND sg.kind <> 'emergency_reserve'))) x;

    -- Sparziele immer (mit Leer-Text), alles Weitere nur mit Eintraegen. Summe „zusammen“ je Abschnitt (einheitlich
    -- mit den Sparplaenen) nur ab 2 Zeilen, nie gleich dem Hero, nie mit Kurs-Luecke
    IF jsonb_array_length(v_reserves) > 0 THEN
        v_sections := v_sections || jsonb_build_object(
            'title', core.fn_ui_tpl('finance.app.goals.section_reserves'),
            'value', CASE WHEN jsonb_array_length(v_reserves) >= 2 AND v_total <> 0 AND NOT v_res_gap
                          THEN core.fn_ui_money(v_res_total, 'EUR') END,
            'empty', core.fn_ui_tpl('finance.app.goals.empty'), 'items', v_reserves);
    END IF;
    v_sections := v_sections || jsonb_build_object(
        'title', core.fn_ui_tpl('finance.app.goals.section_goals'),
        'value', CASE WHEN v_goals_n >= 2 AND v_res_total <> 0 AND NOT v_gap
                      THEN core.fn_ui_money(v_total, 'EUR') END,
        'empty', core.fn_ui_tpl('finance.app.goals.empty'), 'items', v_goals);
    IF jsonb_array_length(v_plans) > 0 THEN
        v_sections := v_sections || jsonb_build_object(
            'title', core.fn_ui_tpl('finance.app.goals.section_plans'),
            'value', CASE WHEN v_plans_sum > 0 THEN core.fn_ui_tpl('finance.app.goals.reserve_rate', jsonb_build_object(
                                                        'rate', core.fn_ui_money(v_plans_sum, 'EUR'))) END,
            'empty', core.fn_ui_tpl('finance.app.goals.empty'), 'items', v_plans);
    END IF;

    RETURN jsonb_build_object(
        'ok', true,
        'gap_note', core.fn_ui_tpl('finance.app.gap'),
        'title', core.fn_ui_tpl('finance.app.goals.title'),
        'hero', jsonb_build_object(
            'hint', CASE WHEN v_has_kids OR v_plan_kids
                         THEN jsonb_build_object('text', core.fn_ui_tpl('finance.app.goals.hero_kids'),
                                                 'more', core.fn_ui_tpl('finance.app.goals.hero_kids_more'), 'marked', true) END,
            'label', core.fn_ui_tpl('finance.app.goals.hero'),
            'value', core.fn_ui_money(v_total + v_res_total, 'EUR'),
            'gap', v_gap OR v_res_gap,
            -- die Aufteilung steht als „zusammen“ an den Abschnitten; die Note sagt, was je Monat dazukommt
            -- (nie dieselbe Zahl wie „zusammen … im Monat“ der Sparplaene auf derselben Seite)
            'note', CASE WHEN v_monthly > 0 AND NOT v_month_gap AND v_monthly IS DISTINCT FROM v_plans_sum
                         THEN core.fn_ui_tpl('finance.app.goals.hero_note_monthly', jsonb_build_object(
                                  'amount', core.fn_ui_money(v_monthly, 'EUR'))) END),
        'banners', '[]'::jsonb,
        -- Kurs benutzt: Anteil eines sichtbaren Ziels auf einem Konto fremder Waehrung (auch im Rest 'weitere n'), Kurs-
        -- Waehrung der Positionen eines Deckungs-Depots, Sparplan-Raten (stehen in ihrer Waehrung auf der Seite)
        'footer', finance.fn_app_fx_footer(ARRAY(
            SELECT s.account_currency::text FROM finance.savings_goal_account_share s
              JOIN finance.savings_goals sg ON sg.id = s.goal_id
             WHERE s.goal_status = 'active' AND (v_hh OR sg.beneficiary_person_id = v_pid)
               AND (COALESCE(s.share_native, s.share_eur, 0) <> 0 OR s.has_fx_gap)
            UNION
            SELECT COALESCE(o.price_currency, o.currency)::text FROM finance.depot_holdings_overview o
             WHERE o.shares > 0 AND v_dep ? o.account_id::text
            UNION
            SELECT c #>> '{}' FROM jsonb_path_query(v_sections, 'lax $.**.currency') c)),
        'sections', v_sections);
END;
$$;

REVOKE ALL ON FUNCTION finance.fn_app_screen_goals(jsonb) FROM public;
-- EXECUTE an finance_rw: core.fn_provision_package_roles (Bulk); finance_ro/core_ro bekommen ihn nicht (DEFINER).
