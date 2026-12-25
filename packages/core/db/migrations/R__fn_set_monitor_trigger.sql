-- ============================================================
-- fn_set_monitor_trigger (ATOMIC WRITE — Monitor-Trigger aendern, Lifecycle inkl.)
--   Aufgerufen vom HITL-gegateten Tool agent.tool_set_monitor_trigger (nur Monitor-Agent).
--   Partielles UPDATE via COALESCE(NULLIF) — "nicht gesendet = unveraendert". Aufloesung
--   per (domain, label) ueber fn_resolve_monitor_trigger (0 -> {ok:false, available_labels}; >1 -> {ok:false, candidates}).
--   Lifecycle:
--     * status='armed' auf einem fired Trigger = Re-Arm (bewusster Akt): fired_at und
--       fail_streak werden geloescht, next_check_at = now (neue Epoche); date-Trigger mit vergangenem
--       due_date nur zusammen mit neuem due_date (sonst {ok:false})
--     * status='disabled' = parken (Due-Selection ueberspringt)
--     * jeder Statuswechsel loescht retired_by_plan_at
--     * reset_peak=true = Drawdown-Ratchet nullen (neue Referenz-Epoche; naechste
--       saubere Beobachtung seedet neu)
--   Typ-Wechsel wird abgelehnt (delete + create — die Feld-Konsistenz haengt am Typ).
--   Spec-Edits (Prompt/SQL/Methoden-Parameter) werden re-validiert (Repair-Flow: Quellen driften);
--   Paket-Methode: acquisition_params (Objekt) wird ueber die bestehende Spec gemergt (nur gesendete
--   Keys aendern sich) und von der validate_fn des Pakets geprueft/normalisiert (fn_monitor_validate_params);
--   ohne acquisition_params bleibt die Spec unberuehrt -> Disable/Re-Arm/Label gehen immer, auch wenn das Paket
--   der Methode gerade fehlt ("always silenceable").
--   Cadence-Aenderung re-anker next_check_at = now und setzt den Anker-Tag (anchor_day: heutiger Tag bei reinen Monaten, sonst leer); Web-Rate-Limit (>= 12h) gespiegelt.
--   Neue Frist oder Vorwarnzeit eines Termins: next_check_at rueckt hoechstens nach vorn, auf den Beginn der Vorwarnung (laeuft sie
--     schon: jetzt), sonst auf die Frist. Ein langer Rhythmus meldete sonst erst danach.
--   due_date: YYYY-MM-DD oder relativ ("+6 months") -> core.fn_resolve_date; ein neu gesendetes Datum in der
--     Vergangenheit -> {ok:false}.
--   max_jump_pct an einem drawdown-Trigger -> {ok:false} (CHECK monitor_triggers_drawdown_no_jump).
--   comparator nur gte|lte, Zahl-Felder als Text mit Punkt oder Komma (agent.fn_parse_decimal_or_null); sonst {ok:false}.
--   warn_days_before nur ganze Tage >= 0, reset_peak nur true/false; sonst {ok:false}.
--   Kinder-Sicht: eine bekannte Person ohne Haushalts-Sicht (core.fn_sender_is_household_restricted) -> {ok:false, reason:'household_only: ...'}.
--   Eingabe jsonb: label (Pflicht), domain (Default 'general'), new_label, status ('armed'|'disabled'), check_interval,
--     due_date, comparator, threshold_value, drawdown_pct, warn_days_before, expected_unit, min_plausible, max_plausible,
--     max_jump_pct, action_note, reset_peak, acquisition_prompt (web_search), acquisition_sql (sql),
--     acquisition_params (Paket-Methode), chat_id, trigger_type (nur Abgleich: abweichend -> {ok:false}).
--   Rueckgabe (Post-State): {ok:true, trigger_id, status, next_check_at,
--     check_interval, due_date, reference_value}.
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_set_monitor_trigger(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_domain  TEXT := COALESCE(NULLIF(trim(p->>'domain'), ''), 'general');
    v_r       RECORD;
    v_t       agent.monitor_triggers%ROWTYPE;
    v_new_label TEXT := NULLIF(trim(COALESCE(p->>'new_label', '')), '');
    v_status  TEXT := NULLIF(trim(COALESCE(p->>'status', '')), '');
    v_interval INTERVAL;
    v_interval_given BOOLEAN := false;
    v_anchor  INT;
    v_spec    JSONB;
    v_sql     TEXT;
    v_params  JSONB := p->'acquisition_params';
    v_val     JSONB;
    v_rearm   BOOLEAN := false;
    v_due     DATE;
    v_dchk    JSONB;
    v_warn    INT;
    v_mile    TIMESTAMPTZ;
    v_avail   JSONB;
    v_key     TEXT;
BEGIN
    -- Kinder-Sicht: eine bekannte Person ohne Haushalts-Sicht (Kind) legt keine Erinnerung auf Haushaltswerte an,
    -- aendert oder loescht keine; ohne chat_id (Cron, Systempfad) unveraendert. Vor jedem Probelauf und Write.
    IF core.fn_sender_is_household_restricted(p->>'chat_id') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'household_only: only the adults of the household can set up or change reminders here');
    END IF;
    -- Aufloesung (auch fired/disabled — Lifecycle braucht sie)
    SELECT * INTO v_r FROM agent.fn_resolve_monitor_trigger(p->>'label', v_domain, FALSE);
    IF v_r.hit_count = 0 THEN
        SELECT COALESCE(jsonb_agg(t.label ORDER BY t.label), '[]'::jsonb) INTO v_avail
        FROM agent.monitor_triggers t WHERE t.domain = v_domain;
        RETURN jsonb_build_object('ok', false,
            'reason', format('no trigger labeled "%s" in domain %s', COALESCE(p->>'label', ''), v_domain),
            'available_labels', v_avail);
    ELSIF v_r.hit_count > 1 THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'label is ambiguous — specify the domain',
            'candidates', v_r.candidates);
    END IF;

    SELECT * INTO v_t FROM agent.monitor_triggers WHERE id = v_r.id FOR UPDATE;

    -- Typ-Wechsel abgelehnt
    IF NULLIF(trim(COALESCE(p->>'trigger_type', '')), '') IS NOT NULL
       AND p->>'trigger_type' IS DISTINCT FROM v_t.trigger_type THEN
        RETURN jsonb_build_object('ok', false,
            'reason', format('trigger type cannot be changed (%s -> %s) — delete and create a new trigger',
                             v_t.trigger_type, p->>'trigger_type'));
    END IF;
    -- Zahl und Schalter vor dem UPDATE pruefen: dessen Casts wuerfen sonst
    IF NULLIF(trim(COALESCE(p->>'warn_days_before', '')), '') IS NOT NULL AND trim(p->>'warn_days_before') !~ '^[0-9]{1,5}$' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'warn_days_before must be a whole number of days (0 or more)');
    END IF;
    IF NULLIF(trim(COALESCE(p->>'reset_peak', '')), '') IS NOT NULL AND NOT pg_input_is_valid(trim(p->>'reset_peak'), 'boolean') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'reset_peak must be true or false');
    END IF;

    -- Status-Eingabe validieren (fired ist nie setzbar — das macht nur fn_monitor_evaluate)
    IF v_status IS NOT NULL AND v_status NOT IN ('armed', 'disabled') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'status must be armed (re-arm) or disabled — fired is set only by the monitor itself');
    END IF;
    v_rearm := (v_status = 'armed' AND v_t.status = 'fired');

    -- comparator nur gte|lte (ein unbekannter Wert blieb sonst still beim alten)
    IF NULLIF(trim(COALESCE(p->>'comparator', '')), '') IS NOT NULL AND trim(p->>'comparator') NOT IN ('gte', 'lte') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'comparator must be gte (fires at or above the threshold) or lte (at or below), got "'
                   || (p->>'comparator') || '"');
    END IF;
    -- Zahl-Felder als freier Text: unlesbar -> {ok:false} statt Cast-RAISE
    FOREACH v_key IN ARRAY ARRAY['threshold_value', 'drawdown_pct', 'min_plausible', 'max_plausible', 'max_jump_pct'] LOOP
        IF NULLIF(btrim(COALESCE(p->>v_key, '')), '') IS NOT NULL AND agent.fn_parse_decimal_or_null(p->>v_key) IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', v_key || ' is not a readable number (e.g. 1.5 or 1,5), got "' || (p->>v_key) || '"');
        END IF;
    END LOOP;
    IF v_t.trigger_type = 'drawdown' AND agent.fn_parse_decimal_or_null(p->>'max_jump_pct') IS NOT NULL THEN
        RETURN jsonb_build_object('ok', false,
            'reason', agent.fn_monitor_drawdown_jump_reason());
    END IF;

    -- check_interval (optional)
    IF NULLIF(trim(COALESCE(p->>'check_interval', '')), '') IS NOT NULL THEN
        BEGIN
            v_interval := (p->>'check_interval')::interval;
        EXCEPTION WHEN OTHERS THEN
            v_interval := NULL;
        END;
        IF v_interval IS NULL OR v_interval <= INTERVAL '0' THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'check_interval is not a valid positive interval, got ' || (p->>'check_interval'));
        END IF;
        v_interval_given := true;
    ELSE
        v_interval := v_t.check_interval;
    END IF;
    -- Ein neuer Rhythmus startet bei jetzt (next_check_at = NOW()): in reinen Monaten wird der heutige Tag der Anker-Tag, sonst entfaellt er.
    IF v_interval_given AND agent.fn_interval_months(v_interval) IS NOT NULL AND v_t.trigger_type <> 'date' THEN
        v_anchor := extract(day FROM core.fn_today())::int;
    END IF;
    IF v_t.acquisition_method = 'web_search' AND v_interval < INTERVAL '12 hours' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'web_search cadence must be at least 12 hours (max 2 checks per day per trigger)');
    END IF;

    -- Spec-Edits innerhalb der bestehenden Methode (Repair-Flow)
    v_spec := v_t.acquisition_spec;
    IF v_t.acquisition_method = 'web_search'
       AND NULLIF(trim(COALESCE(p->>'acquisition_prompt', '')), '') IS NOT NULL THEN
        v_spec := jsonb_build_object('prompt', trim(p->>'acquisition_prompt'));
    ELSIF v_t.acquisition_method = 'sql'
       AND NULLIF(trim(COALESCE(p->>'acquisition_sql', '')), '') IS NOT NULL THEN
        v_sql := regexp_replace(trim(p->>'acquisition_sql'), ';\s*$', '');
        IF v_sql !~* '^\s*select\y' OR position(';' in v_sql) > 0 OR length(v_sql) > 2000 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'acquisition_sql rejected: must be a single SELECT statement (no semicolons, max 2000 chars)');
        END IF;
        v_spec := jsonb_build_object('query', v_sql);
    ELSIF v_t.acquisition_method NOT IN ('web_search', 'sql', 'none')
          AND v_params IS NOT NULL AND jsonb_typeof(v_params) <> 'null'
          AND v_params NOT IN ('""'::jsonb, '{}'::jsonb) THEN
        -- Nicht-Objekt (z. B. der Build-Sentinel '__invalid_json__') -> fn_monitor_validate_params lehnt ab.
        v_val := agent.fn_monitor_validate_params(v_t.acquisition_method,
                     CASE WHEN jsonb_typeof(v_params) = 'object' THEN v_t.acquisition_spec || v_params ELSE v_params END);
        IF NOT COALESCE((v_val->>'ok')::boolean, false) THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_val->>'reason');
        END IF;
        v_spec := v_val->'spec';
    END IF;

    -- due_date (nur date-Typ sinnvoll; sonst ignoriert die Typ-CHECK den Wert ohnehin)
    -- Relative Angabe ("+6 months") rechnet die DB; Vergangenheits-Check nur fuer ein neu gesendetes Datum.
    IF NULLIF(trim(COALESCE(p->>'due_date', '')), '') IS NOT NULL THEN
        v_dchk := agent.fn_resolve_monitor_due(p->>'due_date');   -- die eine Regel (auch fuer die Karte im Tool)
        IF NOT (v_dchk->>'ok')::boolean THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_dchk->>'reason');
        END IF;
        v_due := (v_dchk->>'due_date')::date;
    END IF;
    -- Re-Arm eines Termins, dessen Datum vorbei ist, feuerte im naechsten Lauf sofort wieder -> neues Datum verlangen
    IF v_rearm AND v_t.trigger_type = 'date' AND v_due IS NULL AND v_t.due_date <= core.fn_today() THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'The date ' || v_t.due_date || ' of this reminder has passed - re-arming it without a new due_date '
                   || 'would fire again right away. Ask for the new date (e.g. the same day next year) and send it as due_date.');
    END IF;

    -- Naechster Meilenstein nach einer geaenderten Frist oder Vorwarnzeit (Kopf); ::timestamptz = Tagesbeginn wie in fn_monitor_evaluate
    v_warn := COALESCE(NULLIF(trim(p->>'warn_days_before'), '')::int, v_t.warn_days_before, 0);
    IF v_t.trigger_type = 'date' AND (COALESCE(v_due, v_t.due_date), v_warn) IS DISTINCT FROM (v_t.due_date, COALESCE(v_t.warn_days_before, 0)) THEN
        v_mile := CASE WHEN v_warn = 0 THEN COALESCE(v_due, v_t.due_date)::timestamptz
                       ELSE GREATEST(NOW(), (COALESCE(v_due, v_t.due_date) - v_warn)::timestamptz) END;
    END IF;

    BEGIN
        UPDATE agent.monitor_triggers SET
            label            = COALESCE(v_new_label, label),
            acquisition_spec = v_spec,
            comparator       = CASE WHEN NULLIF(trim(COALESCE(p->>'comparator','')),'') IN ('gte','lte')
                                    THEN p->>'comparator' ELSE comparator END,
            threshold_value  = COALESCE(agent.fn_parse_decimal_or_null(p->>'threshold_value'), threshold_value),
            drawdown_pct     = COALESCE(agent.fn_parse_decimal_or_null(p->>'drawdown_pct'), drawdown_pct),
            due_date         = COALESCE(v_due, due_date),
            warn_days_before = COALESCE(NULLIF(trim(p->>'warn_days_before'), '')::int, warn_days_before),
            expected_unit    = COALESCE(NULLIF(trim(COALESCE(p->>'expected_unit','')), ''), expected_unit),
            min_plausible    = COALESCE(agent.fn_parse_decimal_or_null(p->>'min_plausible'), min_plausible),
            max_plausible    = COALESCE(agent.fn_parse_decimal_or_null(p->>'max_plausible'), max_plausible),
            max_jump_pct     = COALESCE(agent.fn_parse_decimal_or_null(p->>'max_jump_pct'), max_jump_pct),
            action_note      = COALESCE(NULLIF(trim(COALESCE(p->>'action_note','')), ''), action_note),
            check_interval   = v_interval,
            next_check_at    = CASE WHEN v_rearm OR v_interval_given THEN NOW()
                                    WHEN v_mile IS NOT NULL THEN LEAST(next_check_at, v_mile) ELSE next_check_at END,
            anchor_day       = CASE WHEN v_interval_given THEN v_anchor ELSE anchor_day END,
            status           = COALESCE(v_status, status),
            retired_by_plan_at = CASE WHEN v_status IS NOT NULL AND v_status IS DISTINCT FROM status THEN NULL ELSE retired_by_plan_at END,
            fired_at         = CASE WHEN v_rearm THEN NULL ELSE fired_at END,
            fail_streak      = CASE WHEN v_rearm THEN 0 ELSE fail_streak END,
            reference_value  = CASE WHEN COALESCE(NULLIF(trim(COALESCE(p->>'reset_peak', '')), '')::boolean, false)
                                    THEN NULL ELSE reference_value END
        WHERE id = v_r.id;
    EXCEPTION
        WHEN unique_violation THEN
            RETURN jsonb_build_object('ok', false,
                'reason', format('a trigger labeled "%s" already exists in domain %s', v_new_label, v_domain));
        WHEN check_violation THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'constraint violation: ' || SQLERRM);
    END;

    SELECT * INTO v_t FROM agent.monitor_triggers WHERE id = v_r.id;
    RETURN jsonb_build_object(
        'ok', true,
        'trigger_id', v_t.id,
        'status', v_t.status,
        'next_check_at', v_t.next_check_at::text,
        'check_interval', v_t.check_interval::text,
        'due_date', v_t.due_date,
        'reference_value', v_t.reference_value);
END;
$$;
