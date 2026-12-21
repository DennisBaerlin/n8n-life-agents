#Requires -Version 7.6
# sprint_evidence_test_lib.ps1 -- gemeinsamer Aufbau der Tests sprint_evidence_test*.ps1: Hilfsfunktionen, Konstanten, Wegwerf-Repo.
# Nur Dot-Sourcen, keine Faelle. Ein Test laedt die Datei, ruft im try-Block `. $InitSandbox` (Wegwerf-Repo als Haupt-Checkout,
# Leitung, Brief-Dateien) und raeumt $root im finally weg. Erwartet $ProcessFile aus dem Aufrufer (Ablauf-Datei statt config/process.json).
# Jeder Test legt sein eigenes Wegwerf-Repo an; die Teile laufen so unabhaengig und bei GitHub in verschiedenen Teilen.
# Usage: . (Join-Path $PSScriptRoot 'sprint_evidence_test_lib.ps1')   Exit-Code: keiner, die Datei wird nur geladen.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\sprint_evidence.ps1')
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Exe = (Get-Process -Id $PID).Path
$Lead = 'local_aaaa0001'; $S = 's7'
# Erfundene Pfade im Wegwerf-Repo.
$TA = 'scripts/dev/tool_a.ps1'; $TB = 'scripts/dev/tool_b.ps1'; $Guide = 'docs/reference/leitfaden.md'  # lint-ignore: erfundene Pfade
$Fn = 'packages/core/db/migrations/R__fn_demo.sql'; $Page = 'docs/site/content/seite.md'  # lint-ignore: erfundene Pfade
$OldTool = 'packages/core/build/workflows/tools/alt.ps1'; $NewTool = 'packages/core/build/workflows/tools/neu.ps1'  # lint-ignore: erfundene Pfade

