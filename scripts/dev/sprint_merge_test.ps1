#Requires -Version 7.6
# sprint_merge_test.ps1 -- prueft scripts/dev/sprint_merge.ps1 in einem Wegwerf-Repo als Haupt-Checkout: angemeldete erfundene
# Leitung, Register und Briefe ueber scripts/lib/sprint_start.ps1, Sammel-Ordner ueber sprint_integ_worktree.ps1, Belege ueber
# scripts/lib/sprint_evidence.ps1, Messung mit -NoFetch, Laeufe bei GitHub als Datei (-RunsFile). Eigener Haken-Ordner im
# Wegwerf-Repo (Ersatz-Haken pre-merge-commit).
# Kein Docker, kein Netz.
# Usage: .\scripts\dev\sprint_merge_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Exe = (Get-Process -Id $PID).Path
$Lead = 'local_aaaa0001'; $S = 's7'
$TA = 'scripts/dev/tool_a.ps1'; $TB = 'scripts/dev/tool_b.ps1'  # lint-ignore: erfundene Pfade
$Files = @('scripts/dev/tool_*.ps1')

# Laeufe bei GitHub fuer den Kopf von integ, als Datei statt Abruf: green, red, pending, none (kein Lauf), unreachable (Datei fehlt).
function Set-IntegRuns([string]$State) {
    $file = Join-Path $root 'runs.json'
    if ($State -eq 'unreachable') { Remove-Item -LiteralPath $file -ErrorAction SilentlyContinue; return $file }
    $wt = Join-Path $sandbox ".claude\worktrees\integ-$S"
    $rows = @()
    if ($State -ne 'none' -and (Test-Path -LiteralPath $wt)) {
        $rows = @([ordered]@{ name = 'ci'; path = '.github/workflows/ci.yml'; head_sha = (Get-Head $wt); head_branch = "integ/$S"; event = 'push'
                status = $(if ($State -eq 'pending') { 'in_progress' } else { 'completed' }); conclusion = $(switch ($State) { 'red' { 'failure' } 'pending' { $null } default { 'success' } })
                created_at = '2030-01-10T10:00:00Z' })
    }
    [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject @($rows) -Depth 5), $Utf8)
    return $file
}
function Invoke-Merge([string]$P, [string[]]$More = @(), [string]$Session = $Lead, [string]$Runs = 'green') {
    $a = @('-Sprint', $S, '-Package', $P, '-MainRoot', $sandbox, '-SessionId', $Session, '-NoFetch', '-RunsFile', (Set-IntegRuns $Runs)) + $More
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'sprint_merge.ps1') @a 2>&1 | Out-String
    return @{ Out = $out; Code = $LASTEXITCODE }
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
# Paket bis "laeuft" mit Zweig im Register; -NoBranch laesst es auf "belegt" (Eintrag ohne Zweig).
function New-Package([string]$P, [switch]$NoBranch) {
    $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket $P -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files $Files -ProcessFile $proc
    $slot = Add-SprintSlot -MainRoot $sandbox -SessionId $Lead -Paket $P -ProcessFile $proc -InUse @()
    $wt = Join-Path $root "wt-$P"
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', "feat/$P", $wt, $slot.Entry.start.commit)
    if (-not $NoBranch) { $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket $P -State 'laeuft' -Id ('local_cccc' + (Get-Random -Minimum 1000 -Maximum 9999)) -Branch "feat/$P" }
    return $wt
}
function Add-CodeEvidence([string]$P, [string]$Wt) {
    $null = Write-SprintEvidence -MainRoot $sandbox -Sprint $S -Paket $P -Check 'code' -ReportFile (New-Report (Get-Head $Wt)) -RepoDir $Wt
}
function Get-State([string]$P) { return "$(@((Read-SprintRegister $sandbox $S).pakete | Where-Object paket -EQ $P)[0].state)" }
function Get-MergeRows([string]$P) {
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
$hooks = Join-Path $root 'hooks'
New-Item -ItemType Directory -Force $sandbox, $hooks | Out-Null
try {
    Initialize-GitSandbox $sandbox
    foreach ($kv in @(@('user.name', 'Test'), @('user.email', 'test@example.com'), @('core.hooksPath', $hooks.Replace('\', '/')))) { & git -C $sandbox config $kv[0] $kv[1] }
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

    # Pakete vor dem Sammel-Zweig: Abzweig main. c2 aendert dieselbe Zeile wie p1 und kommt danach (Konflikt).
    $wtP1 = New-Package 'p1'; $null = Add-Commit $wtP1 $TA "# a von p1`n"; Add-CodeEvidence 'p1' $wtP1
    $wtC2 = New-Package 'c2'; $null = Add-Commit $wtC2 $TA "# a von c2`n"; Add-CodeEvidence 'c2' $wtC2
    $wtRot = New-Package 'rot'; $null = Add-Commit $wtRot $TB "# b ohne Beleg`n"

    $r = Invoke-Merge 'p1' @() 'local_bbbb0002'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'nicht als Sprint-Leitung angemeldet' -and -not @(Get-MergeRows 'p1').Count -and (Get-State 'p1') -eq 'laeuft') 'nicht_angemeldet_nichts'

    $r = Invoke-Merge 'p1'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Kein Arbeitsordner für integ/s7' -and -not @(Get-MergeRows 'p1').Count) 'ohne_sammel_ordner_abgelehnt'

    $r = & $Exe -NoProfile -File (Join-Path $PSScriptRoot 'sprint_integ_worktree.ps1') -Sprint $S -MainRoot $sandbox 2>&1 | Out-String
    $integ = Join-Path $sandbox ".claude\worktrees\integ-$S"
    Assert-That ((Test-Path -LiteralPath $integ) -and $r -match 'Sammel-Ordner angelegt') 'sammel_ordner_angelegt'
    $integStart = Get-Head $integ
    $wtNur = New-Package 'nur'

    $r = Invoke-Merge 'rot'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT\s+beleg code' -and $r.Out -match 'Nicht eingespielt' -and (Get-Head $integ) -eq $integStart -and -not @(Get-MergeRows 'rot').Count -and (Get-State 'rot') -eq 'laeuft') 'pruefung_rot_kein_merge'

    $r = Invoke-Merge 'p1' @('-Branch', 'feat/c2')
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ABGELEHNT\s+zweig: geprüft würde feat/c2, im Register steht feat/p1' -and (Get-Head $integ) -eq $integStart) 'anderer_zweig_abgelehnt'

    # Sauber, Zweig aus dem Register.
    $p1Head = Get-Head $sandbox 'refs/heads/feat/p1'
    $r = Invoke-Merge 'p1'
    $mergeCommit = Get-Head $integ
    $rows = @(Get-MergeRows 'p1')
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Eingespielt: feat/p1 in integ/s7') 'sauber_exit0'
    Assert-That ($r.Out -match 'Hochladen \(Leitung, nach Datenschutz-Prüfung und Stempel\): \.\\scripts\\dev\\push_branch\.ps1 -Branch integ/s7') 'sauber_endet_mit_hochlade_aufruf'
    Assert-That ((Get-Head $integ 'HEAD^1') -eq $integStart -and (Get-Head $integ 'HEAD^2') -eq $p1Head) 'sauber_merge_commit'
    Assert-That ($rows.Count -eq 1 -and $rows[0] -cmatch "\| Einspielen \| $S-p1 $($p1Head.Substring(0, 12)) \| feat/p1 in integ/s7 \($($mergeCommit.Substring(0, 12))\); Kopf noch nicht bei GitHub \| ") 'sauber_eine_tagebuch_zeile'
    # Belege schreibt der Test ueber die Bibliothek ohne Tagebuch-Zeile: nur Form und Kette zaehlen.
    Assert-That (-not @((Test-Journal $sandbox).Findings | Where-Object { $_.Kind -in 'form', 'kette' }).Count) 'tagebuch_kette_heil'
    Assert-That ((Get-State 'p1') -eq 'fertig') 'sauber_platz_fertig'
    Assert-That ((Get-SeriesKeys) -contains "$S-p1") 'sauber_messpunkt'
    if (-not ((Get-SeriesKeys) -contains "$S-p1")) { Write-Host "         $(@($r.Out -split "`r?`n" | Where-Object { $_ -match 'Messpunkt|Ohne Messpunkt|FEHLER' }) -join ' | ')" }

    $r = Invoke-Merge 'p1'
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Schon eingespielt' -and (Get-Head $integ) -eq $mergeCommit -and @(Get-MergeRows 'p1').Count -eq 1 -and (Get-State 'p1') -eq 'fertig') 'zweiter_aufruf_nichts_doppelt'

    # Haken lehnt ab: kein Hand-Commit, Hinweis auf merge --abort.
    $wtH = New-Package 'h1'; $null = Add-Commit $wtH $TB "# b von h1`n"; Add-CodeEvidence 'h1' $wtH
    [IO.File]::WriteAllText((Join-Path $hooks 'pre-merge-commit'), "#!/bin/sh`necho 'Ersatz-Haken lehnt ab' >&2`nexit 1`n", $Utf8)
    $r = Invoke-Merge 'h1'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Ersatz-Haken lehnt ab' -and $r.Out -match 'merge --abort' -and $r.Out -notmatch 'Konflikt' -and -not @(Get-MergeRows 'h1').Count -and (Get-State 'h1') -eq 'laeuft') 'haken_lehnt_ab'
    Remove-Item -LiteralPath (Join-Path $hooks 'pre-merge-commit')
    Invoke-SandboxGit @('merge', '--abort') -Dir $integ
    $r = Invoke-Merge 'h1'
    Assert-That ($r.Code -eq 0 -and @(Get-MergeRows 'h1').Count -eq 1 -and (Get-State 'h1') -eq 'fertig') 'haken_weg_dann_eingespielt'

    # Konflikt, dann von Hand aufgeloest.
    $c2Head = Get-Head $sandbox 'refs/heads/feat/c2'
    $before = Get-Head $integ
    $r = Invoke-Merge 'c2'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Konflikt in .*tool_a\.ps1' -and $r.Out -match 'denselben Aufruf wiederholen' -and -not @(Get-MergeRows 'c2').Count -and (Get-State 'c2') -eq 'laeuft') 'konflikt_keine_zeile'
    $r = Invoke-Merge 'c2'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'nicht sauber' -and $r.Out -match 'tool_a\.ps1' -and -not @(Get-MergeRows 'c2').Count) 'konflikt_offen_abgelehnt'
    [IO.File]::WriteAllText((Join-Path $integ $TA), "# a von p1 und c2`n", $Utf8)
    Invoke-SandboxGit @('add', '-A') -Dir $integ; Invoke-SandboxGit @('commit', '-q', '--no-edit') -Dir $integ
    $hand = Get-Head $integ
    $r = Invoke-Merge 'c2'
    $rows = @(Get-MergeRows 'c2')
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Schon eingespielt' -and (Get-Head $integ) -eq $hand -and (Get-Head $integ 'HEAD^1') -eq $before) 'konflikt_hand_commit_kein_neuer_merge'
    Assert-That ($rows.Count -eq 1 -and $rows[0] -cmatch "$S-c2 $($c2Head.Substring(0, 12)) \| feat/c2 in integ/s7 \($($hand.Substring(0, 12))\)" -and (Get-State 'c2') -eq 'fertig') 'konflikt_hand_commit_zeile'

    # Unkommittete Datei im Sammel-Ordner (wie nach dem Haken post-merge).
    $wtD = New-Package 'd1'; $null = Add-Commit $wtD $TB "# b von d1`n"; Add-CodeEvidence 'd1' $wtD
    [IO.File]::WriteAllText((Join-Path $integ 'neu_erzeugt.md'), "erfunden`n", $Utf8)
    $before = Get-Head $integ
    $r = Invoke-Merge 'd1'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'nicht sauber' -and $r.Out -match 'neu_erzeugt\.md' -and (Get-Head $integ) -eq $before -and -not @(Get-MergeRows 'd1').Count) 'ordner_nicht_sauber'
    Remove-Item -LiteralPath (Join-Path $integ 'neu_erzeugt.md')
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'd1' -State 'fertig'

    # Zweig fehlt im Register (Eintrag ohne laeuft): ohne -Branch abgelehnt, mit -Branch eingespielt.
    $wtN = New-Package 'nb' -NoBranch; $null = Add-Commit $wtN $TB "# b von nb`n"; Add-CodeEvidence 'nb' $wtN
    $r = Invoke-Merge 'nb'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Zweig fehlt im Register' -and $r.Out -match '-Branch') 'ohne_register_zweig_abgelehnt'
    $r = Invoke-Merge 'nb' @('-Branch', 'feat/nb')
    Assert-That ($r.Code -eq 0 -and @(Get-MergeRows 'nb').Count -eq 1 -and (Get-State 'nb') -eq 'fertig') 'mit_branch_eingespielt'

    # Zusatz-Paket mit freiem Namen mitten im Sprint, waehrend ein anderes laeuft.
    $wtZ = New-Package 'zusatz1'; $null = Add-Commit $wtZ 'scripts/dev/tool_z.ps1' "# z`n"; Add-CodeEvidence 'zusatz1' $wtZ  # lint-ignore: erfundener Pfad
    Assert-That ((Get-State 'rot') -eq 'laeuft') 'zusatz_waehrend_anderes_laeuft'
    $r = Invoke-Merge 'zusatz1'
    Assert-That ($r.Code -eq 0 -and @(Get-MergeRows 'zusatz1').Count -eq 1 -and (Get-State 'zusatz1') -eq 'fertig') 'zusatz_paket_eingespielt'

    # Kopf von integ bei GitHub: nicht hochgeladen, rot oder nicht abrufbar lehnt ab; ein laufender Lauf sperrt nicht.
    $wtG = New-Package 'gh1'; $null = Add-Commit $wtG 'scripts/dev/tool_g.ps1' "# g`n"; Add-CodeEvidence 'gh1' $wtG  # lint-ignore: erfundener Pfad
    $before = Get-Head $integ
    $unchanged = { param($p) (Get-Head $integ) -eq $before -and -not @(Get-MergeRows $p).Count -and (Get-State $p) -eq 'laeuft' }
    $r = Invoke-Merge 'gh1' -Runs 'none'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'keinen Lauf \(ci\), der Kopf ist nicht hochgeladen' -and $r.Out -match 'push_branch\.ps1 -Branch integ/s7' -and (& $unchanged 'gh1')) 'integ_kopf_nicht_hochgeladen'
    $r = Invoke-Merge 'gh1' -Runs 'unreachable'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'bei GitHub nicht abrufbar' -and (& $unchanged 'gh1')) 'integ_github_nicht_abrufbar'
    $redRx = "^- .+ \| Red \| integ/$S $($before.Substring(0, 12)) \| rot bei GitHub \(ci\); zuletzt eingespielt: $S-zusatz1 \| [0-9a-f]{12}\z"
    $redRows = { @([IO.File]::ReadAllText((Get-JournalPath $sandbox), $Utf8).Split([char]10) | Where-Object { $_ -cmatch $redRx }) }
    $r = Invoke-Merge 'gh1' -Runs 'red'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ist bei GitHub rot \(ci\); zuletzt eingespielt: s7-zusatz1' -and $r.Out -match 'integ_culprit\.ps1 -Branch integ/s7' -and (& $unchanged 'gh1')) 'integ_kopf_rot'
    Assert-That ((& $redRows).Count -eq 1) 'integ_kopf_rot_tagebuch_mit_paket'
    $null = Invoke-Merge 'gh1' -Runs 'red'
    Assert-That ((& $redRows).Count -eq 1) 'integ_kopf_rot_zeile_nur_einmal'
    # Die Lauf-Datei gilt nur im Testbetrieb (-MainRoot in einem anderen Repo als das Skript); sonst Exit 2, bevor etwas gelesen wird.
    # Gegenfall: alle Einspiel-Faelle oben und unten, -MainRoot im Wegwerf-Repo.
    $realMain = Split-Path "$(& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir)".Trim() -Parent
    $runs = Set-IntegRuns 'green'
    foreach ($case in @(@('runs_datei_echter_hauptordner_abgelehnt', @('-MainRoot', $realMain)), @('runs_datei_ordner_ohne_git_abgelehnt', @('-MainRoot', $root)), @('runs_datei_ohne_mainroot_abgelehnt', @()))) {
        $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'sprint_merge.ps1') -Sprint $S -Package 'gh1' -SessionId $Lead -NoFetch -RunsFile $runs @($case[1]) 2>&1 | Out-String
        Assert-That ($LASTEXITCODE -eq 2 -and $out -match '-RunsFile gilt nur im Testbetrieb' -and (& $unchanged 'gh1')) $case[0]
    }
    # Arbeitsordner desselben Repos: Kopie des Skripts in eigenem Wegwerf-Repo mit Arbeitsordner, in beide Richtungen. Das echte Skript
    # liegt bei GitHub im Haupt-Ordner des Klons, dort gaebe es keinen Arbeitsordner zu pruefen.
    $pair = New-ScriptCheckoutPair (Join-Path $root 'ort') @('scripts/dev/sprint_merge.ps1')
    foreach ($case in @(@('runs_datei_arbeitsordner_desselben_repos_abgelehnt', $pair.Main, $pair.Worktree), @('runs_datei_haupt_ordner_aus_arbeitsordner_abgelehnt', $pair.Worktree, $pair.Main))) {
        $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $case[1] 'scripts\dev\sprint_merge.ps1') -Sprint $S -Package 'gh1' -SessionId $Lead -NoFetch -RunsFile $runs -MainRoot $case[2] 2>&1 | Out-String
        Assert-That ($LASTEXITCODE -eq 2 -and $out -match '-RunsFile gilt nur im Testbetrieb' -and (& $unchanged 'gh1')) $case[0]
    }
    $r = Invoke-Merge 'gh1' -Runs 'pending'
    Assert-That ($r.Code -eq 0 -and @(Get-MergeRows 'gh1').Count -eq 1 -and (Get-State 'gh1') -eq 'fertig') 'integ_lauf_laeuft_sperrt_nicht'

    # Nur integ hereingeholt (Merge-Commit der Session), keine eigene Arbeit.
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', 'integ holen', "integ/$S") -Dir $wtNur
    Add-CodeEvidence 'nur' $wtNur
    $before = Get-Head $integ
    $r = Invoke-Merge 'nur'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'keine eigenen Commits' -and (Get-Head $integ) -eq $before -and -not @(Get-MergeRows 'nur').Count -and (Get-State 'nur') -eq 'laeuft') 'nur_hereingeholt_abgelehnt'
    if ($r.Code -ne 1 -or $r.Out -notmatch 'keine eigenen Commits') { Write-Host "         $($r.Out)" }
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'nur' -State 'fertig'

    # Zweig ohne eigene Commits: nichts eingespielt, Platz bleibt.
    $null = New-Package 'leer'
    $before = Get-Head $integ
    $r = Invoke-Merge 'leer'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'keine eigenen Commits' -and (Get-Head $integ) -eq $before -and -not @(Get-MergeRows 'leer').Count -and (Get-State 'leer') -eq 'laeuft') 'leerer_zweig_abgelehnt'
    if ($r.Code -ne 1 -or $r.Out -notmatch 'keine eigenen Commits') { Write-Host "         $($r.Out)" }
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'leer' -State 'fertig'

    # Von Hand vorgespult: Der Kopf liegt auf der ersten Eltern-Linie von integ, es gibt keinen Einspiel-Commit. Gleich sieht ein Zweig
    # aus, der nur integ hereingeholt hat; beides wird abgelehnt, nichts eingetragen.
    $wtF2 = New-Package 'ff2'
    $wtF = New-Package 'ff1'; $null = Add-Commit $wtF $TB "# b von ff1`n"; Add-CodeEvidence 'ff1' $wtF
    Invoke-SandboxGit @('merge', '-q', '--ff-only', 'feat/ff1') -Dir $integ
    $null = Add-Commit $integ 'scripts/dev/tool_n.ps1' "# danach, erfunden`n"  # lint-ignore: erfundener Pfad
    $r = Invoke-Merge 'ff1'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ersten Eltern-Linie' -and -not @(Get-MergeRows 'ff1').Count -and (Get-State 'ff1') -eq 'laeuft') 'vorgespult_abgelehnt'
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'ff1' -State 'fertig'
    Invoke-SandboxGit @('merge', '-q', '--ff-only', "integ/$S") -Dir $wtF2
    Add-CodeEvidence 'ff2' $wtF2
    $r = Invoke-Merge 'ff2'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ersten Eltern-Linie' -and -not @(Get-MergeRows 'ff2').Count -and (Get-State 'ff2') -eq 'laeuft') 'nur_vorgespult_auf_integ_abgelehnt'
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'ff2' -State 'fertig'

    # Paket b holt den Zweig von Paket a herein und wird eingespielt: a hat keinen eigenen Einspiel-Commit.
    $wtMa = New-Package 'ma'; $null = Add-Commit $wtMa 'scripts/dev/tool_ma.ps1' "# ma`n"; Add-CodeEvidence 'ma' $wtMa  # lint-ignore: erfundener Pfad
    $wtMb = New-Package 'mb'; $null = Add-Commit $wtMb 'scripts/dev/tool_mb.ps1' "# mb`n"  # lint-ignore: erfundener Pfad
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', 'a holen', 'feat/ma') -Dir $wtMb
    Add-CodeEvidence 'mb' $wtMb
    $r = Invoke-Merge 'mb'
    Assert-That ($r.Code -eq 0 -and @(Get-MergeRows 'mb').Count -eq 1) 'paket_mit_fremdem_zweig_eingespielt'
    $r = Invoke-Merge 'ma'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'nicht über einen eigenen Einspiel-Commit' -and -not @(Get-MergeRows 'ma').Count -and (Get-State 'ma') -eq 'laeuft') 'ueber_anderes_paket_abgelehnt'

    # Erneuter Aufruf, nachdem integ weitergerueckt ist: derselbe Einspiel-Commit, keine zweite Zeile.
    $r = Invoke-Merge 'p1'
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Schon eingespielt' -and (Get-Head $integ) -ne $mergeCommit -and @(Get-MergeRows 'p1').Count -eq 1) 'spaeterer_aufruf_nichts_doppelt'

    $r = Invoke-Merge 'p1' @('-Branch', 'feat/gibtsnicht')
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Zweig feat/gibtsnicht gibt es nicht' -and $r.Out -notmatch 'Prüfung vor dem Einspielen') 'zweig_gibt_es_nicht'

    $r = Invoke-Merge 'gibtsnicht'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'steht nicht im Register') 'paket_unbekannt'
    $out = & $Exe -NoProfile -File (Join-Path $PSScriptRoot 'sprint_merge.ps1') -Sprint 's8' -Package 'p1' -MainRoot $sandbox -SessionId $Lead -NoFetch 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 1 -and $out -match 'führt Sprint s7') 'falscher_sprint'
    $out = & $Exe -NoProfile -File (Join-Path $pair.Worktree 'scripts\dev\sprint_merge.ps1') -Sprint $S -Package 'p1' -SessionId $Lead 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 1 -and $out -match 'Nur aus dem Haupt-Checkout \(.+main\) starten, nicht aus einem Arbeitsordner \(.+wt\)' -and $out -notmatch 'Eingespielt') 'aus_arbeitsordner_abgelehnt'
    $out = & $Exe -NoProfile -File (Join-Path $pair.Main 'scripts\dev\sprint_merge.ps1') -Sprint $S -Package 'p1' -SessionId $Lead 2>&1 | Out-String
    Assert-That ($LASTEXITCODE -eq 1 -and $out -notmatch 'Nur aus dem Haupt-Checkout' -and $out -match 'nicht als Sprint-Leitung') 'aus_haupt_ordner_weiter_bis_zur_anmeldung'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_merge_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_merge_test: gruen' -ForegroundColor Green }
exit $script:failed
