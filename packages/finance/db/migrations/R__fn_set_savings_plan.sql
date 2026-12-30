-- ============================================================
-- fn_set_savings_plan (ATOMIC WRITE)
--   Aendert einen Sparplan (Betrag/Kadenz/Status/Notiz) oder setzt ein kuenftiges Ende. Partielles Update.
--   Betrags- oder Kadenz-Aenderung = Validity-Split ueber fn_split_recurring_payment (Status/Ende/Anker und nicht genannte Felder
--   geerbt; plan.recurring_payment_id zeigt danach auf das neue RP, die Geschichte bleibt in der Vorgaenger-Kette).
--   Ueberfaellige offene Ausfuehrungen der Kette vor dem Stichtag -> {ok:false, open_due_date} (erst buchen/ueberspringen; dieselbe Menge,
--   die Erinnerung und Buchen/Ueberspringen anbieten: fn_recurring_due_open(CURRENT_DATE)). Eine kuenftige davor ist erlaubt: sie bleibt
--   auf der alten rp und laeuft ueber die Kette weiter als Sparplan-Ausfuehrung.
--   Reaktivieren: status=active auf einem beendeten Plan (Soft-Close, valid_to <= Stichtag) -> Folge-rp ab dem Stichtag
--   (fn_resume_owned_chain; Raster und Betrag vom Schliessen, Luecke nie faellig, gekuendigte Aenderungen entfallen).
--   Status-Kaskade: paused -> RP.status=paused auf allen noch laufenden Gliedern der Vorgaenger-Kette; active ->
--   fn_resume_plan_chain (Termine aus der Pause uebersprungen, Kartenzeile; keine Ausfuehrung mehr -> code no_payment_left), mit einem
--   kuenftigen valid_from erst ab diesem Tag (fn_resume_plan_from). Bis dahin: neuer Starttag oder Pause, sonst code restart_pending (fn_plan_restart_reject). paused mit kuenftigem valid_from -> code pause_period (fn_plan_pause_reject).
--   Feste Monatstage: ein genannter Rhythmus (schedule_unit/_interval) wird wie beim Anlegen ueber den Depot-Kalender
--   abgeleitet (fn_resolve_plan_schedule, Stichtag = erste Ausfuehrung zu den neuen Bedingungen, muss bei festem
--   Kalender ein Kalendertag sein); andere Tage = Kadenzwechsel = Split. depot_execution_days (rohe Nutzer-Antwort)
--   korrigiert den Depot-Kalender (nur zusammen mit einem Rhythmus) und wird im selben Write am Depot gespeichert.
--   Eine reine Betrags-Aenderung erbt die Tage (fn_split_recurring_payment).
--   Reine Tag-Verlegung (Monatsrhythmus, Einzeltag -> anderer Einzeltag, auch auf einen spaeteren Tag im selben Monat):
--   jeder Monat behaelt genau eine Ausfuehrung; im Uebergangsmonat laeuft nur die am genannten neuen Tag, die am alten
--   entfaellt (Wechselpunkt aus fn_recurring_day_shift, dieselbe Adresse wie set_recurring_payment; ein genanntes Ende
--   wandert mit). Ist die alte Ausfuehrung des Uebergangsmonats schon gebucht/uebersprungen oder die erste des Plans:
--   {ok:false, code:'day_shift_booked', first_free_date} (erste Ausfuehrung am neuen Tag im Folgemonat), keine
--   Doppelung. Grenzen: Plaene mit festen Monatstagen oder Wochen-Rhythmus sind nicht betroffen (mehrere Ausfuehrungen
--   je Monat sind dort gewollt); die Karte nennt die entfallende Ausfuehrung nicht, nur das neue Datum.
--   Eingabe jsonb: savings_plan_name, new_amount (opt, pos), schedule_unit (opt, day|week|month|year),
--   schedule_interval (opt, pos), depot_execution_days (opt), status (opt, paused|active; zusammen mit Betrag/Rhythmus/
--   depot_execution_days -> {ok:false, code:'status_separately'}, sonst erbte der Split den alten Status still),
--   schedule_day_of_month (opt, neuer Einzeltag 1-28, -1, -2), valid_from (opt, Stichtag; default heute), notes (opt),
--   beneficiary_person_id (opt, Slug; leer=unveraendert),
--   asset_class (opt -- Anlageklasse korrigieren; leer=unveraendert; Format-Verstoss -> {ok:false}),
--   valid_to (opt, kuenftiges Ende, siehe Absatz "Kuenftiges Ende"), chat_id (opt, fuer den Squeeze-Hinweis).
--   RUECKGABE: {ok:true, savings_plan_id, recurring_payment_id, split, effective (aufgeloeste Daten + valid_from)};
--   bei split=true zusaetzlich previous_rp_id (= previous_id der uebrigen set_*-fns),
--   schedule_unit/schedule_interval und schedule_days (= schedule_days_of_month als Text, "2, 9, 16, 23" oder null) der
--   neuen Zeile (gespeichert, fuer die Karte) sowie monthly_amount (Betrag je Monat, positiv);
--   bei Reaktivierung einer beendeten rp oder ab einem spaeteren Tag zusaetzlich reopened=true + previous_rp_id, dort resumes_on (erste
--   Ausfuehrung ab diesem Tag; davor koennen noch welche bis zu einem Ende liegen); laeuft der Plan wieder (beendet oder
--   pausiert): first_due (naechste Ausfuehrung), later_planned (fn_resumed_chain_fold); optional savings_squeeze
--   (fn_savings_squeeze_fold: Sparraten leeren das Girokonto) - nur wenn sich die laufende Rate aendert (Split/
--   Reaktivierung mit Stichtag <= heute, Status-Wechsel), nie bei reinen Notiz-/Anlageklasse-/Person-Edits.
--   card_lines: Bank-Hinweis (fn_bank_note_recorded) bei Split und Reaktivierung bank_change, bei echtem Status-Wechsel
--   paused -> bank_stop, active -> bank_change. Jeder Bank-Hinweis schreibt einen offenen Bank-Punkt (finance.bank_todos);
--   bank_stop setzt ueber fn_bank_stop_note_told zusaetzlich den Merker finance:bank_end.
--   An denselben Stellen card_lines + optional savings_funding (fn_savings_funding_fold, Abbuchungskonto der Kette):
--   ohne Stichtag-Filter (die Projektion kennt kommende Raten); kuenftiger Stichtag -> nur Zustand + Datum
--   (monthly_in/out gelten heute noch mit der alten Rate); Pausieren fragt nie nach der Geldquelle, es berichtet nur.
--   Korrektur an Ort und Stelle (fn_change_savings_plan_terms): Betrag oder Tag meint eine geplante Aenderung oder einen Plan, der noch nicht
--   begonnen hat -> split=false, planned_from, previous_amount, earlier_planned/later_planned. Mit neuem Tag zusaetzlich first_due.
--   No-change: genannter Rhythmus/Betrag gleich den gespeicherten Bedingungen (feste Tage =
--   Nutzer-Rhythmus week/1 bzw. week/2) -> kein Split; ohne weitere Felder {ok:false, code:'no_change', rhythm,
--   amount_per_execution, monthly_amount} (geprueft vor den Split-Vorbedingungen).
--   Korrigierbar (nicht gefunden, mehrdeutig (hit_count), new_amount<=0 oder unlesbar (fn_resolve_numeric_inputs), Stichtag<=aktueller valid_from, ueberfaellige
--   Ausfuehrung (open_due_date), reine Tag-Verlegung bei schon gebuchter/uebersprungener alter Ausfuehrung des Uebergangsmonats
--   oder im Anlagemonat (code day_shift_booked, first_free_date), depot_execution_days ohne Rhythmus, nicht aufloesbares Datum (code invalid_date),
--   asset_class-Format, Ablehnungen von fn_resolve_plan_schedule/fn_split_recurring_payment/
--   fn_resume_owned_chain, Ende-Codes im Absatz "Kuenftiges Ende") -> {ok:false}.
--   handoff_task_id (optional): Eintrag einer vereinbarten Plan-Aufgabe -> finance.fn_with_handoff (Pruefung, Abschluss
--   im selben Write, Kartenzeile core.hitl.handoff_note).
--   Kuenftiges Ende: valid_to (opt; letzter gueltiger Tag inklusiv wie der Nutzer ihn sagt, ein Monat YYYY-MM = bis zu dessen
--   letztem Tag, ein Monat ohne Jahr MM = naechstes Vorkommen ab dem laufenden Monat; gespeichert +1 Tag) setzt das Ende am
--   Kopf der Kette (auch ein spaeteres = Verlaengern; fruehere Glieder enden ohnehin an seinem Start). Der Status bleibt
--   unveraendert (kein Pausieren: die Bank-Ende-Erinnerung fn_bank_end_due meldet nur aktive Koepfe nach der letzten
--   Ausfuehrung; ein pausierter Plan bekommt das Ende, aber keine Erinnerung). Nur allein oder mit Notiz/
--   Person/Anlageklasse: zusammen mit Betrag/Rhythmus/Tagen/Status -> {ok:false, code:'end_separately'} (Split und Ende in
--   einem Write braeuchten eine zweite Pruefung nach dem Split). Ende <= heute -> code end_not_future (sofort beenden =
--   fn_close_savings_plan). Kette schon beendet (fn_recurring_chain_ended) -> code plan_ended (erst reaktivieren, sonst
--   wuerde die Luecke faellig). Keine offene (weder gebuchte noch uebersprungene) Ausfuehrung des Kopfs bis zum Ende, auch
--   Ende vor einer geplanten Aenderung -> code no_execution_before_end + earliest_end (naechste offene Ausfuehrung des
--   Kopfs; das Datum steht auch in reason, die Ablehnung reicht nur reason an das Modell). Rueckgabe zusaetzlich
--   last_execution (fn_recurring_last_due, fuer Karte und Antwort) + last_valid_day; card_lines = Bank-Hinweis bank_stop
--   (_until-Variante mit der letzten Ausfuehrung, solange sie noch kommt und der Plan laeuft) und, wenn die Bank-Erinnerung
--   an ist, der Plan laeuft und die letzte Ausfuehrung nach heute liegt, finance.note.savings_plan_end_reminder; davor die
--   Spar-Deckungs-Zeile und optional savings_funding nur als Bericht (fn_savings_funding_fold mit p_ask=false, nie eine Frage).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_savings_plan(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_name      TEXT              := p->>'savings_plan_name';
    v_amount    NUMERIC           := finance.fn_parse_numeric_or_null(p, 'new_amount', true);
    v_unit_new  finance.schedule_unit := NULLIF(p->>'schedule_unit', '')::finance.schedule_unit;
    v_interval_new SMALLINT       := NULLIF(p->>'schedule_interval', '')::smallint;
    v_status    finance.payment_status;   -- Cast erst nach der Pruefung (unbekannter Status -> ok:false)
    v_resume    JSONB;
    v_reopened  BOOLEAN           := false;   -- status=active auf einer beendeten Kette oder ab einem spaeteren Tag
    v_from      DATE;
    v_asset_cls TEXT              := NULLIF(p->>'asset_class', '');   -- Anlageklasse korrigierbar (leer=unveraendert)
    v_plan      finance.savings_plans%ROWTYPE;
    v_rp        finance.recurring_payments%ROWTYPE;
    v_resolve   RECORD;
    v_new_rp_id INT;
    v_signed    NUMERIC;
    v_split     BOOLEAN;
    v_open_due  DATE;
    v_split_res JSONB;
    v_cal_in    TEXT              := NULLIF(p->>'depot_execution_days', '');
    v_sched     JSONB;
    v_days      SMALLINT[];
    v_dom       SMALLINT;
    v_dates     JSONB;
    v_user_unit finance.schedule_unit;
    v_user_int  SMALLINT;
    v_dom_in    SMALLINT          := NULLIF(p->>'schedule_day_of_month', '')::smallint;   -- genannter Ausfuehrungstag
    v_cmp       finance.recurring_payments%ROWTYPE;
    v_cmp_unit  finance.schedule_unit;
    v_cmp_int   SMALLINT;
    v_shift     JSONB;
    v_pure      BOOLEAN           := false;   -- reine Tag-Verlegung (siehe Block nach fn_resolve_plan_schedule)
    v_to        DATE;                         -- kuenftiges Ende, inklusiv wie eingegeben
    v_head      finance.recurring_payments%ROWTYPE;
    v_next_open  DATE;
    v_chg       JSONB;                        -- an Ort und Stelle korrigiert (fn_change_savings_plan_terms)
BEGIN
    -- Vereinbarte Plan-Aufgabe (Uebergabe Berater -> Buchhalter): pruefen, schreiben, abschliessen in einer Transaktion
    IF NULLIF(btrim(COALESCE(p->>'handoff_task_id', '')), '') IS NOT NULL THEN
        RETURN finance.fn_with_handoff('finance.fn_set_savings_plan(jsonb)'::regprocedure, p);
    END IF;
    v_status := CASE WHEN btrim(COALESCE(p->>'status', '')) IN ('paused', 'active') THEN btrim(p->>'status')::finance.payment_status END;
    IF v_status IS NULL AND btrim(COALESCE(p->>'status', '')) <> '' THEN RETURN jsonb_build_object('ok', false, 'reason', 'status must be paused or active, got: ' || (p->>'status')); END IF;
    -- Status mit Betrag/Rhythmus/Tagen: der Split erbte den alten Status, die Pause fiele still weg
    IF v_status IS NOT NULL AND COALESCE(NULLIF(p->>'new_amount', ''), NULLIF(p->>'schedule_unit', ''), NULLIF(p->>'schedule_interval', ''), NULLIF(p->>'depot_execution_days', ''), NULLIF(p->>'schedule_day_of_month', '')) IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'status_separately', 'reason', 'Nothing was changed. ' || CASE WHEN v_status = 'active' THEN 'Call again with only status active first; then change amount, rhythm or execution days in a second call with valid_from = first_due of that answer. If the plan is paused and shall run again only from a later day: the other way round, first the change without status (it stays paused), then only status active with valid_from = that day.' ELSE 'Change the status in a separate step: first amount, rhythm or execution days, then only status.' END);
    END IF;
    IF finance.fn_schedule_dom_reason(v_dom_in) IS NOT NULL AND v_dom_in IS NOT NULL THEN RETURN jsonb_build_object('ok', false, 'reason', finance.fn_schedule_dom_reason(v_dom_in)); END IF;
    -- Ende als Monat ("nach Maerz") -> letzter Tag dieses Monats; ohne Jahr (MM) das naechste Vorkommen ab dem laufenden
    -- Monat. Das Modell rechnet weder Monatsende noch Jahr. Ein Monat ausserhalb 1..12 faellt durch und wird invalid_date.
    IF COALESCE(p->>'valid_to', '') ~ '^(0?[1-9]|1[0-2])$' THEN
        p := jsonb_set(p, '{valid_to}', to_jsonb(
                 (EXTRACT(YEAR FROM core.fn_today())::int
                  + CASE WHEN (p->>'valid_to')::int < EXTRACT(MONTH FROM core.fn_today())::int THEN 1 ELSE 0 END)::text
                 || '-' || lpad(((p->>'valid_to')::int)::text, 2, '0')));
    END IF;
    IF COALESCE(p->>'valid_to', '') ~ '^\d{4}-(0[1-9]|1[0-2])$' THEN
        p := jsonb_set(p, '{valid_to}', to_jsonb(((p->>'valid_to' || '-01')::date + interval '1 month' - interval '1 day')::date::text));
    END IF;
    -- relative Datumsangabe ("in 1 month") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := finance.fn_resolve_inputs(core.fn_resolve_input_dates(p, ARRAY['valid_from', 'valid_to']), ARRAY['new_amount']);   -- unlesbarer Betrag -> {ok:false}
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_from := COALESCE(NULLIF(p->>'valid_from', '')::date, core.fn_today());
    v_to   := NULLIF(p->>'valid_to', '')::date;
    -- Plan aufloesen (inkl. paused, damit Pause/Resume auf paused Plans funktioniert)
    SELECT r.id, r.hit_count INTO v_resolve
    FROM finance.fn_resolve_savings_plan(v_name, FALSE) r;

    IF v_resolve.hit_count = 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'No savings plan found matching "' || v_name || '".');
    END IF;
    IF v_resolve.hit_count > 1 THEN
        RETURN jsonb_build_object('ok', false, 'hit_count', v_resolve.hit_count,
            'reason', 'Multiple savings plans match "' || v_name || '". Please be more specific.');
    END IF;

    SELECT * INTO v_plan FROM finance.savings_plans WHERE id = v_resolve.id;
    SELECT * INTO v_rp   FROM finance.recurring_payments WHERE id = v_plan.recurring_payment_id;

    -- Anlageklasse-Format vor jedem Write pruefen (mirror create) -> {ok:false} ohne Write
    IF v_asset_cls IS NOT NULL AND v_asset_cls !~ '^[a-z0-9_]+$' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'asset_class tag must be lowercase letters/digits/underscore (e.g. sp500), got: ' || v_asset_cls);
    END IF;

    v_resume := finance.fn_plan_restart_reject(v_rp.id, v_status, v_from, v_to IS NOT NULL OR COALESCE(v_amount::text, v_unit_new::text, v_interval_new::text, v_dom_in::text, v_cal_in) IS NOT NULL);
    IF v_resume IS NOT NULL THEN RETURN v_resume; END IF;

    -- Kuenftiges Ende: alle Ablehnungen vor jedem Write (der Write folgt nach den orthogonalen UPDATEs)
    IF v_to IS NOT NULL THEN
        IF v_amount IS NOT NULL OR v_unit_new IS NOT NULL OR v_interval_new IS NOT NULL OR v_cal_in IS NOT NULL OR v_dom_in IS NOT NULL OR v_status IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false, 'code', 'end_separately', 'reason',
                'Set the end of the savings plan in a separate step: first change amount, rhythm, day or status, then call the tool again with only valid_to.');
        END IF;
        IF v_to <= core.fn_today() THEN
            RETURN jsonb_build_object('ok', false, 'code', 'end_not_future',
                'reason', 'The end (' || v_to || ') must be after today. To stop the plan now, close it with '
                       || 'tool_close_savings_plan.');
        END IF;
        SELECT * INTO v_head FROM finance.recurring_payments WHERE id = finance.fn_recurring_lineage_head(v_rp.id);
        -- Beendete Kette nur ueber das Reaktivieren fortsetzen: ein verschobenes Ende machte die Luecke faellig
        IF finance.fn_recurring_chain_ended(v_head.id, core.fn_today()) THEN
            RETURN jsonb_build_object('ok', false, 'code', 'plan_ended',
                'reason', 'The savings plan has already ended (last valid day '
                       || finance.fn_recurring_last_valid_day(v_head.id) || '). To let it run again, first resume it '
                       || '(status active), then set the end in a second call.');
        END IF;
        -- Naechste noch offene Ausfuehrung des Kopfs (wie fn_recurring_next_due, aber ohne das bisherige Ende als Grenze:
        -- ein Verlaengern sucht dahinter weiter). Das Ende muss sie einschliessen.
        SELECT min(o.d) INTO v_next_open
          FROM (SELECT GREATEST(core.fn_today(), finance.fn_recurring_last_done(v_head.id) + 1, v_head.valid_from) AS s) f
         CROSS JOIN LATERAL finance.fn_schedule_occurrences(v_head.first_payment_date, v_head.schedule_interval,
                   v_head.schedule_unit, v_head.schedule_day_of_month, v_head.schedule_days_of_month, f.s,
                   f.s + (ceil(finance.fn_period_months(v_head.schedule_interval, v_head.schedule_unit) * 2 * 31)::int + 31)) AS o(d);
        IF v_next_open IS NULL OR v_to < v_next_open THEN
            RETURN jsonb_build_object('ok', false, 'code', 'no_execution_before_end',
                'earliest_end', v_next_open,
                'reason', 'No open execution of the savings plan falls between today and ' || v_to
                       || CASE WHEN v_head.valid_from > core.fn_today()
                               THEN ' (a planned change of the plan starts on ' || v_head.valid_from || '; an end before it is not possible here)'
                               ELSE '' END
                       || '. ' || COALESCE('The earliest possible end is ' || v_next_open || '. ', '')
                       || 'To stop the plan now, close it with tool_close_savings_plan.');
        END IF;
    END IF;

    -- Nutzer-Rhythmus der Kopf-Zeile (die Bedingungen ab jedem gueltigen Stichtag, der Split setzt immer nach ihrem
    -- valid_from an): feste Monatstage sind fuer den Nutzer "woechentlich" (>= 4 Tage) bzw. "zweimal im Monat" -> week/1
    -- bzw. week/2; sonst die gespeicherten Werte. Eine Adresse fuer den No-Change-Vergleich und den Resolver-Aufruf.
    v_user_unit := CASE WHEN v_rp.schedule_days_of_month IS NOT NULL THEN 'week'::finance.schedule_unit
                        ELSE v_rp.schedule_unit END;
    v_user_int  := CASE WHEN v_rp.schedule_days_of_month IS NOT NULL
                        THEN (CASE WHEN cardinality(v_rp.schedule_days_of_month) >= 4 THEN 1 ELSE 2 END)::smallint
                        ELSE v_rp.schedule_interval END;

    -- Betrag oder Tag kann eine geplante Aenderung oder die noch nicht begonnene erste Zeile meinen: dann Korrektur an Ort und Stelle. Ihr Tag
    -- gilt auch fuer effective, sonst laese der Write nach der Karte "heute"
    v_chg := finance.fn_change_savings_plan_terms(v_plan.id, NULLIF(p->>'valid_from', '')::date, v_amount, v_unit_new, v_interval_new, v_dom_in, v_cal_in,
                                                  v_user_unit, v_user_int);
    v_from := COALESCE((v_chg->>'effective_from')::date, v_from);
    IF v_chg->>'code' = 'no_change' AND COALESCE(NULLIF(p->>'notes', ''), NULLIF(p->>'beneficiary_person_id', ''), v_asset_cls) IS NOT NULL THEN
        v_amount := NULL; v_unit_new := NULL; v_interval_new := NULL; v_dom_in := NULL; v_chg := NULL;
    ELSIF (v_chg->>'ok')::boolean IS FALSE THEN
        RETURN v_chg - 'effective_from';
    ELSIF v_chg ? 'go' THEN   -- neuer Tag im laufenden Plan: teilen wie bei einem Kadenzwechsel
        v_unit_new := v_user_unit; v_interval_new := v_user_int; v_chg := NULL;
    END IF;
    v_chg := v_chg - 'effective_from';

    -- No-change: genannter Rhythmus/Betrag = gespeichert -> kein Split. Vor den Split-
    -- Vorbedingungen (sonst scheiterte der Aufruf schon am Stichtag und der Agent bot einen identischen Split an).
    -- Nichts anderes genannt -> {ok:false, code:'no_change'} mit Rhythmus + Monatsbetrag; sonst weiter in-place.
    -- Verglichen wird mit dem Glied, das am Stichtag gilt (v_cmp): bei einer geplanten Aenderung laeuft bis zu ihrem
    -- Stichtag das fruehere Glied, ab dann der Kopf. Der Vergleich gegen den Kopf allein lehnte eine Wiederholung der
    -- laufenden Bedingungen mit "Stichtag muss nach valid_from liegen" ab.
    SELECT * INTO v_cmp FROM finance.recurring_payments WHERE id = finance.fn_recurring_current(v_rp.id, v_from);
    -- Nutzer-Rhythmus dieses Glieds wie oben beim Kopf (feste Monatstage = woechentlich bzw. zweimal im Monat)
    v_cmp_unit := CASE WHEN v_cmp.schedule_days_of_month IS NOT NULL THEN 'week'::finance.schedule_unit ELSE v_cmp.schedule_unit END;
    v_cmp_int  := CASE WHEN v_cmp.schedule_days_of_month IS NOT NULL
                       THEN (CASE WHEN cardinality(v_cmp.schedule_days_of_month) >= 4 THEN 1 ELSE 2 END)::smallint
                       ELSE v_cmp.schedule_interval END;
    IF (v_amount IS NOT NULL OR v_unit_new IS NOT NULL OR v_interval_new IS NOT NULL) AND v_cal_in IS NULL AND v_chg IS NULL AND v_dom_in IS NULL
       AND v_cmp.id IS NOT NULL
       AND (v_amount IS NULL OR v_amount = abs(v_cmp.amount))
       AND COALESCE(v_unit_new, v_cmp_unit) = v_cmp_unit
       AND COALESCE(v_interval_new, v_cmp_int) = v_cmp_int THEN
        IF v_status IS NULL AND NULLIF(p->>'notes', '') IS NULL AND NULLIF(p->>'beneficiary_person_id', '') IS NULL
           AND v_asset_cls IS NULL THEN
            RETURN finance.fn_savings_plan_no_change(v_plan.id, v_cmp.id);
        END IF;
        v_amount := NULL; v_unit_new := NULL; v_interval_new := NULL;
    END IF;

    -- Betrags- oder Kadenz-Aenderung loest den Validity-Split aus (nicht-genannte Felder
    -- uebernimmt der Split aus der alten Zeile -> eine reine Kadenz-Aenderung erhaelt den Betrag).
    v_split := (v_amount IS NOT NULL) OR (v_unit_new IS NOT NULL) OR (v_interval_new IS NOT NULL) OR (v_cal_in IS NOT NULL) OR (v_dom_in IS NOT NULL);
    IF v_cal_in IS NOT NULL AND v_unit_new IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'To correct the bank''s execution days, also pass the plan rhythm as the user names it '
                   || '(schedule_unit/schedule_interval, e.g. week + 1 for weekly).');
    END IF;

    -- Atomaritaet: erst alle korrigierbaren Split-Vorbedingungen, dann die Writes. Ein {ok:false} rollt nichts zurueck, laegen die
    -- beneficiary-/asset_class-UPDATEs davor, bliebe eine stille Teil-Mutation.
    IF v_split AND v_chg IS NULL THEN
        IF v_amount IS NOT NULL AND v_amount <= 0 THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'New amount must be a positive number, got ' || v_amount || '.');
        END IF;
        IF v_from <= v_rp.valid_from THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'Effective date (' || v_from || ') must be after the current entry valid_from ('
                       || v_rp.valid_from || ').',
                'current_valid_from', v_rp.valid_from);
        END IF;
        -- Ueberfaellige offene Ausfuehrungen vor dem Stichtag -> erst buchen/ueberspringen. Geprueft wird genau, was Erinnerung und
        -- Buchen/Ueberspringen anbieten: ein eigenes Fenster sperrte an manchen Tagen mit einer Ausfuehrung, die niemand mehr angeboten bekam.
        SELECT min(o.due_date) INTO v_open_due
        FROM finance.fn_recurring_due_open(CURRENT_DATE) o
        WHERE o.due_date < v_from
          AND o.recurring_payment_id IN (SELECT finance.fn_recurring_lineage(v_rp.id));
        IF v_open_due IS NOT NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'The savings plan still has an execution due on ' || v_open_due || ' at the old terms. '
                       || 'Book that execution (book_savings_plan_execution) or skip it first'
                       || CASE WHEN v_dom_in IS NULL AND v_open_due > v_rp.valid_from THEN ', or choose an effective date on or before ' || v_open_due ELSE '' END || '.',
                'open_due_date', v_open_due);
        END IF;
        -- Kadenzwechsel: Rhythmus ueber den Depot-Kalender ableiten (wie fn_create_savings_plan); Stichtag = erste
        -- Ausfuehrung zu den neuen Bedingungen
        IF v_unit_new IS NOT NULL OR v_interval_new IS NOT NULL OR v_dom_in IS NOT NULL THEN
            -- Nicht genannte Teile aus dem Nutzer-Rhythmus der alten Zeile (v_user_unit/v_user_int, oben)
            -- ("alle zwei Wochen" bei einem 2./9./16./23.-Plan wird so nie "alle zwei Monate").
            v_sched := finance.fn_resolve_plan_day(v_plan.depot_id,
                COALESCE(v_unit_new, v_user_unit), COALESCE(v_interval_new, v_user_int), v_dom_in, v_from, v_cal_in);
            IF (v_sched->>'ok')::boolean IS DISTINCT FROM true THEN
                RETURN v_sched;
            END IF;
            v_from         := (v_sched->>'first')::date;
            v_unit_new     := (v_sched->>'schedule_unit')::finance.schedule_unit;
            v_interval_new := (v_sched->>'schedule_interval')::smallint;
            v_dom          := (v_sched->>'schedule_day_of_month')::smallint;
            v_days         := COALESCE(finance.fn_jsonb_smallint_array(v_sched->'schedule_days_of_month'),
                                       '{}');   -- '{}' = Tage der alten Zeile leeren
            -- Reine Tag-Verlegung im Monatsrhythmus (Einzeltag -> anderer Einzeltag): jeder Monat behaelt genau eine
            -- Ausfuehrung. Den Wechselpunkt liefert fn_recurring_day_shift (ueber fn_plan_day_shift); die alte Zeile endet vor ihrer
            -- Ausfuehrung im Uebergangsmonat, die neue beginnt dort mit dem genannten Tag.
            IF v_dom IS NOT NULL AND cardinality(v_days) = 0 AND v_unit_new = 'month' AND v_rp.schedule_unit = 'month'
               AND v_rp.schedule_days_of_month IS NULL AND v_interval_new = v_rp.schedule_interval THEN
                v_shift := finance.fn_plan_day_shift(v_rp.id, v_from, v_dom);
                IF NOT (v_shift->>'ok')::boolean THEN RETURN v_shift; END IF;
                v_pure := (v_shift->>'pure')::boolean;
            END IF;
        END IF;
    END IF;

    -- Validity-Split ueber den gemeinsamen Helfer (Status/Ende/Anker geerbt -> ein pausierter Plan
    -- bleibt pausiert; Kadenz aus dem Override oder der alten Zeile; Abbuchungstag uebernommen). Laeuft vor den
    -- orthogonalen UPDATEs: ein {ok:false} des Helfers (Guards) darf keine Teil-Mutation hinterlassen.
    IF v_split AND v_chg IS NULL THEN
        -- Betrag: neuer Betrag (Vorzeichen aus der alten Zeile = immer Ausgabe) oder den alten uebernehmen
        -- (reine Kadenz-Aenderung).
        v_signed := CASE WHEN v_amount IS NOT NULL
                         THEN (CASE WHEN v_rp.amount < 0 THEN -1 ELSE 1 END) * v_amount
                         ELSE v_rp.amount END;
        -- Reine Tag-Verlegung: Stichtag = Monatserster, p_days NULL -> der Split rechnet Wechselpunkt und Anker selbst
        -- (fn_recurring_day_shift); sonst der genannte Stichtag mit den Tagen aus dem Depot-Kalender.
        v_split_res := finance.fn_split_recurring_payment(
            v_rp.id, CASE WHEN v_pure THEN date_trunc('month', v_from)::date ELSE v_from END,
            v_signed, v_interval_new, v_unit_new, v_dom, NULL, NULL, NULL, CASE WHEN v_pure THEN NULL ELSE v_days END);
        IF (v_split_res->>'ok')::boolean IS DISTINCT FROM true THEN
            RETURN v_split_res;
        END IF;
        v_new_rp_id := (v_split_res->>'recurring_payment_id')::int;
        PERFORM finance.fn_set_depot_plan_calendar(v_plan.depot_id, v_sched);   -- NULL v_sched (kein Kadenzwechsel) = no-op
    END IF;

    -- Wieder aktiv vor den uebrigen UPDATEs: beide Helfer schreiben bei einer Ablehnung nichts, der Rest bleibt so auch ungeschrieben.
    IF v_status = 'paused' THEN
        v_resume := finance.fn_plan_pause_reject(v_rp.id, v_from);
        IF v_resume IS NOT NULL THEN RETURN v_resume; END IF;
        PERFORM finance.fn_delete_planned_change(finance.fn_plan_restart_pending(v_rp.id));   -- ein eingetragener Neustart faellt mit der Pause weg
        SELECT recurring_payment_id INTO v_plan.recurring_payment_id FROM finance.savings_plans WHERE id = v_plan.id;
    ELSIF v_status = 'active' THEN
        v_reopened := finance.fn_recurring_chain_ended(v_rp.id, v_from) OR v_from > core.fn_today() OR finance.fn_plan_restart_pending(v_rp.id) IS NOT NULL;
        v_resume := CASE WHEN v_reopened THEN finance.fn_resume_plan_from(v_rp.id, v_from) ELSE finance.fn_resume_plan_chain(v_rp.id, v_plan.status <> 'active') END;
        IF (v_resume->>'ok')::boolean IS DISTINCT FROM true THEN RETURN v_resume; END IF;
    END IF;

    -- beguenstigte Person (Slug, im Tool aufgeloest): eigenes partielles Update in beiden Zweigen, leer = unveraendert
    IF NULLIF(p->>'beneficiary_person_id', '') IS NOT NULL THEN
        UPDATE finance.savings_plans
        SET beneficiary_person_id = p->>'beneficiary_person_id'
        WHERE id = v_plan.id;
    END IF;

    -- Anlageklasse korrigieren (wie die Person). Gilt ab der naechsten Ausfuehrung; getaggte Holdings bleiben (Tag nur beim Anlegen).
    IF v_asset_cls IS NOT NULL THEN
        UPDATE finance.savings_plans
        SET asset_class = v_asset_cls
        WHERE id = v_plan.id;
    END IF;

    -- Kuenftiges Ende (geprueft oben): nur der Kopf; fruehere Glieder enden an seinem Start, der vor dem Ende liegt
    IF v_to IS NOT NULL THEN
        UPDATE finance.recurring_payments SET valid_to = v_to + 1 WHERE id = v_head.id;
        UPDATE finance.savings_plans
           SET notes = COALESCE(NULLIF(p->>'notes', ''), notes)
         WHERE id = v_plan.id;
        RETURN finance.fn_merge_fold(jsonb_build_object(
            'ok',                   true,
            'effective',            COALESCE(v_dates->'resolved', '{}'::jsonb),
            'savings_plan_id',      v_plan.id,
            'recurring_payment_id', v_head.id,
            'split',                false,
            'last_execution',       finance.fn_recurring_last_due(v_head.id),
            'last_valid_day',       finance.fn_recurring_last_valid_day(v_head.id)),
            -- Spar-Deckung nur als Bericht (die Rate endet, gefragt wird nie), Bank-Hinweis, dann das Erinnerungs-Versprechen:
            -- nur wenn die Bank-Erinnerung an ist und der Plan laeuft (fn_bank_end_due meldet nur aktive Koepfe)
            finance.fn_merge_fold(finance.fn_savings_funding_fold(ARRAY[v_rp.account_id], false),
                jsonb_build_object('card_lines', finance.fn_bank_stop_note_told(v_head.id)
                    -- letzte Ausfuehrung heute: die Karte sagt "jetzt beenden" und fn_bank_stop_note_told merkt die Erinnerung
                    -- als gesagt, also kein Versprechen
                    || CASE WHEN v_plan.status = 'active' AND finance.fn_recurring_last_due(v_head.id) > core.fn_today()
                                 AND finance.fn_bank_setup_kind(v_head.id, true) IS NOT NULL
                                 AND core.fn_reminder_allowed('remind_bank_end', NULL)
                            THEN jsonb_build_array(jsonb_build_object('kind', 'note',
                                     'value', 'finance.note.savings_plan_end_reminder', 'params', '{}'::jsonb))
                            ELSE '[]'::jsonb END)));
    END IF;

    IF v_split THEN
        -- Betrags-/Kadenz-Aenderung: der Split lief bereits vor den orthogonalen UPDATEs (s. oben -> v_new_rp_id);
        -- der Helfer hat den Plan schon auf das neue RP gesetzt (Kopf-Regel). Eine korrigierte geplante Aenderung (v_chg) ist kein Split.
        v_new_rp_id := COALESCE((v_chg->>'recurring_payment_id')::int, v_new_rp_id);
        SELECT * INTO v_cmp FROM finance.recurring_payments WHERE id = finance.fn_recurring_current(v_new_rp_id, v_from);
        UPDATE finance.savings_plans
        SET notes = COALESCE(NULLIF(p->>'notes', ''), notes)
        WHERE id = v_plan.id;

        RETURN finance.fn_merge_fold(COALESCE(v_chg, '{}'::jsonb) || jsonb_build_object(
            'ok',                   true,
            'effective',            (v_dates->'resolved') || jsonb_build_object('valid_from', to_char(v_from, 'YYYY-MM-DD')),
            'savings_plan_id',      v_plan.id,
            'recurring_payment_id', v_new_rp_id,
            'previous_rp_id',       CASE WHEN v_chg IS NULL THEN v_rp.id END,
            'split',                v_chg IS NULL,
            'schedule_unit',        v_cmp.schedule_unit,
            'schedule_interval',    v_cmp.schedule_interval,
            'monthly_amount',       abs(v_cmp.monthly_equivalent),
            'schedule_days',        array_to_string(v_cmp.schedule_days_of_month, ', '))
            || CASE WHEN v_dom_in IS NOT NULL THEN jsonb_strip_nulls(jsonb_build_object('first_due', finance.fn_recurring_first_due(v_new_rp_id),
                                                                    'last_execution', finance.fn_recurring_last_due(v_new_rp_id))) ELSE '{}'::jsonb END
            -- kuenftiger Stichtag: der neue Betrag ist im Post-State noch nicht aktiv -> kein Fold (der Cron faengt es)
            || CASE WHEN v_from <= CURRENT_DATE THEN finance.fn_savings_squeeze_fold(p->>'chat_id') ELSE '{}'::jsonb END,
            -- Bank-Hinweis als letzte Kartenzeile
            finance.fn_merge_fold(finance.fn_savings_funding_fold(ARRAY[v_rp.account_id], true, v_from > CURRENT_DATE),
                jsonb_build_object('card_lines', finance.fn_bank_note_recorded(v_new_rp_id, 'bank_change'))));
    ELSE
        -- Reaktivieren einer beendeten rp (Soft-Close) -> Folge-rp ab dem Stichtag
        IF v_reopened THEN
            SELECT * INTO v_rp FROM finance.recurring_payments WHERE id = (v_resume->>'recurring_payment_id')::int;
            UPDATE finance.savings_plans
            SET status = 'active',
                notes  = COALESCE(NULLIF(p->>'notes', ''), notes)
            WHERE id = v_plan.id;
            RETURN finance.fn_merge_fold(jsonb_build_object(
                'ok',                   true,
                'effective',            (v_dates->'resolved') || jsonb_build_object('valid_from', to_char(v_from, 'YYYY-MM-DD')),
                'savings_plan_id',      v_plan.id,
                'recurring_payment_id', v_rp.id,
                'previous_rp_id',       (v_resume->>'previous_id')::int,
                'split',                false,
                'reopened',             true)
                -- laeuft er bis dahin noch bis zu einem Ende, gehoert dessen letzte Ausfuehrung dazu, sonst fehlt die Pause auf der Karte
                || CASE WHEN v_from > core.fn_today() THEN jsonb_strip_nulls(jsonb_build_object('resumes_on', finance.fn_recurring_next_open(v_rp.id, v_from), 'last_execution',
                       (SELECT max(o.due_date) FROM finance.fn_recurring_due_open(core.fn_today(), v_from - 1) o WHERE o.recurring_payment_id = v_rp.predecessor_id))) ELSE '{}'::jsonb END
                -- Neustart im Fenster zaehlt sofort in der Monatsrechnung -> Hinweis sofort wie beim Anlegen, spaeter der Cron
                || CASE WHEN finance.fn_recurring_starts_within_cycle(v_from, v_rp.schedule_interval, v_rp.schedule_unit, CURRENT_DATE)
                        THEN finance.fn_savings_squeeze_fold(p->>'chat_id') ELSE '{}'::jsonb END,
                -- was entfaellt, Spar-Deckung, Bank-Hinweis
                finance.fn_merge_fold(finance.fn_resumed_chain_fold(v_resume, NULL, false),
                    finance.fn_merge_fold(finance.fn_savings_funding_fold(ARRAY[v_rp.account_id], true, v_from > CURRENT_DATE),
                        jsonb_build_object('card_lines', finance.fn_bank_note_recorded(v_rp.id, 'bank_change')))));
        END IF;

        -- in place: Status und/oder Notizen
        UPDATE finance.savings_plans
        SET status = COALESCE(v_status, status), notes = COALESCE(NULLIF(p->>'notes', ''), notes)
        WHERE id = v_plan.id;
        -- Pause auf alle noch laufenden Glieder der Kette (auch eine alte rp mit noch anstehender Ausfuehrung)
        UPDATE finance.recurring_payments SET status = v_status
        WHERE id IN (SELECT finance.fn_recurring_lineage(v_plan.recurring_payment_id))
          AND v_status = 'paused' AND (valid_to IS NULL OR valid_to > CURRENT_DATE);

        RETURN finance.fn_merge_fold(jsonb_build_object(
            'ok',                   true,
            'effective',            (v_dates->'resolved') || jsonb_build_object('valid_from', to_char(v_from, 'YYYY-MM-DD')),
            'savings_plan_id',      v_plan.id,
            'recurring_payment_id', v_plan.recurring_payment_id,
            'split',                false)
            -- nur ein Status-Wechsel aendert die laufende Sparrate; reine Notiz-/Anlageklasse-/Person-Edits falten nichts
            || CASE WHEN v_status IS NOT NULL THEN finance.fn_savings_squeeze_fold(p->>'chat_id') ELSE '{}'::jsonb END
            -- wieder aktiv mit einem gesetzten Ende: Es bleibt, die letzte Ausfuehrung steht auf der Karte
            || CASE WHEN v_status = 'active' THEN jsonb_strip_nulls(jsonb_build_object('last_execution', finance.fn_recurring_last_due(v_rp.id))) ELSE '{}'::jsonb END,
            -- Spar-Deckung + Bank-Hinweis (letzte Zeile) nur bei einem echten Status-Wechsel (derselbe Status + Notiz ist
            -- ein Notiz-Edit; Notiz/Anlageklasse/Person aendern beim Broker nichts)
            CASE WHEN v_status IS NOT NULL AND (v_status IS DISTINCT FROM v_plan.status OR (v_resume->>'resumed')::int > 0)
                 THEN finance.fn_merge_fold(
                          -- wieder aktiv: naechste Ausfuehrung und was noch geplant ist
                          CASE WHEN v_status = 'active' THEN finance.fn_resumed_chain_fold(
                              jsonb_build_object('resumed', true, 'recurring_payment_id', v_rp.id), NULL, false) END,
                          finance.fn_merge_fold(finance.fn_savings_funding_fold(ARRAY[v_rp.account_id], v_status = 'active'),
                              jsonb_build_object('card_lines', CASE WHEN v_status = 'paused'
                                  THEN finance.fn_bank_stop_note_told(v_plan.recurring_payment_id)
                                  ELSE finance.fn_recurring_resume_note(v_resume->'skipped')
                                       || finance.fn_bank_note_recorded(v_plan.recurring_payment_id, 'bank_change') END)))
                 ELSE '{}'::jsonb END);
    END IF;
END;
$$;
