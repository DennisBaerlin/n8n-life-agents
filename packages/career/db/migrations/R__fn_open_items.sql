-- ============================================================
-- career.fn_open_items(p) (READ, STABLE) — neue Stellen fuer core.fn_open_items (Konvention <pkg>.fn_open_items)
--   p: {person_id, news, reply_for}. Nur auf Nachfrage der Morgen-Nachricht (news 'jobs:<JJJJMMTT>'): Stellen sind Vorschlaege und warten auf niemanden, darum stehen sie weder in
--   der App noch unter „Was ist offen?“. Bewertetes und Abgeschaltetes fehlt. reply = career.fn_job_list.
--   INVOKER unter der Host-Credential. Tests: tests/db/career/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION career.fn_open_items(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_out jsonb := '[]'::jsonb;
    v_key text;
    n     int;
BEGIN
    FOR v_key IN SELECT x FROM jsonb_array_elements_text(COALESCE(p->'news', '[]'::jsonb)) x WHERE x ~ '^jobs:[0-9]{8}$' LOOP
        SELECT count(*) INTO n FROM career.fn_job_batch(p->>'person_id', split_part(v_key, ':', 2)) b WHERE b.is_open;
        CONTINUE WHEN n = 0;
        v_out := v_out || jsonb_build_array(jsonb_build_object('key', v_key, 'state', 'warn', 'icon', 'info', 'emoji', '💼', 'name', core.fn_ui_tpl('career.jobs.name'),
            'text', core.fn_ui_tpl(CASE WHEN n = 1 THEN 'career.jobs.open_one' ELSE 'career.jobs.open' END, jsonb_build_object('n', n)), 'button', core.fn_ui_tpl('career.jobs.btn_open'))
            || CASE WHEN p->>'reply_for' = v_key THEN jsonb_build_object('reply', career.fn_job_list(p->>'person_id', split_part(v_key, ':', 2))) ELSE '{}'::jsonb END);
    END LOOP;
    RETURN v_out;
END;
$$;
REVOKE ALL ON FUNCTION career.fn_open_items(jsonb) FROM public;
