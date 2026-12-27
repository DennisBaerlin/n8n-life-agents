-- ============================================================
-- finance.fn_app_screen_accounts(p jsonb) — Mini-App-Bildschirm „Konten“ (READ, View-Modell v1)
--   Handler der Registry app_screens (docs/package-contract.md §3.12), ersetzt „Zahlungen“ (UX-Gesamtkonzept
--   2026-10-31, 5.2). Frage der Seite: Steht genug auf jedem Konto, und was bewegt sich in den naechsten Tagen?
--   Abschnitt finance.app.accounts.section: Frage: Was steht heute auf diesem Konto, reicht es bis zum naechsten Geldeingang, und was geht ab oder kommt rein?
--   Abschnitt finance.app.accounts.section_none: Frage: Welche Konten gibt es?
--   Konten = finance.fn_app_accounts_listed (die eine Regel: Haushalt ohne Kinder-Konten, sonst nur eigene); ein Konto
--   ohne Saldo und ohne Bewegung im Fenster von Zeile 3/4 entfaellt (Verrechnungskonto 0).
--   Abschnitts-Titel = Konto-Wert (finance.fn_app_account_value: Zeichen + Bank-Kuerzel); Banner und ask-Texte nennen den
--   rohen Namen.
--   Darf die Person das Konto-Zeichen aendern (core.fn_app_can_act 'acem'), traegt der Konto-Wert tap und die View
--   symbol_choices (finance.fn_account_emoji_choices) fuer das Raster.
--   Kein Hero (die Frage ist je Konto; ein Haushalts-„Abgaenge“ mischt Sparen mit Rechnungen).
--   Zeilen je Konto — jede Karte gleich gebaut, immer vier (Owner-Abnahme 2026-10-31):
--     1 Stand heute — Saldo; sub „davon x frei“, wenn Ziel-Geld darauf liegt (finance.fn_account_free_balance); liegt mehr
--       Ziel-Geld darauf als Saldo -> warn „ueberplant“ mit Erklaerzeile. Aufklappen: Zurueckgelegt fuer Ziele (immer,
--       auch 0), Besitzer (Haushalts-Sicht), Bank (nur mit Kuerzel, erklaert es), Kontoauszug (Datum; ein Geld-Konto ohne Auszug und darum ohne Vorschau:
--       „noch keiner“ — dieselbe Stelle bei jedem Konto).
--     2 Urteil allein aus finance.fn_account_low_state (dieselbe Rechnung wie die Spiegel-Pille am Sparplan):
--       outlook = „Tiefster Stand“ bis zum Geldeingang, Aufklappen = Erklaerzeilen (fn_app_low_state_explain) + Bruecke
--       (Stand, gebucht seit Abgleich, feste Ab-/Eingaenge, Alltag, Ergebnis-Zeile mit Datum, Puffer, naechster
--       Geldeingang, Umbuchungs-Vorschlag nur Haushalt + alert); die Alltag-Zeile steht immer (auch 0) mit Herkunft des
--       Betrags, Link „Alltagsausgaben aendern“ an ihr, vor dem Start der Schaetzung am Hinweis darunter;
--       Auszug zu alt (verdict stale) -> Wert „–“, Erklaerung und Auszug-Datum statt Bruecke; funding = „Reicht bis“ mit dem Monat, in dem das FREIE Geld aufgebraucht ist
--       (ohne Lauf-Ende „ueber <Monat> hinaus“; nie ein negativer Kontostand, Owner-Abnahme 2026-10-31). Pille nur
--       warn/alert, gebaut allein von finance.fn_app_low_state_pill (Konten-Zeile funding mit p_month_row: „x im Monat
--       mehr ab als rein“); Kurs fehlt -> gap ohne Pille. Ohne Vorschau (Geld-Konto ohne Auszug, oder Abgaenge bei
--       unbekanntem Alltag): „Tiefster Stand —“, aufgeklappt was fehlt; Deckungs-/Sparkonto ohne Abgang: „Reicht ·
--       nichts geht ab“.
--     3 Gehen ab / 4 Kommen rein — bis zum 15. „noch im <Monat>“ (Rest des laufenden Monats ab heute), danach „im
--       <Monat>“ (naechster voller Monat) (Owner-Entscheide 2026-10-31/11-01: jede Monatszahlung genau einmal, Ein- und
--       Ausgaenge vergleichbar, am Monatsanfang der laufende Monat), Summe + Anzahl (ohne Zahlung „0 · keine Zahlungen“), Aufklappen =
--       Einzelposten (finance.fn_app_payment_rows, gedeckelt); nie eine Netto-Summe, kein Abschnittswert. Die erste
--       Liste mit Posten traegt den Kalender bis Ende des naechsten Monats (finance.fn_app_account_calendar).
--   Reihenfolge nach Kontoart (Owner-Abnahme 2026-10-31): Girokonten (Geld-Konto mit Vorschau und Abgaengen, oder ohne
--   Auszug mit Abgaengen) ->
--   Tagesgeld/Spar-/Verrechnungskonten -> Festgeld -> P2P; darin gemeinsame vor eigenen Konten, dann Name. Ein Problem
--   bleibt an seinem Platz (Pille + Hinweis auf der Startseite).
--   ZERO-TRUST (core.fn_app_sees_household): eine Zahlung von einem verborgenen Konto erscheint als „Vom Haushalt“, ein
--   Geldeingang aus verborgener Quelle ohne Namen, der Umbuchungs-Vorschlag (nennt ein Haushaltskonto) nur im Haushalt.
--   params.probe = true -> {ok, empty, banners}: Konto-Hinweise der Startseite kommen nur von hier (P2): outlook warn
--   + alert, Ziel-Geld-Luecke nur alert (fn_account_low_state mit p_alert_only); Ziel = accounts.
--   Fehler als Daten, nie RAISE: Frei-SQL-Sitzung -> forbidden, kaputte Eingabe -> bad_request.
--   SECURITY DEFINER + gepinnter search_path + REVOKE PUBLIC (Muster overview).
--   Tests: tests/db/finance/test_fn_app_screen_accounts.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_app_screen_accounts(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, finance, core, pg_temp
AS $$
DECLARE
    v_pid      text;
    v_hh       boolean;
    v_probe    boolean := COALESCE(p -> 'params' -> 'probe' = 'true'::jsonb, false);
    v_today    date := CURRENT_DATE;
    -- Fenster „Gehen ab / Kommen rein“ (Owner 2026-11-01): bis zum 15. der Rest des laufenden Monats, danach der naechste
    -- volle Monat — jede Monatszahlung steht genau einmal da
    v_rest     boolean := extract(day FROM CURRENT_DATE) <= 15;
    v_from     date := CASE WHEN extract(day FROM CURRENT_DATE) <= 15 THEN CURRENT_DATE
                            ELSE (date_trunc('month', CURRENT_DATE) + interval '1 month')::date END;
    v_until    date := CASE WHEN extract(day FROM CURRENT_DATE) <= 15
                            THEN (date_trunc('month', CURRENT_DATE) + interval '1 month' - interval '1 day')::date
                            ELSE (date_trunc('month', CURRENT_DATE) + interval '2 months' - interval '1 day')::date END;
    v_acc      record;
    v_ls       jsonb;
    v_o        jsonb;
    v_b        jsonb;
    v_occ      jsonb;
    v_cur      text;
    v_free     numeric;
    v_res      numeric;
    v_items    jsonb;
    v_det      jsonb;
    v_pill     jsonb;
    v_rank     int;
    v_n        int;
    v_cal_done boolean;
    v_sum      numeric;
    v_banner   jsonb;
    v_sugg     jsonb;
    v_ask      jsonb;                   -- Chat-Link der Alltag-Zeile
    v_min_mon  int := core.fn_config_require('finance', 'finance', 'everyday_min_months')::int;
    v_secs     jsonb := '[]'::jsonb;    -- [{rank, name, section}]
    v_banners  jsonb := '[]'::jsonb;
    v_shown    int := 0;
    v_out      boolean;                 -- geht im naechsten Monat etwas ab
    v_curs     text[] := '{}';          -- Waehrungen der gezeigten Konten (Quellen-Hinweis, finance.fn_app_fx_footer)
    v_tap      boolean;                 -- darf das Konto-Zeichen aus der App aendern (core.fn_app_can_act)

BEGIN
    IF core.fn_is_free_sql_session() THEN
        RETURN jsonb_build_object('ok', false, 'code', 'forbidden');
    END IF;
    IF jsonb_typeof(p) IS DISTINCT FROM 'object' OR jsonb_typeof(p -> 'person_id') IS DISTINCT FROM 'string' THEN
        RETURN jsonb_build_object('ok', false, 'code', 'bad_request');
    END IF;
    v_pid   := p ->> 'person_id';
    v_hh    := core.fn_app_sees_household(v_pid);
    v_tap   := NOT v_probe AND core.fn_app_can_act(v_pid, 'acem');

    FOR v_acc IN
        SELECT a.id, a.name, a.currency, a.account_type::text AS account_type, a.last_reconciled_at, a.bank,
               finance.fn_app_account_value(a.emoji, a.account_type, a.name, a.bank, CASE WHEN v_tap THEN a.id END) AS acc_value,
               COALESCE(b.balance, 0) AS balance, hp.full_name AS owner_name
          FROM finance.fn_app_accounts_listed(v_pid) l(id)
          JOIN finance.accounts a ON a.id = l.id
          LEFT JOIN finance.account_balances b ON b.account_id = a.id
          LEFT JOIN core.fn_household_persons() hp ON hp.person_id = a.owner_person_id
         ORDER BY a.name, a.id
    LOOP
        v_cur := v_acc.currency;
        v_occ := finance.fn_app_payment_occurrences(v_acc.id, v_from, v_until, v_hh, v_pid);
        v_ls := finance.fn_account_low_state(v_acc.id, v_probe);
        -- leeres Konto ohne Bewegung entfaellt (B10) — ausser es traegt schon eine Warnung (Sparplan ab naechstem Monat)
        CONTINUE WHEN v_acc.balance = 0 AND jsonb_array_length(v_occ->'rows') = 0 AND v_ls->>'state' NOT IN ('warn', 'alert');
        v_shown := v_shown + 1;
        v_curs := v_curs || v_cur || ARRAY(SELECT jsonb_array_elements_text(v_occ -> 'currencies'));

        -- Banner (nur probe): outlook warn + alert, Ziel-Geld-Luecke nur alert
        IF v_probe THEN
            v_sugg := NULL;
            IF v_hh AND v_ls->>'state' = 'alert' AND v_ls->>'verdict' = 'buffer' THEN
                v_sugg := finance.fn_account_outlook(v_acc.id)->'suggestion';
            END IF;
            -- der EINE Hinweis-Text zum Urteil (auch Kinder-Konten im Ziele-probe)
            v_banner := finance.fn_app_low_state_banner(v_ls, v_acc.name, v_sugg);
            IF v_banner IS NOT NULL THEN
                v_banners := v_banners || jsonb_build_array(
                    v_banner || jsonb_build_object('target', jsonb_build_object('screen', 'accounts', 'params', '{}'::jsonb))
                             -- dieselbe Sache nennt finance.fn_open_items als fehlenden Kontoauszug
                             || CASE WHEN v_ls->>'verdict' = 'stale' THEN jsonb_build_object('subject', 'statement:' || v_acc.id) ELSE '{}'::jsonb END);
            END IF;
            CONTINUE;
        END IF;

        -- Reihenfolge nach Kontoart (Owner-Abnahme 2026-10-31): Girokonten (Geld-Konto mit Abgaengen und Vorschau bzw. ohne Auszug),
        -- dann Tagesgeld/Spar- und Verrechnungskonten, Festgeld, P2P; ein Problem bleibt an seinem Platz (Pille + Startseite)
        v_rank := CASE WHEN v_acc.account_type = 'cash'
                            AND ((v_ls->>'source' = 'outlook' AND (v_ls->>'has_outflow')::boolean)
                                 OR (v_ls->>'source' = 'none'
                                     AND EXISTS (SELECT 1 FROM jsonb_array_elements(v_occ->'rows') x WHERE (x->>'amount')::numeric < 0)))
                       THEN 1
                       WHEN v_acc.account_type = 'cash' THEN 2
                       WHEN v_acc.account_type = 'fixed_deposit' THEN 3
                       ELSE 4 END;

        -- 1 Stand heute (+ frei / mehr verplant als vorhanden)
        v_free := finance.fn_account_free_balance(v_acc.id);
        v_res  := CASE WHEN v_free IS NULL THEN 0 ELSE GREATEST(v_acc.balance - v_free, 0) END;
        v_pill := NULL;
        v_det := '[]'::jsonb;
        IF v_res > v_acc.balance THEN
            v_pill := jsonb_build_object('state', 'warn', 'icon', 'alert',
                          'text', core.fn_ui_tpl('finance.app.accounts.pill_overcommitted'));
            v_det := jsonb_build_array(
                jsonb_build_object('label', core.fn_ui_tpl('finance.app.accounts.i_overcommitted',
                                       jsonb_build_object('amount', core.fn_ui_money(v_res - v_acc.balance, v_cur))),
                                   'value', NULL, 'kind', 'info'),
                jsonb_build_object('label', core.fn_ui_tpl('finance.app.accounts.todo_overcommitted'), 'value', NULL, 'kind', 'todo',
                                   'ask', core.fn_ui_tpl('finance.app.accounts.ask_overcommitted', jsonb_build_object('account', v_acc.name))));
        END IF;
        -- jede Karte gleich gebaut: „Zurueckgelegt fuer Ziele“ steht immer, auch mit 0
        v_det := v_det || jsonb_build_object('label', core.fn_ui_tpl('finance.app.accounts.d_reserved'),
                                             'value', core.fn_ui_money(v_res, v_cur));
        IF v_hh THEN
            v_det := v_det || jsonb_build_object('label', core.fn_ui_tpl('finance.app.accounts.d_owner'),
                                                 'value', COALESCE(to_jsonb(v_acc.owner_name), core.fn_ui_tpl('finance.app.common.joint')));
        END IF;
        -- Bank ausgeschrieben: erklaert das Kuerzel an der Konto-Kachel
        v_det := v_det || COALESCE(finance.fn_app_bank_row(v_acc.bank), '[]'::jsonb);
        -- Kontoauszug bei jedem Konto an derselben Stelle; ein Geld-Konto, dem ohne Auszug die Vorschau fehlt (kein Urteil),
        -- sagt dort, was fehlt und wer es behebt (ein Sparkonto mit „Reicht bis“ braucht keinen)
        IF v_acc.last_reconciled_at IS NOT NULL OR (v_acc.account_type = 'cash' AND v_ls->>'source' = 'none') THEN
            v_det := v_det || jsonb_build_object('label', core.fn_ui_tpl('finance.app.accounts.d_statement'),
                                                 'value', CASE WHEN v_acc.last_reconciled_at IS NOT NULL
                                                               THEN core.fn_ui_date(v_acc.last_reconciled_at)
                                                               ELSE core.fn_ui_tpl('finance.app.accounts.d_statement_none') END);
        END IF;
        v_items := jsonb_build_array(jsonb_build_object(
            'label', core.fn_ui_tpl('finance.app.accounts.balance_today'),
            'sub', CASE WHEN v_res > 0 AND v_pill IS NULL
                        THEN core.fn_ui_tpl('finance.app.accounts.free_of', jsonb_build_object('amount', core.fn_ui_money(v_free, v_cur))) END,
            'value', core.fn_ui_money(v_acc.balance, v_cur),
            'gap', v_acc.balance <> 0 AND finance.fn_to_eur(v_acc.balance, v_cur) IS NULL,
            'pill', v_pill, 'progress', NULL, 'target', NULL, 'details', v_det));

        -- 2 Urteil aus fn_account_low_state — steht bei JEDER Karte (Owner-Abnahme 2026-10-31: Karten gleich gebaut; der
        --   Banner der Startseite zeigt so nie auf ein Konto ohne passende Zeile)
        v_out := EXISTS (SELECT 1 FROM jsonb_array_elements(v_occ->'rows') x WHERE (x->>'amount')::numeric < 0);
        IF v_ls->>'source' = 'outlook'
           OR (v_ls->>'source' = 'funding' AND ((v_ls->>'has_outflow')::boolean OR v_ls->>'state' IN ('warn', 'alert'))) THEN
            -- die EINE Pille zum Urteil (auch Spiegel-Pille am Sparplan auf Ziele); die Zeile „Reicht bis“ traegt den
            -- Monat schon als Wert, ihre Pille sagt deshalb, warum (p_month_row)
            v_pill := finance.fn_app_low_state_pill(v_ls, v_ls->>'source' = 'funding');

            IF v_ls->>'verdict' = 'stale' THEN
                -- keine Zahl: mit dem alten Auszug waere sie zu tief; das Datum sagt, wie alt er ist
                v_items := v_items || jsonb_build_object(
                    'label', core.fn_ui_tpl('finance.app.accounts.low'), 'sub', NULL,
                    'value', core.fn_ui_tpl('finance.app.accounts.low_unknown'),
                    'gap', false, 'pill', v_pill, 'progress', NULL, 'target', NULL,
                    'details', finance.fn_app_low_state_explain(v_ls, NULL, false, v_acc.name)
                               || jsonb_build_object('label', core.fn_ui_tpl('finance.app.accounts.d_statement_last'),
                                                     'value', core.fn_ui_date((v_ls->>'statement_date')::date)));
            ELSIF v_ls->>'source' = 'outlook' THEN
                v_o := finance.fn_account_outlook(v_acc.id);
                v_b := v_o->'bridge';
                v_det := finance.fn_app_low_state_explain(v_ls, NULL, false, v_acc.name);
                IF jsonb_typeof(v_b) = 'object' THEN
                    -- Stand = der bestaetigte (Kontoauszug); eine spaeter erfasste, rueckdatierte Buchung zaehlt mit zu
                    -- „Gebucht seit“ — die Posten summieren weiter exakt auf den tiefsten Stand
                    v_sum := COALESCE((v_b->>'confirmed')::numeric, (v_b->>'base')::numeric);
                    v_det := v_det || jsonb_build_object(
                        'label', core.fn_ui_tpl('finance.app.accounts.b_start', jsonb_build_object('date', core.fn_ui_date((v_b->>'from')::date - 1))),
                        'value', core.fn_ui_money(v_sum, v_cur));
                    v_sum := (v_b->>'booked')::numeric + (v_b->>'base')::numeric - v_sum;
                    IF v_sum <> 0 THEN
                        v_det := v_det || jsonb_build_object(
                            'label', core.fn_ui_tpl('finance.app.accounts.b_booked', jsonb_build_object('date', core.fn_ui_date((v_b->>'from')::date))),
                            'value', core.fn_ui_money(v_sum, v_cur, v_sum > 0));
                    END IF;
                    IF (v_b->>'out')::numeric <> 0 THEN
                        v_det := v_det || jsonb_build_object(
                            'label', core.fn_ui_tpl('finance.app.accounts.b_out', jsonb_build_object('date', core.fn_ui_date((v_ls->>'low_date')::date))),
                            'value', core.fn_ui_money((v_b->>'out')::numeric, v_cur));
                    END IF;
                    IF (v_b->>'in')::numeric <> 0 THEN
                        v_det := v_det || jsonb_build_object(
                            'label', core.fn_ui_tpl('finance.app.accounts.b_in', jsonb_build_object('date', core.fn_ui_date((v_ls->>'low_date')::date))),
                            'value', core.fn_ui_money((v_b->>'in')::numeric, v_cur, true));
                    END IF;
                    -- den Alltag setzt der Buchhalter im Chat (tool_set_account everyday_amount / everyday_default)
                    v_ask := jsonb_build_object(
                        'ask', core.fn_ui_tpl('finance.app.accounts.ask_everyday', jsonb_build_object('account', v_acc.name)),
                        'ask_label', core.fn_ui_tpl('finance.app.accounts.change_everyday'));
                    IF v_o->>'everyday_source' IN ('account', 'estimate') THEN
                        v_det := v_det || (jsonb_build_object(
                            'label', CASE WHEN v_o->>'everyday_source' = 'account'
                                THEN core.fn_ui_tpl('finance.app.accounts.b_everyday_account', jsonb_build_object(
                                         'per_month', core.fn_ui_money(abs((v_o->>'everyday_per_month')::numeric), v_cur),
                                         'days', core.fn_ui_num((v_b->>'days')::numeric)))
                                ELSE core.fn_ui_tpl(CASE WHEN (v_o->>'provisional')::boolean THEN 'finance.app.accounts.b_everyday_provisional'
                                                         ELSE 'finance.app.accounts.b_everyday' END, jsonb_build_object(
                                         'per_day', core.fn_ui_money(abs((v_o->>'everyday_per_day')::numeric), v_cur),
                                         'days', core.fn_ui_num((v_b->>'days')::numeric))) END,
                            'value', core.fn_ui_money((v_b->>'everyday')::numeric, v_cur)) || v_ask);
                    ELSE
                        v_n := COALESCE((v_o->>'everyday_days')::int, 0) / finance.fn_everyday_month_days();
                        v_det := v_det || jsonb_build_array(
                            jsonb_build_object('label', core.fn_ui_tpl('finance.app.accounts.b_everyday_collecting', jsonb_build_object(
                                                   'min_months', core.fn_ui_num(v_min_mon))),
                                               'value', core.fn_ui_money((v_b->>'everyday')::numeric, v_cur)),
                            jsonb_build_object('label', core.fn_ui_tpl(CASE WHEN v_n = 0 THEN 'finance.app.accounts.i_everyday_first'
                                                                            ELSE 'finance.app.accounts.i_everyday_collecting' END,
                                                   jsonb_build_object('min_months', core.fn_ui_num(v_min_mon), 'months', core.fn_ui_num(v_n))),
                                               'value', NULL, 'kind', 'info') || v_ask);
                    END IF;
                    v_det := v_det || jsonb_build_object(
                        'label', core.fn_ui_tpl('finance.app.accounts.low_result', jsonb_build_object('date', core.fn_ui_date((v_ls->>'low_date')::date))),
                        'value', core.fn_ui_money((v_ls->>'amount')::numeric, v_cur), 'kind', 'result');
                END IF;
                -- Konto ohne erwarteten Abgang hat keinen Puffer (buffer_source none): keine 0-€-Zeile
                IF v_o->>'buffer_source' IS DISTINCT FROM 'none' THEN
                    v_det := v_det || jsonb_build_object(
                        'label', core.fn_ui_tpl(CASE WHEN v_o->>'buffer_source' = 'account' THEN 'finance.app.accounts.b_buffer_account'
                                                     ELSE 'finance.app.accounts.b_buffer_default' END),
                        'value', core.fn_ui_money((v_o->>'buffer')::numeric, v_cur),
                        -- Puffer setzt der Buchhalter im Chat (tool_set_account min_balance); der Link legt die Bitte vor
                        'ask', core.fn_ui_tpl('finance.app.accounts.ask_buffer', jsonb_build_object('account', v_acc.name)),
                        'ask_label', core.fn_ui_tpl('finance.app.accounts.change_buffer'));
                END IF;
                IF v_o->>'next_income_date' IS NOT NULL THEN
                    v_det := v_det || jsonb_build_object(
                        'label', CASE WHEN v_hh OR EXISTS (
                                          SELECT 1 FROM finance.recurring_payments r JOIN finance.accounts sa ON sa.id = r.account_id
                                           WHERE r.id = (v_o->>'next_income_rp_id')::int
                                             AND (sa.id = v_acc.id OR sa.owner_person_id IS NOT DISTINCT FROM v_pid))
                                      THEN core.fn_ui_tpl('finance.app.accounts.b_income', jsonb_build_object('name', v_o->>'next_income_name'))
                                      ELSE core.fn_ui_tpl('finance.app.accounts.b_income_anon') END,
                        'value', core.fn_ui_tpl('finance.app.accounts.d_payment', jsonb_build_object(
                                     'date', core.fn_ui_date((v_o->>'next_income_date')::date),
                                     'amount', CASE WHEN v_o->>'next_income_amount' IS NOT NULL
                                                    THEN core.fn_ui_money((v_o->>'next_income_amount')::numeric, v_cur, true) END)));
                END IF;
                v_sugg := CASE WHEN v_hh AND v_pill->>'state' = 'alert' AND v_ls->>'verdict' = 'buffer' THEN v_o->'suggestion' END;
                IF jsonb_typeof(v_sugg) = 'object' THEN
                    v_det := v_det || jsonb_build_object(
                        'label', core.fn_ui_tpl('finance.app.accounts.b_suggest', jsonb_build_object(
                                     'amount', core.fn_ui_money((v_sugg->>'amount')::numeric, v_cur),
                                     'from', v_sugg->>'from_account', 'by', core.fn_ui_date((v_sugg->>'by_date')::date))),
                        'value', NULL);
                END IF;
                v_items := v_items || jsonb_build_object(
                    'label', core.fn_ui_tpl('finance.app.accounts.low'),
                    'sub', NULL,
                    'value', core.fn_ui_money((v_ls->>'amount')::numeric, v_cur),
                    'gap', (v_ls->>'gap')::boolean, 'pill', v_pill, 'progress', NULL, 'target', NULL,
                    'details', v_det);
            ELSE
                -- Spar-/Deckungskonto: bis wann reicht das FREIE Geld (nie ein negativer Kontostand in 24 Monaten)
                v_items := v_items || jsonb_build_object(
                    'label', core.fn_ui_tpl(CASE WHEN v_ls->>'on_date' IS NOT NULL THEN 'finance.app.accounts.until'
                                                 ELSE 'finance.app.accounts.lasts' END),
                    'sub', core.fn_ui_tpl('finance.app.accounts.low_funding_sub', jsonb_build_object(
                               'out', core.fn_ui_money(abs(COALESCE((v_ls->>'monthly_out')::numeric, 0)), v_cur),
                               'in', core.fn_ui_money(COALESCE((v_ls->>'monthly_in')::numeric, 0), v_cur))),
                    'value', CASE WHEN v_ls->>'on_date' IS NOT NULL THEN core.fn_ui_month((v_ls->>'on_date')::date)
                                  WHEN v_ls->>'horizon_end' IS NOT NULL
                                  THEN core.fn_ui_tpl('finance.app.accounts.until_beyond', jsonb_build_object(
                                           'month', core.fn_ui_month((v_ls->>'horizon_end')::date))) END,
                    'gap', (v_ls->>'gap')::boolean, 'pill', v_pill, 'progress', NULL, 'target', NULL,
                    'details', finance.fn_app_low_state_explain(v_ls, NULL, true, v_acc.name));
            END IF;
        ELSIF v_ls->>'source' = 'none' AND (v_acc.account_type = 'cash' OR v_out) THEN
            -- ohne Vorschau (kein Auszug, Alltag unbekannt): die Zeile bleibt, „—“, aufgeklappt was fehlt und wer es behebt
            v_items := v_items || jsonb_build_object(
                'label', core.fn_ui_tpl('finance.app.accounts.low'), 'sub', NULL, 'value', NULL,
                'gap', false, 'pill', NULL, 'progress', NULL, 'target', NULL,
                'details', jsonb_build_array(jsonb_build_object('label', core.fn_ui_tpl('finance.app.accounts.d_no_preview'), 'value', NULL)));
        ELSE
            -- Spar-/Deckungskonto, von dem nichts abgeht
            v_items := v_items || jsonb_build_object(
                'label', core.fn_ui_tpl('finance.app.accounts.lasts'), 'sub', NULL,
                'value', core.fn_ui_tpl('finance.app.accounts.nothing_out'),
                'gap', false, 'pill', NULL, 'progress', NULL, 'target', NULL);
        END IF;

        -- 3 Gehen ab / 4 Kommen rein (getrennt, nie netto) — immer, ohne Zahlung „0 · keine Zahlungen“
        --   Kalender (finance.fn_app_account_calendar) einmal je Konto, unter der ersten aufgeklappten Liste mit Posten:
        --   „Gehen ab“, bei einem Konto nur mit Eingaengen „Kommen rein“; ohne Posten nichts zum Aufklappen, also kein Link
        v_cal_done := false;
        FOR v_n IN 0..1 LOOP
            SELECT COALESCE(jsonb_agg(x), '[]'::jsonb), COALESCE(sum((x->>'amount')::numeric), 0) INTO v_det, v_sum
              FROM jsonb_array_elements(v_occ->'rows') x
             WHERE CASE WHEN v_n = 0 THEN (x->>'amount')::numeric < 0 ELSE (x->>'amount')::numeric > 0 END;
            v_items := v_items || (jsonb_build_object(
                'label', core.fn_ui_tpl(CASE WHEN v_n = 0 AND v_rest THEN 'finance.app.accounts.out_month_rest'
                                             WHEN v_n = 0 THEN 'finance.app.accounts.out_month'
                                             WHEN v_rest THEN 'finance.app.accounts.in_month_rest'
                                             ELSE 'finance.app.accounts.in_month' END,
                             jsonb_build_object('month', core.fn_ui_month(v_from, true))),
                'sub', CASE WHEN jsonb_array_length(v_det) = 0
                            THEN core.fn_ui_tpl(CASE WHEN v_n = 0 THEN 'finance.app.accounts.n_payments_none'
                                                     ELSE 'finance.app.accounts.n_incoming_none' END)
                            ELSE core.fn_ui_tpl(CASE WHEN v_n = 0 AND jsonb_array_length(v_det) = 1 THEN 'finance.app.accounts.n_payment_one'
                                                     WHEN v_n = 0 THEN 'finance.app.accounts.n_payments'
                                                     WHEN jsonb_array_length(v_det) = 1 THEN 'finance.app.accounts.n_incoming_one'
                                                     ELSE 'finance.app.accounts.n_incoming' END,
                                     jsonb_build_object('n', core.fn_ui_num(jsonb_array_length(v_det)))) END,
                'value', core.fn_ui_money(v_sum, v_cur, v_n = 1 AND v_sum <> 0),
                'gap', (v_occ->>'fx_gap')::boolean, 'pill', NULL, 'progress', NULL, 'target', NULL,
                'details', CASE WHEN jsonb_array_length(v_det) = 0 THEN '[]'::jsonb
                                ELSE finance.fn_app_payment_rows(jsonb_build_object('rows', v_det)) END)
                || CASE WHEN NOT v_cal_done AND jsonb_array_length(v_det) > 0
                        THEN jsonb_build_object('calendar', finance.fn_app_account_calendar(v_acc.id, v_ls, v_hh, v_pid))
                        ELSE '{}'::jsonb END);
            v_cal_done := v_cal_done OR jsonb_array_length(v_det) > 0;
        END LOOP;

        -- Sortierung: Kontoart, gemeinsame Konten vor eigenen, Name
        v_secs := v_secs || jsonb_build_object('rank', v_rank, 'own', v_acc.owner_name IS NOT NULL, 'name', v_acc.name, 'section', jsonb_build_object(
            'title', core.fn_ui_tpl('finance.app.accounts.section', jsonb_build_object('account', v_acc.acc_value)),
            'value', NULL,
            'empty', core.fn_ui_tpl('finance.app.accounts.empty'),
            'items', v_items));
    END LOOP;

    IF v_probe THEN
        SELECT COALESCE(jsonb_agg(b.e ORDER BY b.e->>'state' = 'alert' DESC, b.pos), '[]'::jsonb) INTO v_banners
          FROM jsonb_array_elements(v_banners) WITH ORDINALITY AS b(e, pos);
        RETURN jsonb_build_object('ok', true, 'empty', v_shown = 0, 'banners', v_banners);
    END IF;

    RETURN jsonb_build_object(
        'ok', true,
        'gap_note', core.fn_ui_tpl('finance.app.gap'),
        'title', core.fn_ui_tpl('finance.app.accounts.title'),
        'hero', NULL,
        'banners', '[]'::jsonb,
        'footer', finance.fn_app_fx_footer(v_curs),
        'symbol_choices', CASE WHEN v_tap THEN to_jsonb(finance.fn_account_emoji_choices()) END,
        'sections', CASE WHEN jsonb_array_length(v_secs) = 0
                         THEN jsonb_build_array(jsonb_build_object(
                                  'title', core.fn_ui_tpl('finance.app.accounts.section_none'),
                                  'empty', core.fn_ui_tpl('finance.app.accounts.empty'), 'items', '[]'::jsonb))
                         ELSE (SELECT jsonb_agg(c->'section' ORDER BY (c->>'rank')::int, (c->>'own')::boolean, c->>'name') FROM jsonb_array_elements(v_secs) c) END);
END;
$$;

REVOKE ALL ON FUNCTION finance.fn_app_screen_accounts(jsonb) FROM public;
-- EXECUTE an finance_rw: core.fn_provision_package_roles (Bulk); finance_ro/core_ro bekommen ihn nicht (DEFINER).
