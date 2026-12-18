#Requires -Version 7.6
# sprint_evidence_test_list.ps1 -- prueft "Auf der Liste": Die Leitung schliesst Funde ausserhalb der Brief-Dateien mit Grund und Backlog-Eintrag
# (scripts/dev/sprint_evidence.ps1 -Defer, Get-SprintListed, Save-SprintDeferral in scripts/lib/sprint_evidence.ps1), samt Anfrage-Text,
# Bericht und Tagebuch-Zeile; dazu die Ausgabe, wenn die Liste sich nicht lesen laesst (Beleg steht trotzdem). Wegwerf-Repo, kein Docker, kein Netz.
# Aufbau gemeinsam in sprint_evidence_test_lib.ps1; Schwester-Tests: sprint_evidence_test.ps1, _plan.ps1, _prior_round.ps1.
# Usage: .\scripts\dev\sprint_evidence_test_list.ps1 [-ProcessFile <datei>]   Exit-Code = Anzahl roter Faelle.
param([string]$ProcessFile)
. (Join-Path $PSScriptRoot 'sprint_evidence_test_lib.ps1')
Clear-GitEnvironment
try {
    . $InitSandbox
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

    # Nicht lesbare Liste (scripts/dev/sprint_evidence.ps1, Hinweis im catch): Der Beleg steht, die Ausgabe sagt es und zaehlt ohne die Liste, Exit 0.
    # Das Skript liest die Liste im selben Lauf zweimal: beim Schreiben des Belegs (scheitert dort hart) und danach fuer die Zahlen. Zwischen beiden
    # schreibt es die Tagebuch-Zeile unter dem benannten Mutex der Tagebuch-Datei: Haelt der Test ihn, wartet das Skript dort, bis der Beleg da ist
    # und der Test die Liste gesperrt hat (FileShare.None); danach gibt er den Mutex frei.
    $wt = New-Case 'ul' @('scripts/dev/tool_*.ps1')
    $null = Add-Commit $wt @{ $TA = "# a ul 1`n" }
    $ul1 = Get-Head $wt; $ul112 = $ul1.Substring(0, 12)
    [IO.File]::WriteAllText($backlog, "$bl1`n", $Utf8)
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'ul' -Check 'code' -RepoDir $wt -ReportFile (New-FindingReport $ul1 @("- code-check · $($Guide):2 · Satz veraltet · Satz kürzen", "- code-check · $($Guide):3 · zweiter · kürzen") 2)
    $r = Invoke-Defer 'ul' "$ul112/1"
    if ($r.Code -ne 0) { throw "Aufbau ul: $($r.Out)" }
    $null = Add-Commit $wt @{ $TA = "# a ul 2`n" }
    $ul2 = Get-Head $wt
    $ulRep = New-FindingReport $ul2 @("- code-check · $($Guide):4 · neu · kürzen") 1
    $ulJson = Get-EvidenceFile 'ul' "code-$ul2"
    $mutex = [System.Threading.Mutex]::new($false, (Get-SprintLockName $diary))
    $held = $false; $lock = $null; $ulProc = $null; $ulOut = ''; $ulCode = -1
    try {
        $held = $mutex.WaitOne(10000)
        $psi = [System.Diagnostics.ProcessStartInfo]::new($Exe)
        foreach ($a in @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $PSScriptRoot 'sprint_evidence.ps1'), '-Sprint', $S, '-Paket', 'ul', '-Pruefung', 'code', '-Bericht', $ulRep, '-MainRoot', $sandbox)) { $psi.ArgumentList.Add($a) }
        $psi.WorkingDirectory = $wt; $psi.UseShellExecute = $false; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $ulProc = [System.Diagnostics.Process]::Start($psi)
        $outTask = $ulProc.StandardOutput.ReadToEndAsync(); $errTask = $ulProc.StandardError.ReadToEndAsync()
        $until = [DateTime]::UtcNow.AddSeconds(25)
        while ($held -and -not [IO.File]::Exists($ulJson) -and -not $ulProc.HasExited -and [DateTime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 5 }
        if ($held -and [IO.File]::Exists($ulJson)) { $lock = [IO.File]::Open($backlog, [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::None) }
        if ($held) { $mutex.ReleaseMutex(); $held = $false }
        if (-not $ulProc.WaitForExit(60000)) { $ulProc.Kill() }
        $ulOut = $outTask.Result + $errTask.Result; $ulCode = $ulProc.ExitCode
    } finally {
        if ($lock) { $lock.Dispose() }
        if ($held) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
        if ($ulProc) { $ulProc.Dispose() }
    }
    # Gegenprobe im selben Fall: Ist die Liste wieder lesbar, steht der Hinweis nicht da und der Eintrag der Vorrunde zaehlt.
    $again = Invoke-Cli 'sprint_evidence' @('-Sprint', $S, '-Paket', 'ul', '-Pruefung', 'code', '-Bericht', $ulRep, '-MainRoot', $sandbox) $wt
    Assert-That ($null -ne $lock -and $ulCode -eq 0 -and $ulOut -match 'Beleg code' -and $ulOut -match 'Hinweis: Die Liste liess sich nicht lesen' -and $ulOut -match 'die Zahlen unten zaehlen sie nicht mit' -and $ulOut -match '3 Funde ohne Entscheid \(diese Runde 1, aus Vorrunden 2\)' -and $ulOut -notmatch 'stehen auf der Liste' -and [IO.File]::Exists($ulJson) -and $again.Out -notmatch 'Hinweis: Die Liste' -and $again.Out -match '1 Funde stehen auf der Liste' -and $again.Out -match '2 Funde ohne Entscheid \(diese Runde 1, aus Vorrunden 1\)') 'list_unreadable_proof_stays_hint_exit_zero'
    if ($ulCode -ne 0 -or $ulOut -notmatch 'Hinweis: Die Liste' -or $again.Out -match 'Hinweis: Die Liste') { Write-Host "         Exit $ulCode; $ulOut; danach: $($again.Out)" }
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_evidence_test_list: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_evidence_test_list: gruen' -ForegroundColor Green }
exit $script:failed
