-- ============================================================
-- fn_advisor_review (READ, STABLE) -- paket-besessener Review/Drift-Rechner der Core-Advisor-Engine
--   Vom generischen Core-Wrapper core.fn_advisor_review_evaluate(domain) ueber die Registry
--   core.advisors generisch dispatcht (domain='finance' -> diese fn). Rechnet die finance-spezifische
--   Soll-Ist-Drift + Staleness (alerts[], gelatcht vom Core-Wrapper) und den unbedingten Quartals-
--   Voll-Digest (digest) aus den finance-Views + den publizierten Core-DEFINER-Fenstern.
--   Eingabe: uniforme 3-arg-Signatur aller review-fns (domain, person_id, observations); finance ist Haushalt und
--   ignoriert alle drei (keine scope-konditionale Aritaet).
--
--   Buchwert-immune Metriken: Sparziel-Pace, Notreserve, Plan-Staleness.
--   Zwei Staleness-Nudges: tax_year_staleness (Plan im Vorjahr bestaetigt -> neues Steuerjahr; Bool-Toggle
--     advisor.tax_year_nudge default-on) + risk_profile_staleness (risk_profile.as_of aelter als
--     advisor.risk_profile_stale_days, default 365). Beide gelatcht ueber den Core-Wrapper.
--   Marktwert-Metriken via finance.networth_by_asset_class + finance.market_prices:
--     - per-Block-Allokations-Drift (nur handelbar: Depot-Positionen + Cash netto; Immobilie/Vorsorge/p2p
--       nie im Drift -> non_rebalanceable_targets), Soll = target_allocation.blocks[] gejoint auf den
--       stabilen Block-`key` (== depot_holdings.asset_class);
--     - Zielportfolio-Drift (FIRE-Topf nach goal.target_portfolio_basis, s. u., ohne Kind-Werte, vs. unterer Wert von goal.target_portfolio_eur);
--     - Pflicht-Advisory-Sektionen unmapped/null_tag/null_price + price_as_of/Stale (advisor.price_stale_days).
--   FIRE-Topf-Semantik: goal.target_portfolio_basis steuert den Zielportfolio-Topf —
--     'investment' (Default) = Depot+Cash+Festgeld+P2P, ohne Hypothek/Haus/Rente; 'net_worth'
--     = zusaetzlich Immobilien + alle Kredite (symmetrisch); ELSE-Fail-Safe = investment. Festgeld ist
--     eine eigene nicht-handelbare Klasse (im Topf, raus aus dem Rebalancing-Drift; Plan-Block dafuer ->
--     non_rebalanceable_targets). P2P zaehlt zum Nennwert (imprecise-Hinweis im Digest).
--   Cashflow-/Liquiditaets-Fluss-Checks (kein Plan-Fakt noetig), beide aus finance.monthly_cashflow_summary
--     (Konsum/Tilgung/Sparen getrennt): cashflow_coverage = hart monthly_free<0 (Pflichtausgaben =
--     Konsum + Kreditrate uebersteigen die Einnahmen) + sanfter Puffer advisor.cashflow_buffer_pct/_nudge;
--     savings_squeeze = monthly_free>=0 aber Sparen>0 und monthly_account_change<0 (Sparraten leeren das Girokonto trotz Uebertraegen
--     aus Geldanlagen, v_inflow; advisor.savings_squeeze_nudge). Guard monthly_income>0. has_fx_gap -> Zusatzsatz "unvollstaendig".
--     „frei“ und Kontoveraenderung rechnen den Alltag ein (fn_household_everyday_month), Basis-Satz je Meldung.
--   Notreserve-Alert emergency_reserve aus finance.fn_emergency_reserve_status; finance.fn_liquidity_snapshot liefert nur
--     earmarked_eur (Sparziel-Ruecklagen, von der Cash-Klasse abgezogen). Zielmix-Drift normiert die Soll-Anteile der
--     handelbaren Bloecke auf deren Summe; der Ist-Nenner sind nur handelbare Klassen mit Plan-Block (Cash als
--     freies Cash). net_worth-Basis zaehlt die Immobilie (symmetrisch mit ihrem Kredit). Sparziel ohne Topf ->
--     savings_goal_unmeasurable statt savings_pace.
--   Kurs-Luecke: Ziel mit has_fx_gap und Rueckstand -> kein savings_pace (fn_savings_goal_pace 'unknown');
--     data_quality nennt die aktiven Konten mit einer Waehrung ohne Kurs (dq_null_rate {account} | dq_null_rate_many
--     {accounts}, Wahl nach Anzahl in der DB); Digest digest_goal_line_fx_gap und goal_reached_fx_gap sagen „mindestens“.
--   Monats-Check: account_coverage:<konto> = Deckungs-Vorschau (finance.fn_account_outlook) unterschreitet
--     den Puffer finance.coverage_buffer_eur, nur Konten mit Kontoauszug; recurring_missing:<ketten-kopf> = die
--     juengsten zwei Termine einer laufenden Dauerauftrags-Kette hat ein Kontoauszug als fehlend festgestellt; lief ein
--     selbst einzurichtender Auftrag (fn_bank_setup_kind) nie, lautet der Satz recurring_never_started_<art>[_generic].
--     Auszug aelter als finance.statement_stale_days (Default 45) -> statt account_coverage statement_stale:<konto>
--     (Staleness, die Vorschau waere nur noch der aufgelaufene Alltag).
--   Wechselkurs-Alter: fx_rate_stale:<waehrung> = juengster EUR-Kurs einer aktiven Fremdwaehrung aelter als
--     finance.fx_stale_days (Default 7; ohne jeden Kurs meldet data_quality); Hand-Kurs: manual_rate_stale_days mit eigenem
--     Satz (fn_advisor_fx_alerts).
--   Spar-Deckung: savings_funding:<konto> = Deckungs-Konto laut fn_account_funding im Zustand alert
--     (fn_advisor_funding_alerts). Plan-Luecken: plan_gaps = offene Abschnitte oder fehlende Kennzahlen am
--     veroeffentlichten Plan (fn_advisor_plan_gap_alerts, ein Latch je Luecke).
--   Umschichtung mit Enddatum: standing_order_ending:<ketten-kopf> = ein freistehender Uebertrag, der ein
--     Sparplan-Verrechnungskonto oder Ziel-Geld-Konto speist, ueberweist in <= 42 Tagen zum letzten Mal (latch = Termin).
--   Instandhaltungsruecklage (aus finance.maintenance_reserve_status): maintenance_reserve_low:<immobilie>
--     = eingestellte Rate (Kopf der Kette) einer aktiven Immobilie unter der Empfehlung nach II. BV (latch_keys
--     Stufe:Satz -> Stufen-/Satzwechsel meldet erneut; ohne Kurs NULL -> keine Meldung);
--     maintenance_reserve_missing:<immobilie> = aktive Immobilie ohne aktive Ruecklage (einmal). Digest: Ruecklage als
--     digest_maintenance_line (Stand + Rate) statt Prozent-Zeile; savings_pace/goal_reached entfallen (kein Ziel).
--   Ruecklagen-Deckung: reserve_coverage = Konten, deren Saldo die getaggte Ziel-Reserve nicht deckt (account_reserve_status);
--     reserve_coverage_depot (metric_key depot_reserve_coverage:<konto>) = Depot-Marktwert unter der Reserve, nur wenn ein
--     Ziel darauf nicht on-pace ist und keine Kursdelle vorliegt (fn_depot_cover_state 'dip').
--   Umschicht-Hilfe vor dem Zieldatum: savings_goal_derisk:<ziel> aus finance.fn_savings_goal_derisk_status (breach, nicht
--     accepted; latch_keys = Restjahr). Sparziel erreicht: savings_goal_reached:<name> (ohne Notreserve).
--
--   Partial-tolerant: jeder Soll-Block optional; fehlt der Plan/das Fakt, entfaellt die Metrik still
--   (kein Crash, leeres alerts moeglich). Robust bei leeren Live-Daten.
--
--   Rollen-Pfad: aufgerufen vom Core-Wrapper unter der Host-Rolle -> erreicht finance.*-Views
--   direkt; agent.* nur ueber die publizierten Fenster core.fn_advisor_read_plan / fn_monitor_trigger_
--   summary (eine finance-schema-fn liest agent.* nicht direkt). STABLE/INVOKER.
--
--   Generik-Vertrag (Textkatalog): jeder alert traegt 'msg' = [tpl…] (Saetze, mit Leerzeichen verbunden;
--   null-Elemente = entfallene Teilsaetze), der digest 'lines' = [tpl | [tpl…] | null(Leerzeile)…]; tpl =
--   {kind:'tpl', value:<finance.advisor.*-Key>, params:{typisierte Rohwerte}} (core.fn_ui_tpl/fn_ui_money/fn_ui_num/
--   fn_ui_date). Die generischen Core-Crons kennen keine finance-Felder: sie rendern die Struktur in der Sprache
--   des Empfaengers (Zahlen per Intl), das LLM formuliert um. 'label' ist englisch-technisch (keine Anzeige).
--
--   told_keys (Quelle finance:told_owner): cashflow_coverage, savings_squeeze, reserve_coverage (je Konto mit latch_keys),
--   savings_goal_reached (je Ziel-ID) schweigen, wenn der Owner die Lage schon beim Eintragen gehoert hat.
--
--   acceptable:true (maintenance_reserve_missing/_low, savings_goal_unmeasurable): darf bewusst so bleiben (core.fn_plan_sync accepted);
--   accept_via:'bookkeeper' (savings_goal_derisk): Ausnahme nur ueber finance.savings_goal_risk_decisions.
--   Rueckgabe jsonb: { alerts:[{metric_key,kind,value,target,drift,label,msg,priority,acceptable?,accept_via?,own_message?,told_keys?,latch_keys?}],
--     digest:{…Rohwerte, lines}, net_worth_by_class:[…], rebalanceable_drift:[…], non_rebalanceable_targets:[…],
--     advisories:{unmapped:[…], null_tag:[…], null_price:[…], null_rate:[…], price_as_of, price_stale} }
--   Tests: tests/db/finance/test_fn_advisor_review.sql
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_advisor_review(p_domain text, p_person_id text DEFAULT NULL, p_observations jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_facts        jsonb;
    v_es           jsonb;     -- finance.fn_emergency_reserve_status() (Notreserve)
    v_goal         jsonb;
    v_alloc        jsonb;
    v_alerts       jsonb := '[]'::jsonb;
    v_digest       jsonb;
    v_stale_days   numeric;
    v_drift_tol    numeric;
    v_stmt_stale   numeric;   -- finance.statement_stale_days: ab diesem Auszug-Alter keine Deckungs-Warnung
    v_last_conf    text;
    v_stale_age    numeric;
    r              record;
    v_trade_total  numeric;
    v_nwbc         jsonb := '[]'::jsonb;
    v_reb          jsonb := '[]'::jsonb;
    v_non_reb      jsonb := '[]'::jsonb;
    v_unmapped     jsonb := '[]'::jsonb;
    v_null_tag     jsonb := '[]'::jsonb;
    v_null_price   jsonb := '[]'::jsonb;
    v_null_rate    jsonb := '[]'::jsonb;   -- in Nutzung befindliche Fremdwaehrungen ohne FX-Kurs
    v_null_tag_cnt int := 0;
    v_null_price_cnt int := 0;
    v_null_rate_codes text[] := '{}';   -- dieselben Codes als Array (Abgleich je Konto)
    v_null_rate_accts text[] := '{}';   -- Konten/Depots, die einen Betrag in einer Waehrung ohne Kurs tragen
    v_null_rate_latch jsonb := '[]'::jsonb;   -- je solches Konto ein Latch (neues Konto ohne Kurs meldet erneut)
    v_price_asof   date;
    v_price_stale  boolean := false;
    v_blk          jsonb;
    v_bkey         text;
    v_btgt         numeric;
    v_cls_val      numeric;
    v_act_pct      numeric;
    v_drift        numeric;
    v_lo           numeric;
    v_hi           numeric;
    v_breach       boolean;
    v_tp_target    numeric;
    v_portfolio    numeric;
    v_dq_msg       jsonb;     -- Daten-Hinweis (Alert + Digest-Zeile), NULL = keine Luecke
    v_lines        jsonb;     -- Digest-Zeilen-Struktur
    -- Reserve-Coverage (Engpass)
    v_rc_cnt       int := 0;
    v_rc_eur       numeric;
    v_rc_txt       text;
    v_rc_latch     jsonb;
    v_rc_told      jsonb;
    v_dq_price     jsonb;     -- Kurs-Luecken-Saetze, nur im Digest
    v_told_cf      jsonb := '[{"source":"finance:told_owner","key":"cashflow_coverage"}]'::jsonb;
    -- Reserve-Aufschluesselung Cash/Depot je Konto (Digest)
    v_reserve_bd   jsonb;
    v_snap         jsonb;     -- finance.fn_liquidity_snapshot(): freies Cash + Pflicht-Basis (eine Adresse)
    v_cf           record;    -- finance.monthly_cashflow_summary (Konsum/Tilgung/Sparen getrennt)
    v_ev           record;    -- finance.fn_household_everyday_month(): Alltag je Monat
    v_free         numeric;   -- frei nach Alltag = monthly_free + Alltag
    v_reserved     numeric;   v_chg numeric;   -- Kontoveraenderung nach Alltag = monthly_account_change + Alltag
    v_basis_tpl    jsonb;     -- Satz, womit gerechnet wurde (fest + Alltag), NULL ohne Alltag
    v_inflow text; v_basis_more jsonb;     -- Satz, dass der Alltag ganz oder fuer einen Teil der Konten fehlt
    v_months       int := core.fn_config_require('finance', 'finance', 'everyday_window_months')::int;  -- volles Fenster der Schaetzung in Monaten
    v_cls          jsonb := '{}'::jsonb;   -- handelbare Klasse -> Wert (ohne Kind; cash = freies Cash)
    v_gap_cls      text[]; v_cls_gap boolean;   -- Klassen mit Wert ohne Wechselkurs; eine davon im Plan
    v_tgt_trade_sum numeric;  -- Summe der Soll-Anteile handelbarer Bloecke (Normierungs-Basis)
    v_btgt_raw     numeric;
    v_outside      numeric;   -- handelbarer Wert ohne Plan-Block (nicht im Drift-Nenner)
    v_re_missing   boolean := false;   -- Immobilie mit Kredit, aber ohne Wert (net_worth unvollstaendig)
    v_nw_fx_gap    boolean := false;   -- ein Wert der Zielportfolio-Basis ohne Wechselkurs (Summe unvollstaendig)
    v_never        jsonb;     -- (2d) Bank-Notiz fuer einen nie gelaufenen eigenen Auftrag, sonst NULL
    v_free_after   numeric;   -- (2e) freies Geld der Quelle am tiefsten Punkt nach dem letzten Termin
BEGIN
    -- Soll: financial_planning-Fakten-Sidecar (fehlt -> v_facts NULL -> Plan-Metriken entfallen still)
    SELECT c.metadata->'facts' INTO v_facts
    FROM agent.core_contexts c
    WHERE c.name = 'financial_planning';
    v_goal  := finance.fn_plan_goal_resolved(v_facts->'goal');   -- abgeleiteter dritter Zielwert (z. B. Zielportfolio)
    v_alloc := v_facts->'target_allocation';

    -- Tunbare Schwellen aus core.config ueber den Pflicht-Getter core.fn_config_require
    -- (paket-rollen-sicher, kein Ersatzwert im Code). Advisor-Config wohnt im Paket 'core'.
    v_stale_days       := core.fn_config_require('core', 'advisor', 'plan_stale_days')::numeric;
    -- Allokations-Toleranz: aus dem Plan (target_allocation.rebalance_drift_pp), Default 5pp.
    v_drift_tol := COALESCE(NULLIF(v_alloc->>'rebalance_drift_pp','')::numeric, 5);
    -- eine Lese-Adresse fuer freies Cash/Pflicht-Basis und fuer den Monats-Cashflow
    v_snap := finance.fn_liquidity_snapshot();
    v_reserved := (v_snap->>'earmarked_eur')::numeric + (v_snap->>'emergency_eur')::numeric;   -- Sparziele + gedeckte Notreserve
    SELECT * INTO v_cf FROM finance.monthly_cashflow_summary;
    -- „frei“ und Kontoveraenderung rechnen den Alltag ein (die
    -- regelmaessigen Zahlungen kennen Einkauf/Karte nicht); der Basis-Satz nennt, womit gerechnet wurde.
    SELECT * INTO v_ev FROM finance.fn_household_everyday_month();
    v_free := v_cf.monthly_free + v_ev.monthly_everyday;
    v_chg  := v_cf.monthly_account_change + v_ev.monthly_everyday;
    v_inflow := CASE WHEN v_cf.monthly_from_investments > 0 THEN '_inflow' ELSE '' END;   -- Text-Variante, die den Zufluss in der Rechnung nennt
    v_basis_tpl := CASE WHEN v_ev.accounts > 0
        THEN core.fn_ui_tpl(CASE WHEN v_ev.fixed_accounts = v_ev.accounts THEN 'finance.advisor.cashflow_basis_everyday_fixed'
                                 WHEN v_ev.fixed_accounts > 0 THEN 'finance.advisor.cashflow_basis_everyday_mixed'
                                 WHEN v_ev.provisional THEN 'finance.advisor.cashflow_basis_everyday_provisional'
                                 ELSE 'finance.advisor.cashflow_basis_everyday' END, jsonb_build_object(
                 'fixed', core.fn_ui_money(abs(v_cf.monthly_obligations)), 'everyday', core.fn_ui_money(abs(v_ev.monthly_everyday)),
                 'months', core.fn_ui_num(v_months))) END;
    v_basis_more := CASE WHEN v_ev.collecting_accounts > 0 THEN core.fn_ui_tpl(CASE WHEN v_ev.accounts > 0 THEN 'finance.advisor.cashflow_basis_collecting_part' ELSE 'finance.advisor.cashflow_basis_collecting' END)
                         WHEN v_ev.accounts = 0 THEN core.fn_ui_tpl('finance.advisor.cashflow_basis_no_everyday') END;

    -- ---------- (1) Sparziel-Pace-Drift (buchwert-immun; Fakten aus der View) ----------
    -- expected/pace/projected/catchup rechnet finance.savings_goal_progress (ein Fakt, eine Adresse);
    -- hier nur die Meldung. pace_drift_pp IS NOT NULL == messbares Ziel mit Messlatte (Ratenplan oder Zieldatum nach created_at).
    -- "hinter Plan" (Toleranz core/advisor/drift_pace_pp) entscheidet finance.fn_savings_goal_pace — dieselbe Regel wie die
    -- Ampel der Mini-App.
    -- 'unknown' (Kurs-Luecke) meldet hier nie: der Rueckstand ist nicht beurteilbar, die Luecke selbst
    -- meldet der Daten-Hinweis (data_quality, dq_null_rate nennt das Konto) — einmal, gelatcht.
    FOR r IN
        SELECT p.name,
               COALESCE(p.progress_percent, 0)                      AS prog,
               p.expected_percent                                   AS exp,
               p.pace_drift_pp                                      AS drift,
               p.projected_completion_date                          AS projected,
               p.required_catchup_rate                              AS catchup,
               finance.fn_savings_goal_pace(p.id)                   AS pace
        FROM finance.savings_goal_progress p
        WHERE p.status = 'active' AND p.pace_drift_pp IS NOT NULL
    LOOP
        IF r.pace = 'behind' THEN
            v_alerts := v_alerts || jsonb_build_object(
                'metric_key', 'savings_goal:' || r.name,
                'kind',       'savings_pace',
                'label',      r.name,
                'value',      r.prog,
                'target',     round(r.exp, 2),
                'drift',      r.drift,
                'msg',        jsonb_build_array(
                                  core.fn_ui_tpl('finance.advisor.savings_pace', jsonb_build_object(
                                      'name', r.name, 'drift', core.fn_ui_num(r.drift, 1),
                                      'progress', core.fn_ui_num(r.prog), 'expected', core.fn_ui_num(r.exp))),
                                  CASE WHEN r.catchup IS NOT NULL
                                       THEN core.fn_ui_tpl('finance.advisor.savings_pace_catchup',
                                                jsonb_build_object('rate', core.fn_ui_money(r.catchup))) END,
                                  CASE WHEN r.projected IS NOT NULL
                                       THEN core.fn_ui_tpl('finance.advisor.savings_pace_projected',
                                                jsonb_build_object('date', core.fn_ui_date(r.projected))) END,
                                  -- woran „hinter Plan“ gemessen wird (gleichmaessig seit Anlage + Toleranz)
                                  core.fn_ui_tpl('finance.advisor.savings_pace_basis', jsonb_build_object('tolerance',
                                      core.fn_ui_num(core.fn_config_require('core', 'advisor', 'drift_pace_pp')::numeric)))));
        END IF;
    END LOOP;

    -- ---------- Sparziel nicht messbar (laufende Rate ohne Topf) ----------
    -- Die Rate geht als nackte Abbuchung unverfolgt vom Konto ab -> savings_goal_progress liefert dann keine Pace
    -- (pace_drift_pp NULL, der Pace-Alert oben entfaellt). Statt Dauer-"hinter Plan" ein gelatchter Hinweis mit dem
    -- Hebel: Sparkonto zuordnen (tool_set_savings_goal mit Reserve-Konto).
    FOR r IN
        SELECT p.name FROM finance.savings_goal_progress p
        WHERE p.status = 'active' AND NOT p.progress_measurable
    LOOP
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'savings_goal_unmeasurable:' || r.name,
            'kind',       'savings_goal_unmeasurable',
            'label',      r.name,
            'msg',        jsonb_build_array(core.fn_ui_tpl('finance.advisor.savings_goal_unmeasurable',
                              jsonb_build_object('name', r.name))));
    END LOOP;

    -- ---------- Uebererfuellt-Zweig (erreicht/uebertroffen, orthogonal zum Pace-Alert) ----------
    -- erreicht != ausgegeben: ein voll gefuelltes Ziel meldet sich aktiv, ohne Auto-Abschluss
    -- und ohne Auto-Freigabe — der Betrag bleibt reserviert, bis der Owner ihn verwendet. Feuert nur bei
    -- current_amount >= target (nicht bei "hinter Plan"; das ist der Pace-Alert oben). Nicht bei einem Ziel, das allein
    -- durch Hand-Zuordnung gedeckt ist (earmarked_amount >= current_amount): die Karte der Zuordnung/Anlage hat die
    -- Deckung schon gemeldet, ein Morgen-Alert waere Rauschen.
    -- Kurs-Luecke: der Stand ist eine Untergrenze -> „mindestens“ und die Konten ohne Kurs nennen
    -- (goal_reached_fx_gap); „uebertroffen“ vs. „genau erreicht“ ist dann nicht entscheidbar.
    FOR r IN
        SELECT p.id, p.name,
               COALESCE(p.current_amount, 0) AS saved,
               p.target_amount               AS target,
               p.has_fx_gap,
               (SELECT string_agg(DISTINCT finance.fn_account_label(a.emoji, a.account_type, a.name), ', ' ORDER BY finance.fn_account_label(a.emoji, a.account_type, a.name))
                  FROM finance.savings_goal_account_share s
                  JOIN finance.accounts a ON a.id = s.account_id
                 WHERE s.goal_id = p.id AND s.has_fx_gap) AS gap_accounts
        FROM finance.savings_goal_progress p
        WHERE p.status = 'active' AND p.target_amount > 0 AND COALESCE(p.current_amount, 0) >= p.target_amount
          AND COALESCE(p.current_amount, 0) > COALESCE(p.earmarked_amount, 0)
          -- die Notreserve ist kein Ziel, das man erreicht und ausgibt (eigener Check oben)
          AND NOT EXISTS (SELECT 1 FROM finance.savings_goals g WHERE g.id = p.id AND g.kind = 'emergency_reserve')
    LOOP
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'savings_goal_reached:' || r.name,
            'kind',       'savings_goal_reached',
            'label',      r.name,
            'value',      round(r.saved, 2),
            'target',     round(r.target, 2),
            'told_keys',  jsonb_build_array(jsonb_build_object('source', 'finance:told_owner', 'key', 'savings_goal_reached:' || r.id)),
            'msg',        jsonb_build_array(CASE WHEN r.has_fx_gap AND r.gap_accounts IS NOT NULL
                              THEN core.fn_ui_tpl('finance.advisor.goal_reached_fx_gap',
                                       jsonb_build_object('name', r.name, 'saved', core.fn_ui_money(r.saved),
                                                          'target', core.fn_ui_money(r.target), 'accounts', r.gap_accounts))
                              ELSE core.fn_ui_tpl(
                                       CASE WHEN r.saved > r.target THEN 'finance.advisor.goal_exceeded'
                                            ELSE 'finance.advisor.goal_reached' END,
                                       jsonb_build_object('name', r.name, 'saved', core.fn_ui_money(r.saved),
                                                          'target', core.fn_ui_money(r.target))) END));
    END LOOP;

    -- ---------- (2) Notreserve (Ruecklage kind emergency_reserve) ----------
    -- Ziel, Basis und Deckung rechnet allein finance.fn_emergency_reserve_status (Ziel = fester Betrag oder Monate x
    -- Monatsausgaben inkl. Alltag; Deckung = zugeordnetes Geld auf Geld-Konten, nach den anderen Zielen).
    -- Keine Notreserve angelegt -> kein Alert (die Plan-Luecke meldet fn_plan_gaps).
    v_es := finance.fn_emergency_reserve_status();
    IF (v_es->>'exists')::boolean AND v_es->>'state' = 'warn' THEN
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'emergency_reserve',
            'kind',       'emergency_reserve',
            'label',      'emergency_reserve',
            'value',      (v_es->>'covered_eur')::numeric,
            'target',     (v_es->>'target_eur')::numeric,
            'drift',      (v_es->>'gap_eur')::numeric,
            'msg',        jsonb_build_array(core.fn_ui_tpl('finance.advisor.emergency_reserve', jsonb_build_object(
                              'cash', core.fn_ui_money((v_es->>'covered_eur')::numeric),
                              'target', core.fn_ui_money((v_es->>'target_eur')::numeric),
                              'gap', core.fn_ui_money((v_es->>'gap_eur')::numeric))),
                          CASE WHEN v_es->>'target_kind' = 'months' THEN core.fn_ui_tpl('finance.advisor.emergency_reserve_basis',
                              jsonb_build_object('months', core.fn_ui_num((v_es->>'months')::numeric, 1),
                                                 'monthly', core.fn_ui_money((v_es->'basis'->>'monthly_eur')::numeric))) END,
                          CASE WHEN v_es->>'target_kind' = 'months' AND (v_es->'basis'->>'everyday_missing')::boolean THEN core.fn_ui_tpl('finance.note.emergency_everyday_missing') END));
    END IF;

    -- ---------- Reserve-Coverage (Engpass-Beratung) ----------
    -- Konten, deren live-Saldo die fuer aktive Sparziele getaggte Reserve nicht mehr deckt (account_reserve_status.
    -- breach). Orthogonal zum emergency_reserve-Alert oben (aggregiertes Cash vs. Plan-Ziel) — hier per-Konto
    -- Saldo vs. getaggte Ziel-Reserve; bei einem als Sparziel modellierten Notgroschen koennen beide dieselben
    -- Euro betreffen (Single-User: akzeptierte niedrige Frequenz, zwei Linsen). Geschichtet: der Waechter meldet
    -- in Echtzeit beim Buchen (Finance-Agent, reserve_breach-Fold); dies ist die periodische Bestandsaufnahme im
    -- Advisor-Review. Gelatcht ueber den Core-Wrapper (stabiler metric_key 'reserve_coverage').
    -- Feuert auf den Breach-Count (nicht die EUR-Summe): ein fehlender FX-Kurs (fn_to_eur NULL) darf den Alert
    -- nicht unterdruecken -> die EUR-Zahl ist best-effort (COALESCE), der Count ist das Gate.
    SELECT count(*)::int,
           COALESCE(sum(finance.fn_to_eur(s.shortfall, s.currency)), 0),
           string_agg(s.account_label, ', ' ORDER BY s.account_name),
           COALESCE(jsonb_agg(s.account_id::text ORDER BY s.account_id), '[]'::jsonb),
           COALESCE(jsonb_agg(jsonb_build_object('source', 'finance:told_owner', 'key', 'reserve_breach:' || s.account_id,
                                                 'latch_key', s.account_id::text) ORDER BY s.account_id), '[]'::jsonb)
    INTO v_rc_cnt, v_rc_eur, v_rc_txt, v_rc_latch, v_rc_told
    FROM finance.account_reserve_status s WHERE s.breach;
    IF v_rc_cnt > 0 THEN
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'reserve_coverage',
            'kind',       'reserve_coverage',
            'label',      'reserve_coverage',
            'value',      round(v_rc_eur, 2),
            'latch_keys', v_rc_latch,
            'told_keys',  v_rc_told,
            'msg',        jsonb_build_array(
                              core.fn_ui_tpl('finance.advisor.reserve_coverage', jsonb_build_object('accounts', v_rc_txt)),
                              CASE WHEN v_rc_eur > 0
                                   THEN core.fn_ui_tpl('finance.advisor.reserve_coverage_gap',
                                            jsonb_build_object('gap', core.fn_ui_money(v_rc_eur))) END,
                              core.fn_ui_tpl('finance.advisor.reserve_coverage_levers')));
    END IF;

    -- ---------- Depot-Deckungs-Dialog mit pace-bewusster Smart-Unterdrueckung ----------
    -- Je breached Depot (depot_reserve_status: Marktwert < Σ Reserve-Journal aktiver Ziele) pruefen wir die
    -- Ziele, die dagegen reserviert haben. Der deterministische Waechter (fn_reserve_breach) bleibt dumm; die
    -- pace-bewusste Unterdrueckung lebt hier (cron-vs-trigger-Gesetz). Alarmiere nur, wenn mindestens ein Ziel
    -- auf dem Depot nicht on-pace ist — d. h. die laufende (konfigurierte) Sparrate schliesst die Luecke nicht
    -- rechtzeitig: on_pace := required_catchup_rate <= laufende Rate oder projected_completion_date <= target_date
    -- (oder bereits gedeckt, catchup NULL). "laufende Rate" = Σ abs(monthly_equivalent) der aktiven Funder
    -- (Cash-rp + verknuepfte Sparplaene) — bewusst die konfigurierte Vorwaerts-Rate, nicht observed_monthly_rate
    -- (sonst waeren beide Disjunkte identisch). Ist ein Ziel on-pace, ist die Markt-Delle ein Transient -> still.
    FOR r IN
        WITH per_goal AS (
            SELECT d.account_id, d.account_name, d.account_label, d.market_value, d.reserved, d.shortfall,
                   g.name AS goal_name, g.required_catchup_rate AS catchup, g.progress_measurable AS measurable,
                   g.projected_completion_date AS projected, g.target_date AS target_date,
                   -- die heute laufenden Glieder der Ketten (Ziel-Rate + Sparplaene) — eine in die
                   -- Zukunft datierte neue Rate (Kopf) zaehlt erst ab ihrem valid_from.
                   (SELECT COALESCE(sum(abs(rp.monthly_equivalent)), 0)
                    FROM finance.recurring_payments rp
                    WHERE rp.status = 'active'
                      AND rp.valid_from <= current_date
                      AND (rp.valid_to IS NULL OR rp.valid_to > current_date)
                      AND (rp.id IN (SELECT finance.fn_recurring_lineage(g.recurring_payment_id))
                           OR rp.id IN (SELECT finance.fn_recurring_lineage(sp.recurring_payment_id)
                                        FROM finance.savings_plans sp
                                        WHERE sp.savings_goal_id = g.id AND sp.status = 'active'))) AS run_rate,
                   -- FX-Caveat auch bei Fremd-Quote-Waehrung (EUR-gefuehrte Position, US-Listing in USD) —
                   -- nicht nur bei fremder Holding-Waehrung. Der globale null_rate-Advisory meldet zusaetzlich, welche
                   -- Waehrung gar keinen Kurs hat (Deckung dann unvollstaendig statt still 0).
                   EXISTS (SELECT 1 FROM finance.depot_holdings h
                           WHERE h.account_id = d.account_id AND h.shares > 0
                             AND (h.currency <> 'EUR' OR (h.quote_currency IS NOT NULL AND h.quote_currency <> 'EUR'))) AS fx_flag
            FROM finance.depot_reserve_status d
            -- DISTINCT (Ziel, Depot): das Journal ist append-only (k Zeilen je Paar) -> einmal je Ziel/Depot
            -- joinen, sonst liefe die run_rate-Subquery k-fach (Aggregat-Ergebnis bliebe gleich, nur teurer).
            JOIN (SELECT DISTINCT savings_goal_id, account_id FROM finance.savings_goal_reserve_entries) e
                 ON e.account_id = d.account_id
            JOIN finance.savings_goal_progress g ON g.id = e.savings_goal_id
            WHERE d.breach AND g.status = 'active'
              -- eine Kursdelle unter finance.depot_cover_warn_pct ist keine Luecke -- dieselbe
              -- Regel wie die App (finance.fn_depot_cover_state); nicht ermittelbar meldet sich weiter (fail-loud)
              AND finance.fn_depot_cover_state(d.account_id)->>'state' <> 'dip'
        ),
        marked AS (
            -- ein nicht messbares Ziel (laufende Rate ohne Topf -> catchup/projected NULL) gilt nie als
            -- on-pace -> die Depot-Unterdeckung meldet sich (fail-loud statt still unterdrueckt).
            SELECT *, (measurable AND (catchup IS NULL OR catchup <= run_rate
                    OR (projected IS NOT NULL AND projected <= target_date))) AS on_pace
            FROM per_goal
        )
        SELECT account_id, account_name, account_label,
               max(market_value) AS market_value, max(reserved) AS reserved, max(shortfall) AS shortfall,
               string_agg(DISTINCT goal_name, ', ' ORDER BY goal_name) FILTER (WHERE NOT on_pace) AS behind_goals,
               bool_or(fx_flag) AS has_fx
        FROM marked
        GROUP BY account_id, account_name, account_label
        HAVING bool_or(NOT on_pace)
    LOOP
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'depot_reserve_coverage:' || r.account_id,
            'kind',       'reserve_coverage_depot',
            'label',      'reserve_coverage_depot',
            'value',      round(COALESCE(r.market_value, 0), 2),
            'target',     round(r.reserved, 2),
            'drift',      round(r.shortfall, 2),
            'msg',        jsonb_build_array(
                              core.fn_ui_tpl('finance.advisor.depot_reserve', jsonb_build_object(
                                  'goals', r.behind_goals, 'account', r.account_label,
                                  'reserved', core.fn_ui_money(r.reserved),
                                  'market', core.fn_ui_money(COALESCE(r.market_value, 0)),
                                  'gap', core.fn_ui_money(r.shortfall))),
                              CASE WHEN finance.fn_depot_cover_state(r.account_id)->>'state' = 'unknown' THEN core.fn_ui_tpl('finance.advisor.depot_reserve_fx_missing')
                                   WHEN r.has_fx        THEN core.fn_ui_tpl('finance.advisor.depot_reserve_fx_note') END));
    END LOOP;

    -- ---------- (2b') Umschicht-Hilfe vor dem Zieldatum (Glide Path) ----------
    -- Je aktivem Ziel, das im Fenster (60 Monate) mehr Depot-Geld traegt als der Pfad erlaubt (+ Toleranz):
    -- Vorschlagsbetrag (drift = Ueberschuss) zum Umschichten aufs Konto, bei aktivem Sparplan zusaetzlich "pausieren oder
    -- umleiten" (sonst kauft er weiter ins Depot), dazu der Steuer-Hinweis. Die Rechnung lebt allein in
    -- finance.fn_savings_goal_derisk_status (das LLM rechnet nicht). latch_keys = Restjahr: der Edge-Latch meldet
    -- einmal je verbleibendem Jahr erneut, solange ein Ueberschuss besteht (der Vorschlag bleibt aktuell); im Zielmonat
    -- bleibt es y1 (GREATEST: sonst meldete y0 im letzten Jahr ein zweites Mal).
    -- Bewusste Ausnahme: eine gueltige Entscheidung (accepted) schweigt; nach ihrem Ablauf (12 Monate vor
    -- dem Termin) meldet sich die Erinnerung genau einmal mit dem Text "du wolltest es bewusst so". Texte:
    -- Kopf + zwei Zahlen-Zeilen, Schluss-Satz; "Mein Rat" abgerundet, ganze Euro erst im Renderer (p_whole).
    FOR r IN
        SELECT * FROM finance.fn_savings_goal_derisk_status() s WHERE s.breach AND NOT s.accepted
    LOOP
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'savings_goal_derisk:' || r.goal_id,
            'kind',       'savings_goal_derisk',
            'label',      r.name,
            'value',      r.depot_share_eur,
            'target',     r.allowed_depot_eur,
            'drift',      r.excess_eur,
            'latch_keys', jsonb_build_array('y' || GREATEST(ceil(r.months_left / 12.0)::int, 1)),
            'msg',        jsonb_build_array(
                              core.fn_ui_tpl(CASE WHEN r.acceptance_expired THEN 'finance.advisor.goal_derisk_expired'
                                                  ELSE 'finance.advisor.goal_derisk' END, jsonb_build_object(
                                  'name', r.name, 'month', core.fn_ui_month(r.target_date, true),
                                  'months', core.fn_ui_num(r.months_left),
                                  'depot', core.fn_ui_money(r.depot_share_eur, 'EUR', false, true),
                                  'allowed', core.fn_ui_money(floor(r.allowed_depot_eur), 'EUR', false, true),
                                  'excess', core.fn_ui_money(r.excess_eur, 'EUR', false, true))),
                              CASE WHEN r.active_plan THEN core.fn_ui_tpl('finance.advisor.goal_derisk_plan') END,
                              core.fn_ui_tpl(CASE WHEN r.acceptance_expired THEN 'finance.advisor.goal_derisk_final'
                                                  ELSE 'finance.advisor.goal_derisk_keep' END)));
    END LOOP;

    -- ---------- (2c) Monats-Check: Konto-Deckung bis zum naechsten Geldeingang ----------
    -- Nur Konten aus finance.fn_coverage_accounts (cash, aktiv, >= 1 Kontoauszug; ohne Auszug fehlt die Alltags-
    -- Schaetzung -> keine Warnung auf Halbwissen). Die Rechnung lebt allein in finance.fn_account_outlook (eine Adresse,
    -- auch fuer die Tool-Antwort und die Mini-App). Gelatcht ueber den Core-Wrapper (stabiler metric_key je Konto).
    -- Veralteter Auszug (Alter > finance.statement_stale_days): die Vorschau zieht den Alltag ab dem letzten Abgleich ohne
    -- Obergrenze ab und unterschritte den Puffer jede Woche -> statt account_coverage der Hinweis statement_stale:<konto>.
    v_stmt_stale := core.fn_config_require('finance', 'finance', 'statement_stale_days')::numeric;
    FOR r IN
        SELECT x.o
        FROM (SELECT finance.fn_account_outlook(c.id) AS o
              FROM finance.fn_coverage_accounts() c(id)) x
        WHERE (x.o->>'ok')::boolean AND (x.o->>'shortfall')::numeric > 0
    LOOP
        IF (r.o->>'statement_age_days')::numeric > v_stmt_stale THEN
            v_alerts := v_alerts || core.fn_staleness_alert(
                'statement_stale:' || (r.o->>'account_id'), 'statement_stale',
                (r.o->>'statement_age_days')::numeric, v_stmt_stale,
                jsonb_build_array(core.fn_ui_tpl('finance.advisor.statement_stale', jsonb_build_object(
                    'account', COALESCE(r.o->>'account_label', finance.fn_account_label_of((r.o->>'account_id')::int, r.o->>'account_name')),
                    'date',    core.fn_ui_date((r.o->>'confirmed_as_of')::date),
                    'days',    core.fn_ui_num((r.o->>'statement_age_days')::numeric)))));
            CONTINUE;
        END IF;
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'account_coverage:' || (r.o->>'account_id'),
            'kind',       'account_coverage',
            'label',      'account_coverage',
            'value',      (r.o->>'min_projected')::numeric,
            'target',     (r.o->>'buffer')::numeric,
            'drift',      (r.o->>'shortfall')::numeric, 'own_message', true,   -- finance.fn_account_short_due
            'msg',        jsonb_build_array(
                              core.fn_ui_tpl(CASE WHEN COALESCE(r.o->>'short_date', r.o->>'min_date') IS DISTINCT FROM r.o->>'min_date' THEN 'finance.advisor.account_coverage' ELSE 'finance.advisor.account_coverage_single' END, jsonb_build_object(
                                  'account', COALESCE(r.o->>'account_label', finance.fn_account_label_of((r.o->>'account_id')::int, r.o->>'account_name')),
                                  'min',     core.fn_ui_money((r.o->>'min_projected')::numeric, r.o->>'currency'),
                                  'date',    core.fn_ui_date((r.o->>'min_date')::date),
                                  'short_date', core.fn_ui_date(COALESCE((r.o->>'short_date')::date, (r.o->>'min_date')::date)),
                                  'buffer',  core.fn_ui_money((r.o->>'buffer')::numeric, r.o->>'currency'),
                                  'everyday', CASE WHEN NOT (r.o->>'everyday_known')::boolean THEN core.fn_ui_tpl('finance.advisor.coverage_everyday_collecting')
                                                   ELSE core.fn_ui_tpl(CASE WHEN r.o->>'everyday_source' = 'account' THEN 'finance.advisor.coverage_everyday_account'
                                                                            ELSE 'finance.advisor.coverage_everyday_estimate' END,
                                                        jsonb_build_object('per_day', core.fn_ui_money(abs((r.o->>'everyday_per_day')::numeric), r.o->>'currency'))) END)),
                              CASE WHEN (r.o->>'provisional')::boolean
                                   THEN core.fn_ui_tpl('finance.advisor.account_coverage_provisional', jsonb_build_object('months', core.fn_ui_num(v_months))) END,
                              CASE WHEN r.o->>'buffer_source' = 'default'
                                   THEN core.fn_ui_tpl('finance.advisor.account_coverage_default_buffer') END,
                              CASE WHEN jsonb_typeof(r.o->'suggestion') = 'object' THEN
                                  core.fn_ui_tpl('finance.advisor.account_coverage_suggest', jsonb_build_object(
                                      'amount', core.fn_ui_money((r.o->'suggestion'->>'amount')::numeric, r.o->>'currency'),
                                      'from',   COALESCE(r.o->'suggestion'->>'from_account_label', finance.fn_account_label_by_name(r.o->'suggestion'->>'from_account')),
                                      'date',   core.fn_ui_date((r.o->'suggestion'->>'by_date')::date))) END));
    END LOOP;

    -- ---------- (2f) Instandhaltungsruecklage ----------
    -- Rechnung allein in finance.maintenance_reserve_status (Empfehlung nach II. BV, laufende Rate in EUR ueber die
    -- Kette). low: laufende Rate < Empfehlung; latch_keys = Stufe:Satz -> ein Stufenwechsel (22/32 Jahre) oder neue
    -- II.-BV-Saetze melden erneut. missing: aktive Immobilie ohne aktive Ruecklage, einmal je Immobilie (mit
    -- Empfehlung, ohne Flaeche/Baujahr die Daten-Variante).
    FOR r IN
        SELECT * FROM finance.maintenance_reserve_status
        WHERE goal_id IS NOT NULL AND property_status = 'active' AND recommended_monthly IS NOT NULL
          AND running_monthly_eur < recommended_monthly   -- NULL (kein Kurs) meldet nicht falsch
    LOOP
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'maintenance_reserve_low:' || r.real_estate_id,
            'kind',       'maintenance_reserve_low',
            'label',      'maintenance reserve below II. BV recommendation',
            'value',      r.running_monthly_eur,
            'target',     r.recommended_monthly,
            'drift',      r.gap_monthly_eur,
            'latch_keys', jsonb_build_array(r.band || ':' || r.rate_eur_m2::text),
            'msg',        jsonb_build_array(core.fn_ui_tpl('finance.advisor.maintenance_reserve_low', jsonb_build_object(
                              'property', r.real_estate_name,
                              'rate',     core.fn_ui_money(r.running_monthly_eur),
                              'recommended', core.fn_ui_money(r.recommended_monthly),
                              'rate_m2',  core.fn_ui_money(r.rate_eur_m2),
                              'age',      core.fn_ui_num(r.age_years)))));
    END LOOP;
    FOR r IN
        SELECT * FROM finance.maintenance_reserve_status WHERE goal_id IS NULL
    LOOP
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'maintenance_reserve_missing:' || r.real_estate_id,
            'kind',       'maintenance_reserve_missing',
            'label',      'property without maintenance reserve',
            'value',      0,
            'target',     r.recommended_monthly,
            'drift',      r.recommended_monthly,
            'msg',        jsonb_build_array(CASE WHEN r.recommended_monthly IS NOT NULL
                              THEN core.fn_ui_tpl('finance.advisor.maintenance_reserve_missing', jsonb_build_object(
                                       'property', r.real_estate_name, 'recommended', core.fn_ui_money(r.recommended_monthly)))
                              ELSE core.fn_ui_tpl('finance.advisor.maintenance_reserve_missing_data', jsonb_build_object(
                                       'property', r.real_estate_name)) END));
    END LOOP;

    -- ---------- (2d) Monats-Check: Dauerauftrag zweimal in Folge nicht gekommen ----------
    -- Die juengsten zwei Termine (<= heute) einer laufenden Kette sind beide von einem Kontoauszug als fehlend
    -- festgestellt -> vermutlich gekuendigt oder Anbieter gewechselt. Zaehlt nur Skips, die ein Auszug in seinem Zeitraum
    -- erzeugt hat (bank_statements.skipped): ein Saldo-Abgleich per Chat ueberspringt offene Termine im Sinne von "im
    -- bestaetigten Stand enthalten", ein manueller Skip ist eine Nutzer-Entscheidung — beides ist kein Fehlen. Eine Zahlung ueber die Karte fehlt erst nach ihrer Frist, also in einem spaeteren Auszug.
    -- Key = Ketten-Kopf (split-/reopen-fest). Transfer-Beine teilen die Faelligkeit -> UNION dedupliziert.
    FOR r IN
        WITH heads AS (
            SELECT DISTINCT finance.fn_recurring_lineage_head(id) AS head FROM finance.active_recurring_payments
        ), ev AS (
            SELECT h.head, s.due_date AS d, NOT finance.fn_card_skip_excused(s.recurring_payment_id, s.due_date) AS skipped
            FROM heads h
            JOIN finance.recurring_payment_skips s ON s.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(h.head))
            WHERE s.due_date <= current_date
              AND EXISTS (SELECT 1 FROM finance.bank_statements b
                          WHERE s.due_date BETWEEN b.period_start - 10 - CASE WHEN finance.fn_card_payment_marked(s.recurring_payment_id) THEN core.fn_config_require('finance', 'finance', 'card_payment_open_days')::int ELSE 0 END AND b.period_end
                            AND b.skipped @> jsonb_build_array(jsonb_build_object(
                                    'recurring_payment_id', s.recurring_payment_id, 'due_date', s.due_date)))
            UNION
            SELECT h.head, t.recurring_due_date, false
            FROM heads h
            JOIN finance.transactions t ON t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(h.head))
            WHERE t.recurring_due_date <= current_date
        ), ranked AS (
            SELECT head, d, skipped, row_number() OVER (PARTITION BY head ORDER BY d DESC, skipped) AS rn FROM ev
        )
        SELECT k.head, rp.name, rp.amount, a.currency, max(k.d) AS last_due
        FROM ranked k
        JOIN finance.recurring_payments rp ON rp.id = k.head
        JOIN finance.accounts a ON a.id = rp.account_id
        WHERE k.rn <= 2
        GROUP BY k.head, rp.name, rp.amount, a.currency
        HAVING count(*) = 2 AND bool_and(k.skipped) AND NOT finance.fn_card_payment_asked(k.head)   -- so lange klaert es die Frage zur Kreditkarte
    LOOP
        -- Satzwahl: ein Auftrag, den der Nutzer selbst einrichten muss und der nie lief, ist nicht "gekuendigt",
        -- sondern vermutlich nie bei der Bank angelegt (fn_bank_setup_note: Institut beim Namen, sonst _generic).
        -- Key, Schwelle und Latch bleiben gleich.
        -- Solange der Bank-Zettel den Punkt fuehrt, schweigt die Variante "nie gestartet" (ein Fall, ein Weg); nach der letzten Nachfrage des Bank-Zettels (finance.bank_todo_nudge_days, 2. Wert) kommt sie wieder.
        CONTINUE WHEN finance.fn_recurring_never_ran(r.head)
            AND finance.fn_bank_setup_note(r.head, 'recurring_never_started', '{}'::jsonb) <> '[]'::jsonb
            AND EXISTS (SELECT 1 FROM finance.bank_todos bt WHERE bt.head_id = r.head AND bt.status = 'open' AND bt.event = 'setup'
                          AND (bt.first_sent_at IS NULL OR bt.first_sent_at > now() - make_interval(days => (string_to_array(core.fn_config_require('finance', 'finance', 'bank_todo_nudge_days'), ','))[2]::int))
                          AND finance.fn_bank_todo_visible(bt.id));
        v_never := CASE WHEN finance.fn_recurring_never_ran(r.head)
                        THEN finance.fn_bank_setup_note(r.head, 'recurring_never_started',
                                                        jsonb_build_object('name', r.name))->0 END;
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'recurring_missing:' || r.head,
            'kind',       'recurring_missing',
            'label',      'recurring_missing',
            'value',      2,
            'msg',        jsonb_build_array(CASE WHEN v_never IS NOT NULL
                              THEN core.fn_ui_tpl(v_never->>'value', v_never->'params')
                              ELSE core.fn_ui_tpl('finance.advisor.recurring_missing', jsonb_build_object(
                                  'name',   r.name,
                                  'amount', core.fn_ui_money(abs(r.amount), r.currency),
                                  'date',   core.fn_ui_date(r.last_due))) END));
    END LOOP;

    -- ---------- (2e) Umschichtung mit Enddatum: ein Dauerauftrag ueberweist bald zum letzten Mal ----------
    -- Freistehende Uebertrags-Kette (fn_standing_orders kind transfer, ohne Besitzer: keine Ziel-Rate), deren letzter
    -- Termin (fn_recurring_last_due) in 0..42 Tagen liegt und die ein Sparplan-Verrechnungskonto oder ein Konto mit
    -- Ziel-Geld speist. Erster Satz je Ausfuehrung (fn_transfer_executed_by, „Bank-Hinweis nur, wo er passt"): bank ->
    -- order_ending (Bank pruefen), manual -> order_ending_manual (nichts mehr ueberweisen), unknown -> order_ending_unsure
    -- (falls ein Dauerauftrag besteht, beenden); dazu: Sparplan braucht eine neue Quelle, noch
    -- freies Geld (fn_account_funding.min_free der Quelle), langfristige Ziele auf der Quelle (ausserhalb des Derisk-
    -- Fensters). Key = Ketten-Kopf, latch_keys = letzter Termin (ein verschobenes Ende meldet erneut).
    FOR r IN
        SELECT so.head_id AS head, h.name, (SELECT abs(lt.amount) FROM finance.recurring_payments lt WHERE lt.id = finance.fn_recurring_last_terms(so.head_id)) AS amount, sa.currency, h.account_id AS src, finance.fn_account_label(sa.emoji, sa.account_type, sa.name) AS src_name,
               finance.fn_account_label(ta.emoji, ta.account_type, ta.name) AS to_name, ld.d AS last_due, finance.fn_transfer_executed_by(so.head_id) AS execution,
               (SELECT string_agg(DISTINCT sp.name, ', ')
                  FROM finance.savings_plans sp
                  JOIN finance.recurring_payments c ON c.id = finance.fn_recurring_current(sp.recurring_payment_id, current_date)
                 WHERE sp.status = 'active' AND c.account_id = h.target_account_id) AS plans,
               (SELECT string_agg(g.name, ', ' ORDER BY g.name)
                  FROM finance.savings_goal_account_share s JOIN finance.savings_goals g ON g.id = s.goal_id
                 WHERE s.account_id = h.account_id AND s.goal_status = 'active' AND s.share_eur > 0
                   AND g.kind = 'goal' AND finance.fn_goal_in_derisk_window(g.id) IS FALSE) AS goals
        FROM finance.fn_standing_orders() so
        JOIN finance.recurring_payments h ON h.id = so.head_id
        JOIN finance.accounts sa ON sa.id = h.account_id
        JOIN finance.accounts ta ON ta.id = h.target_account_id
        CROSS JOIN LATERAL (SELECT finance.fn_recurring_last_due(so.head_id) AS d) ld
        WHERE so.kind = 'transfer' AND finance.fn_recurring_owner(so.head_id) IS NULL
          AND ld.d BETWEEN current_date AND current_date + 42
          AND (EXISTS (SELECT 1 FROM finance.fn_funding_accounts() fa WHERE fa.kind = 'plan' AND fa.account_id = h.target_account_id)
               OR EXISTS (SELECT 1 FROM finance.savings_goal_account_share s
                           WHERE s.account_id = h.target_account_id AND s.goal_status = 'active' AND s.share_eur > 0))
    LOOP
        -- neutral = Alltag oder Kurs unbekannt: dann waere das freie Geld zu hoch
        SELECT CASE WHEN f->>'state' <> 'neutral' AND f->>'everyday' <> 'unknown' THEN (f->>'min_free')::numeric END INTO v_free_after FROM finance.fn_account_funding(r.src) f;
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'standing_order_ending:' || r.head,
            'kind',       'standing_order_ending',
            'label',      'standing_order_ending',
            'value',      r.last_due,
            'latch_keys', jsonb_build_array(r.last_due::text),
            'msg',        jsonb_build_array(
                              core.fn_ui_tpl(CASE r.execution WHEN 'manual'  THEN 'finance.advisor.order_ending_manual'
                                                              WHEN 'unknown' THEN 'finance.advisor.order_ending_unsure'
                                                              ELSE 'finance.advisor.order_ending' END, jsonb_build_object(
                                  'name', r.name, 'amount', core.fn_ui_money(r.amount, r.currency),
                                  'to', r.to_name, 'date', core.fn_ui_date(r.last_due))),
                              CASE WHEN r.plans IS NOT NULL THEN core.fn_ui_tpl('finance.advisor.order_ending_plan',
                                  jsonb_build_object('plans', r.plans)) END,
                              CASE WHEN v_free_after >= r.amount THEN core.fn_ui_tpl('finance.advisor.order_ending_free',
                                  jsonb_build_object('from', r.src_name, 'free', core.fn_ui_money(v_free_after, r.currency))) END,
                              CASE WHEN r.goals IS NOT NULL THEN core.fn_ui_tpl('finance.advisor.order_ending_goals',
                                  jsonb_build_object('from', r.src_name, 'goals', r.goals)) END));
    END LOOP;

    -- ---------- (3) Plan-Staleness ----------
    IF v_facts IS NOT NULL AND (v_facts->'_meta') ? 'last_confirmed_at'
       AND jsonb_typeof(v_facts->'_meta'->'last_confirmed_at') <> 'null' THEN
        v_last_conf := v_facts->'_meta'->>'last_confirmed_at';
        BEGIN
            v_stale_age := current_date - v_last_conf::date;
            v_alerts := v_alerts || core.fn_staleness_alert(
                'plan_staleness', 'plan_staleness', v_stale_age, v_stale_days,
                jsonb_build_array(core.fn_ui_tpl('finance.advisor.plan_stale', jsonb_build_object(
                    'days', core.fn_ui_num(v_stale_age), 'threshold', core.fn_ui_num(v_stale_days)))));
            -- tax_year_staleness — neues Steuerjahr (Basiszins/Vorabpauschale + Freistellungsauftrag
            -- resetten jeden Januar). Billiger Kalenderjahr-Proxy auf last_confirmed_at; Bool-Toggle
            -- advisor.tax_year_nudge (default-on via COALESCE, kein ::numeric). Innerhalb desselben EXCEPTION-
            -- Guards wie plan_staleness (ein kaputtes Datum darf nicht die ganze fn killen). Gelatcht/
            -- re-armt jahr-ueber-jahr ueber die Engine -> hoechstens eine Nachricht/Jahr.
            IF extract(year from v_last_conf::date) < extract(year from current_date)
               AND core.fn_config_require('core', 'advisor', 'tax_year_nudge') = 'true' THEN
                v_alerts := v_alerts || jsonb_build_object(
                    'metric_key', 'tax_year_staleness',
                    'kind',       'staleness',
                    'label',      'tax_year',
                    'value',      extract(year from v_last_conf::date),
                    'target',     extract(year from current_date),
                    -- Jahreszahl als Text (Intl wuerde 2026 als Zahl gruppieren)
                    'msg',        jsonb_build_array(core.fn_ui_tpl('finance.advisor.tax_year',
                                      jsonb_build_object('year', to_char(v_last_conf::date, 'YYYY')))));
            END IF;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
    END IF;

    -- ---------- risk_profile-Staleness (MiFID jaehrliches Re-Assessment) ----------
    -- Feuert, wenn risk_profile.as_of aelter als advisor.risk_profile_stale_days (default 365). Partial-tolerant:
    -- nur wenn risk_profile.as_of vorhanden + valide DATE (eigener EXCEPTION-Guard, NULL-bewusst); ohne as_of ->
    -- still kein Alert, kein Crash.
    IF v_facts IS NOT NULL AND jsonb_typeof(v_facts->'risk_profile') = 'object'
       AND (v_facts->'risk_profile') ? 'as_of'
       AND jsonb_typeof(v_facts->'risk_profile'->'as_of') <> 'null' THEN
        DECLARE
            v_rp_asof TEXT := v_facts->'risk_profile'->>'as_of';
            v_rp_age  NUMERIC;
            v_rp_days NUMERIC := core.fn_config_require('core', 'advisor', 'risk_profile_stale_days')::numeric;
        BEGIN
            v_rp_age := current_date - v_rp_asof::date;
            v_alerts := v_alerts || core.fn_staleness_alert(
                'risk_profile_staleness', 'risk_profile_staleness', v_rp_age, v_rp_days,
                jsonb_build_array(core.fn_ui_tpl('finance.advisor.risk_profile_stale', jsonb_build_object(
                    'days', core.fn_ui_num(v_rp_age), 'threshold', core.fn_ui_num(v_rp_days)))));
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
    END IF;

    -- ---------- Wechselkurs-Alter (fx_rate_stale:<waehrung>, fn_advisor_fx_alerts) ----------
    v_alerts := v_alerts || finance.fn_advisor_fx_alerts();
    -- Spar-Deckung (savings_funding:<konto>, fn_advisor_funding_alerts)
    v_alerts := v_alerts || finance.fn_advisor_funding_alerts();
    -- Luecken am veroeffentlichten Plan (plan_gaps, fn_advisor_plan_gap_alerts)
    v_alerts := v_alerts || finance.fn_advisor_plan_gap_alerts(v_facts);

    -- ---------- Cashflow-Deckung (Fluss-Check, nicht Bestand) ----------
    -- Hartes Defizit monthly_free<0 = die Pflichtausgaben (Konsum inkl. Kreditzins + Tilgung) uebersteigen
    -- die Einnahmen; Sparplaene/Sparziel-Raten zaehlen nicht (die besitzt savings_squeeze). Sanfter Puffer: frei <
    -- buffer_pct x Einnahmen (abschaltbar). Guard monthly_income>0 (sonst Fehlalarm auf halb-onboardeter DB). Beide
    -- Baender teilen den metric_key -> hoechstens eines feuert (IF/ELSIF). Latch via Core-Wrapper.
    -- has_fx_gap: eine laufende Zahlung ohne Wechselkurs -> Zusatzsatz (Zahl unvollstaendig, nie still falsch).
    DECLARE
        v_cf_buf   numeric := core.fn_config_require('core','advisor','cashflow_buffer_pct')::numeric;
        v_cf_nudge text    := core.fn_config_require('core','advisor','cashflow_buffer_nudge');
        v_fx_tpl   jsonb   := CASE WHEN v_cf.has_fx_gap THEN core.fn_ui_tpl('finance.advisor.cashflow_fx_gap') END;
    BEGIN
        IF v_cf.monthly_income > 0 THEN
            IF v_free < 0 THEN
                v_alerts := v_alerts || jsonb_build_object(
                    'metric_key', 'cashflow_coverage', 'kind', 'cashflow_coverage', 'label', 'cashflow_coverage',
                    'value', round(v_free, 2), 'target', 0, 'drift', round(abs(v_free), 2),
                    'told_keys', v_told_cf,
                    'msg', jsonb_build_array(core.fn_ui_tpl('finance.advisor.cashflow_deficit', jsonb_build_object(
                               'deficit', core.fn_ui_money(abs(v_free)),
                               'income', core.fn_ui_money(v_cf.monthly_income),
                               'obligations', core.fn_ui_money(abs(v_cf.monthly_obligations) + abs(v_ev.monthly_everyday)))),
                           v_basis_tpl, v_basis_more, v_fx_tpl));
            ELSIF v_cf_nudge = 'true' AND v_free < v_cf_buf * v_cf.monthly_income THEN
                v_alerts := v_alerts || jsonb_build_object(
                    'metric_key', 'cashflow_coverage', 'kind', 'cashflow_coverage', 'label', 'cashflow_coverage',
                    'value', round(v_free, 2), 'target', round(v_cf_buf * v_cf.monthly_income, 2),
                    'drift', round(v_cf_buf * v_cf.monthly_income - v_free, 2),
                    'told_keys', v_told_cf,
                    'msg', jsonb_build_array(core.fn_ui_tpl('finance.advisor.cashflow_buffer', jsonb_build_object(
                               'free', core.fn_ui_money(v_free),
                               'pct', core.fn_ui_num(trunc(v_free / v_cf.monthly_income * 100, 1), 1),   -- abgerundet: unter dem Ziel nie >= Ziel anzeigen
                               'target', core.fn_ui_num(v_cf_buf * 100, CASE WHEN v_cf_buf * 100 = trunc(v_cf_buf * 100) THEN 0 ELSE 1 END))), v_basis_tpl, v_basis_more, v_fx_tpl));
            END IF;
        END IF;
    END;

    -- ---------- Ueber-Sparen (Liquiditaets-Squeeze) ----------
    -- Pflichtausgaben gedeckt (monthly_free>=0, sonst besitzt cashflow_coverage die Meldung -> kein
    -- Doppel-Alarm), es wird gespart (monthly_saving<0) und das Konto schrumpft trotzdem (monthly_account_change<0)
    -- = die Sparraten uebersteigen das frei Verfuegbare. gap = |Kontoveraenderung|. Eigener metric_key. Toggle
    -- advisor.savings_squeeze_nudge.
    DECLARE
        v_sq_nudge text := core.fn_config_require('core','advisor','savings_squeeze_nudge');
    BEGIN
        IF v_sq_nudge = 'true' AND v_cf.monthly_income > 0 AND v_free >= 0
           AND v_cf.monthly_saving < 0 AND v_chg < 0 THEN
            v_alerts := v_alerts || jsonb_build_object(
                'metric_key', 'savings_squeeze', 'kind', 'savings_squeeze', 'label', 'savings_squeeze',
                'value', round(v_chg, 2), 'target', 0,
                'drift', round(abs(v_chg), 2),
                'told_keys', '[{"source":"finance:told_owner","key":"savings_squeeze"}]'::jsonb,
                'msg', jsonb_build_array(core.fn_ui_tpl('finance.advisor.savings_squeeze' || v_inflow, jsonb_build_object(
                           'gap', core.fn_ui_money(abs(v_chg)),
                           'saving', core.fn_ui_money(abs(v_cf.monthly_saving)),
                           'free', core.fn_ui_money(v_free), 'inflow', core.fn_ui_money(v_cf.monthly_from_investments))), v_basis_tpl, v_basis_more,
                       CASE WHEN v_cf.has_fx_gap OR v_cf.investments_fx_gap THEN core.fn_ui_tpl('finance.advisor.cashflow_fx_gap') END));
        END IF;
    END;

    -- ============================================================
    -- Marktwert-Metriken (Allokations-Drift / Zielportfolio / Datenqualitaet)
    -- ============================================================

    -- Gesamtvermoegen nach Klasse (informativ, T1 = Gesamt-Familie inkl. Kind) + handelbarer Nenner.
    -- networth_by_asset_class traegt owner_person_id -> fuer den Digest die Owner kollabieren
    -- (Haushalts-Summe je Klasse), sonst je Person eine Duplikat-Zeile. Hier kein Kind-Ausschluss (T1).
    SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'class', COALESCE(asset_class, '(untagged)'),
               'value_eur', value_eur, 'tradeable', tradeable) ORDER BY value_eur DESC), '[]'::jsonb)
    INTO v_nwbc FROM (
        SELECT bucket, asset_class, tradeable, sum(value_eur) AS value_eur
        FROM finance.networth_by_asset_class
        GROUP BY bucket, asset_class, tradeable) z;

    -- FIRE-Pool-Nenner (T2 = Eltern-Topf) schliesst kind-besessene Assets aus. Rolle ueber das
    -- publizierte DEFINER-Fenster core.fn_household_persons() (finance liest agent.persons nie direkt).
    -- owner NULL (Haushalt) + partner -> kein 'child' -> bleiben drin (IS DISTINCT FROM behandelt NULL korrekt).
    -- Klassen-Werte einmal lesen (ueber Owner summiert); die Klasse 'cash' zaehlt als freies Cash
    -- (abzueglich der Sparziel-Ruecklagen aus fn_liquidity_snapshot) -> zurueckgelegtes Ziel-Geld blaeht
    -- "Cash uebergewichtet" nicht auf (dieselbe Sicht wie die Notreserve).
    SELECT COALESCE(jsonb_object_agg(z.asset_class, z.value_eur), '{}'::jsonb), array_agg(z.asset_class) FILTER (WHERE z.gap) INTO v_cls, v_gap_cls
    FROM (SELECT n.asset_class, bool_or(n.has_fx_gap) AS gap,
                 CASE WHEN n.asset_class = 'cash'
                      THEN GREATEST(sum(n.value_eur) - COALESCE((v_snap->>'earmarked_eur')::numeric, 0), 0)
                      ELSE sum(n.value_eur) END AS value_eur
          FROM finance.networth_by_asset_class n
          LEFT JOIN core.fn_household_persons() hp ON hp.person_id = n.owner_person_id
          WHERE n.tradeable AND n.asset_class IS NOT NULL AND hp.role IS DISTINCT FROM 'child'
          GROUP BY n.asset_class) z;

    -- per-Block-Drift: Soll = target_allocation.blocks[] auf den stabilen key gejoint
    IF jsonb_typeof(v_alloc) = 'object' AND jsonb_typeof(v_alloc->'blocks') = 'array' THEN
        -- Gleiche Basis fuer Soll und Ist: target_pct sind Gesamtplan-Anteile. Soll je handelbarem Block = target_pct x 100 /
        -- Summe der handelbaren Soll-Anteile (Korridor ebenso); Ist-Nenner = handelbare Klassen mit Plan-Block, Wert ohne Block
        -- bleibt draussen -> Digest-Zeile + Advisories. Beispiel Welt 50/Anleihen 20/Cash 10/Festgeld 20 genau gehalten: Welt 50 x 100/80 = 62,5 = Ist 62,5.
        SELECT COALESCE(sum(NULLIF(b->>'target_pct','')::numeric), 0) INTO v_tgt_trade_sum
        FROM jsonb_array_elements(v_alloc->'blocks') b
        WHERE b->>'key' IS NOT NULL
          AND (b->>'key') NOT IN ('real_estate', 'pension', 'p2p', 'loan', 'fixed_deposit');
        -- fehlt in einer geplanten Klasse ein Wechselkurs, sind alle Anteile falsch: kein Drift-Alarm, keine Markierung in der Uebersicht (die Luecke meldet null_rate)
        SELECT COALESCE(sum(c.value::numeric), 0), COALESCE(bool_or(c.key = ANY (v_gap_cls)), false) INTO v_trade_total, v_cls_gap
        FROM jsonb_each_text(v_cls) c
        WHERE EXISTS (SELECT 1 FROM jsonb_array_elements(v_alloc->'blocks') b WHERE b->>'key' = c.key);
        -- outside_plan = bewusst ausserhalb des Haushaltsplans (z. B. Kinder-Depot) -> kein "nicht zugeordnet"
        SELECT COALESCE(sum(c.value::numeric), 0) - v_trade_total INTO v_outside FROM jsonb_each_text(v_cls) c
        WHERE c.key <> 'outside_plan';

        FOR v_blk IN SELECT * FROM jsonb_array_elements(v_alloc->'blocks') LOOP
            v_bkey := v_blk->>'key';
            v_btgt_raw := NULLIF(v_blk->>'target_pct','')::numeric;
            CONTINUE WHEN v_bkey IS NULL OR v_btgt_raw IS NULL;
            -- nicht-handelbare Ziel-Klasse (per Entitaets-Typ) -> non_rebalanceable_targets, nie Drift-Alarm
            -- fixed_deposit (Festgeld) ist nicht tradeable -> Plan-Block dafuer muss hier landen, sonst
            -- Dauer-Fehlalarm (actual 0% gegen target).
            IF v_bkey IN ('real_estate', 'pension', 'p2p', 'loan', 'fixed_deposit') THEN
                v_non_reb := v_non_reb || jsonb_build_object('key', v_bkey, 'name', v_blk->>'name', 'target_pct', v_btgt_raw);
                CONTINUE;
            END IF;
            CONTINUE WHEN v_tgt_trade_sum <= 0;   -- alles nicht-handelbar geplant -> kein Drift
            v_btgt    := round(v_btgt_raw * 100 / v_tgt_trade_sum, 2);
            v_cls_val := COALESCE((v_cls->>v_bkey)::numeric, 0);
            v_act_pct := CASE WHEN v_trade_total > 0 THEN round(v_cls_val / v_trade_total * 100, 2) ELSE 0 END;
            v_drift   := round(v_act_pct - v_btgt, 2);
            v_lo := NULL; v_hi := NULL;
            IF jsonb_typeof(v_blk->'corridor') = 'array' THEN
                v_lo := round((v_blk->'corridor'->>0)::numeric * 100 / v_tgt_trade_sum, 2);
                v_hi := round((v_blk->'corridor'->>1)::numeric * 100 / v_tgt_trade_sum, 2);
            END IF;
            v_breach := NOT v_cls_gap AND CASE WHEN v_lo IS NOT NULL THEN (v_act_pct < v_lo OR v_act_pct > v_hi)
                                               ELSE abs(v_drift) > v_drift_tol END;
            v_reb := v_reb || jsonb_build_object('key', v_bkey, 'name', v_blk->>'name',
                        'target_pct', v_btgt, 'plan_pct', v_btgt_raw, 'actual_pct', v_act_pct,
                        'drift', v_drift, 'breach', v_breach);
            IF v_breach THEN
                v_alerts := v_alerts || jsonb_build_object(
                    'metric_key', 'alloc:' || v_bkey,
                    'kind',       'allocation_drift',
                    'label',      COALESCE(v_blk->>'name', v_bkey),
                    'value',      v_act_pct,
                    'target',     v_btgt,
                    'drift',      v_drift,
                    'msg',        jsonb_build_array(core.fn_ui_tpl('finance.advisor.allocation', jsonb_build_object(
                                      'name', COALESCE(v_blk->>'name', v_bkey), 'actual', core.fn_ui_num(v_act_pct, 1),
                                      'target', core.fn_ui_num(v_btgt, 1), 'drift', core.fn_ui_num(v_drift, 1, true)))));
            END IF;
        END LOOP;
    END IF;

    -- Pflicht-Advisory: unmapped (Tag ohne Block-key-Treffer; exakter Join, keine Normalisierung).
    -- Ueber Owner aggregieren (sonst je Person ein Duplikat-Eintrag); haushaltsweiter Datenhinweis (kein Kind-Filter).
    SELECT COALESCE(jsonb_agg(jsonb_build_object('asset_class', z.asset_class, 'value_eur', z.value_eur)), '[]'::jsonb)
    INTO v_unmapped
    FROM (
        SELECT n.asset_class, sum(n.value_eur) AS value_eur
        FROM finance.networth_by_asset_class n
        WHERE n.bucket = 'depot' AND n.asset_class IS NOT NULL
          AND n.asset_class <> 'outside_plan'   -- bewusst ausserhalb des Plans (fn_set_asset_classes), kein Datenhinweis
          AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(v_alloc->'blocks', '[]'::jsonb)) b
                          WHERE b->>'key' = n.asset_class)
        GROUP BY n.asset_class) z;

    -- Pflicht-Advisory: null_tag (handelbares Holding ohne asset_class)
    -- holding_id + Depot dabei (der Berater ordnet per tool_set_asset_classes zu, der Alarm nennt Namen,
    -- latch_keys = die ids -> eine neu hinzukommende ungetaggte Position meldet erneut)
    SELECT count(*)::int,
           COALESCE(jsonb_agg(jsonb_build_object('holding_id', h.id, 'symbol', h.symbol, 'name', h.name,
                                                 'depot_name', a.name, 'depot_label', finance.fn_account_label(a.emoji, a.account_type, a.name)) ORDER BY h.id), '[]'::jsonb)
    INTO v_null_tag_cnt, v_null_tag
    FROM finance.depot_holdings h JOIN finance.accounts a ON a.id = h.account_id
    WHERE h.shares > 0 AND h.asset_class IS NULL;

    -- Pflicht-Advisory: null_price = gehaltene Position ohne gueltigen Kurs (missing oder stale je Position) aus
    -- finance.fn_holding_price_status (eine Regel mit Depot-Uebersicht + Kurs-Luecken-Erinnerung).
    -- Bewusst kein latch_keys-Eintrag: gemeldet wird die Luecke von finance.fn_price_gap_morning (auch ohne
    -- Finanzplan); hier steht sie nur im Digest (sonst Doppel-Meldung).
    SELECT count(*)::int,
           COALESCE(jsonb_agg(jsonb_build_object('holding_id', s.holding_id, 'symbol', s.symbol, 'name', s.name,
                                                 'status', s.status) ORDER BY s.holding_id), '[]'::jsonb)
    INTO v_null_price_cnt, v_null_price
    FROM finance.fn_holding_price_status() s
    WHERE s.status NOT IN ('ok', 'pending');

    -- Pflicht-Advisory: null_rate — eine in Nutzung befindliche Fremdwaehrung (Konto-, Holding- oder
    -- Quote-Waehrung, via fn_active_currencies) ohne fx_rates-Zeile. fn_to_eur liefert dafuer NULL -> die
    -- Roll-up-Summen (Net-Worth/Reserve/Runway) ueberspringen den Betrag still -> Zwilling zu null_price:
    -- die Luecke wird sichtbar gemeldet statt still als 0 verbucht. real_estate/pension tragen keine currency
    -- (EUR by construction) -> nie hier. Loan/Festgeld/p2p sind ueber accounts.currency abgedeckt.
    SELECT COALESCE(array_agg(code ORDER BY code), '{}'),
           COALESCE(jsonb_agg(jsonb_build_object('currency', code) ORDER BY code), '[]'::jsonb)
    INTO v_null_rate_codes, v_null_rate
    FROM (SELECT fs.code FROM finance.fn_fx_rate_status() fs WHERE fs.status = 'missing') s;
    -- Der Daten-Hinweis nennt das betroffene Konto statt des Waehrungscodes. Abgebildet
    -- auf das tragende Konto: ein aktives Konto mit dieser Kontowaehrung oder ein Depot mit Bestand (shares > 0),
    -- dessen Positions-, Quote- oder juengste Kurswaehrung (dieselben Quellen wie fn_active_currencies) keinen Kurs
    -- hat; dazu jedes Konto (auch geschlossen), auf dem ein aktives Sparziel einen Anteil ohne Kurs traegt
    -- (savings_goal_account_share.has_fx_gap), damit jedes „mindestens“/unknown seinen Grund im Hinweis hat. Ein
    -- geschlossenes Konto ohne Ziel-Anteil zaehlt nicht mehr. v_null_rate (Codes) bleibt das Rohfeld.
    SELECT COALESCE(array_agg(finance.fn_account_label(a.emoji, a.account_type, a.name) ORDER BY a.name), '{}'),
           COALESCE(jsonb_agg('null_rate:' || a.id ORDER BY a.id), '[]'::jsonb)
      INTO v_null_rate_accts, v_null_rate_latch
      FROM finance.accounts a
     WHERE (a.status = 'active'
            AND (a.currency::text = ANY (v_null_rate_codes)
                 OR EXISTS (SELECT 1 FROM finance.depot_holdings h
                            LEFT JOIN LATERAL (SELECT mp.currency FROM finance.market_prices mp
                                                WHERE mp.symbol = h.symbol ORDER BY mp.as_of DESC LIMIT 1) lp ON true
                             WHERE h.account_id = a.id AND h.shares > 0
                               AND (h.currency::text = ANY (v_null_rate_codes)
                                    OR h.quote_currency::text = ANY (v_null_rate_codes)
                                    OR lp.currency::text = ANY (v_null_rate_codes)))))
        OR EXISTS (SELECT 1 FROM finance.savings_goal_account_share s
                   JOIN finance.savings_goals g ON g.id = s.goal_id AND g.status = 'active'
                    WHERE s.account_id = a.id AND s.has_fx_gap);

    -- price_as_of (juengster Kurs gehaltener Symbole) + Stale-Flag
    SELECT max(mp.as_of) INTO v_price_asof
    FROM finance.market_prices mp
    WHERE EXISTS (SELECT 1 FROM finance.depot_holdings h WHERE h.symbol = mp.symbol AND h.shares > 0);
    -- Stale-Regel = finance.fn_price_status (eine Adresse; Schwelle advisor.price_stale_days, Vergleich '>')
    v_price_stale := EXISTS (SELECT 1 FROM finance.depot_holdings WHERE shares > 0)
                     AND finance.fn_price_status(v_price_asof) <> 'ok';

    -- Zielportfolio-Drift (FIRE-Topf vs. goal.target_portfolio_eur unterer Wert).
    -- FIRE-Topf-Basis laut Kopf (FIRE-Topf-Semantik); kein Netting der Sparziel-Reserven im Topf: hier brutto.
    IF jsonb_typeof(v_goal) = 'object' AND (v_goal ? 'target_portfolio_eur') THEN
        v_tp_target := CASE WHEN jsonb_typeof(v_goal->'target_portfolio_eur') = 'array'
                            THEN (v_goal->'target_portfolio_eur'->>0)::numeric
                            ELSE (v_goal->>'target_portfolio_eur')::numeric END;
        -- (a) Basis: liquide Anlage-Assets (Festgeld als eigener bucket explizit; loan/real_estate/pension raus).
        --     FIRE-Topf ohne kind-besessene Assets (T2) — Rolle ueber core.fn_household_persons().
        -- has_fx_gap: ein Wert dieser Basis ohne Wechselkurs fiele still aus der Summe -> Hinweis am Alert
        -- (nur ueber die Zeilen, die der Topf auch summiert; die Waehrung selbst meldet dq_null_rate).
        SELECT COALESCE(sum(n.value_eur), 0), COALESCE(bool_or(n.has_fx_gap), false) INTO v_portfolio, v_nw_fx_gap
        FROM finance.networth_by_asset_class n
        LEFT JOIN core.fn_household_persons() hp ON hp.person_id = n.owner_person_id
        WHERE n.bucket IN ('depot', 'cash', 'fixed_deposit', 'p2p') AND hp.role IS DISTINCT FROM 'child';
        -- (b) net_worth: investment + Immobilien + alle Kredite -> Haus und Hypothek heben sich auf.
        --     Symmetrisch: eine Immobilie, die herausfaellt (Kind-Eigentum oder Wert unbekannt), nimmt ihren
        --     Kredit (loans.real_estate_id) mit.
        --     Vorsorge bleibt draussen (bis zur Rente nicht entnehmbar). Nur Nicht-Kind-Werte.
        --     ELSE/Default = investment (kein Zu-/Abschlag).
        IF COALESCE(v_goal->>'target_portfolio_basis', 'investment') = 'net_worth' THEN
            SELECT v_portfolio + COALESCE(sum(re.current_value), 0) INTO v_portfolio
            FROM finance.real_estate re
            LEFT JOIN core.fn_household_persons() hp ON hp.person_id = re.owner_person_id
            WHERE re.status = 'active' AND re.current_value IS NOT NULL AND hp.role IS DISTINCT FROM 'child';
            SELECT v_portfolio + COALESCE(sum(finance.fn_to_eur(b.balance, a.currency)), 0),
                   v_nw_fx_gap OR COALESCE(bool_or(b.balance <> 0 AND finance.fn_to_eur(b.balance, a.currency) IS NULL), false)
              INTO v_portfolio, v_nw_fx_gap
            FROM finance.accounts a
            JOIN finance.account_balances b ON b.account_id = a.id
            LEFT JOIN core.fn_household_persons() hp ON hp.person_id = COALESCE(a.owner_person_id,   -- wie networth_items: sonst der Kreditnehmer
                          (SELECT l.borrower_person_id FROM finance.loans l WHERE l.loan_account_id = a.id ORDER BY l.id LIMIT 1))
            WHERE a.status = 'active' AND a.account_type = 'loan' AND hp.role IS DISTINCT FROM 'child'
              AND NOT EXISTS (
                  SELECT 1 FROM finance.loans l
                  JOIN finance.real_estate re ON re.id = l.real_estate_id
                  LEFT JOIN core.fn_household_persons() rp ON rp.person_id = re.owner_person_id
                  WHERE l.loan_account_id = a.id
                    -- nur eine aktive Immobilie, die herausfaellt, nimmt ihren Kredit mit; der Kredit einer verkauften
                    -- Immobilie bleibt eine echte Schuld (der Erloes liegt dann im Cash).
                    AND re.status = 'active' AND (re.current_value IS NULL OR rp.role = 'child'));
            -- Immobilie mit Kredit, aber ohne Wert -> Digest-Hinweis (Gesamtvermoegen ohne dieses Objekt)
            v_re_missing := EXISTS (SELECT 1 FROM finance.real_estate re
                                    JOIN finance.loans l ON l.real_estate_id = re.id
                                    WHERE re.status = 'active' AND re.current_value IS NULL);
        END IF;
        IF v_tp_target IS NOT NULL AND v_tp_target > 0 AND v_portfolio < v_tp_target THEN
            v_alerts := v_alerts || jsonb_build_object(
                'metric_key', 'target_portfolio',
                'kind',       'target_portfolio',
                'label',      'target_portfolio',
                'value',      round(v_portfolio, 2),
                'target',     round(v_tp_target, 2),
                'drift',      round(v_tp_target - v_portfolio, 2),
                'msg',        jsonb_build_array(core.fn_ui_tpl('finance.advisor.target_portfolio', jsonb_build_object(
                                  'value', core.fn_ui_money(v_portfolio), 'target', core.fn_ui_money(v_tp_target),
                                  'gap', core.fn_ui_money(v_tp_target - v_portfolio))),
                                  CASE WHEN v_nw_fx_gap THEN core.fn_ui_tpl('finance.advisor.target_portfolio_fx_gap') END));
        END IF;
    END IF;

    -- Datenqualitaet: ein gelatchter Sammel-Alert (stabiler key) wenn Tag-/Waehrungs-Luecken bestehen; der
    -- Digest listet sie zusaetzlich unbedingt (nicht-unterdrueckbar im Quartals-Review). Kurs-Luecken stehen nur im Digest:
    -- sie meldet finance.fn_price_gap_morning (sonst Doppel-Meldung).
    IF v_null_price_cnt > 0 THEN
        v_dq_price := jsonb_build_array(
            core.fn_ui_tpl('finance.advisor.dq_null_price',
                 jsonb_build_object('n', core.fn_ui_num(v_null_price_cnt),
                     'names', (SELECT string_agg(e->>'name', ', ' ORDER BY ord)
                               FROM jsonb_array_elements(v_null_price) WITH ORDINALITY t(e, ord) WHERE ord <= 5))),
            CASE WHEN v_null_price_cnt > 5 THEN core.fn_ui_tpl('finance.advisor.dq_null_price_more',
                 jsonb_build_object('n', core.fn_ui_num(v_null_price_cnt - 5))) END);
    END IF;
    IF v_null_tag_cnt > 0 OR cardinality(v_null_rate_accts) > 0 OR jsonb_array_length(v_unmapped) > 0 THEN
        v_dq_msg := jsonb_build_array(
            core.fn_ui_tpl('finance.advisor.dq_intro'),
            -- Namen (bis 5) statt nur Anzahl; mehr -> eigener Text "und n weitere"
            CASE WHEN v_null_tag_cnt > 0 THEN core.fn_ui_tpl('finance.advisor.dq_null_tag',
                 jsonb_build_object('n', core.fn_ui_num(v_null_tag_cnt),
                     'names', (SELECT string_agg(e->>'name', ', ' ORDER BY ord)
                               FROM jsonb_array_elements(v_null_tag) WITH ORDINALITY t(e, ord) WHERE ord <= 5))) END,
            CASE WHEN v_null_tag_cnt > 5 THEN core.fn_ui_tpl('finance.advisor.dq_null_tag_more',
                 jsonb_build_object('n', core.fn_ui_num(v_null_tag_cnt - 5))) END,
            CASE WHEN jsonb_array_length(v_unmapped) > 0 THEN core.fn_ui_tpl('finance.advisor.dq_unmapped',
                 jsonb_build_object('n', core.fn_ui_num(jsonb_array_length(v_unmapped)))) END,
            -- Einzahl/Mehrzahl waehlt die DB (kein „(en)“ im Text); Mehrzahl-Liste nur mit Komma (Anfuehrungszeichen je Sprache)
            CASE WHEN cardinality(v_null_rate_accts) = 1 THEN core.fn_ui_tpl('finance.advisor.dq_null_rate',
                     jsonb_build_object('account', v_null_rate_accts[1]))
                 WHEN cardinality(v_null_rate_accts) > 1 THEN core.fn_ui_tpl('finance.advisor.dq_null_rate_many',
                     jsonb_build_object('accounts', array_to_string(v_null_rate_accts, ', '))) END);
        v_alerts := v_alerts || jsonb_build_object(
            'metric_key', 'data_quality',
            'kind',       'data_quality',
            'label',      'data_quality',
            'value',      v_null_tag_cnt + cardinality(v_null_rate_accts) + jsonb_array_length(v_unmapped),
            'msg',        v_dq_msg,
            -- latch_keys (Engine core.fn_advisor_review_evaluate): je ungetaggter Position
            -- ein Latch -> eine neue ungetaggte Position meldet erneut; ohne Engine-Unterstuetzung ignoriert
            'latch_keys', (SELECT COALESCE(jsonb_agg('null_tag:' || (e->>'holding_id')), '[]'::jsonb)
                           FROM jsonb_array_elements(v_null_tag) e) || v_null_rate_latch);
    END IF;

    -- ---------- Voll-Digest (Quartals-Review) ----------
    -- Rohwerte (Zahlen, ISO-Datum) — die Anzeige formatiert der Sender per Intl (nie to_char: lc_numeric).
    v_digest := jsonb_build_object(
        'plan_count',      (SELECT count(*)::int FROM core.fn_advisor_read_plan('finance') WHERE status = 'active'),
        'plan_version',    (SELECT version       FROM core.fn_advisor_read_plan('finance') WHERE status = 'active'),
        'plan_published',  (SELECT updated_at::date FROM core.fn_advisor_read_plan('finance') WHERE status = 'active'),
        -- Konsum / Tilgung / Pflicht / frei / Sparen / Kontoveraenderung getrennt (Ausgaben als ABS)
        'income',          round(v_cf.monthly_income, 2),
        'consumption',     round(abs(v_cf.monthly_consumption), 2),
        'principal',       round(abs(v_cf.monthly_principal), 2),
        'obligations',     round(abs(v_cf.monthly_obligations), 2),
        'everyday',        round(abs(v_ev.monthly_everyday), 2),
        'free',            round(v_free, 2),
        'saving',          round(abs(v_cf.monthly_saving), 2),
        'account_change',  round(v_chg, 2),
        'cash_total',      (SELECT round(COALESCE(sum(balance_eur), 0), 2) FROM finance.account_overview WHERE status = 'active' AND account_type IN ('cash', 'wallet')),
        'depot_book_value',(SELECT round(COALESCE(sum(book_value_eur), 0), 2) FROM finance.depot_holdings_overview),
        'debt_total',      (SELECT round(ABS(COALESCE(total_debt, 0)), 2) FROM finance.loan_summary),
        'triggers_armed',  (SELECT armed FROM core.fn_monitor_trigger_summary('finance')),
        'triggers_fired',  (SELECT fired FROM core.fn_monitor_trigger_summary('finance')));

    -- Digest als Zeilen-Struktur (Textkatalog): je Zeile ein tpl, ein Array von tpl (= eine Zeile, Teile mit
    -- Leerzeichen verbunden) oder null (= Leerzeile); der Sender rendert sie in der Sprache des Empfaengers.
    v_lines := CASE WHEN (v_digest->>'plan_count')::int = 0
                    THEN jsonb_build_array(core.fn_ui_tpl('finance.advisor.digest_title_none'), NULL,
                                           core.fn_ui_tpl('finance.advisor.digest_no_plan'))
                    ELSE jsonb_build_array(core.fn_ui_tpl('finance.advisor.digest_title', jsonb_build_object(
                             'version', v_digest->>'plan_version',
                             'date', core.fn_ui_date((v_digest->>'plan_published')::date))))
               END
        || jsonb_build_array(NULL, core.fn_ui_tpl('finance.advisor.digest_cashflow' || v_inflow, jsonb_build_object(
                   'income', core.fn_ui_money((v_digest->>'income')::numeric),
                   'consumption', core.fn_ui_money((v_digest->>'consumption')::numeric),
                   'principal', core.fn_ui_money((v_digest->>'principal')::numeric), 'everyday', core.fn_ui_money((v_digest->>'everyday')::numeric),
                   'free', core.fn_ui_money((v_digest->>'free')::numeric), 'saving', core.fn_ui_money((v_digest->>'saving')::numeric),
                   'account_change', core.fn_ui_money(v_chg, 'EUR', true), 'inflow', core.fn_ui_money(v_cf.monthly_from_investments))))
        || CASE WHEN v_basis_more IS NULL THEN '[]'::jsonb ELSE jsonb_build_array(v_basis_more) END || jsonb_build_array(
               core.fn_ui_tpl('finance.advisor.digest_cash' || CASE WHEN v_reserved > 0 THEN '_reserved' ELSE '' END, jsonb_build_object('value', core.fn_ui_money((v_digest->>'cash_total')::numeric), 'reserved', core.fn_ui_money(v_reserved))),
               core.fn_ui_tpl('finance.advisor.digest_depot', jsonb_build_object('value', core.fn_ui_money((v_digest->>'depot_book_value')::numeric))),
               core.fn_ui_tpl('finance.advisor.digest_debt', jsonb_build_object('value', core.fn_ui_money((v_digest->>'debt_total')::numeric))),
               NULL,
               core.fn_ui_tpl('finance.advisor.digest_goals'))
        -- Engpass-Reihung im Digest sichtbar — target_date ASC, priority ASC NULLS LAST, name als
        -- Tie-Breaker (deterministisch -> kein Flake bei gleichem Datum+priority).
        -- Ziel ohne Topf -> "nicht messbar" statt einer irrefuehrenden 0-%-Zeile.
        || COALESCE((SELECT jsonb_agg(CASE
                         -- Instandhaltungsruecklage: kein Ziel -> Stand + eingestellte Rate statt "x % von —"
                         -- (Rate aus maintenance_reserve_status, ein Join; ohne Kurs NULL -> "—", nie still 0)
                         -- Notreserve: gedeckt von Ziel aus fn_emergency_reserve_status (Ziel ggf. Monate x Ausgaben)
                         WHEN sgp.id = (v_es->>'goal_id')::int
                         THEN core.fn_ui_tpl('finance.advisor.digest_emergency_line', jsonb_build_object(
                                  'name', sgp.name, 'covered', core.fn_ui_money((v_es->>'covered_eur')::numeric),
                                  'target', core.fn_ui_money((v_es->>'target_eur')::numeric)))
                         WHEN m.goal_id IS NOT NULL
                         THEN core.fn_ui_tpl('finance.advisor.digest_maintenance_line', jsonb_build_object(
                                  'name', sgp.name, 'current', core.fn_ui_money(COALESCE(sgp.current_amount, 0)),
                                  'rate', core.fn_ui_money(m.running_monthly_eur)))
                         -- Kurs-Luecke: Stand ist Untergrenze -> „mindestens“, ohne Prozent und ohne Zusatz
                         -- (den Grund nennt der Daten-Hinweis im selben Digest, v_dq_msg unten)
                         WHEN sgp.progress_measurable AND sgp.has_fx_gap
                         THEN core.fn_ui_tpl('finance.advisor.digest_goal_line_fx_gap', jsonb_build_object(
                                  'name', sgp.name, 'current', core.fn_ui_money(COALESCE(sgp.current_amount, 0)),
                                  'target', core.fn_ui_money(sgp.target_amount)))
                         WHEN sgp.progress_measurable
                         THEN core.fn_ui_tpl('finance.advisor.digest_goal_line', jsonb_build_object(
                                  'name', sgp.name, 'pct', core.fn_ui_num(COALESCE(sgp.progress_percent, 0)),
                                  'current', core.fn_ui_money(COALESCE(sgp.current_amount, 0)),
                                  'target', core.fn_ui_money(sgp.target_amount)))
                         ELSE core.fn_ui_tpl('finance.advisor.digest_goal_line_unmeasurable', jsonb_build_object(
                                  'name', sgp.name, 'target', core.fn_ui_money(sgp.target_amount))) END
                       ORDER BY sgp.target_date, sgp.priority NULLS LAST, sgp.name)
                     FROM finance.savings_goal_progress sgp
                     LEFT JOIN finance.maintenance_reserve_status m ON m.goal_id = sgp.id
                     WHERE sgp.status = 'active'),
                    jsonb_build_array(core.fn_ui_tpl('finance.advisor.digest_no_goals')));

    -- Reserve-Aufschluesselung Cash/Depot je Konto ("wo liegt mein Ziel-Geld?") aus der
    -- savings_goal_reserve_breakdown-View, nur aktive Ziele (reserved_amount in EUR).
    SELECT jsonb_agg(core.fn_ui_tpl('finance.advisor.digest_reserve_line', jsonb_build_object(
               'goal', g.name, 'account', b.account_label, 'amount', core.fn_ui_money(b.reserved_amount),
               'source', jsonb_build_object('kind', 'enum', 'enum', 'finance.advisor.reserve_source', 'value', b.source)))
             ORDER BY g.name, b.source, b.account_name)
      INTO v_reserve_bd
    FROM finance.savings_goal_reserve_breakdown b
    JOIN finance.savings_goals g ON g.id = b.goal_id AND g.status = 'active';
    IF v_reserve_bd IS NOT NULL THEN
        v_lines := v_lines || jsonb_build_array(NULL, core.fn_ui_tpl('finance.advisor.digest_reserve_heading')) || v_reserve_bd;
    END IF;

    -- Rebalancing-Zusammenfassung (Marktwert): je handelbarem Block Ist vs. Soll.
    IF jsonb_array_length(v_reb) > 0 THEN
        v_lines := v_lines || jsonb_build_array(NULL, core.fn_ui_tpl('finance.advisor.digest_alloc_heading'))
            || (SELECT jsonb_agg(core.fn_ui_tpl(
                       'finance.advisor.digest_alloc_line' || CASE WHEN NOT (b->>'breach')::boolean THEN ''   -- breach ist bei Kurs-Luecke nie wahr
                            WHEN (b->>'actual_pct')::numeric = 0 AND b->>'key' <> 'cash' THEN '_empty' ELSE '_out' END,
                       jsonb_build_object('name', COALESCE(b->>'name', b->>'key'),
                                          'actual', core.fn_ui_num((b->>'actual_pct')::numeric, 1),
                                          'target', core.fn_ui_num((b->>'target_pct')::numeric, 1))))
                  FROM jsonb_array_elements(v_reb) b);
    END IF;
    -- handelbarer Wert ohne Plan-Block steht nicht im Drift-Nenner -> sichtbar machen
    IF jsonb_array_length(v_reb) > 0 AND COALESCE(v_outside, 0) > 0 THEN
        v_lines := v_lines || jsonb_build_array(core.fn_ui_tpl('finance.advisor.digest_alloc_outside',
                       jsonb_build_object('value', core.fn_ui_money(v_outside))));
    END IF;
    IF v_re_missing THEN
        v_lines := v_lines || jsonb_build_array(NULL, core.fn_ui_tpl('finance.advisor.digest_real_estate_value_missing'));
    END IF;
    IF v_price_stale THEN
        v_lines := v_lines || jsonb_build_array(NULL, core.fn_ui_tpl('finance.advisor.digest_price_stale'));
    END IF;
    -- P2P zaehlt zum Nennwert im FIRE-Topf (bewusste Wahl) -> Marktwert/Ausfallrisiko nicht beruecksichtigt
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(v_nwbc) c
               WHERE c->>'class' = 'p2p' AND COALESCE((c->>'value_eur')::numeric, 0) <> 0) THEN
        v_lines := v_lines || jsonb_build_array(NULL, core.fn_ui_tpl('finance.advisor.digest_p2p'));
    END IF;
    IF v_dq_msg IS NOT NULL OR v_dq_price IS NOT NULL THEN
        v_lines := v_lines || jsonb_build_array(NULL,
            COALESCE(v_dq_msg, jsonb_build_array(core.fn_ui_tpl('finance.advisor.dq_intro'))) || COALESCE(v_dq_price, '[]'::jsonb));
    END IF;
    v_lines := v_lines || jsonb_build_array(NULL, core.fn_ui_tpl('finance.advisor.digest_triggers' || CASE WHEN (v_digest->>'triggers_fired')::int > 0 THEN '_fired' ELSE '' END, jsonb_build_object(
                   'armed', core.fn_ui_num((v_digest->>'triggers_armed')::numeric),
                   'fired', core.fn_ui_num((v_digest->>'triggers_fired')::numeric))));

    v_digest := v_digest || jsonb_build_object('lines', v_lines);

    -- Wichtigkeit je Art, die Grenze je Nachricht liest sie in core.fn_advisor_alerts_cap.
    SELECT COALESCE(jsonb_agg(a || jsonb_build_object('priority', CASE
               WHEN a->>'kind' IN ('cashflow_coverage', 'account_coverage') THEN 100
               WHEN a->>'kind' IN ('reserve_coverage', 'reserve_coverage_depot', 'emergency_reserve') THEN 90
               WHEN a->>'kind' IN ('standing_order_ending', 'recurring_missing', 'savings_funding') THEN 80
               WHEN a->>'kind' IN ('savings_pace', 'savings_goal_derisk') THEN 70
               WHEN a->>'kind' = 'savings_squeeze' THEN 60
               WHEN a->>'kind' IN ('allocation_drift', 'target_portfolio') THEN 50
               WHEN a->>'kind' LIKE 'maintenance_reserve_%' THEN 40
               WHEN a->>'kind' IN ('savings_goal_reached', 'savings_goal_unmeasurable') THEN 30
               WHEN a->>'kind' IN ('staleness', 'statement_stale', 'plan_staleness', 'risk_profile_staleness', 'fx_rate_stale', 'plan_gaps') THEN 20
               WHEN a->>'kind' = 'data_quality' THEN 10
               ELSE 50 END)
               || CASE WHEN a->>'kind' IN ('maintenance_reserve_missing', 'maintenance_reserve_low', 'savings_goal_unmeasurable') THEN '{"acceptable": true}'::jsonb
                       WHEN a->>'kind' = 'savings_goal_derisk' THEN '{"accept_via": "bookkeeper"}'::jsonb ELSE '{}'::jsonb END ORDER BY ord), '[]'::jsonb)
      INTO v_alerts
      FROM jsonb_array_elements(v_alerts) WITH ORDINALITY t(a, ord);

    RETURN jsonb_build_object(
        'alerts', v_alerts,
        'digest', v_digest,
        'net_worth_by_class', v_nwbc,
        'rebalanceable_drift', v_reb,
        'non_rebalanceable_targets', v_non_reb,
        'advisories', jsonb_build_object(
            'unmapped',    v_unmapped,
            'null_tag',    v_null_tag,
            'null_price',  v_null_price,
            'null_rate',   v_null_rate,
            'price_as_of', v_price_asof,
            'price_stale', v_price_stale));
END;
$$;
