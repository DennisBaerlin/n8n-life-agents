#Requires -Version 7.6
# Test des Stand-Lesens und der Meldung "Sprint-Ende faellig" (scripts/lib/sprint_end.ps1) mit erfundenen Daten; dazu die Quellen
# (scripts/lib/sprint_end_data.ps1) in einem Wegwerf-Repo. Kein Docker, kein Netz, keine echten Dateien.
# Usage: .\scripts\dev\sprint_end_data_test.ps1    Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
. (Join-Path $repo 'scripts\lib\sprint_end_data.ps1')
$failed = 0
function Assert-That($name, [bool]$ok, $detail = '') {
    if ($ok) { Write-Host "  [PASS] $name" } else { Write-Host "  [FAIL] $name $detail" -ForegroundColor Red; $script:failed++ }
}
function T([string]$s) { [datetime]::ParseExact($s, 'yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture) }
$oldStand = "# Stand`nSprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint-Ende: 2026-12-05 10:00`nVorgänger: .local/a.md, .local/a-journal.md`n"
$tag = [pscustomobject]@{ Name = 'v0.53.0'; Time = (T '2026-12-04 12:00') }
# Grundzustand "laeuft"; Over ersetzt Stand, Archiv, Archivzeit oder Tags.
function Run([hashtable]$Over = @{}) {
    $d = @{ StandText = $oldStand; ArchStandText = ''; ArchiveTime = $null; Tags = @($tag) }
    foreach ($k in $Over.Keys) { $d[$k] = $Over[$k] }
    $arch = if ($d.ArchStandText) { ConvertFrom-SprintEndStand $d.ArchStandText } else { $null }
    [pscustomobject]@{ Phase = (Get-SprintEndPhase (ConvertFrom-SprintEndStand $d.StandText) $d.Tags $arch $d.ArchiveTime) }
}
function Mx([hashtable]$a, [hashtable]$b) { $h = $a.Clone(); foreach ($k in $b.Keys) { $h[$k] = $b[$k] }; $h }

# Grundzustand "uebergabe": frischer Stand nach dem Archiv.
$freshStand = "# Stand`nSprint: S8`nSprint-Start: 2026-12-05 11:00`nVorgänger: .local/a.md, .local/a-journal.md`nÜbergabe: 2026-12-05 11:05`n"
$post = @{ StandText = $freshStand; ArchStandText = $oldStand; ArchiveTime = (T '2026-12-05 10:50') }

Write-Host 'Phase:'
$r = Run
Assert-That 'Zeile Sprint-Ende: laeuft' ($r.Phase.Phase -eq 'laeuft')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n" }
Assert-That 'Tag neuer als Sprint-Start, keine Zeile Sprint-Ende: faellig' ($r.Phase.Phase -eq 'faellig' -and $r.Phase.Reason -like '*v0.53.0*')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-05 11:00`n" }
Assert-That 'Tag aelter als Sprint-Start: kein Sprint-Ende' ($r.Phase.Phase -eq 'kein' -and $r.Phase.Reason -like '*nicht erklärt*')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint läuft weiter: v0.53.0 -- Owner: `"Hotfix, Sprint läuft`"`n" }
Assert-That 'Hotfix-Tag mit Owner-Wortlaut entschuldigt' ($r.Phase.Phase -eq 'kein')
$r = Run @{ StandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint läuft weiter: v0.53.0`n" }
Assert-That 'Hotfix-Zeile ohne Owner-Wortlaut entschuldigt nicht' ($r.Phase.Phase -eq 'faellig')
$r = Run @{ StandText = "Sprint: S7`n" }
Assert-That 'Stand ohne Sprint-Start: unbekannt' ($r.Phase.Phase -eq 'unbekannt' -and $r.Phase.Reason -like '*Sprint-Start*')
$r = Run $post
Assert-That 'frischer Stand nach dem Archiv: uebergabe' ($r.Phase.Phase -eq 'uebergabe')
$r = Run (Mx $post @{ ArchiveTime = (T '2026-12-05 11:30') })
Assert-That 'Archiv juenger als der neue Sprint-Start: kein Uebergabe-Zustand' ($r.Phase.Phase -eq 'kein' -and $r.Phase.Reason -like '*nicht älter*')
$r = Run (Mx $post @{ ArchStandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n"; Tags = @() })
Assert-That 'archivierter Stand ohne Sprint-Ende-Quelle: kein Uebergabe-Zustand' ($r.Phase.Phase -eq 'kein' -and $r.Phase.Reason -like '*Sprint-Ende-Quelle*')
$r = Run (Mx $post @{ ArchStandText = "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n" })
Assert-That 'archivierter Stand ohne Zeile, aber mit Tag im Sprint: Uebergabe-Zustand' ($r.Phase.Phase -eq 'uebergabe')
$r = Run (Mx $post @{ ArchiveTime = $null })
Assert-That 'Vorgaenger-Dateien fehlen: kein Uebergabe-Zustand' ($r.Phase.Phase -eq 'kein')
$r = Run @{ StandText = "Sprint: S8`nSprint-Start: 2026-12-05 11:00`nVorgänger: a, b`n" }
Assert-That 'frischer Stand ohne Zeile Uebergabe: kein Sprint-Ende' ($r.Phase.Phase -eq 'kein')

Write-Host 'Meldung:'
$stand = ConvertFrom-SprintEndStand "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n"
Assert-That 'Meldung "faellig" nennt Tag und Ablauf' ((Get-SprintEndNotice $stand @($tag) $null $null) -like 'Sprint-Ende fällig*v0.53.0*/sprint-lead*')
Assert-That 'Meldung bei laufendem Sprint ohne Tag: leer' ((Get-SprintEndNotice $stand @() $null $null) -eq '')
$stand2 = ConvertFrom-SprintEndStand "Sprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint-Ende: 2026-12-05 10:00`n"
Assert-That 'Meldung "laeuft" bei Zeile Sprint-Ende' ((Get-SprintEndNotice $stand2 @() $null $null) -like 'Sprint-Ende läuft*')

# Die Zeile "Uebergabe:" bleibt den ganzen Sprint im Stand; die Uebergabe laeuft nur, bis sich die neue Leitung anmeldet
# (Feld since der Anmeldung .claude/sprint/lead.json, LeadSince).
Write-Host 'Uebergabe abgeschlossen (neue Leitung angemeldet):'
$fresh = ConvertFrom-SprintEndStand $freshStand
$arch = ConvertFrom-SprintEndStand $oldStand
$note = { param($since) Get-SprintEndNotice $fresh @($tag) $arch (T '2026-12-05 10:50') $since }
Assert-That 'alte Leitung eingetragen (vor Uebergabe:): Meldung "Uebergabe laeuft"' ((& $note (T '2026-12-02 08:00')) -like 'Übergabe läuft*')
Assert-That 'noch keine neue Leitung (keine Leitungs-Datei): Meldung bleibt' ((& $note $null) -like 'Übergabe läuft*')
Assert-That 'neue Leitung angemeldet (nach Uebergabe:): keine Meldung' ((& $note (T '2026-12-05 17:00')) -eq '') "($(& $note (T '2026-12-05 17:00')))"
Assert-That 'neue Leitung in derselben Minute wie Uebergabe: keine Meldung' ((& $note ((T '2026-12-05 11:05').AddSeconds(40))) -eq '')

Write-Host 'Helfer der Quellen:'
Assert-That 'Memory-Ordner: Pfad des Haupt-Checkouts ohne Sonderzeichen' ((Split-Path (Get-SprintEndMemoryDir 'C:\_Repositories\n8n-life-agents') -Parent | Split-Path -Leaf) -eq 'C---Repositories-n8n-life-agents')
Assert-That 'Test-SprintEndUnder: gleiche und tiefere Pfade, nicht der Nachbar' ((Test-SprintEndUnder 'C:\r\a' 'C:/r') -and (Test-SprintEndUnder 'c:/R' 'C:\r') -and -not (Test-SprintEndUnder 'C:\rx' 'C:\r'))

Write-Host 'Quellen (Wegwerf-Repo):'
. (Join-Path $repo 'scripts\lib\git_sandbox.ps1')
Clear-GitEnvironment
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ('sendsrc_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $sandbox | Out-Null
try {
    Initialize-GitSandbox $sandbox
    Write-SandboxFile 'a.txt' "eins`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'start')
    $env:GIT_COMMITTER_DATE = '2026-12-04T12:00:00+01:00'
    Invoke-SandboxGit @('tag', '-a', 'v0.53.0', '-m', 'r'); Invoke-SandboxGit @('tag', '-a', 'v0.53.0-rc.1', '-m', 'rc'); Invoke-SandboxGit @('tag', 'v0.2.0')
    Remove-Item Env:GIT_COMMITTER_DATE
    $tags = @(Get-SprintEndStableTags $sandbox)
    Assert-That 'stabile Tags: nur vX.Y.Z, kein rc, mit Zeit' (($tags | ForEach-Object Name) -contains 'v0.53.0' -and -not ($tags | Where-Object { $_.Name -like '*rc*' }) -and ($tags | Where-Object Name -eq 'v0.53.0').Time.Year -eq 2026)
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/ganz-in-main')
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/eigene')
    Write-SandboxFile 'b.txt' "zwei`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'eigen')
    Invoke-SandboxGit @('checkout', '-q', 'main')
    $br = @(Get-SprintEndBranches $sandbox $false)
    Assert-That 'lokale Zweige: Commits ausserhalb von main gezaehlt, ganz in main = 0, main fehlt' ((($br | Where-Object Name -eq 'feat/eigene').Plus -eq 1) -and (($br | Where-Object Name -eq 'feat/ganz-in-main').Plus -eq 0) -and -not ($br | Where-Object Name -eq 'main'))
    $bare = "$sandbox-origin.git"
    Invoke-SandboxGit @('init', '-q', '--bare', $bare); Invoke-SandboxGit @('remote', 'add', 'origin', $bare); Invoke-SandboxGit @('push', '-q', 'origin', 'main')
    $rem = Get-SprintEndRemote $sandbox $true
    Assert-That 'GitHub nur mit main: leere Liste, nicht "nicht lesbar"' ($null -ne $rem -and @($rem).Count -eq 0)
    Invoke-SandboxGit @('push', '-q', 'origin', 'feat/eigene')
    $rem = Get-SprintEndRemote $sandbox $true
    Assert-That 'GitHub mit einem Zweig: eine Zeile mit eigenem Commit' (@($rem).Count -eq 1 -and @($rem)[0].Name -eq 'feat/eigene' -and @($rem)[0].Plus -eq 1)
    Invoke-SandboxGit @('remote', 'set-url', 'origin', "$bare-fehlt")
    Assert-That 'GitHub nicht erreichbar: $null' ($null -eq (Get-SprintEndRemote $sandbox $true))
    $wt = Join-Path $sandbox '.claude\worktrees\w1'
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'feat/wt', $wt, 'main')
    $all = @(Get-SprintEndAllWorktrees $sandbox)
    Assert-That 'Worktrees: Haupt-Checkout und Unter-Worktree, Pfade mit /' ($all.Count -eq 2 -and ($all | Where-Object { $_.Path -like '*/.claude/worktrees/w1' -and $_.Branch -eq 'feat/wt' }))
    $standFile = Join-Path $sandbox 'stand.md'
    [System.IO.File]::WriteAllText($standFile, "Sprint: S7`nSprint-Start: 2026-12-01 22:21`n", [System.Text.UTF8Encoding]::new($false))
    $line = Get-SprintEndNoticeLine $sandbox $standFile
    Assert-That 'Meldung: Tag neuer als Sprint-Start -> "Sprint-Ende fällig" mit Ablauf' ($line -like 'Sprint-Ende fällig*v0.53.0*/sprint-lead*') "($line)"
    # Sprint-Start relativ zur Uhr: Der Sandbox-Tag entsteht jetzt, ein fester Termin wuerde mit der Zeit aelter als der Tag.
    $futureStart = (Get-Date).AddDays(1).ToString('yyyy-MM-dd HH:mm')
    [System.IO.File]::WriteAllText($standFile, "Sprint: S8`nSprint-Start: $futureStart`n", [System.Text.UTF8Encoding]::new($false))
    Assert-That 'Meldung: Stand neuer als der Tag -> leer' ((Get-SprintEndNoticeLine $sandbox $standFile) -eq '')
    $b = Get-SprintEndBase $sandbox $standFile
    Assert-That 'Basis ohne Vorgaenger-Zeile: kein Archiv, keine Archivzeit' (-not $b.ArchStandText -and -not $b.ArchiveTime)
    Write-SandboxFile 'arch.md' "Sprint: S7`nSprint-Start: 2026-12-01 22:21`nSprint-Ende: 2026-12-05 10:00`n"
    Write-SandboxFile 'arch-journal.md' "-`n"
    [System.IO.File]::WriteAllText($standFile, "Sprint: S8`nSprint-Start: $futureStart`nVorgänger: arch.md, arch-journal.md`nÜbergabe: $futureStart`n", [System.Text.UTF8Encoding]::new($false))
    $leadFile = Join-Path $sandbox '.claude\sprint\lead.json'
    New-Item -ItemType Directory -Force (Split-Path $leadFile) | Out-Null
    # since steht in UTC, der Stand in Ortszeit: Bei einer Minute Abstand faellt eine falsche Umrechnung auf, wo beide sich unterscheiden.
    $handover = [datetime]::ParseExact($futureStart, 'yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeLocal)
    $setSince = { param($t) [System.IO.File]::WriteAllText($leadFile, "{ `"id`": `"local_1ead`", `"sprint`": `"s8`", `"since`": `"$($t.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))`" }") }
    & $setSince $handover.AddMinutes(-1)
    $line = Get-SprintEndNoticeLine $sandbox $standFile
    Assert-That 'Anmeldung vor der Uebergabe: "Uebergabe laeuft"' ($line -like 'Übergabe läuft*') "($line)"
    & $setSince $handover.AddMinutes(1)
    $line = Get-SprintEndNoticeLine $sandbox $standFile
    Assert-That 'Anmeldung nach der Uebergabe: keine Meldung' ($line -eq '') "($line)"
    [System.IO.File]::WriteAllText((Join-Path $sandbox '.claude\lead_session.txt'), "local_1ead`n")
    Remove-Item $leadFile -Force
    $line = Get-SprintEndNoticeLine $sandbox $standFile
    Assert-That 'nur alte Leitungs-Datei: keine neue Leitung, "Uebergabe laeuft"' ($line -like 'Übergabe läuft*') "($line)"
} finally {
    git -C $sandbox worktree prune 2>$null
    Remove-Item $sandbox, "$sandbox-origin.git" -Recurse -Force -ErrorAction SilentlyContinue
}

if ($failed -eq 0) { Write-Host 'sprint_end_data_test: alle Faelle gruen' -ForegroundColor Green } else { Write-Host "sprint_end_data_test: $failed Fehler" -ForegroundColor Red }
exit $failed
