-- ============================================================
-- core.fn_advisor_review_evaluate (generischer Eval-/Latch-Wrapper der Core-Advisor-Engine)
--   Der eine Eintrittspunkt der Plan- und Vorsorge-Hinweise (core.fn_advisor_hint_due): Registry-Lookup domain -> review_fn, dyn. EXECUTE der
--   paket-besessenen Review-fn, dann generischer Latch gegen die geteilte core.notification_state
--   (person-suffigierte v_source = 'advisor:'||domain||COALESCE(':'||person_id,''))
--   ueber core.fn_morning_reserve/fn_notify_reconcile + Reconcile-GC.
--   Eingaben: p_domain (Pflicht), p_person_id (optional), p_observations (optional, an die review_fn durchgereicht).
--
--   Rollenmodell (wie fn_monitor_evaluate): SECURITY INVOKER. Der schreibende Aufrufer laeuft unter
--   der Host-Rolle (wie beim Zeitplan core.check_triggers); dessen SQL ist entwickler-geschrieben
--   und deterministisch (kein LLM-formuliertes SELECT), darum braucht der Latch-Write kein core_ro/DEFINER-
--   Eskalationsfenster. SET search_path=pg_catalog (CVE-2018-1058) + to_regprocedure-Guard auf
--   die installer-geschriebene review_fn aus der Registry (nie vom Modell).
--
--   Latch (geteilte Schicht, Muster fn_monitor_evaluate): je alert aus review_fn.alerts ruft
--   core.fn_morning_reserve(v_source, metric_key) -> true gdw der Latch ok->fired kippt = neuer Breach (send=true);
--   bereits 'fired' = still. Fest wird er erst nach dem Senden (core.fn_morning_done). Reconcile-GC:
--   core.fn_notify_reconcile loescht jede Latch-Zeile dieser source, deren metric_key nicht mehr im
--   aktuellen Set ist (wieder im Band oder Ziel/Block umbenannt/geloescht) -> Re-Arm + kein Leak.
--
--   Mengen-Alarm: traegt ein alert ein nicht-leeres Array 'latch_keys' (z. B. die ids der
--   Positionen ohne Anlageklasse), latcht die Engine je Element unter 'metric_key#k' statt unter metric_key -> ein
--   neu hinzukommendes Element meldet den Alarm erneut, dieselbe Menge bleibt still, ein verschwundenes Element
--   re-armt per Reconcile.
--
--   Person-Faecherung: p_person_id faechert den Latch und den Dispatch pro Person.
--   v_source = 'advisor:'||domain||COALESCE(':'||person_id,'') -> person_id NULL ergibt 'advisor:'||domain
--   (finance, Haushalt); mit person_id latcht jede Person getrennt ('advisor:career:<pid>'). Die person_id geht
--   uniform an alle registrierten <pkg>.fn_advisor_review(text,text,jsonb) (finance ignoriert sie = Haushalt,
--   career nutzt sie); keine scope-konditionale Dispatch-Aritaet.
--
--   told_keys: ein alert darf told_keys:[{source,key,latch_key?}] tragen. Ist einer laut core.fn_notify_told gemeldet,
--   wird der Merker gesetzt, der alert (bzw. mit latch_key das Element) aber nicht neu (Alertmanager inhibit_rules).
--
--   Bewusst so: ein Alert mit Eintrag in agent.advisor_accepted_alerts (Regel core.fn_advisor_alert_accepted) faellt vor
--   allem anderen aus dem Satz (kein Merker); core.fn_advisor_accepted_refresh pflegt die Liste.
--
--   own_message:true = der Punkt hat eine eigene Meldung mit eigenem Schalter: nie hier gemeldet, im Ueberblick
--   (core.fn_advisor_review_read) bleibt er.
--
--   Rueckgabe jsonb: { ok, send:boolean, alerts:[…neue Breaches, je _latched:[{source,key}]…], first_run:boolean, digest:{…} }
--     send=true gdw mindestens ein Breach neu ist (Latch-Uebergang).
--     first_run=true beim ersten Lauf je (domain, person) mit neuen Alarmen (Merker '__first_run__' derselben source,
--     der Reconcile behaelt ihn). _latched braucht core.fn_advisor_alerts_cap.
--     digest reicht die fn unveraendert durch (der Quartals-Cron liest ihn ohne Latch ueber core.fn_advisor_review_read).
--     ok:false, error = 'unknown_advisor_domain' | 'review_fn_missing' (send:false, alerts:[]).
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_advisor_review_evaluate(p_domain text, p_person_id text DEFAULT NULL, p_observations jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = pg_catalog
AS $$
DECLARE
    v_fn         text;
    v_result     jsonb;
    v_alerts     jsonb;
    v_digest     jsonb;
    v_new        jsonb := '[]'::jsonb;   -- nur die NEU gebreachten (Latch-Uebergang) -> Versand
    v_keys       text[] := '{}';         -- alle aktuell breachenden metric_keys (Reconcile-Anker)
    v_own        text[];
    v_alert      jsonb;
    v_key        text;
    v_sub        text;
    v_latched    jsonb;
    v_first_run  boolean := false;
    -- Person-suffigierte Latch-source (NULL = Haushalt). Eine Variable, an beiden Call-Sites
    -- (fn_morning_reserve + fn_notify_reconcile) genutzt, sonst latcht der eine person-aware und der
    -- Reconcile raeumt person-blind -> Dauer-Stummschaltung/Leak.
    v_source     text := 'advisor:' || p_domain || COALESCE(':' || p_person_id, '');
BEGIN
    SELECT review_fn INTO v_fn FROM core.advisors WHERE domain = p_domain;
    IF v_fn IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'send', false, 'error', 'unknown_advisor_domain', 'alerts', '[]'::jsonb);
    END IF;
    IF to_regprocedure(v_fn || '(text,text,jsonb)') IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'send', false, 'error', 'review_fn_missing', 'alerts', '[]'::jsonb);
    END IF;

    -- review_fn ist installer-kontrolliert und schema-qualifiziert; uniform 3-arg (person_id durchgereicht).
    EXECUTE format('SELECT %s($1, $2, $3)', v_fn) INTO v_result USING p_domain, p_person_id, p_observations;
    v_alerts := COALESCE(v_result->'alerts', '[]'::jsonb);
    v_digest := COALESCE(v_result->'digest', '{}'::jsonb);

    -- Bewusst so entschiedene Empfehlungen fallen vor dem Merker aus dem Satz; ein alter Merker raeumt der Reconcile.
    PERFORM core.fn_advisor_accepted_refresh(p_domain, p_person_id, v_alerts);
    -- own_message: nur ein schon gesetzter Merker bleibt, solange die Lage besteht, sonst kaeme dieselbe Warnung danach noch einmal.
    SELECT COALESCE(jsonb_agg(a ORDER BY ord) FILTER (WHERE (a->>'own_message')::boolean IS NOT TRUE), '[]'::jsonb),
           COALESCE(array_agg(a->>'metric_key') FILTER (WHERE (a->>'own_message')::boolean AND a ? 'metric_key'), '{}')
             || COALESCE((SELECT array_agg((o->>'metric_key') || '#' || s) FROM jsonb_array_elements(v_alerts) o,
                                 jsonb_array_elements_text(CASE WHEN jsonb_typeof(o->'latch_keys') = 'array' THEN o->'latch_keys' ELSE '[]'::jsonb END) s
                           WHERE (o->>'own_message')::boolean AND o ? 'metric_key'), '{}') INTO v_alerts, v_own
      FROM jsonb_array_elements(v_alerts) WITH ORDINALITY t(a, ord)
     WHERE core.fn_advisor_alert_accepted(p_domain, p_person_id, a) IS NULL;

    -- Je Punkt ein Merker, bei einem Mengen-Alarm je Element 'metric_key#k' (Alertmanager-Gruppe: ein neues Mitglied meldet erneut). Nur mit Frist
    -- reserviert: core.fn_morning_done schreibt ihn nach dem Senden fest. Anderswo schon Gesagtes gilt sofort als gemeldet.
    v_keys := v_own;
    FOR v_alert IN SELECT * FROM jsonb_array_elements(v_alerts) LOOP
        CONTINUE WHEN v_alert->>'metric_key' IS NULL;   -- sonst kippte die NOT-NULL-Spalte key den ganzen Lauf
        v_latched := '[]'::jsonb;
        FOR v_key, v_sub IN
            SELECT (v_alert->>'metric_key') || '#' || s, s
              FROM jsonb_array_elements_text(CASE WHEN jsonb_typeof(v_alert->'latch_keys') = 'array' THEN v_alert->'latch_keys' ELSE '[]'::jsonb END) s
            UNION ALL
            SELECT v_alert->>'metric_key', NULL
             WHERE CASE WHEN jsonb_typeof(v_alert->'latch_keys') = 'array' THEN jsonb_array_length(v_alert->'latch_keys') = 0 ELSE true END
        LOOP
            v_keys := v_keys || v_key;
            CONTINUE WHEN NOT core.fn_morning_reserve(v_source, v_key);
            IF EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(v_alert->'told_keys', '[]'::jsonb)) t
                        WHERE (v_sub IS NULL OR t->>'latch_key' IS NULL OR t->>'latch_key' = v_sub)
                          AND core.fn_notify_told(t->>'source', t->>'key')) THEN
                PERFORM core.fn_notify_commit(v_source, v_key);
            ELSE
                v_latched := v_latched || jsonb_build_object('source', v_source, 'key', v_key);
            END IF;
        END LOOP;
        IF jsonb_array_length(v_latched) > 0 THEN
            v_new := v_new || (v_alert || jsonb_build_object('_latched', v_latched));
        END IF;
    END LOOP;

    -- Erst-Merker in derselben Quelle: Reset, Personen-Purge und Restore wirken ohne weitere Stelle. Nur ein Lauf mit
    -- neuen Alarmen verbraucht ihn; "keine Merker vorhanden" taugt nicht, das gilt auch nach einer Phase ohne Abweichung.
    v_keys := v_keys || '__first_run__'::text;
    IF jsonb_array_length(v_new) > 0 THEN
        v_first_run := core.fn_morning_reserve(v_source, '__first_run__');
    END IF;

    -- Reconcile-GC (level-triggered): der Review-Lauf liefert das volle aktuelle Alert-Set. Jede gelatchte
    -- Metrik dieser Domain, die nicht (mehr) im Set ist (wieder im Band oder Ziel/Block umbenannt/geloescht),
    -- wird ueber das Reconcile-Fenster geloescht -> re-armt sauber (naechster Breach feuert wieder), kein Leak.
    PERFORM core.fn_notify_reconcile(v_source, v_keys);

    RETURN jsonb_build_object(
        'ok',     true,
        'send',   jsonb_array_length(v_new) > 0,
        'alerts', v_new,
        'first_run', v_first_run,
        'digest', v_digest);
END;
$$;

REVOKE ALL ON FUNCTION core.fn_advisor_review_evaluate(text, text, jsonb) FROM public;
