#Requires -Version 7.6
# Fehl- und Gutfaelle von scripts/sql_pattern_lint.ps1 in einem Wegwerf-Baum (-Root). Je Regel mindestens ein Fall, der rot sein
# muss (ausser bei W6d und W6f samt Datei und Zeile), und einer mit der richtigen Schreibweise, der gruen sein muss. Jeder Fall laeuft nur
# mit seiner Regel (-Only), damit ein Mini-Baum nicht an einer anderen Regel haengt.
# gate: manual (Verdrahtung samt Lint in .pre-commit-config.yaml erst, wenn der Bestand je Regel behoben ist)
# Usage: .\scripts\dev\sql_pattern_lint_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle, hoechstens 255. Kein Docker.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = Join-Path $PSScriptRoot '..\sql_pattern_lint.ps1'
$fails = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')

$fnPath = 'packages\x\db\migrations\R__fn_x.sql'
$fnRel = $fnPath.Replace('\', '/')
# Der Rumpf beginnt in Zeile 4 der Datei.
function New-Fn([string]$Body, [string]$Signature = 'x.fn_x(p jsonb) RETURNS jsonb', [string]$Declare = '', [string]$Attr = '') {
    return "CREATE OR REPLACE FUNCTION $Signature LANGUAGE plpgsql $Attr AS `$`$`nDECLARE $Declare`nBEGIN`n$Body`nEND;`n`$`$;`n"
}
function Test-Case([string]$Rule, [string]$Name, [hashtable]$Files, [bool]$ExpectRed, [string]$ExpectText = '') {
    if ($ExpectRed -and -not $ExpectText) { $ExpectText = "[$Rule]" }
    Test-LintCase -Lint $lint -Name "$Rule $Name" -Files $Files -ExpectRed $ExpectRed -ExpectText $ExpectText -LintArgs @('-Only', $Rule)
}
function Test-Body([string]$Rule, [string]$Name, [string]$Body, [bool]$ExpectRed, [string]$ExpectText = '') {
    Test-Case $Rule $Name @{ $fnPath = (New-Fn $Body) } $ExpectRed $ExpectText
}

# --- W6a: fehlender Wert rutscht durch NOT IN --------------------------------------------------------------------------
Test-Body 'W6a' 'Variable ohne NULL-Pruefung ist rot, mit Datei und Zeile' "IF v_period NOT IN ('month', 'year') THEN RETURN NULL; END IF;" $true "[W6a] ${fnRel}:4"
Test-Body 'W6a' 'jsonb-Feld ohne NULL-Pruefung ist rot' "IF p->>'kind' NOT IN ('a', 'b') THEN RETURN NULL; END IF;" $true
Test-Body 'W6a' 'Verpackt in lower() ist rot' "IF lower(v_dir) NOT IN ('in', 'out') THEN RETURN NULL; END IF;" $true
Test-Body 'W6a' 'ELSIF ist rot' "IF true THEN NULL; ELSIF v_x NOT IN ('a') THEN NULL; END IF;" $true
Test-Body 'W6a' 'IS NULL in derselben Bedingung ist gruen' "IF v_period IS NULL OR v_period NOT IN ('month', 'year') THEN RETURN NULL; END IF;" $false
Test-Body 'W6a' 'COALESCE ist gruen' "IF COALESCE(v_period, '') NOT IN ('month', 'year') THEN RETURN NULL; END IF;" $false
Test-Body 'W6a' 'Frueher abgelehntes NULL ist gruen' "IF p->>'kind' IS NULL THEN RETURN NULL; END IF;`nIF p->>'kind' NOT IN ('a') THEN RETURN NULL; END IF;" $false
Test-Body 'W6a' 'Vorbelegung mit COALESCE ist gruen' "v_x := COALESCE(p->>'x', 'a');`nIF v_x NOT IN ('a', 'b') THEN RETURN NULL; END IF;" $false
Test-Body 'W6a' 'Schluessel-Pruefung mit ? ist gruen' "IF v_rs ? 'flag' AND jsonb_typeof(v_rs->'flag') NOT IN ('boolean', 'null') THEN RETURN NULL; END IF;" $false
Test-Body 'W6a' 'NULLIF(...) IS NOT NULL ist gruen' "IF NULLIF(p->>'origin', '') IS NOT NULL AND p->>'origin' NOT IN ('a') THEN RETURN NULL; END IF;" $false
Test-Body 'W6a' 'Variabler Schluessel mit NULL-Pruefung ist gruen' "IF NULLIF(p->>v_key, '') IS NOT NULL AND lower(p->>v_key) NOT IN ('true', 'false') THEN RETURN NULL; END IF;" $false
Test-Body 'W6a' 'Variabler Schluessel ohne NULL-Pruefung ist rot' "IF lower(p->>v_key) NOT IN ('true', 'false') THEN RETURN NULL; END IF;" $true
Test-Body 'W6a' 'Spalte im WHERE ist gruen' "IF EXISTS (SELECT 1 FROM x.t t WHERE t.status NOT IN ('done')) THEN NULL; END IF;" $false
Test-Body 'W6a' 'Kommentar und Text sind gruen' "-- IF v_x NOT IN ('a') THEN`nRAISE NOTICE 'IF v_x NOT IN (1)';" $false

# --- W6b: chat_id von Hand geprueft --------------------------------------------------------------------------------------
Test-Body 'W6b' 'Eigene Regex auf p_chat_id ist rot' "IF p_chat_id !~ '^[0-9]+`$' THEN RETURN NULL; END IF;" $true "[W6b] ${fnRel}:4"
Test-Body 'W6b' 'Eigene Regex auf p->>chat_id ist rot' "IF COALESCE(p->>'chat_id', '') ~ '^-?[0-9]{1,18}`$' THEN NULL; END IF;" $true
Test-Body 'W6b' 'Eigene Regex auf v_chat mit \d ist rot' "IF v_chat ~ '^\d+`$' THEN NULL; END IF;" $true
Test-Body 'W6b' 'fn_chat_id_numeric ist gruen' "IF core.fn_chat_id_numeric(p->>'chat_id') THEN NULL; END IF;" $false
Test-Body 'W6b' 'Ziffern-Regex auf anderem Wert ist gruen' "IF p->>'candidate_id' ~ '^[0-9]+`$' THEN NULL; END IF;" $false
Test-Body 'W6b' 'Nicht-Ziffern-Regex auf chat ist gruen' "IF v_chat ~ '^test_' THEN NULL; END IF;" $false
Test-Case 'W6b' 'Der Baustein selbst ist gruen' @{ $fnPath = (New-Fn "RETURN p_chat_id ~ '^[0-9]{1,18}`$';" 'core.fn_chat_id_numeric(p_chat_id text) RETURNS boolean') } $false

# --- W6c: rohe Zahl-Casts auf Eingaben -----------------------------------------------------------------------------------
Test-Body 'W6c' 'Roher numeric-Cast auf ein Eingabe-Feld ist rot' "v_a := (p->>'amount')::numeric;" $true "[W6c] ${fnRel}:4"
Test-Body 'W6c' 'Verpackt in NULLIF ist rot' "v_a := NULLIF(p->>'n', '')::int;" $true
Test-Body 'W6c' 'CAST-Schreibweise ist rot' "v_a := CAST(p->>'n' AS bigint);" $true
Test-Case 'W6c' 'Text-Parameter ist rot' @{ $fnPath = (New-Fn "RETURN to_jsonb(p_n::int);" 'x.fn_x(p_n text) RETURNS jsonb') } $true
Test-Body 'W6c' 'Vorher per Regex geprueft ist gruen' "IF p->>'n' !~ '^[0-9]{1,9}`$' THEN RETURN NULL; END IF;`nv_a := (p->>'n')::int;" $false
Test-Body 'W6c' 'CASE mit Pruefung ist gruen' "v_a := CASE WHEN p->>'id' ~ '^[0-9]{1,18}`$' THEN (p->>'id')::bigint END;" $false
Test-Body 'W6c' 'pg_input_is_valid ist gruen' "IF NOT pg_input_is_valid(p->>'a', 'numeric') THEN RETURN NULL; END IF;`nv_a := (p->>'a')::numeric;" $false
Test-Body 'W6c' 'fn_chat_id_numeric davor ist gruen' "IF core.fn_chat_id_numeric(p->>'chat_id') THEN v_a := (p->>'chat_id')::bigint; END IF;" $false
Test-Body 'W6c' 'jsonb_typeof davor ist gruen' "IF jsonb_typeof(p->'a') <> 'number' THEN RETURN NULL; END IF;`nv_a := (p->>'a')::numeric;" $false
Test-Body 'W6c' 'Wert aus eigener Rechnung ist gruen' "v_a := (v_gap->>'count')::int;`nv_b := (fn_parse(p->>'x'))::int;" $false

# --- W6d: eigene Geld-Rundung und locale-abhaengige Zahlformate ------------------------------------------------------------
$finPath = 'packages\finance\db\migrations\R__fn_x.sql'
Test-Case 'W6d' 'round(x, 2) in finance ist rot' @{ $finPath = (New-Fn 'v_a := round(v_x * v_y, 2);') } $true '[W6d] packages/finance'
Test-Case 'W6d' 'fn_round_money ist gruen' @{ $finPath = (New-Fn 'v_a := finance.fn_round_money(v_x, v_cur);') } $false
Test-Case 'W6d' 'Prozent mit Faktor 100 ist gruen' @{ $finPath = (New-Fn 'v_a := round(100 * v_gain / v_book, 2);') } $false
Test-Case 'W6d' 'Andere Stellenzahl ist gruen' @{ $finPath = (New-Fn 'v_a := round(v_x, 1);') } $false
Test-Body 'W6d' 'round(x, 2) ausserhalb finance ist gruen (dort gibt es die fn nicht)' 'v_a := round(v_x, 2);' $false
Test-Body 'W6d' 'to_char mit Locale-Zeichen D ist rot' "v_t := to_char(v_x, 'FM990D00');" $true
Test-Body 'W6d' 'to_char mit Gruppen-Zeichen G ist rot' "v_t := to_char(round(v_x, 0), 'FM999G999');" $true
Test-Body 'W6d' 'to_char mit Punkt und Datumsformat ist gruen' "v_t := to_char(v_x, 'FM990.00') || to_char(v_d, 'DD.MM.YYYY Day');" $false

# --- W6e: verworfenes {ok:false} und RAISE in Werkzeug-fns -------------------------------------------------------------
$calleePath = 'packages\x\db\migrations\R__fn_y.sql'
$callee = New-Fn "RETURN jsonb_build_object('ok', true);" 'x.fn_y(p jsonb) RETURNS jsonb'
$toolWf = 'packages\x\workflows\1-agent.x.tool_x.json'
$toolJson = '{ "name": "tool.x", "nodes": [ { "type": "n8n-nodes-base.postgres", "parameters": { "query": "SELECT x.fn_x($1::jsonb)" } } ] }'
Test-Case 'W6e' 'PERFORM auf jsonb-fn ist rot' @{ $fnPath = (New-Fn 'PERFORM x.fn_y(p);'); $calleePath = $callee } $true "[W6e] ${fnRel}:4"
Test-Case 'W6e' 'PERFORM auf void-fn ist gruen' @{ $fnPath = (New-Fn 'PERFORM x.fn_z(p);'); $calleePath = (New-Fn 'NULL;' 'x.fn_z(p jsonb) RETURNS void') } $false
Test-Case 'W6e' 'Ergebnis ausgewertet ist gruen' @{ $fnPath = (New-Fn 'v_r := x.fn_y(p);'); $calleePath = $callee } $false
Test-Case 'W6e' 'RAISE in Werkzeug-fn ist rot' @{ $fnPath = (New-Fn "RAISE EXCEPTION 'amount missing';"); $toolWf = $toolJson } $true
Test-Case 'W6e' 'RAISE ausserhalb eines Werkzeugs ist gruen' @{ $fnPath = (New-Fn "RAISE EXCEPTION 'guard';") } $false
Test-Case 'W6e' 'Eigener ERRCODE, Weiterwurf, config_ und NOTICE sind gruen' @{ $fnPath = (New-Fn "RAISE EXCEPTION USING ERRCODE = 'LA001';`nRAISE;`nRAISE EXCEPTION 'config_invalid: x';`nRAISE NOTICE 'a';"); $toolWf = $toolJson } $false

# --- W6f: fn ohne Aufrufer ausserhalb der Tests, und R__fn_ ohne Test --------------------------------------------------------
$own = (New-Fn 'RETURN NULL;') + "REVOKE ALL ON FUNCTION x.fn_x(jsonb) FROM public;`nGRANT EXECUTE ON FUNCTION x.fn_x(jsonb) TO x_rw;`n"
$tst = 'tests\db\x\test_fn_x.sql'
$call = "SELECT x.fn_x('{}');"
$caller = 'packages\x\workflows\1-agent.x.cron_x.json'
$callerJson = '{ "name": "c", "nodes": [ { "type": "n8n-nodes-base.postgres", "parameters": { "query": "SELECT x.fn_x($1)" } } ] }'
Test-Case 'W6f' 'Nur Definition und Test ist rot' @{ $fnPath = $own; $tst = $call } $true 'ohne Aufrufer'
Test-Case 'W6f' 'Aufruf aus einem Workflow ist gruen' @{ $fnPath = $own; $tst = $call; $caller = $callerJson } $false
Test-Case 'W6f' 'Nennung nur in einer Sticky-Note ist rot' @{ $fnPath = $own; $tst = $call; $caller = $callerJson.Replace('n8n-nodes-base.postgres', 'n8n-nodes-base.stickyNote') } $true 'ohne Aufrufer'
Test-Case 'W6f' 'Nur Selbstaufruf und Kommentare sind rot' @{ $fnPath = (New-Fn 'RETURN x.fn_x(p);'); $tst = $call; 'packages\x\build\a.ps1' = "# ruft x.fn_x`n"; 'packages\x\db\x_init.sql' = "-- x.fn_x`n" } $true 'ohne Aufrufer'
Test-Case 'W6f' 'Aufruf aus Build-Definition ist gruen' @{ $fnPath = $own; $tst = $call; 'packages\x\build\a.ps1' = "`$q = 'SELECT x.fn_x(`$1)'`n" } $false
Test-Case 'W6f' 'Name im Manifest ist gruen' @{ $fnPath = $own; $tst = $call; 'packages\x\manifest.json' = '{ "readiness_fn": "x.fn_x" }' } $false
Test-Case 'W6f' 'Register-Seed als Text ist gruen' @{ $fnPath = $own; $tst = $call; 'packages\x\db\x.reg_init.sql' = "INSERT INTO x.reg VALUES ('x.fn_x');" } $false
Test-Case 'W6f' 'Aufruf aus anderer fn ist gruen' @{ $fnPath = $own; $tst = $call; 'packages\x\db\x_init.sql' = (New-Fn 'RETURN x.fn_x(p);' 'x.fn_init(p jsonb) RETURNS jsonb') + "CREATE TRIGGER t EXECUTE FUNCTION x.fn_init();" } $false
Test-Case 'W6f' 'R__fn_ ohne Test ist rot' @{ $fnPath = $own; $caller = $callerJson } $true 'in keinem Test'
Test-Case 'W6f' 'Test nennt die fn nur im Kommentar: rot' @{ $fnPath = $own; $caller = $callerJson; $tst = "-- $call" } $true 'in keinem Test'

# --- W6g: LIKE mit '_' als ungewolltem Joker -----------------------------------------------------------------------------
Test-Body 'W6g' 'Unterstrich im Muster ist rot' "IF v_x LIKE 'test_%' THEN NULL; END IF;" $true "[W6g] ${fnRel}:4"
Test-Body 'W6g' 'NOT ILIKE mit Unterstrich ist rot' "IF v_x NOT ILIKE '%_memory' THEN NULL; END IF;" $true
Test-Body 'W6g' 'LIKE ANY mit Unterstrich ist rot' "IF v_x LIKE ANY (ARRAY['a%', 'b_%']) THEN NULL; END IF;" $true
Test-Body 'W6g' 'Maskierter Unterstrich ist gruen' "IF v_x LIKE 'test\_%' AND v_x LIKE '%\_chat\_memory' ESCAPE '\' THEN NULL; END IF;" $false
Test-Body 'W6g' 'starts_with und Muster ohne Unterstrich sind gruen' "IF starts_with(v_x, 'test_') OR v_x LIKE 'abc%' THEN NULL; END IF;" $false
Test-Body 'W6g' 'LIKE nur im Text ist gruen' "RAISE NOTICE 'x LIKE a_b';" $false

# --- W6h: DROP + ADD CONSTRAINT bei jedem Apply ----------------------------------------------------------------------------
$initPath = 'packages\x\db\x.tables_init.sql'
$swap = "ALTER TABLE x.t DROP CONSTRAINT IF EXISTS t_chk;`nALTER TABLE x.t ADD CONSTRAINT t_chk CHECK (n > 0);"
Test-Case 'W6h' 'Unbedingtes DROP und ADD ist rot' @{ $initPath = $swap } $true '[W6h] packages/x/db/x.tables_init.sql:1'
Test-Case 'W6h' 'In einem DO-Block ohne IF ist rot' @{ $initPath = "DO `$`$ BEGIN`n$swap`nEND `$`$;" } $true
Test-Case 'W6h' 'Nur bei Abweichung (IF) ist gruen' @{ $initPath = "DO `$`$ BEGIN`nIF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 't_chk') THEN`n$swap`nEND IF;`nEND `$`$;" } $false
Test-Case 'W6h' 'Reines Aufraeumen und neuer Constraint sind gruen' @{ $initPath = "ALTER TABLE x.t DROP CONSTRAINT IF EXISTS t_alt;`nIF true THEN END IF;`nALTER TABLE x.t ADD CONSTRAINT t_neu CHECK (n > 0);" } $false

# --- W6i: SECURITY DEFINER ohne REVOKE FROM PUBLIC ---------------------------------------------------------------------
$definer = New-Fn 'RETURN NULL;' -Attr 'SECURITY DEFINER'
Test-Case 'W6i' 'DEFINER ohne REVOKE ist rot' @{ $fnPath = $definer } $true "[W6i] ${fnRel}:1"
Test-Case 'W6i' 'REVOKE nur fuer eine andere Rolle ist rot' @{ $fnPath = $definer + 'REVOKE ALL ON FUNCTION x.fn_x(jsonb) FROM context_ro;' } $true
Test-Case 'W6i' 'REVOKE FROM PUBLIC ist gruen' @{ $fnPath = $definer + 'REVOKE ALL ON FUNCTION x.fn_x(jsonb) FROM public;' } $false
Test-Case 'W6i' 'DEFINER nach dem Rumpf, REVOKE EXECUTE ist gruen' @{ $fnPath = "CREATE FUNCTION x.fn_x() RETURNS int AS `$`$ SELECT 1 `$`$ LANGUAGE sql SECURITY DEFINER;`nREVOKE EXECUTE ON FUNCTION x.fn_x() FROM PUBLIC, context_ro;" } $false
Test-Case 'W6i' 'INVOKER ohne REVOKE ist gruen' @{ $fnPath = (New-Fn '-- SECURITY DEFINER nur im Kommentar') } $false

# --- W6j: Liste eines App-Bildschirms ohne eindeutigen letzten Sortier-Schluessel ---------------------------------------
$appPath = 'packages\x\db\migrations\R__fn_app_screen_x.sql'
$appRel = $appPath.Replace('\', '/')
function New-Screen([string]$Body) { return New-Fn $Body 'x.fn_app_screen_x(p jsonb) RETURNS jsonb' }
Test-Case 'W6j' 'Sortierung nur nach Name ist rot' @{ $appPath = (New-Screen 'v := (SELECT jsonb_agg(d.name ORDER BY d.name) FROM x.d d);') } $true "[W6j] ${appRel}:4"
Test-Case 'W6j' 'id nicht an letzter Stelle ist rot' @{ $appPath = (New-Screen 'v := (SELECT jsonb_agg(d.name ORDER BY d.id, d.val DESC NULLS LAST) FILTER (WHERE true) FROM x.d d);') } $true
Test-Case 'W6j' 'id als letzter Schluessel ist gruen' @{ $appPath = (New-Screen 'v := (SELECT jsonb_agg(d.name ORDER BY d.val DESC NULLS LAST, d.name, d.account_id) FROM x.d d);') } $false
Test-Case 'W6j' 'Positions-Spalte aus ORDINALITY, row_number und VALUES ist gruen' @{ $appPath = (New-Screen (@(
            'v := (SELECT jsonb_agg(t.e ORDER BY n) FROM jsonb_array_elements(p) WITH ORDINALITY AS t(e, n));'
            'v := (SELECT jsonb_agg(h.x ORDER BY h.rn) FROM (SELECT d.x, row_number() OVER (ORDER BY d.x, d.id) AS rn FROM x.d d) h);'
            "v := (SELECT jsonb_agg(v.x ORDER BY o) FROM (VALUES (1, 'a'), (2, 'b')) v(o, x));"
        ) -join "`n")) } $false
Test-Case 'W6j' 'Cursor-Schleife: LOOP beendet die Sortierung' @{ $appPath = (New-Screen "FOR r IN SELECT a.name FROM x.a a ORDER BY a.name, a.id LOOP`nv := r.name;`nEND LOOP;") } $false
Test-Case 'W6j' 'Feste UNION-ALL-Liste mit Positionszahl ist gruen' @{ $appPath = (New-Screen "v := (SELECT jsonb_agg(x.d ORDER BY x.o) FROM (`nSELECT -1 AS o, 'a' AS d WHERE v_a IS NOT DISTINCT FROM 1`nUNION ALL SELECT 2, (SELECT t.n FROM x.t t WHERE t.id = 1)) x);") } $false
Test-Case 'W6j' 'Positionszahl vor mehrzeiligen Zweigen ist rot' @{ $appPath = (New-Screen "v := (SELECT jsonb_agg(x.d ORDER BY x.o) FROM (`nSELECT 1 AS o, t.n AS d FROM x.t t`nUNION ALL SELECT 2, 'b') x);") } $true
Test-Case 'W6j' 'Umbenanntes row_number ist gruen' @{ $appPath = (New-Screen "v := (SELECT jsonb_agg(x.d ORDER BY x.o, x.k) FROM (`nSELECT 1 AS o, s.rn AS k, s.n AS d FROM (SELECT t.n, row_number() OVER (ORDER BY t.n, t.id) AS rn FROM x.t t) s) x);") } $false
Test-Case 'W6j' 'Dieselbe Sortierung ausserhalb eines App-Bildschirms ist gruen' @{ $fnPath = (New-Fn 'v := (SELECT jsonb_agg(d.name ORDER BY d.name) FROM x.d d);') } $false

# --- W6m: App-Bildschirm rechnet Summen und Rundungen selbst -------------------------------------------------------------
Test-Case 'W6m' 'sum() im Bildschirm ist rot' @{ $appPath = (New-Screen 'v := (SELECT sum(d.val) FROM x.d d);') } $true "[W6m] ${appRel}:4"
Test-Case 'W6m' 'round() im Bildschirm ist rot' @{ $appPath = (New-Screen 'v := round(v_x / 12, 2);') } $true
Test-Case 'W6m' 'Stimmiger Bildschirm: Summe aus der zustaendigen fn, Sortierung mit id' @{ $appPath = (New-Screen (@(
            '-- sum(d.val) steht nur im Kommentar'
            "v := jsonb_build_object('total', x.fn_total(p), 'note', 'round(1)', 'rows', (SELECT jsonb_agg(d.name ORDER BY d.name, d.id) FROM x.d d), 'n', x.fn_checksum(p));"
        ) -join "`n")) } $false
Test-Case 'W6m' 'Summe in der zustaendigen fn ist gruen' @{ $fnPath = (New-Fn 'v := (SELECT round(sum(d.val), 2) FROM x.d d);') } $false

# --- W6l: Ablehnung traegt code und reason -------------------------------------------------------------------------------
Test-Body 'W6l' 'Nur reason ist rot' "RETURN jsonb_build_object('ok', false, 'reason', 'x');" $true "[W6l] ${fnRel}:4"
Test-Body 'W6l' 'Nur code ist rot' "RETURN jsonb_build_object('ok', false, 'code', 'x');" $true
Test-Body 'W6l' 'Ohne beides ist rot' "RETURN jsonb_build_object('ok', false);" $true
Test-Body 'W6l' 'jsonb-Literal ohne code ist rot' "RETURN '{`"ok`": false, `"reason`": `"x`"}'::jsonb;" $true
Test-Body 'W6l' 'code und reason sind gruen' "RETURN jsonb_build_object('ok', false, 'code', 'x', 'reason', format('a %s', v_b), 'n', 1);" $false
Test-Body 'W6l' 'Weitergereichte Ablehnung ohne eigene Felder ist gruen' "RETURN v_chk || jsonb_build_object('ok', false);" $false
Test-Body 'W6l' 'Erfolg ist gruen' "RETURN jsonb_build_object('ok', true, 'reason', 'x');" $false

if ($fails -eq 0) { Write-Host 'sql_pattern_lint_test: alle Faelle bestanden' }
exit ([Math]::Min($fails, 255))
