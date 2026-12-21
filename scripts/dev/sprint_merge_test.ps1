#Requires -Version 7.6
# sprint_merge_test.ps1 -- prueft scripts/dev/sprint_merge.ps1 (Anfrage nach main vorbereiten) in einem Wegwerf-Repo als
# Haupt-Checkout: angemeldete erfundene Leitung, Register und Briefe ueber scripts/lib/sprint_start.ps1, Belege ueber
# scripts/lib/sprint_evidence.ps1, Messung mit -NoFetch; ein lokales nacktes Repo steht fuer origin. Kein Docker, kein Netz.
# Usage: .\scripts\dev\sprint_merge_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
. (Join-Path $PSScriptRoot '..\lib\merge_record.ps1')
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Exe = (Get-Process -Id $PID).Path
$Lead = 'local_aaaa0001'; $S = 's7'
$TA = 'scripts/dev/tool_a.ps1'; $TB = 'scripts/dev/tool_b.ps1'  # lint-ignore: erfundene Pfade
$Files = @('scripts/dev/tool_*.ps1')

# stderr getrennt: Mit 2>&1 kaemen stdout und stderr in keiner festen Reihenfolge an. Out = stdout, danach stderr.
function Invoke-Prepare([string]$P, [string[]]$More = @(), [string]$Session = $Lead, [switch]$Fetch) {
    $a = @('-Sprint', $S, '-Package', $P, '-MainRoot', $sandbox, '-SessionId', $Session) + $(if (-not $Fetch) { @('-NoFetch') } else { @() }) + $More
    $errFile = Join-Path $root 'merge_stderr.txt'
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'sprint_merge.ps1') @a 2> $errFile | Out-String
    $code = $LASTEXITCODE
    $err = if (Test-Path -LiteralPath $errFile) { [IO.File]::ReadAllText($errFile, $Utf8) } else { '' }
    return @{ Out = $out + $err; Code = $code }
}
function Get-Head([string]$Dir, [string]$Ref = 'HEAD') { return "$(& git -C $Dir rev-parse $Ref)".Trim() }
function Add-Commit([string]$Wt, [string]$Rel, [string]$Text) {
    $p = Join-Path $Wt $Rel
    New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null
    [IO.File]::WriteAllText($p, $Text, $Utf8)
    Invoke-SandboxGit @('add', '-A') -Dir $Wt; Invoke-SandboxGit @('commit', '-q', '-m', 'aenderung') -Dir $Wt
    return (Get-Head $Wt)
}
function New-Report([string]$Stand) {
    $f = Join-Path $root ('rep-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.md')
    [IO.File]::WriteAllText($f, "Ergebnis der Prüfung (erfunden)`nStand: $Stand`nFunde: 0`nAbgelehnt: 0`n", $Utf8)
    return $f
}
function New-LineReport([string]$Stand, [string[]]$Lines, [int]$Funde, [int]$Vor = 0) {
    $f = Join-Path $root ('rep-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.md')
    [IO.File]::WriteAllText($f, "Stand: $Stand`nFunde: $Funde`nAbgelehnt: 0`n$(if ($Vor) { "Abgelehnt aus Vorrunde: $Vor`n" })Meldungen:`n$($Lines -join "`n")`n", $Utf8)
    return $f
}
# Paket bis "laeuft" mit Zweig im Register; -NoBranch laesst es auf "belegt" (Eintrag ohne Zweig).
function New-Package([string]$P, [switch]$NoBranch) {
    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket $P -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files $Files -ProcessFile $proc
    $slot = Add-SprintSlot -MainRoot $sandbox -SessionId $Lead -Paket $P -ProcessFile $proc -InUse @()
    $wt = Join-Path $root "wt-$P"
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', "feat/$P", $wt, $slot.Entry.start.commit)
    if (-not $NoBranch) { $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket $P -State 'laeuft' -Id ('local_cccc' + (Get-Random -Minimum 1000 -Maximum 9999)) -Branch "feat/$P" }
    # Plan und Beleg der kurzen Pruefung Plan liegen da, damit die Punkte plan und beleg plan der Pruefung vor der Anfrage gruen sind.
    $planFile = Join-Path $root "plan-$P.md"
    [IO.File]::WriteAllText($planFile, "Kleiner Plan (erfunden).`nVorhandenes: nichts gefunden in scripts/lib`nFällt zuerst weg: nichts`nKosten: keine`nAbweichung: keine`n", $Utf8)
    $sha = (Save-SprintPlan $sandbox $S $P $planFile).Sha
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket $P -Check 'plan' -ReportFile (New-Report $sha.Substring(0, 12))
    return $wt
}
function Add-CodeEvidence([string]$P, [string]$Wt) {
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket $P -Check 'code' -ReportFile (New-Report (Get-Head $Wt)) -RepoDir $Wt
}
function Get-State([string]$P) { return "$(@((Read-SprintRegister $sandbox $S).pakete | Where-Object paket -EQ $P)[0].state)" }
function Get-PrepRows([string]$P) {
    $f = Get-JournalPath $sandbox
    if (-not [IO.File]::Exists($f)) { return @() }
    return @([IO.File]::ReadAllText($f, $Utf8).Split([char]10) | Where-Object { $_ -cmatch "^- .+ \| Einspielen \| $S-$P [0-9a-f]{12} \| .+ \| [0-9a-f]{12}\z" })
}
function Get-SeriesKeys {
    $f = Join-Path $sandbox '.local\tempo\series.jsonl'
    if (-not [IO.File]::Exists($f)) { return @() }
    return @([IO.File]::ReadAllLines($f, $Utf8) | Where-Object { $_.Trim() } | ForEach-Object { $o = $_ | ConvertFrom-Json; if ($o.kind -eq 'package') { "$($o.key)" } })
}

Clear-GitEnvironment
$root = Join-Path ([IO.Path]::GetTempPath()) ('sprint_merge_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sandbox = Join-Path $root 'main'
New-Item -ItemType Directory -Force $sandbox | Out-Null
try {
    Initialize-GitSandbox $sandbox
    foreach ($kv in @(@('user.name', 'Test'), @('user.email', 'test@example.com'))) { & git -C $sandbox config $kv[0] $kv[1] }
    Write-SandboxFile '.gitignore' ".claude/`n.env`n.local/`n"
    Write-SandboxFile 'README.md' "erfunden`n"
    $def = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\config\process.json'), $Utf8) | ConvertFrom-Json -DateKind String
    $def.limits.max_sessions = 4
    Write-SandboxFile 'config/process.json' ($def | ConvertTo-Json -Depth 30)
    Write-SandboxFile $TA "# a`n"; Write-SandboxFile $TB "# b`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'start')
    $proc = Join-Path $sandbox 'config\process.json'
    Write-SandboxFile '.claude/plans/leitung-stand.md' "# Stand (erfunden)`nSprint: S7`nSprint-Start: 2030-01-10 10:00`n"
    Write-SandboxFile '.env' "TEST_HARNESS_SECRET=erfunden-0007`n"
    $null = Register-SprintLead $sandbox $Lead $S
    $wordingFile = Join-Path $root 'wort.md'; [IO.File]::WriteAllText($wordingFile, "Baue es.`n", $Utf8)
    $taskFile = Join-Path $root 'auf.md'; [IO.File]::WriteAllText($taskFile, "Aufgabe X.`n", $Utf8)

    $wtP1 = New-Package 'p1'; $null = Add-Commit $wtP1 $TA "# a von p1`n"; Add-CodeEvidence 'p1' $wtP1
    $wtC2 = New-Package 'c2'; $null = Add-Commit $wtC2 $TB "# b von c2`n"; Add-CodeEvidence 'c2' $wtC2
    $wtRot = New-Package 'rot'; $null = Add-Commit $wtRot $TB "# b ohne Beleg`n"
    $mainStart = Get-Head $sandbox 'refs/heads/main'
    $p1Head = Get-Head $sandbox 'refs/heads/feat/p1'
    $noRecord = { param($P, $H) -not (Test-MergeRecord $sandbox $H 'main') -and -not @(Get-PrepRows $P).Count }

    $r = Invoke-Prepare 'p1' @() 'local_bbbb0002'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'nicht als Sprint-Leitung angemeldet' -and (& $noRecord 'p1' $p1Head) -and (Get-State 'p1') -eq 'laeuft') 'nur_leitung'

    $rotHead = Get-Head $sandbox 'refs/heads/feat/rot'
    $r = Invoke-Prepare 'rot'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT\s+beleg code' -and $r.Out -match 'Keine Anfrage vorbereitet' -and (& $noRecord 'rot' $rotHead) -and (Get-State 'rot') -eq 'laeuft') 'pruefung_rot_kein_beleg_keine_zeile'

    $r = Invoke-Prepare 'p1' @('-Branch', 'feat/c2')
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT\s+zweig: geprüft würde feat/c2, im Register steht feat/p1') 'anderer_zweig_abgelehnt'

    # Sauber, Zweig aus dem Register: Beleg mit Ziel main, eine Zeile, Platz frei, Messpunkt, nichts zusammengefuehrt.
    $r = Invoke-Prepare 'p1'
    $rows = @(Get-PrepRows 'p1')
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'OK\s+main' -and $r.Out -match "Anfrage vorbereitet: feat/p1 bei $p1Head, nichts zusammengeführt") 'sauber_exit0'
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }
    $rec = Read-SprintJson (Get-MergeRecordPath $sandbox $S 'p1' $p1Head)
    Assert-That ((Test-MergeRecord $sandbox $p1Head 'main') -and $rec.target -ceq 'main' -and $rec.main -ceq $mainStart -and $rec.zweig -ceq 'feat/p1') 'sauber_beleg_ziel_main_mit_kopf_von_main'
    Assert-That ($rows.Count -eq 1 -and $rows[0] -cmatch "\| Einspielen \| $S-p1 $($p1Head.Substring(0, 12)) \| Anfrage nach main vorbereitet: feat/p1, geprüft gegen main $($mainStart.Substring(0, 12)) \| ") 'sauber_eine_tagebuch_zeile'
    Assert-That (-not @((Test-Journal $sandbox).Findings | Where-Object { $_.Kind -in 'form', 'kette' }).Count) 'tagebuch_kette_heil'
    Assert-That ((Get-State 'p1') -eq 'fertig') 'sauber_platz_fertig'
    # Der Messpunkt eines Pakets entsteht erst, wenn sein Stand in main steckt (unten nach dem Einspielen von p1).
    Assert-That ($r.Out -match 'Messpunkt: sprint_end_numbers\.ps1 Exit [0-9]' -and -not ((Get-SeriesKeys) -contains "$S-p1")) 'sauber_messung_gelaufen_noch_kein_punkt'
    Assert-That ($r.Out -match "Nachschau $S-p1: .+ Arbeitszeit ohne Warten auf das Ja zum Plan, .+; Kontingent: meldet die Leitung") 'sauber_nachschau_zeile_des_pakets'
    Assert-That ((Get-Head $sandbox 'refs/heads/main') -eq $mainStart -and $p1Head -ne $mainStart) 'sauber_kein_merge'
    $ok = ($r.Out -match '1\. Hochladen \(nach Datenschutz-Prüfung und Stempel\): \.\\scripts\\dev\\push_branch\.ps1 -Branch feat/p1' -and
        $r.Out -match '2\. Anfrage nach main öffnen .*gh pr create --base main --head feat/p1' -and
        $r.Out -match "3\. Nach grünen Läufen und dem Ja des Owners: \.\\scripts\\dev\\pr_merge\.ps1 -Pr <Nummer der Anfrage> -Head $p1Head")
    Assert-That $ok 'sauber_nennt_hochladen_anfrage_und_pr_merge'
    $body = Join-Path $sandbox ".claude\sprint\belege\$S\p1\request-$($p1Head.Substring(0, 12)).md"
    Assert-That ((Test-Path -LiteralPath $body) -and ([IO.File]::ReadAllText($body, $Utf8)) -match '^Auf der Liste: 0 ' -and $r.Out.Contains("--body-file $body")) 'sauber_anfrage_text_mit_liste_null_und_body_file'

    Assert-That (([IO.File]::ReadAllText($body, $Utf8)) -match '(?m)^Abgelehnt aus Vorrunde: 0 ' -and $r.Out -match 'Text der Anfrage: .+\(Auf der Liste: 0 .+ \| Abgelehnt aus Vorrunde: 0 ') 'sauber_anfrage_text_nennt_vorrunde_null_auch_im_ablauf'
    # Nachstellung und Faelle stehen im Text der Anfrage und im Ablauf, auch fuer einen Brief vor der Regel.
    Assert-That (([IO.File]::ReadAllText($body, $Utf8)) -match '(?m)^Nachstellung: ' -and ([IO.File]::ReadAllText($body, $Utf8)) -match '(?m)^Fälle gelaufen: 0 ' -and $r.Out -match 'Text der Anfrage: .+ \| Nachstellung: .+ \| Fälle gelaufen: 0 ') 'sauber_anfrage_text_nennt_nachstellung_und_faelle'

    $r = Invoke-Prepare 'p1'
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Zeile stand schon da' -and @(Get-PrepRows 'p1').Count -eq 1 -and (Get-State 'p1') -eq 'fertig') 'zweiter_aufruf_nichts_doppelt'

    # p1 kommt nach main (steht fuer das Einspielen der Anfrage bei GitHub): Punkt main fuer c2 rot, kein Beleg; nach dem
    # Hereinholen gruen (Dateien von main zaehlen nicht zur Anfrage), und die Messung legt den Punkt von p1 an.
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', 'Merge feat/p1', 'feat/p1')
    $c2Head = Get-Head $sandbox 'refs/heads/feat/c2'
    $r = Invoke-Prepare 'c2'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT\s+main: feat/c2 enthält den Kopf von main' -and $r.Out -match 'git merge origin/main' -and (& $noRecord 'c2' $c2Head) -and (Get-State 'c2') -eq 'laeuft') 'main_rot_ohne_kopf_von_main'
    Invoke-SandboxGit @('merge', '-q', '--no-edit', 'main') -Dir $wtC2
    $c2Head = Get-Head $wtC2
    $r = Invoke-Prepare 'c2'
    Assert-That ($r.Code -eq 0 -and (Test-MergeRecord $sandbox $c2Head 'main') -and @(Get-PrepRows 'c2').Count -eq 1) 'main_hereingeholt_gruen_mit_beleg'
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }
    $ok = ((Get-SeriesKeys) -contains "$S-p1"); Assert-That $ok 'messpunkt_nach_dem_einspielen_in_main'
    if (-not $ok) { Write-Host "         $(@($r.Out -split "`r?`n" | Where-Object { $_ -match 'Pakete|Messpunkt|FEHLER|unvollst' }) -join ' | ')" }

    # Zweig fehlt im Register (Eintrag ohne laeuft): ohne -Branch abgelehnt, mit -Branch vorbereitet.
    $wtN = New-Package 'nb' -NoBranch; $null = Add-Commit $wtN $TB "# b von nb`n"; Add-CodeEvidence 'nb' $wtN
    $r = Invoke-Prepare 'nb'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Zweig fehlt im Register' -and $r.Out -match '-Branch') 'ohne_register_zweig_abgelehnt'
    $r = Invoke-Prepare 'nb' @('-Branch', 'feat/nb')
    Assert-That ($r.Code -eq 0 -and @(Get-PrepRows 'nb').Count -eq 1 -and (Get-State 'nb') -eq 'fertig') 'mit_branch_vorbereitet'

    # Fund einer Vorrunde mit Grund abgelehnt: Runde 1 meldet zwei offene Funde, Runde 2 lehnt sie als Verweise ab; die Zahl steht im Text der Anfrage.
    $wtVm = New-Package 'vm'; $null = Add-Commit $wtVm $TB "# b von vm 1`n"
    $vm1 = Get-Head $wtVm
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vm' -Check 'code' -ReportFile (New-LineReport $vm1 @("- code-check · $($TB):1 · Fund eins · beheben", "- code-check · $($TB):2 · Fund zwei · beheben") 2) -RepoDir $wtVm
    $null = Add-Commit $wtVm $TB "# b von vm 2`n"
    $vm2 = Get-Head $wtVm
    $r = Invoke-Prepare 'vm'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT\s+beleg code: letzter Beleg|ABGELEHNT\s+beleg code: kein Beleg') 'vorrunde_ohne_entscheid_keine_anfrage'
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'vm' -Check 'code' -ReportFile (New-LineReport $vm2 @("- code-check · $($TB):1 · Fund eins · beheben -> begründet aus Vorrunde $($vm1.Substring(0, 12))/1: eins ist Absicht", "- code-check · $($TB):2 · Fund zwei · beheben -> begründet aus Vorrunde $($vm1.Substring(0, 12))/2: zwei steht im Plan") 0 2) -RepoDir $wtVm
    $r = Invoke-Prepare 'vm'
    $vmBody = Join-Path $sandbox ".claude\sprint\belege\$S\vm\request-$($vm2.Substring(0, 12)).md"
    $vmText = if (Test-Path -LiteralPath $vmBody) { [IO.File]::ReadAllText($vmBody, $Utf8) } else { '' }
    Assert-That ($r.Code -eq 0 -and $vmText -match '(?m)^Auf der Liste: 0 ' -and $vmText -match '(?m)^Abgelehnt aus Vorrunde: 2 ' -and $r.Out -match 'Text der Anfrage: .+\(Auf der Liste: 0 .+ \| Abgelehnt aus Vorrunde: 2 ') 'vorrunde_zahl_im_text_der_anfrage_und_im_ablauf'
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }

    # Abgeschnittener Aufruf: Select-Object -First beendet das Skript still an der naechsten Ausgabezeile.
    $wtAb = New-Package 'ab'; $null = Add-Commit $wtAb $TB "# b von ab`n"; Add-CodeEvidence 'ab' $wtAb
    $abHead = Get-Head $wtAb
    $cmd = "& '$(Join-Path $PSScriptRoot 'sprint_merge.ps1')' -Sprint $S -Package ab -MainRoot '$sandbox' -SessionId $Lead -NoFetch | Where-Object { `$_ -match '^Tagebuch:' } | Select-Object -First 1"
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -Command $cmd 2>&1 | Out-String
    $abBody = Join-Path $sandbox ".claude\sprint\belege\$S\ab\request-$($abHead.Substring(0, 12)).md"
    Assert-That ($out -match 'Tagebuch:' -and @(Get-PrepRows 'ab').Count -eq 1 -and (Get-State 'ab') -eq 'fertig' -and
        (Test-Path -LiteralPath $abBody) -and (Test-MergeRecord $sandbox $abHead 'main')) 'abgeschnittener_aufruf_alle_schritte'

    # Ein Schritt scheitert mitten im Ablauf (Ordner am Ort der request-Datei): nennt das Fehlende, Wiederholung holt nach.
    $wtFf = New-Package 'ff'; $null = Add-Commit $wtFf $TB "# b von ff`n"; Add-CodeEvidence 'ff' $wtFf
    $ffHead = Get-Head $wtFf
    $ffBody = Join-Path $sandbox ".claude\sprint\belege\$S\ff\request-$($ffHead.Substring(0, 12)).md"
    New-Item -ItemType Directory -Force $ffBody | Out-Null
    $r = Invoke-Prepare 'ff' @('-Branch', 'feat/ff')
    Assert-That ($r.Code -eq 2 -and $r.Out -match 'Es fehlt: Text der Anfrage, Messpunkt\.' -and
        $r.Out -match 'Nachholen[^\r\n]*\.\\scripts\\dev\\sprint_merge\.ps1 -Sprint s7 -Package ff -Branch feat/ff -NoFetch') 'schritt_scheitert_nennt_fehlendes_und_befehl'
    if ($r.Code -ne 2) { Write-Host "         $($r.Out)" }
    Remove-Item -LiteralPath $ffBody -Recurse -Force
    Remove-Item -LiteralPath "$ffBody.tmp" -Force -ErrorAction SilentlyContinue
    $r = Invoke-Prepare 'ff' @('-Branch', 'feat/ff')
    Assert-That ($r.Code -eq 0 -and $r.Out -notmatch 'Es fehlt:' -and @(Get-PrepRows 'ff').Count -eq 1 -and
        (Test-Path -LiteralPath $ffBody -PathType Leaf) -and (Test-MergeRecord $sandbox $ffHead 'main')) 'wiederholung_holt_alles_nach'

    # Zweig ohne Commits ausserhalb von main: keine Anfrage noetig.
    $null = New-Package 'leer'
    $r = Invoke-Prepare 'leer'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'nichts, was nicht schon in main' -and -not @(Get-PrepRows 'leer').Count -and (Get-State 'leer') -eq 'laeuft') 'leerer_zweig_abgelehnt'
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'leer' -State 'fertig'
    # Nur main hereingeholt (Merge-Commit, sonst nichts): ebenso keine eigene Arbeit.
    $wtNm = New-Package 'nm'
    $null = Add-Commit $sandbox 'docs/main_weiter.md' "main weiter`n"  # lint-ignore: erfundener Pfad
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '--no-edit', 'main') -Dir $wtNm
    $r = Invoke-Prepare 'nm'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'nichts, was nicht schon in main' -and -not @(Get-PrepRows 'nm').Count -and (Get-State 'nm') -eq 'laeuft') 'nur_main_hereingeholt_abgelehnt'
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'nm' -State 'fertig'
    # Eigene Arbeit nur im Merge-Commit (etwa eine Konfliktloesung): kein leerer Zweig.
    $wtMw = New-Package 'mw'
    $null = Add-Commit $sandbox 'docs/main_weiter2.md' "main weiter`n"  # lint-ignore: erfundener Pfad
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '--no-commit', 'main') -Dir $wtMw
    [IO.File]::WriteAllText((Join-Path $wtMw $TA), "# a, im Merge geloest`n", $Utf8)
    Invoke-SandboxGit @('add', '-A') -Dir $wtMw; Invoke-SandboxGit @('commit', '-q', '-m', 'Merge main') -Dir $wtMw
    $r = Invoke-Prepare 'mw'
    Assert-That ($r.Code -ne 2 -and $r.Out -notmatch 'nichts, was nicht schon in main' -and $r.Out -match 'Prüfung vor dem Einspielen') 'arbeit_nur_im_merge_commit_kein_leerer_zweig'
    if ((Get-State 'mw') -ne 'fertig') { $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'mw' -State 'fertig' }

    $r = Invoke-Prepare 'p1' @('-Branch', 'feat/gibtsnicht')
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Zweig feat/gibtsnicht gibt es nicht' -and $r.Out -notmatch 'Prüfung vor dem Einspielen') 'zweig_gibt_es_nicht'
    $r = Invoke-Prepare 'gibtsnicht'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'steht nicht im Register') 'paket_unbekannt'
    $out = & $Exe -NoProfile -File (Join-Path $PSScriptRoot 'sprint_merge.ps1') -Sprint 's8' -Package 'p1' -MainRoot $sandbox -SessionId $Lead -NoFetch 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 1 -and $out -match 'führt Sprint s7') 'falscher_sprint'

    # origin: Ohne -NoFetch holt das Skript origin/main und prueft dagegen, auch wenn der lokale main hinterherhinkt.
    $bare = Join-Path $root 'origin.git'
    Invoke-SandboxGit @('clone', '-q', '--bare', $sandbox, $bare) -Dir $root
    Invoke-SandboxGit @('remote', 'add', 'origin', $bare)
    $wtO = New-Package 'og'; $null = Add-Commit $wtO 'scripts/dev/tool_o.ps1' "# o`n"; Add-CodeEvidence 'og' $wtO  # lint-ignore: erfundener Pfad
    $tmp = Join-Path $root 'origin-arbeit'
    Invoke-SandboxGit @('clone', '-q', $bare, $tmp) -Dir $root
    foreach ($kv in @(@('user.name', 'Test'), @('user.email', 'test@example.com'))) { & git -C $tmp config $kv[0] $kv[1] }
    $null = Add-Commit $tmp 'docs/bei_github.md' "nur bei GitHub`n"  # lint-ignore: erfundener Pfad
    Invoke-SandboxGit @('push', '-q', 'origin', 'HEAD:main') -Dir $tmp
    $ogHead = Get-Head $sandbox 'refs/heads/feat/og'
    $r = Invoke-Prepare 'og' -Fetch
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT\s+main: feat/og enthält den Kopf von main \([0-9a-f]{12}, refs/remotes/origin/main\)' -and (& $noRecord 'og' $ogHead)) 'holt_origin_main_und_prueft_dagegen'
    if ($r.Code -ne 1) { Write-Host "         $($r.Out)" }
    Invoke-SandboxGit @('remote', 'set-url', 'origin', (Join-Path $root 'gibtsnicht.git'))
    $r = Invoke-Prepare 'og' -Fetch
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'origin/main nicht geholt' -and (& $noRecord 'og' $ogHead)) 'holen_scheitert_abgelehnt'
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'og' -State 'fertig'
    Invoke-SandboxGit @('remote', 'remove', 'origin')

    # --- Sammel-Weg (config/process.json collect, hier ab s7): Pakete gehen per Merge in integ/s7, nicht einzeln nach main. ---
    $def.collect.from_sprint = 7
    Write-SandboxFile 'config/process.json' ($def | ConvertTo-Json -Depth 30)
    Invoke-SandboxGit @('commit', '-q', '-am', 'collect ab s7')
    $sentence = Join-Path $root 'satz.md'; [IO.File]::WriteAllText($sentence, "Heute geht es einzeln → künftig gesammelt.`n", $Utf8)
    $noArrow = Join-Path $root 'ohne.md'; [IO.File]::WriteAllText($noArrow, "Nur ein Satz.`n", $Utf8)
    $hooks = Join-Path $sandbox '.git\hooks'
    $setHook = { param($Name, $Body) if ($Body) { [IO.File]::WriteAllText((Join-Path $hooks $Name), "#!/bin/sh`n$Body`n", $Utf8) } else { Remove-Item -LiteralPath (Join-Path $hooks $Name) -Force -ErrorAction SilentlyContinue } }
    $tip = { param($B) "$(& git -C $sandbox rev-parse --verify --quiet "refs/heads/$B" 2>$null)".Trim() }
    $trailers = { param($B) @((& git -C $sandbox log --first-parent --reverse --format=%B "$B" '^main') -join "`n" | Select-String -AllMatches -Pattern '(?m)^Collect-Package: s7-(\S+) ' | ForEach-Object { $_.Matches } | ForEach-Object { $_.Groups[1].Value }) }
    $hasFile = { param($B, $F) $null = & git -C $sandbox cat-file -e "${B}:$F" 2>$null; $LASTEXITCODE -eq 0 }
    $newPkg = { param($P, $F) $w = New-Package $P; $null = Add-Commit $w $F "# $P`n"; Add-CodeEvidence $P $w; $w }
    # Rueckweg: Pakete gehen auch ab from_sprint ohne Sammel-Zweig einzeln nach main (-Ahead), alles wie vor collect.
    foreach ($v in 'w1', 'w2') {
        $wv = & $newPkg $v "scripts/dev/tool_$v.ps1"  # lint-ignore: erfundener Pfad
        $r = Invoke-Prepare $v @('-Ahead')
        Assert-That ($r.Code -eq 0 -and (Test-MergeRecord $sandbox (Get-Head $wv) 'main') -and -not (& $tip 'integ/s7') -and $r.Out -match "gh pr create --base main --head feat/$v") "rueckweg_voraus_ohne_sammel_$v"
    }
    $wtQ1 = & $newPkg 'q1' 'scripts/dev/tool_q1.ps1'  # lint-ignore: erfundener Pfad
    $q1Head = Get-Head $wtQ1
    $r = Invoke-Prepare 'q1'
    Assert-That ($r.Code -eq 1 -and $r.Out -match '-Text <datei> mit dem Satz heute → künftig' -and -not (& $tip 'integ/s7')) 'sammel_ohne_text_abgelehnt'
    $r = Invoke-Prepare 'q1' @('-Text', $noArrow)
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Zeile heute → künftig' -and -not (& $tip 'integ/s7')) 'sammel_text_ohne_pfeil_abgelehnt'
    $r = Invoke-Prepare 'q1' @('-Text', $sentence, '-Ahead')
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'nicht beides' -and -not (& $tip 'integ/s7')) 'text_und_voraus_abgelehnt'
    $mainNow = Get-Head $sandbox 'refs/heads/main'
    $r = Invoke-Prepare 'q1' @('-Text', $sentence)
    $ev = Read-SprintJson (Join-Path $sandbox ".claude\sprint\belege\$S\q1\collect-$($q1Head.Substring(0, 12)).json")
    $ok = ($r.Code -eq 0 -and (& $tip 'integ/s7') -and (& $trailers 'integ/s7') -ceq 'q1' -and $ev.head -ceq $q1Head -and $ev.collect_branch -ceq 'integ/s7' -and
        (Test-Path -LiteralPath (Join-Path $sandbox ".claude\sprint\belege\$S\q1\collect-text-$($q1Head.Substring(0, 12)).md")) -and -not (Test-MergeRecord $sandbox $q1Head 'main') -and
        (Get-Head $sandbox 'refs/heads/main') -eq $mainNow -and (Get-State 'q1') -eq 'fertig' -and @(Get-PrepRows 'q1').Count -eq 1 -and @(Get-PrepRows 'q1')[0] -match 'in den Sammel-Zweig integ/s7 eingespielt: feat/q1')
    Assert-That $ok 'sammel_eingespielt_beleg_text_zeile_kein_main'
    if (-not $ok) { Write-Host "         $($r.Out)" }
    Assert-That ($r.Out -match 'push_branch\.ps1 -Branch integ/s7' -and $r.Out -match '-Rebuild -Without q1') 'sammel_nennt_hochladen_und_neu_aufbau'
    $s7 = & $tip 'integ/s7'
    $r = Invoke-Prepare 'q1' @('-Text', $sentence)
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'steckt schon in integ/s7' -and (& $tip 'integ/s7') -eq $s7 -and @(Get-PrepRows 'q1').Count -eq 1) 'sammel_zweiter_aufruf_nichts_doppelt'
    $wtQ2 = & $newPkg 'q2' 'scripts/dev/tool_q2.ps1'  # lint-ignore: erfundener Pfad
    $r = Invoke-Prepare 'q2' @('-Text', $sentence)
    Assert-That ($r.Code -eq 0 -and ((& $trailers 'integ/s7') -join ',') -ceq 'q1,q2') 'sammel_zweites_paket'

    # Voraus (Paket, auf das andere warten): alter Weg mit Beleg Ziel main; danach ist main weiter, und der Sammel-Zweig wird neu gebaut.
    $wtQ6 = & $newPkg 'q6' 'scripts/dev/tool_q6.ps1'  # lint-ignore: erfundener Pfad
    $wtV1 = & $newPkg 'v1' 'scripts/dev/tool_v1.ps1'  # lint-ignore: erfundener Pfad
    $v1Head = Get-Head $wtV1
    $r = Invoke-Prepare 'v1' @('-Ahead')
    Assert-That ($r.Code -eq 0 -and (Test-MergeRecord $sandbox $v1Head 'main') -and @(Get-PrepRows 'v1')[0] -match 'Anfrage nach main vorbereitet' -and $r.Out -match 'Sammel-Zweig auf dem neuen main neu aufbauen: .+-Rebuild') 'voraus_alter_weg_beleg_ziel_main'
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', 'Merge feat/v1', 'feat/v1')
    $out = & $Exe -NoProfile -File (Join-Path $PSScriptRoot 'sprint_merge_check.ps1') -Sprint $S -Final -MainRoot $sandbox 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 1 -and $out -match 'ABGELEHNT\s+main: integ/s7 enthält den Kopf von main .+-Rebuild') 'sammel_ohne_neuen_main_rot_nennt_neu'
    if ($out -notmatch 'ABGELEHNT\s+main') { Write-Host "         $out" }
    $r = Invoke-Prepare 'q6' @('-Text', $sentence)
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT\s+main' -and -not ((& $trailers 'integ/s7') -contains 'q6')) 'abhaengig_alter_abzweig_rot_main'
    Invoke-SandboxGit @('merge', '-q', '--no-edit', 'main') -Dir $wtQ6; Add-CodeEvidence 'q6' $wtQ6
    $r = Invoke-Prepare 'q6' @('-Text', $sentence)
    Assert-That ($r.Code -eq 0 -and ((& $trailers 'integ/s7') -join ',') -ceq 'q1,q2,q6') 'abhaengig_main_hereingeholt_gruen'
    $s7 = & $tip 'integ/s7'
    $r = Invoke-Prepare '' @('-Rebuild')
    Assert-That ($r.Code -eq 0 -and (Test-SprintAncestor $sandbox (Get-Head $sandbox 'refs/heads/main') (& $tip 'integ/s7-2')) -and ((& $trailers 'integ/s7-2') -join ',') -ceq 'q1,q2,q6' -and (& $tip 'integ/s7') -eq $s7) 'neu_auf_neuem_main'
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }

    # Haken nach dem Merge: erzeugte Datei kommt per --amend in denselben Merge; lehnt ein Haken den Nachtrag ab, bleibt der Zweig.
    # q3 zweigt erst nach dem vorausgegangenen v1 ab (Paket auf dem neuen main): wird gruen eingespielt.
    & $setHook 'post-merge' 'echo "# erzeugt $$" > scripts/dev/tool_gen.ps1'
    $wtQ3 = & $newPkg 'q3' 'scripts/dev/tool_q3.ps1'  # lint-ignore: erfundener Pfad
    $r = Invoke-Prepare 'q3' @('-Text', $sentence)
    $t3 = & $tip 'integ/s7-2'
    $collectDir = Join-Path $sandbox '.claude\worktrees\lead-collect'
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Nachtrag der Haken im selben Merge: scripts/dev/tool_gen\.ps1' -and (& $hasFile $t3 'scripts/dev/tool_gen.ps1') -and @((& git -C $sandbox rev-list --parents -n 1 $t3) -split ' ').Count -eq 3 -and -not @(& git -C $collectDir status --porcelain).Count) 'nachtrag_im_selben_merge'  # lint-ignore: erfundener Pfad
    $wtQ4 = & $newPkg 'q4' 'scripts/dev/tool_q4.ps1'  # lint-ignore: erfundener Pfad
    & $setHook 'pre-commit' 'exit 1'
    $q4Head = Get-Head $wtQ4
    $r = Invoke-Prepare 'q4' @('-Text', $sentence)
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Nachtrag der neu erzeugten Dateien abgelehnt' -and (& $tip 'integ/s7-2') -eq $t3 -and -not @(& git -C $collectDir status --porcelain).Count -and
        -not (Test-Path -LiteralPath (Join-Path $sandbox ".claude\sprint\belege\$S\q4\collect-$($q4Head.Substring(0, 12)).json")) -and -not @(Get-PrepRows 'q4').Count) 'nachtrag_abgelehnt_zweig_bleibt'
    & $setHook 'pre-commit' $null; & $setHook 'post-merge' $null
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'q4' -State 'fertig'

    # Konflikt mit einem schon eingespielten Paket und unsauberer Sammel-Ordner: nichts eingespielt, Exit 1, Zweig wie vorher.
    $wtK = & $newPkg 'qk' 'scripts/dev/tool_q2.ps1'  # lint-ignore: erfundener Pfad
    $r = Invoke-Prepare 'qk' @('-Text', $sentence)
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Nicht eingespielt: Konflikt in scripts/dev/tool_q2\.ps1' -and (& $tip 'integ/s7-2') -eq $t3 -and -not @(& git -C $collectDir status --porcelain).Count -and -not @(Get-PrepRows 'qk').Count) 'konflikt_nichts_eingespielt'  # lint-ignore: erfundener Pfad
    [IO.File]::WriteAllText((Join-Path $collectDir 'von_hand.txt'), "x`n", $Utf8)
    $r = Invoke-Prepare 'q4' @('-Text', $sentence)
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Nicht eingespielt: Sammel-Ordner .+uncommittete' -and (& $tip 'integ/s7-2') -eq $t3) 'unsauberer_sammel_ordner_abgelehnt'
    Remove-Item -LiteralPath (Join-Path $collectDir 'von_hand.txt')
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'qk' -State 'fertig'

    # Rotes Paket: ohne q1 neu aufbauen, reparieren, wieder einspielen; alte und neue Aenderung stehen drin, nur Merges.
    $r = Invoke-Prepare '' @('-Rebuild', '-Without', 'q1')
    $t = & $tip 'integ/s7-3'
    Assert-That ($r.Code -eq 0 -and ((& $trailers 'integ/s7-3') -join ',') -ceq 'q2,q6,q3' -and -not (& $hasFile $t 'scripts/dev/tool_q1.ps1') -and (& $hasFile $t 'scripts/dev/tool_q2.ps1') -and  # lint-ignore: erfundene Pfade
        (& $tip 'integ/s7-2') -eq $t3 -and -not @(& git -C $sandbox rev-list --first-parent --no-merges $t '^main').Count -and $r.Out -match 'neu aufgebaut ohne s7-q1') 'neu_ohne_paket'
    Assert-That ($r.Out -match 'Folgen für s7-q1: fallback\.small_red, fallback\.big_red, fallback\.no \(config/process\.json\)\. Nach der Reparatur wieder einspielen \(nicht bei verworfen\)' -and $r.Out -notmatch 'an seine Session') 'neu_ohne_paket_verweist_auf_folgen'
    Invoke-SandboxGit @('merge', '-q', '--no-edit', 'main') -Dir $wtQ1
    $null = Add-Commit $wtQ1 'scripts/dev/tool_q1b.ps1' "# q1 repariert`n"  # lint-ignore: erfundener Pfad
    $rep = Join-Path $root 'rep-q1.md'
    [IO.File]::WriteAllText($rep, "Stand: $(Get-Head $wtQ1)`nFunde: 0`nAbgelehnt: 0`nMeldungen:`nKeine Meldung.`nNicht geprüft: Netz (erfunden)`n", $Utf8)
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket 'q1' -Check 'code' -ReportFile $rep -RepoDir $wtQ1
    $r = Invoke-Prepare 'q1' @('-Text', $sentence)
    $t = & $tip 'integ/s7-3'
    Assert-That ($r.Code -eq 0 -and (& $hasFile $t 'scripts/dev/tool_q1.ps1') -and (& $hasFile $t 'scripts/dev/tool_q1b.ps1') -and ((& $trailers 'integ/s7-3') -join ',') -ceq 'q2,q6,q3,q1') 'wieder_eingespielt_alt_und_neu'  # lint-ignore: erfundene Pfade

    # Kette: ein Commit ohne Skript-Zeile, und ein Skript-Merge mit fremder Datei.
    $bad = "$(& git -C $sandbox commit-tree "$t^{tree}" -p $t -m 'von Hand')".Trim()
    Invoke-SandboxGit @('update-ref', 'refs/heads/integ/s7-3', $bad)
    $out = & $Exe -NoProfile -File (Join-Path $PSScriptRoot 'sprint_merge_check.ps1') -Sprint $S -Final -MainRoot $sandbox 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 1 -and $out -match "ABGELEHNT\s+kette: kein Skript-Merge .+$($bad.Substring(0, 12))") 'sammel_hand_commit_rot_kette'
    Invoke-SandboxGit @('checkout', '-q', '--detach', $t) -Dir $collectDir
    [IO.File]::WriteAllText((Join-Path $collectDir 'docs/fremd.md'), "fremd`n", $Utf8)  # lint-ignore: erfundener Pfad
    Invoke-SandboxGit @('add', '-A') -Dir $collectDir
    $tree = "$(& git -C $collectDir write-tree)".Trim()
    $bad = "$(& git -C $sandbox commit-tree $tree -p $t -p (Get-Head $wtQ2) -m "x`n`nCollect-Package: s7-q2 $(Get-Head $wtQ2)")".Trim()
    Invoke-SandboxGit @('reset', '-q', '--hard', $t) -Dir $collectDir
    Invoke-SandboxGit @('update-ref', 'refs/heads/integ/s7-3', $bad)
    $out = & $Exe -NoProfile -File (Join-Path $PSScriptRoot 'sprint_merge_check.ps1') -Sprint $S -Final -MainRoot $sandbox 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 1 -and $out -match 'ABGELEHNT\s+dateien: in keinem Brief .+docs/fremd\.md' -and $out -match 'OK\s+kette') 'sammel_fremde_datei_rot_dateien'
    Invoke-SandboxGit @('update-ref', 'refs/heads/integ/s7-3', $t)

    # Anfrage des Sammel-Zweigs: Beleg Ziel main fuer seinen Kopf, Text je Paket, danach eingefroren.
    $r = Invoke-Prepare '' @('-Final')
    $req = Join-Path $sandbox ".claude\sprint\belege\$S\collect.branch\request-$($t.Substring(0, 12)).md"
    $txt = if (Test-Path -LiteralPath $req) { [IO.File]::ReadAllText($req, $Utf8) } else { '' }
    $ok = ($r.Code -eq 0 -and (Test-MergeRecord $sandbox $t 'main') -and $txt -match '(?m)^Sammel-Anfrage s7: integ/s7-3 ' -and $txt -match '(?m)^Pakete: 4; herausgenommen: keine' -and
        $txt -match '(?m)^## s7-q1' -and $txt -match '(?m)^  Heute geht es einzeln → künftig gesammelt\.' -and $txt -match '(?m)^  - plan Runde 1: Funde 0' -and
        $txt -match '(?m)^  - code: Nicht geprüft: Netz \(erfunden\)' -and $txt -match '(?m)^- Auf der Liste: 0' -and $txt -match '(?m)^## Geschützte Zone')
    Assert-That $ok 'sammel_anfrage_beleg_und_text_je_paket'
    if (-not $ok) { Write-Host "         $($r.Out)`n$txt" }
    Assert-That ($r.Out -match 'privacy_lint\.ps1 -TextFile .+request-' -and $r.Out -match 'gh pr create --base main --head integ/s7-3 --body-file' -and $r.Out -match "pr_merge\.ps1 -Pr <Nummer der Anfrage> -Head $t") 'sammel_nennt_datenschutz_anfrage_pr_merge'
    $wtQ5 = & $newPkg 'q5' 'scripts/dev/tool_q5.ps1'  # lint-ignore: erfundener Pfad
    $r = Invoke-Prepare 'q5' @('-Text', $sentence)
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'eingefroren' -and (& $tip 'integ/s7-3') -eq $t) 'eingefroren_neues_paket_abgelehnt'
    $r = Invoke-Prepare '' @('-Rebuild', '-Without', 'q2')
    Assert-That ($r.Code -eq 0 -and ((& $trailers 'integ/s7-4') -join ',') -ceq 'q6,q3,q1') 'eingefroren_neu_ohne_geht'
    Invoke-SandboxGit @('merge', '-q', '--no-edit', 'main') -Dir $wtQ2; Add-CodeEvidence 'q2' $wtQ2
    $r = Invoke-Prepare 'q2' @('-Text', $sentence)
    Assert-That ($r.Code -eq 0 -and ((& $trailers 'integ/s7-4') -join ',') -ceq 'q6,q3,q1,q2') 'eingefroren_herausgenommenes_darf_zurueck'
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'q5' -State 'fertig'

    # Ein eingespieltes Paket geht doch voraus (eigene Anfrage, nach main): Neu-Aufbau laesst es weg, die Anfrage nennt es nicht als herausgenommen.
    $r = Invoke-Prepare 'q3' @('-Ahead')
    Assert-That ($r.Code -eq 0 -and (Test-MergeRecord $sandbox (Get-Head $wtQ3) 'main') -and ((& $trailers 'integ/s7-4') -join ',') -ceq 'q6,q3,q1,q2') 'voraus_nach_einspielen_sammel_unveraendert'
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', 'Merge feat/q3', 'feat/q3')
    $r = Invoke-Prepare '' @('-Rebuild')
    Assert-That ($r.Code -eq 0 -and ((& $trailers 'integ/s7-5') -join ',') -ceq 'q6,q1,q2' -and $r.Out -match 'Schon in main, nicht neu eingespielt: s7-q3') 'neu_laesst_voraus_paket_weg'
    $r = Invoke-Prepare '' @('-Final')
    $req = Join-Path $sandbox ".claude\sprint\belege\$S\collect.branch\request-$((& $tip 'integ/s7-5').Substring(0, 12)).md"
    Assert-That ($r.Code -eq 0 -and [IO.File]::ReadAllText($req, $Utf8) -match '(?m)^Pakete: 3; herausgenommen: keine') 'voraus_paket_nicht_herausgenommen'
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }

    # Aufruf-Ort: Kopie des Skripts in eigenem Wegwerf-Repo mit Arbeitsordner, in beide Richtungen.
    $pair = New-ScriptCheckoutPair (Join-Path $root 'ort') @('scripts/dev/sprint_merge.ps1')
    $out = & $Exe -NoProfile -File (Join-Path $pair.Worktree 'scripts\dev\sprint_merge.ps1') -Sprint $S -Package 'p1' -SessionId $Lead 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 1 -and $out -match 'Nur aus dem Haupt-Checkout \(.+main\) starten, nicht aus einem Arbeitsordner \(.+wt\)') 'aus_arbeitsordner_abgelehnt'
    $out = & $Exe -NoProfile -File (Join-Path $pair.Main 'scripts\dev\sprint_merge.ps1') -Sprint $S -Package 'p1' -SessionId $Lead 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 1 -and $out -notmatch 'Nur aus dem Haupt-Checkout' -and $out -match 'nicht als Sprint-Leitung') 'aus_haupt_ordner_weiter_bis_zur_anmeldung'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_merge_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_merge_test: gruen' -ForegroundColor Green }
exit $script:failed
