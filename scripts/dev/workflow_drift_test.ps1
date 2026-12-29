#Requires -Version 7.6
# Test von build.ps1 -VerifyWorkflows: in einem Wegwerf-Repo (Kopie der Bau-Eingaben) laeuft der Vergleich erst auf dem unveraenderten
# Stand (gruen), dann nach vier Eingriffen (rot, jeder mit Dateiname): Hand-Aenderung, unsichtbares Null-Breite-Zeichen, geloeschtes
# JSON, JSON ohne Bau-Quelle. Dazu build.ps1 -VerifyCatalog und gen_fn_catalog.ps1 -Verify (Katalog rot auch bei Gross-/Klein-
# schreibung, beide bei weichem Trennstrich; ein Paket im Dienst kern behaelt seine Kategorien, solange dort Werkzeuge liegen). Der Vergleich darf nichts schreiben. Das Rechte-Gate in gen_fn_catalog.ps1: jede
# SECURITY-DEFINER-Funktion einzeln, in jeder SQL-Datei der Pakete. Und Save-WorkflowFile: Owner-Kennung allein im Feld, mitten
# im Text, Platzhalter-Wert 0. Ein Bau mit OWNER_CHAT_ID=0, leer oder ohne Zahl.
# Aufruf: .\scripts\dev\workflow_drift_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz; die echte .env bleibt
# ungelesen (das Wegwerf-Repo bekommt eine mit erfundenem OWNER_CHAT_ID).
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Assert-Case([bool]$Ok, [string]$Name, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:fails++ }
}

