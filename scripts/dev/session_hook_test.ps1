#Requires -Version 7.6
# Test der Hooks, die den Sitzungsablauf begleiten: .claude/hooks/session_coordination.ps1, check_dev_env.ps1,
# check_ci_status.ps1 (SessionStart), coordination_mode_guard.ps1 und dev_cycle_plan_gate.ps1 (PreToolUse). Jeder laeuft
# wie unter Claude Code (JSON auf stdin, eigener Prozess); geprueft wird deny, Kontext-Text oder Stille. Die Hooks, die
# git fragen, laufen in einem Wegwerf-Repo; die CI-Abfrage ist dort eine Attrappe. Kein Netz, kein Substrat, keine Kosten.
# Usage:  .\scripts\dev\session_hook_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$coordination = Join-Path $repo '.claude\hooks\session_coordination.ps1'
$devEnv = Join-Path $repo '.claude\hooks\check_dev_env.ps1'
$ciStatus = Join-Path $repo '.claude\hooks\check_ci_status.ps1'
$modeGuard = Join-Path $repo '.claude\hooks\coordination_mode_guard.ps1'
$planGate = Join-Path $repo '.claude\hooks\dev_cycle_plan_gate.ps1'
$u8 = New-Object System.Text.UTF8Encoding($false)
$failed = 0

. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment   # im Commit-Hook setzt git GIT_DIR & Co.: ohne das traefe das Wegwerf-Repo das echte
$sandbox = Join-Path $env:TEMP ('session_hook_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force $sandbox | Out-Null

# Rohe Ausgabe des Hooks als Bytes: eine BOM vor dem JSON verwirft Claude Code.
function Invoke-Hook([string]$Hook, [string]$Payload, [string]$Cwd = $sandbox) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = (Get-Process -Id $PID).Path
    $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$Hook`""
    $psi.WorkingDirectory = $Cwd
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.UseShellExecute = $false
    $p = [System.Diagnostics.Process]::Start($psi)
    $p.StandardInput.Write($Payload); $p.StandardInput.Close()
    $buf = New-Object System.IO.MemoryStream
    $p.StandardOutput.BaseStream.CopyTo($buf); $p.WaitForExit()
    $bytes = $buf.ToArray()
    $bom = $bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF
    $text = [System.Text.Encoding]::UTF8.GetString($bytes).Trim()
    $json = $null
    if ($text -and -not $bom) { try { $json = ($text | ConvertFrom-Json).hookSpecificOutput } catch { } }
    return [pscustomobject]@{ Code = $p.ExitCode; Text = $text; Bom = $bom; Json = $json }
}
function Assert-That([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}
function Assert-Silent([string]$Name, $r) { Assert-That $Name ($r.Code -eq 0 -and -not $r.Text) "(Exit $($r.Code): $($r.Text))" }
function Assert-Context([string]$Name, $r, [string]$Match) {
    Assert-That $Name ($r.Code -eq 0 -and -not $r.Bom -and $r.Json.hookEventName -eq 'SessionStart' -and $r.Json.additionalContext -match $Match) "(Exit $($r.Code): $($r.Text))"
}
function Assert-Deny([string]$Name, $r, [string]$Match) {
    Assert-That $Name ($r.Code -eq 0 -and -not $r.Bom -and $r.Json.permissionDecision -eq 'deny' -and $r.Json.permissionDecisionReason -match $Match) "(Exit $($r.Code): $($r.Text))"
}

try {
    Write-Host 'session_coordination:'
    Assert-Context 'erinnert an /sprint-package' (Invoke-Hook $coordination '{}') 'SESSION-KOORDINATION.*/sprint-package'

    Write-Host 'coordination_mode_guard:'
    function New-ModePayload([string]$Mode) { @{ tool_name = 'SendMessage'; permission_mode = $Mode } | ConvertTo-Json -Compress }
    Assert-Deny 'Bypass-Modus: gesperrt' (Invoke-Hook $modeGuard (New-ModePayload 'bypassPermissions')) 'BYPASS-MODUS'
    Assert-Silent 'Auto-Modus: frei' (Invoke-Hook $modeGuard (New-ModePayload 'auto'))
    Assert-Silent 'ohne permission_mode: frei' (Invoke-Hook $modeGuard '{"tool_name":"ListAgents"}')
    Assert-Silent 'kaputte Eingabe: frei' (Invoke-Hook $modeGuard '{')

    Write-Host 'dev_cycle_plan_gate:'
    function New-PlanPayload([string[]]$Lines) { @{ tool_name = 'ExitPlanMode'; tool_input = @{ plan = (($Lines + @('x' * 400)) -join "`n") } } | ConvertTo-Json -Compress -Depth 5 }
    $review = 'Plan-Reviewer: kurz, Runde 1: 2 Funde, eingearbeitet'
    $have = 'Vorhandenes: scripts/lib/x.ps1 erweitert'
    Assert-Deny 'kurzer Plan ohne Zeilen: gesperrt' (Invoke-Hook $planGate '{"tool_input":{"plan":"kurz"}}') 'PLAN OHNE REVIEW-ZEILE'
    Assert-Deny 'ohne Review-Zeile' (Invoke-Hook $planGate (New-PlanPayload $have, 'Denkstufe: medium')) 'PLAN OHNE REVIEW-ZEILE'
    foreach ($v in 'nicht noetig - nur Test', 'nicht nötig', 'ausstehend', 'keiner', 'Keine', 'offen', 'offen (Runde 1 läuft)', 'fehlt noch', 'TODO', 'TODO später', 'tbd', '-', 'nicht nötig weil nur Doku', 'nicht geprüft', 'ausstehend bis Runde 1', 'kein Review', 'Keine Meldung bisher', 'Keine Funde – Prüfung läuft noch', '—', '– später') {
        Assert-Deny "Platzhalter '$v': gesperrt" (Invoke-Hook $planGate (New-PlanPayload "Plan-Reviewer: $v", $have, 'Denkstufe: medium')) 'KEIN PRUEF-ERGEBNIS'
    }
    foreach ($v in 'Keine Meldung (kurz, Runde 1)', 'Keine Funde (kurz, Runde 1)', 'Kein Fund', 'Offene Funde: 0, eingearbeitet', 'nichts gefunden, Runde 1',
        'Keine offenen Funde (kurz, Runde 1)', 'Keine Meldungen', 'Kein Befund', 'Offene Funde: keine', 'Offene Punkte: keine', 'Nichts Auffälliges, Runde 1') {
        Assert-Silent "Ergebnis '$v': frei" (Invoke-Hook $planGate (New-PlanPayload "Plan-Reviewer: $v", $have, 'Denkstufe: medium'))
    }
    # Ein Marker ohne Wert nimmt nicht die naechste Zeile als Wert.
    Assert-Deny 'Plan-Reviewer ohne Wert' (Invoke-Hook $planGate (New-PlanPayload 'Plan-Reviewer:', 'Denkstufe: medium', $have)) 'PLAN OHNE REVIEW-ZEILE'
    Assert-Deny 'Vorhandenes ohne Wert' (Invoke-Hook $planGate (New-PlanPayload $review, 'Vorhandenes:', 'Denkstufe: medium')) 'PLAN OHNE VORHANDENES'
    Assert-Deny 'ohne Vorhandenes' (Invoke-Hook $planGate (New-PlanPayload $review, 'Denkstufe: medium')) 'PLAN OHNE VORHANDENES'
    Assert-Deny 'ohne Denkstufe' (Invoke-Hook $planGate (New-PlanPayload $review, $have)) 'PLAN OHNE DENKSTUFE'
    Assert-Deny 'high ohne Grund' (Invoke-Hook $planGate (New-PlanPayload $review, $have, 'Denkstufe: high')) 'HIGH OHNE GRUND'
    Assert-Silent 'alle Zeilen: frei' (Invoke-Hook $planGate (New-PlanPayload $review, $have, 'Denkstufe: medium'))
    Assert-Silent 'kurzer Plan mit allen Zeilen: frei' (Invoke-Hook $planGate (@{ tool_input = @{ plan = "$review`n$have`nDenkstufe: medium" } } | ConvertTo-Json -Compress -Depth 5))
    Assert-Silent 'fett und Tabelle, high mit Grund: frei' (Invoke-Hook $planGate (New-PlanPayload '**Plan-Reviewer:** bestanden', '**Vorhandenes:** nichts gefunden in scripts/lib', '| Denkstufe | high - neue Mechanik |'))
    $planFile = Join-Path $sandbox 'plan.md'
    [System.IO.File]::WriteAllText($planFile, ('x' * 400), $u8)
    Assert-Deny 'Plan nur als Datei wird gelesen' (Invoke-Hook $planGate (@{ tool_input = @{ planFilePath = $planFile } } | ConvertTo-Json -Compress)) 'PLAN OHNE REVIEW-ZEILE'
    Assert-Deny 'kein Plan-Text: gesperrt' (Invoke-Hook $planGate '{"tool_input":{}}') 'nicht lesbar'
    Assert-Silent 'kaputte Eingabe: frei' (Invoke-Hook $planGate '{')

    # --- Wegwerf-Repo fuer die Hooks, die ueber git in den Checkout schauen ---
    $box = Join-Path $sandbox 'repo'
    New-Item -ItemType Directory -Force (Join-Path $box 'scripts\lib'), (Join-Path $box '.local') | Out-Null
    Initialize-GitSandbox $box

    Write-Host 'check_dev_env:'
    Assert-Silent 'ohne devenv-Bibliothek: still' (Invoke-Hook $devEnv '{}' $box)
    $lib = Join-Path $box 'scripts\lib\devenv.ps1'
    # Die Windows-Skriptsperre haengt am Rechner: in der Kopie abgeschaltet, damit die Faelle ueberall gleich ausgehen.
    $libText = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\lib\devenv.ps1'), $u8)
    [System.IO.File]::WriteAllText($lib, "$libText`r`nfunction Get-ExecutionPolicyHint { `$null }`r`n", (New-Object System.Text.UTF8Encoding($true)))
    . (Join-Path $repo 'scripts\lib\devenv.ps1')
    $hash = Get-DevEnvRequirementHash
    function Set-Marker([hashtable]$State) { [System.IO.File]::WriteAllText((Join-Path $box '.local\devenv_state.json'), ($State | ConvertTo-Json -Compress), $u8) }
    Assert-Context 'ohne Marker: Einrichtung verlangt' (Invoke-Hook $devEnv '{}' $box) 'DEV-UMGEBUNG UNVOLLSTAENDIG'
    Set-Marker @{ complete = $true; hash = $hash; missing = @() }
    Assert-Silent 'eingerichtet: still' (Invoke-Hook $devEnv '{}' $box)
    Set-Marker @{ complete = $true; hash = 'alt'; missing = @() }
    Assert-Context 'Pins geaendert' (Invoke-Hook $devEnv '{}' $box) 'Tool-Versionen'
    Set-Marker @{ complete = $false; hash = $hash; missing = @('docker') }
    Assert-Context 'Docker fehlt' (Invoke-Hook $devEnv '{}' $box) 'Docker Desktop fehlt'
    [System.IO.File]::AppendAllText($lib, "function Get-ExecutionPolicyHint { 'SKRIPTSPERRE' }`r`n", $u8)
    Set-Marker @{ complete = $true; hash = $hash; missing = @() }
    Assert-Context 'Skriptsperre wird gemeldet' (Invoke-Hook $devEnv '{}' $box) 'SKRIPTSPERRE'

    Write-Host 'check_ci_status:'
    Assert-Silent 'ohne Abfrage-Skript: still' (Invoke-Hook $ciStatus '{}' $box)
    foreach ($f in 'check_ci_status.ps1', 'lib\ci_wait.ps1') { Copy-Item (Join-Path $repo "scripts\$f") (Join-Path $box "scripts\$f") }
    function Set-Runs([string]$Body) {
        [System.IO.File]::WriteAllText((Join-Path $box 'scripts\lib\github_runs.ps1'), "function Get-WorkflowRuns { param([string]`$Query, [string]`$Workflow) $Body }`r`n", $u8)
    }
    function New-Run([string]$Conclusion) {
        "if (-not `$Workflow) { [pscustomobject]@{ path = '.github/workflows/ci.yml'; status = 'completed'; conclusion = '$Conclusion'; event = 'push'; head_branch = 'main'; head_sha = 'abcdef0123456789'; created_at = '2030-01-02T03:04:05Z'; display_title = 'erfunden'; id = 42 } }"
    }
    Set-Runs (New-Run 'failure')
    Assert-Context 'roter Lauf auf main wird gemeldet' (Invoke-Hook $ciStatus '{}' $box) 'CI ROT.*ci \(failure, abcdef0'
    Set-Runs (New-Run 'success')
    Assert-Silent 'gruen: still' (Invoke-Hook $ciStatus '{}' $box)
    Set-Runs "throw 'offline'"
    Assert-Silent 'GitHub nicht abrufbar: still, Exit 0' (Invoke-Hook $ciStatus '{}' $box)
} finally {
    Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "session_hook_test: $failed Fehler."
exit $failed
