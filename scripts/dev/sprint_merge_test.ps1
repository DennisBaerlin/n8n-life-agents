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
                created_at = '2030-01-10T10:00:00Z'; id = 4242 })
    }
    [IO.File]::WriteAllText($file, (ConvertTo-Json -InputObject @($rows) -Depth 5), $Utf8)
    return $file
}
# stderr getrennt: Mit 2>&1 kaemen stdout und stderr in keiner festen Reihenfolge an (unter Linux in ci stand die Messpunkt-Zeile
# nach der Schluss-Meldung auf stderr). Out = stdout, danach stderr; Err = nur stderr, dessen letzte Zeile ist die Schluss-Meldung.
function Invoke-Merge([string]$P, [string[]]$More = @(), [string]$Session = $Lead, [string]$Runs = 'green') {
    $a = @('-Sprint', $S, '-Package', $P, '-MainRoot', $sandbox, '-SessionId', $Session, '-NoFetch', '-RunsFile', (Set-IntegRuns $Runs)) + $More
    $errFile = Join-Path $root 'merge_stderr.txt'
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot 'sprint_merge.ps1') @a 2> $errFile | Out-String
    $code = $LASTEXITCODE
    $err = if (Test-Path -LiteralPath $errFile) { [IO.File]::ReadAllText($errFile, $Utf8) } else { '' }
    return @{ Out = $out + $err; Err = $err; Code = $code; Last = "$(@($err -split "`r?`n" | Where-Object { $_ })[-1])" }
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
function Get-DiaryRows([string]$Art, [string]$Bezug) {
    $f = Get-JournalPath $sandbox
    if (-not [IO.File]::Exists($f)) { return @() }
    return @([IO.File]::ReadAllText($f, $Utf8).Split([char]10) | Where-Object { $_ -cmatch "^- .+ \| $Art \| $([regex]::Escape($Bezug)) \| .+ \| [0-9a-f]{12}\z" })
}
# Aufrufe des Ersatz-Hakens seit dem letzten Leeren: je Aufruf "<ordner>|<datei>,<datei>".
function Get-HookCalls { if ([IO.File]::Exists($hookLog)) { $c = @([IO.File]::ReadAllLines($hookLog) | Where-Object { $_ }); Remove-Item -LiteralPath $hookLog; return $c }; return @() }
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
    # Echter prek-Lauf mit einem Ersatz-Haken: schreibt Ordner und Dateien je Aufruf ins Protokoll, rot solange die Marke liegt oder
    # eine der Dateien "kaputt" enthaelt (so kann ein Paket rot sein und seine Reparatur gruen).
    $hookLog = Join-Path $root 'hook_calls.log'; $hookRed = Join-Path $root 'hook_red'
    Write-SandboxFile 'hook_log.ps1' "Add-Content -LiteralPath '$hookLog' -Value ((Get-Location).Path + '|' + (`$args -join ','))`nif (Test-Path -LiteralPath '$hookRed') { exit 1 }`nforeach (`$f in `$args) { if ((Test-Path -LiteralPath `$f -PathType Leaf) -and [IO.File]::ReadAllText((Resolve-Path -LiteralPath `$f)) -match 'kaputt') { exit 1 } }`n"
    Write-SandboxFile '.pre-commit-config.yaml' "repos:`n  - repo: local`n    hooks:`n      - id: ersatz-test`n        name: ersatz-test`n        language: system`n        entry: pwsh -NoProfile -File hook_log.ps1`n        files: ^scripts/`n      - id: comment-lint`n        name: comment-lint`n        language: system`n        entry: pwsh -NoProfile -File hook_log.ps1 nur-index`n        files: ^scripts/`n"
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
    $calls = @(Get-HookCalls)
    $ok = ($calls.Count -eq 1 -and $calls[0] -ceq "$((Get-Item -LiteralPath $integ).FullName)|$TA"); Assert-That $ok 'sauber_tests_ueber_die_dateien_des_einspielens'
    if (-not $ok) { Write-Host "         $("($($calls -join ' / '))")" }
    Assert-That ((Get-DiaryRows 'Green' "integ/$S $($mergeCommit.Substring(0, 12)) lokal").Count -eq 1 -and $r.Out -match 'Tests des Einspielens grün') 'sauber_green_lokal'
    # Der Ersatz-Haken mit der Id comment-lint steht fuer einen Haken, der nur den Index liest: Er laeuft nicht (oben genau ein
    # Aufruf, sonst stuende nur-index im Protokoll) und steht in der Ausgabe.
    Assert-That ($r.Out -match 'Nicht im Bereich \(lesen nur den Commit-Index; liefen beim Commit, hier nicht erneut\): ratchet-guard, comment-lint, gitleaks, app-window-commit-guard, hook-replay-check\. ratchet-guard prüft das Einspielen selbst \(pre-merge-commit\)\. Nicht beim Commit, sondern in der Vollprüfung \(GitHub-ci, pre_push_check\.ps1\): layout-lint, ps-lint\.') 'index_haken_genannt_nicht_gelaufen'
    Assert-That ((Get-DiaryRows 'Green' "integ/$S $($integStart.Substring(0, 12)) github").Count -eq 1) 'kopf_gruen_green_github'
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
    Assert-That (-not @(Get-HookCalls).Count -and $r.Out -match 'Tests des Einspielens: schon grün') 'zweiter_aufruf_tests_nicht_noch_einmal'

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
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'Konflikt in .*tool_a\.ps1' -and $r.Out -match 'denselben Aufruf wiederholen: \.\\scripts\\dev\\sprint_merge\.ps1 -Sprint s7 -Package c2 -Branch feat/c2 \(prüft die Dateien des Einspielens' -and -not @(Get-MergeRows 'c2').Count -and (Get-State 'c2') -eq 'laeuft') 'konflikt_keine_zeile'
    $r = Invoke-Merge 'c2'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'nicht sauber' -and $r.Out -match 'tool_a\.ps1' -and -not @(Get-MergeRows 'c2').Count) 'konflikt_offen_abgelehnt'
    [IO.File]::WriteAllText((Join-Path $integ $TA), "# a von p1 und c2`n", $Utf8)
    Invoke-SandboxGit @('add', '-A') -Dir $integ; Invoke-SandboxGit @('commit', '-q', '--no-edit') -Dir $integ
    $hand = Get-Head $integ
    $null = Get-HookCalls
    $r = Invoke-Merge 'c2'
    $rows = @(Get-MergeRows 'c2')
    $calls = @(Get-HookCalls); $changed = @(& git -C $integ diff --name-only $before $hand) -join ','
    $ok = ($calls.Count -eq 1 -and $calls[0] -ceq "$((Get-Item -LiteralPath $integ).FullName)|$changed" -and $changed -and (Get-DiaryRows 'Green' "integ/$S $($hand.Substring(0, 12)) lokal").Count -eq 1); Assert-That $ok 'konflikt_nachholen_prueft_alle_dateien'
    if (-not $ok) { Write-Host "         $("($($calls -join ' / ') gegen $changed)")" }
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
    $redRx = "^- .+ \| Red \| integ/$S $($before.Substring(0, 12)) github \| rot bei GitHub \(ci\); zuletzt eingespielt: $S-zusatz1 \| [0-9a-f]{12}\z"
    $redRows = { @([IO.File]::ReadAllText((Get-JournalPath $sandbox), $Utf8).Split([char]10) | Where-Object { $_ -cmatch $redRx }) }
    $r = Invoke-Merge 'gh1' -Runs 'red'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'ist bei GitHub rot \(ci\); zuletzt eingespielt: s7-zusatz1' -and $r.Out -match 'integ_culprit\.ps1 -Branch integ/s7' -and (& $unchanged 'gh1')) 'integ_kopf_rot'
    Assert-That ((& $redRows).Count -eq 1) 'integ_kopf_rot_tagebuch_mit_paket'
    $r = Invoke-Merge 'gh1' -Runs 'red'
    Assert-That ((& $redRows).Count -eq 1) 'integ_kopf_rot_zeile_nur_einmal'
    # Wortlaut: erst die roten Jobs wiederholen (Nummer des Laufs), dann Reparatur direkt im Sammel-Ordner (Pfad wie git ihn
    # nennt, mit /), dann Kandidaten.
    $last = $r.Last
    $want = "Nicht eingespielt: integ/$S ($($before.Substring(0, 12))) ist bei GitHub rot (ci); zuletzt eingespielt: $S-zusatz1. Weiter: 1. die roten Jobs einmal wiederholen: .\scripts\dev\workflow_run.ps1 -RerunFailed 4242; 2. bleibt es rot: die Reparatur als direkten Commit im Sammel-Ordner $($integ -replace '\\', '/'), ohne Paket und ohne Code-Beleg, darum nur für Zusammenspiel; dann Hochladen (Leitung, nach Datenschutz-Prüfung und Stempel): .\scripts\dev\push_branch.ps1 -Branch integ/$S; 3. Kandidaten: .\scripts\dev\integ_culprit.ps1 -Branch integ/$S"
    $ok = ($r.Code -eq 1 -and $last -ceq $want -and (& $unchanged 'gh1')); Assert-That $ok 'integ_kopf_rot_wortlaut'
    if (-not $ok) { Write-Host "         ($($r.Code)) $last" }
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
    Assert-That (-not (Get-DiaryRows 'Green' "integ/$S $($before.Substring(0, 12)) github").Count) 'laufender_lauf_kein_green_github'

    # Tests des Einspielens rot: eingespielt und eingetragen, Exit 3 mit dem Satz zuerst, Red lokal, kein Hochlade-Aufruf.
    $wtT = New-Package 'tr'; $null = Add-Commit $wtT 'scripts/dev/tool_t.ps1' "# t`n"; Add-CodeEvidence 'tr' $wtT  # lint-ignore: erfundener Pfad
    [IO.File]::WriteAllText($hookRed, 'x'); $null = Get-HookCalls
    $r = Invoke-Merge 'tr'
    $trMerge = Get-Head $integ; $trBezug = "integ/$S $($trMerge.Substring(0, 12)) lokal"
    $last = $r.Last
    $ok = ($r.Code -eq 3 -and $last.StartsWith("Eingespielt, aber Tests rot, integ/$S nicht hochladen", [StringComparison]::Ordinal) -and $r.Out -notmatch 'Hochladen \(Leitung' -and (Get-Head $integ 'HEAD^2') -eq (Get-Head $sandbox 'refs/heads/feat/tr')); Assert-That $ok 'tests_rot_eingespielt_exit3'
    if (-not $ok) { Write-Host "         $("($($r.Code): $last)")" }
    Assert-That (@(Get-MergeRows 'tr').Count -eq 1 -and (Get-State 'tr') -eq 'fertig' -and @(Get-HookCalls).Count -eq 1) 'tests_rot_trotzdem_eingetragen'
    Assert-That ((Get-DiaryRows 'Red' $trBezug).Count -eq 1 -and $last -match "Ursache in $S-tr oder im Zusammenspiel" -and (@(Get-JournalOpenRed $sandbox "integ/$S" $trMerge.Substring(0, 12)) -join ',') -ceq 'lokal') 'tests_rot_red_lokal_offen'
    # Naechstes Paket auf rotem Stand: wieder rot, aber nicht ihm angelastet; gruen nachgeholt hebt das Red auf.
    $wtU = New-Package 'tn'; $null = Add-Commit $wtU 'scripts/dev/tool_u.ps1' "# u`n"; Add-CodeEvidence 'tn' $wtU  # lint-ignore: erfundener Pfad
    $r = Invoke-Merge 'tn'
    $tnMerge = Get-Head $integ
    Assert-That ($r.Code -eq 3 -and $r.Out -match "der Stand davor \($($trMerge.Substring(0, 12))\) war schon rot \(rot seit $($trMerge.Substring(0, 12)): $S-tr\), die Ursache liegt nicht sicher bei $S-tn") 'vorher_rot_nicht_angelastet'
    Remove-Item -LiteralPath $hookRed; $null = Get-HookCalls
    $r = Invoke-Merge 'tn'
    $calls = @(Get-HookCalls)
    # Der Stand davor (tr) ist lokal noch rot: Der Bereich beginnt vor tr, die Haken sehen beide Dateien.
    $seen = if ($calls.Count -eq 1) { @(($calls[0] -split '\|', 2)[1] -split ',' | Sort-Object) -join ',' } else { '' }
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Schon eingespielt' -and $seen -ceq 'scripts/dev/tool_t.ps1,scripts/dev/tool_u.ps1' -and @(Get-MergeRows 'tn').Count -eq 1) 'nachholen_gruen_exit0'  # lint-ignore: erfundener Pfad
    Assert-That ((Get-DiaryRows 'Green' "integ/$S $($tnMerge.Substring(0, 12)) lokal").Count -eq 1 -and -not @(Get-JournalOpenRed $sandbox "integ/$S" $tnMerge.Substring(0, 12)).Count) 'nachholen_gruen_hebt_red_auf'

    # Der ganze Weg nach Rot: ka bringt eine Datei, die der Ersatz-Haken ablehnt; die Meldung nennt den Befehl fuer danach.
    $wtKa = New-Package 'ka'; $null = Add-Commit $wtKa 'scripts/dev/tool_ka.ps1' "# kaputt`n"; Add-CodeEvidence 'ka' $wtKa  # lint-ignore: erfundener Pfad
    $null = Get-HookCalls
    $r = Invoke-Merge 'ka'; $kaMerge = Get-Head $integ; $ka12 = $kaMerge.Substring(0, 12)
    $last = $r.Last
    $want = "Eingespielt, aber Tests rot, integ/$S nicht hochladen: feat/ka in integ/$S ($ka12), prek Exit 1 (Meldungen oben); Ursache in $S-ka oder im Zusammenspiel mit integ. Tagebuch: Red integ/$S $ka12 lokal, das nächste Einspielen auf diesen Kopf prüft ab hier neu. Weiter für ka: 1. die Reparatur als neuen Commit im Zweig feat/ka; 2. den Zweig hochladen lassen: .\scripts\dev\push_branch.ps1 -Branch feat/ka; 3. den ci-Lauf des Zweigs grün abwarten; 4. erneut einspielen: .\scripts\dev\sprint_merge.ps1 -Sprint $S -Package ka"
    $ok = ($r.Code -eq 3 -and $last -ceq $want); Assert-That $ok 'rot_nennt_den_weg_wortlaut'
    if (-not $ok) { Write-Host "         ($($r.Code)) $last" }
    # kb ist fuer seine eigene Datei gruen, kommt aber auf den roten Stand von ka: Der Bereich beginnt vor ka, es bleibt rot.
    $wtKb = New-Package 'kb'; $null = Add-Commit $wtKb 'scripts/dev/tool_kb.ps1' "# gut`n"; Add-CodeEvidence 'kb' $wtKb  # lint-ignore: erfundener Pfad
    $null = Get-HookCalls
    $r = Invoke-Merge 'kb'; $kbMerge = Get-Head $integ; $kb12 = $kbMerge.Substring(0, 12); $calls = @(Get-HookCalls)
    $seen = if ($calls.Count -eq 1) { @(($calls[0] -split '\|', 2)[1] -split ',' | Sort-Object) -join ',' } else { '' }
    $ok = ($r.Code -eq 3 -and $seen -ceq 'scripts/dev/tool_ka.ps1,scripts/dev/tool_kb.ps1' -and (Get-DiaryRows 'Red' "integ/$S $kb12 lokal").Count -eq 1 -and -not (Get-DiaryRows 'Green' "integ/$S $kb12 lokal").Count -and $r.Out.Contains("rot seit ${ka12}: $S-ka") -and $r.Out.Contains("4. erneut einspielen: .\scripts\dev\sprint_merge.ps1 -Sprint $S -Package kb Oder für ka: 1. die Reparatur als neuen Commit im Zweig feat/ka;"))  # lint-ignore: erfundene Pfade
    Assert-That $ok 'gruenes_paket_auf_rotem_stand_bleibt_rot'
    if (-not $ok) { Write-Host "         ($($r.Code)) [$seen] $($r.Out)" }
    # Ein anderes Paket auf dem roten, nicht hochgeladenen Kopf: 2b sperrt weiter.
    $wtKc = New-Package 'kc'; $null = Add-Commit $wtKc 'scripts/dev/tool_kc.ps1' "# gut`n"; Add-CodeEvidence 'kc' $wtKc  # lint-ignore: erfundener Pfad
    $r = Invoke-Merge 'kc' -Runs 'none'
    Assert-That ($r.Code -eq 1 -and $r.Out -match 'keinen Lauf' -and (Get-Head $integ) -eq $kbMerge -and -not @(Get-MergeRows 'kc').Count) 'anderes_paket_auf_rotem_kopf_gesperrt'
    $null = Set-SprintSlotState -MainRoot $sandbox -SessionId $Lead -Paket 'kc' -State 'fertig'
    # Gleicher Paket-Name, aber der Zweig ist neu aufgesetzt und stammt nicht vom rot eingespielten Kopf ab (einen anderen Zweig als
    # im Register lehnt schon die Pruefung vor dem Einspielen ab): keine Reparatur, 2b sperrt wie oben.
    $kaRed = Get-Head $wtKa
    Invoke-SandboxGit @('reset', '-q', '--hard', "$((Get-SprintEntry (Read-SprintRegister $sandbox $S) 'ka').start.commit)") -Dir $wtKa
    $null = Add-Commit $wtKa 'scripts/dev/tool_kf.ps1' "# neu aufgesetzt`n"; Add-CodeEvidence 'ka' $wtKa  # lint-ignore: erfundener Pfad
    $r = Invoke-Merge 'ka' -Runs 'none'
    $ok = ($r.Code -eq 1 -and $r.Out -match 'keinen Lauf' -and $r.Out -notmatch 'als Reparatur' -and (Get-Head $integ) -eq $kbMerge)
    Assert-That $ok 'gleicher_name_fremder_kopf_gesperrt'
    if (-not $ok) { Write-Host "         ($($r.Code)) $($r.Out)" }
    Invoke-SandboxGit @('reset', '-q', '--hard', $kaRed) -Dir $wtKa
    # Reparatur in ka, erneut einspielen ohne Lauf bei GitHub: 2b laesst genau das zu, die Tests pruefen ab vor ka, alles gruen.
    $null = Add-Commit $wtKa 'scripts/dev/tool_ka.ps1' "# repariert`n"; Add-CodeEvidence 'ka' $wtKa  # lint-ignore: erfundener Pfad
    $null = Get-HookCalls
    $r = Invoke-Merge 'ka' -Runs 'none'; $fix = Get-Head $integ; $fix12 = $fix.Substring(0, 12); $calls = @(Get-HookCalls)
    $seen = if ($calls.Count -eq 1) { @(($calls[0] -split '\|', 2)[1] -split ',' | Sort-Object) -join ',' } else { '' }
    $ok = ($r.Code -eq 0 -and $r.Out -match 'als Reparatur: keine Abfrage bei GitHub' -and (Get-Head $integ 'HEAD^2') -eq (Get-Head $wtKa) -and $seen -ceq 'scripts/dev/tool_ka.ps1,scripts/dev/tool_kb.ps1' -and (Get-DiaryRows 'Green' "integ/$S $fix12 lokal").Count -eq 1 -and $r.Out -match 'Hochladen \(Leitung')  # lint-ignore: erfundene Pfade
    Assert-That $ok 'reparatur_desselben_pakets_auf_rotem_kopf_gruen'
    if (-not $ok) { Write-Host "         ($($r.Code)) [$seen] $($r.Out)" }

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
