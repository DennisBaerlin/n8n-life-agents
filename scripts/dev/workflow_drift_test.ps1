#Requires -Version 7.6
# Test von build.ps1 -VerifyWorkflows: in einem Wegwerf-Repo (Kopie der Bau-Eingaben) laeuft der Vergleich erst auf dem unveraenderten
# Stand (gruen), dann nach vier Eingriffen (rot, jeder mit Dateiname): Hand-Aenderung, unsichtbares Null-Breite-Zeichen, geloeschtes
# JSON, JSON ohne Bau-Quelle. Der Vergleich darf nichts schreiben. Und Save-WorkflowFile: Owner-Kennung allein im Feld, mitten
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
    foreach ($rel in @('packages', 'scripts\build', 'scripts\lib')) {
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

    [System.IO.File]::WriteAllText((Join-Path $sandbox '.env'), "OWNER_CHAT_ID=909000000000001`n", $u8)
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
    function Save-Fields([string]$Name, [object[]]$Fields) {
        $wf = [ordered]@{ name = $Name; nodes = @((Build-Set 'Return probe' @(0, 0) $Fields)); connections = [ordered]@{}; settings = [ordered]@{} }
        try { [void](Save-WorkflowFile $wf $Name $wfOut '') } catch { $_.Exception.Message }
    }
    $msg = Save-Fields 'agent.probe' @( ,@('ok', 'true', 'boolean') ,@('form', 'text', 'string') )
    Assert-Case ($msg -match "'agent\.probe'.*'Return probe'") 'Set-Feld mit verschachteltem Namen: Abbruch nennt Workflow und Knoten' $msg
    $msg = Save-Fields 'agent.probe2' @(
        ,@('ok', 'true', 'boolean')
        ,@('form', 'text', 'string')
    )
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
