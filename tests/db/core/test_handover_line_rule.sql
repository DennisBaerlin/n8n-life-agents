-- tests/db/core/test_handover_line_rule.sql
-- GENERIERT: scripts/dev/next_step_marker_test.ps1 -Write (Fall-Tabelle dort, Ausdruck Get-HandoverSplitSql in scripts/lib/next_step_marker.ps1).
-- Die SQL-Fassung der Abgabe-Regel (Orchestrator-Knoten Previous specialist) entscheidet wie PowerShell und JavaScript.
BEGIN;
DO $t$
DECLARE c jsonb; r record;
BEGIN
  FOR c IN SELECT value FROM jsonb_array_elements($c$[
    {"in":"Ein Satz.\nHANDOVER","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Ein Satz.\nHANDOVER:","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Ein Satz.\nHANDOVER.","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Ein Satz.\nHANDOVER: finance_advisor","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Ein Satz.\nHANDOVER finance","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Ein Satz.\n  handover : agent.Monitor.  ","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Ein Satz.\n**HANDOVER:** finance","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Ein Satz.\n**HANDOVER: finance_advisor**","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Ein Satz.\n`HANDOVER: monitor`","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Ein Satz.\n__HANDOVER__","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Ein Satz.\nHandover erledigt","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Ein Satz.\nHANDOVER: montor","hand":true,"out":"Ein Satz.","said":true},
    {"in":"Gern.\n  handover  \n\n","hand":true,"out":"Gern.","said":true},
    {"in":"Ein Satz.\nHANDOVERS","hand":false,"out":"Ein Satz.\nHANDOVERS","said":true},
    {"in":"Ein Satz.\nHANDOVER finance monitor","hand":false,"out":"Ein Satz.\nHANDOVER finance monitor","said":true},
    {"in":"Ein Satz.\nHANDOVER: an die Buchhaltung","hand":false,"out":"Ein Satz.\nHANDOVER: an die Buchhaltung","said":true},
    {"in":"Ein Satz.\nJetzt HANDOVER: finance","hand":false,"out":"Ein Satz.\nJetzt HANDOVER: finance","said":true},
    {"in":"Ein Satz.\nHANDOVER_finance_x y","hand":false,"out":"Ein Satz.\nHANDOVER_finance_x y","said":true},
    {"in":"Das Wort HANDOVER im Satz bleibt.","hand":false,"out":"Das Wort HANDOVER im Satz bleibt.","said":true},
    {"in":"","hand":false,"out":"","said":false},
    {"in":"Erst das.\n**Handover:**\n- Punkt eins","hand":false,"out":"Erst das.\n**Handover:**\n- Punkt eins","said":true},
    {"in":"Erst das.\nHandover\n- Punkt eins","hand":false,"out":"Erst das.\nHandover\n- Punkt eins","said":true},
    {"in":"Erst das.\nHANDOVER\n- Punkt eins","hand":false,"out":"Erst das.\nHANDOVER\n- Punkt eins","said":true},
    {"in":"Erst das.\nHANDOVER:\n- Punkt eins","hand":false,"out":"Erst das.\nHANDOVER:\n- Punkt eins","said":true},
    {"in":"Erst das.\nHANDOVER: erledigt\n- Punkt eins","hand":false,"out":"Erst das.\nHANDOVER: erledigt\n- Punkt eins","said":true},
    {"in":"Erst das.\nhandover: finance\n- Punkt eins","hand":false,"out":"Erst das.\nhandover: finance\n- Punkt eins","said":true},
    {"in":"Erst das.\nHANDOVER: finance_advisor\nNoch was.","hand":true,"out":"Erst das.\nNoch was.","said":true},
    {"in":"Erst das.\n**HANDOVER:** agent.monitor\nNoch was.","hand":true,"out":"Erst das.\nNoch was.","said":true},
    {"in":"Satz.\nHANDOVER: finance\n---","hand":true,"out":"Satz.\n---","said":true},
    {"in":"Eins.\nHANDOVER: finance\nZwei.\nHANDOVER: monitor","hand":true,"out":"Eins.\nZwei.","said":true},
    {"in":"Satz.\nHANDOVER: finance\nDanke.\nHANDOVER","hand":true,"out":"Satz.\nDanke.","said":true},
    {"in":"Satz.\nHANDOVER: finance\nHandover erledigt","hand":true,"out":"Satz.","said":true},
    {"in":"Satz.\nHANDOVER: Finance\nDanke.","hand":true,"out":"Satz.\nDanke.","said":true},
    {"in":"Satz.\nHANDOVER: Agent.Finance_Advisor\nDanke.","hand":true,"out":"Satz.\nDanke.","said":true},
    {"in":"HANDOVER: finance\n\n","hand":true,"out":"","said":false},
    {"in":"HANDOVER: finance\nCHOICES Ja | Nein","hand":true,"out":"CHOICES Ja | Nein","said":false},
    {"in":"Satz.\nHANDOVER\nCHOICES Ja | Nein","hand":true,"out":"Satz.\nCHOICES Ja | Nein","said":true},
    {"in":"Satz.\nhandover: finance\n\nCHOICES Ja | Nein\n","hand":true,"out":"Satz.\n\nCHOICES Ja | Nein","said":true},
    {"in":"Satz.\nHANDOVER\n**CHOICES** Ja | Nein","hand":true,"out":"Satz.\n**CHOICES** Ja | Nein","said":true},
    {"in":"Satz.\nhandover: finance\n\n**CHOICES** Ja | Nein\n","hand":true,"out":"Satz.\n\n**CHOICES** Ja | Nein","said":true},
    {"in":"Satz.\nHANDOVER\nCHOICES: Ja | Nein","hand":true,"out":"Satz.\nCHOICES: Ja | Nein","said":true},
    {"in":"Satz.\nhandover: finance\n\nCHOICES: Ja | Nein\n","hand":true,"out":"Satz.\n\nCHOICES: Ja | Nein","said":true},
    {"in":"Satz.\nHANDOVER\n**CHOICES:** Ja | Nein","hand":true,"out":"Satz.\n**CHOICES:** Ja | Nein","said":true},
    {"in":"Satz.\nhandover: finance\n\n**CHOICES:** Ja | Nein\n","hand":true,"out":"Satz.\n\n**CHOICES:** Ja | Nein","said":true},
    {"in":"Satz.\nHANDOVER\n**CHOICES: Ja | Nein**","hand":true,"out":"Satz.\n**CHOICES: Ja | Nein**","said":true},
    {"in":"Satz.\nhandover: finance\n\n**CHOICES: Ja | Nein**\n","hand":true,"out":"Satz.\n\n**CHOICES: Ja | Nein**","said":true},
    {"in":"Satz.\nHANDOVER\n**CHOICES:**","hand":true,"out":"Satz.\n**CHOICES:**","said":true},
    {"in":"Satz.\nhandover: finance\n\n**CHOICES:**\n","hand":true,"out":"Satz.\n\n**CHOICES:**","said":true},
    {"in":"Satz.\nHANDOVER\nNEXT_STEP","hand":true,"out":"Satz.\nNEXT_STEP","said":true},
    {"in":"Satz.\nhandover: finance\n\nNEXT_STEP\n","hand":true,"out":"Satz.\n\nNEXT_STEP","said":true},
    {"in":"Satz.\nHANDOVER\nnext_step","hand":true,"out":"Satz.\nnext_step","said":true},
    {"in":"Satz.\nhandover: finance\n\nnext_step\n","hand":true,"out":"Satz.\n\nnext_step","said":true},
    {"in":"Satz.\nHANDOVER\nNO_REPLY","hand":true,"out":"Satz.","said":true},
    {"in":"Satz.\nhandover: finance\n\nNO_REPLY\n","hand":true,"out":"Satz.","said":true}
  ]$c$::jsonb) LOOP
    SELECT l.hand, l.reply, l.said INTO r FROM (SELECT COALESCE(bool_or(x.ho), false) AS hand, string_agg(x.line, E'\n' ORDER BY x.ord) FILTER (WHERE NOT x.ho) AS reply, COALESCE(bool_or(NOT x.ho AND x.line ~ '\S' AND x.line !~ '^\s*[Nn][Ee][Xx][Tt]_[Ss][Tt][Ee][Pp]\s*$|^\s*NO_REPLY\s*$|^\s*[*_]*\s*(?:CHOICES|(?:Choices|choices)(?=[^|]*\|))(?:[*_]*\s*:[*_]*\s*|[*_]+(?=\s|$)\s*|\s+)(.*?)[*_]*\s*$'), false) AS said FROM (SELECT s.line, s.ord, s.line ~ '^\s*[*_\x60]*HANDOVER[\s:][*_\x60\s:]*(?:[Aa][Gg][Ee][Nn][Tt]\.)?([Ff][Ii][Nn][Aa][Nn][Cc][Ee]|[Ff][Ii][Nn][Aa][Nn][Cc][Ee]_[Aa][Dd][Vv][Ii][Ss][Oo][Rr]|[Mm][Oo][Nn][Ii][Tt][Oo][Rr]|[Gg][Uu][Ii][Dd][Ee]|[Cc][Aa][Rr][Ee][Ee][Rr]_[Aa][Dd][Vv][Ii][Ss][Oo][Rr]|[Ee][Ss][Tt][Aa][Tt][Ee]_[Aa][Dd][Vv][Ii][Ss][Oo][Rr]|[Pp][Aa][Pp][Ee][Rr][Ll][Ee][Ss][Ss]_[Aa][Ss][Ss][Ii][Ss][Tt][Aa][Nn][Tt])[*_\x60.!:]*\s*$' OR (COALESCE(s.ord = max(s.ord) FILTER (WHERE s.line ~ '\S' AND s.line !~ '^\s*[Nn][Ee][Xx][Tt]_[Ss][Tt][Ee][Pp]\s*$|^\s*NO_REPLY\s*$|^\s*[*_]*\s*(?:CHOICES|(?:Choices|choices)(?=[^|]*\|))(?:[*_]*\s*:[*_]*\s*|[*_]+(?=\s|$)\s*|\s+)(.*?)[*_]*\s*$') OVER (), false) AND s.line ~* '^\s*[*_\x60]*HANDOVER(?:[\s:][*_\x60\s:]*(?:agent\.)?([a-z0-9_]*?))?[*_\x60.!:]*\s*$') AS ho FROM regexp_split_to_table(COALESCE(c->>'in', ''), E'\n') WITH ORDINALITY s(line, ord) WHERE s.line !~ '^\s*NO_REPLY\s*$') x) l;
    IF r.hand IS DISTINCT FROM (c->>'hand')::boolean OR r.said IS DISTINCT FROM (c->>'said')::boolean OR btrim(COALESCE(r.reply, ''), E' \n') <> c->>'out' THEN
      RAISE EXCEPTION 'FAIL: % -> %', c, r;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS Abgabe-Regel in SQL (54 Faelle)';
END $t$;
ROLLBACK;
