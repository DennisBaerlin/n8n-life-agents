#Requires -Version 7.6
# sprint_evidence_test_plan.ps1 -- prueft den normalen Weg (Plan ablegen, Pruefung Plan, Freigabe, Kosten und Abweichung), die Tagebuch-Zeilen zu
# Belegen und Freigaben samt Nachtragen (scripts/dev/journal_add.ps1, journal_check.ps1) und die Pruefung, wenn main weiterzieht
# (scripts/dev/sprint_way.ps1, sprint_approval.ps1, sprint_merge_check.ps1) in einem Wegwerf-Repo. Kein Docker, kein Netz.
# Aufbau gemeinsam in sprint_evidence_test_lib.ps1; Schwester-Tests: sprint_evidence_test.ps1, _list.ps1, _prior_round.ps1.
# Usage: .\scripts\dev\sprint_evidence_test_plan.ps1 [-ProcessFile <datei>]   Exit-Code = Anzahl roter Faelle.
param([string]$ProcessFile)
. (Join-Path $PSScriptRoot 'sprint_evidence_test_lib.ps1')
Clear-GitEnvironment
try {
    . $InitSandbox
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

    # Einzeln genannt: Das Muster scripts/dev/tool_*.ps1 koennte einen Lint anlegen (Art checker, riskant) und gaebe beim Start den vollen Weg.
    $wt = New-Case 'kk' @($TA)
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


    # --- Tagebuch: Beleg ohne Zeile, Nachtragen, Fehlerfall (die Belege ueber die Bibliothek haben keine Zeile) ---
    # Zwei Pakete, die der Haupt-Test anlegt, braucht dieser Abschnitt selbst: ok1 mit Beleg ueber das Skript (hat eine Zeile), ke mit zwei Belegen ueber die Bibliothek.
    $wt = New-Case 'ok1' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'ok1', '-Pruefung', 'code', '-Bericht', (New-Report (Get-Head $wt)), '-MainRoot', $sandbox) $wt
    $okJson = Get-EvidenceFile 'ok1' "code-$(Get-Head $wt)"
    $wt = New-Case 'ke' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a2`n" }
    $null = Add-Evidence 'ke' 'code' $wt 2 0
    $null = Add-Commit $wt @{ $TA = "# a3`n" }
    $null = Add-Evidence 'ke' 'code' $wt 0 0 2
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

    # --- main zieht weiter: Punkt main, Dateien und Belege ab merge-base(Kopf, main) ---
    # (a)/(c) main bringt nur fremde Dateien (Zone, Wissens-Satz, eine Code-Datei): nach dem Hereinholen bleiben dateien, zone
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
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_evidence_test_plan: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_evidence_test_plan: gruen' -ForegroundColor Green }
exit $script:failed
