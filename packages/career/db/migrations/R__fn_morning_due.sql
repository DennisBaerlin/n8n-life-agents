-- ============================================================
-- career.fn_morning_due(p) (WRITE) — neue Stellen fuer die Morgen-Nachricht (Konvention <pkg>.fn_morning_due, core.fn_morning_claim)
--   p: {person_id}. Reserviert alle vorgesehenen (to_offer), noch nicht bewerteten und noch nie gezeigten Treffer der letzten
--   career.job_offer_days Tage (Merker 'career:jobs', id): aeltere Anzeigen sind meist besetzt, und nach dem Einspielen einer Sicherung
--   (ohne Merker) kaeme sonst der ganze Bestand. Nur, wer die Job-Vorschlaege eingeschaltet hat.
--   RUECKGABE: [{key: jobs:<JJJJMMTT>, latches}] | [].
--   Familie:
--     fn_job_batch(p_pid, p_day) (READ): alle Stellen dieses Tages, beste zuerst, Ausreisser zuletzt; auch schon bewertete, damit Seiten und
--       Nummern nach einem Tipp stehen bleiben.
--     fn_job_rows(p_pid, p_day, p_from) (READ): die Knopf-Reihen einer Seite aus dem Stand der Datenbank (Bewertetes fehlt) samt „weitere“.
--     fn_job_list(p_pid, p_day, p_from) (READ): drei Stellen als eine Nachricht {text, parts, buttons}, ab der ersten Seite mit einer
--       unbewerteten Stelle | NULL.
--   INVOKER unter der Host-Credential. Tests: tests/db/career/test_fn_morning_due.sql
-- ============================================================
CREATE OR REPLACE FUNCTION career.fn_morning_due(p jsonb)
RETURNS jsonb
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_l  jsonb := '[]'::jsonb;
    v_id bigint;
BEGIN
    IF core.fn_reminder_allowed('score_jobs', p->>'person_id') THEN
        FOR v_id IN SELECT m.id FROM career.job_matches m
                     WHERE m.person_id = p->>'person_id' AND m.to_offer AND m.status = 'new'
                       AND core.fn_today(m.created_at) > core.fn_today() - core.fn_config_require('career', 'career', 'job_offer_days')::int ORDER BY m.id LOOP
            IF core.fn_morning_reserve('career:jobs', v_id::text) THEN
                v_l := v_l || jsonb_build_array(jsonb_build_object('source', 'career:jobs', 'key', v_id::text));
            END IF;
        END LOOP;
    END IF;
    RETURN CASE WHEN jsonb_array_length(v_l) = 0 THEN '[]'::jsonb
                ELSE jsonb_build_array(jsonb_build_object('key', 'jobs:' || to_char(core.fn_today(), 'YYYYMMDD'), 'latches', v_l)) END;
END;
$$;
REVOKE ALL ON FUNCTION career.fn_morning_due(jsonb) FROM public;

CREATE OR REPLACE FUNCTION career.fn_job_batch(p_pid text, p_day text)
RETURNS TABLE (nr int, id bigint, is_open boolean)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
#variable_conflict use_column
BEGIN
    RETURN QUERY SELECT row_number() OVER (ORDER BY m.is_serendipity, m.score DESC NULLS LAST, m.id)::int, m.id, m.status = 'new'
      FROM career.job_matches m JOIN core.notification_state s ON s.source = 'career:jobs' AND s.key = m.id::text
     WHERE m.person_id = p_pid AND m.to_offer AND s.state = 'fired' AND to_char(core.fn_today(s.last_fired_at), 'YYYYMMDD') = p_day
       AND core.fn_reminder_allowed('score_jobs', p_pid);
END;
$$;
REVOKE ALL ON FUNCTION career.fn_job_batch(text, text) FROM public;

-- clone-lint: ok nur der Aufruf des gemeinsamen Bausteins core.fn_numbered_rows, mit eigenen Texten und Knoepfen (wie core.fn_learn_rows)
CREATE OR REPLACE FUNCTION career.fn_job_rows(p_pid text, p_day text, p_from int)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN core.fn_numbered_rows(jsonb_build_object('person_id', p_pid, 'day', p_day, 'from', p_from,
        'batch', (SELECT COALESCE(jsonb_agg(to_jsonb(b)), '[]'::jsonb) FROM career.fn_job_batch(p_pid, p_day) b),
        'yes', '{"key": "career.jobs.btn_up", "data": "job:up"}'::jsonb, 'no', '{"key": "career.jobs.btn_down", "data": "job:down"}'::jsonb,
        'more', '{"key": "career.jobs.btn_more", "data": "job:more"}'::jsonb, 'off', '{"key": "career.jobcard.btn_off", "data": "rem:off:score_jobs"}'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION career.fn_job_rows(text, text, int) FROM public;

CREATE OR REPLACE FUNCTION career.fn_job_list(p_pid text, p_day text, p_from int DEFAULT 0)
RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    v_lang  text := agent.fn_person_lang(p_pid)->>'lang';
    v_from  int;
    n       int;
    v_parts jsonb;
    r       record;
BEGIN
    SELECT (min(b.nr) FILTER (WHERE b.is_open AND b.nr > p_from) - 1) / 3 * 3, max(b.nr) INTO v_from, n FROM career.fn_job_batch(p_pid, p_day) b;
    IF v_from IS NULL THEN
        RETURN NULL;
    END IF;
    n := n - v_from;
    v_parts := jsonb_build_array(jsonb_build_object('t', CASE WHEN n = 1 THEN core.fn_ui_text('career.jobs.head_one', v_lang)
        ELSE core.fn_ui_text('career.jobs.head', v_lang, jsonb_build_object('n', n)) END || E'\n\n'));
    FOR r IN SELECT b.nr - v_from AS pos, m.* FROM career.fn_job_batch(p_pid, p_day) b JOIN career.job_matches m ON m.id = b.id
              WHERE b.nr BETWEEN v_from + 1 AND v_from + 3 ORDER BY b.nr LOOP
        v_parts := v_parts || jsonb_build_array(jsonb_build_object('t', r.pos || '. ' || left(concat_ws(', ', r.title, r.employer, r.location), 200) || E'\n'
            || CASE WHEN r.is_serendipity THEN core.fn_ui_text('career.jobs.stretch', v_lang) || ' ' ELSE COALESCE(left(r.score_reasoning, 300) || ' ', '') END));
        IF r.url ~ '^https?://' THEN
            v_parts := v_parts || jsonb_build_array(jsonb_build_object('t', core.fn_ui_text('career.jobs.link', v_lang), 'u', r.url));
        END IF;
        v_parts := v_parts || jsonb_build_array(jsonb_build_object('t', E'\n\n'));
    END LOOP;
    v_parts := v_parts || jsonb_build_array(jsonb_build_object('t', core.fn_ui_text('career.jobs.hint', v_lang)));
    RETURN jsonb_build_object('text', (SELECT string_agg(e->>'t', '' ORDER BY o) FROM jsonb_array_elements(v_parts) WITH ORDINALITY y(e, o)), 'parts', v_parts, 'buttons', career.fn_job_rows(p_pid, p_day, v_from));
END;
$$;
REVOKE ALL ON FUNCTION career.fn_job_list(text, text, int) FROM public;
