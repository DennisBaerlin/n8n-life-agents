-- ============================================================
-- fn_set_savings_goal (ATOMIC WRITE)
--   Aendert ein Sparziel (Zielbetrag/Datum/Status/Stammdaten). Partielles Update.
--   Raten-Neuberechnung: bei geaendertem target_amount oder
--   target_date (ein genannter Wert gleich dem gespeicherten aendert eine laufende Rate nicht) wird die monatliche Sparrate ueber Rest-Betrag / Rest-Zeit neu gerechnet
--   (nicht Gesamt/Gesamt). Rest = effektiver Zielbetrag - bereits gespart
--   (finance_savings_goal_progress.current_amount); Rest-Monate ab heute bis Zieldatum.
--   Die neu berechnete Rate gilt ab dem naechsten offenen Termin (fn_change_owned_recurring: in place, solange noch nichts
--   faellig oder erledigt war, sonst ein neues Glied; schon faellige Termine behalten ihren Betrag); sie wird auf
--   den Cent aufgerundet (sonst erreichen die Raten das Ziel um Cents nicht).
--   STATUS: completed/cancelled -> {ok:false} mit Verweis auf close_savings_goal (nur dort greift das Close-Gate
--   "Reserve ~0 oder force"). active -> rp 'active'; ist die Rate beendet
--   (valid_to <= heute, nach close_savings_goal) -> Folge-rp ab heute (fn_reopen_recurring_payment), Ziel zeigt auf sie.
--   Wieder geoeffnet: das Ziel bekommt je Konto hoechstens das noch freie Geld (fn_goal_reopen_cut); weniger als vorher ->
--   Rueckgabe reopened_amount, previous_amount, required_monthly_rate und Kartenzeile, die Rate bleibt.
--   Eingabe jsonb: goal_id (im n8n aufgeloest), name, target_amount, target_date (auch relativ), status, replace_transfer (opt),
--   beneficiary_person_id (Slug; leer=unveraendert), reserve_account_id (opt, Reserve-Topf
--   aendern -> rate.target_account_id; alte getaggte Buchungen bleiben dem Ziel zugeordnet),
--   priority (opt, kleiner = wichtiger; leer=unveraendert), notes,
--   link_savings_plan_name (opt, einen Sparplan diesem Ziel zuordnen -> savings_plans.
--   savings_goal_id), unlink_savings_plan_name (opt, einen Sparplan vom Ziel loesen -> NULL;
--   nur wenn er an dieses Ziel gebunden ist). Ein Ziel hat 0..N Sparplaene (+ <=1 Cash-Rate); je Aufruf wird
--   ein Plan ver-/entknuepft. Die Quellen-Validierung laeuft vor jedem Write -> {ok:false} bleibt write-frei.
--   stop_funders (opt bool, Lebenszyklus "erreicht" -> alle Beitraege stoppen via
--   fn_stop_savings_goal_funders; Cash-Rate + verknuepfte Sparplaene paused, Ziel + Reserve unberuehrt).
--   Weitere optionale Keys: account_id (Abbuchungskonto einer neuen Rate), schedule_day_of_month (dazu), kind (nur
--   goal -> emergency_reserve), target_months, monthly_savings_rate, depot_risk_accepted, depot_risk_shown (an
--   fn_goal_depot_risk_fold durchgereicht), chat_id (fuer den Squeeze-Hinweis).
--   Ziele ohne Rate: ein gedecktes Ziel (Rest <= 0) darf Datum/Betrag aendern ->
--   ok, covered=true, die Rate bleibt unveraendert (kein Rest, nichts neu zu rechnen). Laeuft keine Rate und bleibt
--   ein Rest: ist die Rate nur gestoppt, wird der neue Betrag vorgemerkt (code no_rate_running, kein new_monthly_rate, kein
--   Bank-Hinweis; status active startet sie damit wieder); sonst mit account_id (Abbuchungskonto) legt die fn die Rate an (Umbuchung in reserve_account_id bzw. den
--   abgeleiteten Topf = saldo-basiertes Konto mit dem groessten Anteil des Ziels); ohne -> ok mit code no_rate_running
--   + required_monthly_rate. Finanziert ein aktiver
--   Sparplan das Ziel, gibt es nur required_monthly_rate (keine eigene Rate).
--   Bestehender Dauerauftrag (wie fn_create_savings_goal): fliesst vom Abbuchungskonto schon ein
--   freistehender Dauerauftrag in den Topf (fn_goal_transfer_candidates) -> ohne replace_transfer {ok:false,
--   code:'existing_transfer', transfers}; replace_transfer=true -> die neue Rate fuehrt ihn fort (sein Monatsbetrag, Tag,
--   naechster Termin; er endet dann, fn_goal_end_transfer; Entscheidung fn_goal_transfer_choice), Rueckgabe replaced_transfer_id + required_monthly_rate
--   (falls abweichend) + card_lines (Hinweis); false -> zusaetzliche Rate; nicht monatlich -> code transfer_not_monthly.
--   Instandhaltungsruecklage (real_estate_id gesetzt): kein Ziel/Datum -> target_amount, target_date und
--   link_savings_plan_name -> {ok:false}; der einzige Hebel ist monthly_savings_rate (opt, nur hier erlaubt; an einem
--   Ziel mit Datum -> {ok:false}, dort folgt die Rate aus Betrag und Datum). Laeuft eine Rate -> Aenderung ueber
--   fn_change_owned_recurring (Korrektur in place oder Split ab dem naechsten Termin, Historie bleibt). Keine Rate: mit
--   account_id wird eine angelegt (genannte Rate, sonst die Empfehlung nach II. BV; Dauerauftrags-Entscheidung wie
--   oben), ohne -> code no_rate_running + required_monthly_rate. Reaktivieren, waehrend die Immobilie schon eine aktive
--   Ruecklage hat -> {ok:false, code:'reserve_exists'} (Partial-UNIQUE als Backstop).
--   Notreserve (kind emergency_reserve): wie die Instandhaltungsruecklage kein Datum, kein Sparplan, Hebel
--   monthly_savings_rate; Ziel = target_amount oder target_months (eines setzt das andere zurueck, Form-CHECK). Topf und
--   neue Rate nur auf Geld-Konten (fn_emergency_reserve_account_ok: aktives Geld-Konto, kein Kinderkonto). Umwidmen: kind=emergency_reserve an einem Sparziel
--   (goal) macht es zur Notreserve (Datum entfaellt, Betrag bleibt, sofern nicht target_months genannt; Rate laeuft weiter);
--   nur ohne andere aktive Notreserve (code reserve_exists), ohne verknuepften Sparplan und ohne Geld ausserhalb von
--   Geld-Konten. Andere Art-Wechsel -> {ok:false} (Trigger trg_savings_goal_kind_fixed = Backstop).
--   Sparziel im Depot kurz vor dem Termin: depot_risk_accepted (opt) true = "das bleibt so" (Warnkarte +
--   Stempel nach dem Tipp; nichts zu bestaetigen -> code no_depot_risk, schon bestaetigt -> code already_accepted),
--   false = "erinnere mich wieder" (Eintrag revoke, Hinweis goal_depot_risk_revoked; ohne gueltige Entscheidung -> code
--   no_depot_risk_decision); zusammen mit Datum, Sparplan-Link oder Status -> code depot_risk_alone. Datum vorgezogen, Sparplan verknuepft oder wieder geoeffnet -> ebenfalls
--   fn_goal_depot_risk_fold (card_lines, card_approve_key, effective.depot_risk_shown, depot_risk.reminder_month).
--   RUECKGABE: {ok:true, goal_id, recurring_payment_id, new_monthly_rate (nur wenn eine Rate gesetzt/angelegt wurde),
--   covered?, required_monthly_rate?, code?, note? (bei no_rate_running bzw. covered_rate_running), effective,
--   linked_savings_plan_id, paused_cash_rate, paused_plan_count, converted_to? (bei Umwidmung), emergency_reserve?
--   (Status der Notreserve), replaced_transfer_id?, card_lines?}
--   (card_lines u. a. Bank-Hinweis fn_bank_note_recorded: neue Rate bank_setup, stop_funders bank_stop auch fuer
--   verknuepfte Sparplaene, Rate/Topf/Fortsetzen bank_change; schreibt je Kette einen offenen Bank-Punkt in
--   finance.bank_todos, bank_stop setzt zusaetzlich den Merker finance:bank_end ueber fn_bank_stop_note_told) + optional
--   savings_squeeze (fn_savings_squeeze_fold, nur bei Raten-Aenderung: neu gerechnet, angelegt, reaktiviert, Topf
--   gewechselt, Beitraege gestoppt) (Post-State-Vertrag: kein Echo der Eingabe reserve_account_id). Korrigierbar
--   (unlesbare Zahl (fn_resolve_numeric_inputs), target<=0, Zieldatum nicht in der Zukunft, reserve==funding, Reserve-Konto kein aktives saldo-basiertes Konto,
--   Topf fuer eine neue Rate fehlt, neue oder neu zu rechnende Rate von einem Fremdwaehrungskonto (code rate_currency), Status completed/cancelled (-> close_savings_goal), Sparplan nicht gefunden/
--   mehrdeutig, link eines schon an ein anderes Ziel gebundenen Plans (kein stilles Umhaengen), unlink eines
--   nicht-gebundenen Plans, unbekannter status) -> {ok:false}. RAISE bei unbekannter goal_id und wenn das Reaktivieren
--   der beendeten Rate (fn_reopen_recurring_payment) scheitert.
--   handoff_task_id (optional): Eintrag einer vereinbarten Plan-Aufgabe -> finance.fn_with_handoff (Pruefung, Abschluss
--   im selben Write, Kartenzeile core.hitl.handoff_note).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_savings_goal(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_id        INT     := (p->>'goal_id')::int;
    v_target    NUMERIC := finance.fn_parse_numeric_or_null(p, 'target_amount', true);
    v_tdate     DATE;
    v_status    finance.goal_status;   -- Cast erst nach dem Enum-Guard
    v_reason    TEXT    := finance.fn_enum_reason('finance.goal_status'::regtype, p->>'status', 'status');
    v_reserve   INT     := NULLIF(p->>'reserve_account_id', '')::int;  -- Reserve-Topf aendern (rate.target_account_id)
    v_funding_reason TEXT;   -- fn_goal_reserve_reason (eine Adresse fuer die Topf-Regeln)
    v_row       finance.savings_goals%ROWTYPE;
    v_saved     NUMERIC;
    v_eff_target NUMERIC;
    v_eff_tdate  DATE;
    v_months    INT;
    v_rate      NUMERIC;
    v_recompute BOOLEAN;
    v_link_name   TEXT := NULLIF(p->>'link_savings_plan_name', '');     -- Sparplan zuordnen
    v_unlink_name TEXT := NULLIF(p->>'unlink_savings_plan_name', '');   -- Sparplan loesen
    v_plan_check  JSONB; -- fn_goal_plan_link_check
    v_link_plan   INT;   -- validierte Plan-ID zum Verknuepfen (Apply nach den Goal-Writes)
    v_unlink_plan INT;   -- validierte Plan-ID zum Loesen
    v_touched_plan INT;  -- zuletzt ver-/entknuepfter Plan (Return-Handle)
    v_stop_funders BOOLEAN := COALESCE(NULLIF(p->>'stop_funders', '')::boolean, false);  -- alle Beitraege stoppen
    v_stop_res    jsonb;
    v_reopen      jsonb;   -- Folge-rp bei Reaktivierung einer beendeten Rate
    v_dates       JSONB;
    v_new_acct    INT     := NULLIF(p->>'account_id', '')::int;   -- Abbuchungskonto fuer eine neue Rate
    v_covered     BOOLEAN := false;
    v_need        NUMERIC;   -- noetige Rate auf dem Rest (auch ohne laufende Rate)
    v_new_pot     INT;       -- Topf einer neu angelegten Rate
    v_new_rp      INT;
    v_bank        jsonb := '[]'::jsonb;   -- Bank-Hinweise (fn_bank_setup_note) fuer die Karte
    v_pot_before  INT;       -- Topf der Rate vor dem Write (Bank-Hinweis nur bei echtem Topfwechsel)
    v_first       DATE;
    v_code        TEXT;
    v_has_plan    BOOLEAN;
    v_replace     BOOLEAN := CASE lower(btrim(COALESCE(p->>'replace_transfer', '')))
                                  WHEN 'true' THEN true WHEN 'false' THEN false END;
    v_cands       JSONB;
    v_old         JSONB;     -- fortgefuehrter Dauerauftrag (fn_goal_transfer_candidates)
    v_old_id      INT;
    v_dom         SMALLINT;
    v_mrate       NUMERIC := finance.fn_parse_numeric_or_null(p, 'monthly_savings_rate', true);   -- nur Ruecklagen (Instandhaltung, Notreserve)
    v_rec        JSONB;
    v_chg         JSONB;     -- fn_change_owned_recurring
    v_rate_change NUMERIC;   -- neue Rate einer laufenden Ruecklagen-Rate
    v_kind        finance.savings_goal_kind;   -- wirksame Art (nach einer Umwidmung goal -> emergency_reserve)
    v_tmonths     NUMERIC := finance.fn_parse_numeric_or_null(p, 'target_months', false);   -- nur Notreserve
    v_convert     BOOLEAN := false;
    v_risk_flag   TEXT    := lower(btrim(COALESCE(p->>'depot_risk_accepted', '')));   -- true = das bleibt so, false = erinnere mich wieder
    v_ccy         JSONB;     -- fn_goal_rate_currency_reject
    v_cut         JSONB;     -- fn_goal_reopen_cut (nur beim Wieder-Oeffnen)
    v_reduced     BOOLEAN := false;
    v_dormant     BOOLEAN := false;   -- die Rate des Ziels ist gestoppt und bleibt es
    v_risk        RECORD;
    v_fold        JSONB;
    v_revoke      BOOLEAN := false;
    v_ret         JSONB;
BEGIN
    -- Vereinbarte Plan-Aufgabe (Uebergabe Berater -> Buchhalter): pruefen, schreiben, abschliessen in einer Transaktion
    IF NULLIF(btrim(COALESCE(p->>'handoff_task_id', '')), '') IS NOT NULL THEN
        RETURN finance.fn_with_handoff('finance.fn_set_savings_goal(jsonb)'::regprocedure, p);
    END IF;
    -- relative Datumsangabe ("in 2 years") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}; unlesbare Zahl -> {ok:false}
    v_dates := finance.fn_resolve_inputs(core.fn_resolve_input_dates(p, ARRAY['target_date']), ARRAY['target_amount', 'monthly_savings_rate'], ARRAY['target_months']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_tdate := NULLIF(p->>'target_date', '')::date;
    SELECT * INTO v_row FROM finance.savings_goals WHERE id = v_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Savings goal % not found.', v_id;
    END IF;
    IF v_reason IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', v_reason);
    END IF;
    v_status := NULLIF(p->>'status', '')::finance.goal_status;

    -- Abschluss nur ueber close_savings_goal (dort das Gate Reserve ~0 oder force)
    IF v_status IN ('completed', 'cancelled') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'A savings goal is completed or cancelled with close_savings_goal (it checks the remaining '
                   || 'reserve first), not by changing its status.');
    END IF;

    -- Bewusste Risiko-Entscheidung (write-frei geprueft): true = "das bleibt so" (Karte mit Warnung, Stempel nach
    -- dem Tipp ueber fn_goal_depot_risk_fold p_force), false = "erinnere mich wieder" (Eintrag revoke, nie loeschen).
    IF v_risk_flag NOT IN ('', 'true', 'false') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'depot_risk_accepted must be true or false.');
    END IF;
    IF v_risk_flag <> '' THEN
        SELECT * INTO v_risk FROM finance.fn_savings_goal_derisk_status(v_id) x WHERE x.goal_id = v_id;
        IF v_risk_flag = 'true' THEN
            IF NOT FOUND OR NOT v_risk.in_window THEN
                RETURN jsonb_build_object('ok', false, 'code', 'no_depot_risk',
                    'reason', 'Savings goal "' || v_row.name || '" has no depot money or savings plan close to its target date - there is no risk to accept.');
            END IF;
            IF v_risk.accepted THEN
                RETURN jsonb_build_object('ok', false, 'code', 'already_accepted',
                    'reason', 'The user already decided to keep the depot money of savings goal "' || v_row.name || '" - nothing to confirm again.');
            END IF;
        ELSE
            -- Aufheben allein: zusammen mit einer Aenderung, die selbst eine Warnkarte ausloest, zeigte die Karte sonst
            -- entweder die Warnung samt Risiko-Knopf oder nur den Aufheben-Hinweis.
            IF v_tdate IS NOT NULL OR NULLIF(p->>'link_savings_plan_name', '') IS NOT NULL OR NULLIF(p->>'status', '') IS NOT NULL THEN
                RETURN jsonb_build_object('ok', false, 'code', 'depot_risk_alone',
                    'reason', 'Turning the reminders back on must be its own change - call once with only depot_risk_accepted=false, then make the other change.');
            END IF;
            IF NOT FOUND OR NOT v_risk.accepted THEN
                RETURN jsonb_build_object('ok', false, 'code', 'no_depot_risk_decision',
                    'reason', 'There is no valid decision to keep the depot money of savings goal "' || v_row.name || '" - the advisor already reminds as usual.');
            END IF;
            v_revoke := true;
        END IF;
    END IF;

    -- Art + Umwidmung: nur goal -> emergency_reserve, nur unter den Notreserve-Regeln (write-frei geprueft)
    v_kind := v_row.kind;
    IF NULLIF(p->>'kind', '') IS NOT NULL AND p->>'kind' <> v_row.kind::text THEN
        IF NOT (v_row.kind = 'goal' AND p->>'kind' = 'emergency_reserve') THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Only a normal savings goal can be turned into the emergency reserve; other kind changes are not possible.');
        END IF;
        IF EXISTS (SELECT 1 FROM finance.savings_goals WHERE kind = 'emergency_reserve' AND status = 'active' AND id <> v_id) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'reserve_exists',
                'reason', 'There already is an active emergency reserve - change that one instead.');
        END IF;
        IF EXISTS (SELECT 1 FROM finance.savings_plans WHERE savings_goal_id = v_id) THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'This goal is funded by a savings plan into a depot - an emergency reserve lies on cash accounts only. Unlink the savings plan first.');
        END IF;
        IF EXISTS (SELECT 1 FROM finance.savings_goal_account_share s WHERE s.goal_id = v_id AND s.share_eur <> 0
                      AND NOT finance.fn_emergency_reserve_account_ok(s.account_id)) THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Part of this goal''s money lies on a depot, fixed-deposit or P2P account - an emergency reserve may only lie on cash/Tagesgeld accounts. Move or release that part first.');
        END IF;
        -- auch die laufende Rate: fliesst sie in einen Nicht-Geld-Topf, waere das Geld fuer die Notreserve unsichtbar
        IF EXISTS (SELECT 1 FROM finance.recurring_payments r JOIN finance.accounts ta ON ta.id = r.target_account_id
                    WHERE r.id IN (SELECT finance.fn_recurring_lineage(v_row.recurring_payment_id))
                      AND NOT finance.fn_emergency_reserve_account_ok(ta.id)) THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The monthly rate of this goal goes into a fixed-deposit or P2P account - an emergency reserve lies on cash/Tagesgeld accounts only. Move the savings account first (reserve_account_name), then turn it into the emergency reserve.');
        END IF;
        v_kind := 'emergency_reserve';
        v_convert := true;
    END IF;
    IF v_tmonths IS NOT NULL AND v_kind <> 'emergency_reserve' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'target_months only applies to the emergency reserve.');
    END IF;
    IF v_tmonths IS NOT NULL AND v_tmonths <= 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'target_months must be a positive number, got ' || v_tmonths || '.');
    END IF;
    IF v_kind = 'emergency_reserve' AND v_tmonths IS NOT NULL AND v_target IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'conflicting_input',
            'reason', 'The emergency reserve target is either a fixed amount (target_amount) or months of expenses (target_months) - not both.');
    END IF;
    IF v_kind = 'emergency_reserve' AND v_reserve IS NOT NULL
       AND NOT finance.fn_emergency_reserve_account_ok(v_reserve) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'Emergency reserve money lies on an active cash/Tagesgeld account of the parents (available at once, deposit-insured) - not on a fixed deposit, P2P, depot or a child''s account.');
    END IF;

    -- Ruecklagen (Instandhaltung, Notreserve): Form-Regeln + der Raten-Hebel (vor jeder Neuberechnung, write-frei)
    IF v_kind <> 'goal' THEN
        IF (v_kind = 'maintenance_reserve' AND v_target IS NOT NULL) OR v_tdate IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', CASE WHEN v_kind = 'maintenance_reserve'
                    THEN 'A maintenance reserve has no target amount and no target date. To change how much goes into it, '
                         || 'pass monthly_savings_rate.'
                    ELSE 'The emergency reserve has no target date (it is kept permanently). Change its target with target_amount '
                         || 'or target_months, and how much goes into it with monthly_savings_rate.' END);
        END IF;
        IF v_link_name IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'A reserve is saved on a cash/Tagesgeld account (maintenance reserve also fixed deposit or P2P), not by a savings plan into a depot.');
        END IF;
        IF v_status = 'active' AND v_row.status <> 'active' AND EXISTS (SELECT 1 FROM finance.savings_goals g
                WHERE g.status = 'active' AND g.id <> v_id
                  AND ((v_kind = 'maintenance_reserve' AND g.real_estate_id = v_row.real_estate_id)
                    OR (v_kind = 'emergency_reserve' AND g.kind = 'emergency_reserve'))) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'reserve_exists',
                'reason', CASE WHEN v_kind = 'maintenance_reserve'
                    THEN 'The property already has another active maintenance reserve - change that one instead of re-opening this one.'
                    ELSE 'There already is another active emergency reserve - change that one instead of re-opening this one.' END);
        END IF;
        IF v_mrate IS NOT NULL AND v_mrate < 0 THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'Monthly savings rate cannot be negative, got ' || v_mrate || '.');
        END IF;
        IF v_row.recurring_payment_id IS NOT NULL THEN
            IF v_mrate = 0 THEN
                RETURN jsonb_build_object('ok', false,
                    'reason', 'To stop paying into the reserve, pass stop_funders=true (the money stays earmarked).');
            END IF;
            v_rate_change := v_mrate;
            IF v_mrate IS NOT NULL THEN
                v_ccy := finance.fn_goal_rate_currency_reject((SELECT r.account_id FROM finance.recurring_payments r WHERE r.id = v_row.recurring_payment_id), true);
                IF v_ccy IS NOT NULL THEN RETURN v_ccy; END IF;
            END IF;
        ELSIF v_mrate IS NOT NULL OR v_new_acct IS NOT NULL THEN
            IF v_mrate IS NULL AND v_kind = 'emergency_reserve' THEN
                RETURN jsonb_build_object('ok', false,
                    'reason', 'Name the monthly amount for the emergency reserve (monthly_savings_rate) together with the debit account.');
            END IF;
            IF v_mrate IS NULL THEN
                v_rec := finance.fn_maintenance_reserve_rate(v_row.real_estate_id);
                IF (v_rec->>'ok')::boolean IS DISTINCT FROM true THEN
                    RETURN v_rec;
                END IF;
            END IF;
            v_need := NULLIF(COALESCE(v_mrate, (v_rec->>'monthly_eur')::numeric), 0);  -- 0 = keine Rate
        END IF;
    ELSIF v_mrate IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'For a savings goal with a target date the monthly rate follows from the target amount and date - '
                   || 'change those instead (monthly_savings_rate is only for a maintenance or emergency reserve).');
    END IF;

    IF v_target IS NOT NULL AND v_target <= 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'Target amount must be a positive number, got ' || v_target || '.');
    END IF;

    -- Reserve-Topf setzen/aendern -> die Sparrate wird (kuenftig) eine Umbuchung in diesen Topf.
    -- Guard reserve<>funding (funding = recurring_payments.account_id, die Soll-Quelle), Wortlaut wie create.
    -- Alte getaggte Buchungen bleiben unberuehrt (nur kuenftiges Routing der Rate aendert sich).
    IF v_reserve IS NOT NULL THEN
        -- Gleiche Regel wie fn_create_savings_goal und das Umschichten (fn_goal_reserve_reason, die eine Adresse):
        -- aktives saldo-basiertes Konto, Ziel mit Sparrate, Topf <> Abbuchungskonto. Ohne laufende Rate, aber mit
        -- account_id (die Rate entsteht hier): nur die Konto-Regel gegen das neue Abbuchungskonto.
        v_funding_reason := CASE WHEN v_row.recurring_payment_id IS NULL AND v_new_acct IS NOT NULL
                                 THEN finance.fn_goal_reserve_account_reason(v_reserve, v_new_acct)
                                 ELSE finance.fn_goal_reserve_reason(v_id, v_reserve) END;
        IF v_funding_reason IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_funding_reason);
        END IF;
    END IF;

    v_recompute  := (v_target IS NOT NULL OR v_tdate IS NOT NULL);
    v_eff_target := COALESCE(v_target, v_row.target_amount);
    v_eff_tdate  := COALESCE(v_tdate, v_row.target_date);
    v_rate := NULL;

    -- Wieder oeffnen: je Konto hoechstens das Geld, das noch frei ist (gebucht erst, wenn nichts mehr ablehnt). Nach
    -- einer Kuerzung wird die noetige Rate mitgerechnet und genannt, die laufende bleibt.
    IF v_status = 'active' AND v_row.status IS DISTINCT FROM 'active' THEN
        v_cut     := finance.fn_goal_reopen_cut(v_id);
        v_reduced := (v_cut->>'after_eur')::numeric < (v_cut->>'before_eur')::numeric;
    END IF;

    IF v_kind = 'goal' AND (v_recompute OR (v_row.recurring_payment_id IS NULL AND v_new_acct IS NOT NULL)
                            OR (v_reduced AND v_eff_tdate > CURRENT_DATE)) THEN
        IF v_eff_tdate <= CURRENT_DATE THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Target date (' || v_eff_tdate || ') must be in the future to recompute a monthly rate.');
        END IF;
        SELECT current_amount INTO v_saved FROM finance.savings_goal_progress WHERE id = v_id;
        v_saved := COALESCE(v_saved, 0) + COALESCE((v_cut->>'delta_eur')::numeric, 0);
        IF v_eff_target - v_saved <= 0 THEN
            v_covered := true;   -- gedeckt: Datum/Betrag aendern ist ok, eine Rate gibt es nicht neu zu rechnen
        -- Laeuft schon eine Rate, rechnet nur ein abweichender Wert neu: dieselbe Eingabe darf eine vom Nutzer genannte
        -- Rate nicht veraendern. Eine gestoppte oder beendete Rate laeuft nicht: dort wird ueber die Rest-Termine gerechnet.
        ELSIF v_row.recurring_payment_id IS NULL OR v_reduced
              OR NOT EXISTS (SELECT 1 FROM finance.recurring_payments r
                              WHERE r.id = v_row.recurring_payment_id AND r.status = 'active'
                                AND (r.valid_to IS NULL OR r.valid_to > CURRENT_DATE))
              OR (v_target IS NOT NULL AND v_target IS DISTINCT FROM v_row.target_amount)
              OR (v_tdate  IS NOT NULL AND v_tdate  IS DISTINCT FROM v_row.target_date) THEN
            -- Rest / offene Termine bis einschliesslich Zieldatum: Raster der laufenden Rate ab ihrem Start, gebuchte zaehlen nicht.
            IF v_row.recurring_payment_id IS NOT NULL THEN
                SELECT count(*) INTO v_months
                FROM finance.recurring_payments r
                CROSS JOIN LATERAL finance.fn_schedule_occurrences(r.first_payment_date, r.schedule_interval, r.schedule_unit,
                         r.schedule_day_of_month, r.schedule_days_of_month, GREATEST(core.fn_today(), r.valid_from), v_eff_tdate) d
                WHERE r.id = v_row.recurring_payment_id
                  AND NOT EXISTS (SELECT 1 FROM finance.transactions t WHERE t.recurring_due_date = d
                                    AND t.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(r.id)));
            ELSE
                SELECT count(*) INTO v_months
                FROM finance.fn_schedule_occurrences(core.fn_today(), 1, 'month', NULLIF(p->>'schedule_day_of_month', '')::smallint,
                         NULL, core.fn_today(), v_eff_tdate) d;
            END IF;
            IF v_months > 0 THEN
                v_need := CEIL((v_eff_target - v_saved) / v_months * 100) / 100;
            ELSIF v_recompute OR v_new_acct IS NOT NULL THEN
                RETURN jsonb_build_object('ok', false,
                    'reason', 'No payment of this savings rate falls on or before the target date (' || v_eff_tdate || ') - ask the user for a later target date.');
            END IF;
        END IF;
    END IF;

    -- Wer bezahlt den Rest? Laufende Rate -> sie wird angepasst. Keine Rate: Sparplan (nur Info), neues Abbuchungskonto
    -- (Rate anlegen; Topf vorab validieren -> {ok:false} bleibt write-frei) oder Hinweis no_rate_running.
    IF v_need IS NOT NULL THEN
        -- "laeuft gerade" nur ueber active_recurring_payments (nie payment_status roh, .claude/rules/sql.md)
        v_has_plan := EXISTS (SELECT 1 FROM finance.savings_plans sp
                              JOIN finance.active_recurring_payments a ON a.id = sp.recurring_payment_id
                              WHERE sp.savings_goal_id = v_id);
        IF v_row.recurring_payment_id IS NOT NULL THEN
            -- Gestoppte Rate: der Betrag wird fuer den Neustart vorgemerkt, es laeuft aber keine neue Rate.
            v_dormant := v_status IS DISTINCT FROM 'active' AND finance.fn_recurring_chain_ended(v_row.recurring_payment_id, CURRENT_DATE);
            v_ccy := finance.fn_goal_rate_currency_reject((SELECT r.account_id FROM finance.recurring_payments r WHERE r.id = v_row.recurring_payment_id), true);
            IF v_recompute AND v_ccy IS NULL THEN
                v_rate := v_need;
            ELSIF v_recompute AND NOT v_dormant THEN
                RETURN v_ccy;
            END IF;
            IF v_dormant AND NOT v_has_plan THEN
                v_code := 'no_rate_running';
            END IF;
        ELSE
            IF NOT v_has_plan AND v_new_acct IS NOT NULL THEN
                v_new_pot := COALESCE(v_reserve,
                    (SELECT r.account_id FROM finance.fn_goal_reserve_accounts(v_id) r
                      ORDER BY r.share DESC, r.account_id LIMIT 1));
                IF v_new_pot IS NULL THEN
                    RETURN jsonb_build_object('ok', false,
                        'reason', 'Name the savings account the new monthly rate goes to (reserve_account_name: a cash/Tagesgeld, '
                               || 'fixed-deposit or P2P account) - this goal has no money on such an account yet.');
                END IF;
                v_funding_reason := finance.fn_goal_reserve_account_reason(v_new_pot, v_new_acct);
                IF v_funding_reason IS NULL AND v_kind = 'emergency_reserve'
                   AND NOT finance.fn_emergency_reserve_account_ok(v_new_pot) THEN
                    v_funding_reason := 'Emergency reserve money lies on a cash/Tagesgeld account - name such an account as reserve_account_name.';
                END IF;
                IF v_funding_reason IS NULL AND NOT EXISTS (SELECT 1 FROM finance.accounts WHERE id = v_new_acct AND status = 'active') THEN
                    v_funding_reason := 'The funding (debit) account must be an active account.';
                END IF;
                IF v_funding_reason IS NOT NULL THEN
                    RETURN jsonb_build_object('ok', false, 'reason', v_funding_reason);
                END IF;
                v_ccy := finance.fn_goal_rate_currency_reject(v_new_acct);
                IF v_ccy IS NOT NULL THEN RETURN v_ccy; END IF;
                v_rate := v_need;
                -- Bestehender Dauerauftrag vom Abbuchungskonto in den Topf: dieselbe Entscheidung wie beim Anlegen (Kopf).
                v_cands := finance.fn_goal_transfer_choice(v_new_pot, v_new_acct, v_replace);
                IF (v_cands->>'ok')::boolean IS DISTINCT FROM true THEN
                    RETURN v_cands;
                END IF;
                IF jsonb_typeof(v_cands->'transfer') = 'object' THEN
                    v_old  := v_cands->'transfer';
                    v_rate := (v_old->>'monthly_amount')::numeric;
                END IF;
            ELSIF NOT v_has_plan THEN
                v_code := 'no_rate_running';
            END IF;
        END IF;
    END IF;

    -- Quellen-Verknuepfung validieren (vor jedem Write -> {ok:false} bleibt write-frei/atomar).
    IF v_link_name IS NOT NULL OR v_unlink_name IS NOT NULL THEN
        v_plan_check := finance.fn_goal_plan_link_check(v_id, v_link_name, v_unlink_name);
        IF (v_plan_check->>'ok')::boolean IS DISTINCT FROM true THEN
            RETURN v_plan_check;
        END IF;
        v_link_plan   := (v_plan_check->>'link_plan_id')::int;
        v_unlink_plan := (v_plan_check->>'unlink_plan_id')::int;
    END IF;

    -- Instandhaltungsruecklage: laufende Rate aendern (vor allen anderen Writes; ok:false der Split-Guards bleibt write-frei)
    IF v_rate_change IS NOT NULL THEN
        -- gestoppte/beendete Rate (stop_funders, Close) -> erst ab heute als Folge-Zeile reaktivieren, dann den Betrag
        -- setzen (sonst aenderte sich nur der Betrag einer pausierten Zeile und nichts flosse mehr ein)
        IF finance.fn_recurring_chain_ended(v_row.recurring_payment_id, CURRENT_DATE) THEN
            v_reopen := finance.fn_reopen_recurring_payment(v_row.recurring_payment_id, CURRENT_DATE);
            IF (v_reopen->>'ok')::boolean IS DISTINCT FROM true THEN
                RETURN v_reopen;
            END IF;
            v_row.recurring_payment_id := (v_reopen->>'recurring_payment_id')::int;
        END IF;
        v_chg := finance.fn_change_owned_recurring(v_row.recurring_payment_id, NULL, -v_rate_change, NULL, NULL, NULL);
        IF (v_chg->>'ok')::boolean IS DISTINCT FROM true THEN
            RETURN v_chg;
        END IF;
        v_row.recurring_payment_id := (v_chg->>'recurring_payment_id')::int;
    END IF;

    INSERT INTO finance.savings_goal_reserve_entries (savings_goal_id, account_id, delta_native, currency, value_date, kind)
    SELECT v_id, (c->>'account_id')::int, (c->>'delta')::numeric, c->>'currency', core.fn_today(), 'manual'
    FROM jsonb_array_elements(v_cut->'rows') c;

    UPDATE finance.savings_goals SET
        name          = COALESCE(NULLIF(p->>'name', ''), name),
        -- Notreserve: Betrag oder Monate (eines setzt das andere zurueck); Umwidmung: Datum entfaellt, Art wechselt
        target_amount = CASE WHEN v_kind = 'emergency_reserve' AND v_tmonths IS NOT NULL THEN NULL
                             ELSE COALESCE(v_target, target_amount) END,
        target_months = CASE WHEN v_kind = 'emergency_reserve' AND v_target IS NOT NULL THEN NULL
                             ELSE COALESCE(v_tmonths, target_months) END,
        target_date   = CASE WHEN v_kind = 'emergency_reserve' THEN NULL ELSE COALESCE(v_tdate, target_date) END,
        kind          = v_kind,
        status        = COALESCE(v_status, status),
        priority      = COALESCE(NULLIF(p->>'priority', '')::smallint, priority),  -- Engpass-Reihung; leer=unveraendert
        beneficiary_person_id = COALESCE(NULLIF(p->>'beneficiary_person_id', ''), beneficiary_person_id),  -- Slug; leer=unveraendert
        notes         = COALESCE(NULLIF(p->>'notes', ''), notes)
    WHERE id = v_id;

    -- Namenskopie 'Sparrate <Name>' an der Raten-Kette mitfuehren (fn_rename_owned_recurring).
    PERFORM finance.fn_rename_owned_recurring(v_row.recurring_payment_id, 'Sparrate', v_row.name, NULLIF(p->>'name', ''));

    SELECT r.target_account_id INTO v_pot_before FROM finance.recurring_payments r WHERE r.id = v_row.recurring_payment_id;
    IF v_row.recurring_payment_id IS NOT NULL THEN
        IF v_reserve IS NOT NULL THEN
            -- Rate wird Umbuchung in den Reserve-Topf (fn_book_recurring_occurrence delegiert dann an den Transfer-Pfad);
            -- auf alle laufenden Zeilen der Raten-Kette (nach einer Raten-Aenderung laeuft die Vorgaengerzeile weiter).
            PERFORM finance.fn_apply_goal_reserve(v_id, v_reserve);
        END IF;
        -- Erst reaktivieren, dann die Rate setzen: der Helfer unten braucht ein Glied, das laeuft oder kommt.
        IF v_status = 'active' THEN
            IF finance.fn_recurring_chain_ended(v_row.recurring_payment_id, CURRENT_DATE) THEN
                -- beendete Rate (nach close_savings_goal) -> Folge-rp ab heute; der Helfer setzt das Ziel auf sie.
                v_reopen := finance.fn_reopen_recurring_payment(v_row.recurring_payment_id, CURRENT_DATE);
                IF (v_reopen->>'ok')::boolean IS DISTINCT FROM true THEN
                    RAISE EXCEPTION 'Reopening the savings rate of goal % failed: %', v_id, v_reopen->>'reason';
                END IF;
                v_row.recurring_payment_id := (v_reopen->>'recurring_payment_id')::int;
            ELSE
                UPDATE finance.recurring_payments SET status = 'active' WHERE id = v_row.recurring_payment_id;
            END IF;
        END IF;
        IF v_rate IS NOT NULL THEN
            -- fn_change_owned_recurring statt Ueberschreiben: sonst bekaemen schon faellige, noch offene Termine rueckwirkend
            -- den neuen Betrag. Nur eine beendete Kette und ein Helfer ohne kommenden Termin werden ueberschrieben.
            IF NOT finance.fn_recurring_chain_ended(v_row.recurring_payment_id, CURRENT_DATE) THEN
                v_chg := finance.fn_change_owned_recurring(v_row.recurring_payment_id, NULL, -v_rate, NULL, NULL, NULL);
            END IF;
            IF (v_chg->>'ok')::boolean IS TRUE THEN
                v_row.recurring_payment_id := (v_chg->>'recurring_payment_id')::int;
            ELSE
                UPDATE finance.recurring_payments SET amount = -v_rate WHERE id = v_row.recurring_payment_id;
            END IF;
        END IF;
    ELSIF v_new_pot IS NOT NULL THEN
        -- Neue Rate fuer ein Ziel ohne Rate (oben validiert): wie fn_create_savings_goal ein Transfer in den Topf, erste
        -- Rate am naechsten Termin des Abbuchungstags ab heute (Raster des Schedulers).
        -- Fortgefuehrter Dauerauftrag: sein Tag + naechster Termin.
        v_dom := NULLIF(p->>'schedule_day_of_month', '')::smallint;
        IF v_old IS NOT NULL THEN
            v_first := (v_old->>'next_due')::date;
            v_dom   := NULLIF(v_old->>'day', '')::smallint;
        ELSE
            SELECT min(d) INTO v_first
            FROM finance.fn_schedule_occurrences(core.fn_today(), 1, 'month', v_dom, NULL, core.fn_today(), core.fn_today() + 62) d;
        END IF;
        v_new_rp := finance.fn_add_recurring_payment(
            v_new_acct, -v_rate, left('Sparrate ' || COALESCE(NULLIF(p->>'name', ''), v_row.name), 100),
            1::smallint, 'month'::finance.schedule_unit, v_dom, v_first,
            finance.fn_recurring_valid_from(v_new_acct, v_first), NULL, NULL, NULL);
        UPDATE finance.recurring_payments SET target_account_id = v_new_pot WHERE id = v_new_rp;
        UPDATE finance.savings_goals SET recurring_payment_id = v_new_rp WHERE id = v_id;
        v_row.recurring_payment_id := v_new_rp;
        -- der fortgefuehrte Dauerauftrag endet am ersten Termin der Rate (nie gueltig + ohne Buchung -> geloescht)
        IF v_old IS NOT NULL THEN
            v_old_id := (v_old->>'id')::int;
            PERFORM finance.fn_goal_end_transfer(v_old_id, v_first);
        END IF;
    END IF;

    -- Quellen-Verknuepfung anwenden (oben validiert). link -> savings_goal_id=Ziel; unlink -> NULL.
    IF v_link_plan IS NOT NULL THEN
        UPDATE finance.savings_plans SET savings_goal_id = v_id WHERE id = v_link_plan;
        v_touched_plan := v_link_plan;
    END IF;
    IF v_unlink_plan IS NOT NULL THEN
        UPDATE finance.savings_plans SET savings_goal_id = NULL WHERE id = v_unlink_plan;
        v_touched_plan := v_unlink_plan;
    END IF;

    -- Auf Wunsch alle Beitraege stoppen (Cash-Rate + verknuepfte Sparplaene); Ziel + Reserve bleiben ("erreicht != ausgegeben").
    IF v_stop_funders THEN
        v_stop_res := finance.fn_stop_savings_goal_funders(jsonb_build_object('goal_id', v_id));
    END IF;

    -- Sparziel kurz vor dem Termin im Depot: Datum vorgezogen, Sparplan verknuepft, wieder geoeffnet oder
    -- "das bleibt so" -> die eine Regel fn_goal_depot_risk_fold (Warnkarte, Stempel nur mit der gezeigten Lage).
    IF v_risk_flag = 'true'
       OR (v_tdate IS NOT NULL AND (v_row.target_date IS NULL OR v_tdate < v_row.target_date))
       OR v_link_plan IS NOT NULL
       OR (v_status = 'active' AND v_row.status IS DISTINCT FROM 'active') THEN
        v_fold := finance.fn_goal_depot_risk_fold(v_id, p->'depot_risk_shown', v_risk_flag = 'true');
    END IF;
    IF v_revoke THEN
        INSERT INTO finance.savings_goal_risk_decisions (savings_goal_id, event) VALUES (v_id, 'revoke');
        v_fold := jsonb_build_object('card_lines', jsonb_build_array(jsonb_build_object(
            'kind', 'note', 'value', 'finance.note.goal_depot_risk_revoked')));
    END IF;

    v_ret := jsonb_build_object('ok', true, 'goal_id', v_id,
        -- Instandhaltungsruecklage: eine aus der Empfehlung angelegte Rate fest in den Write (Karte = Write)
        'effective', (v_dates->'resolved') || CASE WHEN v_kind <> 'goal' AND v_rate IS NOT NULL
                         THEN jsonb_build_object('monthly_savings_rate', v_rate::text) ELSE '{}'::jsonb END,
        'recurring_payment_id', v_row.recurring_payment_id, 'new_monthly_rate', CASE WHEN NOT v_dormant THEN COALESCE(v_rate, v_rate_change) END,
        'linked_savings_plan_id', v_touched_plan,
        -- Post-State der Funder-Pausierung (kein Input-Echo): was wirklich pausiert wurde. Ohne stop_funders
        -- ist v_stop_res NULL -> COALESCE auf false/0 (nichts gestoppt), nie SQL-NULL im Return-Vertrag.
        'paused_cash_rate',  COALESCE((v_stop_res->>'paused_cash_rate')::boolean, false),
        'paused_plan_count', COALESCE((v_stop_res->>'paused_plan_count')::int, 0))
        || CASE WHEN v_convert THEN jsonb_build_object('converted_to', 'emergency_reserve') ELSE '{}'::jsonb END
        || CASE WHEN v_kind = 'emergency_reserve' THEN jsonb_build_object('emergency_reserve', finance.fn_emergency_reserve_status() - 'month_options')
                ELSE '{}'::jsonb END
        || CASE WHEN v_covered THEN jsonb_build_object('covered', true) ELSE '{}'::jsonb END
        || CASE WHEN v_reduced THEN jsonb_build_object('reopened_amount', v_cut->'after_eur', 'previous_amount', v_cut->'before_eur') ELSE '{}'::jsonb END
        || CASE WHEN v_need IS NOT NULL AND (v_rate IS NULL OR v_dormant OR (v_old IS NOT NULL AND v_need <> v_rate))
                THEN jsonb_build_object('required_monthly_rate', v_need) ELSE '{}'::jsonb END
        || CASE WHEN v_old_id IS NOT NULL THEN jsonb_build_object('replaced_transfer_id', v_old_id) ELSE '{}'::jsonb END
        -- Karten-Hinweise: fortgefuehrter Dauerauftrag; Notreserve: Ziel in EUR (bei Monaten mit Basis) + gedeckt aus
        -- derselben Adresse wie die Anlage (Probelauf = Post-State, Karte zeigt den abgeleiteten Betrag)
        || CASE WHEN v_old_id IS NOT NULL OR v_kind = 'emergency_reserve' THEN jsonb_build_object('card_lines',
                    CASE WHEN v_old_id IS NOT NULL THEN jsonb_build_array(jsonb_build_object('kind', 'note',
                             'value', 'finance.note.goal_replaces_transfer',
                             'params', jsonb_build_object('name', v_old->>'name', 'date', core.fn_ui_date(v_first))))
                         ELSE '[]'::jsonb END
                    || CASE WHEN v_kind = 'emergency_reserve'
                            THEN finance.fn_emergency_reserve_card_lines(finance.fn_emergency_reserve_status())
                            ELSE '[]'::jsonb END)
                ELSE '{}'::jsonb END
        || CASE WHEN v_code IS NOT NULL THEN jsonb_build_object('code', v_code,
                    'note', 'No monthly rate is running for this goal; it still needs ' || to_char(v_need, 'FM999999990D00') || ' EUR per month. '
                            || CASE WHEN v_dormant THEN 'Its rate was stopped and stays stopped. To start it again, call again with status active.'
                                    ELSE 'To start one, call again with the account the rate is debited from (account_name).' END)
                -- gedeckt, aber eine Rate laeuft weiter: nicht still weiter einzahlen lassen
                WHEN v_covered AND v_row.recurring_payment_id IS NOT NULL AND NOT v_stop_funders
                     AND EXISTS (SELECT 1 FROM finance.active_recurring_payments a
                                 WHERE a.id = ANY (ARRAY(SELECT finance.fn_recurring_lineage(v_row.recurring_payment_id))))
                THEN jsonb_build_object('code', 'covered_rate_running',
                    'note', 'The goal is now covered, but its monthly rate keeps running. Ask the user whether to stop the '
                            || 'contributions (call again with stop_funders=true); the money stays earmarked.')
                ELSE '{}'::jsonb END
        -- nur wenn sich die Sparrate aendert (neu gerechnet, angelegt, reaktiviert, Topf gewechselt, Beitraege gestoppt);
        -- reine Stammdaten-/Notiz-/Sparplan-Link-Edits falten nichts
        || CASE WHEN (v_rate IS NOT NULL AND NOT v_dormant) OR v_rate_change IS NOT NULL OR v_status = 'active' OR v_reserve IS NOT NULL OR v_stop_funders
                THEN finance.fn_savings_squeeze_fold(p->>'chat_id') ELSE '{}'::jsonb END;
    -- Bank-Hinweis: neue Rate in den Topf (nicht fortgefuehrt) -> einrichten; Beitraege gestoppt ->
    -- aussetzen (Rate + verknuepfte Sparplaene); Rate, Topf oder Fortsetzen geaendert -> mitaendern
    IF v_new_rp IS NOT NULL THEN
        v_bank := CASE WHEN v_old IS NULL THEN finance.fn_bank_note_recorded(v_new_rp, 'bank_setup') ELSE '[]'::jsonb END;
    ELSIF v_stop_funders THEN
        v_bank := COALESCE(finance.fn_bank_stop_note_told(v_row.recurring_payment_id), '[]'::jsonb)
               || COALESCE((
                      SELECT jsonb_agg(n ORDER BY sp.id)
                        FROM finance.savings_plans sp,
                             jsonb_array_elements(finance.fn_bank_stop_note_told(sp.recurring_payment_id)) n
                       WHERE sp.savings_goal_id = v_id), '[]'::jsonb);
    ELSIF (v_rate IS NOT NULL AND NOT v_dormant) OR v_rate_change IS NOT NULL OR (v_reserve IS NOT NULL AND v_reserve IS DISTINCT FROM v_pot_before)
          OR (v_status = 'active' AND v_row.status IS DISTINCT FROM 'active') THEN
        v_bank := COALESCE(finance.fn_bank_note_recorded(v_row.recurring_payment_id, 'bank_change'), '[]'::jsonb);
    END IF;
    v_bank := finance.fn_goal_rate_notes(v_id, v_cut, v_need, NOT v_dormant AND COALESCE(v_rate, v_rate_change) IS NOT NULL, v_dormant) || v_bank;
    IF v_fold IS NOT NULL THEN
        v_ret := v_ret || jsonb_build_object(
                'card_lines', COALESCE(v_ret->'card_lines', '[]'::jsonb) || COALESCE(v_fold->'card_lines', '[]'::jsonb),
                'effective', COALESCE(v_ret->'effective', '{}'::jsonb) || COALESCE(v_fold->'effective', '{}'::jsonb))
            || (v_fold - 'card_lines' - 'effective');
    END IF;
    IF jsonb_array_length(v_bank) > 0 THEN   -- letzte Kartenzeile
        v_ret := v_ret || jsonb_build_object('card_lines', COALESCE(v_ret->'card_lines', '[]'::jsonb) || v_bank);
    END IF;
    RETURN v_ret;
END;
$$;
