-- ============================================================
-- fn_set_recurring_payment (ATOMIC WRITE) -- nur Standalone-Zeilen
--   Aendert eine standalone wiederkehrende Einnahme/Ausgabe (Gehalt/Miete/Abo/Rente).
--   Standalone-Guard: ist die Zeile (bzw. der Kopf ihrer Kette) von einer Entitaet besessen (insurance/loan/
--   savings_goal/pension/savings_plan -> recurring_payment_id, fn_recurring_owner), wird abgelehnt ({ok:false}) -> Aenderung
--   ueber das jeweilige set_<entity>-Tool (sonst Verwaisen der FK beim Split).
--   Betrags-Aenderung = history-erhaltender Validity-Split ("effective date") ueber den
--   gemeinsamen Helfer fn_split_recurring_payment (Vorzeichen aus der alten Zeile; Ziel-Konto, Status, Ende,
--   Rhythmus-Anker geerbt; Guards s. dort). Sonst (kein amount) in place: status (pause/resume),
--   valid_to (beenden), name, schedule_day_of_month, notes.
--   Status, Ende, Name und Notiz (ohne amount) gelten fuer die Zahlung, nicht fuer ein Glied: Ein Ende verteilt fn_set_recurring_chain_end auf die Kette,
--   Status, Name und Notiz gehen an alle nicht beendeten Glieder (Status mit amount nur an die neue bzw. korrigierte Zeile: „laeuft wieder ab ... mit ...“).
--   Geplante Aenderung (Zeile mit Vorgaenger, Beginn ab heute, nichts erledigt; ohne Vorgaenger = noch nicht begonnene Zahlung, dort auch ein frueherer Stichtag): amount zum selben Stichtag (valid_from, leer = heute)
--   korrigiert sie in place (fn_change_owned_recurring; split=false, ohne previous_id), Name/Notiz/Ende/executed_by gehen mit. Ein
--   frueherer Stichtag oder eine schon gekuendigte Aenderung (auch bei einem neuen Tag) -> code planned_change mit planned_from, planned_amount.
--   Neuer Buchungstag (Monats-Rhythmus): jeder Monat behaelt genau einen Termin (fn_recurring_day_shift). Ohne erledigte Termine
--   dieser Zeile Neu-Anker in place (first_payment_date = neuer Tag im Startmonat, valid_from zieht bei frueherem Tag mit, Untergrenze
--   Eroeffnungssaldo beider Konten und letzter Termin eines Vorgaengers, dessen Ende folgt; ein Ende wird so verschoben, dass der
--   letzte Termin bleibt). Mit erledigten Terminen Split ab dem Tag nach dem letzten (split=true, previous_id).
--   valid_to-Eingabe ist inklusiv (letzter gueltiger Tag, wie der Nutzer es sagt); gespeichert wird
--   exklusiv (+1 Tag, Konvention [valid_from, valid_to)). Das LLM rechnet nicht.
--   Eingabe jsonb: recurring_payment_id (vom Werkzeug aufgeloest), amount (positiver Betrag -> Split),
--   valid_from (Stichtag des Splits; default heute), status, valid_to, schedule_day_of_month,
--   name, notes, chat_id (opt, fuer den Cashflow-Hinweis), until_free_money (true: das Ende setzt die DB,
--   fn_transfer_free_end; nur freistehende Uebertraege, nicht zusammen mit amount oder valid_to). Jede Ablehnung nach dem
--   ersten Schreiben rollt alles per Savepoint zurueck (SQLSTATE LA002).
--   Status active (Start = valid_from, fruehestens heute; R__fn_resume_recurring_chain.sql): am Start beendet, Start vor einem schon
--   eingetragenen Neustart oder neuer Tag in der Pause -> fn_resume_recurring_terms (amount, Tag, Ende gelten dafuer); nur pausiert -> ab heute fortsetzen (fn_resume_recurring_chain, Termine
--   aus der Pause werden uebersprungen) und mit amount danach ab heute teilen, oder ab einem spaeteren Tag (fn_resume_recurring_from;
--   mit amount wie bisher nur teilen). Kommt danach kein Termin mehr: code no_payment_left.
--   Ist der Kopf aktiv, gilt active neben Name, Notiz oder executed_by als bloss mitgeschickt und aendert nichts, neben Betrag, Tag oder
--   Ende nur, wenn die Zahlung heute laeuft: Sonst weckte ein Umbenennen ein pausiertes Glied samt seinen alten Terminen.
--   executed_by (opt, bank|manual): Nutzerangabe zu einem Uebertrag (Dauerauftrag bei der Bank oder der Nutzer ueberweist
--   selbst; leer = unveraendert). Wird auf alle noch laufenden Glieder der Kette geschrieben (Berater-Alarm liest den Kopf,
--   die Uebersicht das gueltige Glied: beide muessen dasselbe zeigen) und mit amount zusaetzlich auf die neue Split-Zeile;
--   nur an Uebertraegen (Zeile mit Ziel-Konto), sonst {ok:false}. Steuert nur Hinweise, nie die Buchung.
--   RUECKGABE: {ok:true, recurring_payment_id, split}; mit status status_before (Glied, das heute gilt, sonst das naechste; ended =
--   beendet) und status_after (gleich = es aendert sich nichts); beim Fortsetzen resumed true und
--   first_due = naechster Termin ab dem Start; bei split=true zusaetzlich previous_id; mit amount oder einem
--   wirklich neuen Tag first_due (erster noch offener Termin mit den neuen Bedingungen, fn_recurring_first_due; eigenes Feld wie
--   execution, Karte und Antwort lesen es); bei einem Uebertrag zusaetzlich
--   execution (aufgeloest bank|manual|unknown, fn_transfer_executed_by; eigenes Feld, nicht unter effective: das Gate mischt
--   effective in den echten Write); effective (aufgeloeste relative Daten, bei until_free_money zusaetzlich das
--   berechnete Ende aus fn_transfer_free_end); die Keys von fn_cashflow_coverage_fold; card_lines = Bank-Hinweis
--   (fn_bank_note_recorded: pausieren/valid_to -> bank_stop ueber fn_bank_stop_note_told, amount/schedule_day_of_month/
--   Fortsetzen -> bank_change; leer bei until_free_money, Name/Notiz, executed_by manual), davor beim Fortsetzen die
--   uebersprungenen Termine und entfallene geplante Aenderungen (fn_recurring_resume_note).
--   Seiteneffekt des Bank-Hinweises: offener Bank-Punkt in finance.bank_todos (fn_bank_note_recorded, auch bei
--   until_free_money ohne Kartenzeile), bei bank_stop zusaetzlich der Merker finance:bank_end (fn_bank_stop_note_told).
--   Korrigierbar (nicht aufloesbares Datum -> code invalid_date, entitaets-besessen, amount<=0 oder unlesbar
--   (fn_resolve_numeric_inputs), ungueltiger executed_by
--   oder an einem Nicht-Uebertrag, until_free_money zusammen mit amount/valid_to, Ablehnung von fn_transfer_free_end,
--   ungueltiger schedule_day_of_month (fn_schedule_dom_reason),
--   planned_change (oben) und ein Ende vor dem Stichtag der Korrektur, Split-Guards des Helfers inkl. last_booked und day_before_start, neuer Tag an einem Glied mit Nachfolger: code has_successor, neuer Tag ohne Monats-Rhythmus: day_not_monthly, vor der ersten Zahlung schon vorbei: day_in_past,
--   already_active, pause_period (paused mit kuenftigem valid_from oder mit valid_to), no_payment_left, Ende vor dem allerersten Termin: end_before_first_payment mit first_payment)
--   -> {ok:false}.
--   handoff_task_id (optional): Eintrag einer vereinbarten Plan-Aufgabe -> finance.fn_with_handoff (Pruefung, Abschluss
--   im selben Write, Kartenzeile core.hitl.handoff_note).
-- ============================================================
CREATE OR REPLACE FUNCTION finance.fn_set_recurring_payment(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_id       INT      := (p->>'recurring_payment_id')::int;
    v_amount   NUMERIC  := finance.fn_parse_numeric_or_null(p, 'amount', true);   -- positiver Magnitude-Betrag
    v_from     DATE;                                         -- Stichtag fuer den Split
    v_status   finance.payment_status := NULLIF(p->>'status', '')::finance.payment_status;
    v_to       DATE;                                         -- inklusive Eingabe -> exklusiv gespeichert
    v_dom      SMALLINT := NULLIF(p->>'schedule_day_of_month', '')::smallint;
    v_row      finance.recurring_payments%ROWTYPE;
    v_owner    TEXT;
    v_signed   NUMERIC;
    v_split_at DATE;   -- hier wird geteilt; NULL = in place
    v_eff_from DATE;
    v_core     JSONB;     -- Erfolgs-Kern beider Zweige (Split/In-Place) vor dem Cashflow-Fold
    v_dates    JSONB;
    v_free     BOOLEAN := COALESCE(NULLIF(p->>'until_free_money', '')::boolean, false);
    v_end      JSONB   := '{}'::jsonb;
    v_exec     TEXT    := NULLIF(p->>'executed_by', '');
    v_shift    RECORD;
    v_done     DATE;
    v_vf       DATE;
    v_prev_id  INT;
    v_day_moves BOOLEAN;
    v_nums     JSONB;
    v_fix      BOOLEAN := false;   -- amount korrigiert eine geplante Aenderung in place
    v_reject   JSONB;              -- Ablehnung nach dem ersten Schreiben: der Savepoint rollt zurueck, die Variable bleibt
    v_start    DATE;               -- ab wann „aktiv“ gilt
    v_ended    BOOLEAN;
    v_before   TEXT;
    v_after    TEXT;
    v_resume   JSONB   := '{}'::jsonb;
    v_woke     BOOLEAN := false;   -- eine pausierte oder beendete Zahlung laeuft wieder
    v_first    DATE;
    v_terms    BOOLEAN;
    v_label    BOOLEAN;
BEGIN
    -- Vereinbarte Plan-Aufgabe (Uebergabe Berater -> Buchhalter): pruefen, schreiben, abschliessen in einer Transaktion
    IF NULLIF(btrim(COALESCE(p->>'handoff_task_id', '')), '') IS NOT NULL THEN
        RETURN finance.fn_with_handoff('finance.fn_set_recurring_payment(jsonb)'::regprocedure, p);
    END IF;
    -- unlesbarer Betrag -> {ok:false}; sonst bliebe der alte Betrag still stehen (leer = unveraendert)
    v_nums := finance.fn_resolve_numeric_inputs(p, ARRAY['amount']);
    IF NOT (v_nums->>'ok')::boolean THEN RETURN v_nums; END IF;
    p := v_nums->'p';
    -- relative Datumsangaben ("in 1 month") -> ISO; nicht aufloesbar -> {ok:false, code:'invalid_date'}
    v_dates := core.fn_resolve_input_dates(p, ARRAY['valid_from', 'valid_to']);
    IF NOT (v_dates->>'ok')::boolean THEN RETURN v_dates; END IF;
    p := v_dates->'p';
    v_from := NULLIF(p->>'valid_from', '')::date;
    v_to   := NULLIF(p->>'valid_to', '')::date + 1;
    IF finance.fn_schedule_dom_reason(v_dom) IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'reason', finance.fn_schedule_dom_reason(v_dom));
    END IF;
    SELECT * INTO v_row FROM finance.recurring_payments WHERE id = v_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Recurring payment % not found.', v_id;
    END IF;

    -- Standalone-Guard: entitaets-besessene Zeilen -> ueber das set_<entity>-Tool. Die eine Besitzer-Abfrage
    -- fn_recurring_owner erkennt auch Vorgaenger-Glieder einer Entitaets-Kette (Kopf-Regel).
    v_owner := replace(finance.fn_recurring_owner(v_id), '_', ' ');
    IF v_owner IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'This recurring payment belongs to a ' || v_owner || '; change it via that entity set tool, not directly.');
    END IF;
    IF v_exec IS NOT NULL AND v_exec NOT IN ('bank', 'manual') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'executed_by must be "bank" (standing order at the bank) or "manual" (the user transfers it themselves), got "' || v_exec || '". Leave it empty when the user did not say.');
    END IF;
    IF v_exec IS NOT NULL AND v_row.target_account_id IS NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'executed_by only applies to a transfer between own accounts; this payment goes to an outside party.');
    END IF;
    IF v_free AND (v_amount IS NOT NULL OR v_to IS NOT NULL) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', '"Until the free money is used up" sets the end itself - change the amount or name an end date in a separate step.');
    END IF;

    IF v_status = 'paused' AND (v_from > core.fn_today() OR v_to IS NOT NULL) THEN   -- pausierte sonst sofort und beendete die Zahlung zu valid_to
        RETURN jsonb_build_object('ok', false, 'code', 'pause_period',
            'reason', 'A pause always starts today and has no end date; nothing was changed. Make single steps, each with its own card. Start later: only valid_to = the last day it still runs. Start today: only status paused. Once that is confirmed: status active with valid_from = the day it runs again'
                   || COALESCE(' and valid_to = ' || finance.fn_recurring_last_valid_day(v_id) || ' (its current end, lost otherwise)', '') || '.');
    END IF;
    IF v_amount <= 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'Amount must be a positive number, got ' || v_amount || '.');
    END IF;
    v_reject := COALESCE(finance.fn_recurring_day_reject(v_id, v_dom), finance.fn_recurring_day_past(v_id, v_dom, v_from));
    IF v_reject IS NOT NULL THEN
        RETURN v_reject;
    END IF;

    -- Status vorher: das heute geltende Glied, nicht der Kopf (der ist bei „laeuft wieder ab dem Stichtag“ schon aktiv)
    v_start := GREATEST(COALESCE(v_from, core.fn_today()), core.fn_today());
    v_ended := finance.fn_recurring_chain_ended(v_id, v_start);
    SELECT CASE WHEN finance.fn_recurring_chain_ended(v_id, core.fn_today()) OR (r.valid_from > core.fn_today() AND r.predecessor_id IS NOT NULL)
                THEN 'ended' ELSE r.status::text END INTO v_before   -- auch in der Luecke vor einem eingetragenen Neustart
      FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(v_id))
     ORDER BY (r.valid_to IS NULL OR (r.valid_to > core.fn_today() AND r.valid_to > r.valid_from)) DESC, r.valid_from, r.id LIMIT 1;
    IF v_status = 'paused' AND EXISTS (SELECT 1 FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(v_id))
                                          AND r.status = 'active' AND (r.valid_to IS NULL OR r.valid_to > core.fn_today())) THEN
        v_before := 'active';   -- auch „laeuft wieder ab ...“ wird mit angehalten
    END IF;
    v_after := v_before;
    IF v_status = 'active' AND v_row.status = 'active' AND v_from IS NULL THEN   -- bloss mitgeschickt? (Kopf der fn)
        v_terms := v_amount IS NOT NULL OR v_to IS NOT NULL OR v_dom IS NOT NULL OR v_free;
        v_label := COALESCE(NULLIF(p->>'name', ''), NULLIF(p->>'notes', ''), v_exec) IS NOT NULL;
        IF (CASE WHEN v_terms THEN NOT v_ended AND v_before = 'active' ELSE v_label END) THEN
            v_status := NULL;
        END IF;
    END IF;

    -- Neuer Buchungstag (Monats-Rhythmus, anderer Tag)? Ein Glied mit Nachfolger (geplante Aenderung schon angelegt) lehnt
    -- beide Zweige ab: der Tag gehoert der ganzen Kette, ein Split am mittleren Glied gabelte sie
    SELECT * INTO v_shift FROM finance.fn_recurring_day_shift(v_id, v_row.valid_from, v_dom);
    v_ended := v_ended AND v_status = 'active';   -- ab hier: die Zahlung wird wieder aufgenommen
    v_day_moves := v_shift.start_date IS NOT NULL AND NOT v_ended;
    -- Vor dem Stichtag gekuendigt: der Kopf ist leer, ein neuer Tag wirkte dort nie (derselbe Tag geht durch)
    IF NOT v_ended AND v_row.predecessor_id IS NOT NULL AND v_row.valid_to <= v_row.valid_from AND v_row.schedule_unit = 'month'
       AND v_dom IS DISTINCT FROM COALESCE(v_row.schedule_day_of_month, extract(day FROM v_row.first_payment_date)::smallint) AND v_dom IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false, 'code', 'planned_change',
            'reason', 'New terms are already entered from ' || v_row.valid_from || ' (amount ' || abs(v_row.amount) || '). The payment ends before that '
                   || 'date, so they never apply. Delete the planned change first, then change the debit day.',
            'planned_from', v_row.valid_from, 'planned_amount', abs(v_row.amount));
    END IF;
    IF v_day_moves THEN
        SELECT s.valid_from INTO v_vf FROM finance.recurring_payments s WHERE s.predecessor_id = v_id ORDER BY s.valid_from LIMIT 1;
        IF FOUND THEN
            RETURN jsonb_build_object('ok', false, 'code', 'has_successor',
                'reason', 'This entry is followed by a planned change from ' || v_vf || '. Change the debit day on that later '
                       || 'entry (it is the current terms from then on), or first remove the planned change.',
                'successor_valid_from', v_vf);
        END IF;
    END IF;

    -- Ab hier wird geschrieben: Eine Ablehnung setzt v_reject und wirft LA002, der Savepoint rollt alles zurueck
    BEGIN
    IF v_status = 'active' THEN
        v_resume := finance.fn_resume_recurring_terms(v_id, v_start, (CASE WHEN v_row.amount < 0 THEN -1 ELSE 1 END) * v_amount, v_dom, v_to);
        IF v_resume IS NOT NULL THEN
            v_amount := NULL;   -- Betrag und Tag stehen schon auf dem neuen Glied
            v_day_moves := false;
        ELSIF v_start = core.fn_today() THEN
            v_resume := finance.fn_resume_recurring_chain(v_id, v_start);
            v_woke   := (v_resume->>'resumed')::int > 0;
        ELSIF v_amount IS NULL THEN
            v_resume := finance.fn_resume_recurring_from(v_id, v_start);
        ELSE
            v_woke := v_row.status = 'paused';
        END IF;
        IF (v_resume->>'ok')::boolean IS FALSE THEN
            v_reject := v_resume;
            RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'resume rejected';
        END IF;
        IF v_resume ? 'recurring_payment_id' THEN
            v_woke := true;
            v_id   := (v_resume->>'recurring_payment_id')::int;
            v_prev_id := (v_resume->>'previous_id')::int;
        END IF;
        SELECT * INTO v_row FROM finance.recurring_payments WHERE id = v_id;
    END IF;

    IF v_amount IS NOT NULL THEN
        v_eff_from := CASE WHEN v_woke THEN v_start ELSE COALESCE(v_from, CURRENT_DATE) END;
        -- Vorzeichen aus der bestehenden Zeile uebernehmen (+ Einnahme / - Ausgabe).
        v_signed := (CASE WHEN v_row.amount < 0 THEN -1 ELSE 1 END) * v_amount;
        -- Geplante Aenderung oder noch nicht begonnene Zahlung: ein Split am eigenen Beginn oder davor ist unmoeglich -> Korrektur in place oder Ablehnung
        IF v_row.valid_from >= core.fn_today() AND v_eff_from <= v_row.valid_from
           AND NOT EXISTS (SELECT 1 FROM finance.recurring_payments s WHERE s.predecessor_id = v_id)
           AND COALESCE(finance.fn_recurring_last_done(v_id) < v_row.valid_from, true) THEN
            IF v_row.predecessor_id IS NOT NULL AND (v_eff_from < v_row.valid_from OR v_row.valid_to <= v_row.valid_from) THEN
                v_reject := jsonb_build_object('ok', false, 'code', 'planned_change',
                    'reason', 'New terms are already entered from ' || v_row.valid_from || ' (amount ' || abs(v_row.amount) || '). '
                           || CASE WHEN v_row.valid_to <= v_row.valid_from
                                   THEN 'The payment ends before that date, so they never apply. Delete the planned change first, then change the amount.'
                                   ELSE 'To correct them, use valid_from ' || v_row.valid_from || '. For an earlier change, delete the planned change first.' END,
                    'planned_from', v_row.valid_from, 'planned_amount', abs(v_row.amount));
                RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'planned_change';
            END IF;
            IF v_to <= v_row.valid_from THEN
                v_reject := jsonb_build_object('ok', false,
                    'reason', 'The end date (last valid day ' || (v_to - 1) || ') must not be before the effective date ' || v_row.valid_from || '.');
                RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'end before effective date';
            END IF;
            v_core := finance.fn_change_owned_recurring(v_id, v_row.valid_from, v_signed, NULL, NULL, v_dom);
            IF (v_core->>'ok')::boolean IS DISTINCT FROM true THEN
                v_reject := v_core;
                RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'rejected';
            END IF;
            v_fix := true;
        END IF;
    END IF;

    IF v_amount IS NOT NULL AND NOT v_fix THEN
        v_split_at := v_eff_from;
    ELSIF v_day_moves AND NOT v_fix THEN
        -- Neuer Buchungstag: jeder Monat behaelt genau einen Termin (fn_recurring_day_shift). Regel wie fn_change_owned_recurring:
        -- noch nichts erledigt und vor heute nichts faellig -> Neu-Anker in place (Start zieht auf den neuen Tag im Startmonat
        -- mit, fn_recurring_reanchor_day). Sonst bleiben erledigte und ueberfaellige Termine am alten Tag -> Split ab
        -- max(heute, letzter erledigter Termin + 1); die uebrigen Felder gelten dann fuer die neue Zeile.
        SELECT max(x.d) INTO v_done FROM (
            SELECT max(recurring_due_date) AS d FROM finance.transactions WHERE recurring_payment_id = v_id
            UNION ALL
            SELECT max(due_date) FROM finance.recurring_payment_skips WHERE recurring_payment_id = v_id) x;
        IF v_done IS NULL AND COALESCE(v_from <= v_row.valid_from, true) AND NOT EXISTS (SELECT 1 FROM finance.fn_schedule_occurrences(
               v_row.first_payment_date, v_row.schedule_interval, v_row.schedule_unit, v_row.schedule_day_of_month,
               v_row.schedule_days_of_month, v_row.valid_from, core.fn_today() - 1)) THEN
            PERFORM finance.fn_recurring_reanchor_day(v_id, v_dom);
        ELSE
            v_split_at := GREATEST(core.fn_today(), v_done + 1, v_from);
        END IF;
    END IF;
    IF v_split_at IS NOT NULL THEN
        -- Validity-Split ueber den gemeinsamen Helfer (Guards + Vererbung dort; {ok:false} = kein Write). Ohne amount bleibt der Betrag
        v_core := finance.fn_split_recurring_payment(
            v_id, finance.fn_recurring_day_from(v_id, v_split_at, v_dom), v_signed, NULL, NULL, v_dom, NULLIF(p->>'name', ''), NULLIF(p->>'notes', ''), v_to);
        IF (v_core->>'ok')::boolean IS DISTINCT FROM true THEN
            v_reject := v_core;
            RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'rejected';
        END IF;
        v_prev_id := v_id;
        v_id := (v_core->>'recurring_payment_id')::int;
    END IF;

    IF v_amount IS NOT NULL AND NOT v_fix THEN
        -- Ein mitgenannter Status gilt fuer die neue Zeile ("laeuft wieder, ab 1.11. 3200"); sonst erbt sie den alten.
        IF v_status IS NOT NULL THEN
            UPDATE finance.recurring_payments SET status = v_status WHERE id = v_id;
        END IF;
        v_core := jsonb_build_object('ok', true, 'recurring_payment_id', v_id, 'split', true, 'previous_id', v_prev_id);
    ELSE
        -- in place (kein Betrag oder schon korrigierte geplante Aenderung); until_free_money: Ende aus der Projektion
        UPDATE finance.recurring_payments SET
            name                  = COALESCE(NULLIF(p->>'name', ''), name),
            status                = CASE WHEN v_status = 'paused' OR v_fix THEN COALESCE(v_status, status) ELSE status END,
            schedule_day_of_month = COALESCE(v_dom, schedule_day_of_month),
            notes                 = COALESCE(NULLIF(p->>'notes', ''), notes)
        WHERE id = v_id;
        IF v_to IS NOT NULL THEN
            SELECT finance.fn_schedule_first_from(r.first_payment_date, r.schedule_interval, r.schedule_unit, r.schedule_day_of_month,
                                                  r.schedule_days_of_month, r.valid_from) INTO v_first
              FROM finance.recurring_payments r WHERE r.id IN (SELECT finance.fn_recurring_lineage(v_id)) ORDER BY r.valid_from, r.id LIMIT 1;
            PERFORM finance.fn_set_recurring_chain_end(v_id, v_to);
            v_reject := finance.fn_recurring_end_reject(v_first, v_to);
            IF v_reject IS NOT NULL THEN
                RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'end before first payment';
            END IF;
        END IF;
        -- Name und Notiz: auch das laufende Glied vor einer geplanten Aenderung, sonst gingen sie mit deren Loeschen verloren.
        -- Mit amount (v_fix) beschreiben sie die Aenderung, wie beim Split
        IF NOT v_fix THEN
            UPDATE finance.recurring_payments SET
                name  = COALESCE(NULLIF(p->>'name', ''), name),
                notes = COALESCE(NULLIF(p->>'notes', ''), notes)
            WHERE id IN (SELECT finance.fn_recurring_lineage(v_id)) AND id <> v_id
              AND (valid_to IS NULL OR valid_to > core.fn_today());
        END IF;
        -- Status gilt fuer die Zahlung, nicht fuer ein Glied (Kaskade wie fn_set_savings_plan): sonst lebt eine pausierte
        -- Zahlung ueber ihren aktiven Nachfolger weiter (fn_recurring_effective). Fortgesetzt ist sie schon oben.
        IF v_status = 'paused' AND NOT v_fix THEN
            UPDATE finance.recurring_payments SET status = v_status
            WHERE id IN (SELECT finance.fn_recurring_lineage(v_id)) AND id <> v_id
              AND (valid_to IS NULL OR valid_to > CURRENT_DATE);
        END IF;
        IF v_free THEN
            v_end := finance.fn_transfer_free_end(v_id);
            IF (v_end->>'ok')::boolean IS DISTINCT FROM true THEN
                v_reject := v_end;
                RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'until_free_money rejected';
            END IF;
            v_end := v_end - 'ok' - 'horizon_end';
        END IF;
        v_core := jsonb_build_object('ok', true, 'recurring_payment_id', v_id, 'split', v_prev_id IS NOT NULL)
               || CASE WHEN v_prev_id IS NOT NULL THEN jsonb_build_object('previous_id', v_prev_id) ELSE '{}'::jsonb END;
    END IF;
    -- executed_by gilt fuer die Zahlung, nicht fuer ein Glied: dieses und alle noch laufenden Glieder der Kette
    IF v_exec IS NOT NULL THEN
        UPDATE finance.recurring_payments SET executed_by = v_exec
         WHERE id = (v_core->>'recurring_payment_id')::int
            OR (id IN (SELECT finance.fn_recurring_lineage(v_id)) AND (valid_to IS NULL OR valid_to > core.fn_today()));
    END IF;
    IF v_status = 'active' THEN
        v_after := CASE WHEN v_woke THEN 'active' ELSE v_before END;
        v_first := finance.fn_recurring_next_open((v_core->>'recurring_payment_id')::int, v_start);
        IF v_first IS NULL THEN
            v_done   := finance.fn_recurring_last_valid_day((v_core->>'recurring_payment_id')::int);
            v_reject := jsonb_build_object('ok', false, 'code', 'no_payment_left', 'last_valid_day', v_done,
                'reason', 'Nothing was changed: no payment would be left from ' || v_start || ' on' || COALESCE(' (last valid day ' || v_done || ')', '')
                       || '. Ask the user until when it should run and pass that end date (valid_to), or pass a start (valid_from) after the current end.');
            RAISE EXCEPTION USING ERRCODE = 'LA002', MESSAGE = 'no payment left';
        END IF;
    ELSIF v_status = 'paused' THEN
        v_after := 'paused';
    END IF;
    EXCEPTION WHEN SQLSTATE 'LA002' THEN
        RETURN v_reject;
    END;
    IF NULLIF(p->>'status', '') IS NOT NULL THEN
        v_core := v_core || jsonb_build_object('status_before', v_before, 'status_after', v_after);
    END IF;
    -- Ab welchem Termin Betrag/Tag gelten: aus der DB, nie vom Modell abgeleitet (Karte + Antwort lesen es read-only)
    IF v_woke THEN
        v_core := v_core || jsonb_build_object('first_due', v_first, 'resumed', true);
        IF v_from IS NOT NULL THEN
            v_dates := jsonb_set(v_dates, '{resolved,valid_from}', to_jsonb(v_start));   -- „seit 15.11.“ gilt ab heute: Karte = Write
        END IF;
    ELSIF v_amount IS NOT NULL OR v_day_moves THEN
        v_core := v_core || jsonb_build_object('first_due',
            finance.fn_recurring_first_due((v_core->>'recurring_payment_id')::int));
    END IF;

    -- Cashflow-Sofort-Hinweis (Event-Fold, geteilt von beiden Erfolgs-Zweigen). Post-State nach dem
    -- Write aus monthly_cashflow_summary. Stichtag-Grenze: bei zukuenftig datierter Erhoehung bleibt die alte
    -- Zeile massgeblich (fn_recurring_effective: laufendes aktives Glied vor dem Nachfolger) -> die Live-View zeigt den
    -- noch geltenden Ist-Stand, der Fold feuert korrekterweise jetzt nicht; der periodische Cron faengt es, wenn der
    -- Stichtag erreicht ist. Bei Stichtag heute spiegelt die View exakt die neue Zeile; laeuft die Zahlung gerade nicht
    -- (pausiert, „laeuft wieder ab ...“), zaehlt die neue Zeile, sobald sie im Fenster liegt. Der eine Fold-Helfer
    -- fn_cashflow_coverage_fold (Pflichtausgaben > Einnahmen, gelatcht, Re-Arm bei Erholung; geteilt mit
    -- fn_create_recurring_payment) -> Note (advisory, nicht-blockierend).
    -- Ausfuehrung eines Uebertrags (Schlusssatz der Karte) als eigenes Feld, nicht unter effective (siehe Header)
    IF v_row.target_account_id IS NOT NULL THEN
        v_core := v_core || jsonb_build_object('execution',
            finance.fn_transfer_executed_by((v_core->>'recurring_payment_id')::int));
    END IF;
    -- Bank-Hinweis: Aussetzen/Beenden -> bank_stop, Betrag/Tag/Fortsetzen -> bank_change; until_free_money hat seinen
    -- eigenen Schlusssatz im Werkzeug, Name/Notiz und unveraenderte Werte (gleicher Status/Tag) aendern bei der Bank nichts
    v_core := v_core || jsonb_build_object('card_lines', finance.fn_recurring_resume_note(
        COALESCE(v_resume->'skipped', '[]'::jsonb), COALESCE(v_resume->'dropped', '[]'::jsonb), abs(v_row.amount),
        (SELECT a.currency FROM finance.accounts a WHERE a.id = v_row.account_id)) || CASE
        WHEN v_free THEN (SELECT '[]'::jsonb FROM finance.fn_bank_note_recorded((v_core->>'recurring_payment_id')::int, 'bank_change'))
        WHEN NOT v_woke AND ((v_status = 'paused' AND v_before <> 'paused') OR v_to IS NOT NULL)
            THEN finance.fn_bank_stop_note_told((v_core->>'recurring_payment_id')::int)
        WHEN v_amount IS NOT NULL OR (v_dom IS NOT NULL AND v_dom IS DISTINCT FROM v_row.schedule_day_of_month)
             OR v_woke
            THEN finance.fn_bank_note_recorded((v_core->>'recurring_payment_id')::int, 'bank_change')
        ELSE '[]'::jsonb END);
    RETURN v_core || jsonb_build_object('effective', (v_nums->'resolved') || COALESCE(v_dates->'resolved', '{}'::jsonb) || v_end)
                  || finance.fn_cashflow_coverage_fold(p->>'chat_id');
END;
$$;
