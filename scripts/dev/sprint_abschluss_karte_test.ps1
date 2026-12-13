#Requires -Version 7.6
# sprint_abschluss_karte_test.ps1 -- prueft das Entfernen von Arbeitsordnern (scripts/dev/sprint_abschluss_ordner_weg.ps1) und die
# Aufraeum-Karte (sprint_abschluss_karte.ps1) an einem Wegwerf-Repo mit Ordnern, die stehen bleiben muessen. Erfundene
# Sessions und Staende, ohne Netz und Docker.
# Usage: .\scripts\dev\sprint_abschluss_karte_test.ps1   Exit-Code = Anzahl roter Faelle.
# gate: manual (Verdrahtung mit G1; dann entfaellt diese Zeile)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$script:failed = 0
$u8 = [System.Text.UTF8Encoding]::new($false)
$weg = Join-Path $PSScriptRoot 'sprint_abschluss_ordner_weg.ps1'
$karte = Join-Path $PSScriptRoot 'sprint_abschluss_karte.ps1'
$pwsh = (Get-Process -Id $PID).Path

function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}

$box = Join-Path ([IO.Path]::GetTempPath()) ('abschluss_karte_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sandbox = Join-Path $box 'main'
$app = Join-Path $box 'app'
$archive = Join-Path $sandbox '.local\sprint-archiv\s99'

function Set-BoxFile([string]$Path, [string]$Text) {
    New-Item -ItemType Directory -Force (Split-Path $Path) | Out-Null
    [System.IO.File]::WriteAllText($Path, $Text, $u8)
}
function Add-Worktree([string]$Name, [string]$Branch = "feat/$Name") {
    $dir = Join-Path $box "wt\$Name"
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', $Branch, $dir)
    return $dir
}
function Add-Commit([string]$Dir, [string]$File) {
    Set-BoxFile (Join-Path $Dir $File) $File
    Invoke-SandboxGit @('add', $File) $Dir
    Invoke-SandboxGit @('commit', '-q', '-m', $File) $Dir
}
function Add-Session([string]$Id, [string]$Dir, [string]$Branch, [bool]$Archived, [string]$Title = 'erfunden', [string]$Cwd = $sandbox) {
    $data = @{ sessionId = $Id; cwd = $Cwd; worktreePath = $Dir; branch = $Branch; isArchived = $Archived; title = $Title; createdAt = 1700000000000 }
    Set-BoxFile (Join-Path $app "a\b\$Id.json") (ConvertTo-Json $data)
}
function Invoke-Weg([string]$Dir, [switch]$Entfernen) {
    $more = @(if ($Entfernen) { '-Entfernen' })
    $out = @(& $pwsh -NoProfile -ExecutionPolicy Bypass -File $weg -Pfad $Dir -MainRoot $sandbox -AppRoot $app @more)
    return @{ Code = $LASTEXITCODE; Text = ($out -join "`n") }
}
function Test-Branch([string]$Name) {
    & git -C $sandbox rev-parse --verify -q "refs/heads/$Name" *> $null
    return ($LASTEXITCODE -eq 0)
}
# Ordner bleibt: Exit 1, Grund in der Ausgabe, Ordner und Zweig noch da.
function Check-Bleibt([string]$Name, [string]$Dir, [string]$Like, [string]$Branch) {
    $r = Invoke-Weg $Dir -Entfernen
    $ok = $r.Code -eq 1 -and $r.Text -like $Like -and (Test-Path $Dir) -and (-not $Branch -or (Test-Branch $Branch))
    Check $Name $ok "(Exit $($r.Code): $($r.Text))"
}

try {
    New-Item -ItemType Directory -Force $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    Write-SandboxFile '.gitignore' ".env`n.local/`n.claude/`nnode_modules/`n"
    Write-SandboxFile 'a.txt' 'a'
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'basis')
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', 'HEAD')
    Write-SandboxFile '.env' 'KEY=erfunden'
    Write-SandboxFile '.claude/plans/leitung-stand.md' "# Stand`nSprint: S99`nSprint-Start: 2030-01-01 10:00`n`n## Sperren`n- feat/gesperrt nie anfassen (erfunden)`n`n## Notizen`nbleibt: feat/behalten (erfunden)`n"
    Add-Session 'local_leitung' '' 'main' $false 'die Leitung'

    $sauber = Add-Worktree 'sauber'
    Set-BoxFile (Join-Path $sauber '.claude\session-status\x.md') 'weg damit'
    Set-BoxFile (Join-Path $sauber '.claude\settings.local.json') '{}'
    Set-BoxFile (Join-Path $sauber '.env') 'KEY=erfunden'

    Write-Host 'Probelauf ist die Voreinstellung:'
    $r = Invoke-Weg $sauber
    Check 'ohne -Entfernen: Exit 0, sagt was geschaehe' ($r.Code -eq 0 -and $r.Text -like '*Probelauf*' -and $r.Text -like '*feat/sauber*') "(Exit $($r.Code): $($r.Text))"
    Check 'und aendert nichts' ((Test-Path $sauber) -and (Test-Branch 'feat/sauber') -and -not (Test-Path $archive))
    $r = Invoke-Weg $sauber -Entfernen
    Check 'mit -Entfernen: Ordner und eingespielter Zweig weg, Wegwerf-Zustand zaehlt nicht' ($r.Code -eq 0 -and -not (Test-Path $sauber) -and -not (Test-Branch 'feat/sauber')) "(Exit $($r.Code): $($r.Text))"

    Write-Host 'Bleibt stehen:'
    $d = Add-Worktree 'schmutzig'; Set-BoxFile (Join-Path $d 'a.txt') 'geaendert'
    Check-Bleibt 'uncommittete Aenderung' $d '*uncommittet*' 'feat/schmutzig'
    $d = Add-Worktree 'fremd'; Set-BoxFile (Join-Path $d 'neu.txt') 'x'
    Check-Bleibt 'unbekannte Datei' $d '*neu.txt*' 'feat/fremd'
    $d = Add-Worktree 'ignoriert'; Set-BoxFile (Join-Path $d '.env') 'KEY=anders'
    Check-Bleibt 'unbekannte ignorierte Datei' $d '*.env*' 'feat/ignoriert'
    $d = Add-Worktree 'voraus'; Add-Commit $d 'b.txt'
    Check-Bleibt 'Commit nicht in origin/main' $d '*origin/main*' 'feat/voraus'
    $d = Add-Worktree 'offen'; Add-Session 'local_offen' $d 'feat/offen' $false 'arbeitet noch'
    Check-Bleibt 'offene Session' $d '*local_offen*' 'feat/offen'
    $d = Add-Worktree 'gast'; Add-Session 'local_gast' '' '' $false 'arbeitet darin' $d
    Check-Bleibt 'offene Session, die nur darin arbeitet' $d '*local_gast*' 'feat/gast'
    $d = Add-Worktree 'lead-push'
    Check-Bleibt 'lead-push bleibt immer' $d '*lead-push bleibt*' 'feat/lead-push'
    $d = Add-Worktree 'ohnestand'
    $standFile = Join-Path $sandbox '.claude\plans\leitung-stand.md'
    Move-Item $standFile "$standFile.weg"
    Check-Bleibt 'ohne Stand-Datei sind die Sperren unbekannt' $d '*Stand fehlt*' 'feat/ohnestand'
    Move-Item "$standFile.weg" $standFile
    $d = Add-Worktree 'behalten'
    Check-Bleibt 'Zeile bleibt: im Stand' $d '*bleibt:*' 'feat/behalten'
    $d = Add-Worktree 'gesperrt'
    Check-Bleibt 'unter ## Sperren genannt' $d '*Sperren*' 'feat/gesperrt'
    $r = Invoke-Weg $sandbox -Entfernen
    Check 'Haupt-Checkout wird abgelehnt' ($r.Code -eq 1 -and (Test-Path (Join-Path $sandbox 'a.txt'))) "(Exit $($r.Code): $($r.Text))"
    $r = Invoke-Weg (Join-Path $box 'gibtsnicht') -Entfernen
    Check 'fremder Pfad wird abgelehnt' ($r.Code -eq 1) "(Exit $($r.Code): $($r.Text))"
    $outside = Join-Path $box 'aussen'; Set-BoxFile (Join-Path $outside 'wichtig.txt') 'bleibt'
    $d = Add-Worktree 'verknuepft'
    New-Item -ItemType Junction -Path (Join-Path $d 'node_modules') -Target $outside | Out-Null
    Check-Bleibt 'Verknuepfung im Ordner' $d '*Verkn*' 'feat/verknuepft'
    Check 'und das Ziel der Verknuepfung ist unberuehrt' (Test-Path (Join-Path $outside 'wichtig.txt'))

    Write-Host 'Plaene gehen vorher ins Archiv:'
    $d = Add-Worktree 'plan'; Set-BoxFile (Join-Path $d '.claude\plans\s99\nur-hier.md') 'erfundener Plan'
    $r = Invoke-Weg $d
    Check 'Probelauf nennt den Plan und kopiert nicht' ($r.Text -like '*nur-hier.md*' -and -not (Test-Path $archive)) "($($r.Text))"
    $r = Invoke-Weg $d -Entfernen
    $copy = Join-Path $archive 'arbeitsordner\plan\plans\s99\nur-hier.md'
    Check 'gemeldet, gleich im Archiv, Ordner weg' ($r.Code -eq 0 -and $r.Text -like '*nur-hier.md*' -and (Test-Path $copy) -and [System.IO.File]::ReadAllText($copy) -ceq 'erfundener Plan' -and -not (Test-Path $d)) "(Exit $($r.Code): $($r.Text))"
    $d = Add-Worktree 'planziel'; Set-BoxFile (Join-Path $d '.claude\plans\p.md') 'neu'
    $old = Join-Path $archive 'arbeitsordner\planziel\plans\p.md'; Set-BoxFile $old 'alt'
    Check-Bleibt 'Archiv-Ziel mit anderem Inhalt: Ordner bleibt' $d '*anderem Inhalt*' 'feat/planziel'
    Check 'Plan und Archiv-Ziel unveraendert' ([System.IO.File]::ReadAllText($old) -ceq 'alt' -and [System.IO.File]::ReadAllText((Join-Path $d '.claude\plans\p.md')) -ceq 'neu')

    Write-Host 'Losgeloester Kopf:'
    $d = Add-Worktree 'los'; Invoke-SandboxGit @('checkout', '-q', '--detach') $d
    $r = Invoke-Weg $d -Entfernen
    Check 'Zweig feat/<Ordner> eingespielt: Ordner weg, Zweig geloescht' ($r.Code -eq 0 -and -not (Test-Path $d) -and -not (Test-Branch 'feat/los')) "(Exit $($r.Code): $($r.Text))"
    $d = Add-Worktree 'losoffen'; Add-Commit $d 'c.txt'; Invoke-SandboxGit @('checkout', '-q', '--detach', 'main') $d
    Check-Bleibt 'Zweig mit offenem Commit, Kopf auf main' $d '*feat/losoffen*' 'feat/losoffen'
    $d = Add-Worktree 'losgithub'; Add-Commit $d 'd.txt'
    Invoke-SandboxGit @('config', 'remote.origin.url', (Join-Path $box 'nirgends'))
    Invoke-SandboxGit @('config', 'remote.origin.fetch', '+refs/heads/*:refs/remotes/origin/*')
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/feat/losgithub', 'feat/losgithub')
    Invoke-SandboxGit @('branch', '-q', '--set-upstream-to=origin/feat/losgithub', 'feat/losgithub')
    Invoke-SandboxGit @('checkout', '-q', '--detach', 'main') $d
    Check-Bleibt 'dasselbe mit Gegenstueck bei GitHub' $d '*feat/losgithub*' 'feat/losgithub'
    $d = Add-Worktree 'nurliste' 'feat/anders'; Add-Commit $d 'e.txt'; Invoke-SandboxGit @('checkout', '-q', '--detach', 'main') $d
    Add-Session 'local_archiviert' $d 'feat/anders' $true
    Check-Bleibt 'Zweig nur ueber die Session-Liste bekannt' $d '*feat/anders*' 'feat/anders'

    Write-Host 'Karte zeigt nur an:'
    Set-BoxFile (Join-Path $sandbox '.claude\lead_session.txt') "local_leitung`n"
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/integ/alt', 'feat/voraus')
    $before = @(& git -C $sandbox worktree list --porcelain) -join "`n"
    $out = @(& $pwsh -NoProfile -ExecutionPolicy Bypass -File $karte -MainRoot $sandbox -AppRoot $app -NoFetch) -join "`n"
    $code = $LASTEXITCODE
    Check 'Exit 0, offene Session gelistet, Leitung nicht' ($code -eq 0 -and $out -like '*local_offen*' -and $out -notlike '*local_leitung*') "(Exit $code`n$out)"
    Check 'Ordner mit offenem Zweig: bleibt, mit Grund' ($out -match '(?m)^- voraus: bleibt .*origin/main') "($out)"
    Check 'bleibt:-Zweig nie zum Loeschen vorgeschlagen' ($out -match '(?m)^- feat/behalten: bleibt' -and $out -notmatch '(?m)^- feat/behalten: eingespielt') "($out)"
    Check 'Zweig mit Ordner ist als solcher erkennbar' ($out -match '(?m)^- feat/offen: eingespielt, hat noch einen Arbeitsordner') "($out)"
    Check 'Sammel-Zweig mit offenem Commit wird nicht als erledigt gezeigt' ($out -match '(?m)^- integ/alt: 1 Commit') "($out)"
    Check 'nichts veraendert' ((@(& git -C $sandbox worktree list --porcelain) -join "`n") -ceq $before)

    . (Join-Path $PSScriptRoot '..\lib\sprint_abschluss_aufraeumen.ps1')
    $d = Add-Worktree 'eigen'
    $u = Get-AbschlussOrdnerUrteil -Main $sandbox -Path $d -Sessions (Get-SprintEndSessions $sandbox $app) -StandText '' -Audit (Get-AbschlussAudit $sandbox) -Eigener $d
    Check 'der eigene Ordner wird abgelehnt' (@($u.Gruende | Where-Object { $_ -like '*eigene*' }).Count -eq 1) "($($u.Gruende -join '; '))"
    $u = Get-AbschlussOrdnerUrteil -Main $sandbox -Path $d -Sessions $null -StandText '' -Audit (Get-AbschlussAudit $sandbox) -Eigener ''
    Check 'ohne Session-Liste: nicht feststellbar, bleibt' (@($u.Gruende | Where-Object { $_ -like '*Session-Liste*' }).Count -eq 1) "($($u.Gruende -join '; '))"
} finally {
    Get-ChildItem -LiteralPath $box -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue | ForEach-Object { $_.Delete() }
    Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_abschluss_karte_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_abschluss_karte_test: gruen' -ForegroundColor Green }
exit ([Math]::Min($script:failed, 255))
