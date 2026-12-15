#Requires -Version 7.6
# sprint_evidence_test.ps1 -- prueft Belege, Plan ablegen, Freigabe, Bericht und die Pruefung vor dem Einspielen
# (scripts/lib/sprint_evidence.ps1, scripts/dev/sprint_way.ps1, sprint_evidence.ps1, sprint_approval.ps1, sprint_report.ps1,
# sprint_merge_check.ps1) samt den Tagebuch-Zeilen zu Belegen und Freigaben und dem Nachtragen (scripts/dev/journal_add.ps1,
# journal_check.ps1) in einem Wegwerf-Repo als Haupt-Checkout mit Arbeitsordnern je Paket. Leitung, Brief und Platz kommen
# ueber die Funktionen aus scripts/lib/sprint_start.ps1; die Ablauf-Datei ist die echte, nur mit Hoechstzahl 2 (jedes Paket gibt seinen
# Platz gleich wieder frei). Kein Docker, kein Netz.
# Jeder ablehnende Fall verlangt den Grund an genau seinem Pruefpunkt: Schaltet man einen Pruefpunkt ab, wird sein Fall rot.
# Usage: .\scripts\dev\sprint_evidence_test.ps1 [-ProcessFile <datei>]   Exit-Code = Anzahl roter Faelle.
#        -ProcessFile: Ablauf-Datei statt config/process.json, etwa eine Kopie mit way und surfaces, solange der Stand sie nicht traegt.
param([string]$ProcessFile)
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
function New-Case([string]$P, [string[]]$Files, [string]$At) {
    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket $P -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files $Files -ProcessFile $proc
    $slot = Add-SprintSlot -MainRoot $sandbox -SessionId $Lead -Paket $P -ProcessFile $proc -InUse @()
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket $P -State 'fertig'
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
function New-PlanFile([string]$Body, [string]$Kosten = 'keine', [string]$Abw = 'keine') {
    $f = Join-Path $root ('plan-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.md')
    $t = "# Plan (erfunden)`n$Body`n"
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

Clear-GitEnvironment
$root = Join-Path ([IO.Path]::GetTempPath()) ('sprint_evidence_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sandbox = Join-Path $root 'main'
$diary = Join-Path $sandbox '.claude\sprint\tagebuch.md'
New-Item -ItemType Directory -Force $sandbox | Out-Null
try {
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

    # --- kleiner Weg, Belege am Code ---
    $wt = New-Case 'ok1' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'ok1', '-Pruefung', 'code', '-Bericht', (New-Report (Get-Head $wt)), '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Beleg code') 'cli_beleg_geschrieben'
    $okHead = Get-Head $wt
    $okJson = Get-EvidenceFile 'ok1' "code-$okHead"
    $rows = @(Get-Entry 'Beleg' 'ok1' $okHead $okJson)
    Assert-That (@(Get-DiaryRows).Count -eq 1 -and $rows.Count -eq 1 -and $rows[0] -cmatch '\| code: Funde 0, abgelehnt 0, offen 0 \| [0-9a-f]{12}\z') 'tagebuch_beleg_code_zeile'
    if ($rows.Count -ne 1) { Write-Host "         $(Get-DiaryRows)" }
    $m = Test-Merge 'ok1'
    Assert-Ok $m 'ok_kleiner_weg'
    Assert-That (-not $m.Way.Normal -and ($m.Way.Checks -join ',') -eq 'code') 'ok_kleiner_weg_nur_code'
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'ok1', '-Zweig', 'feat/ok1', '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Prüfung vor dem Einspielen: OK') 'cli_einspiel_ok'
    Assert-That ($r.Out -match '(?m)^OK         konfig\r?$') 'cli_einspiel_konfig_sauber'
    # -Record: Beleg nur bei OK und nur mit dem Schalter; R13 liest ihn ueber dieselbe Datei (scripts/lib/merge_record.ps1).
    . (Join-Path $PSScriptRoot '..\lib\merge_record.ps1')
    $okFull = "$(& git -C $sandbox rev-parse feat/ok1)".Trim()
    $rec = Get-MergeRecordPath $sandbox $S 'ok1' $okFull
    Assert-That (-not (Test-Path -LiteralPath $rec)) 'cli_einspiel_ohne_record_kein_beleg'
    # Ziel des Belegs nur aus dem Register (integ_branch), nie aus dem Sprint-Namen gebaut; ohne Feld kein Beleg.
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'ok1', '-Zweig', 'feat/ok1', '-MainRoot', $sandbox, '-Record')
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Prüfung vor dem Einspielen: OK' -and $r.Out -match 'integ_branch' -and
        -not (Test-Path -LiteralPath $rec)) 'cli_einspiel_record_ohne_integ_branch_kein_beleg'
    $regFile = Join-Path $sandbox ".claude\sprint\$S.json"
    $regJson = [System.IO.File]::ReadAllText($regFile) | ConvertFrom-Json -DateKind String
    # Dasselbe Muster wie die Sperre (Test-MergeRecordTarget): ein Feld, das kein Sammel-Zweig ist, gibt dieselbe Meldung wie ein fehlendes.
    $regJson | Add-Member -NotePropertyName 'integ_branch' -NotePropertyValue 'integ'
    [System.IO.File]::WriteAllText($regFile, ($regJson | ConvertTo-Json -Depth 20), $Utf8)
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'ok1', '-Zweig', 'feat/ok1', '-MainRoot', $sandbox, '-Record')
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'sprint_integ_worktree\.ps1 -Branch' -and $r.Out -notmatch 'ist kein Sammel-Zweig integ/' -and
        -not (Test-Path -LiteralPath $rec)) 'cli_einspiel_record_integ_branch_kein_sammel_zweig_kein_beleg'
    $regJson.integ_branch = 'integ/s7-x'
    [System.IO.File]::WriteAllText($regFile, ($regJson | ConvertTo-Json -Depth 20), $Utf8)
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'ok1', '-Zweig', 'feat/ok1', '-MainRoot', $sandbox, '-Record')
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Beleg geschrieben: ' -and (Test-MergeRecord $sandbox $okFull 'integ/s7-x')) 'cli_einspiel_record_schreibt_beleg'
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }
    Assert-That (-not (Test-MergeRecord $sandbox $okFull "integ/$S")) 'cli_einspiel_record_ziel_nicht_aus_dem_sprint_namen'
    Assert-That (-not (Test-MergeRecord $sandbox $okFull 'integ/anderer-sprint')) 'cli_einspiel_record_nur_fuer_sein_ziel'
    $recText = [System.IO.File]::ReadAllText($rec) | ConvertFrom-Json -DateKind String
    Assert-That ($recText.zweig -eq 'feat/ok1' -and $recText.paket -eq 'ok1' -and $recText.head -eq $okFull -and $recText.target -eq 'integ/s7-x') 'cli_einspiel_record_inhalt'
    Remove-Item -LiteralPath $rec -Force
    # Fremder core.worktree in der gemeinsamen Config: abgelehnt, auch wenn alles andere passt; die Config bleibt unveraendert.
    $cfg = Join-Path $sandbox '.git\config'
    & git config --file $cfg core.worktree $root
    try {
        $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'ok1', '-Zweig', 'feat/ok1', '-MainRoot', $sandbox)
        $left = "$(& git config --file $cfg --get core.worktree)".Trim()
    } finally { & git config --file $cfg --unset-all core.worktree }
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT  konfig: core\.worktree = ' -and $r.Out -match 'Prüfung vor dem Einspielen: ABGELEHNT') 'cli_einspiel_fremder_core_worktree_abgelehnt'
    if ($r.Code -ne 1) { Write-Host "         $($r.Out)" }
    Assert-That ($left -eq $root) 'cli_einspiel_konfig_nur_gemeldet'
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'ok1', '-Zweig', 'feat/ok1', '-MainRoot', $root)
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT  konfig: gemeinsame git-Config nicht lesbar') 'cli_einspiel_konfig_nicht_lesbar_abgelehnt'
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'ok1', '-Pruefung', 'gibtsnicht', '-Bericht', (New-Report (Get-Head $wt)), '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'unbekannt') 'cli_beleg_pruefung_unbekannt'
    Assert-That (@(Get-DiaryRows).Count -eq 1) 'tagebuch_kein_beleg_keine_zeile'
    # Recherche: Beleg nur als Form (kein Datei-Muster erkennt neue Technik); schreibbar, aber von keinem Schritt verlangt.
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'ok1', '-Pruefung', 'recherche', '-Bericht', (New-Report (Get-Head $wt)), '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Beleg recherche' -and (Test-Path -LiteralPath (Get-EvidenceFile 'ok1' "recherche-$okHead"))) 'cli_beleg_recherche_nur_form'
    $m = Test-Merge 'ok1'
    Assert-Ok $m 'recherche_nicht_verlangt'
    Assert-That (($m.Way.Checks -join ',') -eq 'code') 'recherche_nicht_in_den_pruefungen_des_wegs'

    $wt = New-Case 'bf' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    Assert-Rejected (Test-Merge 'bf') 'beleg code' 'kein Beleg' 'beleg_fehlt'
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'bf', '-Zweig', 'feat/bf', '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT  beleg code' -and $r.Out -match 'Prüfung vor dem Einspielen: ABGELEHNT') 'cli_einspiel_abgelehnt'
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'bf', '-Zweig', 'feat/bf', '-MainRoot', $sandbox, '-Record')
    $bfFull = "$(& git -C $sandbox rev-parse feat/bf)".Trim()
    Assert-That ($r.Code -eq 1 -and -not (Test-MergeRecord $sandbox $bfFull 'integ/s7-x')) 'cli_einspiel_abgelehnt_mit_record_kein_beleg'

    $wt = New-Case 'ba' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'ba' 'code' $wt
    $null = Add-Commit $wt @{ $TB = "# b2`n" }
    Assert-Rejected (Test-Merge 'ba') 'beleg code' 'danach geändert: scripts/dev/tool_b\.ps1' 'beleg_alt'

    $wt = New-Case 'ke' @('scripts/dev/tool_*.ps1')
    $h1 = Add-Commit $wt @{ $TA = "# a2`n" }
    $b1 = Add-Evidence 'ke' 'code' $wt 2 0
    $null = Add-Commit $wt @{ $TA = "# a3`n" }
    $b2 = try { Add-Evidence 'ke' 'code' $wt 0 0 2 } catch { Write-Host "         $($_.Exception.Message)"; $null }
    Assert-That ($b1.bis -eq $h1 -and $b2.von -eq $h1 -and $b1.offen -eq 2 -and $b2.offen_vorher -eq 2 -and $b2.offen -eq 0) 'kette_von_ist_ende_davor'
    Assert-Ok (Test-Merge 'ke') 'kette'
    $b3 = try { Add-Evidence 'ke' 'code' $wt 0 0 2 } catch { Write-Host "         $($_.Exception.Message)"; $null }
    Assert-That ($b3.von -eq $h1 -and $b3.offen -eq 0) 'kette_erneuter_lauf_gleicher_stand'
    Assert-Throws { Add-Evidence 'ke' 'code' $wt 0 0 3 } 'Erledigt \(3\) groesser' 'kette_erledigt_zu_hoch'
    $fake = Join-Path $sandbox ".claude\sprint\belege\$S\ke\code-$('ab' * 20).json"
    [IO.File]::WriteAllText($fake, (@{ version = 1; check = 'code'; von = $h1; bis = ('ab' * 20); funde = 0; abgelehnt = 0; offen = 0 } | ConvertTo-Json), $Utf8)
    Assert-Ok (Test-Merge 'ke') 'kette_beleg_auf_unbekannten_commit'

    $wt = New-Case 'kg' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'kg' 'code' $wt 2 0
    Assert-Throws { Add-Evidence 'kg' 'code' $wt 0 0 } 'Funde verschwinden nicht' 'kette_gleicher_stand_weniger_funde_abgelehnt'
    Assert-Rejected (Test-Merge 'kg') 'beleg code' '2 offene Funde' 'kette_gleicher_stand_alter_beleg_bleibt'
    $b = try { Add-Evidence 'kg' 'code' $wt 2 2 } catch { Write-Host "         $($_.Exception.Message)"; $null }
    Assert-That ($b -and $b.offen -eq 0) 'kette_gleicher_stand_abgelehnt_mit_grund'
    Assert-Ok (Test-Merge 'kg') 'kette_gleicher_stand_abgelehnt_geht'

    $wt = New-Case 'kv' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'kv' 'code' $wt 2 0
    $null = Add-Commit $wt @{ $TB = "# b2`n" }
    $null = Add-Evidence 'kv' 'code' $wt 0 0
    Assert-Rejected (Test-Merge 'kv') 'beleg code' '2 offene Funde' 'kette_ohne_erledigt_bleibt_offen'

    $wt = New-Case 'ko' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'ko' 'code' $wt 2 0
    $null = Add-Commit $wt @{ $TA = "# a3`n" }
    $null = Add-Evidence 'ko' 'code' $wt 1 0 2
    Assert-Rejected (Test-Merge 'ko') 'beleg code' '1 offene Funde' 'kette_offen'

    $wt = New-Case 'fa' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'fa' 'code' $wt 2 2
    Assert-Ok (Test-Merge 'fa') 'fund_abgelehnt'

    # --- Dateien, Zone, Brief, Abzweig ---
    $wt = New-Case 'da' @($TA)
    $null = Add-Commit $wt @{ $TA = "# a2`n"; $TB = "# b2`n" }
    $null = Add-Evidence 'da' 'code' $wt
    Assert-Rejected (Test-Merge 'da') 'dateien' 'nicht im Brief: scripts/dev/tool_b\.ps1' 'datei_ausserhalb'

    $wt = New-Case 'zm' @('scripts/lib/*.ps1')
    $null = Add-Commit $wt @{ 'scripts/lib/process.ps1' = "# zone2`n" }
    $null = Add-Evidence 'zm' 'code' $wt
    Assert-Rejected (Test-Merge 'zm') 'zone' 'scripts/lib/process\.ps1' 'zone_ueber_muster'

    $wt = New-Case 'zb' @('scripts/lib/process.ps1')
    $null = Add-Commit $wt @{ 'scripts/lib/process.ps1' = "# zone2`n" }
    $null = Add-Evidence 'zb' 'code' $wt
    $null = Save-Plan 'zb' 'Regel-Datei anpassen.'
    $m = Test-Merge 'zb'
    Assert-Ok $m 'zone_im_brief'
    Assert-That (@($m.Way.Kinds.Name) -contains 'regeln') 'zone_im_brief_weg_regeln'

    $wt = New-Case 'zl' @('config/process.json', 'scripts/lib/*.ps1')
    $d2 = [IO.File]::ReadAllText((Join-Path $wt 'config\process.json'), $Utf8) | ConvertFrom-Json -DateKind String
    $d2.protected_zone.include = @($d2.protected_zone.include | Where-Object { $_.path -ne 'scripts/lib/process.ps1' })
    $null = Add-Commit $wt @{ 'config/process.json' = ($d2 | ConvertTo-Json -Depth 30); 'scripts/lib/process.ps1' = "# zone2`n" }
    $m = Test-Merge 'zl'
    $f = Get-Fail $m 'zone'
    Assert-That ($f -and $f.Grund -match 'scripts/lib/process\.ps1' -and $f.Grund -notmatch 'config/process\.json') 'zone_liste_aus_main'

    $wt = New-Case 'fp' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'fp' 'code' $wt
    $bp = Join-Path $sandbox ".claude\plans\$S\brief-fp.md"
    $bd = Read-SprintBrief $bp; $bd.aufgabe = 'Aufgabe Y, nachtraeglich.'; Write-SprintBrief $bp $bd
    $m = Test-Merge 'fp'
    Assert-Rejected $m 'fingerabdruck' 'weicht' 'fingerabdruck'
    Assert-That (-not (Get-Fail $m 'brief')) 'fingerabdruck_form_intakt'

    $wt = New-Case 'bh' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'bh' 'code' $wt
    $bp = Join-Path $sandbox ".claude\plans\$S\brief-bh.md"
    [IO.File]::WriteAllText($bp, [IO.File]::ReadAllText($bp, $Utf8).Replace('Bei Widerspruch gilt', 'Im Zweifel gilt'), $Utf8)
    Assert-Rejected (Test-Merge 'bh') 'brief' 'von Hand' 'brief_hand'
    Assert-Throws { Add-Evidence 'bh' 'code' $wt } 'von Hand' 'brief_hand_kein_beleg'

    $wt = New-Case 'az' @('scripts/dev/tool_*.ps1') $rootCommit
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    Assert-Rejected (Test-Merge 'az') 'abzweig' 'kein Vorfahre' 'abzweig_fremd'
    Assert-Throws { Add-Evidence 'az' 'code' $wt } 'kein Vorfahre' 'abzweig_fremd_kein_beleg'

    # --- normaler Weg: Plan, Pruefung Plan, Freigabe ---
    $wt = New-Case 'np' @('packages/core/db/**')
    $null = Add-Commit $wt @{ $Fn = "-- demo2`n" }
    $null = Add-Evidence 'np' 'code' $wt
    $m = Test-Merge 'np'
    Assert-Rejected $m 'plan' 'ohne abgelegten Plan' 'normal_ohne_plan'
    Assert-That ($m.Way.Risky -and @($m.Way.RiskyKinds) -contains 'rechnen' -and @($m.Way.Checks) -contains 'plan') 'normal_rechnen_riskant'

    $wt = New-Case 'rp' @('packages/core/db/**')
    $null = Add-Commit $wt @{ $Fn = "-- demo2`n" }
    $null = Add-Evidence 'rp' 'code' $wt
    $sha = Save-Plan 'rp' 'Rechnen aendern.'
    $null = Save-SprintApproval $sandbox $S 'rp' $sha.Substring(0, 12)
    Assert-Rejected (Test-Merge 'rp') 'beleg plan' 'kein Beleg der Prüfung Plan' 'riskant_ohne_pruefung_plan'

    $wt = New-Case 'pe' @('packages/core/db/**')
    $null = Add-Commit $wt @{ $Fn = "-- demo2`n" }
    $null = Add-Evidence 'pe' 'code' $wt
    $v1 = Save-Plan 'pe' 'Fassung eins.'
    $null = Add-PlanEvidence 'pe' $v1 3
    $v2 = Save-Plan 'pe' 'Fassung zwei.'
    $pb = Add-PlanEvidence 'pe' $v2 1
    $v3 = Save-Plan 'pe' 'Fassung drei, Funde eingearbeitet.'
    $r = Invoke-Cli 'sprint_approval' @('-Sprint', $S, '-Paket', 'pe', '-Plan', $v3.Substring(0, 12), '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'riskant: rechnen') 'cli_freigabe'
    $rows = @(Get-Entry 'Freigabe' 'pe' $v3 (Get-EvidenceFile 'pe' "freigabe-$($v3.Substring(0, 12))"))
    Assert-That ($rows.Count -eq 1 -and $rows[0] -match 'riskant: rechnen') 'tagebuch_freigabe_zeile'
    Assert-That ($pb.runde -eq 2 -and $pb.offen -eq 1) 'pruefung_plan_runden'
    Assert-Ok (Test-Merge 'pe') 'pruefung_plan_eingearbeitet'
    Assert-Throws { Add-PlanEvidence 'pe' ('abcdef' * 10) } 'keine abgelegte Fassung' 'pruefung_plan_fremde_fassung'
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'pe', '-Pruefung', 'plan', '-Bericht', (New-Report $v3.Substring(0, 12)), '-MainRoot', $sandbox)
    $rows = @(Get-Entry 'Beleg' 'pe' $v3 (Get-EvidenceFile 'pe' "plan-$($v3.Substring(0, 12))-3"))
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 1 -and $rows[0] -match 'plan Runde 3: Funde 0') 'tagebuch_beleg_plan_zeile'

    $wt = New-Case 'rf' @('packages/core/db/**')
    $null = Add-Commit $wt @{ $Fn = "-- demo2`n" }
    $null = Add-Evidence 'rf' 'code' $wt
    $sha = Save-Plan 'rf' 'Rechnen aendern.'
    $null = Add-PlanEvidence 'rf' $sha
    Assert-Rejected (Test-Merge 'rf') 'freigabe' 'Ja des Owners' 'riskant_ohne_freigabe'
    $null = Save-SprintApproval $sandbox $S 'rf' $sha.Substring(0, 12)
    Assert-Ok (Test-Merge 'rf') 'riskant_mit_freigabe'
    $rfFirst = $sha

    $v2 = Save-Plan 'rf' 'Rechnen aendern, zweite Fassung.'
    Assert-Rejected (Test-Merge 'rf') 'freigabe' $v2.Substring(0, 12) 'freigabe_alter_plan'
    $r = Invoke-Cli 'sprint_approval' @('-Sprint', $S, '-Paket', 'rf', '-Plan', $sha.Substring(0, 12), '-MainRoot', $sandbox)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'andere Fassung') 'freigabe_nur_fuer_neueste_fassung'

    $wt = New-Case 'kk' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'kk' 'code' $wt
    $r = Invoke-Cli 'sprint_way' @('-Sprint', $S, '-Paket', 'kk', '-Plan', (New-PlanFile 'Teurer Lauf.' 'etwa 2 Euro'), '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Ja des Owners nötig' -and $r.Out -match 'sprint_approval') 'plan_karte_bei_kosten'
    Assert-Rejected (Test-Merge 'kk') 'freigabe' 'Kosten oder Abweichung' 'freigabe_wegen_kosten'
    $r = Invoke-Cli 'sprint_way' @('-Sprint', $S, '-Paket', 'kk', '-Plan', (New-PlanFile 'Ohne Zeilen.' '' ''), '-MainRoot', $sandbox)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'Kosten:' -and $r.Out -match 'nichts abgelegt') 'plan_ohne_zeilen_abgelehnt'
    $r = Invoke-Cli 'sprint_way' @('-Sprint', $S, '-Paket', 'kk', '-Plan', (New-PlanFile 'Ohne Abweichung.' 'keine' ''), '-MainRoot', $sandbox)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'Abweichung:') 'plan_ohne_abweichung_abgelehnt'
    $r = Invoke-Cli 'sprint_way' @('-Sprint', $S, '-Paket', 'kk', '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Kleiner Weg') 'cli_weg_zeigen'

    # --- Sichtbares und Paritaet ---
    $wt = New-Case 'sf' @('docs/site/**')
    $null = Add-Commit $wt @{ $Page = "Seite 2`n" }
    $null = Add-Evidence 'sf' 'code' $wt
    $null = Save-Plan 'sf' 'Seite aendern.'
    Assert-Rejected (Test-Merge 'sf') 'beleg sicht' 'kein Beleg' 'sicht_fehlt'
    $null = Add-Evidence 'sf' 'sicht' $wt
    Assert-Ok (Test-Merge 'sf') 'sicht_ok'
    $null = Add-Commit $wt @{ $Page = "Seite 3`n" }
    $null = Add-Evidence 'sf' 'code' $wt
    Assert-Rejected (Test-Merge 'sf') 'beleg sicht' 'danach geändert: docs/site' 'sicht_danach_oberflaeche'

    $wt = New-Case 'sc' @('docs/site/**', 'scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $Page = "Seite 2`n" }
    $null = Add-Evidence 'sc' 'code' $wt; $null = Add-Evidence 'sc' 'sicht' $wt
    $null = Save-Plan 'sc' 'Seite und Werkzeug.'
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'sc' 'code' $wt
    Assert-Ok (Test-Merge 'sc') 'sicht_danach_nur_code'

    $wt = New-Case 'pw' @('packages/core/build/workflows/tools/*.ps1')
    $r = Invoke-Cli 'sprint_way' @('-Sprint', $S, '-Paket', 'pw', '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Normaler Weg' -and $r.Out -match 'Riskant: ja \([^)]*werkzeug') 'weg_beim_start_neues_werkzeug_ueber_muster'
    $null = Add-Commit $wt @{ $NewTool = "# neu`n" }
    $null = Add-Evidence 'pw' 'code' $wt
    $sha = Save-Plan 'pw' 'Neues Werkzeug.'
    $null = Add-PlanEvidence 'pw' $sha
    $null = Save-SprintApproval $sandbox $S 'pw' $sha.Substring(0, 12)
    $m = Test-Merge 'pw'
    Assert-Rejected $m 'beleg paritaet' 'kein Beleg' 'paritaet_neues_werkzeug'
    Assert-That (@($m.Results | Where-Object { -not $_.Ok }).Count -eq 1 -and @($m.Way.RiskyKinds) -contains 'werkzeug') 'paritaet_einziger_fund'

    # --- Wissen ---
    $wt = New-Case 'wn' @($Guide)
    $null = Add-Commit $wt @{ $Guide = "Ein Leitfaden.`nZweite Zeile.`nVor dem Mergen fragt die Session den Owner.`n" }
    $null = Add-Evidence 'wn' 'code' $wt
    Assert-Rejected (Test-Merge 'wn') 'wissen' 'leitfaden\.md:3' 'wissen_neuer_satz'

    # --- Beleg-Form ---
    $wt = New-Case 'bs' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'bs' -Check 'code' -ReportFile (New-Report $rootCommit) -RepoDir $wt } 'nicht der Kopf' 'beleg_stand_falsch'
    Write-Into $wt @{ $TB = "# ungespeichert`n" }
    Assert-Throws { Add-Evidence 'bs' 'code' $wt } 'nicht sauber' 'beleg_baum_schmutzig'
    Invoke-SandboxGit @('checkout', '--', $TB) -Dir $wt
    $bad = Join-Path $root 'ohne.md'; [IO.File]::WriteAllText($bad, "Stand: $(Get-Head $wt)`nFunde: 1`n", $Utf8)
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'bs' -Check 'code' -ReportFile $bad -RepoDir $wt } 'Abgelehnt' 'beleg_zeile_fehlt'
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'bs' -Check 'code' -ReportFile (New-Report (Get-Head $wt) 1 2) -RepoDir $wt } 'groesser' 'beleg_mehr_abgelehnt_als_funde'
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'bs' -Check 'code' -ReportFile (New-Report (Get-Head $wt) 0 0 "Stand: $rootCommit`n") -RepoDir $wt } 'genau eine Zeile' 'beleg_stand_doppelt'
    Assert-That (-not @(Get-ChildItem (Join-Path $sandbox ".claude\sprint\belege\$S\bs") -Filter *.json -ErrorAction SilentlyContinue).Count) 'beleg_form_nichts_geschrieben'

    # --- Tagebuch: Beleg ohne Zeile, Nachtragen, Fehlerfall (die Belege ueber die Bibliothek oben haben keine Zeile) ---
    $r = Invoke-Cli 'journal_check' @('-MainRoot', $sandbox)
    Assert-That ($r.Code -ne 0 -and $r.Out -match "beleg-ohne-zeile \S*belege/$S/rf/freigabe-" -and $r.Out -match "beleg-ohne-zeile \S*belege/$S/ke/code-" -and $r.Out -notmatch "belege/$S/ok1/") 'tagebuch_beleg_ohne_zeile'
    $r = Invoke-Cli 'journal_add' @('-Nachtragen', '-MainRoot', $sandbox)
    $rows = @(Get-Entry 'Freigabe' 'rf' $rfFirst (Get-EvidenceFile 'rf' "freigabe-$($rfFirst.Substring(0, 12))"))
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 1 -and $rows[0] -match '\| nachgetragen') 'tagebuch_nachtragen_freigabe'
    Assert-That (@(Get-DiaryRows | Where-Object { $_ -cmatch "\| Beleg \| $S-ke .*\| nachgetragen" }).Count -ge 2) 'tagebuch_nachtragen_beleg'
    $r = Invoke-Cli 'journal_check' @('-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0) 'tagebuch_nach_nachtragen_sauber'
    if ($r.Code) { Write-Host "         $($r.Out)" }
    $count = @(Get-DiaryRows).Count
    $r = Invoke-Cli 'journal_add' @('-Nachtragen', '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0 -and @(Get-DiaryRows).Count -eq $count) 'tagebuch_nachtragen_nur_fehlendes'

    $orig = [IO.File]::ReadAllText($okJson, $Utf8)
    [IO.File]::WriteAllText($okJson, $orig.Replace('"funde": 0', '"funde": 1'), $Utf8)
    $r = Invoke-Cli 'journal_check' @('-MainRoot', $sandbox)
    Assert-That ($r.Code -ne 0 -and $r.Out -match "beleg-ohne-zeile \S*belege/$S/ok1/code-") 'tagebuch_beleg_geaendert'
    [IO.File]::WriteAllText($okJson, $orig, $Utf8)

    # Ein Ordner am Ort des Tagebuchs: Schreiben scheitert auf jedem Betriebssystem.
    $wt = New-Case 'tf' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    if ([IO.File]::Exists($diary)) { Move-Item -LiteralPath $diary -Destination "$diary.keep" }
    $null = New-Item -ItemType Directory -Force $diary
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'tf', '-Pruefung', 'code', '-Bericht', (New-Report (Get-Head $wt)), '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 2 -and $r.Out -match 'Beleg code' -and $r.Out -match 'Tagebuch-Zeile fehlt' -and $r.Out -match 'journal_add\.ps1 -Nachtragen' -and [IO.File]::Exists((Get-EvidenceFile 'tf' "code-$(Get-Head $wt)"))) 'tagebuch_nicht_schreibbar_beleg_bleibt'
    $r = Invoke-Cli 'sprint_approval' @('-Sprint', $S, '-Paket', 'rf', '-Plan', $v2.Substring(0, 12), '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 2 -and $r.Out -match 'Tagebuch-Zeile fehlt' -and [IO.File]::Exists((Get-EvidenceFile 'rf' "freigabe-$($v2.Substring(0, 12))"))) 'tagebuch_nicht_schreibbar_freigabe_bleibt'
    Remove-Item -LiteralPath $diary -Recurse -Force
    if ([IO.File]::Exists("$diary.keep")) { Move-Item -LiteralPath "$diary.keep" -Destination $diary }
    $null = Invoke-Cli 'journal_add' @('-Nachtragen', '-MainRoot', $sandbox)
    $r = Invoke-Cli 'journal_check' @('-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0 -and @(Get-DiaryRows).Count -eq $count + 2) 'tagebuch_fehlerfall_nachgetragen'

    # --- Zweig im Register ---
    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket 'zr' -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files @('scripts/dev/tool_*.ps1') -ProcessFile $proc
    $slot = Add-SprintSlot -MainRoot $sandbox -SessionId $Lead -Paket 'zr' -ProcessFile $proc -InUse @()
    $wt = Join-Path $root 'wt-zr'
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'feat/zr', $wt, $slot.Entry.start.commit)
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'zr' -State 'laeuft' -Id 'local_dddd0004' -Branch 'feat/zr'
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'zr' -State 'fertig'
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'zr' 'code' $wt
    $m = Test-SprintMerge $sandbox $S 'zr' 'feat/zr'
    Assert-Ok $m 'zweig_wie_im_register'
    Assert-That (@($m.Results | Where-Object { $_.Punkt -eq 'zweig' -and $_.Ok }).Count -eq 1) 'zweig_wie_im_register_punkt'
    Invoke-SandboxGit @('branch', 'feat/zr-anders', 'feat/zr')
    Assert-Rejected (Test-SprintMerge $sandbox $S 'zr' 'feat/zr-anders') 'zweig' 'geprüft würde feat/zr-anders, im Register steht feat/zr' 'zweig_anders_als_im_register'
    Assert-That (-not @((Test-Merge 'zb').Results | Where-Object { $_.Punkt -eq 'zweig' }).Count) 'ohne_register_zweig_kein_punkt'
    Assert-Rejected (Test-SprintMerge $sandbox $S 'zb' 'feat/zr') 'zweig' 'feat/zr steht im Register bei Paket zr' 'ohne_register_zweig_fremder_zweig_abgelehnt'

    # --- git-Fehler nennt die Ursache (stderr), nicht nur den Exit ---
    $noRepo = Join-Path $root 'kein-repo'
    New-Item -ItemType Directory -Force $noRepo | Out-Null
    $msg = try { $null = Invoke-SprintGit $noRepo @('rev-parse', 'HEAD'); '' } catch { $_.Exception.Message }
    Assert-That ($msg -match 'fehlgeschlagen \(Exit 128\): \S') 'git_fehler_nennt_ursache'
    Assert-That (@(Invoke-SprintGit $sandbox @('rev-parse', 'HEAD')) -join '' -match '^[0-9a-f]{40}$') 'git_ausgabe_ohne_stderr'

    # --- Zweig beim Schritt laeuft ---
    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket 'lz' -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files @('scripts/dev/tool_*.ps1') -ProcessFile $proc
    $null = Add-SprintSlot -MainRoot $sandbox -SessionId $Lead -Paket 'lz' -ProcessFile $proc -InUse @()
    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket 'lo' -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files @('scripts/dev/tool_*.ps1') -ProcessFile $proc
    $null = Add-SprintSlot -MainRoot $sandbox -SessionId $Lead -Paket 'lo' -ProcessFile $proc -InUse @()
    Invoke-SandboxGit @('branch', 'feat/lo')
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'lo' -State 'laeuft' -Id 'local_dddd0006' -Branch 'feat/lo'
    Assert-Throws { Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'lz' -State 'laeuft' -Id 'local_dddd0005' -Branch 'feat/lo' } 'schon bei Paket lo' 'laeuft_zweig_eines_offenen_pakets'
    Assert-Throws { Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'lz' -State 'laeuft' -Id 'local_dddd0004' -Branch 'feat/zr' } 'schon bei Paket zr' 'laeuft_zweig_eines_fertigen_pakets_abgelehnt'
    foreach ($p in 'lz', 'lo') { $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket $p -State 'fertig' }

    # --- Abzweig verschieben, nur vor dem ersten Beleg ---
    $slotArgs = @('-SessionId', $Lead, '-MainRoot', $sandbox)
    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket 'mv' -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files @('scripts/dev/tool_*.ps1') -ProcessFile $proc
    $slot = Add-SprintSlot -MainRoot $sandbox -SessionId $Lead -Paket 'mv' -ProcessFile $proc -InUse @()
    $oldStart = $slot.Entry.start.commit; $oldBranch = "$($slot.Entry.start.branch)"
    $wtMv = Join-Path $root 'wt-mv'
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'feat/mv', $wtMv, $oldStart)
    $bMv = Join-Path $sandbox ".claude\plans\$S\brief-mv.md"
    $newBase = Add-Commit $sandbox @{ $TB = "# b, anderes Paket eingespielt`n" }
    $regFile = Join-Path $sandbox ".claude\sprint\$S.json"
    $briefBefore = [IO.File]::ReadAllBytes($bMv); $regBefore = [IO.File]::ReadAllText($regFile, $Utf8)
    $r = Invoke-Cli 'sprint_slot' (@('-MoveBase', '-Paket', 'mv', '-Commit', $rootCommit) + $slotArgs)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'Nachfahre' -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($bMv)) -eq [Convert]::ToBase64String($briefBefore) -and [IO.File]::ReadAllText($regFile, $Utf8) -eq $regBefore) 'abzweig_kein_nachfahre_nichts_geschrieben'
    $r = Invoke-Cli 'sprint_slot' (@('-MoveBase', '-Paket', 'mv', '-Commit', (Get-Head $wt)) + $slotArgs)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'integ/s7|main' -and [IO.File]::ReadAllText($regFile, $Utf8) -eq $regBefore) 'abzweig_nicht_im_sammel_zweig'
    # Abgelegter Plan und Plan-Beleg haengen an der Fassung, nicht am Abzweig: Sie sperren das Verschieben nicht.
    $null = Add-PlanEvidence 'mv' (Save-Plan 'mv' 'Schritt 1 (erfunden).')
    # Belegt ohne Sammel-Zweig (Abzweig main), verschoben auf einen Stand des inzwischen angelegten Sammel-Zweigs.
    Invoke-SandboxGit @('branch', "integ/$S", $newBase)
    $r = Invoke-Cli 'sprint_slot' (@('-MoveBase', '-Paket', 'mv', '-Commit', $newBase) + $slotArgs)
    $baseNow = (Get-SprintBase $sandbox $S).Branch
    Invoke-SandboxGit @('branch', '-D', "integ/$S")
    $eMv = @((Read-SprintRegister $sandbox $S).pakete | Where-Object paket -EQ 'mv')[0]
    $dMv = Read-SprintBrief $bMv
    Assert-That ($r.Code -eq 0 -and $r.Out -match "git merge --ff-only $newBase" -and $dMv.start.commit -eq $newBase -and $eMv.start.commit -eq $newBase -and (Test-SprintBriefUnchanged -MainRoot $sandbox -Sprint $S -Paket 'mv')) 'abzweig_verschoben_brief_und_register'
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }
    Assert-That ($baseNow -ceq "integ/$S" -and $oldBranch -ceq 'main' -and $dMv.start.branch -ceq $baseNow -and $eMv.start.branch -ceq $baseNow) 'abzweig_verschoben_zweig_name'
    Invoke-SandboxGit @('merge', '-q', '--ff-only', $newBase) -Dir $wtMv
    $null = Add-Commit $wtMv @{ $TA = "# a, nach dem neuen Abzweig`n" }
    $null = Add-Evidence 'mv' 'code' $wtMv
    Assert-Ok (Test-Merge 'mv') 'abzweig_verschoben_einspiel_pruefung_gruen'
    $null = Add-Commit $wtMv @{ $TA = "# a, zweite Runde`n" }
    $null = Add-Evidence 'mv' 'code' $wtMv 1
    $later = Add-Commit $sandbox @{ $TB = "# b, noch ein Paket`n" }
    $briefBefore = [IO.File]::ReadAllBytes($bMv); $regBefore = [IO.File]::ReadAllText($regFile, $Utf8)
    $r = Invoke-Cli 'sprint_slot' (@('-MoveBase', '-Paket', 'mv', '-Commit', $later) + $slotArgs)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'ersten Beleg' -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($bMv)) -eq [Convert]::ToBase64String($briefBefore) -and [IO.File]::ReadAllText($regFile, $Utf8) -eq $regBefore) 'abzweig_nach_beleg_abgelehnt'
    Assert-Rejected (Test-Merge 'mv') 'beleg code' 'offen|Fund' 'abzweig_offener_fund_bleibt'

    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket 'mh' -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files @('scripts/dev/tool_*.ps1') -ProcessFile $proc
    $null = Add-SprintSlot -MainRoot $sandbox -SessionId $Lead -Paket 'mh' -ProcessFile $proc -InUse @()
    $bMh = Join-Path $sandbox ".claude\plans\$S\brief-mh.md"
    $dMh = Read-SprintBrief $bMh; $dMh.aufgabe = 'Aufgabe Z, von Hand.'; Write-SprintBrief $bMh $dMh
    $mhBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($bMh)); $regBefore = [IO.File]::ReadAllText($regFile, $Utf8)
    $r = Invoke-Cli 'sprint_slot' (@('-MoveBase', '-Paket', 'mh', '-Commit', $later) + $slotArgs)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'Fingerabdruck' -and [Convert]::ToBase64String([IO.File]::ReadAllBytes($bMh)) -eq $mhBytes -and [IO.File]::ReadAllText($regFile, $Utf8) -eq $regBefore) 'abzweig_brief_von_hand_abgelehnt'
    foreach ($p in 'mh', 'mv') { $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket $p -State 'fertig' }
    Remove-Item -LiteralPath (Get-SprintEvidenceDir $sandbox $S 'mv') -Recurse -Force
    $r = Invoke-Cli 'sprint_slot' (@('-MoveBase', '-Paket', 'mv', '-Commit', $later) + $slotArgs)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'fertig') 'abzweig_fertiges_paket_abgelehnt'

    # --- Aufruf-Ort und Bericht ---
    # Kopie des Skripts in eigenem Wegwerf-Repo mit Arbeitsordner: Das echte liegt bei GitHub im Haupt-Ordner des Klons.
    $pair = New-ScriptCheckoutPair (Join-Path $root 'ort') @('scripts/dev/sprint_merge_check.ps1')
    $where = @('-Sprint', $S, '-Paket', 'ok1', '-Zweig', 'feat/ok1')
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $pair.Worktree 'scripts\dev\sprint_merge_check.ps1') @where 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 1 -and $out -match 'Nur aus dem Haupt-Checkout \(.+main\) starten, nicht aus einem Arbeitsordner \(.+wt\)' -and $out -notmatch 'OK\s+konfig') 'aus_arbeitsordner'
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $pair.Main 'scripts\dev\sprint_merge_check.ps1') @where 2>&1 | Out-String
    Assert-That ($out -notmatch 'Nur aus dem Haupt-Checkout' -and $out -match 'OK\s+konfig') 'aus_haupt_ordner_weiter'
    $open = Join-Path $root 'offen.md'; [IO.File]::WriteAllText($open, "Punkt OFFEN_Z.`n", $Utf8)
    $r = Invoke-Cli 'sprint_report' @('-Sprint', $S, '-Paket', 'bf', '-Offen', $open, '-MainRoot', $sandbox) (Join-Path $root 'wt-bf')
    $lines = @($r.Out -split "`r?`n")
    Assert-That ($r.Code -eq 0 -and $r.Out -match '## Vorschau, nicht die Prüfung der Leitung \(Code aus dem Arbeitsordner\)' -and $r.Out -match 'beleg code: würde abgelehnt') 'bericht_vorschau'
    Assert-That (-not @($lines | Where-Object { $_ -match '^(OK|ABGELEHNT)\b|Prüfung vor dem Einspielen:' }).Count) 'bericht_ohne_ergebnis_der_leitung'
    Assert-That ($r.Out -match 'aendert Regeln: nein' -and $r.Out -match 'M scripts/dev/tool_a\.ps1' -and $r.Out -match 'OFFEN_Z') 'bericht_inhalt'
    $r = Invoke-Cli 'sprint_report' @('-Sprint', $S, '-Paket', 'zb', '-MainRoot', $sandbox) (Join-Path $root 'wt-zb')
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'aendert Regeln: ja \(scripts/lib/process\.ps1\)' -and $r.Out -match 'code [0-9a-f]{12}\.\.[0-9a-f]{12}: Funde 0') 'bericht_regeln_und_belege'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_evidence_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_evidence_test: gruen' -ForegroundColor Green }
exit $script:failed
