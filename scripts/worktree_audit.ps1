#Requires -Version 7.6
# worktree_audit.ps1 -- sagt je Worktree (ohne den Haupt-Checkout), ob sein Ordner ohne Verlust weg koennte. Nur
# lesend: loescht, entsperrt und aendert nichts; was weg darf, entscheidet der Aufrufer.
#   sicher       = jede Tatsache bekannt: nicht gesperrt, nichts uncommittet, keine ignorierte Datei, die nicht gleich
#                  im Haupt-Checkout liegt, kein Commit nur im Reflog, alle Commits (auch inhaltsgleich) im Basisstand.
#   nicht sicher = mindestens ein Grund dagegen.
#   unklar       = nichts dagegen, aber eine Tatsache liess sich nicht ermitteln.
# Ob eine Session den Ordner gerade benutzt, weiss git nicht: das prueft der Aufrufer.
# Aufruf: .\scripts\worktree_audit.ps1 [-Repo <Checkout>] [-Base origin/main] [-AsObject] [-Path <Ordner>[,<Ordner>...]]
#         -AsObject gibt statt der Textzeilen je Worktree ein Objekt aus (Path, Branch, Verdict, Reasons, IgnoredReason = der Grund
#         zu den ignorierten Dateien, sonst leer).
#         -Path prueft nur diese Ordner (Gross-/Kleinschreibung und / oder \ egal); ein Pfad, der kein Worktree ist (auch der
#         Haupt-Checkout), bekommt kein Urteil. Verglichen wird der Text nach GetFullPath: Ein Ziel in anderer Schreibform
#         (Kurzname mit ~, Verknuepfung) trifft keinen Ordner, bekommt also kein Urteil, und der Ordner bleibt. Das Urteil je Ordner ist dasselbe wie ohne -Path: Jeder Grund unten liest nur den
#         eigenen Ordner, den Haupt-Checkout und die Refs des Repos, nie das Urteil eines anderen Worktrees.
# Exit-Code 0 = Bericht erstellt (auch mit "nicht sicher"), 2 = die Worktree-Liste ist nicht lesbar.
param([string]$Repo, [string]$Base = 'origin/main', [switch]$AsObject, [string[]]$Path)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Repo) { $Repo = Split-Path $PSScriptRoot -Parent }

# Dateien, deren Verlust niemand vermisst: Bau-Sperrdatei; die Koordinations-Dateien gelten nur im Haupt-Checkout
# (Skill /coordinate), ihre Kopie im Worktree ist ein alter Stand.
$harmless = @('docs/site/.hugo_build.lock', '.claude/plans/leitung-stand.md', '.claude/lead_session.txt',   # lint-ignore: erzeugte Datei, nicht immer da
    '.claude/sub_sessions.txt', '.claude/substrate_reservations.txt')

# Ausgabezeilen eines git-Aufrufs; $null = git ist gescheitert (die Tatsache ist unbekannt). --no-optional-locks: auch
# `git status` schreibt sonst den Index neu.
function Get-GitLines([string]$Dir, [string[]]$GitArgs) {
    $out = @(& git --no-optional-locks -C $Dir -c core.quotepath=false @GitArgs 2>$null); $code = $LASTEXITCODE
    if ($code -ne 0) { return $null }
    return , $out
}

function Test-SameFile([string]$A, [string]$B) {
    if (-not (Test-Path -LiteralPath $B -PathType Leaf)) { return $false }
    if ((Get-Item -LiteralPath $A -Force).Length -ne (Get-Item -LiteralPath $B -Force).Length) { return $false }
    return [System.Linq.Enumerable]::SequenceEqual([byte[]][System.IO.File]::ReadAllBytes($A), [byte[]][System.IO.File]::ReadAllBytes($B))
}

function Format-Names([string[]]$Names) {
    $shown = @($Names | Select-Object -First 5) -join ', '
    if ($Names.Count -gt 5) { $shown += " (+$($Names.Count - 5) weitere)" }
    return $shown
}

$list = Get-GitLines $Repo @('worktree', 'list', '--porcelain')
if ($null -eq $list) { Write-Host "worktree_audit: Worktree-Liste nicht lesbar in $Repo" -ForegroundColor Red; exit 2 }

