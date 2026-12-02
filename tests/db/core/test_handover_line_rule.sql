-- tests/db/core/test_handover_line_rule.sql
-- GENERIERT: scripts/dev/next_step_marker_test.ps1 -Write (Fall-Tabelle dort, Ausdruck Get-HandoverSplitSql in scripts/lib/next_step_marker.ps1).
-- Die SQL-Fassung der Abgabe-Regel (Orchestrator-Knoten Previous specialist) entscheidet wie PowerShell und JavaScript.
BEGIN;
DO $t$
DECLARE c jsonb; r record;
BEGIN
  FOR c IN SELECT value FROM jsonb_array_elements($c$[
    {"in":"Ein Satz.\nHANDOVER","hand":true,"out":"Ein Satz."},
    {"in":"Ein Satz.\nHANDOVER:","hand":true,"out":"Ein Satz."},
    {"in":"Ein Satz.\nHANDOVER.","hand":true,"out":"Ein Satz."},
    {"in":"Ein Satz.\nHANDOVER: finance_advisor","hand":true,"out":"Ein Satz."},
    {"in":"Ein Satz.\nHANDOVER finance","hand":true,"out":"Ein Satz."},
    {"in":"Ein Satz.\n  handover : agent.Monitor.  ","hand":true,"out":"Ein Satz."},
    {"in":"Ein Satz.\n**HANDOVER:** finance","hand":true,"out":"Ein Satz."},
    {"in":"Ein Satz.\n**HANDOVER: finance_advisor**","hand":true,"out":"Ein Satz."},
    {"in":"Ein Satz.\n`HANDOVER: monitor`","hand":true,"out":"Ein Satz."},
    {"in":"Ein Satz.\n__HANDOVER__","hand":true,"out":"Ein Satz."},
    {"in":"Ein Satz.\nHandover erledigt","hand":true,"out":"Ein Satz."},
    {"in":"Ein Satz.\nHANDOVER: montor","hand":true,"out":"Ein Satz."},
    {"in":"Gern.\n  handover  \n\n","hand":true,"out":"Gern."},
    {"in":"Ein Satz.\nHANDOVERS","hand":false,"out":"Ein Satz.\nHANDOVERS"},
    {"in":"Ein Satz.\nHANDOVER finance monitor","hand":false,"out":"Ein Satz.\nHANDOVER finance monitor"},
    {"in":"Ein Satz.\nHANDOVER: an die Buchhaltung","hand":false,"out":"Ein Satz.\nHANDOVER: an die Buchhaltung"},
    {"in":"Ein Satz.\nJetzt HANDOVER: finance","hand":false,"out":"Ein Satz.\nJetzt HANDOVER: finance"},
    {"in":"Ein Satz.\nHANDOVER_finance_x y","hand":false,"out":"Ein Satz.\nHANDOVER_finance_x y"},
    {"in":"Das Wort HANDOVER im Satz bleibt.","hand":false,"out":"Das Wort HANDOVER im Satz bleibt."},
    {"in":"","hand":false,"out":""},
    {"in":"Erst das.\n**Handover:**\n- Punkt eins","hand":false,"out":"Erst das.\n**Handover:**\n- Punkt eins"},
    {"in":"Erst das.\nHandover\n- Punkt eins","hand":false,"out":"Erst das.\nHandover\n- Punkt eins"},
    {"in":"Erst das.\nHANDOVER\n- Punkt eins","hand":false,"out":"Erst das.\nHANDOVER\n- Punkt eins"},
    {"in":"Erst das.\nHANDOVER:\n- Punkt eins","hand":false,"out":"Erst das.\nHANDOVER:\n- Punkt eins"},
    {"in":"Erst das.\nHANDOVER: erledigt\n- Punkt eins","hand":false,"out":"Erst das.\nHANDOVER: erledigt\n- Punkt eins"},
    {"in":"Erst das.\nhandover: finance\n- Punkt eins","hand":false,"out":"Erst das.\nhandover: finance\n- Punkt eins"},
    {"in":"Erst das.\nHANDOVER: finance_advisor\nNoch was.","hand":true,"out":"Erst das.\nNoch was."},
    {"in":"Erst das.\n**HANDOVER:** agent.monitor\nNoch was.","hand":true,"out":"Erst das.\nNoch was."},
    {"in":"Satz.\nHANDOVER: finance\n---","hand":true,"out":"Satz.\n---"},
    {"in":"Eins.\nHANDOVER: finance\nZwei.\nHANDOVER: monitor","hand":true,"out":"Eins.\nZwei."},
    {"in":"Satz.\nHANDOVER\nCHOICES Ja | Nein","hand":true,"out":"Satz.\nCHOICES Ja | Nein"},
    {"in":"Satz.\nhandover: finance\n\nCHOICES Ja | Nein\n","hand":true,"out":"Satz.\n\nCHOICES Ja | Nein"},
    {"in":"Satz.\nHANDOVER\n**CHOICES** Ja | Nein","hand":true,"out":"Satz.\n**CHOICES** Ja | Nein"},
    {"in":"Satz.\nhandover: finance\n\n**CHOICES** Ja | Nein\n","hand":true,"out":"Satz.\n\n**CHOICES** Ja | Nein"},
    {"in":"Satz.\nHANDOVER\nCHOICES: Ja | Nein","hand":true,"out":"Satz.\nCHOICES: Ja | Nein"},
    {"in":"Satz.\nhandover: finance\n\nCHOICES: Ja | Nein\n","hand":true,"out":"Satz.\n\nCHOICES: Ja | Nein"},
    {"in":"Satz.\nHANDOVER\n**CHOICES:** Ja | Nein","hand":true,"out":"Satz.\n**CHOICES:** Ja | Nein"},
    {"in":"Satz.\nhandover: finance\n\n**CHOICES:** Ja | Nein\n","hand":true,"out":"Satz.\n\n**CHOICES:** Ja | Nein"},
    {"in":"Satz.\nHANDOVER\nNEXT_STEP","hand":true,"out":"Satz.\nNEXT_STEP"},
    {"in":"Satz.\nhandover: finance\n\nNEXT_STEP\n","hand":true,"out":"Satz.\n\nNEXT_STEP"},
    {"in":"Satz.\nHANDOVER\nNO_REPLY","hand":true,"out":"Satz."},
    {"in":"Satz.\nhandover: finance\n\nNO_REPLY\n","hand":true,"out":"Satz."}
  ]$c$::jsonb) LOOP
    SELECT l.hand, l.reply INTO r FROM (SELECT COALESCE(bool_or(x.ho), false) AS hand, string_agg(x.line, E'\n' ORDER BY x.ord) FILTER (WHERE NOT x.ho) AS reply FROM (SELECT s.line, s.ord, s.line ~ '^\s*[*_\x60]*HANDOVER[\s:][*_\x60\s:]*(?:agent\.)?(finance|finance_advisor|monitor|guide|career_advisor|estate_advisor|paperless_assistant)[*_\x60.!:]*\s*$' OR (COALESCE(s.ord = max(s.ord) FILTER (WHERE s.line ~ '\S' AND s.line !~ '^\s*NEXT_STEP\s*$|^\s*NO_REPLY\s*$|^\s*[*_]*\s*(?:CHOICES|(?:Choices|choices)(?=[^|]*\|))[*_]*\s*:?[*_]*\s+(.*?)\s*$') OVER (), false) AND s.line ~* '^\s*[*_\x60]*HANDOVER(?:[\s:][*_\x60\s:]*(?:agent\.)?([a-z0-9_]*?))?[*_\x60.!:]*\s*$') AS ho FROM regexp_split_to_table(COALESCE(c->>'in', ''), E'\n') WITH ORDINALITY s(line, ord) WHERE s.line !~ '^\s*NO_REPLY\s*$') x) l;
    IF r.hand IS DISTINCT FROM (c->>'hand')::boolean OR btrim(COALESCE(r.reply, ''), E' \n') <> c->>'out' THEN
      RAISE EXCEPTION 'FAIL: % -> %', c, r;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS Abgabe-Regel in SQL (42 Faelle)';
END $t$;
ROLLBACK;