function Invoke-Cli([string]$Name, [string[]]$CliArgs, [string]$Dir = $sandbox) {
    Push-Location $Dir
    try { $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "$Name.ps1") @CliArgs 2>&1 | Out-String } finally { Pop-Location }
    return @{ Out = $out; Code = $LASTEXITCODE }
}
# sprint_evidence.ps1 im selben Prozess, nach der ersten Ausgabezeile abgeschnitten.
function Invoke-Cut([string]$ArgLine, [string]$Dir) {
    Push-Location $Dir
    try { return (& $Exe -NoProfile -ExecutionPolicy Bypass -Command "& '$(Join-Path $PSScriptRoot 'sprint_evidence.ps1')' $ArgLine | Select-Object -First 1" 2>&1 | Out-String) } finally { Pop-Location }
}
function Write-Into([string]$Dir, [hashtable]$Files) {
    foreach ($k in $Files.Keys) {
        $p = Join-Path $Dir $k
        New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null
        [IO.File]::WriteAllText($p, $Files[$k], $Utf8)
    }
}
function Get-Head([string]$Dir) { return "$(& git -C $Dir rev-parse HEAD)".Trim() }
function Add-Commit([string]$Wt, [hashtable]$Files) {
    Write-Into $Wt $Files
    Invoke-SandboxGit @('add', '-A') -Dir $Wt; Invoke-SandboxGit @('commit', '-q', '-m', 'aenderung') -Dir $Wt
    return (Get-Head $Wt)
}
# Paket mit Brief und Platz, danach Platz frei (zaehlt nicht mehr gegen die Hoechstzahl; Brief und Abzweig bleiben).
# Ohne -NoPlan liegen Plan und Beleg der Pruefung Plan schon da (Punkte plan und beleg plan gruen), ueber die Bibliothek (ohne Tagebuch-Zeile).
# -Cause bug|task schreibt den Brief in Form 3 (Nachstellung, Fall gelaufen); ohne ihn Form 2 wie vor der Regel.
function New-Case([string]$P, [string[]]$Files, [string]$At, [switch]$NoPlan, [string]$Cause) {
    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket $P -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files $Files -ProcessFile $proc -Cause $Cause
    $slot = Add-SprintSlot -MainRoot $sandbox -SessionId $Lead -Paket $P -ProcessFile $proc -InUse @()
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket $P -State 'fertig'
    if (-not $NoPlan) { $null = Add-PlanEvidence $P (Save-Plan $P 'Kleiner Plan.') }
    $wt = Join-Path $root "wt-$P"
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', "feat/$P", $wt, $(if ($At) { $At } else { $slot.Entry.start.commit }))
    return $wt
}
function New-Report([string]$Stand, [int]$Funde = 0, [int]$Abg = 0, [string]$Extra = '', [int]$Erledigt = -1) {
    $f = Join-Path $root ('rep-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.md')
    [IO.File]::WriteAllText($f, "Ergebnis der Prüfung (erfunden)`n${Extra}Stand: $Stand`nFunde: $Funde`nAbgelehnt: $Abg`n" + $(if ($Erledigt -ge 0) { "Erledigt: $Erledigt`n" }), $Utf8)
    return $f
}
function Add-Evidence([string]$P, [string]$Check, [string]$Wt, [int]$Funde = 0, [int]$Abg = 0, [int]$Erledigt = -1) {
    return (Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket $P -Check $Check -ReportFile (New-Report (Get-Head $Wt) $Funde $Abg '' $Erledigt) -RepoDir $Wt)
}
function New-PlanFile([string]$Body, [string]$Kosten = 'keine', [string]$Abw = 'keine', [switch]$NoExisting) {
    $f = Join-Path $root ('plan-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.md')
    $t = "# Plan (erfunden)`n$Body`n"
    if (-not $NoExisting) { $t += "Vorhandenes: scripts/lib/erfunden.ps1 erweitert`nFällt zuerst weg: Teil 2`n" }
    if ($Kosten) { $t += "Kosten: $Kosten`n" }
    if ($Abw) { $t += "Abweichung: $Abw`n" }
    [IO.File]::WriteAllText($f, $t, $Utf8)
    return $f
}
function Save-Plan([string]$P, [string]$Body, [string]$Kosten = 'keine') { return (Save-SprintPlan $sandbox $S $P (New-PlanFile $Body $Kosten)).Sha }
function Add-PlanEvidence([string]$P, [string]$Sha, [int]$Funde = 0) {
    return (Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket $P -Check 'plan' -ReportFile (New-Report $Sha.Substring(0, 12) $Funde 0))
}
# Ein Abbruch der Pruefung wird ein Ergebnis mit Punkt abbruch: So wird der Fall rot mit Namen, statt den Test zu beenden.
function Test-Merge([string]$P) {
    try { return (Test-SprintMerge $sandbox $S $P "feat/$P") }
    catch { return [pscustomobject]@{ Ok = $false; Results = @([pscustomobject]@{ Ok = $false; Punkt = 'abbruch'; Grund = $_.Exception.Message }) } }
}
function Get-Fail($M, [string]$Punkt) { return @($M.Results | Where-Object { -not $_.Ok -and $_.Punkt -eq $Punkt })[0] }
function Format-Fails($M) { return (@($M.Results | Where-Object { -not $_.Ok } | ForEach-Object { "$($_.Punkt): $($_.Grund)" }) -join ' | ') }
function Assert-Ok($M, [string]$Name) { Assert-That ([bool]$M.Ok) $Name; if (-not $M.Ok) { Write-Host "         $(Format-Fails $M)" } }
function Assert-Rejected($M, [string]$Punkt, [string]$Rx, [string]$Name) {
    $f = Get-Fail $M $Punkt
    Assert-That (-not $M.Ok -and $f -and $f.Grund -match $Rx) $Name
    if (-not $f) { Write-Host "         erwartet $Punkt ~ $Rx; bekommen: $(Format-Fails $M)" }
}
function Assert-Throws([scriptblock]$Block, [string]$Rx, [string]$Name) {
    $msg = $null
    try { & $Block | Out-Null } catch { $msg = $_.Exception.Message }
    Assert-That ($msg -and $msg -match $Rx) $Name
    if (-not ($msg -and $msg -match $Rx)) { Write-Host "         Meldung: $msg" }
}

