-- ============================================================
-- core.fn_advisor_review_read (vollstaendige Lage ohne Merker)
--   Registry-Dispatch wie core.fn_advisor_review_evaluate, schreibt aber nie: Quartals-Rueckblick und der Knopf
--   plan:drift (core.fn_handle_plan_cb) duerfen die Melde-Logik des Waechters nicht beruehren.
--   Bewusst so entschiedene Alerts (core.fn_advisor_alert_accepted) fehlen im Standard; p_include_accepted=true liefert
--   sie markiert accepted:{note, accepted_at} (Plan-Durchlauf und Berater-Block brauchen den vollen Satz).
--   Eingaben: p_domain, p_person_id (optional), p_observations (optional, an die review_fn), p_include_accepted (Default false).
--   Rueckgabe: {ok:true, alerts, digest} | {ok:false, error:'unknown_advisor_domain'|'review_fn_missing', alerts:[]}.
--   SECURITY INVOKER (Haupt-RW bzw. Host-Cred), review_fn kommt aus der Registry, nie vom Modell.
--   Familie: core.fn_advisor_alert_accepted(p_domain, p_person_id, p_alert) -> {note, accepted_at} | NULL: Eintrag in
--     agent.advisor_accepted_alerts besteht, der Alert traegt jetzt acceptable:true und seine latch_keys sind in den
--     gespeicherten enthalten (eine neue Stufe meldet neu). Gleiche Regel in evaluate, read und Block.
--   Familie: core.fn_advisor_accepted_refresh(p_domain, p_person_id, p_alerts) -> void: pflegt last_seen_at und raeumt auf.
--   Tests: tests/db/core/test_fn_advisor_review_read.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_advisor_alert_accepted(p_domain text, p_person_id text, p_alert jsonb)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = pg_catalog
AS $$
    SELECT jsonb_build_object('note', x.note, 'accepted_at', x.accepted_at)
      FROM agent.advisor_accepted_alerts x
     WHERE COALESCE((p_alert->>'acceptable')::boolean, false)
       AND x.domain = p_domain AND x.person_id IS NOT DISTINCT FROM p_person_id
       AND x.metric_key = p_alert->>'metric_key'
       AND (CASE WHEN jsonb_typeof(p_alert->'latch_keys') = 'array' THEN p_alert->'latch_keys' ELSE '[]'::jsonb END)
           <@ COALESCE(x.latch_keys, '[]'::jsonb);
$$;

REVOKE ALL ON FUNCTION core.fn_advisor_alert_accepted(text, text, jsonb) FROM public;

-- Pflege der Liste gegen den aktuellen Alert-Satz (evaluate und Plan-Durchlauf, auch bei ausgeschaltetem Waechter):
-- passende Eintraege frischen last_seen_at auf; weg sind Eintraege, deren Alert jetzt nicht abwaehlbar ist, und solche, die
-- advisor.accepted_alert_grace_days lang nicht mehr passten (eine kurze Datenluecke loescht den Grund nicht).
CREATE OR REPLACE FUNCTION core.fn_advisor_accepted_refresh(p_domain text, p_person_id text, p_alerts jsonb)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog
AS $$
DECLARE
    v_grace int := COALESCE(NULLIF(core.fn_config_get('core', 'advisor', 'accepted_alert_grace_days'), '')::int, 7);
BEGIN
    UPDATE agent.advisor_accepted_alerts x SET last_seen_at = now()
      FROM jsonb_array_elements(COALESCE(p_alerts, '[]'::jsonb)) a
     WHERE x.domain = p_domain AND x.person_id IS NOT DISTINCT FROM p_person_id AND x.metric_key = a->>'metric_key'
       AND core.fn_advisor_alert_accepted(p_domain, p_person_id, a) IS NOT NULL;
    DELETE FROM agent.advisor_accepted_alerts x
     WHERE x.domain = p_domain AND x.person_id IS NOT DISTINCT FROM p_person_id
       AND (x.last_seen_at < now() - make_interval(days => v_grace)
            OR EXISTS (SELECT 1 FROM jsonb_array_elements(COALESCE(p_alerts, '[]'::jsonb)) a
                        WHERE a->>'metric_key' = x.metric_key AND NOT COALESCE((a->>'acceptable')::boolean, false)));
END;
$$;

REVOKE ALL ON FUNCTION core.fn_advisor_accepted_refresh(text, text, jsonb) FROM public;

-- Keine 3-arg-Ueberladung neben der 4-arg-Form mit Defaults: sonst ist jeder 2-/3-arg-Aufruf mehrdeutig.
DROP FUNCTION IF EXISTS core.fn_advisor_review_read(text, text, jsonb);

CREATE OR REPLACE FUNCTION core.fn_advisor_review_read(p_domain text, p_person_id text DEFAULT NULL,
    p_observations jsonb DEFAULT '{}'::jsonb, p_include_accepted boolean DEFAULT FALSE)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = pg_catalog
AS $$
DECLARE
    v_fn     text;
    v_result jsonb;
    v_alerts jsonb;
BEGIN
    SELECT review_fn INTO v_fn FROM core.advisors WHERE domain = p_domain;
    IF v_fn IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'error', 'unknown_advisor_domain', 'alerts', '[]'::jsonb);
    END IF;
    IF to_regprocedure(v_fn || '(text,text,jsonb)') IS NULL THEN
        RETURN jsonb_build_object('ok', false, 'error', 'review_fn_missing', 'alerts', '[]'::jsonb);
    END IF;
    EXECUTE format('SELECT %s($1, $2, $3)', v_fn) INTO v_result USING p_domain, p_person_id, p_observations;
    SELECT COALESCE(jsonb_agg(CASE WHEN acc IS NULL THEN a ELSE a || jsonb_build_object('accepted', acc) END ORDER BY ord)
                    FILTER (WHERE p_include_accepted OR acc IS NULL), '[]'::jsonb)
      INTO v_alerts
      FROM jsonb_array_elements(COALESCE(v_result->'alerts', '[]'::jsonb)) WITH ORDINALITY t(a, ord)
     CROSS JOIN LATERAL core.fn_advisor_alert_accepted(p_domain, p_person_id, a) acc;
    RETURN jsonb_build_object(
        'ok',     true,
        'alerts', v_alerts,
        'digest', COALESCE(v_result->'digest', '{}'::jsonb));
END;
$$;

REVOKE ALL ON FUNCTION core.fn_advisor_review_read(text, text, jsonb, boolean) FROM public;