# Bloecke der Porcelain-Ausgabe; der erste ist der Haupt-Checkout.
$trees = @(); $cur = $null
foreach ($line in $list) {
    $key, $value = $line -split ' ', 2
    if ($key -eq 'worktree') { $cur = @{ Path = $value; Branch = '(ohne Branch)'; Locked = $false }; $trees += $cur }
    elseif ($key -eq 'branch') { $cur.Branch = $value -replace '^refs/heads/', '' }
    elseif ($key -eq 'locked') { $cur.Locked = $true }
}
$main = $trees[0].Path
$count = @{ 'sicher' = 0; 'nicht sicher' = 0; 'unklar' = 0 }
$checked = @($trees | Select-Object -Skip 1)
if ($PSBoundParameters.ContainsKey('Path')) {
    # Ein Pfad, den .NET nicht aufloesen kann, trifft keinen Worktree (kein Urteil) statt den ganzen Lauf abzubrechen.
    $norm = { param($p) try { [System.IO.Path]::GetFullPath($p).Replace('\', '/').TrimEnd('/') } catch { '' } }
    $want = @($Path | Where-Object { $_ } | ForEach-Object { & $norm $_ } | Where-Object { $_ })
    $checked = @($checked | Where-Object { $want -contains (& $norm $_.Path) })
}

foreach ($t in $checked) {
    $against = @(); $unknown = @(); $ignoredReason = ''
    $dir = $t.Path
    if ($t.Locked) { $against += 'gesperrt (git worktree lock)' }
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
        $unknown += 'Ordner fehlt: Inhalt und Reflog nicht pruefbar'
    } else {
        try {
            $status = Get-GitLines $dir @('status', '--porcelain', '--untracked-files=all')
            if ($null -eq $status) { $unknown += 'Stand der Dateien nicht lesbar' }
            elseif ($status.Count) { $against += "$($status.Count) uncommittete Datei(en): $(Format-Names @($status | ForEach-Object { $_.Substring(3) }))" }

            # skip-worktree (S) und assume-unchanged (Kleinbuchstabe) verstecken eine Aenderung vor `git status`; ob eine
            # vorliegt, sagt git nicht, darum zaehlt jede so markierte Datei.
            $flags = Get-GitLines $dir @('ls-files', '-v')
            if ($null -eq $flags) { $unknown += 'Datei-Markierungen nicht lesbar' }
            else {
                $hidden = @($flags | Where-Object { $_ -cmatch '^[a-zS] ' } | ForEach-Object { $_.Substring(2) })
                if ($hidden.Count) { $against += "$($hidden.Count) Datei(en) vor git status versteckt (skip-worktree/assume-unchanged): $(Format-Names $hidden)" }
            }

            $ignored = Get-GitLines $dir @('ls-files', '--others', '--ignored', '--exclude-standard')
            if ($null -eq $ignored) { $unknown += 'ignorierte Dateien nicht lesbar' }
            else {
                $only = @($ignored | Where-Object { $_ -and $harmless -notcontains $_ -and -not (Test-SameFile (Join-Path $dir $_) (Join-Path $main $_)) })
                if ($only.Count) {
                    $ignoredReason = "$($only.Count) ignorierte Datei(en) ohne gleiche Kopie im Haupt-Checkout: $(Format-Names $only)"
                    $against += $ignoredReason
                }
            }

            # Das HEAD-Reflog verschwindet mit dem Worktree: Commits, die nur darueber erreichbar sind, gehen verloren.
            $log = Get-GitLines $dir @('log', '--walk-reflogs', '--format=%H', 'HEAD')
            # Leer ist eine Antwort (frischer Worktree: noch kein Eintrag); HEAD selbst zaehlt immer mit.
            if ($null -eq $log) { $unknown += 'Reflog nicht lesbar: verwaiste Commits nicht pruefbar' }
            else {
                $hashes = @(@('HEAD') + @($log) | Sort-Object -Unique)
                $lost = @()
                for ($i = 0; $i -lt $hashes.Count; $i += 200) {
                    $batch = @($hashes[$i..([Math]::Min($i + 199, $hashes.Count - 1))])
                    $res = Get-GitLines $dir (@('rev-list') + $batch + @('--not', '--branches', '--tags', '--remotes'))
                    if ($null -eq $res) { $unknown += 'Reflog-Commits nicht pruefbar'; break }
                    $lost += $res
                }
                $lost = @($lost | Sort-Object -Unique)
                if ($lost.Count) { $against += "$($lost.Count) Commit(s) nur im Reflog dieses Worktrees: $(Format-Names @($lost | ForEach-Object { $_.Substring(0, 8) }))" }
            }

            $ahead = Get-GitLines $dir @('rev-list', "$Base..HEAD")
            if ($null -eq $ahead) { $unknown += "Basisstand $Base nicht lesbar: Merge-Stand unbekannt" }
            elseif ($ahead.Count) {
                # cherry erkennt inhaltsgleich uebernommene Commits, uebergeht aber Merge-Commits.
                $cherry = Get-GitLines $dir @('cherry', $Base, 'HEAD')
                $merges = Get-GitLines $dir @('rev-list', '--merges', "$Base..HEAD")
                if ($null -eq $cherry -or $null -eq $merges) { $unknown += 'Merge-Stand nicht pruefbar' }
                else {
                    $open = @($cherry | Where-Object { $_.StartsWith('+', [StringComparison]::Ordinal) }).Count + $merges.Count
                    if ($open) { $against += "$open Commit(s) nicht in $Base" }
                }
            }
        } catch { $unknown += "Pruefung abgebrochen: $($_.Exception.Message)" }
    }
    $verdict = if ($against.Count) { 'nicht sicher' } elseif ($unknown.Count) { 'unklar' } else { 'sicher' }
    $count[$verdict]++
    if ($AsObject) {
        [pscustomobject]@{ Path = $dir; Branch = $t.Branch; Verdict = $verdict; Reasons = @($against + $unknown); IgnoredReason = $ignoredReason }
        continue
    }
    Write-Output "[$verdict] $dir ($($t.Branch))"
    foreach ($why in ($against + $unknown)) { Write-Output "  - $why" }
}

if (-not $AsObject) { Write-Output "worktree_audit: $($checked.Count) Worktree(s): $($count['sicher']) sicher, $($count['nicht sicher']) nicht sicher, $($count['unklar']) unklar (Basis $Base, Haupt-Checkout $main). Laufende Sessions sind nicht geprueft." }
exit 0
