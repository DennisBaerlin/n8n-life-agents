-- ============================================================
-- agent.fn_previous_specialist(p) (READ-ONLY) — welcher Spezialist im vorigen Zug dieses Chats geantwortet hat
--   Grundlage für den Zusammenhang beim Agenten-Wechsel: Der nächste Spezialist kennt nur sein eigenes Gedächtnis.
--   Eingabe p: {chat_id}. Rückgabe {ok:true, prev:{agent ('agent.<name>'), agents, reply (höchstens die letzten 1500 Zeichen)} | null}. agents = alle,
--   deren Text der Nutzer sah, als 'callagent<name>' nur aus a-z0-9.
--   Liest die Werkzeug-Zeilen nach der jüngsten Frage aus agent.orchestrator_chat_memory. Zwei Formen: n8n schreibt das Ergebnis als Liste und
--   den Werkzeugnamen mit _ am Ende, der Dienst provisioning/kern ein Objekt {output}. Ein Objekt mit error oder ok:false ist keine Antwort.
--   Antworten zählen vor Abgaben; gab nur jemand ab, zählt dessen erster Satz, denn genau den sah der Nutzer. Proaktive Züge: null.
--   Tests: tests/db/core/test_fn_previous_specialist.sql, für die Abgabe-Regel test_handover_line_rule.sql
-- ============================================================
CREATE OR REPLACE FUNCTION agent.fn_previous_specialist(p jsonb)
RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
DECLARE
    v_rows jsonb[];
    v_prev jsonb;
