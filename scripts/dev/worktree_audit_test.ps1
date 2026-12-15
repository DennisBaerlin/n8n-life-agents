#Requires -Version 7.6
# Test von scripts/worktree_audit.ps1 an einem Wegwerf-Repo mit je einem Worktree pro Urteilsgrund: "sicher" nur ohne
# uncommittete Aenderungen, ohne ignorierte Datei, die es sonst nirgends gibt, ohne Commit nur im Reflog oder vor dem
# Basisstand, nicht gesperrt und mit vorhandenem Ordner; fehlt eine Tatsache, "unklar". Dazu: der Lauf aendert nichts.
# Kein Netz, kein Docker.
# Usage:  .\scripts\dev\worktree_audit_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$audit = Join-Path $PSScriptRoot '..\worktree_audit.ps1'
$failed = 0
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment   # im Commit-Hook setzt git GIT_DIR & Co.: ohne das traefe das Wegwerf-Repo das echte
$box = Join-Path $env:TEMP ('wt_audit_' + [guid]::NewGuid().ToString('N'))
$sandbox = Join-Path $box 'main'
New-Item -ItemType Directory -Force $sandbox | Out-Null

function Assert-That([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}
function Add-Worktree([string]$Name) {
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', $Name, (Join-Path $box $Name))
    return (Join-Path $box $Name)
}
function Set-BoxFile([string]$Path, [string]$Text) {
    New-Item -ItemType Directory -Force (Split-Path $Path) | Out-Null
    [System.IO.File]::WriteAllText($Path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}
function Add-Commit([string]$Dir, [string]$File, [string]$Text) {
    Set-BoxFile (Join-Path $Dir $File) $Text
    Invoke-SandboxGit @('add', $File) $Dir
    Invoke-SandboxGit @('commit', '-q', '-m', $File) $Dir
}
# Ausgabe -> je Worktree-Ordnername @{ Verdict; Text }.
function Invoke-Audit([string[]]$More = @()) {
    $out = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $audit -Repo $sandbox @More)
    $res = @{ Code = $LASTEXITCODE; Raw = ($out -join "`n") }
    $name = $null
    foreach ($line in $out) {
        $m = [regex]::Match($line, '^\[(sicher|nicht sicher|unklar)\]\s+(.+?)\s+\(')
        if ($m.Success) { $name = Split-Path $m.Groups[2].Value -Leaf; $res[$name] = @{ Verdict = $m.Groups[1].Value; Text = $line } }
        elseif ($name -and $line -match '^\s+-') { $res[$name].Text += "`n$line" }
        else { $name = $null }
    }
    return $res
}
function Assert-Verdict($r, [string]$Name, [string]$Verdict, [string]$Why, [string]$Match = '') {
    $v = $r[$Name]
    Assert-That $Why ($v -and $v.Verdict -eq $Verdict -and (-not $Match -or $v.Text -match $Match)) "(erwartet $Verdict; bekommen: $(if ($v) { $v.Text } else { $r.Raw }))"
}

try {
    Initialize-GitSandbox $sandbox
    Set-BoxFile (Join-Path $sandbox '.gitignore') ".env`n.local/`n.claude/`n"
    Add-Commit $sandbox 'a.txt' 'a'
    Invoke-SandboxGit @('add', '.gitignore'); Invoke-SandboxGit @('commit', '-q', '-m', 'ignore')
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', 'HEAD')
    Set-BoxFile (Join-Path $sandbox '.env') 'KEY=erfunden'

    $null = Add-Worktree 'clean'
    $d = Add-Worktree 'stand'
    foreach ($f in 'lead_session.txt', 'sub_sessions.txt','substrate_reservations.txt', 'plans\leitung-stand.md') { Set-BoxFile (Join-Path $d ".claude\$f") 'alter Stand' }
    $d = Add-Worktree 'ownplan'; Set-BoxFile (Join-Path $d '.claude\plans\entwurf.md') 'nur hier'
    $null = Add-Worktree 'nolog'
    Remove-Item -LiteralPath (Join-Path $sandbox '.git\worktrees\nolog\logs\HEAD'), (Join-Path $sandbox '.git\logs\refs\heads\nolog')
    $d = Add-Worktree 'samecopy'; Set-BoxFile (Join-Path $d '.env') 'KEY=erfunden'
    $d = Add-Worktree 'ownenv'; Set-BoxFile (Join-Path $d '.env') 'KEY=anders'
    $d = Add-Worktree 'owndir'; Set-BoxFile (Join-Path $d '.local\notiz ä.md') 'nur hier'
    foreach ($flag in 'skip-worktree', 'assume-unchanged') {
        $d = Add-Worktree $flag
        Invoke-SandboxGit @('update-index', "--$flag", 'a.txt') $d
        Set-BoxFile (Join-Path $d 'a.txt') 'lokal geaendert'
    }
    $d = Add-Worktree 'dirty';Set-BoxFile (Join-Path $d 'neu.txt') 'x'
    $d = Add-Worktree 'ahead'; Add-Commit $d 'b.txt' 'b'
    $d = Add-Worktree 'picked'; Add-Commit $d 'c.txt' 'c'
    # Derselbe Inhalt als anderer Commit auf dem Basisstand (Rebase-Merge).
    Add-Commit $sandbox 'z.txt' 'z'
    Invoke-SandboxGit @('cherry-pick', 'picked')
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', 'HEAD')
    $d = Add-Worktree 'reflog'
    Invoke-SandboxGit @('checkout', '-q', '--detach') $d
    Add-Commit $d 'lost.txt' 'nur im reflog'
    Invoke-SandboxGit @('checkout', '-q', 'reflog') $d
    $null = Add-Worktree 'locked'; Invoke-SandboxGit @('worktree', 'lock', (Join-Path $box 'locked'))
    $d = Add-Worktree 'gone'; Remove-Item -LiteralPath $d -Recurse -Force

    $listBefore = (@(git -C $sandbox worktree list --porcelain) -join "`n")
    $index = Join-Path $sandbox '.git\worktrees\clean\index'
    # Neuer Zeitstempel ohne Inhaltsaenderung: ein schreibendes `git status` wuerde den Index jetzt auffrischen.
    (Get-Item (Join-Path $box 'clean\a.txt')).LastWriteTimeUtc = [datetime]::UtcNow.AddMinutes(-5)
    $stamp = (Get-Item $index).LastWriteTimeUtc.Ticks

    $r = Invoke-Audit
    Assert-That 'Lauf endet mit 0' ($r.Code -eq 0) "(Exit $($r.Code): $($r.Raw))"
    Assert-That 'Haupt-Checkout wird nicht bewertet' (-not $r.ContainsKey('main'))
    Assert-Verdict $r 'clean' 'sicher' 'sauber und gemergt: sicher'
    Assert-Verdict $r 'samecopy' 'sicher' 'ignorierte Datei mit gleicher Kopie im Haupt-Checkout: sicher'
    Assert-Verdict $r 'stand' 'sicher' 'veraltete Kopien der Koordinations-Dateien: sicher'
    Assert-Verdict $r 'ownplan' 'nicht sicher' 'eigene Plan-Datei' 'entwurf\.md'
    Assert-Verdict $r 'nolog' 'sicher' 'leeres HEAD-Reflog (frischer Worktree): sicher'
    Assert-Verdict $r 'ownenv' 'nicht sicher' 'abweichende .env' '\.env'
    Assert-Verdict $r 'owndir' 'nicht sicher' 'Datei in ignoriertem Ordner, Name mit Umlaut' 'notiz ä\.md'
    Assert-Verdict $r 'dirty' 'nicht sicher' 'uncommittete Datei' 'uncommittet'
    Assert-Verdict $r 'skip-worktree' 'nicht sicher' 'vor git status versteckte Aenderung (skip-worktree)' 'a\.txt'
    Assert-Verdict $r 'assume-unchanged' 'nicht sicher' 'vor git status versteckte Aenderung (assume-unchanged)' 'a\.txt'
    Assert-Verdict $r 'ahead' 'nicht sicher' 'Commit nur auf dem Branch' 'nicht in origin/main'
    Assert-Verdict $r 'picked' 'sicher' 'inhaltsgleich uebernommener Commit: sicher'
    Assert-Verdict $r 'reflog' 'nicht sicher' 'Commit nur im Reflog' 'Reflog'
    Assert-Verdict $r 'locked' 'nicht sicher' 'gesperrter Worktree' 'gesperrt'
    Assert-Verdict $r 'gone' 'unklar' 'fehlender Ordner: unklar' 'Ordner fehlt'

    Assert-That 'Lauf aendert keinen Worktree-Eintrag' ((@(git -C $sandbox worktree list --porcelain) -join "`n") -eq $listBefore)
    Assert-That 'Lauf schreibt keinen Index' ((Get-Item $index).LastWriteTimeUtc.Ticks -eq $stamp)

    $r = Invoke-Audit @('-Base', 'origin/gibtsnicht')
    Assert-Verdict $r 'clean' 'unklar' 'Basisstand unbekannt: unklar statt sicher' 'origin/gibtsnicht'
    Assert-Verdict $r 'dirty' 'nicht sicher' 'bekannter Grund bleibt trotz unbekannter Tatsache'

    # -AsObject: dieselben Urteile und Gruende wie im Text, nur als Objekte.
    $r = Invoke-Audit
    $obj = @(& $audit -Repo $sandbox -AsObject)
    $byName = @{}; foreach ($o in $obj) { $byName[(Split-Path $o.Path -Leaf)] = $o }
    $differ = @($r.Keys | Where-Object { $_ -notin 'Code', 'Raw' } | Where-Object {
            $reasons = @($r[$_].Text -split "`n" | Select-Object -Skip 1 | ForEach-Object { $_ -replace '^\s+- ', '' })
            -not $byName[$_] -or $byName[$_].Verdict -ne $r[$_].Verdict -or (@($byName[$_].Reasons) -join "`n") -cne ($reasons -join "`n")
        })
    Assert-That '-AsObject: je Worktree ein Objekt mit Urteil und Gruenden wie im Text' ($obj.Count -eq $r.Count - 2 -and -not $differ.Count) "($($obj.Count) Objekte; abweichend: $($differ -join ', '))"
    Assert-That '-AsObject: der Grund zu ignorierten Dateien steht einzeln, sonst leer' ($byName['ownenv'].IgnoredReason -match '\.env' -and $byName['ownenv'].Reasons -ccontains $byName['ownenv'].IgnoredReason -and $byName['dirty'].IgnoredReason -eq '')

    # -Path: je Ordner dasselbe Urteil wie im Lauf ueber alle, auch wo andere Ordner mitspielen koennten: derselbe Zweig in zwei
    # Ordnern, ein Ordner in einem anderen.
    Invoke-SandboxGit @('worktree', 'add', '-q', '-f', (Join-Path $box 'twin'), 'clean')
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'inner', (Join-Path $box 'ahead\inner'))
    $all = @(& $audit -Repo $sandbox -AsObject)
    $mismatch = @($all | Where-Object {
            $one = @(& $audit -Repo $sandbox -AsObject -Path $_.Path)
            $one.Count -ne 1 -or $one[0].Path -cne $_.Path -or $one[0].Verdict -cne $_.Verdict -or (@($one[0].Reasons) -join "`n") -cne (@($_.Reasons) -join "`n") -or $one[0].IgnoredReason -cne $_.IgnoredReason
        } | ForEach-Object { Split-Path $_.Path -Leaf })
    Assert-That "-Path: jeder der $($all.Count) Ordner allein bekommt dasselbe Urteil wie im Lauf ueber alle (mit twin, ahead\inner)" ($all.Count -eq 17 -and -not $mismatch.Count) "(abweichend: $($mismatch -join ', '))"
    $two = @(& $audit -Repo $sandbox -AsObject -Path ((Join-Path $box 'DIRTY').ToUpperInvariant()), ((Join-Path $box 'twin') -replace '\\', '/'))
    Assert-That '-Path: zwei Ordner, andere Schreibweise und / statt \' ($two.Count -eq 2 -and @($two | Where-Object { (Split-Path $_.Path -Leaf) -in 'dirty', 'twin' }).Count -eq 2) "($($two.Path -join ', '))"
    foreach ($case in @(@('Haupt-Checkout', $sandbox), @('unbekannter Ordner', (Join-Path $box 'gibtsnicht')), @('Ordner ausserhalb der Liste', $env:TEMP), @('unlesbarer Pfad', "C:\x`0y"))) {
        $none = @(& $audit -Repo $sandbox -AsObject -Path $case[1]); $code = $LASTEXITCODE
        Assert-That "-Path $($case[0]): kein Urteil, Exit 0" ($none.Count -eq 0 -and $code -eq 0) "($($none.Count) Objekte, Exit $code)"
    }

    # Nebeneinander geprueft: ein Ordner, in dem git scheitert (Verweis ins Leere), neben guten Ordnern.
    # git markiert die Datei .git unter Windows als versteckt; eine versteckte Datei laesst .NET nicht ueberschreiben.
    $d = Add-Worktree 'broken'; (Get-Item -LiteralPath (Join-Path $d '.git') -Force).Attributes = 'Normal'; Set-BoxFile (Join-Path $d '.git') "gitdir: $((Join-Path $box 'gibtsnicht') -replace '\\', '/')`n"
    $listed = @(git -C $sandbox worktree list --porcelain | Where-Object { $_ -like 'worktree *' } | Select-Object -Skip 1 | ForEach-Object { $_.Substring(9) })
    $key = { param($list) @($list | ForEach-Object { "$($_.Path)|$($_.Verdict)|$(@($_.Reasons) -join ';')|$($_.IgnoredReason)" }) -join "`n" }
    $sw = [System.Diagnostics.Stopwatch]::StartNew(); $seq = @(& $audit -Repo $sandbox -AsObject -Sequential); $seqMs = $sw.ElapsedMilliseconds
    $broken = @($seq | Where-Object { (Split-Path $_.Path -Leaf) -eq 'broken' })
    Assert-That 'git scheitert in einem Ordner: unklar mit Grund' ($broken.Count -eq 1 -and $broken[0].Verdict -eq 'unklar' -and @($broken[0].Reasons) -match 'nicht lesbar') "($(if ($broken) { "$($broken[0].Verdict): $($broken[0].Reasons -join '; ')" }))"
    Assert-That "nacheinander: je Ordner der Liste ein Urteil, in ihrer Reihenfolge ($($listed.Count) Ordner)" ($listed.Count -eq 18 -and (@($seq.Path) -join "`n") -ceq ($listed -join "`n")) "($($seq.Count) Urteile)"
    $parMs = @()
    foreach ($n in 1..3) {
        $sw.Restart(); $par = @(& $audit -Repo $sandbox -AsObject); $parMs += $sw.ElapsedMilliseconds
        Assert-That "nebeneinander, Lauf ${n}: Pfad, Urteil, Gruende und Reihenfolge wie nacheinander" ((& $key $par) -ceq (& $key $seq)) "($($par.Count) Urteile)"
    }
    Write-Host "  Laufzeit ueber $($listed.Count) Ordner: nacheinander $seqMs ms, nebeneinander $($parMs -join ' / ') ms"
    $text = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $audit -Repo $sandbox -Sequential) -join "`n"
    Assert-That 'Text-Ausgabe nacheinander gleich nebeneinander' ($text -ceq (Invoke-Audit).Raw)

    # Fehlt ein Urteil, gibt es keinen Bericht (Exit 2) statt einer kuerzeren Liste, nebeneinander wie nacheinander.
    foreach ($mode in @(@('nebeneinander'), @('nacheinander', '-Sequential'))) {
        $out = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $audit -Repo $sandbox -LoseBlock $seq[0].Path @($mode | Select-Object -Skip 1)) -join "`n"; $code = $LASTEXITCODE
        Assert-That "$($mode[0]): fehlendes Urteil endet mit Exit 2 ohne Bericht" ($code -eq 2 -and $out -match "17 Urteil\(e\) fuer 18 Ordner, Bericht verworfen" -and $out -notmatch '^\[') "(Exit ${code}: $out)"
    }
} finally {
    Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host "worktree_audit_test: $failed Fehler."
exit $failed