$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ('wfd_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $sandbox | Out-Null
try {
    Initialize-GitSandbox $sandbox
    foreach ($rel in @('packages', 'scripts\build', 'scripts\lib', 'tests\agent', 'scripts\gen_fn_catalog.ps1', 'docs\fn_catalog.md')) {
        $to = Join-Path $sandbox $rel
        New-Item -ItemType Directory -Force (Split-Path $to) | Out-Null
        Copy-Item -LiteralPath (Join-Path $repo $rel) -Destination $to -Recurse
    }
    $build = Join-Path $sandbox 'scripts\build\build.ps1'
    function Invoke-Script([string]$Script, [string[]]$ScriptArgs) {
        $out = (& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $Script @ScriptArgs 2>&1 | Out-String)
        return @{ code = $LASTEXITCODE; out = $out }
    }
    function Invoke-Verify { return (Invoke-Script $build @('-VerifyWorkflows')) }

    $r = Invoke-Verify
    Assert-Case ($r.code -eq 0 -and $r.out -match 'Workflow-Verify OK') 'unveraenderter Stand ist gruen' "(Exit $($r.code)): $($r.out)"

    # Erzeugte Texte (Faehigkeiten-Katalog, fn-Katalog): der Vergleich ist ordinal. -ne/-ceq uebergingen Gross-/Kleinschreibung bzw.
    # Zeichen ohne Gewicht (weicher Trennstrich U+00AD), ein Hand-Eingriff bliebe gruen. -VerifyCatalog allein liest OWNER_CHAT_ID
    # aus der .env: hier ein erfundener Wert im Wegwerf-Repo.
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.env'), "OWNER_CHAT_ID=909000000000001`n", $u8)
    $r = Invoke-Script $build @('-VerifyCatalog')
    Assert-Case ($r.code -eq 0 -and $r.out -match 'Catalog-Verify OK') 'Katalog: unveraenderter Stand ist gruen' "(Exit $($r.code)): $($r.out)"
    $frag = Join-Path $sandbox 'packages\finance\seed\capabilities_catalog\de.fragment.md'
    $fragText = [System.IO.File]::ReadAllText($frag, $u8)
    $heading = [regex]::Match($fragText, '(?m)^## (\p{Lu})(\w{3,})').Value
    foreach ($case in @(@{ n = 'andere Gross-/Kleinschreibung'; t = $heading.ToLowerInvariant() }, @{ n = 'unsichtbares Zeichen'; t = $heading.Insert(5, [string][char]0x00AD) })) {
        [System.IO.File]::WriteAllText($frag, $fragText.Replace($heading, $case.t), $u8)
        $r = Invoke-Script $build @('-VerifyCatalog')
        Assert-Case ($heading -and $r.code -ne 0 -and $r.out -match 'DRIFT: Fragment packages/finance') "Katalog: $($case.n) im Fragment ist Drift" "(Exit $($r.code))"
    }
    [System.IO.File]::WriteAllText($frag, $fragText, $u8)
    # Pakete im Dienst kern haben keine Werkzeug-Def mehr: Jede Kategorie des Manifests steht im Fragment; ohne Werkzeuge traegt sie nichts.
    $kernPkgs = @(Get-ChildItem (Join-Path $sandbox 'packages\*\manifest.json') | Where-Object {
        $m = [System.IO.File]::ReadAllText($_.FullName, $u8) | ConvertFrom-Json; [string]$m.runtime -ceq 'kern' -and @($m.catalog.categories).Count })
    Assert-Case ($kernPkgs.Count -ge 1) 'Katalog: ein Paket im Dienst kern mit Kategorien ist da'
    foreach ($mf in $kernPkgs) {
        $pkg = $mf.Directory.Name; $mText = [System.IO.File]::ReadAllText($mf.FullName, $u8); $m = $mText | ConvertFrom-Json
        $texts = [System.IO.File]::ReadAllText((Join-Path $mf.Directory 'locales\de.json'), $u8) | ConvertFrom-Json
        $kernFrag = [System.IO.File]::ReadAllText((Join-Path $mf.Directory 'seed\capabilities_catalog\de.fragment.md'), $u8)
        $lost = @($m.catalog.categories | Where-Object { $h = [string]$texts."$pkg.help.$($_.id).title"; -not $h -or -not $kernFrag.Contains("## $h") })
        Assert-Case ($lost.Count -eq 0) "Katalog: $pkg behaelt seine Kategorien" "($(@($lost.id) -join ', '))"
        $tools = Join-Path $mf.Directory 'kern\tools'; $aside = Join-Path $sandbox 'tools_aside'
        Move-Item -LiteralPath $tools -Destination $aside
        $r = Invoke-Script $build @('-VerifyCatalog')
        Assert-Case ($r.code -ne 0 -and $r.out -match "DRIFT: Fragment packages/$pkg") "Katalog: Kategorie von $pkg ohne ein Werkzeug ist Drift" "(Exit $($r.code))"
        Move-Item -LiteralPath $aside -Destination $tools
    }
    # OWNER_CHAT_ID=0 (.env-Stummel): Ein Bau darf aus einem "0" im JSON keinen Platzhalter machen. Leer oder kein Zahlenwert bricht ab.
    # Das "0" bekommt der Bauplan im Wegwerf-Repo: Kein Ablauf, der in n8n bleibt, traegt von sich aus eines.
    $zeroWf = 'core.sub_send_chat_prompt'; $zeroJson = (Get-ChildItem (Join-Path $sandbox 'packages\core\workflows') -Filter "*-$zeroWf.json").FullName
    $zeroDef = Join-Path $sandbox "packages\core\build\workflows\$zeroWf.ps1"
    $defText = [System.IO.File]::ReadAllText($zeroDef, $u8); $shipped = [System.IO.File]::ReadAllText($zeroJson, $u8)
    [System.IO.File]::WriteAllText($zeroDef, $defText.Replace("mode = 'runOnceForEachItem'; ", "mode = 'runOnceForEachItem'; probe = '0'; "), $u8)
    [void](Invoke-Script $build @('-Only', $zeroWf))
    $zeroText = [System.IO.File]::ReadAllText($zeroJson, $u8)
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.env'), "OWNER_CHAT_ID=0`n", $u8)
    $r = Invoke-Script $build @('-Only', $zeroWf)
    Assert-Case ($r.code -eq 0 -and $zeroText.Contains('"0"') -and [System.IO.File]::ReadAllText($zeroJson, $u8) -ceq $zeroText) 'Bau mit OWNER_CHAT_ID=0 laesst das JSON, wie es ist' "(Exit $($r.code)): $($r.out)"
    Assert-Case ($r.out -match 'OWNER_CHAT_ID ist 0') 'Bau mit OWNER_CHAT_ID=0 sagt es'
    [System.IO.File]::WriteAllText($zeroJson, $zeroText, $u8)
    foreach ($bad in @('', 'abc')) {
        [System.IO.File]::WriteAllText((Join-Path $sandbox '.env'), "OWNER_CHAT_ID=$bad`n", $u8)
        $r = Invoke-Script $build @('-Only', $zeroWf)
        Assert-Case ($r.code -ne 0 -and $r.out -match 'keine Zahl' -and [System.IO.File]::ReadAllText($zeroJson, $u8) -ceq $zeroText) "Bau mit OWNER_CHAT_ID='$bad' bricht ab" "(Exit $($r.code))"
    }
    [System.IO.File]::WriteAllText($zeroDef, $defText, $u8); [System.IO.File]::WriteAllText($zeroJson, $shipped, $u8)
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.env'), "OWNER_CHAT_ID=909000000000001`n", $u8)
    $fnGen = Join-Path $sandbox 'scripts\gen_fn_catalog.ps1'; $fnMd = Join-Path $sandbox 'docs\fn_catalog.md'
    $r = Invoke-Script $fnGen @('-Verify')
    Assert-Case ($r.code -eq 0 -and $r.out -match 'fn-Katalog OK') 'fn-Katalog: unveraenderter Stand ist gruen' "(Exit $($r.code)): $($r.out)"
    $fnText = [System.IO.File]::ReadAllText($fnMd, $u8)
    [System.IO.File]::WriteAllText($fnMd, $fnText.Insert($fnText.IndexOf('fn_', [System.StringComparison]::Ordinal) + 1, [string][char]0x00AD), $u8)
    $r = Invoke-Script $fnGen @('-Verify')
    Assert-Case ($r.code -ne 0 -and $r.out -match 'DRIFT') 'fn-Katalog: unsichtbares Zeichen ist Drift' "(Exit $($r.code))"
    [System.IO.File]::WriteAllText($fnMd, $fnText, $u8)

    # Rechte-Gate: Die Proben liegen in Init-Dateien (der Katalog liest sie nicht, ein roter Lauf kommt also nie von Drift).
    $probeDir = Join-Path $sandbox 'packages\core\db'
    $pin = 'SET search_path = pg_catalog, pg_temp'
    function New-Definer([string]$Sig, [string]$Attr = "SECURITY DEFINER $pin", [string]$Kind = 'FUNCTION') {
        $ret = if ($Kind -eq 'FUNCTION') { ' RETURNS int' } else { '' }
        return "CREATE OR REPLACE $Kind $Sig$ret LANGUAGE plpgsql $Attr AS `$`$ BEGIN RETURN 1; END; `$`$;`n"
    }
    function New-Revoke([string]$Target, [string]$From = 'PUBLIC') { return "REVOKE ALL ON FUNCTION $Target FROM $From;`n" }
    function Invoke-Probe([hashtable]$Files) {
        foreach ($n in $Files.Keys) { [System.IO.File]::WriteAllText((Join-Path $probeDir $n), $Files[$n], $u8) }
        try { return (Invoke-Script $fnGen @('-Verify')) } finally { foreach ($n in $Files.Keys) { Remove-Item -LiteralPath (Join-Path $probeDir $n) } }
    }
    $green = @(
        (New-Definer 'x.fn_ok_two_a()'), (New-Revoke 'x.fn_ok_two_a()')
        (New-Definer 'x.fn_ok_two_b()'), "REVOKE EXECUTE ON FUNCTION x.fn_ok_two_b()`n  FROM context_ro, public;`n"
        (New-Definer 'x.fn_ok_invoker()' ''), (New-Definer 'x.fn_ok_comment()' "/* SECURITY DEFINER */ -- SECURITY DEFINER`n")
        "COMMENT ON FUNCTION x.fn_ok_two_a() IS 'Alter der Person; laeuft als SECURITY DEFINER';`n"
        (New-Definer "x.fn_ok_default(p text DEFAULT ';')"), "REVOKE ALL PRIVILEGES ON FUNCTION x.fn_ok_default(text) FROM PUBLIC;`n"
        (New-Definer 'x.fn_ok_over(a int)'), (New-Definer 'x.fn_ok_over(a text)'), (New-Revoke 'x.fn_ok_over(int), x.fn_ok_over(text)')
        (New-Definer 'x.pr_ok()' -Kind 'PROCEDURE'), "REVOKE ALL ON PROCEDURE x.pr_ok() FROM PUBLIC;`n"
        # `/*` im Zeilenkommentar oeffnet keinen Block bis zum naechsten `*/`.
        "-- packages/*/db`nCREATE FUNCTION x.fn_ok_tail() RETURNS int AS `$b`$ SELECT 1 `$b`$ LANGUAGE sql SECURITY DEFINER $pin;`nREVOKE ALL ON ROUTINE x.fn_ok_tail() FROM PUBLIC; /* Ende */`n"
    ) -join ''
    $r = Invoke-Probe @{ 'zz_green_init.sql' = $green }
    Assert-Case ($r.code -eq 0 -and $r.out -match 'fn-Katalog OK') 'Rechte-Gate: jede richtige Schreibweise ist gruen' "(Exit $($r.code)): $($r.out)"
    $noRevoke = 'REVOKE .* FROM PUBLIC'
    $red = [ordered]@{
        'x.fn_bad_second'  = @('zweite Funktion einer Datei ohne eigenes REVOKE', $noRevoke, (New-Definer 'x.fn_bad_second()'))
        'x.fn_bad_role'    = @('REVOKE nur fuer eine andere Rolle', $noRevoke, ((New-Definer 'x.fn_bad_role()') + (New-Revoke 'x.fn_bad_role()' 'context_ro')))
        'x.fn_bad_tail'    = @('SECURITY DEFINER hinter dem Rumpf', $noRevoke, "CREATE FUNCTION x.fn_bad_tail() RETURNS int AS `$b`$ SELECT 1 `$b`$ LANGUAGE sql SECURITY DEFINER $pin;`n")
        'x.fn_bad_default' = @('Semikolon im Vorgabewert', $noRevoke, (New-Definer "x.fn_bad_default(p text DEFAULT ';')"))
        'x.fn_bad_body'    = @('REVOKE nur im Rumpf einer anderen Funktion', $noRevoke, ((New-Definer 'x.fn_bad_body()') + "CREATE FUNCTION x.fn_other() RETURNS void LANGUAGE sql AS `$`$ ; $(New-Revoke 'x.fn_bad_body()') `$`$;`n"))
        'x.fn_bad_over'    = @('zwei gleichnamige Funktionen, ein REVOKE', $noRevoke, ((New-Definer 'x.fn_bad_over(a int)') + (New-Definer 'x.fn_bad_over(a text)') + (New-Revoke 'x.fn_bad_over(int)')))
        'x.fn_bad_mixed'   = @('REVOKE nur fuer die gleichnamige INVOKER-Funktion', $noRevoke, ((New-Definer 'x.fn_bad_mixed(a int)') + (New-Definer 'x.fn_bad_mixed(a text)' '') + (New-Revoke 'x.fn_bad_mixed(text)')))
        'x.fn_bad_alias'   = @('dieselbe Signatur zweimal geschrieben (int, integer)', $noRevoke, ((New-Definer 'x.fn_bad_alias(a int)') + (New-Definer 'x.fn_bad_alias(a text)') + (New-Revoke 'x.fn_bad_alias(int), x.fn_bad_alias(integer)')))
        'x.fn_bad_nested'  = @('REVOKE steht in einem verschachtelten Kommentar', $noRevoke, ((New-Definer 'x.fn_bad_nested()') + "/* alt /* Notiz */ $(New-Revoke 'x.fn_bad_nested()') */`n"))
        'x.fn_bad_nopin'   = @('search_path fehlt', 'SET search_path', ((New-Definer 'x.fn_bad_nopin()' 'SECURITY DEFINER') + (New-Revoke 'x.fn_bad_nopin()')))
        'x.fn_bad_order'   = @('pg_temp nicht zuletzt', 'pg_temp als letztes', ((New-Definer 'x.fn_bad_order()' 'SECURITY DEFINER SET search_path = pg_temp, pg_catalog') + (New-Revoke 'x.fn_bad_order()')))
    }
    $unreadable = [ordered]@{
        'zz_do_init.sql'     = @('DEFINER in einem DO-Block', "DO `$do`$ BEGIN EXECUTE 'CREATE FUNCTION x.f() RETURNS int LANGUAGE sql SECURITY DEFINER AS ''SELECT 1'''; END `$do`$;`n")
        'zz_text_init.sql'   = @('DEFINER in einem Text ausserhalb eines Rumpfs', "DO 'BEGIN EXECUTE ''CREATE FUNCTION x.f() RETURNS int LANGUAGE sql SECURITY DEFINER AS ''''SELECT 1''''''; END';`n")
        'zz_alter_init.sql'  = @('ALTER FUNCTION macht zum DEFINER', "ALTER FUNCTION x.f() SECURITY DEFINER;`n")
        'zz_quoted_init.sql' = @('Name in Anfuehrungszeichen', (New-Definer '"X".f()'))
    }
    $probes = @{ 'zz_red_init.sql' = $green + (@($red.Values | ForEach-Object { $_[2] }) -join '') }
    foreach ($n in $unreadable.Keys) { $probes[$n] = $unreadable[$n][1] }
    $r = Invoke-Probe $probes
    $lines = @($r.out -split "`r?`n")
    foreach ($fn in $red.Keys) {
        $hit = @($lines | Where-Object { $_ -match "zz_red_init\.sql.*$([regex]::Escape($fn))\b.*$($red[$fn][1])" })
        Assert-Case ($r.code -ne 0 -and $hit.Count -eq 1) "Rechte-Gate rot: $($red[$fn][0])"
    }
    foreach ($n in $unreadable.Keys) { Assert-Case (@($lines | Where-Object { $_ -match "$([regex]::Escape($n)).*nicht pruefbar" }).Count -eq 1) "Rechte-Gate rot: $($unreadable[$n][0])" }
    Assert-Case ($r.out -notmatch '_ok') 'Rechte-Gate: richtige Funktionen derselben Datei bleiben ungenannt' $r.out

    # Owner-Kennung: allein im Feld wird sie zum Platzhalter, mitten in einem Text bricht der Bau ab (Workflow und Knoten genannt, der
    # Wert nie). Ein Platzhalter-Wert wie 0 aus einem .env-Stummel steht in jedem JSON und darf nichts ausloesen.
    . (Join-Path $repo 'scripts\build\lib\build_helpers.ps1'); . (Join-Path $repo 'scripts\build\lib\workflow_lifecycle.ps1')
    $wfOut = Join-Path $sandbox 'redact'; New-Item -ItemType Directory -Path $wfOut | Out-Null
    $inventedUid = '4' * 9
    function Save-Probe([string]$Text, [string]$Uid = $inventedUid) {
        $wf = [ordered]@{ name = 'agent.probe'; nodes = @([ordered]@{ id = (New-Id); name = 'Send probe'; type = 'n8n-nodes-base.set'; typeVersion = 3.4; position = @(0, 0); parameters = [ordered]@{ chat = $Text } })
                          connections = [ordered]@{}; settings = [ordered]@{} }
        try { return @{ msg = ''; json = [System.IO.File]::ReadAllText((Save-WorkflowFile $wf 'agent.probe' $wfOut $Uid).File, $u8) } } catch { return @{ msg = $_.Exception.Message; json = '' } }
    }
    $r = Save-Probe $inventedUid
    Assert-Case ($r.json.Contains('"__OWNER_CHAT_ID__"') -and -not $r.json.Contains($inventedUid)) 'Owner-Kennung allein im Feld wird Platzhalter' $r.msg
    Remove-Item (Join-Path $wfOut '*')
    $r = Save-Probe "={{ [`$json.uid, '$inventedUid'].includes(1) }}"
    Assert-Case ($r.msg -match "'agent\.probe'.*'Send probe'" -and -not $r.msg.Contains($inventedUid)) 'Owner-Kennung mitten im Text: Abbruch nennt Workflow und Knoten, nie den Wert' $r.msg
    Assert-Case (@(Get-ChildItem $wfOut).Count -eq 0) 'nach dem Abbruch ist nichts geschrieben'
    $r = Save-Probe 'Wert 10' '0'
    Assert-Case ($r.json -and -not $r.msg) 'Platzhalter-Wert 0 bricht nicht ab' $r.msg
    # Set-Felder: zwei Tupel in einer Zeile (`,@('a',..) ,@('b',..)`) liest PowerShell als verschachtelte Liste; das Feld haette dann einen
    # Listen-Namen und keinen Wert, und n8n setzt es still nicht. Der Bau bricht mit Workflow und Knoten ab.
    $fieldWf = [ordered]@{ name = 'agent.probe'; nodes = @((Build-Return @(0, 0) @( ,@('ok', 'true', 'boolean') ,@('form', 'text', 'string') ) -Name 'Return probe')); connections = [ordered]@{}; settings = [ordered]@{} }
    $msg = ''; try { [void](Save-WorkflowFile $fieldWf 'agent.probe' $wfOut '') } catch { $msg = $_.Exception.Message }
    Assert-Case ($msg -match "'agent\.probe'.*'Return probe'") 'Set-Feld mit verschachteltem Namen: Abbruch nennt Workflow und Knoten' $msg
    $okWf = [ordered]@{ name = 'agent.probe2'; nodes = @((Build-Return @(0, 0) @(
        ,@('ok', 'true', 'boolean')
        ,@('form', 'text', 'string')
    ) -Name 'Return probe')); connections = [ordered]@{}; settings = [ordered]@{} }
    $msg = ''; try { [void](Save-WorkflowFile $okWf 'agent.probe2' $wfOut '') } catch { $msg = $_.Exception.Message }
    Assert-Case (-not $msg) 'Tupel je Zeile: kein Abbruch' $msg
    # Den Eingang der App ruft kein anderer Workflow per ID auf: Sein Fehlen bricht den Bau nicht ab, sondern muss als Drift erscheinen.
    $edited, $invisible, $deleted = @('core.sub_send_messages', 'core.sub_send_chat_prompt', 'core.main_app_serve' | ForEach-Object { Get-ChildItem (Join-Path $sandbox 'packages\core\workflows') -Filter "*-$_.json" })
    Assert-Case ($edited -and $invisible -and $deleted) 'drei Workflows als Versuchsobjekte da'
    $text = [System.IO.File]::ReadAllText($edited.FullName, $u8)
    [System.IO.File]::WriteAllText($edited.FullName, ([regex]'"name": "').Replace($text, '"name": "von Hand ', 1), $u8)
    $text = [System.IO.File]::ReadAllText($invisible.FullName, $u8)
    $at = $text.IndexOf('"name":', [System.StringComparison]::Ordinal) + 1
    [System.IO.File]::WriteAllText($invisible.FullName, $text.Insert($at, [string][char]0x200B), $u8)
    Remove-Item -LiteralPath $deleted.FullName
    $orphan = Join-Path $sandbox 'packages\core\workflows\AAAAAAAAAAAAAAAA-core.cron_gone.json'
    [System.IO.File]::WriteAllText($orphan, '{}', $u8)
    $before = [System.IO.File]::ReadAllText($edited.FullName, $u8)

    $r = Invoke-Verify
    Assert-Case ($r.code -eq 1) 'veraenderter Stand ist rot' "(Exit $($r.code))"
    Assert-Case ($r.out.Contains("Workflow weicht vom Bau ab: packages/core/workflows/$($edited.Name)")) 'Hand-Aenderung wird genannt' $r.out
    Assert-Case ($r.out.Contains("Workflow weicht vom Bau ab: packages/core/workflows/$($invisible.Name)")) 'Null-Breite-Zeichen wird genannt' $r.out
    $bare = $deleted.Name.Substring($deleted.Name.IndexOf('-') + 1)
    Assert-Case ($r.out.Contains("Workflow weicht vom Bau ab: packages/core/workflows/$bare")) 'fehlendes JSON wird genannt' $r.out
    Assert-Case ($r.out.Contains('Workflow ohne Bau-Quelle: packages/core/workflows/AAAAAAAAAAAAAAAA-core.cron_gone.json')) 'JSON ohne Bau-Quelle wird genannt' $r.out
    Assert-Case ([string]::Equals([System.IO.File]::ReadAllText($edited.FullName, $u8), $before, [System.StringComparison]::Ordinal) -and
                 -not (Test-Path -LiteralPath $deleted.FullName) -and (Test-Path -LiteralPath $orphan)) 'der Vergleich schreibt und loescht nichts'
} finally {
    Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue
}

if ($fails -eq 0) { Write-Host 'PASS workflow_drift_test' -ForegroundColor Green } else { Write-Host "workflow_drift_test: $fails rot" -ForegroundColor Red }
exit $fails