BEGIN
    IF to_regclass('agent.orchestrator_chat_memory') IS NOT NULL THEN
        -- EXECUTE, weil die Tabelle erst mit der ersten Runde entsteht.
        EXECUTE 'SELECT array_agg(m.message ORDER BY m.id) FROM (SELECT id, message FROM agent.orchestrator_chat_memory WHERE session_id = $1 ORDER BY id DESC LIMIT 20) m'
           INTO v_rows USING p->>'chat_id';
    END IF;
    WITH mem AS (
        SELECT ord AS id, message FROM unnest(v_rows) WITH ORDINALITY AS t(message, ord)
    ), tools AS (
        SELECT m.id, m.message->>'name' AS name, COALESCE(m.message->>'tool_call_id', '') AS call_id, m.message->>'content' AS content
          FROM mem m
         WHERE m.message->>'type' = 'tool' AND m.id > (SELECT COALESCE(max(h.id), 0) FROM mem h WHERE h.message->>'type' = 'human')
    ), items AS (
        SELECT t.id, t.name, t.call_id, CASE WHEN j.v IS NULL THEN t.content END AS plain,
               CASE jsonb_typeof(j.v) WHEN 'array' THEN j.v
                    WHEN 'object' THEN CASE WHEN j.v ? 'error' OR j.v->'ok' = 'false'::jsonb THEN '[]'::jsonb ELSE jsonb_build_array(j.v) END
                    ELSE '[]'::jsonb END AS list
          FROM tools t CROSS JOIN LATERAL (SELECT CASE WHEN pg_input_is_valid(t.content, 'jsonb') THEN t.content::jsonb END AS v) j
    ), rep AS (
        SELECT i.id, i.name, i.call_id, l.hand, CASE WHEN l.hand THEN l.sentence ELSE l.reply END AS reply, l.said, (r.ok AND NOT l.hand) AS ans
          FROM items i
         CROSS JOIN LATERAL (
            SELECT COALESCE(i.plain, string_agg(e->>'output', E'\n\n') FILTER (WHERE jsonb_typeof(e) = 'object' AND e ? 'output')) AS txt,
                   COALESCE(bool_or(btrim(COALESCE(e->>'output', '')) <> '') OR bool_and(e ? 'output' AND NOT e ? 'error'), false) AS ok
              FROM jsonb_array_elements(i.list) e) r
         -- Erzeugt aus Get-HandoverSplitSql 'r.txt' (scripts/lib/next_step_marker.ps1), Zeichen für Zeichen; nie von Hand ändern.
         CROSS JOIN LATERAL (SELECT y.hand, y.reply, y.said, CASE WHEN y.hand AND NOT y.cut THEN btrim(COALESCE(y.reply, ''), E' \n\r\t') WHEN y.hand THEN btrim(COALESCE(substring(y.clean FROM '^(?:[^\n]|\n){12,}?(?:[!?]+[\x22\u201C\u201D\u00BB)]*(?=\s+[^a-zäöüß\s]|\s*$)|(?<![0-9])(?<!(?:^|[^A-Za-zÄÖÜäöüß])(?:[A-Za-zÄÖÜäöüß]|[Bb]zw|[Cc]a|[Nn]r|[Nn]o|[Ii]nkl|[Ee]xkl|[Zz]zgl|[Aa]bzgl|[Ee]inschl|[Uu]sw|[Ee]tc|[Dd]r|[Pp]rof|[Hh]r|[Ff]r|[Aa]bs|[Aa]rt|[Ee]vtl|[Gg]gf|[Gg]em|[Ll]t|[Mm]ax|[Mm]in|[Mm]tl|[Mm]onatl|[Jj]ährl|[Ss]td|[Cc]o|[Ss]t|[Ss]tr|[Tt]el|[Vv]gl|[Mm]io|[Mm]rd|[Tt]sd|[Mm]wSt|[Ii]nc|[Ll]td|[Mm]rs?|[Aa]pprox|[Jj]an|[Ff]eb|[Mm]rz|[Mm]är|[Mm]ar|[Aa]pr|[Jj]un|[Jj]ul|[Aa]ug|[Ss]ept?|[Oo][kc]t|[Nn]ov|[Dd]e[zc]))\.+[\x22\u201C\u201D\u00BB)]*(?=\s+[^a-zäöüß\s]|\s*$)|(?=\n\s*\n))'), y.clean), E' \n\r\t') ELSE '' END AS sentence FROM (SELECT COALESCE(bool_or(x.ho), false) AS hand, COALESCE(bool_or(x.ho AND (x.line ~ 'HANDOVER' OR x.line ~* '^\s*[*_\x60]*HANDOVER[\s:][*_\x60\s:]*(?:[Aa][Gg][Ee][Nn][Tt]\.)?([Ff][Ii][Nn][Aa][Nn][Cc][Ee]|[Ff][Ii][Nn][Aa][Nn][Cc][Ee]_[Aa][Dd][Vv][Ii][Ss][Oo][Rr]|[Mm][Oo][Nn][Ii][Tt][Oo][Rr]|[Gg][Uu][Ii][Dd][Ee]|[Cc][Aa][Rr][Ee][Ee][Rr]_[Aa][Dd][Vv][Ii][Ss][Oo][Rr]|[Ee][Ss][Tt][Aa][Tt][Ee]_[Aa][Dd][Vv][Ii][Ss][Oo][Rr]|[Pp][Aa][Pp][Ee][Rr][Ll][Ee][Ss][Ss]_[Aa][Ss][Ss][Ii][Ss][Tt][Aa][Nn][Tt])[*_\x60.!:]*\s*$')), false) AS cut, btrim(COALESCE(string_agg(x.line, E'\n' ORDER BY x.ord) FILTER (WHERE NOT x.ho AND x.line !~ '^\s*[Nn][Ee][Xx][Tt]_[Ss][Tt][Ee][Pp]\s*$|^\s*NO_REPLY\s*$|^\s*[*_]*\s*(?:CHOICES|(?:Choices|choices)(?=[^|]*\|))(?:[*_]*\s*:[*_]*\s*|[*_]+(?=\s|$)\s*|\s+)(.*?)[*_]*\s*$' AND x.line !~ '^\s*[*_\x60]*HANDOVER(?:[\s:][*_\x60\s:]*(?:agent\.)?([a-z0-9_]*?))?[*_\x60.!:]*\s*$'), ''), E' \n\r\t') AS clean, string_agg(x.line, E'\n' ORDER BY x.ord) FILTER (WHERE NOT x.ho) AS reply, COALESCE(bool_or(NOT x.ho AND x.line ~ '\S' AND x.line !~ '^\s*[Nn][Ee][Xx][Tt]_[Ss][Tt][Ee][Pp]\s*$|^\s*NO_REPLY\s*$|^\s*[*_]*\s*(?:CHOICES|(?:Choices|choices)(?=[^|]*\|))(?:[*_]*\s*:[*_]*\s*|[*_]+(?=\s|$)\s*|\s+)(.*?)[*_]*\s*$'), false) AS said FROM (SELECT s.line, s.ord, s.line ~ '^\s*[*_\x60]*HANDOVER[\s:][*_\x60\s:]*(?:[Aa][Gg][Ee][Nn][Tt]\.)?([Ff][Ii][Nn][Aa][Nn][Cc][Ee]|[Ff][Ii][Nn][Aa][Nn][Cc][Ee]_[Aa][Dd][Vv][Ii][Ss][Oo][Rr]|[Mm][Oo][Nn][Ii][Tt][Oo][Rr]|[Gg][Uu][Ii][Dd][Ee]|[Cc][Aa][Rr][Ee][Ee][Rr]_[Aa][Dd][Vv][Ii][Ss][Oo][Rr]|[Ee][Ss][Tt][Aa][Tt][Ee]_[Aa][Dd][Vv][Ii][Ss][Oo][Rr]|[Pp][Aa][Pp][Ee][Rr][Ll][Ee][Ss][Ss]_[Aa][Ss][Ss][Ii][Ss][Tt][Aa][Nn][Tt])[*_\x60.!:]*\s*$' OR (COALESCE(s.ord = max(s.ord) FILTER (WHERE s.line ~ '\S' AND s.line !~ '^\s*[Nn][Ee][Xx][Tt]_[Ss][Tt][Ee][Pp]\s*$|^\s*NO_REPLY\s*$|^\s*[*_]*\s*(?:CHOICES|(?:Choices|choices)(?=[^|]*\|))(?:[*_]*\s*:[*_]*\s*|[*_]+(?=\s|$)\s*|\s+)(.*?)[*_]*\s*$') OVER (), false) AND s.line ~* '^\s*[*_\x60]*HANDOVER(?:[\s:][*_\x60\s:]*(?:agent\.)?([a-z0-9_]*?))?[*_\x60.!:]*\s*$') AS ho FROM regexp_split_to_table(COALESCE(r.txt, ''), E'\n') WITH ORDINALITY s(line, ord) WHERE s.line !~ '^\s*NO_REPLY\s*$') x) y) l
    ), seen AS (
        SELECT * FROM rep WHERE ans OR NOT EXISTS (SELECT 1 FROM rep WHERE ans OR hand)
        UNION ALL
        (SELECT * FROM rep WHERE hand AND said AND NOT EXISTS (SELECT 1 FROM rep WHERE ans) ORDER BY id LIMIT 1)
    )
    SELECT jsonb_build_object(
               'agents', (SELECT jsonb_agg(lower(regexp_replace(x.name, '[^A-Za-z0-9]', '', 'g')) ORDER BY x.id) FROM seen x),
               'agent', 'agent.' || rtrim(regexp_replace(t.name, '^Call_+agent_', ''), '_'), 'reply', right(t.reply, 1500))
      INTO v_prev
      FROM (SELECT * FROM seen ORDER BY id DESC LIMIT 1) t
     WHERE t.call_id NOT LIKE 'toolu_proactive_%' AND t.name ~ '^Call_+agent_' AND t.said;
    RETURN jsonb_build_object('ok', true, 'prev', v_prev);
END;
$$;

REVOKE ALL ON FUNCTION agent.fn_previous_specialist(jsonb) FROM public;
