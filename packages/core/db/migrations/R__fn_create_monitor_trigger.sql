-- ============================================================
-- fn_create_monitor_trigger (ATOMIC WRITE — Monitor-Trigger anlegen)
--   Aufgerufen vom HITL-gegateten Tool agent.tool_create_monitor_trigger (Monitor-Agent:
--   domain vom LLM aus bekanntem Set; Advisor-Binding: domain fix 'finance').
--   Alle DB-CHECKs sind hier als freundliche {ok:false}-Guards gespiegelt (kein RAISE
--   -> kein Owner-Alert; der Agent reicht reason an den Nutzer). Dublette via
--   unique_violation-Catch (UNIQUE(domain, lower(label)) ist das Gesetz).
--   probe_observation (optional): die vor dem Gate per fn_monitor_probe validierte
--   Test-Beschaffung — wird nach Approve als erste Observation geloggt und seedet
--   last_value. So startet kein Trigger mit ungetesteter Beschaffung.
--   Drawdown-Hoechststand (reference_value) ist abgeleitet: nur agent.fn_monitor_drawdown_reference (Reihe history_sql
--   bei sql, sonst der Probe-Wert); kein Eingabe-Feld. Karte (card_lines), Rueckgabe und Zeile tragen denselben Wert.
--   Beschaffungs-Methode: Core-Builtins web_search | sql | none direkt; jede andere Methode muss
--     eine verfuegbare Paket-Methode aus core.monitor_acquisition_methods sein (agent.fn_monitor_method_status) —
--     ihre acquisition_params prueft + normalisiert die validate_fn des Pakets (fn_monitor_validate_params).
--   Eingabe jsonb (Pflicht: label, trigger_type, check_interval): domain (default 'general'), label, trigger_type,
--     acquisition_method (default none), acquisition_prompt | acquisition_sql | acquisition_params (Paket-Methode, Objekt),
--     history_sql (Pflicht genau bei drawdown + sql: SELECT mit Zeilen (Datum, Wert) derselben Groesse; sonst {ok:false}),
--     comparator, threshold_value, drawdown_pct,
--     due_date (YYYY-MM-DD oder relativ "+6 months" -> core.fn_resolve_date; Vergangenheit -> {ok:false}),
--     warn_days_before (ganze Tage >= 0, sonst {ok:false}), expected_unit, min_plausible, max_plausible,
--     max_jump_pct (nicht bei drawdown, CHECK monitor_triggers_drawdown_no_jump -> {ok:false}),
--     check_interval (Text, z. B. '1 day'), action_note, probe_observation.
--     first_check (optional, Datum oder relativ, Regel agent.fn_resolve_monitor_due; Tagesbeginn = erster Lauf und Anker des
--     Rhythmus; leer = sofort; Vergangenheit/unlesbar -> {ok:false}; fester Monatstag als "next 28th"). Ein Rhythmus in
--     reinen Monaten (ausser Termin-Triggern) bekommt den Anker-Tag anchor_day (der Tag von "next 31st", sonst des Starts): fn_next_check
--     haelt ihn, ein 31. wird in kurzen Monaten zum Monatsende und kehrt zurueck. Zahl-Felder als Text mit Punkt oder Komma
--     (agent.fn_parse_decimal_or_null); unlesbar -> {ok:false}.
--     package (Lifecycle-Owner, Binding-fix, nie vom Modell; Default 'core'), chat_id (fuer die Kinder-Sicht-Pruefung).
--   Rueckgabe (Post-State): {ok:true, trigger_id, status:'armed', next_check_at,
--     check_interval (normalisiert — DB-berechnet), due_date (aufgeloest, nur date-Trigger), armed_count (Domain),
--     card_lines (Karten-Zeilen der DB-Werte, sonst []); nur drawdown zusaetzlich reference_value, reference_as_of,
--     reference_since, reference_basis (history|current|none)};
--     {ok:false, reason} fuer jede korrigierbare Ablehnung (Kinder-Sicht: reason beginnt mit "household_only").
--   Familie: agent.fn_monitor_drawdown_jump_reason() — der eine Ablehnungsgrund fuer max_jump_pct an einem
--     drawdown-Trigger (auch fn_set_monitor_trigger), IMMUTABLE text.
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_monitor_drawdown_jump_reason()
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT 'max_jump_pct cannot be set on a drawdown trigger: a crash IS a big jump, so the jump guard would discard a '
        || 'sudden crash, exactly the value that should fire the alert. Leave max_jump_pct empty - '
        || 'min_plausible/max_plausible still catch wrong magnitudes.';
