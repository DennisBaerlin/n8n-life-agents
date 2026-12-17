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
function New-Case([string]$P, [string[]]$Files, [string]$At, [switch]$NoPlan) {
    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket $P -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files $Files -ProcessFile $proc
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
    Assert-Ok $m 'ok_ohne_art'
    Assert-That (-not $m.Way.Normal -and ($m.Way.Checks -join ',') -eq 'code,plan' -and $m.Way.PlanForm -ceq 'short') 'ok_ohne_art_code_und_plan_kurz'
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'ok1', '-Zweig', 'feat/ok1', '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Prüfung vor dem Einspielen: OK') 'cli_einspiel_ok'
    Assert-That ($r.Out -match '(?m)^OK         konfig\r?$') 'cli_einspiel_konfig_sauber'
    # -Record: Beleg nur bei OK und nur mit dem Schalter; R13 liest ihn ueber dieselbe Datei (scripts/lib/merge_record.ps1).
    . (Join-Path $PSScriptRoot '..\lib\merge_record.ps1')
    $okFull = "$(& git -C $sandbox rev-parse feat/ok1)".Trim()
    $rec = Get-MergeRecordPath $sandbox $S 'ok1' $okFull
    Assert-That (-not (Test-Path -LiteralPath $rec)) 'cli_einspiel_ohne_record_kein_beleg'
    # Das eine Ziel ist main; der Beleg nennt dazu den Kopf von main, gegen den geprueft wurde.
    $mainNow = Get-Head $sandbox
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'ok1', '-Zweig', 'feat/ok1', '-MainRoot', $sandbox, '-Record')
    Assert-That ($r.Code -eq 0 -and $r.Out -match '(?m)^OK         main\r?$' -and $r.Out -match 'Beleg geschrieben: ' -and (Test-MergeRecord $sandbox $okFull 'main')) 'cli_einspiel_record_schreibt_beleg_ziel_main'
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }
    Assert-That (-not (Test-MergeRecord $sandbox $okFull 'master')) 'cli_einspiel_record_nur_fuer_main'
    $recText = [System.IO.File]::ReadAllText($rec) | ConvertFrom-Json -DateKind String
    Assert-That ($recText.zweig -eq 'feat/ok1' -and $recText.paket -eq 'ok1' -and $recText.head -eq $okFull -and $recText.target -eq 'main' -and $recText.main -eq $mainNow) 'cli_einspiel_record_inhalt'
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
    Assert-That (($m.Way.Checks -join ',') -eq 'code,plan') 'recherche_nicht_in_den_pruefungen_des_wegs'

    $wt = New-Case 'bf' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    Assert-Rejected (Test-Merge 'bf') 'beleg code' 'kein Beleg' 'beleg_fehlt'
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'bf', '-Zweig', 'feat/bf', '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT  beleg code' -and $r.Out -match 'Prüfung vor dem Einspielen: ABGELEHNT') 'cli_einspiel_abgelehnt'
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'bf', '-Zweig', 'feat/bf', '-MainRoot', $sandbox, '-Record')
    $bfFull = "$(& git -C $sandbox rev-parse feat/bf)".Trim()
    Assert-That ($r.Code -eq 1 -and -not (Test-MergeRecord $sandbox $bfFull 'main')) 'cli_einspiel_abgelehnt_mit_record_kein_beleg'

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
    $wt = New-Case 'np' @('packages/core/db/**') -NoPlan
    $null = Add-Commit $wt @{ $Fn = "-- demo2`n" }
    $null = Add-Evidence 'np' 'code' $wt
    $m = Test-Merge 'np'
    Assert-Rejected $m 'plan' 'kein abgelegter Plan' 'normal_ohne_plan'
    Assert-That ($m.Way.Risky -and @($m.Way.RiskyKinds) -contains 'rechnen' -and @($m.Way.Checks) -contains 'plan') 'normal_rechnen_riskant'

    $wt = New-Case 'rp' @('packages/core/db/**') -NoPlan
    $null = Add-Commit $wt @{ $Fn = "-- demo2`n" }
    $null = Add-Evidence 'rp' 'code' $wt
    $sha = Save-Plan 'rp' 'Rechnen aendern.'
    $null = Save-SprintApproval $sandbox $S 'rp' $sha.Substring(0, 12)
    Assert-Rejected (Test-Merge 'rp') 'beleg plan' 'kein Beleg der Prüfung Plan' 'riskant_ohne_pruefung_plan'

    $wt = New-Case 'pe' @('packages/core/db/**') -NoPlan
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

    $wt = New-Case 'rf' @('packages/core/db/**') -NoPlan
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
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Prüfung Plan: kurz' -and $r.Out -match 'Abgelegter Plan' -and $r.Out -notmatch 'Kleiner Weg') 'cli_weg_zeigen'
    $r = Invoke-Cli 'sprint_way' @('-Sprint', $S, '-Paket', 'kk', '-Plan', (New-PlanFile 'Ohne Vorhandenes.' 'keine' 'keine' -NoExisting), '-MainRoot', $sandbox)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'Vorhandenes:' -and $r.Out -match 'Fällt zuerst weg:' -and $r.Out -match 'nichts abgelegt') 'plan_ohne_vorhandenes_abgelehnt'
    $r = Invoke-Cli 'sprint_way' @('-Sprint', $S, '-Paket', 'kk', '-Plan', (New-PlanFile 'Mit allen Zeilen.'), '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Plan abgelegt' -and $r.Out -match 'Ja des Owners: nicht nötig') 'plan_mit_vorhandenes_abgelegt_ohne_ja'
    Assert-That (-not @((Test-Merge 'kk').Results | Where-Object { $_.Punkt -eq 'freigabe' }).Count) 'plan_mit_vorhandenes_kein_punkt_freigabe'

    # Paket ohne Art: Die Punkte plan und beleg plan verlangen Plan und Beleg der Pruefung Plan.
    $wt = New-Case 'pk' @('scripts/dev/tool_*.ps1') -NoPlan
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'pk' 'code' $wt
    $m = Test-Merge 'pk'
    Assert-Rejected $m 'plan' 'kein abgelegter Plan' 'ohne_art_ohne_plan_rot'
    Assert-Rejected $m 'beleg plan' 'kein Beleg der Prüfung Plan' 'ohne_art_ohne_plan_beleg_rot'
    $pkSha = Save-Plan 'pk' 'Kleiner Plan.'
    Assert-Rejected (Test-Merge 'pk') 'beleg plan' 'kein Beleg der Prüfung Plan' 'ohne_art_plan_ohne_beleg_rot'
    foreach ($i in 1..3) { $null = Add-PlanEvidence 'pk' $pkSha }
    Assert-Ok (Test-Merge 'pk') 'ohne_art_plan_und_beleg_gruen'
    $r = Invoke-Cli 'sprint_report' @('-Sprint', $S, '-Paket', 'pk', '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'plan Runde 3' -and $r.Out -notmatch 'mehr als zwei') 'bericht_drei_runden_ohne_grenze'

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

    $wt = New-Case 'pw' @('packages/core/build/workflows/tools/*.ps1') -NoPlan
    $r = Invoke-Cli 'sprint_way' @('-Sprint', $S, '-Paket', 'pw', '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Prüfung Plan: voll' -and $r.Out -match 'Riskant: ja \([^)]*werkzeug') 'weg_beim_start_neues_werkzeug_ueber_muster'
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
    $wt = New-Case 'bs' @('scripts/dev/tool_*.ps1') -NoPlan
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
    Assert-That ($r.Code -ne 0 -and $r.Out -match "beleg-ohne-zeile \S*belege/$S/rf/freigabe-" -and $r.Out -match "beleg-ohne-zeile \S*belege/$S/ke/code-" -and $r.Out -notmatch "belege/$S/ok1/code-") 'tagebuch_beleg_ohne_zeile'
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
    Assert-That ($r.Code -eq 0 -and @(Get-DiaryRows).Count -eq $count + 3) 'tagebuch_fehlerfall_nachgetragen'

    # --- Zweig im Register ---
    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket 'zr' -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files @('scripts/dev/tool_*.ps1') -ProcessFile $proc
    $slot = Add-SprintSlot -MainRoot $sandbox -SessionId $Lead -Paket 'zr' -ProcessFile $proc -InUse @()
    $wt = Join-Path $root 'wt-zr'
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'feat/zr', $wt, $slot.Entry.start.commit)
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'zr' -State 'laeuft' -Id 'local_dddd0004' -Branch 'feat/zr'
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'zr' -State 'fertig'
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'zr' 'code' $wt
    $null = Add-PlanEvidence 'zr' (Save-Plan 'zr' 'Kleiner Plan.')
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

    # --- main zieht weiter: Punkt main, Dateien und Belege ab merge-base(Kopf, main) ---
    # (a)/(c) main bringt nur fremde Dateien (Zone, Wissens-Satz, eine Code-Datei): nach dem Hereinholen bleiben dateien, zone, wissen
    # und der Code-Beleg gruen, der Weg bleibt klein. Vorher ist nur der Punkt main rot.
    $wt = New-Case 'mn' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a, Paket mn`n" }
    $null = Add-Evidence 'mn' 'code' $wt
    Assert-Ok (Test-Merge 'mn') 'main_unbewegt_gruen'
    $mainMoved = Add-Commit $sandbox @{ 'scripts/lib/process.ps1' = "# zone, ueber main`n"; $Guide = "Ein Leitfaden.`nZweite Zeile.`nVor dem Mergen fragt die Session den Owner.`n"; $TB = "# b, ueber main`n" }
    $m = Test-Merge 'mn'
    Assert-Rejected $m 'main' "enthält den Kopf von main \($($mainMoved.Substring(0, 12)), refs/heads/main\) nicht; .*git merge origin/main" 'main_rot_ohne_hereinholen'
    Assert-That (@($m.Results | Where-Object { -not $_.Ok }).Count -eq 1) 'main_rot_nur_punkt_main'
    if (@($m.Results | Where-Object { -not $_.Ok }).Count -ne 1) { Write-Host "         $(Format-Fails $m)" }
    Invoke-SandboxGit @('merge', '-q', '--no-edit', 'main') -Dir $wt
    $m = Test-Merge 'mn'
    Assert-Ok $m 'main_hereingeholt_fremde_dateien_gruen'
    Assert-That ($m.MainHead -eq $mainMoved -and -not $m.Way.Normal -and (@($m.Changed | ForEach-Object Path) -join ',') -eq $TA) 'main_hereingeholt_nur_eigene_dateien'
    # (b) Eine Datei, die main und die Anfrage aendern, braucht nach dem Hereinholen einen neuen Beleg.
    $TC = 'scripts/dev/tool_c.ps1'  # lint-ignore: erfundener Pfad
    $null = Add-Commit $sandbox @{ $TC = "z1`nz2`nz3`nz4`nz5`n" }
    $wt = New-Case 'mb' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TC = "z1 Paket`nz2`nz3`nz4`nz5`n" }
    $null = Add-Evidence 'mb' 'code' $wt
    $null = Add-Commit $sandbox @{ $TC = "z1`nz2`nz3`nz4`nz5 main`n" }
    Invoke-SandboxGit @('merge', '-q', '--no-edit', 'main') -Dir $wt
    $m = Test-Merge 'mb'
    Assert-Rejected $m 'beleg code' 'danach geändert: scripts/dev/tool_c\.ps1' 'main_gemeinsame_datei_braucht_neuen_beleg'
    Assert-That (-not (Get-Fail $m 'main') -and -not (Get-Fail $m 'dateien')) 'main_gemeinsame_datei_sonst_gruen'
    $null = Add-Evidence 'mb' 'code' $wt
    Assert-Ok (Test-Merge 'mb') 'main_gemeinsame_datei_neuer_beleg_gruen'

    # --- Auf der Liste: die Leitung schliesst Funde ausserhalb der Brief-Dateien (Get-SprintListed, Save-SprintDeferral) ---
    function New-FindingReport([string]$Stand, [string[]]$Lines, [int]$Funde, [int]$Abg = 0, [int]$Erledigt = -1, [int]$Vor = -1) {
        $f = Join-Path $root ('rep-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.md')
        [IO.File]::WriteAllText($f, "Stand: $Stand`nFunde: $Funde`nAbgelehnt: $Abg`n$(if ($Erledigt -ge 0) { "Erledigt: $Erledigt`n" })$(if ($Vor -ge 0) { "Abgelehnt aus Vorrunde: $Vor`n" })Meldungen:`n$($Lines -join "`n")`n", $Utf8)
        return $f
    }
    function Invoke-Defer([string]$P, [string]$Ref, [string]$Reason = 'Betrifft nur die Doku, nicht das Fertig-wenn.', [string]$Entry = 'Satz veraltet erfunden', [string]$Session = $Lead) {
        return (Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', $P, '-Defer', $Ref, '-Reason', $Reason, '-Entry', $Entry, '-MainRoot', $sandbox, '-SessionId', $Session))
    }
    $backlog = Join-Path $sandbox '.local\BACKLOG.md'
    New-Item -ItemType Directory -Force (Split-Path $backlog) | Out-Null
    $bl1 = '- [Fund] 2030-01-10 | paket-s7-li | Leitfaden Satz veraltet erfunden'
    [IO.File]::WriteAllText($backlog, "$bl1`n- [Fund] 2030-01-11 | paket-s7-li | Leitfaden zweiter erfundener Eintrag`n", $Utf8)
    $wt = New-Case 'li' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a li`n" }
    $liHead = Get-Head $wt; $li12 = $liHead.Substring(0, 12)
    $first = @(
        "- code-check · $($Guide):2 · Satz veraltet · Satz kürzen"
        "- code-check · $($TA):1 · Fehler im Paket · beheben"
        '- code-check · ohne Ort · etwas · nichts'
        "- code-check · $($Guide):1 und $($TB):1 · gemischt · teilen"
        "- code-check · $($Guide):1 · zweiter Doku-Fund · kürzen"
        "- code-check · $($Guide):2 · schon begründet · nichts -> begründet: erfunden"
    )
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'li' -Check 'code' -ReportFile (New-FindingReport $liHead $first 6 1) -RepoDir $wt
    $r = Invoke-Defer 'li' "$li12/1" -Session 'local_bbbb0002'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'nicht als Sprint-Leitung angemeldet') 'liste_bauende_session_abgelehnt'
    $r = Invoke-Defer 'li' "$li12/1" -Reason ' '
    Assert-That ($r.Code -eq 1 -and $r.Out -match '-Reason: ein Satz') 'liste_ohne_grund_abgelehnt'
    Assert-Throws { Save-SprintDeferral -MainRoot $sandbox -Sprint $S -Paket 'li' -Ref "$li12/1" -Reason "zwei`nZeilen" -Entry 'Satz veraltet erfunden' -SessionId $Lead } '-Reason: ein Satz' 'liste_grund_mehrzeilig_abgelehnt'
    Assert-Throws { Save-SprintDeferral -MainRoot $sandbox -Sprint $S -Paket 'li' -Ref "$li12/1" -Reason ('x' * 301) -Entry 'Satz veraltet erfunden' -SessionId $Lead } '-Reason: ein Satz' 'liste_grund_zu_lang_abgelehnt'
    $r = Invoke-Defer 'li' "$li12/1" -Entry ' '
    Assert-That ($r.Code -eq 1 -and $r.Out -match '-Entry fehlt') 'liste_ohne_eintrag_abgelehnt'
    $r = Invoke-Defer 'li' "$li12/1" -Entry 'gibt es nicht im Backlog'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'trifft 0 Backlog-Einträge') 'liste_eintrag_trifft_nichts'
    $r = Invoke-Defer 'li' "$li12/1" -Entry 'Leitfaden'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'trifft 2 Backlog-Einträge') 'liste_eintrag_trifft_zwei'
    $r = Invoke-Defer 'li' "$li12/2"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Datei des Briefs \(scripts/dev/tool_a\.ps1\)') 'liste_brief_datei_abgelehnt'
    $r = Invoke-Defer 'li' "$li12/3"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'keine Datei:Zeile') 'liste_ohne_ort_abgelehnt'
    $r = Invoke-Defer 'li' "$li12/4"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Datei des Briefs \(scripts/dev/tool_b\.ps1\)') 'liste_fremde_und_brief_datei_abgelehnt'
    $r = Invoke-Defer 'li' "$li12/6"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'schon eine Endung') 'liste_meldung_mit_pfeil_abgelehnt'
    $r = Invoke-Defer 'li' "$li12/7"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'keine Meldung 7') 'liste_meldung_fehlt'
    $r = Invoke-Defer 'li' 'ffffffffffff/1'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Kein Beleg code mit Stand ffffffffffff') 'liste_beleg_nicht_in_kette'
    $r = Invoke-Defer 'li' "$li12/1"
    $rec = Read-SprintJson (Get-EvidenceFile 'li' "deferred-$li12-1")
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Auf der Liste: Meldung 1' -and $rec.reason -ceq 'Betrifft nur die Doku, nicht das Fertig-wenn.' -and $rec.backlog_date -ceq '2030-01-10' -and (@($rec.places) -join ',') -ceq "$($Guide):2") 'liste_leitung_setzt_auf_die_liste'
    Assert-That (@(Get-DiaryRows | Where-Object { $_ -cmatch "^- .+ \| Deferred \| $S-li $li12 finding=1 beleg=[0-9a-f]{12} \| $([regex]::Escape($Guide)):2: Betrifft nur die Doku" }).Count -eq 1) 'liste_tagebuch_zeile_deferred'
    Assert-That ((Invoke-Cli 'journal_check' @('-MainRoot', $sandbox)).Out -notmatch 'deferred-') 'liste_tagebuch_zeile_zaehlt_als_beleg_zeile'
    # Abgeschnittener Aufruf (im selben Prozess, | Select-Object -First 1): Beleg und Listen-Eintrag haben trotzdem ihre Zeile.
    $wtAb = New-Case 'ab' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wtAb @{ $TA = "# a ab`n" }
    $abHead = Get-Head $wtAb; $ab12 = $abHead.Substring(0, 12)
    $rep = New-FindingReport $abHead @("- code-check · $($Guide):2 · Satz veraltet · Satz kürzen") 1
    $out = Invoke-Cut "-Sprint $S -Paket ab -Pruefung code -Bericht '$rep' -MainRoot '$sandbox'" $wtAb
    Assert-That ($out -match 'Beleg code' -and @(Get-Entry 'Beleg' 'ab' $abHead (Get-EvidenceFile 'ab' "code-$abHead")).Count -eq 1) 'abgeschnitten_beleg_mit_tagebuch_zeile'
    $out = Invoke-Cut "-Sprint $S -Paket ab -Defer $ab12/1 -Reason 'Nur Doku.' -Entry 'Satz veraltet erfunden' -MainRoot '$sandbox' -SessionId $Lead" $wtAb
    Assert-That ($out -match 'Auf der Liste' -and @(Get-DiaryRows | Where-Object { $_ -cmatch "\| Deferred \| $S-ab $ab12 finding=1 " }).Count -eq 1) 'abgeschnitten_liste_mit_tagebuch_zeile'
    $r = Invoke-Defer 'li' "$li12/1"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'steht schon auf der Liste') 'liste_zweimal_abgelehnt'
    $m = Test-Merge 'li'
    Assert-Rejected $m 'beleg code' 'hat 4 offene Funde \(dazu auf der Liste: 1\)' 'liste_mindert_offene_funde'

    # Folge-Lauf der bauenden Session: Funde auf der Liste bleiben dort.
    $null = Add-Commit $wt @{ $TA = "# a li behoben`n" }
    $liHead2 = Get-Head $wt
    $fix = @($first[1..4] | ForEach-Object { "$_ -> behoben" })
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'li' -Check 'code' -ReportFile (New-FindingReport $liHead2 @("- code-check · $($Guide):3 · neu · nichts -> begründet: auf der Liste (erfunden)") 1 1) -RepoDir $wt } 'begründet: auf der Liste. gibt es bei code nicht' 'liste_begruendet_auf_der_liste_bei_code_abgelehnt'
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'li' -Check 'code' -ReportFile (New-FindingReport $liHead2 (@("$($first[0]) -> behoben") + $fix) 0 0 5) -RepoDir $wt } 'ohne die auf der Liste' 'liste_erledigt_ueber_offen_ohne_liste_abgelehnt'
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'li' -Check 'code' -ReportFile (New-FindingReport $liHead2 (@("$($first[0]) -> behoben") + $fix[0..2]) 0 0 4) -RepoDir $wt } 'Endung an einer Meldung, die auf der Liste steht' 'liste_behoben_an_gelisteter_meldung_abgelehnt'
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'li' -Check 'code' -ReportFile (New-FindingReport $liHead2 $fix 0 0 4) -RepoDir $wt
    $r = Invoke-Defer 'li' "$li12/5"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'im späteren Beleg [0-9a-f]{12} schon mit Endung') 'liste_spaeter_mit_endung_abgelehnt'
    $m = Test-Merge 'li'
    $cov = @($m.Results | Where-Object Punkt -EQ 'beleg code')[0]
    Assert-That ($cov.Ok -and $cov.Note -ceq 'auf der Liste: 1') 'liste_beleg_code_gruen_mit_zahl'
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'li', '-Zweig', 'feat/li', '-MainRoot', $sandbox)
    Assert-That ($r.Out -match 'OK\s+beleg code \(auf der Liste: 1\)') 'liste_zahl_in_der_pruefung'
    $text = Get-SprintRequestText (Get-SprintPackage $sandbox $S 'li') $m.Pk.Brief.start.commit $liHead2
    Assert-That ($text -match '^Auf der Liste: 1 ' -and $text.Contains("- $($Guide):2: Betrifft nur die Doku, nicht das Fertig-wenn. (Backlog-Eintrag vom 2030-01-10)") -and $text -notmatch 'paket-s7-li|Satz veraltet erfunden') 'liste_anfrage_text_ohne_backlog_text'
    $r = Invoke-Cli 'sprint_report' @('-Sprint', $S, '-Paket', 'li', '-MainRoot', $sandbox) $wt
    Assert-That ($r.Out -match 'auf der Liste: code [0-9a-f]{12} Meldung 1' -and $r.Out -match 'beleg code: würde durchgehen \(auf der Liste: 1\)') 'liste_im_bericht'
    # Backlog-Zeile geloescht: Der Fund ist wieder offen.
    [IO.File]::WriteAllText($backlog, "- [Fund] 2030-01-11 | paket-s7-li | Leitfaden zweiter erfundener Eintrag`n", $Utf8)
    $m = Test-Merge 'li'
    Assert-Rejected $m 'beleg code' 'hat 1 offene Funde' 'liste_backlog_zeile_geloescht_wieder_offen'
    Assert-That (@($m.Results | Where-Object Punkt -EQ 'beleg code')[0].Note -match 'auf der Liste: 0, 1 wieder offen \(Backlog-Zeile oder Meldung geändert oder in einem späteren Beleg mit Endung\)') 'liste_geloescht_genannt'

    # Mehr Eintraege als offene Funde; ein Pfeil im Zitat ist Text, die Meldung bleibt offen.
    [IO.File]::WriteAllText($backlog, "$bl1`n", $Utf8)
    $wt = New-Case 'lm' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a lm`n" }
    $lmHead = Get-Head $wt; $lm12 = $lmHead.Substring(0, 12)
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'lm' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $lmHead @(
            "- code-check · $($Guide):1 · Zitat ``a -> behoben`` bleibt Text · nichts"
            "- code-check · $($Guide):2 · zweiter · nichts") 1)
    # Ueber die Bibliothek: ohne Tagebuch-Zeile, die journal_check meldet und -Nachtragen schreibt.
    $null = Save-SprintDeferral -MainRoot $sandbox -Sprint $S -Paket 'lm' -Ref "$lm12/1" -Reason 'Betrifft nur die Doku.' -Entry 'Satz veraltet erfunden' -SessionId $Lead
    $lmPk = Get-SprintPackage $sandbox $S 'lm'
    Assert-That (@((Get-SprintListed $lmPk $lmPk.Brief.start.commit '').Live).Count -eq 1) 'liste_pfeil_im_zitat_bleibt_offen'
    Assert-That ((Invoke-Cli 'journal_check' @('-MainRoot', $sandbox)).Out -match "beleg-ohne-zeile \S*belege/$S/lm/deferred-$lm12-1\.json") 'liste_ohne_tagebuch_zeile_gemeldet'
    $null = Invoke-Cli 'journal_add' @('-Nachtragen', '-MainRoot', $sandbox)
    Assert-That (@(Get-DiaryRows | Where-Object { $_ -cmatch "\| Deferred \| $S-lm $lm12 finding=1 beleg=[0-9a-f]{12} \| nachgetragen" }).Count -eq 1 -and
        (Invoke-Cli 'journal_check' @('-MainRoot', $sandbox)).Out -notmatch 'deferred-') 'liste_tagebuch_zeile_nachgetragen'
    $r = Invoke-Defer 'lm' "$lm12/2"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Mehr Einträge als offene Funde') 'liste_mehr_eintraege_als_offen_abgelehnt'

    # Zweiter Lauf am selben Stand: keine Endung an der gelisteten Meldung; umsortiert ist der Eintrag nicht mehr gueltig.
    $lmLines = @("- code-check · $($Guide):1 · Zitat ``a -> behoben`` bleibt Text · nichts", "- code-check · $($Guide):2 · zweiter · nichts")
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'lm' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $lmHead @("$($lmLines[0]) -> begründet: erfunden", $lmLines[1]) 2 1) } 'Endung an einer Meldung, die auf der Liste steht' 'liste_gleicher_stand_endung_abgelehnt'
    Assert-That (@((Get-SprintListed $lmPk $lmPk.Brief.start.commit '').Live).Count -eq 1) 'liste_gleicher_stand_vorher_gueltig'
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'lm' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $lmHead @($lmLines[1], $lmLines[0]) 2)
    $l = Get-SprintListed $lmPk $lmPk.Brief.start.commit ''
    Assert-That ($l.Live.Count -eq 0 -and $l.Gone.Count -eq 1) 'liste_gleicher_stand_umsortiert_wieder_offen'

    # Pfad mit ./ oder ohne Zeile zaehlt als Datei des Briefs; geaenderte Backlog-Zeile: neu setzen geht.
    $wt = New-Case 'lp' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a lp`n" }
    $lpHead = Get-Head $wt; $lp12 = $lpHead.Substring(0, 12)
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'lp' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $lpHead @(
            "- code-check · ./$($TA):1 · Fehler im Paket · beheben"
            "- code-check · $($Guide):2 · betrifft auch $TB · teilen"
            "- code-check · $($Guide):3 · Doku · kürzen"
            "- code-check · tool_a.ps1:1 · nur der Dateiname · beheben"
            "- code-check · tool_b.ps1:1 · unberührt, nur über das Muster im Brief · beheben") 5)
    $r = Invoke-Defer 'lp' "$lp12/5"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Datei des Briefs \(tool_b\.ps1\)') 'liste_unberuehrte_brief_datei_nur_mit_namen_abgelehnt'
    $r = Invoke-Defer 'lp' "$lp12/4"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Datei des Briefs \(tool_a\.ps1\)') 'liste_brief_datei_nur_mit_namen_abgelehnt'
    $r = Invoke-Defer 'lp' "$lp12/1"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Datei des Briefs \(scripts/dev/tool_a\.ps1\)') 'liste_pfad_mit_punkt_ist_brief_datei'
    $r = Invoke-Defer 'lp' "$lp12/2"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Datei des Briefs \(scripts/dev/tool_b\.ps1\)') 'liste_brief_datei_ohne_zeile_abgelehnt'
    $r = Invoke-Defer 'lp' "$lp12/3"
    Assert-That ($r.Code -eq 0) 'liste_lp_gesetzt'
    [IO.File]::WriteAllText($backlog, "- [Fund, eilig] 2030-01-10 | paket-s7-li | Leitfaden Satz veraltet erfunden`n", $Utf8)
    $r = Invoke-Defer 'lp' "$lp12/3"
    $lpPk = Get-SprintPackage $sandbox $S 'lp'
    Assert-That ($r.Code -eq 0 -and @((Get-SprintListed $lpPk $lpPk.Brief.start.commit '').Live).Count -eq 1) 'liste_backlog_zeile_geaendert_neu_setzen'

    # Eine Endung in einem Beleg vor dem Stand des Eintrags zaehlt nicht gegen ihn (Save-SprintDeferral prueft nur spaetere).
    $wt = New-Case 'le' @('scripts/dev/tool_*.ps1')
    $leLine = "- code-check · $($Guide):4 · kehrt wieder · kürzen"
    $null = Add-Commit $wt @{ $TA = "# a le 1`n" }
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'le' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport (Get-Head $wt) @("$leLine -> begründet: erfunden") 1 1)
    $null = Add-Commit $wt @{ $TA = "# a le 2`n" }
    $le12 = (Get-Head $wt).Substring(0, 12)
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'le' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport (Get-Head $wt) @($leLine) 1)
    $r = Invoke-Defer 'le' "$le12/1"
    $lePk = Get-SprintPackage $sandbox $S 'le'
    Assert-That ($r.Code -eq 0 -and @((Get-SprintListed $lePk $lePk.Brief.start.commit '').Live).Count -eq 1) 'liste_endung_vor_dem_stand_zaehlt_nicht'

    # --- Ablehnen aus einer Vorrunde: je Meldung Stand/Nummer der Vorrunde und eigener Grund, eigene Zahl ---
    $wt = New-Case 'vr' @('scripts/dev/tool_*.ps1')
    $vrPlan12 = (Get-SprintFileSha256 (Get-SprintPlanPath $sandbox $S 'vr')).Substring(0, 12)
    $null = Add-Commit $wt @{ $TA = "# a vr 1`n" }
    $vr1 = Get-Head $wt; $vr112 = $vr1.Substring(0, 12)
    $vrL = @(1..4 | ForEach-Object { "- code-check · $($TA):$_ · Fund $_ · beheben" }) + @("- code-check · $($Guide):2 · Satz veraltet · Satz kürzen",
        "- code-check · $($TA):9 · Fund 6 · beheben -> begründet: im ersten Lauf geklärt", "- code-check · $($Guide):3 · Doku zwei · kürzen")
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vr' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $vr1 $vrL 7 1)
    $r = Invoke-Defer 'vr' "$vr112/5"
    Assert-That ($r.Code -eq 0) 'vorrunde_aufbau_fund_auf_der_liste'
    $null = Add-Commit $wt @{ $TA = "# a vr 2`n" }
    $vr2 = Get-Head $wt; $vr212 = $vr2.Substring(0, 12)
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'vr', '-Pruefung', 'code', '-Bericht', (New-FindingReport $vr2 @("$($vrL[0]) -> behoben", "$($vrL[1]) -> behoben") 0 0 2), '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'offen 4' -and $r.Out -match '1 Funde stehen auf der Liste' -and $r.Out -match '3 Funde ohne Entscheid \(diese Runde 0, aus Vorrunden 3\)') 'ohne_entscheid_meldung_zieht_die_liste_ab'
    Assert-Rejected (Test-Merge 'vr') 'beleg code' 'hat 3 offene Funde \(dazu auf der Liste: 1\)' 'vorrunde_vorher_offene_funde_ohne_entscheid_rot'
    $null = Add-Commit $wt @{ $TA = "# a vr 3`n" }
    $vr3 = Get-Head $wt
    function Get-VrLine([int]$I, [string]$Ref, [string]$Reason) { return "$($vrL[$I]) -> begründet aus Vorrunde ${Ref}: $Reason" }
    function Write-VrRound([string[]]$Lines, [int]$Vor, [int]$Erledigt = -1) { return (Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vr' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $vr3 $Lines 0 0 $Erledigt $Vor)) }
    $vrOk = @((Get-VrLine 2 "$vr112/3" 'Fund 3 ist Absicht, steht im Plan'), (Get-VrLine 3 "$vr112/4" 'Fund 4 betrifft nur den Test'), (Get-VrLine 6 "$vr112/7" 'Fund 7 liegt außerhalb des Auftrags'))
    $vrDone = @("$($vrL[0]) -> behoben", "$($vrL[1]) -> behoben")
    Assert-Throws { Write-VrRound $vrOk 0 } 'Abgelehnt aus Vorrunde: 0 im Kopf, aber 3' 'vorrunde_zeilen_ohne_zahl_im_kopf_rot'
    Assert-Throws { Write-VrRound $vrOk 4 } 'Abgelehnt aus Vorrunde: 4 im Kopf, aber 3' 'vorrunde_zahl_im_kopf_ohne_zeilen_rot'
    Assert-Throws { Write-VrRound @("$($vrL[2]) -> begründet aus Vorrunde $vr112/3:") 1 } 'im Kopf, aber 0' 'vorrunde_ohne_grund_rot'
    Assert-Throws { Write-VrRound @(Get-VrLine 2 "$vr112/3,4" 'ein gemeinsamer Grund') 1 } 'im Kopf, aber 0' 'vorrunde_sammel_grund_zwei_nummern_rot'
    Assert-Throws { Write-VrRound @(Get-VrLine 2 'ffffffffffff/3' 'Grund') 1 } 'kein Beleg dieser Kette' 'vorrunde_beleg_nicht_in_der_kette_rot'
    Assert-Throws { Write-VrRound @(Get-VrLine 2 "$vr112/9" 'Grund') 1 } 'keine Meldung 9' 'vorrunde_nummer_unbekannt_rot'
    Assert-Throws { Write-VrRound @(Get-VrLine 0 "$vr112/1" 'Grund') 1 } "im späteren Beleg $vr212 schon geschlossen" 'vorrunde_nummer_schon_behoben_rot'
    Assert-Throws { Write-VrRound @("- code-check · $($TA):9 · Fund 6 · beheben -> begründet aus Vorrunde $vr112/6: Grund") 1 } 'schon eine Endung' 'vorrunde_nummer_mit_endung_rot'
    Assert-Throws { Write-VrRound @(Get-VrLine 4 "$vr112/5" 'Grund') 1 } 'steht auf der Liste' 'vorrunde_nummer_auf_der_liste_rot'
    Assert-Throws { Write-VrRound @((Get-VrLine 2 "$vr112/3" 'Grund eins'), (Get-VrLine 2 "$vr112/3" 'Grund zwei')) 2 } 'zweimal' 'vorrunde_derselbe_verweis_zweimal_rot'
    Assert-Throws { Write-VrRound @("- code-check · $($TA):1 · ganz anderer Text · wirklich -> begründet aus Vorrunde $vr112/3: Grund") 1 } 'Text der Zeile gleicht nicht' 'vorrunde_text_passt_nicht_zur_nummer_rot'
    Assert-Throws { Write-VrRound @((Get-VrLine 2 "$vr112/3" 'Grund'), "$($vrL[2]) -> behoben") 1 1 } 'im selben Ergebnis-Text' 'vorrunde_behoben_und_verweis_zugleich_rot'
    Assert-Throws { Write-VrRound ($vrOk + $vrDone) 3 2 } 'zusammen groesser' 'vorrunde_mehr_als_offene_funde_rot'
    Assert-Throws { Write-VrRound ($vrOk + $vrDone[0]) 3 1 } 'zusammen groesser .* ohne die auf der Liste' 'vorrunde_mehr_als_offene_funde_ohne_die_auf_der_liste_rot'
    Assert-Throws { Write-VrRound ($vrOk + $vrDone) 3 1 } 'Erledigt: 1 im Kopf, aber 2' 'vorrunde_erledigt_zahl_gegen_behoben_zeilen_rot'
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vr' -Check 'plan' -ReportFile (New-FindingReport $vrPlan12 @('Keine Meldung.') 0 0 -1 1) } 'gibt es bei plan nicht' 'vorrunde_bei_plan_rot'
    Assert-That (-not (Test-Path -LiteralPath (Get-EvidenceFile 'vr' "code-$vr3"))) 'vorrunde_rot_schreibt_nichts'
    $b3 = try { Write-VrRound $vrOk 3 } catch { Write-Host "         $($_.Exception.Message)"; $null }
    Assert-That ($b3 -and $b3.rejected_prior -eq 3 -and $b3.abgelehnt -eq 0 -and $b3.funde -eq 0 -and $b3.erledigt -eq 0 -and $b3.offen_vorher -eq 4 -and $b3.offen -eq 1 -and (@($b3.prior_refs) -join ',') -ceq "$vr112/3,$vr112/4,$vr112/7") 'vorrunde_gruen_eigene_zahl_nicht_in_abgelehnt'
    $r = Invoke-Defer 'vr' "$vr112/7"
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'im späteren Beleg [0-9a-f]{12} schon mit Endung') 'vorrunde_danach_nicht_mehr_auf_die_liste'
    $m = Test-Merge 'vr'; Assert-Ok $m 'vorrunde_pruefung_vor_dem_einspielen_gruen_mit_liste'
    Assert-That (@($m.Results | Where-Object Punkt -EQ 'beleg code')[0].Note -ceq 'auf der Liste: 1') 'vorrunde_liste_und_vorrunde_zusammen'
    $text = Get-SprintRequestText (Get-SprintPackage $sandbox $S 'vr') $m.Pk.Brief.start.commit $vr3; Assert-That ($text -match '(?m)^Auf der Liste: 1 ' -and $text -match '(?m)^Abgelehnt aus Vorrunde: 3 ') 'vorrunde_zahl_im_text_der_anfrage'
    $r = Invoke-Cli 'sprint_report' @('-Sprint', $S, '-Paket', 'vr', '-MainRoot', $sandbox) $wt
    Assert-That ($r.Out -match 'code [0-9a-f]{12}\.\.[0-9a-f]{12}: Funde 0, abgelehnt 0, erledigt 0 von 4, offen 1, Abgelehnt aus Vorrunde: 3' -and $r.Out -match 'nicht ob er stimmt') 'vorrunde_zahl_und_ehrliche_zeile_im_bericht'
    Assert-That ($text -match 'nicht ob er stimmt' -and -not $text.Contains('Fund 3 ist Absicht')) 'vorrunde_ehrliche_zeile_ohne_gruende_im_text_der_anfrage'
    $null = Add-Commit $wt @{ $TA = "# a vr 4`n" }; $vr4 = Get-Head $wt  # Verweis auf eine schon per Verweis geschlossene Nummer: rot; der Commit bewegt den Kopf, darum zuletzt
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vr' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $vr4 @(Get-VrLine 6 "$vr112/7" 'Noch einmal') 0 0 -1 1) } "im späteren Beleg $($vr3.Substring(0, 12)) schon geschlossen" 'vorrunde_nummer_schon_als_verweis_geschlossen_rot'
    # Über das Skript: 12 Funde, Runde 2 behebt 5 und lehnt 7 als "neue" Funde ab (offen bleibt 7), Runde 3 lehnt die 7 aus der Vorrunde ab.
    $wt = New-Case 'vt' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a vt 1`n" }
    $vt1 = Get-Head $wt; $vt112 = $vt1.Substring(0, 12)
    $vtL = @(1..12 | ForEach-Object { "- code-review · $($TA):$_ · Meldung $_ · Satz zurück" })
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'vt', '-Pruefung', 'code', '-Bericht', (New-FindingReport $vt1 $vtL 12), '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 0 -and $r.Out -match '12 Funde ohne Entscheid \(diese Runde 12, aus Vorrunden 0\): einarbeiten oder mit Grund ablehnen' -and $r.Out -match 'Abgelehnt aus Vorrunde: 0') 'ohne_entscheid_meldung_in_runde_eins'
    $null = Add-Commit $wt @{ $TA = "# a vt 2`n" }
    $vt2 = Get-Head $wt
    $rejectNo = 5, 7, 8, 9, 10, 11, 12
    $r2 = @(1..12 | ForEach-Object { if ($rejectNo -contains $_) { "$($vtL[$_ - 1]) -> begründet: Grund zu Meldung $_" } else { "$($vtL[$_ - 1]) -> behoben" } })
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'vt', '-Pruefung', 'code', '-Bericht', (New-FindingReport $vt2 $r2 7 7 5), '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'offen 7' -and $r.Out -match '7 Funde ohne Entscheid \(diese Runde 0, aus Vorrunden 7\)') 'ohne_entscheid_meldung_nennt_vorrunden'
    Assert-Rejected (Test-Merge 'vt') 'beleg code' 'hat 7 offene Funde' 'vorrunde_text_routine_vorher_rot'
    $null = Add-Commit $wt @{ $TA = "# a vt 3`n" }
    $vt3 = Get-Head $wt
    $r3 = @($rejectNo | ForEach-Object { "$($vtL[$_ - 1]) -> begründet aus Vorrunde $vt112/${_}: Grund zu Meldung $_, eigener Satz" })
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'vt', '-Pruefung', 'code', '-Bericht', (New-FindingReport $vt3 $r3 0 0 -1 7), '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Funde 0, abgelehnt 0, erledigt 0 von 7, offen 0, Abgelehnt aus Vorrunde: 7' -and $r.Out -notmatch 'ohne Entscheid') 'vorrunde_text_routine_ausgabe_mit_zahl'
    $vtB = Read-SprintJson (Get-EvidenceFile 'vt' "code-$vt3")
    Assert-That ($vtB.rejected_prior -eq 7 -and $vtB.abgelehnt -eq 0 -and $vtB.funde -eq 0 -and $vtB.offen -eq 0) 'vorrunde_text_routine_beleg_hat_eigene_zahl'
    $m = Test-Merge 'vt'
    Assert-Ok $m 'vorrunde_text_routine_pruefung_gruen'
    $r = Invoke-Cli 'sprint_report' @('-Sprint', $S, '-Paket', 'vt', '-MainRoot', $sandbox) $wt
    Assert-That ($r.Out -match 'Abgelehnt aus Vorrunde: 7' -and $r.Out -match 'beleg code: würde durchgehen' -and (Get-SprintRequestText (Get-SprintPackage $sandbox $S 'vt') $m.Pk.Brief.start.commit $vt3) -match '(?m)^Abgelehnt aus Vorrunde: 7 ') 'vorrunde_text_routine_bericht_und_anfrage_text'
    $r = Invoke-Cli 'sprint_merge_check' @('-Sprint', $S, '-Paket', 'vt', '-Zweig', 'feat/vt', '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Prüfung vor dem Einspielen: OK') 'vorrunde_text_routine_einspielen_ok'
    # Derselbe Fall mit Runde 3 am Stand von Runde 2 (kein neuer Commit): Der Lauf ersetzt den Beleg, die 7 "neuen" Funde werden 7 Verweise.
    $wt = New-Case 'vs' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a vs 1`n" }
    $vs1 = Get-Head $wt; $vs112 = $vs1.Substring(0, 12)
    $vsL = @(1..12 | ForEach-Object { "- code-review · $($TA):$_ · Meldung $_ · Satz zurück" })
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vs' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $vs1 $vsL 12)
    $null = Add-Commit $wt @{ $TA = "# a vs 2`n" }; $vs2 = Get-Head $wt
    $vsDone = @(1..12 | Where-Object { $rejectNo -notcontains $_ } | ForEach-Object { "$($vsL[$_ - 1]) -> behoben" })
    $vsOld = @($rejectNo | ForEach-Object { "$($vsL[$_ - 1]) -> begründet: Grund zu Meldung $_" })
    $vsRef = @($rejectNo | ForEach-Object { "$($vsL[$_ - 1]) -> begründet aus Vorrunde $vs112/${_}: Grund zu Meldung $_, eigener Satz" })
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vs' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $vs2 ($vsDone + @($rejectNo | ForEach-Object { $vsL[$_ - 1] })) 7 0 5)
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vs' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $vs2 ($vsDone + $vsRef) 0 0 5 7) } 'Funde verschwinden nicht' 'vorrunde_gleicher_stand_offene_funde_zu_verweisen_rot'
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vs' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $vs2 ($vsDone + $vsOld) 7 7 5)
    Assert-Rejected (Test-Merge 'vs') 'beleg code' 'hat 7 offene Funde' 'vorrunde_gleicher_stand_vorher_rot'
    Assert-Throws { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vs' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $vs2 ($vsDone + $vsRef[0..2]) 0 0 5 3) } 'Funde verschwinden nicht' 'vorrunde_gleicher_stand_zu_wenige_verweise_rot'
    $bs = try { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vs' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $vs2 ($vsDone + $vsRef) 0 0 5 7) } catch { Write-Host "         $($_.Exception.Message)"; $null }
    Assert-That ($bs -and $bs.von -eq $vs1 -and $bs.offen_vorher -eq 12 -and $bs.erledigt -eq 5 -and $bs.rejected_prior -eq 7 -and $bs.offen -eq 0) 'vorrunde_gleicher_stand_ersetzt_beleg_offen_null'
    Assert-Ok (Test-Merge 'vs') 'vorrunde_gleicher_stand_pruefung_gruen'
    $bs = try { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vs' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $vs2 ($vsDone + $vsRef) 0 0 5 7) } catch { $null }; Assert-That ($bs -and $bs.von -eq $vs1 -and $bs.rejected_prior -eq 7 -and $bs.offen -eq 0) 'vorrunde_gleicher_stand_erneuter_lauf_gleich'
    $bs = try { Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vs' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $vs2 ($vsDone + $vsRef[0..2]) 0 0 5 3) } catch { $null }; Assert-That ($bs -and $bs.rejected_prior -eq 3 -and $bs.offen -eq 4) 'vorrunde_gleicher_stand_weniger_verweise_offen_steigt'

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
