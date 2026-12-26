-- ============================================================
-- career.fn_read_job_matches(chat_id, limit) — gebundenes Lesefenster der eigenen Job-Treffer (READ)
--   career.job_matches ist person-privat (person_id NOT NULL in einem per_user-Paket) -> fuer die Frei-SQL-Rollen
--   career_ro/core_ro gesperrt (core.fn_provision_package_roles).
--   Der career_advisor liest seine Treffer ueber das Werkzeug read_job_matches: Credential career_rw (keine
--   Frei-SQL-Rolle), chat_id build-fix aus dem Start-Node (nie $fromAI). Person aus agent.fn_resolve_sender
--   (fail-closed: unaufgeloest -> leer); ein Aufruf aus einer Frei-SQL-Sitzung (core.fn_is_free_sql_session) -> leer
--   (Defense in depth: die *_ro-Rollen haben ohnehin kein EXECUTE).
--   Eingabe: p_chat_id (text, nur Ziffern, sonst leer), p_limit Default 20, gekappt auf 1..100.
--   Rueckgabe: Tabelle (id, source, board, external_id, title, employer, location, url, score, is_serendipity,
--   status, feedback_at, created_at); leer statt Fehler. Drei Gruppen im Wechsel, je die neuesten zuerst:
--   bewertet (feedback_at), weitergeleitet ohne Bewertung, uebrige Treffer (created_at). So verdraengen viele Bewertungen
--   weder die weitergeleiteten noch die neuen Stellen. Die "zuletzt bewertete Stelle" fuer den Freitext-Grund-Loop bleibt die
--   erste Zeile mit feedback_at.
--   SECURITY DEFINER + gepinnter search_path + REVOKE PUBLIC; EXECUTE bekommt nur career_rw (Bulk-Grant aller
--   career-fns in core.fn_provision_package_roles; der INVOKER-Bulk-Grant an career_ro laesst DEFINER-fns aus).
--   Tests: tests/db/career/test_fn_read_job_matches.sql, tests/db/cross/test_role_permissions.sql
-- ============================================================
CREATE OR REPLACE FUNCTION career.fn_read_job_matches(p_chat_id text, p_limit int DEFAULT 20)
RETURNS TABLE (
    id             bigint,
    source         text,
    board          text,
    external_id    text,
    title          text,
    employer       text,
    location       text,
    url            text,
    score          smallint,
    is_serendipity boolean,
    status         text,
    feedback_at    timestamptz,
    created_at     timestamptz
)
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = pg_catalog, career, agent, core, pg_temp
AS $$
DECLARE
    v_pid TEXT;
BEGIN
    IF core.fn_is_free_sql_session() OR NOT core.fn_chat_id_numeric(p_chat_id) THEN
        RETURN;
    END IF;
    v_pid := agent.fn_resolve_sender(p_chat_id::bigint) ->> 'person_id';
    IF v_pid IS NULL THEN
        RETURN;
    END IF;

    RETURN QUERY
    SELECT jm.id, jm.source, jm.board, jm.external_id, jm.title, jm.employer, jm.location, jm.url,
           jm.score, jm.is_serendipity, jm.status, jm.feedback_at, jm.created_at
      FROM career.job_matches jm
     WHERE jm.person_id = v_pid
     ORDER BY row_number() OVER (PARTITION BY jm.feedback_at IS NOT NULL, jm.feedback_at IS NULL AND jm.source = 'forwarded'
                                 ORDER BY COALESCE(jm.feedback_at, jm.created_at) DESC, jm.id DESC),
              CASE WHEN jm.feedback_at IS NOT NULL THEN 1 WHEN jm.source = 'forwarded' THEN 2 ELSE 3 END
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 20), 1), 100);
END;
$$;

REVOKE ALL ON FUNCTION career.fn_read_job_matches(text, int) FROM public;