$$;

CREATE OR REPLACE FUNCTION agent.fn_create_monitor_trigger(p jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    v_domain   TEXT := COALESCE(NULLIF(trim(p->>'domain'), ''), 'general');
    v_pkg      TEXT := lower(trim(COALESCE(p->>'package', 'core')));  -- Lifecycle-Owner (Binding-fix, nie vom Modell); Default core = Host
    v_label    TEXT := trim(COALESCE(p->>'label', ''));
    v_type     TEXT := NULLIF(trim(COALESCE(p->>'trigger_type', '')), '');
    v_method   TEXT := COALESCE(NULLIF(trim(p->>'acquisition_method'), ''), 'none');
    v_interval INTERVAL;
    v_spec     JSONB := '{}'::jsonb;
    v_prompt   TEXT;
    v_sql      TEXT;
    v_mst      JSONB;
    v_val      JSONB;
    v_unit     TEXT := NULLIF(trim(COALESCE(p->>'expected_unit', '')), '');
    v_min      NUMERIC := agent.fn_parse_decimal_or_null(p->>'min_plausible');
    v_max      NUMERIC := agent.fn_parse_decimal_or_null(p->>'max_plausible');
    v_jump     NUMERIC := agent.fn_parse_decimal_or_null(p->>'max_jump_pct');
    v_cmp      TEXT := NULLIF(trim(COALESCE(p->>'comparator', '')), '');
    v_thr      NUMERIC := agent.fn_parse_decimal_or_null(p->>'threshold_value');
    v_dd       NUMERIC := agent.fn_parse_decimal_or_null(p->>'drawdown_pct');
    v_hist     TEXT := NULLIF(trim(COALESCE(p->>'history_sql', '')), '');
    v_dref     JSONB;
    v_ref      NUMERIC;
    v_runit    TEXT;
    v_lines    JSONB := '[]'::jsonb;
    v_due      DATE;
    v_dchk     JSONB;
    v_warn     INT := 0;
    v_probe    JSONB := p->'probe_observation';
    v_probe_val NUMERIC;
    v_id       INT;
    v_next     TIMESTAMPTZ;
    v_norm_int TEXT;
    v_armed    INT;
    v_key      TEXT;
    v_first    DATE;
    v_anchor   INT;
BEGIN
    -- Kinder-Sicht: eine bekannte Person ohne Haushalts-Sicht (Kind) legt keine Erinnerung auf Haushaltswerte an,
    -- aendert oder loescht keine; ohne chat_id (Cron, Systempfad) unveraendert. Vor jedem Probelauf und Write.
    IF core.fn_sender_is_household_restricted(p->>'chat_id') THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'household_only: only the adults of the household can set up or change reminders here');
    END IF;
    -- Basis-Guards
    IF v_label = '' THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'label must be non-empty');
    END IF;
    IF v_type IS NULL OR v_type NOT IN ('threshold', 'drawdown', 'date', 'recurring_info') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'trigger_type must be one of threshold|drawdown|date|recurring_info, got ' || COALESCE(v_type, 'none'));
    END IF;
    v_mst := agent.fn_monitor_method_status(v_method);
    IF NOT COALESCE((v_mst->>'available')::boolean, false) THEN
        RETURN jsonb_build_object('ok', false,
            'reason', (v_mst->>'reason') || ' — use web_search|sql|none or an available package method');
    END IF;
    -- package = Lifecycle-Owner (Format-Guard spiegelt monitor_triggers_package_chk; CHECK = Backstop)
    IF v_pkg !~ '^[a-z0-9_]+$' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'invalid package (expect ^[a-z0-9_]+$): ' || v_pkg);
    END IF;

    -- Zahl-Felder als freier Text: unlesbar ("1.234,5", Einheit) -> {ok:false} statt Cast-RAISE
    FOREACH v_key IN ARRAY ARRAY['threshold_value', 'drawdown_pct', 'min_plausible',
                                 'max_plausible', 'max_jump_pct'] LOOP
        IF NULLIF(btrim(COALESCE(p->>v_key, '')), '') IS NOT NULL AND agent.fn_parse_decimal_or_null(p->>v_key) IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', v_key || ' is not a readable number (e.g. 1.5 or 1,5), got "' || (p->>v_key) || '"');
        END IF;
    END LOOP;

    -- check_interval parsen (Roh-Wert vom Nutzer, die DB normalisiert)
    BEGIN
        v_interval := (p->>'check_interval')::interval;
    EXCEPTION WHEN OTHERS THEN
        v_interval := NULL;
    END;
    IF v_interval IS NULL OR v_interval <= INTERVAL '0' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'check_interval is not a valid positive interval (e.g. ''12 hours'', ''1 day'', ''2 weeks''), got ' || COALESCE(p->>'check_interval', 'none'));
    END IF;

    -- first_check (optional): Anker des ersten Laufs ("jeden Montag" ab dem naechsten Montag), sonst sofort
    IF NULLIF(btrim(COALESCE(p->>'first_check', '')), '') IS NOT NULL THEN
        v_dchk := agent.fn_resolve_monitor_due(p->>'first_check');   -- dieselbe Regel wie due_date und die Karte
        IF NOT (v_dchk->>'ok')::boolean THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'first_check: ' || replace(v_dchk->>'reason', 'due_date', 'the start date'));
        END IF;
        v_first := (v_dchk->>'due_date')::date;
    END IF;
    -- Anker-Tag eines Rhythmus in reinen Monaten (Termin-Trigger ausgenommen: ihr Slot wird auf Frist/Warnbeginn gekappt): der gewuenschte
    -- Tag, bei "next 31st" die 31 und nicht der geklemmte erste Termin, sonst der Tag des Starts (ohne first_check: heute).
    IF agent.fn_interval_months(v_interval) IS NOT NULL AND v_type <> 'date' THEN
        v_anchor := COALESCE(CASE WHEN lower(p->>'first_check') ~ '^\s*end\s+of\s' THEN 31 END,   -- Monatsende bleibt Monatsende
                             (regexp_match(lower(COALESCE(p->>'first_check', '')), '^\s*next\s+(\d{1,2})(?:st|nd|rd|th)\s*$'))[1]::int,
                             extract(day FROM COALESCE(v_first, core.fn_today()))::int);
    END IF;

    -- Beschaffungs-Spec je Methode validieren + bauen
    IF v_method = 'web_search' THEN
        v_prompt := trim(COALESCE(p->>'acquisition_prompt', ''));
        IF v_prompt = '' THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'acquisition_prompt is required for web_search');
        END IF;
        IF v_unit IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'expected_unit is required for web_search (unit-echo validation against internet data)');
        END IF;
        IF v_interval < INTERVAL '12 hours' THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'web_search cadence must be at least 12 hours (max 2 checks per day per trigger — free-tier protection)');
        END IF;
        v_spec := jsonb_build_object('prompt', v_prompt);
    ELSIF v_method = 'sql' THEN
        v_sql := regexp_replace(trim(COALESCE(p->>'acquisition_sql', '')), ';\s*$', '');
        IF v_sql = '' OR v_sql !~* '^\s*select\y' OR position(';' in v_sql) > 0 OR length(v_sql) > 2000 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'acquisition_sql rejected: must be a single SELECT statement returning one numeric value (no semicolons, max 2000 chars)');
        END IF;
        v_spec := jsonb_build_object('query', v_sql);
    ELSIF v_method <> 'none' THEN
        -- Paket-Methode: validate_fn des Pakets prueft + normalisiert die Methoden-Parameter
        v_val := agent.fn_monitor_validate_params(v_method, p->'acquisition_params');
        IF NOT COALESCE((v_val->>'ok')::boolean, false) THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_val->>'reason');
        END IF;
        v_spec := v_val->'spec';
    END IF;

    -- Typ x Feld-Konsistenz (spiegelt monitor_triggers_type_consistency)
    IF v_type = 'threshold' THEN
        IF v_cmp IS NULL OR v_cmp NOT IN ('gte', 'lte') OR v_thr IS NULL THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'threshold triggers require comparator (gte|lte) and threshold_value');
        END IF;
        IF v_method = 'none' THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'threshold triggers need a value acquisition (web_search|sql|a package method)');
        END IF;
        v_due := NULL; v_dd := NULL;
    ELSIF v_type = 'drawdown' THEN
        IF v_dd IS NULL OR v_dd <= 0 OR v_dd >= 100 THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'drawdown triggers require drawdown_pct between 0 and 100 (exclusive), got ' || COALESCE(v_dd::text, 'none'));
        END IF;
        IF v_method = 'none' THEN
            RETURN jsonb_build_object('ok', false,
                'reason', 'drawdown triggers need a value acquisition (web_search|sql|a package method)');
        END IF;
        v_due := NULL; v_cmp := NULL; v_thr := NULL;
    ELSIF v_type = 'date' THEN
        -- Relative Angabe ("+6 months", "in 3 weeks") rechnet die DB, das LLM uebersetzt nur.
        v_dchk := agent.fn_resolve_monitor_due(p->>'due_date');   -- die eine Regel (auch fuer die Karte im Tool)
        IF NOT (v_dchk->>'ok')::boolean THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'date triggers: ' || (v_dchk->>'reason'));
        END IF;
        v_due := (v_dchk->>'due_date')::date;
        IF v_method <> 'none' THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'date triggers are acquisition-free (acquisition_method must be none)');
        END IF;
        v_cmp := NULL; v_thr := NULL; v_dd := NULL;
    ELSE  -- recurring_info
        v_due := NULL; v_cmp := NULL; v_thr := NULL; v_dd := NULL;
    END IF;

    -- Plausibilitaets-Konfiguration
    IF v_min IS NOT NULL AND v_max IS NOT NULL AND v_min >= v_max THEN
        RETURN jsonb_build_object('ok', false,
            'reason', format('min_plausible (%s) must be below max_plausible (%s)', v_min, v_max));
    END IF;
    IF v_jump IS NOT NULL AND v_jump <= 0 THEN
        RETURN jsonb_build_object('ok', false, 'reason', 'max_jump_pct must be positive');
    END IF;
    IF v_jump IS NOT NULL AND v_type = 'drawdown' THEN
        RETURN jsonb_build_object('ok', false,
            'reason', agent.fn_monitor_drawdown_jump_reason());
    END IF;
    IF NULLIF(trim(COALESCE(p->>'warn_days_before', '')), '') IS NOT NULL THEN
        IF trim(p->>'warn_days_before') !~ '^[0-9]{1,5}$' THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'warn_days_before must be a whole number of days (0 or more)');
        END IF;
        v_warn := trim(p->>'warn_days_before')::int;
    END IF;

    -- Probe-Wert (vor dem Gate validiert) einmal lesen: Seed von last_value und Untergrenze des Hoechststands
    IF v_probe IS NOT NULL AND jsonb_typeof(v_probe) = 'object'
       AND COALESCE((v_probe->>'ok')::boolean, false) THEN
        BEGIN
            v_probe_val := (v_probe->>'value')::numeric;
        EXCEPTION WHEN OTHERS THEN
            v_probe_val := NULL;
        END;
    END IF;

    -- Drawdown-Hoechststand: sql braucht die Reihe (sonst gaelte still der heutige Wert als Hoechststand)
    IF v_hist IS NOT NULL AND NOT (v_type = 'drawdown' AND v_method = 'sql') THEN
        RETURN jsonb_build_object('ok', false,
            'reason', 'history_sql is only for drawdown triggers with acquisition_method sql - leave it empty here');
    END IF;
    IF v_type = 'drawdown' THEN
        IF v_method = 'sql' THEN
            IF v_hist IS NULL THEN
                RETURN jsonb_build_object('ok', false,
                    'reason', 'drawdown with sql needs history_sql: ONE SELECT returning rows (date, value) of the same series '
                           || 'as acquisition_sql, so the database finds the peak. If the value has no stored history, '
                           || 'send history_sql = SELECT CURRENT_DATE, (<acquisition_sql>) and the peak starts today.');
            END IF;
        END IF;
        -- history_query gilt nur fuer den Start-Hoechststand und wird nicht gespeichert: danach haelt der Ratchet
        -- (fn_monitor_evaluate) ihn, reset_peak beginnt bewusst ab heute.
        v_dref := agent.fn_monitor_drawdown_reference(jsonb_build_object('method', v_method,
                      'spec', v_spec || CASE WHEN v_hist IS NOT NULL THEN jsonb_build_object('history_query', v_hist) ELSE '{}'::jsonb END,
                      'current_value', v_probe_val, 'current_as_of', v_probe->>'as_of'));
        IF NOT COALESCE((v_dref->>'ok')::boolean, false) THEN
            RETURN jsonb_build_object('ok', false, 'reason', v_dref->>'reason');
        END IF;
        v_ref := (v_dref->>'value')::numeric;
        IF v_ref IS NOT NULL THEN
            v_runit := COALESCE(NULLIF(trim(COALESCE(v_probe->>'unit', '')), ''), v_unit);
            v_lines := jsonb_build_array(
                jsonb_build_object('label', 'core.label.peak', 'kind', 'tpl',
                    'value', CASE WHEN v_dref->>'basis' = 'history' THEN 'core.tpl.monitor_peak_history'
                                  ELSE 'core.tpl.monitor_peak_current' END,
                    'params', agent.fn_monitor_amount_params(v_ref, v_runit)
                           || jsonb_build_object('date', jsonb_build_object('kind', 'date', 'value', v_dref->>'as_of'),
                                                 'since', jsonb_build_object('kind', 'date', 'value', v_dref->>'since'))),
                jsonb_build_object('label', 'core.label.alarm_at', 'kind', 'tpl', 'value', 'core.tpl.monitor_alarm_at',
                    'params', agent.fn_monitor_amount_params(agent.fn_monitor_drawdown_alert_level(v_ref, v_dd), v_runit)));
        END IF;
    END IF;

    -- Erinnerungen haben keine Uhrzeit: agent.fn_monitor_evaluate meldet sie nur im Erinnerungs-Fenster, die Karte nennt es.
    IF v_type IN ('date', 'recurring_info') THEN
        v_lines := jsonb_build_array(jsonb_build_object('label', 'core.label.reminder_window', 'kind', 'tpl', 'value', 'core.tpl.monitor_window',
            'params', jsonb_build_object('from', core.fn_config_require('core', 'general', 'reminders_from'),
                                         'until', core.fn_config_require('core', 'general', 'reminders_until'))));
    END IF;
    -- Erinnerungen und Vorwarnungen belegen einen Platz je Tag (core.fn_proactive_has_room): ein kuerzerer Rhythmus meldet nicht oefter
    IF v_interval < make_interval(days => 1) AND (v_type = 'recurring_info' OR (v_type = 'date' AND v_warn > 0)) THEN
        v_lines := v_lines || jsonb_build_array(jsonb_build_object('label', 'core.label.note', 'kind', 'key', 'value', 'core.note.reminder_daily_max'));
    END IF;

    -- INSERT (unique_violation = Dubletten-Gesetz; check_violation = Backstop)
    BEGIN
        INSERT INTO agent.monitor_triggers
            (domain, package, label, trigger_type, acquisition_method, acquisition_spec,
             comparator, threshold_value, drawdown_pct, reference_value,
             due_date, warn_days_before, expected_unit,
             min_plausible, max_plausible, max_jump_pct,
             check_interval, action_note, next_check_at, anchor_day)
        VALUES
            (v_domain, v_pkg, v_label, v_type, v_method, v_spec,
             v_cmp, v_thr, v_dd, v_ref,
             v_due, v_warn, v_unit,
             v_min, v_max, v_jump,
             v_interval, NULLIF(trim(COALESCE(p->>'action_note', '')), ''),
             COALESCE(v_first::timestamptz, now()), v_anchor)
        RETURNING id, next_check_at, check_interval::text
        INTO v_id, v_next, v_norm_int;
    EXCEPTION
        WHEN unique_violation THEN
            RETURN jsonb_build_object('ok', false,
                'reason', format('a trigger labeled "%s" already exists in domain %s — use tool_set_monitor_trigger to change it', v_label, v_domain));
        WHEN check_violation THEN
            RETURN jsonb_build_object('ok', false, 'reason', 'constraint violation: ' || SQLERRM);
    END;

    -- Probe-Seed: validierte Test-Beschaffung als erste Observation + last_value
    IF v_probe_val IS NOT NULL THEN
        INSERT INTO agent.monitor_observations
            (trigger_id, ok, value, unit, as_of, source_url, reason)
        VALUES (v_id, true, v_probe_val, v_probe->>'unit', v_probe->>'as_of',
                COALESCE(v_probe->>'source_url', 'probe'), 'probe before HITL approval');
        UPDATE agent.monitor_triggers
           SET last_value       = v_probe_val,
               last_value_as_of = v_probe->>'as_of'
         WHERE id = v_id;
    END IF;

    SELECT COUNT(*) INTO v_armed FROM agent.monitor_triggers t
     WHERE t.domain = v_domain AND t.status = 'armed';

    RETURN jsonb_build_object(
        'ok', true,
        'trigger_id', v_id,
        'status', 'armed',
        'next_check_at', v_next::text,
        'check_interval', v_norm_int,
        'due_date', v_due,
        'armed_count', v_armed,
        'card_lines', v_lines)
        || CASE WHEN v_type = 'drawdown' THEN jsonb_build_object(
               'reference_value', v_ref,
               'reference_as_of', v_dref->>'as_of',
               'reference_since', v_dref->>'since',
               'reference_basis', v_dref->>'basis')
           ELSE '{}'::jsonb END;
END;
$$;
