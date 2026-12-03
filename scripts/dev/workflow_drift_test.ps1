#Requires -Version 7.6
# Test von build.ps1 -VerifyWorkflows: in einem Wegwerf-Repo (Kopie der Bau-Eingaben) laeuft der Vergleich erst auf dem unveraenderten
# Stand (gruen), dann nach vier Eingriffen (rot, jeder mit Dateiname): Hand-Aenderung, unsichtbares Null-Breite-Zeichen, geloeschtes
# JSON, JSON ohne Bau-Quelle. Dazu build.ps1 -VerifyCatalog und gen_fn_catalog.ps1 -Verify (Katalog rot auch bei Gross-/Klein-
# schreibung, beide bei weichem Trennstrich). Der Vergleich darf nichts schreiben. Und Save-WorkflowFile: Owner-Kennung allein im Feld, mitten
# im Text, Platzhalter-Wert 0.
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
    $fnGen = Join-Path $sandbox 'scripts\gen_fn_catalog.ps1'; $fnMd = Join-Path $sandbox 'docs\fn_catalog.md'
    $r = Invoke-Script $fnGen @('-Verify')
    Assert-Case ($r.code -eq 0 -and $r.out -match 'fn-Katalog OK') 'fn-Katalog: unveraenderter Stand ist gruen' "(Exit $($r.code)): $($r.out)"
    $fnText = [System.IO.File]::ReadAllText($fnMd, $u8)
    [System.IO.File]::WriteAllText($fnMd, $fnText.Insert($fnText.IndexOf('fn_', [System.StringComparison]::Ordinal) + 1, [string][char]0x00AD), $u8)
    $r = Invoke-Script $fnGen @('-Verify')
    Assert-Case ($r.code -ne 0 -and $r.out -match 'DRIFT') 'fn-Katalog: unsichtbares Zeichen ist Drift' "(Exit $($r.code))"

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
    # Crons ruft kein anderer Workflow per ID auf: ihr Fehlen bricht den Bau nicht ab, sondern muss als Drift erscheinen.
    $crons = @(Get-ChildItem (Join-Path $sandbox 'packages\finance\workflows') -Filter '*.cron_*.json' | Sort-Object Name)
    Assert-Case ($crons.Count -ge 3) 'drei Cron-Workflows als Versuchsobjekte da' "($($crons.Count))"
    $edited = $crons[0]; $invisible = $crons[1]; $deleted = $crons[2]
    $text = [System.IO.File]::ReadAllText($edited.FullName, $u8)
    [System.IO.File]::WriteAllText($edited.FullName, ([regex]'"name": "').Replace($text, '"name": "von Hand ', 1), $u8)
    $text = [System.IO.File]::ReadAllText($invisible.FullName, $u8)
    $at = $text.IndexOf('"name":', [System.StringComparison]::Ordinal) + 1
    [System.IO.File]::WriteAllText($invisible.FullName, $text.Insert($at, [string][char]0x200B), $u8)
    Remove-Item -LiteralPath $deleted.FullName
    $orphan = Join-Path $sandbox 'packages\finance\workflows\AAAAAAAAAAAAAAAA-agent.finance.cron_gone.json'
    [System.IO.File]::WriteAllText($orphan, '{}', $u8)
    $before = [System.IO.File]::ReadAllText($edited.FullName, $u8)

    $r = Invoke-Verify
    Assert-Case ($r.code -eq 1) 'veraenderter Stand ist rot' "(Exit $($r.code))"
    Assert-Case ($r.out.Contains("Workflow weicht vom Bau ab: packages/finance/workflows/$($edited.Name)")) 'Hand-Aenderung wird genannt' $r.out
    Assert-Case ($r.out.Contains("Workflow weicht vom Bau ab: packages/finance/workflows/$($invisible.Name)")) 'Null-Breite-Zeichen wird genannt' $r.out
    $bare = $deleted.Name.Substring($deleted.Name.IndexOf('-') + 1)
    Assert-Case ($r.out.Contains("Workflow weicht vom Bau ab: packages/finance/workflows/$bare")) 'fehlendes JSON wird genannt' $r.out
    Assert-Case ($r.out.Contains('Workflow ohne Bau-Quelle: packages/finance/workflows/AAAAAAAAAAAAAAAA-agent.finance.cron_gone.json')) 'JSON ohne Bau-Quelle wird genannt' $r.out
    Assert-Case ([string]::Equals([System.IO.File]::ReadAllText($edited.FullName, $u8), $before, [System.StringComparison]::Ordinal) -and
                 -not (Test-Path -LiteralPath $deleted.FullName) -and (Test-Path -LiteralPath $orphan)) 'der Vergleich schreibt und loescht nichts'
} finally {
    Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue
}

if ($fails -eq 0) { Write-Host 'PASS workflow_drift_test' -ForegroundColor Green } else { Write-Host "workflow_drift_test: $fails rot" -ForegroundColor Red }
exit $fails
