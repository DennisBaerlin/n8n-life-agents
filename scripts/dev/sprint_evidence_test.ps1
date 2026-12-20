#Requires -Version 7.6
# sprint_evidence_test.ps1 -- prueft die Belege der Pruefungen (Kette, Dateien, Zone, Brief, Abzweig, Sichtbares, Beleg-Form),
# den Zweig im Register und den Aufruf-Ort samt Bericht (scripts/lib/sprint_evidence.ps1, scripts/dev/sprint_evidence.ps1,
# sprint_merge_check.ps1, sprint_report.ps1) in einem Wegwerf-Repo als Haupt-Checkout mit Arbeitsordnern je Paket. Kein Docker, kein Netz.
# Die uebrigen Themen stehen in sprint_evidence_test_plan.ps1 (Plan, Freigabe, Tagebuch, main zieht weiter), _list.ps1 (Auf der Liste)
# und _prior_round.ps1 (Ablehnen aus einer Vorrunde); der gemeinsame Aufbau in sprint_evidence_test_lib.ps1.
# Jeder ablehnende Fall verlangt den Grund an genau seinem Pruefpunkt: Schaltet man einen Pruefpunkt ab, wird sein Fall rot.
# Usage: .\scripts\dev\sprint_evidence_test.ps1 [-ProcessFile <datei>]   Exit-Code = Anzahl roter Faelle.
#        -ProcessFile: Ablauf-Datei statt config/process.json, etwa eine Kopie mit way und surfaces, solange der Stand sie nicht traegt.
param([string]$ProcessFile)
. (Join-Path $PSScriptRoot 'sprint_evidence_test_lib.ps1')
Clear-GitEnvironment
try {
    . $InitSandbox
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
    Assert-That ($r.Out -match 'aendert Regeln: nein' -and $r.Out -match 'aendert Grenzen: nein' -and $r.Out -match 'M scripts/dev/tool_a\.ps1' -and $r.Out -match 'OFFEN_Z') 'bericht_inhalt'
    $r = Invoke-Cli 'sprint_report' @('-Sprint', $S, '-Paket', 'zb', '-MainRoot', $sandbox) (Join-Path $root 'wt-zb')
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'aendert Regeln: ja \(scripts/lib/process\.ps1\)' -and $r.Out -match 'code [0-9a-f]{12}\.\.[0-9a-f]{12}: Funde 0') 'bericht_regeln_und_belege'
    # Grenz-Dateien (config/process.json limit_files) nennt der Bericht eigens: Ihr Ja faellt bei GitHub (rule-changes).
    $wt = New-Case 'gb' @('scripts/build/size_budget.json')
    $null = Add-Commit $wt @{ 'scripts/build/size_budget.json' = "{`"files`":[]}`n" }
    $r = Invoke-Cli 'sprint_report' @('-Sprint', $S, '-Paket', 'gb', '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'aendert Grenzen: ja \(scripts/build/size_budget\.json\)') 'bericht_grenzen'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_evidence_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_evidence_test: gruen' -ForegroundColor Green }
exit $script:failed
