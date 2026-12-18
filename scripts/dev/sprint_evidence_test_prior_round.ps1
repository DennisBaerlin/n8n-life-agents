#Requires -Version 7.6
# sprint_evidence_test_prior_round.ps1 -- prueft "Ablehnen aus einer Vorrunde" (je Meldung Stand/Nummer der Vorrunde und eigener Grund, eigene Zahl;
# Write-SprintEvidence, scripts/dev/sprint_evidence.ps1) und die Trennung der Ausgabe nach Stand der Liste (diese Runde / aus Vorrunden) in
# einem Wegwerf-Repo. Kein Docker, kein Netz.
# Aufbau gemeinsam in sprint_evidence_test_lib.ps1; Schwester-Tests: sprint_evidence_test.ps1, _plan.ps1, _list.ps1.
# Usage: .\scripts\dev\sprint_evidence_test_prior_round.ps1 [-ProcessFile <datei>]   Exit-Code = Anzahl roter Faelle.
param([string]$ProcessFile)
. (Join-Path $PSScriptRoot 'sprint_evidence_test_lib.ps1')
Clear-GitEnvironment
try {
    . $InitSandbox
    # Die Liste der Leitung (Backlog) mit dem Eintrag, den die Faelle unten setzen.
    $backlog = Join-Path $sandbox '.local\BACKLOG.md'
    New-Item -ItemType Directory -Force (Split-Path $backlog) | Out-Null
    [IO.File]::WriteAllText($backlog, "- [Fund, eilig] 2030-01-10 | paket-s7-li | Leitfaden Satz veraltet erfunden`n", $Utf8)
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

    # Trennung nach Stand der Liste: Nur der Eintrag, der am Stand dieses Belegs haengt, zaehlt zu "diese Runde"; ein Eintrag einer Vorrunde nicht.
    $wt = New-Case 'tr' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a tr 1`n" }
    $tr1 = Get-Head $wt; $tr112 = $tr1.Substring(0, 12)
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'tr' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $tr1 @("- code-check · $($Guide):1 · Alt eins · kürzen", "- code-check · $($Guide):2 · Alt zwei · kürzen", "- code-check · $($Guide):3 · Alt drei · kürzen") 3)
    $r = Invoke-Defer 'tr' "$tr112/1" -Entry 'Satz veraltet erfunden'
    if ($r.Code -ne 0) { throw "Aufbau tr: $($r.Out)" }
    $null = Add-Commit $wt @{ $TA = "# a tr 2`n" }
    $tr2 = Get-Head $wt; $tr212 = $tr2.Substring(0, 12)
    $trRep = New-FindingReport $tr2 @("- code-check · $($Guide):4 · Neu eins · kürzen", "- code-check · $($Guide):5 · Neu zwei · kürzen") 2
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'tr' -Check 'code' -RepoDir $wt -ReportFile $trRep
    [IO.File]::AppendAllText($backlog, "- [Fund] 2030-01-11 | paket-s7-li | Leitfaden zweiter erfundener Eintrag`n", $Utf8)
    $r = Invoke-Defer 'tr' "$tr212/1" -Entry 'zweiter erfundener Eintrag'
    if ($r.Code -ne 0) { throw "Aufbau tr: $($r.Out)" }
    $r = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'tr', '-Pruefung', 'code', '-Bericht', $trRep, '-MainRoot', $sandbox) $wt
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'offen 5' -and $r.Out -match '2 Funde stehen auf der Liste' -and $r.Out -match '3 Funde ohne Entscheid \(diese Runde 1, aus Vorrunden 2\)') 'output_split_by_state_of_list_this_round_and_prior_rounds'
    if ($r.Code -ne 0 -or $r.Out -notmatch 'diese Runde 1, aus Vorrunden 2') { Write-Host "         $($r.Out)" }
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_evidence_test_prior_round: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_evidence_test_prior_round: gruen' -ForegroundColor Green }
exit $script:failed
