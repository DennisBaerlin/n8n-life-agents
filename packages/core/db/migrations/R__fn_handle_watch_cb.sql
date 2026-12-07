-- ============================================================
-- core.fn_handle_watch_cb(p) — Registry-Handler des Callback-Prefix 'watch' (owner-only)
--   watch:on:<domain>:<version> schaltet drift_check und plan_review ein. Ein Knopf einer alten Version bekommt den Stale-Toast,
--   damit er nicht gegen ein spaeteres Ausschalten wirkt. Lehnt ein Schalter ab, bleibt keiner an (der Ausnahme-Block rollt
--   beide zurueck) und der Knopf meldet area_unavailable. p: {data, chat_id}. Rueckgabe {ok, toast}. Wirft nie nach aussen.
--   Tests: tests/db/core/test_fn_handle_watch_cb.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_handle_watch_cb(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_data   text := COALESCE(p->>'data', '');
    v_domain text := split_part(v_data, ':', 3);
    v_ver    text := split_part(v_data, ':', 4);
    v_chat   text := COALESCE(p->>'chat_id', '');
    v_sender jsonb;
    v_lang   text;
    v_plan   record;
    v_key    text;
BEGIN
    IF core.fn_chat_id_numeric(v_chat) THEN v_sender := agent.fn_resolve_sender(v_chat::bigint); END IF;
    v_lang := agent.fn_person_lang(v_sender->>'person_id')->>'lang';
    IF v_data <> 'watch:on:' || v_domain || ':' || v_ver OR v_ver !~ '^[0-9]{1,9}$' OR NOT core.fn_household_plan_domain(v_domain) THEN
        RETURN jsonb_build_object('ok', false, 'toast', core.fn_ui_text('core.toast.area_unavailable', v_lang));
    END IF;
    IF (v_sender->>'role') IS DISTINCT FROM 'owner' THEN
        RETURN jsonb_build_object('ok', false, 'toast', core.fn_ui_text('core.toast.plan_owner_only', v_lang));
    END IF;
    SELECT * INTO v_plan FROM core.fn_household_plan_active(v_domain);
    IF v_plan IS NULL OR v_plan.version IS DISTINCT FROM v_ver::int THEN
        RETURN jsonb_build_object('ok', false, 'toast', core.fn_ui_text('core.toast.plan_not_current', v_lang));
    END IF;
    FOREACH v_key IN ARRAY ARRAY['drift_check', 'plan_review'] LOOP
        IF (core.fn_set_cron_enable(jsonb_build_object('key', v_key, 'enabled', true, 'chat_id', v_chat))->>'ok')::boolean IS NOT TRUE THEN
            RAISE EXCEPTION 'cron switch % refused', v_key;
        END IF;
    END LOOP;
    RETURN jsonb_build_object('ok', true);
EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object('ok', false, 'toast', core.fn_ui_text('core.toast.area_unavailable', v_lang));
END;
$$;
REVOKE ALL ON FUNCTION core.fn_handle_watch_cb(jsonb) FROM public;
