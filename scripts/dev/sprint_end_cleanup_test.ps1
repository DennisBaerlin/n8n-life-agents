#Requires -Version 7.6
# sprint_end_cleanup_test.ps1 -- prueft das Entfernen von Arbeitsordnern (scripts/dev/sprint_end_remove_worktree.ps1) und die
# Aufraeum-Karte (sprint_end_cleanup_card.ps1) an einem Wegwerf-Repo mit Ordnern, die stehen bleiben muessen. Erfundene
# Sessions und Staende, ohne Netz und Docker.
# Usage: .\scripts\dev\sprint_end_cleanup_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$script:failed = 0
$u8 = [System.Text.UTF8Encoding]::new($false)
$removeCli = Join-Path $PSScriptRoot 'sprint_end_remove_worktree.ps1'
$karte = Join-Path $PSScriptRoot 'sprint_end_cleanup_card.ps1'
$pwsh = (Get-Process -Id $PID).Path

function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}

$box = Join-Path ([IO.Path]::GetTempPath()) ('sprint_end_cleanup_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sandbox = Join-Path $box 'main'
$app = Join-Path $box 'app'
$archive = Join-Path $sandbox '.local\sprint-archive\s99'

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
function Invoke-Remove([string]$Dir, [switch]$Remove) {
    $more = @(if ($Remove) { '-Remove' })
    $out = @(& $pwsh -NoProfile -ExecutionPolicy Bypass -File $removeCli -Path $Dir -MainRoot $sandbox -AppRoot $app @more)
    return @{ Code = $LASTEXITCODE; Text = ($out -join "`n") }
}
function Test-Branch([string]$Name) {
    & git -C $sandbox rev-parse --verify -q "refs/heads/$Name" *> $null
    return ($LASTEXITCODE -eq 0)
}
# Ordner bleibt: Exit 1, Grund in der Ausgabe, Ordner und Zweig noch da.
function Assert-Kept([string]$Name, [string]$Dir, [string]$Like, [string]$Branch) {
    $r = Invoke-Remove $Dir -Remove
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
    $listFile = Join-Path $sandbox '.local\protected-branches.txt'
    $list = "# erfundene Liste`nfeat/geschuetzt | erfundener Grund`nFEAT/Gross | anders geschrieben`nfeat/ohnestrich`nfeat/multi-a | erfunden`nlocal_geschuetzt | erfundene Session`n"
    Set-BoxFile $listFile $list
    Add-Session 'local_leitung' '' 'main' $false 'die Leitung'

    $clean = Add-Worktree 'sauber'
    Set-BoxFile (Join-Path $clean '.claude\session-status\x.md') 'weg damit'
    Set-BoxFile (Join-Path $clean '.claude\settings.local.json') '{}'
    Set-BoxFile (Join-Path $clean '.env') 'KEY=erfunden'

    # Frage-Regel: welche Aufrufe die Erlauben-Karte ausloesen sollen. Geprueft wird nur der Regeltext gegen das Muster der
    # Claude-Code-Doku ('*' = beliebig, PowerShell ohne Gross-/Kleinschreibung), nicht die App: Ob die Karte kommt, zeigt erst der
    # Gegencheck in docs/reference/sessions.md *Sprint-Ende*.
    Write-Host 'Frage-Regel in .claude/settings.json:'
    $askRules = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\.claude\settings.json') -Raw | ConvertFrom-Json).permissions.ask | Where-Object { $_ })
    function Test-AskRule([string]$Tool, [string]$Command) {
        foreach ($rule in $askRules) {
            if ($rule -cnotmatch "^$Tool\((.*)\)$") { continue }
            $pattern = '^' + [regex]::Escape($Matches[1]).Replace('\*', '.*') + '$'
            $options = if ($Tool -eq 'PowerShell') { 'IgnoreCase' } else { 'None' }
            if ([regex]::IsMatch($Command, $pattern, $options)) { return $true }
        }
        return $false
    }
    $script = 'scripts/dev/sprint_end_remove_worktree.ps1'
    foreach ($command in @(
            '.\scripts\dev\sprint_end_remove_worktree.ps1 -Path C:\x\a,C:\x\b -Remove',
            '& .\scripts\dev\sprint_end_remove_worktree.ps1 -Remove -Path C:\x\a',
            '.\scripts\dev\sprint_end_remove_worktree.ps1 -Path C:\x\a -r',
            '.\scripts\dev\sprint_end_remove_worktree -Path C:\x\a -REM',
            "pwsh -NoProfile -File $script -Path C:\x\a -Remove:`$true")) {
        Check "Karte (PowerShell): $command" (Test-AskRule 'PowerShell' $command)
    }
    foreach ($command in @("pwsh -File $script -Path /x/a -Remove", "pwsh -File $script -Path /x/a -r")) {
        Check "Karte (Bash): $command" (Test-AskRule 'Bash' $command)
    }
    foreach ($command in @('.\scripts\dev\sprint_end_remove_worktree.ps1 -Path C:\x\a', ".\scripts\dev\commit_checked.ps1 $script")) {
        Check "keine Karte: $command" (-not (Test-AskRule 'PowerShell' $command))
    }
    # Ordnernamen enthalten oft '-r': Das Muster muss den Schalter treffen, nicht den Pfad, sonst fragt schon der Probelauf.
    $folder = 'C:\x\s13-regeln-ab12,C:\x\s12-r1-cd34'
    $probe = ".\scripts\dev\sprint_end_remove_worktree.ps1 -Path $folder"
    Check 'keine Karte: Probelauf mit Ordner s13-regeln' (-not (Test-AskRule 'PowerShell' $probe))
    Check 'Karte: -Remove mit demselben Ordner' (Test-AskRule 'PowerShell' "$probe -Remove")
    $probe = "pwsh -File $script -Path /x/s13-regeln-ab12"
    Check 'keine Karte (Bash): Probelauf mit Ordner s13-regeln' (-not (Test-AskRule 'Bash' $probe))
    Check 'Karte (Bash): -Remove mit demselben Ordner' (Test-AskRule 'Bash' "$probe -Remove")

    Write-Host 'Probelauf ist die Voreinstellung:'
    $r = Invoke-Remove $clean
    Check 'ohne -Remove: Exit 0, sagt was geschaehe' ($r.Code -eq 0 -and $r.Text -like '*Probelauf*' -and $r.Text -like '*feat/sauber*') "(Exit $($r.Code): $($r.Text))"
    Check 'und aendert nichts' ((Test-Path $clean) -and (Test-Branch 'feat/sauber') -and -not (Test-Path $archive))
    $r = Invoke-Remove $clean -Remove
    Check 'mit -Remove: Ordner und eingespielter Zweig weg, Wegwerf-Zustand zaehlt nicht' ($r.Code -eq 0 -and -not (Test-Path $clean) -and -not (Test-Branch 'feat/sauber')) "(Exit $($r.Code): $($r.Text))"

    Write-Host 'Bleibt stehen:'
    $d = Add-Worktree 'schmutzig'; Set-BoxFile (Join-Path $d 'a.txt') 'geaendert'
    Assert-Kept 'uncommittete Aenderung' $d '*uncommittet*' 'feat/schmutzig'
    $d = Add-Worktree 'fremd'; Set-BoxFile (Join-Path $d 'neu.txt') 'x'
    Assert-Kept 'unbekannte Datei' $d '*neu.txt*' 'feat/fremd'
    $d = Add-Worktree 'ignoriert'; Set-BoxFile (Join-Path $d '.env') 'KEY=anders'
    Assert-Kept 'unbekannte ignorierte Datei' $d '*.env*' 'feat/ignoriert'
    $d = Add-Worktree 'voraus'; Add-Commit $d 'b.txt'
    Assert-Kept 'Commit nicht in origin/main' $d '*origin/main*' 'feat/voraus'
    $d = Add-Worktree 'offen'; Add-Session 'local_offen' $d 'feat/offen' $false 'arbeitet noch'
    Assert-Kept 'offene Session' $d '*local_offen*' 'feat/offen'
    $d = Add-Worktree 'gast'; Add-Session 'local_gast' '' '' $false 'arbeitet darin' $d
    Assert-Kept 'offene Session, die nur darin arbeitet' $d '*local_gast*' 'feat/gast'
    $d = Add-Worktree 'lead-push'
    Assert-Kept 'lead-push bleibt immer' $d '*lead-push bleibt*' 'feat/lead-push'
    $d = Add-Worktree 'ohnestand'
    $standFile = Join-Path $sandbox '.claude\plans\leitung-stand.md'
    Move-Item $standFile "$standFile.weg"
    Assert-Kept 'ohne Stand-Datei sind die Sperren unbekannt' $d '*Stand fehlt*' 'feat/ohnestand'
    Move-Item "$standFile.weg" $standFile
    $d = Add-Worktree 'behalten'
    Assert-Kept 'Zeile bleibt: im Stand' $d '*bleibt:*' 'feat/behalten'
    $d = Add-Worktree 'gesperrt'
    Assert-Kept 'unter ## Sperren genannt' $d '*Sperren*' 'feat/gesperrt'
    $r = Invoke-Remove $sandbox -Remove
    Check 'Haupt-Checkout wird abgelehnt' ($r.Code -eq 1 -and (Test-Path (Join-Path $sandbox 'a.txt'))) "(Exit $($r.Code): $($r.Text))"
    $r = Invoke-Remove (Join-Path $box 'gibtsnicht') -Remove
    Check 'fremder Pfad wird abgelehnt' ($r.Code -eq 1) "(Exit $($r.Code): $($r.Text))"

    Write-Host 'Private Liste geschuetzter Zweige (Stand ohne ## Sperren):'
    $standFile = Join-Path $sandbox '.claude\plans\leitung-stand.md'
    $standOld = [System.IO.File]::ReadAllText($standFile)
    Set-BoxFile $standFile "# Stand`nSprint: S99`nSprint-Start: 2030-01-01 10:00`nbleibt: feat/behalten (erfunden)`n`n## Offene Fragen an den Owner`n- erfunden`n"
    $d = Add-Worktree 'geschuetzt'
    Set-BoxFile $listFile ($list -replace '(?m)^feat/geschuetzt \|.*\n', '')
    $r = Invoke-Remove $d
    Check 'Gegenprobe: derselbe Zweig ohne Listen-Eintrag waere entfernbar' ($r.Code -eq 0 -and $r.Text -like '*Probelauf*feat/geschuetzt*') "(Exit $($r.Code): $($r.Text))"
    Set-BoxFile $listFile $list
    Assert-Kept 'nur in der Liste, nicht im Stand' $d '*protected-branches*' 'feat/geschuetzt'
    $d = Add-Worktree 'gross'
    Assert-Kept 'andere Gross-/Kleinschreibung schuetzt' $d '*protected-branches*' 'feat/gross'
    $d = Add-Worktree 'ohnestrich'
    Assert-Kept 'Zeile ohne | schuetzt' $d '*protected-branches*' 'feat/ohnestrich'
    $d = Add-Worktree 'geschuetzt-x'
    $r = Invoke-Remove $d
    Check 'Name nur als Teilstueck: schuetzt nicht' ($r.Code -eq 0 -and $r.Text -notlike '*protected-branches*') "(Exit $($r.Code): $($r.Text))"
    Move-Item $listFile "$listFile.weg"
    Assert-Kept 'ohne Liste bleibt alles' $d '*protected-branches.txt fehlt*' 'feat/geschuetzt-x'
    Set-BoxFile $listFile ''
    Assert-Kept 'leere Datei (0 Byte) gilt als fehlend' $d '*protected-branches.txt fehlt*' 'feat/geschuetzt-x'
    [System.IO.File]::WriteAllBytes($listFile, [byte[]](0xEF, 0xBB, 0xBF))
    Assert-Kept 'nur BOM gilt als fehlend' $d '*protected-branches.txt fehlt*' 'feat/geschuetzt-x'
    Set-BoxFile $listFile "`n   `n"
    Assert-Kept 'nur Leerraum gilt als fehlend' $d '*protected-branches.txt fehlt*' 'feat/geschuetzt-x'
    Set-BoxFile $listFile "# keine`n"
    $r = Invoke-Remove $d
    Check 'nur Kommentare: nichts geschuetzt' ($r.Code -eq 0) "(Exit $($r.Code): $($r.Text))"
    Remove-Item -LiteralPath $listFile; Move-Item "$listFile.weg" $listFile

    Write-Host 'Mehrere Ordner in einem Aufruf:'
    $a = Add-Worktree 'multi-a'; $b = Add-Worktree 'multi-b'
    $r = Invoke-Remove "$a,$b"
    Check 'Probelauf: Exit 1, a bleibt, b waere entfernbar' ($r.Code -eq 1 -and $r.Text -like "*BLEIBT: *multi-a*" -and $r.Text -like '*Probelauf*multi-b*' -and (Test-Path $b)) "(Exit $($r.Code): $($r.Text))"
    $r = Invoke-Remove "$a,$b" -Remove
    Check 'mit -Remove: b weg, a steht noch' ($r.Code -eq 1 -and -not (Test-Path $b) -and (Test-Path $a) -and (Test-Branch 'feat/multi-a')) "(Exit $($r.Code): $($r.Text))"
    $c = Add-Worktree 'multi-c'; $e = Add-Worktree 'multi-e'
    $r = Invoke-Remove "$c,$e"
    Check 'Gegenprobe beide frei: Exit 0' ($r.Code -eq 0 -and $r.Text -like '*multi-c*' -and $r.Text -like '*multi-e*') "(Exit $($r.Code): $($r.Text))"
    $r = Invoke-Remove "$(Join-Path $box 'gibtsnicht'),$c"
    Check 'fremder Pfad haelt den freien Ordner nicht auf' ($r.Code -eq 1 -and $r.Text -like '*Probelauf*multi-c*') "(Exit $($r.Code): $($r.Text))"
    $r = Invoke-Remove "$c,$c\" -Remove
    Check 'derselbe Ordner zweimal genannt: einmal entfernt, Exit 0' ($r.Code -eq 0 -and -not (Test-Path $c) -and @([regex]::Matches($r.Text, 'ENTFERNT')).Count -eq 1) "(Exit $($r.Code): $($r.Text))"
    $k = Join-Path $box 'wt\mit,komma'
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'feat/komma', $k)
    $r = Invoke-Remove $k
    Check 'vorhandener Ordner mit Komma im Namen bleibt ein Ordner' ($r.Code -eq 0 -and $r.Text -like '*Probelauf*mit,komma*') "(Exit $($r.Code): $($r.Text))"
    $m = Add-Worktree 'mit'; $f = Add-Worktree 'frei'
    $r = Invoke-Remove "$k,$f" -Remove
    Check 'Komma-Liste mit Ordner-Namen mit Komma: Fehler, nichts entfernt' ($r.Code -eq 2 -and $r.Text -like '*voller Pfad*' -and (Test-Path $m) -and (Test-Path $k) -and (Test-Path $f)) "(Exit $($r.Code): $($r.Text))"
    $used = @(@(Get-PSDrive -PSProvider FileSystem | ForEach-Object Name) + @([System.IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.Substring(0, 1) }))
    $drive = @([char[]](90..68) | ForEach-Object { "$_" } | Where-Object { $used -notcontains $_ })[0]
    if ($drive) {
        $r = Invoke-Remove "${drive}:\gibtsnicht,$f" -Remove
        Check 'Stueck auf fehlendem Laufwerk: Fehler dafuer, der freie Ordner ist trotzdem weg' ($r.Code -eq 2 -and $r.Text -like "*FEHLER: ${drive}:*" -and -not (Test-Path $f)) "(Exit $($r.Code): $($r.Text))"
    } else { Write-Host '  [SKIP] fehlendes Laufwerk: kein Buchstabe D bis Z frei' }
    Set-BoxFile $standFile $standOld

    $outside = Join-Path $box 'aussen'; Set-BoxFile (Join-Path $outside 'wichtig.txt') 'bleibt'
    $d = Add-Worktree 'verknuepft'
    New-Item -ItemType Junction -Path (Join-Path $d 'node_modules') -Target $outside | Out-Null
    Assert-Kept 'Verknuepfung im Ordner' $d '*Verkn*' 'feat/verknuepft'
    Check 'und das Ziel der Verknuepfung ist unberuehrt' (Test-Path (Join-Path $outside 'wichtig.txt'))

    Write-Host 'Plaene gehen vorher ins Archiv:'
    $d = Add-Worktree 'plan'; Set-BoxFile (Join-Path $d '.claude\plans\s99\nur-hier.md') 'erfundener Plan'
    $r = Invoke-Remove $d
    Check 'Probelauf nennt den Plan und kopiert nicht' ($r.Text -like '*nur-hier.md*' -and -not (Test-Path $archive)) "($($r.Text))"
    $r = Invoke-Remove $d -Remove
    $copy = Join-Path $archive 'worktrees\plan\plans\s99\nur-hier.md'
    Check 'gemeldet, gleich im Archiv, Ordner weg' ($r.Code -eq 0 -and $r.Text -like '*nur-hier.md*' -and (Test-Path $copy) -and [System.IO.File]::ReadAllText($copy) -ceq 'erfundener Plan' -and -not (Test-Path $d)) "(Exit $($r.Code): $($r.Text))"
    $d = Add-Worktree 'planziel'; Set-BoxFile (Join-Path $d '.claude\plans\p.md') 'neu'
    $old = Join-Path $archive 'worktrees\planziel\plans\p.md'; Set-BoxFile $old 'alt'
    Assert-Kept 'Archiv-Ziel mit anderem Inhalt: Ordner bleibt' $d '*anderem Inhalt*' 'feat/planziel'
    Check 'Plan und Archiv-Ziel unveraendert' ([System.IO.File]::ReadAllText($old) -ceq 'alt' -and [System.IO.File]::ReadAllText((Join-Path $d '.claude\plans\p.md')) -ceq 'neu')

    Write-Host 'Losgeloester Kopf:'
    $d = Add-Worktree 'los'; Invoke-SandboxGit @('checkout', '-q', '--detach') $d
    $r = Invoke-Remove $d -Remove
    Check 'Zweig feat/<Ordner> eingespielt: Ordner weg, Zweig geloescht' ($r.Code -eq 0 -and -not (Test-Path $d) -and -not (Test-Branch 'feat/los')) "(Exit $($r.Code): $($r.Text))"
    $d = Add-Worktree 'losoffen'; Add-Commit $d 'c.txt'; Invoke-SandboxGit @('checkout', '-q', '--detach', 'main') $d
    Assert-Kept 'Zweig mit offenem Commit, Kopf auf main' $d '*feat/losoffen*' 'feat/losoffen'
    $d = Add-Worktree 'losgithub'; Add-Commit $d 'd.txt'
    Invoke-SandboxGit @('config', 'remote.origin.url', (Join-Path $box 'nirgends'))
    Invoke-SandboxGit @('config', 'remote.origin.fetch', '+refs/heads/*:refs/remotes/origin/*')
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/feat/losgithub', 'feat/losgithub')
    Invoke-SandboxGit @('branch', '-q', '--set-upstream-to=origin/feat/losgithub', 'feat/losgithub')
    Invoke-SandboxGit @('checkout', '-q', '--detach', 'main') $d
    Assert-Kept 'dasselbe mit Gegenstueck bei GitHub' $d '*feat/losgithub*' 'feat/losgithub'
    $d = Add-Worktree 'nurliste' 'feat/anders'; Add-Commit $d 'e.txt'; Invoke-SandboxGit @('checkout', '-q', '--detach', 'main') $d
    Add-Session 'local_archiviert' $d 'feat/anders' $true
    Assert-Kept 'Zweig nur ueber die Session-Liste bekannt' $d '*feat/anders*' 'feat/anders'

    Write-Host 'Karte zeigt nur an:'
    Set-BoxFile (Join-Path $sandbox '.claude\sprint\lead.json') '{ "id": "local_leitung", "sprint": "s1", "since": "2026-01-01T00:00:00Z" }'
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/feat/alt', 'feat/voraus')
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/feat/geschuetzt', 'feat/geschuetzt')
    Add-Session 'local_geschuetzt' '' '' $false 'geschuetzt laut Liste'
    $before = @(& git -C $sandbox worktree list --porcelain) -join "`n"
    $out = @(& $pwsh -NoProfile -ExecutionPolicy Bypass -File $karte -MainRoot $sandbox -AppRoot $app -NoFetch) -join "`n"
    $code = $LASTEXITCODE
    Check 'Exit 0, offene Session gelistet, Leitung nicht' ($code -eq 0 -and $out -like '*local_offen*' -and $out -notlike '*local_leitung*') "(Exit $code`n$out)"
    Check 'Ordner mit offenem Zweig: bleibt, mit Grund' ($out -match '(?m)^- voraus: bleibt .*origin/main') "($out)"
    Check 'bleibt:-Zweig nie zum Loeschen vorgeschlagen' ($out -match '(?m)^- feat/behalten: bleibt' -and $out -notmatch '(?m)^- feat/behalten: eingespielt') "($out)"
    Check 'Zweig mit Ordner ist als solcher erkennbar' ($out -match '(?m)^- feat/offen: eingespielt, hat noch einen Arbeitsordner') "($out)"
    Check 'GitHub-Zweig mit offenem Commit wird nicht als erledigt gezeigt' ($out -match '(?m)^- feat/alt: 1 Commit') "($out)"
    Check 'nichts veraendert' ((@(& git -C $sandbox worktree list --porcelain) -join "`n") -ceq $before)
    Check 'Liste: Zweig lokal und bei GitHub bleibt' (@([regex]::Matches($out, '(?m)^- feat/geschuetzt: bleibt -- .*protected-branches')).Count -eq 2) "($out)"
    Check 'Liste: Session bleibt' ($out -match '(?m)^- .*\(local_geschuetzt\).* -- bleibt: .*protected-branches') "($out)"
    $saved = Join-Path $archive 'cleanup.txt'
    $shown = ($out -split "`n" | Where-Object { $_ -notlike 'Abgelegt: *' }) -join "`n"
    Check 'Liste liegt als cleanup.txt im Archiv, gleich der Anzeige' ((Test-Path $saved) -and [System.IO.File]::ReadAllText($saved) -ceq "$shown`n" -and $out -like "*Abgelegt: *cleanup.txt") "($out)"
    Move-Item $listFile "$listFile.weg"
    $out = @(& $pwsh -NoProfile -ExecutionPolicy Bypass -File $karte -MainRoot $sandbox -AppRoot $app -NoFetch) -join "`n"
    Check 'ohne Liste: erste Zeile sagt es, kein Ordner entfernbar' (($out -split "`n")[0] -like '*protected-branches.txt*fehlt*' -and $out -notmatch '(?m)^- \S+: entfernbar') "($out)"
    Check 'andere Liste: cleanup~2.txt, die erste bleibt' ((Test-Path (Join-Path $archive 'cleanup~2.txt')) -and [System.IO.File]::ReadAllText($saved) -ceq "$shown`n") "($out)"
    $null = & $pwsh -NoProfile -ExecutionPolicy Bypass -File $karte -MainRoot $sandbox -AppRoot $app -NoFetch
    Check 'gleiche Liste noch einmal: keine dritte Datei' (-not (Test-Path (Join-Path $archive 'cleanup~3.txt')))
    Move-Item "$listFile.weg" $listFile

    . (Join-Path $PSScriptRoot '..\lib\sprint_end_cleanup.ps1')
    $d = Add-Worktree 'eigen'
    $u = Get-SprintCloseWorktreeVerdict -Main $sandbox -Path $d -Sessions (Get-SprintEndSessions $sandbox $app) -StandText '' -Audit (Get-SprintCloseAudit $sandbox @($d)) -OwnDir $d
    Check 'der eigene Ordner wird abgelehnt' (@($u.Reasons | Where-Object { $_ -like '*eigene*' }).Count -eq 1) "($($u.Reasons -join '; '))"
    $u = Get-SprintCloseWorktreeVerdict -Main $sandbox -Path $d -Sessions $null -StandText '' -Audit (Get-SprintCloseAudit $sandbox @($d)) -OwnDir ''
    Check 'ohne Session-Liste: nicht feststellbar, bleibt' (@($u.Reasons | Where-Object { $_ -like '*Session-Liste*' }).Count -eq 1) "($($u.Reasons -join '; '))"

    # worktree_audit fragt beim Entfernen nur das Ziel; ohne Urteil fuer das Ziel bleibt der Ordner.
    $d = Add-Worktree 'nurziel'
    $u = Get-SprintCloseWorktreeVerdict -Main $sandbox -Path $d -Sessions @() -StandText 'x' -Audit (Get-SprintCloseAudit $sandbox @((Join-Path $box 'gibtsnicht'))) -OwnDir ''
    Check 'Urteil nur fuer einen anderen Pfad: liefert kein Urteil, bleibt' (@($u.Reasons | Where-Object { $_ -like '*kein Urteil*' }).Count -eq 1) "($($u.Reasons -join '; '))"
    $u = Get-SprintCloseWorktreeVerdict -Main $sandbox -Path $d -Sessions @() -StandText 'x' -Audit (Get-SprintCloseAudit $sandbox @($d)) -OwnDir ''
    Check 'Urteil nur fuer das Ziel: kein Grund aus worktree_audit' (-not @($u.Reasons | Where-Object { $_ -like '*worktree_audit*' -or $_ -like '*uncommittet*' }).Count) "($($u.Reasons -join '; '))"
    $r = Invoke-Remove (Join-Path $box 'wt\gibtsnicht') -Remove
    Check 'Pfad ohne Arbeitsordner: bleibt mit Grund' ($r.Code -ge 1 -and $r.Text -like '*gibtsnicht*') "(Exit $($r.Code): $($r.Text))"
    # Das Urteil entsteht beim Entfernen, nicht aus einer frueheren Liste: Was nach dem Blick oben dazukommt, haelt den Ordner.
    Set-BoxFile (Join-Path $d 'spaeter.txt') 'nach der Liste'
    Assert-Kept 'Aenderung nach dem ersten Urteil haelt den Ordner' $d '*uncommittet*' 'feat/nurziel'
} finally {
    Get-ChildItem -LiteralPath $box -Recurse -Force -Attributes ReparsePoint -ErrorAction SilentlyContinue | ForEach-Object { $_.Delete() }
    Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_end_cleanup_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_end_cleanup_test: gruen' -ForegroundColor Green }
exit ([Math]::Min($script:failed, 255))
