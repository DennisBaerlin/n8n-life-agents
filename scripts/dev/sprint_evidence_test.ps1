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
    # Eine Datei der Zone ist Art guard (riskant): Der Plan braucht das Ja des Owners.
    $zbSha = Save-Plan 'zb' 'Regel-Datei anpassen.'
    $null = Save-SprintApproval $sandbox $S 'zb' $zbSha.Substring(0, 12)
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

    # --- Nachstellung und Fall gelaufen (Brief Form 3 mit cause) ---
    # Erfundener Fall: gruen, wenn tool_a.ps1 "fix" enthaelt (Soll-Erwartung); $CaseOld haelt das alte Verhalten als gruen fest.
    $Case = 'scripts/dev/case_test.ps1'; $Other = 'scripts/dev/second_test.ps1'; $Conv = 'scripts/dev/conversation_test.ps1'  # lint-ignore: erfundene Pfade
    $Repeat = 'scripts/dev/tool_repeat.ps1'  # lint-ignore: erfundener Pfad
    $CaseExpected = "`$t = [IO.File]::ReadAllText((Join-Path `$PSScriptRoot 'tool_a.ps1'))`nif (`$t -match 'fix') { 'gruen'; exit 0 }`n'`e[31mrot: Soll-Erwartung verfehlt`e[0m'`nexit 1`n"
    $CaseExpected2 = $CaseExpected.Replace("'gruen'", "'gruen, zweite Fassung'")
    $CaseOld = "`$t = [IO.File]::ReadAllText((Join-Path `$PSScriptRoot 'tool_a.ps1'))`nif (`$t -notmatch 'fix') { 'altes Verhalten'; exit 0 }`nexit 1`n"
    # Fehler nur manchmal: drei Laeufe des Falls, Schwelle 1 Fehlschlag (steht im Plan), dann Ende 1.
    $RepeatText = "`$fails = 0`nforeach (`$i in 1..3) { & (Get-Process -Id `$PID).Path -NoProfile -File (Join-Path `$PSScriptRoot 'case_test.ps1') | Out-Null; if (`$LASTEXITCODE -ne 0) { `$fails++ } }`n`"Fehlschlaege: `$fails von 3`"`nexit `$(if (`$fails -ge 1) { 1 } else { 0 })`n"
    $Fix = @{ $TA = "# a fix`n" }
    $CaseFiles = @('scripts/dev/tool_*.ps1', $Case)
    # Kopie des Owner-Fenster-Hooks im Wegwerf-Repo: Sie sucht die Fenster-Datei ueber ihren eigenen Ort, also im Wegwerf-Repo;
    # ein offenes Fenster im echten Haupt-Checkout kippt den Test nicht.
    $HookCopy = Join-Path $sandbox '.claude\hooks\enforce_owner_window.ps1'
    New-Item -ItemType Directory -Force (Join-Path $sandbox '.claude\hooks\lib') | Out-Null
    Copy-Item (Join-Path $PSScriptRoot '..\..\.claude\hooks\enforce_owner_window.ps1') $HookCopy
    Copy-Item (Join-Path $PSScriptRoot '..\..\.claude\hooks\lib\grant_window.ps1') (Join-Path $sandbox '.claude\hooks\lib\grant_window.ps1')
    $GrantFile = Join-Path $sandbox '.claude\owner_grant.txt'
    function Add-Run([string]$P, [string]$Wt, [string[]]$Files = @($Case), [string]$Script = $Case, [string[]]$RunArgs) {
        return (Save-SprintTestRun -MainRoot $sandbox -Sprint $S -Paket $P -TestFiles $Files -RepoDir $Wt -Run $Script -RunArgs $RunArgs -HookPath $HookCopy)
    }
    function Get-Runs([string]$P) { return @(Get-ChildItem (Join-Path $sandbox ".claude\sprint\belege\$S\$P") -Filter 'testrun-*.json' -ErrorAction SilentlyContinue) }
    function Save-Repro([string]$P, [string]$Text) { return (Save-SprintRepro $sandbox $S $P $Text) }
    function New-Rest([hashtable]$Run, [object[]]$Jobs) {
        $runJson = $Run | ConvertTo-Json -Compress
        $jobsJson = @{ total_count = @($Jobs).Count; jobs = @($Jobs) } | ConvertTo-Json -Depth 5 -Compress
        return { param($Uri) [pscustomobject]@{ StatusCode = 200; Headers = @{}; Content = $(if ($Uri -match '/jobs\?') { $jobsJson } else { $runJson }) } }.GetNewClosure()
    }
    function Add-GitHubRun([string]$P, [string]$Wt, [string]$Sha, [string]$Status = 'completed', [string]$Conclusion = 'success', [object[]]$Jobs = @(@{ name = 'db'; conclusion = 'success' }), [string[]]$Files = @($DbCase)) {
        $rest = New-Rest @{ id = 4711; name = 'free-gates'; head_sha = $Sha; status = $Status; conclusion = $Conclusion } $Jobs
        return (Save-SprintTestRun -MainRoot $sandbox -Sprint $S -Paket $P -TestFiles $Files -RepoDir $Wt -GitHubRun '4711' -Rest $rest -Slug 'beispiel/repo')
    }
    function New-Jobs([string[]]$Ok, [string[]]$Skipped = @(), [string[]]$Red = @()) {
        return @(@($Ok | ForEach-Object { @{ name = $_; conclusion = 'success' } }) + @($Skipped | ForEach-Object { @{ name = $_; conclusion = 'skipped' } }) + @($Red | ForEach-Object { @{ name = $_; conclusion = 'failure' } }))
    }

    # Fehler-Paket, Muster Soll-Erwartung: Fall auf dem alten Stand rot, Bau, derselbe Fall gruen.
    $wt = New-Case 'rv' $CaseFiles -Cause 'bug'
    $null = Add-Commit $wt @{ $Case = $CaseExpected }
    $red = Add-Run 'rv' $wt
    Assert-That ($red -and -not $red.ok -and $red.exit_code -eq 1 -and $red.where -ceq 'local' -and (@($red.output_tail) -join ' ') -match '^rot: Soll-Erwartung verfehlt$') 'fall_run_rot_auf_altem_stand'
    $null = Add-Commit $wt $Fix
    $green = Add-Run 'rv' $wt
    Assert-That ($green.ok -and $green.exit_code -eq 0 -and @($green.files)[0].blob -ceq @($red.files)[0].blob) 'fall_run_gruen_gleicher_inhalt'
    $null = Add-Evidence 'rv' 'code' $wt
    Assert-Rejected (Test-Merge 'rv') 'repro' 'ohne Nachstellung' 'repro_fehler_paket_ohne_nachstellung'
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'rv', '-Repro', 'über Telegram-Nachricht: Betrag mit Komma wird erkannt', '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Nachstellung festgehalten') 'repro_cli_festgehalten'
    $before = [IO.File]::ReadAllText((Join-Path (Get-SprintPackage $sandbox $S 'rv').Dir 'repro.json'))
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'rv', '-Defer', '0123456789ab/1', '-Reason', 'x', '-Entry', 'y', '-Repro', 'über Telegram-Nachricht: anderer Fall', '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ohne -Pruefung, -Bericht und -Defer' -and [IO.File]::ReadAllText((Join-Path (Get-SprintPackage $sandbox $S 'rv').Dir 'repro.json')) -ceq $before) 'repro_mit_defer_abgelehnt'
    $m = Test-Merge 'rv'
    Assert-Ok $m 'repro_rot_vor_gruen_geht_durch'
    Assert-That (@($m.Results | Where-Object { $_.Punkt -eq 'repro' -and $_.Ok -and $_.Note -match '^Nachstellung: über Telegram' }).Count -eq 1) 'repro_punkt_nennt_satz'
    $text = Get-SprintRequestText $m.Pk $m.Pk.Brief.start.commit $m.Head
    Assert-That ($text -match '(?m)^Nachstellung: über Telegram-Nachricht: Betrag mit Komma wird erkannt$' -and $text -match '(?m)^Fälle gelaufen: 2 \(lokal 2, bei GitHub 0; grün 1, rot 1\)$') 'anfrage_nachstellung_und_faelle'
    $r = Invoke-Cli 'sprint_report' @('-Sprint', $S, '-Paket', 'rv', '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 0 -and $r.Out -match '- Nachstellung: über Telegram' -and $r.Out -match '- Fall gelaufen: rot, lokal, scripts/dev/case_test\.ps1, Ende 1, Stand [0-9a-f]{12}, Dateien scripts/dev/case_test\.ps1' -and $r.Out -match '- Fall gelaufen: grün, lokal') 'bericht_nachstellung_und_faelle'
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'rv', '-Pruefung', 'testrun', '-Bericht', (New-Report (Get-Head $wt)), '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 1 -and $r.Out -match "Pruefung 'testrun' unbekannt") 'testrun_ist_keine_pruefung'
    # Danach die Testdatei geaendert: Der gruene Beleg gilt nicht mehr fuer den heutigen Inhalt.
    $null = Add-Commit $wt @{ $Case = $CaseExpected2 }
    $null = Add-Evidence 'rv' 'code' $wt
    Assert-Rejected (Test-Merge 'rv') 'testrun' 'kein grüner Beleg Fall gelaufen zum heutigen Inhalt: scripts/dev/case_test\.ps1' 'testrun_datei_danach_geaendert'
    $null = Add-Run 'rv' $wt
    Assert-Ok (Test-Merge 'rv') 'testrun_neu_gelaufen_geht_durch'

    # Nur gruen (Test und Bau in einem Commit): rot vor gruen fehlt; die Ablehnung nennt den Weg.
    $wt = New-Case 'rg' $CaseFiles -Cause 'bug'
    $null = Add-Commit $wt (@{ $Case = $CaseExpected } + $Fix)
    $null = Add-Run 'rg' $wt
    $null = Add-Evidence 'rg' 'code' $wt
    $null = Save-Repro 'rg' 'über Telegram-Nachricht: Betrag mit Komma'
    $m = Test-Merge 'rg'
    Assert-Rejected $m 'repro' 'ohne roten Beleg Fall gelaufen vor einem grünen.*auf dem alten Stand über -Run fahren \(rot\), die Testdatei danach nicht ändern' 'repro_nur_gruen_abgelehnt_mit_weg'
    Assert-That (-not (Get-Fail $m 'testrun')) 'repro_nur_gruen_testrun_ok'

    # Ohne Schalter: Der Fall lief nur im Arbeitsordner, ohne Beleg.
    $wt = New-Case 'rs' $CaseFiles -Cause 'bug'
    $null = Add-Commit $wt @{ $Case = $CaseExpected }
    Push-Location $wt; try { & $Exe -NoProfile -File (Join-Path $wt $Case) | Out-Null } finally { Pop-Location }
    $null = Add-Commit $wt $Fix
    Push-Location $wt; try { & $Exe -NoProfile -File (Join-Path $wt $Case) | Out-Null } finally { Pop-Location }
    $null = Add-Evidence 'rs' 'code' $wt
    $null = Save-Repro 'rs' 'über Telegram-Nachricht: Betrag mit Komma'
    $m = Test-Merge 'rs'
    Assert-Rejected $m 'testrun' 'kein grüner Beleg' 'ohne_schalter_kein_fall_beleg'
    Assert-Rejected $m 'repro' 'ohne roten Beleg' 'ohne_schalter_kein_rot_vor_gruen'
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'rs', '-TestFile', $Case, '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'braucht -Run' -and -not (Get-Runs 'rs').Count) 'testfile_ohne_weg_kein_beleg'
    # Ohne Hook-Kopie (Arbeitsordner ohne .claude/hooks) startet nichts: fail-closed.
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'rs', '-TestFile', $Case, '-Run', $Case, '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Hook des Owner-Fensters fehlt' -and -not (Get-Runs 'rs').Count) 'run_ohne_hook_startet_nicht'

    # Rot nach gruen zaehlt nicht.
    $wt = New-Case 'rn' $CaseFiles -Cause 'bug'
    $null = Add-Commit $wt (@{ $Case = $CaseExpected } + $Fix)
    $null = Add-Run 'rn' $wt
    $null = Add-Commit $wt @{ $TA = "# a kaputt`n" }
    $red = Add-Run 'rn' $wt
    $null = Add-Evidence 'rn' 'code' $wt
    $null = Save-Repro 'rn' 'über Telegram-Nachricht: Betrag mit Komma'
    Assert-That (-not $red.ok) 'rot_nach_gruen_lauf_rot'
    Assert-Rejected (Test-Merge 'rn') 'repro' 'ohne roten Beleg' 'rot_nach_gruen_zaehlt_nicht'

    # Rot und gruen mit verschiedenem Inhalt der Testdatei zaehlen nicht.
    $wt = New-Case 'rd' $CaseFiles -Cause 'bug'
    $null = Add-Commit $wt @{ $Case = $CaseExpected }
    $null = Add-Run 'rd' $wt
    $null = Add-Commit $wt (@{ $Case = $CaseExpected2 } + $Fix)
    $null = Add-Run 'rd' $wt
    $null = Add-Evidence 'rd' 'code' $wt
    $null = Save-Repro 'rd' 'über Telegram-Nachricht: Betrag mit Komma'
    Assert-Rejected (Test-Merge 'rd') 'repro' 'ohne roten Beleg' 'rot_gruen_anderer_inhalt_zaehlt_nicht'

    # Gegenstueck zum Muster: altes Verhalten als gruen festgehalten, danach umgeschrieben.
    $wt = New-Case 'ro' $CaseFiles -Cause 'bug'
    $null = Add-Commit $wt @{ $Case = $CaseOld }
    $old = Add-Run 'ro' $wt
    $null = Add-Commit $wt (@{ $Case = $CaseExpected } + $Fix)
    $null = Add-Run 'ro' $wt
    $null = Add-Evidence 'ro' 'code' $wt
    $null = Save-Repro 'ro' 'über Telegram-Nachricht: Betrag mit Komma'
    Assert-That ($old.ok) 'altes_verhalten_lauf_gruen'
    Assert-Rejected (Test-Merge 'ro') 'repro' 'Soll-Erwartung schreiben und committen, auf dem alten Stand über -Run fahren' 'altes_verhalten_umgeschrieben_abgelehnt_mit_weg'

    # Fehler nur manchmal: Lauf mit Wiederholungen, Schwelle erreicht -> rot; nach dem Bau gruen.
    $wt = New-Case 'rw' $CaseFiles -Cause 'bug'
    $null = Add-Commit $wt @{ $Case = $CaseExpected; $Repeat = $RepeatText }
    $red = Add-Run 'rw' $wt @($Case) $Repeat
    $null = Add-Commit $wt $Fix
    $green = Add-Run 'rw' $wt @($Case) $Repeat
    $null = Add-Evidence 'rw' 'code' $wt
    $null = Save-Repro 'rw' 'über Telegram-Nachricht: Betrag mit Komma, Fehler nur manchmal'
    Assert-That (-not $red.ok -and $green.ok -and (@($red.output_tail) -join ' ') -match 'Fehlschlaege: 3 von 3') 'wiederholung_rot_dann_gruen'
    Assert-Ok (Test-Merge 'rw') 'wiederholung_geht_durch'

    # Nur ein roter Lauf; ein Lauf, der eine andere Testdatei nennt.
    $wt = New-Case 'ro2' @('scripts/dev/tool_*.ps1', $Case, $Other) -Cause 'task'
    $null = Add-Commit $wt @{ $Case = $CaseExpected; $Other = "'zweiter Fall'`n" }
    $null = Add-Run 'ro2' $wt
    $null = Add-Evidence 'ro2' 'code' $wt
    $m = Test-Merge 'ro2'
    Assert-Rejected $m 'testrun' 'kein grüner Beleg.*scripts/dev/case_test\.ps1' 'nur_roter_lauf_abgelehnt'
    Assert-That ((Get-Fail $m 'testrun').Grund -match 'second_test') 'geaenderte_testdatei_ohne_beleg_abgelehnt'
    Assert-That (-not @($m.Results | Where-Object { $_.Punkt -eq 'repro' }).Count) 'auftrag_kein_punkt_repro'
    Assert-That ((Get-SprintRequestText $m.Pk $m.Pk.Brief.start.commit $m.Head) -match '(?m)^Nachstellung: kein Fehler-Paket laut Brief \(cause: task\)$') 'auftrag_anfrage_kein_fehler_paket'
    Assert-Throws { Save-Repro 'ro2' 'über Telegram-Nachricht: x' } 'kein Fehler-Paket' 'auftrag_repro_abgelehnt'
    $null = Add-Run 'ro2' $wt @($Other) $Other
    Assert-That ((Get-Fail (Test-Merge 'ro2') 'testrun').Grund -match 'case_test' -and (Get-Fail (Test-Merge 'ro2') 'testrun').Grund -notmatch 'second_test') 'lauf_anderer_testdatei_deckt_nicht'
    Assert-Throws { Add-Run 'ro2' $wt @($TA) } 'Keine Fall-Datei' 'testfile_keine_fall_datei'
    Write-Into $wt @{ $TB = "# ungespeichert`n" }
    Assert-Throws { Add-Run 'ro2' $wt } 'nicht sauber' 'run_arbeitsordner_schmutzig'
    Invoke-SandboxGit @('checkout', '--', $TB) -Dir $wt

    # Nachstellung: Form des Satzes.
    $wt = New-Case 'rf' $CaseFiles -Cause 'bug'
    Assert-Throws { Save-Repro 'rf' 'nicht nachgestellt' } 'keinen Auslöser' 'repro_nicht_nachgestellt_ohne_ausloeser'
    Assert-Throws { Save-Repro 'rf' "über Telegram-Nachricht: Betrag`nzweite Zeile" } 'eine[rm]? Zeile' 'repro_mehrzeilig'
    Assert-Throws { Save-Repro 'rf' 'über Telegram-Nachricht: Betrag | Rest' } 'ohne \|' 'repro_mit_trenner'
    Assert-Throws { Save-Repro 'rf' ('über Telegram-Nachricht: ' + ('x' * 200)) } 'höchstens 200' 'repro_zu_lang'
    Assert-Throws { Save-Repro 'rf' 'Telegram-Nachricht mit Komma' } 'keine der zwei Formen' 'repro_ohne_form'
    Assert-That (-not (Test-Path -LiteralPath (Join-Path $sandbox ".claude\sprint\belege\$S\rf\repro.json"))) 'repro_form_nichts_festgehalten'
    $rp = Save-Repro 'rf' 'nicht nachgestellt; neu lesen bei: der nächsten Meldung eines Nutzers'
    Assert-That ($rp.form -ceq 'none') 'repro_nicht_nachgestellt_mit_ausloeser'
    Assert-Ok (Test-Merge 'rf') 'repro_nicht_nachgestellt_ohne_fall_geht_durch'

    # Owner-Fenster: -RunArgs '-Real' versteckt den bezahlten Modus nicht; mit offenem Fenster der Kopie laeuft es.
    $wt = New-Case 'ow' @('scripts/dev/tool_*.ps1', $Conv) -Cause 'task'
    $marker = Join-Path $root 'conv-marker.txt'
    $null = Add-Commit $wt @{ $Conv = "param([switch]`$Real)`n[IO.File]::WriteAllText(`$env:FALL_MARKER, `"real=`$Real`")`n'gelaufen'`n" }
    $env:FALL_MARKER = $marker
    try {
        Remove-Item -LiteralPath $GrantFile -Force -ErrorAction SilentlyContinue
        Assert-Throws { Add-Run 'ow' $wt @($Conv) $Conv @('-Real') } 'nicht zu: .*owner-gegatet' 'fenster_zu_real_startet_nicht'
        Assert-That (-not (Test-Path -LiteralPath $marker) -and -not (Get-Runs 'ow').Count) 'fenster_zu_nichts_gelaufen_kein_beleg'
        $free = Add-Run 'ow' $wt @($Conv) $Conv
        Assert-That ($free.ok -and [IO.File]::ReadAllText($marker) -ceq 'real=False') 'fenster_zu_gratis_lauf_frei'
        [IO.File]::WriteAllText($GrantFile, [datetime]::UtcNow.AddMinutes(5).ToString('o'))
        $paid = Add-Run 'ow' $wt @($Conv) $Conv @('-Real')
        Assert-That ($paid.ok -and $paid.command -ceq "$Conv -Real" -and [IO.File]::ReadAllText($marker) -ceq 'real=True') 'fenster_offen_real_laeuft'
    } finally {
        Remove-Item -LiteralPath $GrantFile -Force -ErrorAction SilentlyContinue
        Remove-Item Env:FALL_MARKER -ErrorAction SilentlyContinue
    }

    # Lauf bei GitHub, Antworten nachgestellt (-Rest). Woraus die Suiten folgen, liegt als echte Kopie im Wegwerf-Repo (Tabelle, drei
    # Treiber, db_test), Fall-Dateien an ihren echten Orten; die uebrigen Treiber fehlen und nennen damit keine Fall-Datei.
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    foreach ($realCopy in @('scripts/dev/run_free_gates.ps1', 'scripts/db_test.ps1', 'scripts/conversation_test.ps1', 'scripts/dev/mock_route_test.ps1', 'scripts/dev/cron_text_test.ps1',
            'tests/agent/cross/conversation_cases_import.json', 'tests/agent/finance/finance_cases.json', 'tests/agent/core/cron_text_cases.json',
            'tests/agent/cross/judge_labels.json', 'tests/mock_llm/scenarios.json', 'tests/mock_llm/scenarios_import.json')) {
        Write-Into $sandbox @{ $realCopy = [IO.File]::ReadAllText((Join-Path $repoRoot $realCopy), $Utf8) }
    }
    $DbCase = 'tests/db/x/test_x.sql'; $Import = 'tests/agent/cross/conversation_cases_import.json'  # lint-ignore: erfundener Pfad
    Write-Into $sandbox @{ $DbCase = "select 1;`n" }
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'suiten von free-gates')
    $wt = New-Case 'gh' @('scripts/dev/tool_*.ps1', $DbCase) -Cause 'task'
    $ghHead = Add-Commit $wt (@{ $DbCase = "select 2;`n" } + $Fix)
    $g = Add-GitHubRun 'gh' $wt $ghHead -Jobs @(@{ name = 'db'; conclusion = 'success' }, @{ name = 'genericity'; conclusion = 'skipped' })
    Assert-That ($g.ok -and $g.where -ceq 'github' -and $g.run_id -eq 4711 -and @($g.skipped_jobs) -contains 'genericity' -and $g.stand -ceq $ghHead) 'github_lauf_gruen_mit_uebersprungenem_job'
    $null = Add-Evidence 'gh' 'code' $wt
    $m = Test-Merge 'gh'
    Assert-Ok $m 'github_lauf_deckt_testdatei'
    Assert-That ((Get-SprintRequestText $m.Pk $m.Pk.Brief.start.commit $m.Head) -match '(?m)^Fälle gelaufen: 1 \(lokal 0, bei GitHub 1; grün 1, rot 0\)$') 'github_lauf_in_der_anfrage'
    $r = Invoke-Cli 'sprint_report' @('-Sprint', $S, '-Paket', 'gh', '-MainRoot', $sandbox) $wt
    Assert-That ($r.Out -match '- Fall gelaufen: grün, bei GitHub, Lauf 4711 \(free-gates\), übersprungen: genericity') 'github_lauf_im_bericht'
    Assert-Throws { Add-GitHubRun 'gh' $wt $rootCommit } 'liegt nicht im Zweig' 'github_kopf_ausserhalb'
    Assert-Throws { Add-GitHubRun 'gh' $wt $ghHead -Status 'in_progress' -Conclusion '' } 'noch nicht fertig' 'github_lauf_nicht_fertig'
    $bad = Add-GitHubRun 'gh' $wt $ghHead -Conclusion 'failure' -Jobs @(@{ name = 'db'; conclusion = 'failure' }, @{ name = 'lint'; conclusion = 'success' })
    Assert-That (-not $bad.ok -and @($bad.red_jobs) -contains 'db') 'github_job_rot_macht_rot'
    Assert-That (@(Get-Runs 'gh').Count -eq 2) 'github_nur_gelesene_laeufe_festgehalten'

    $wt = New-Case 'gw' @($Case, '.github/workflows/demo.yml') -Cause 'task'
    $gwHead = Add-Commit $wt @{ $Case = $CaseExpected; '.github/workflows/demo.yml' = "name: demo`n" }
    Assert-Throws { Add-GitHubRun 'gw' $wt $gwHead } 'ändert bis zum Kopf des Laufs die Abläufe' 'github_zweig_mit_ablauf_aenderung'

    # Fuhr der Lauf die Suiten der Fall-Datei? Echte Job-Listen: 51021880787 (Auswahl NONE, suite-compose uebersprungen),
    # 51033131437 (conversation und infra gefahren, backup-roundtrip uebersprungen).
    $JobsNone = New-Jobs @('seen', 'stack-seed', 'plan', 'db', 'db-year_end', 'db-month_end', 'db-first', 'db-mid', 'job-budget', 'free-gates-result') @('backup-roundtrip', 'suite-compose')
    $JobsConv = New-Jobs @('seen', 'plan', 'stack-seed', 'db-mid', 'db', 'db-year_end', 'db-first', 'db-month_end', 'suite-compose (conversation_2)', 'suite-compose (infra)',
        'suite-compose (conversation_1)', 'job-budget', 'free-gates-partial') @('backup-roundtrip')
    $wt = New-Case 'su' @('scripts/dev/tool_*.ps1') -Cause 'task'
    $suHead = Add-Commit $wt $Fix
    Assert-Throws { Add-GitHubRun 'su' $wt $suHead -Jobs $JobsNone -Files @($Import) } "fuhr nicht jede Suite der Fall-Datei: $([regex]::Escape($Import)) \((?=[^)]*conversation_1)(?=[^)]*conversation_2)" 'github_suite_uebersprungen_kein_beleg'
    Assert-That (-not (Get-Runs 'su').Count) 'github_suite_uebersprungen_nichts_festgehalten'
    $d = Add-GitHubRun 'su' $wt $suHead -Jobs $JobsConv -Files @($Import, 'tests/mock_llm/scenarios_import.json')
    Assert-That ($d.ok -and @($d.skipped_jobs) -ceq 'backup-roundtrip' -and @($d.files).Count -eq 2) 'github_suite_gefahren_beleg_trotz_backup_uebersprungen'
    # Treiber als Testdatei direkt gefragt: Als Argument von Add-GitHubRun zaehlte process_test den Pfad als geladen (Namen gelten dort dateiweit).
    $drv = @(try { (Get-SprintCaseSuites $wt 'scripts/conversation_test.ps1').Need } catch { Write-Host "         Meldung: $($_.Exception.Message)" })
    Assert-That ($drv.Count -eq 2 -and $drv -ccontains 'conversation_1' -and $drv -ccontains 'conversation_2') 'treiber_faehrt_seine_suiten'
    Assert-Throws { Add-GitHubRun 'su' $wt $suHead -Jobs (New-Jobs @('db', 'suite-compose (conversation_1)')) -Files @($Import) } 'fuhr nicht jede Suite der Fall-Datei: .*\(conversation_2\)' 'github_nur_ein_teil_der_suite'
    Assert-Throws { Add-GitHubRun 'su' $wt $suHead -Jobs (New-Jobs @('db', 'suite-compose (infra)')) -Files @($Import) } 'fuhr nicht jede Suite der Fall-Datei' 'github_fremde_suite_deckt_nicht'
    Assert-Throws { Add-GitHubRun 'su' $wt $suHead -Jobs $JobsNone -Files @('tests/mock_llm/scenarios.json') } 'fuhr nicht jede Suite der Fall-Datei: tests/mock_llm/scenarios\.json \(irgendeine Suite\)' 'github_szenarien_ohne_suite'
    $fin = Add-GitHubRun 'su' $wt $suHead -Jobs (New-Jobs @('db', 'suite-compose (mr_finance_1,mr_finance_2)')) -Files @('tests/agent/finance/finance_cases.json')
    Assert-That ($fin.ok) 'github_finance_ueber_casesfile'
    $cron = Add-GitHubRun 'su' $wt $suHead -Jobs (New-Jobs @('suite-compose (cron_text_1)', 'suite-compose (cron_text_2)')) -Files @('tests/agent/core/cron_text_cases.json')
    Assert-That ($cron.ok) 'github_cron_text_ueber_treiber'
    $redSuite = Add-GitHubRun 'su' $wt $suHead -Conclusion 'failure' -Jobs (New-Jobs @('db', 'suite-compose (conversation_1)') -Red @('suite-compose (conversation_2)')) -Files @($Import)
    Assert-That (-not $redSuite.ok -and @($redSuite.red_jobs) -ceq 'suite-compose (conversation_2)') 'github_rote_suite_roter_beleg'
    Assert-Throws { Add-GitHubRun 'su' $wt $suHead -Files @($DbCase) -Jobs (New-Jobs @('suite-compose (infra)') @('db')) } 'fuhr nicht jede Suite der Fall-Datei: .*\(db\)' 'github_db_uebersprungen_kein_beleg'
    Assert-Throws { Add-GitHubRun 'su' $wt $suHead -Jobs $JobsConv -Files @('tests/agent/cross/judge_labels.json') } 'Keine Suite von free-gates fährt tests/agent/cross/judge_labels\.json' 'github_datei_ohne_suite_abgelehnt'
    $cancelled = @(New-Jobs @('db', 'suite-compose (conversation_1)')) + @(@{ name = 'suite-compose (conversation_2)'; conclusion = 'cancelled' })
    Assert-Throws { Add-GitHubRun 'su' $wt $suHead -Conclusion 'cancelled' -Jobs $cancelled -Files @($Import) } 'fuhr nicht jede Suite der Fall-Datei: .*\(conversation_2\)' 'github_abgebrochene_suite_kein_beleg'
    # Linux-Runner: der Filter von db_test (test_*.sql) unterscheidet Gross- und Kleinschreibung.
    Assert-Throws { Add-GitHubRun 'su' $wt $suHead -Files @('tests/db/x/Test_y.sql') } 'Keine Suite von free-gates fährt tests/db/x/Test_y\.sql' 'github_db_filter_mit_schreibweise'  # lint-ignore: erfundener Pfad
    $n = @(Get-Runs 'su').Count
    [IO.File]::AppendAllText((Join-Path $wt 'scripts/dev/run_free_gates.ps1'), "# geaendert`n", $Utf8)
    Assert-Throws { Add-GitHubRun 'su' $wt $suHead -Jobs $JobsConv -Files @($Import) } 'ändern Zweig oder Arbeitsordner, woraus die Suiten folgen \(scripts/dev/run_free_gates\.ps1\)' 'github_ableitung_im_arbeitsordner_geaendert'
    Invoke-SandboxGit @('commit', '-qam', 'tabelle geaendert') -Dir $wt
    Assert-Throws { Add-GitHubRun 'su' $wt $suHead -Jobs $JobsConv -Files @($Import) } 'ändern Zweig oder Arbeitsordner, woraus die Suiten folgen \(scripts/dev/run_free_gates\.ps1\)' 'github_ableitung_nach_dem_lauf_geaendert'
    Assert-That (@(Get-Runs 'su').Count -eq $n -and $n -eq 4) 'github_abgelehnte_laeufe_nicht_festgehalten'

    # Brief vor der Regel (Form 2): Punkte OK mit Vermerk; geloeschte Testdatei braucht keinen Beleg.
    $wt = New-Case 'f2' $CaseFiles
    $null = Add-Commit $wt @{ $Case = $CaseExpected }
    $null = Add-Evidence 'f2' 'code' $wt
    $m = Test-Merge 'f2'
    Assert-Ok $m 'form_2_ohne_fall_beleg_geht_durch'
    Assert-That (@($m.Results | Where-Object { $_.Punkt -in 'repro', 'testrun' -and $_.Ok -and $_.Note -match 'Brief vor der Regel' }).Count -eq 2) 'form_2_vermerk_brief_vor_der_regel'
    Write-Into $sandbox @{ $Other = "'alter Fall'`n" }
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'alter fall')
    $wt = New-Case 'dl' @('scripts/dev/tool_*.ps1', $Other) -Cause 'task'
    Remove-Item -LiteralPath (Join-Path $wt $Other)
    Invoke-SandboxGit @('add', '-A') -Dir $wt; Invoke-SandboxGit @('commit', '-q', '-m', 'fall weg') -Dir $wt
    $null = Add-Evidence 'dl' 'code' $wt
    $m = Test-Merge 'dl'
    Assert-Ok $m 'geloeschte_testdatei_braucht_keinen_beleg'
    Assert-That (@($m.Changed | Where-Object { $_.Status -eq 'D' -and $_.Path -ceq $Other }).Count -eq 1) 'geloeschte_testdatei_im_zweig'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_evidence_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_evidence_test: gruen' -ForegroundColor Green }
exit $script:failed