function Get-DiaryRows { if ([IO.File]::Exists($diary)) { return @([IO.File]::ReadAllText($diary, $Utf8).Split([char]10) | Where-Object { $_ }) }; return @() }
# Kennung eines Belegs in der Tagebuch-Zeile, hier unabhaengig von der Bibliothek gerechnet.
function Get-Id([string]$Path) { return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant().Substring(0, 12) }
function Get-Entry([string]$Art, [string]$Paket, [string]$Stand, [string]$Json) {
    return @(Get-DiaryRows | Where-Object { $_ -cmatch "^- \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2} \| $Art \| $S-$Paket $($Stand.Substring(0, 12)) beleg=$(Get-Id $Json) \| " })
}
function Get-EvidenceFile([string]$Paket, [string]$Name) { return (Join-Path $sandbox ".claude\sprint\belege\$S\$Paket\$Name.json") }

# Bericht mit Meldungen unter "Meldungen:" (-Vor: Abgelehnt aus Vorrunde) und Aufruf von sprint_evidence.ps1 -Defer (Auf der Liste).
function New-FindingReport([string]$Stand, [string[]]$Lines, [int]$Funde, [int]$Abg = 0, [int]$Erledigt = -1, [int]$Vor = -1) {
    $f = Join-Path $root ('rep-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.md')
    [IO.File]::WriteAllText($f, "Stand: $Stand`nFunde: $Funde`nAbgelehnt: $Abg`n$(if ($Erledigt -ge 0) { "Erledigt: $Erledigt`n" })$(if ($Vor -ge 0) { "Abgelehnt aus Vorrunde: $Vor`n" })Meldungen:`n$($Lines -join "`n")`n", $Utf8)
    return $f
}
function Invoke-Defer([string]$P, [string]$Ref, [string]$Reason = 'Betrifft nur die Doku, nicht das Fertig-wenn.', [string]$Entry = 'Satz veraltet erfunden', [string]$Session = $Lead) {
    return (Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', $P, '-Defer', $Ref, '-Reason', $Reason, '-Entry', $Entry, '-MainRoot', $sandbox, '-SessionId', $Session))
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('sprint_evidence_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sandbox = Join-Path $root 'main'
$diary = Join-Path $sandbox '.claude\sprint\tagebuch.md'
# Aufbau des Wegwerf-Repos; im try-Block des Tests mit `. $InitSandbox` im selben Bereich ausfuehren, davor Clear-GitEnvironment im Test (hook_path_lint) und hier (git_sandbox_test liest nur die Datei mit dem Aufruf).
$InitSandbox = {
    New-Item -ItemType Directory -Force $sandbox | Out-Null
    Clear-GitEnvironment
    Initialize-GitSandbox $sandbox
    Write-SandboxFile '.gitignore' ".claude/`n"
    Write-SandboxFile 'README.md' "erfunden`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'wurzel')
    $rootCommit = Get-Head $sandbox
    $def = [IO.File]::ReadAllText($(if ($ProcessFile) { (Resolve-Path -LiteralPath $ProcessFile).Path } else { Join-Path $PSScriptRoot '..\..\config\process.json' }), $Utf8) | ConvertFrom-Json -DateKind String
    $def.limits.max_sessions = 2
    Write-SandboxFile 'config/process.json' ($def | ConvertTo-Json -Depth 30)
    $proc = Join-Path $sandbox 'config\process.json'
    Write-Into $sandbox @{
        $TA = "# a`n"; $TB = "# b`n"; 'scripts/lib/process.ps1' = "# zone`n"
        $Fn = "-- demo`n"; $Page = "Seite`n"
        $OldTool = "# alt`n"; $Guide = "Ein Leitfaden.`nZweite Zeile.`n"
    }
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'start')
    $null = Register-SprintLead $sandbox $Lead $S
    $wordingFile = Join-Path $root 'wort.md'; [IO.File]::WriteAllText($wordingFile, "Baue es.`n", $Utf8)
    $taskFile = Join-Path $root 'auf.md'; [IO.File]::WriteAllText($taskFile, "Aufgabe X.`n", $Utf8)
}
