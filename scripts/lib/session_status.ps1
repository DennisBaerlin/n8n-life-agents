#Requires -Version 5.1
# session_status.ps1 -- Gemeinsames der Arbeiter-Seite (Hook .claude/hooks/session_status.ps1, scripts/dev/run_watched.ps1):
# Repo-Ort eines Ordners, Zeitformat, Kurztext ohne Pfade, atomares Schreiben. Dot-Sourcing, kein git-Aufruf (der Hook
# laeuft nach jedem Werkzeug). Tests: scripts/dev/session_status_hook_test.ps1, scripts/dev/run_watched_test.ps1.

# Main = Haupt-Checkout (dort liegen die Status-Zettel), Worktree = Ordnername des Checkouts; $null ausserhalb eines Repos.
function Get-SessionRepoPlace([string]$Start) {
    if (-not $Start -or -not [System.IO.Directory]::Exists($Start)) { return $null }
    $dir = [System.IO.DirectoryInfo]::new([System.IO.Path]::GetFullPath($Start))
    while ($dir) {
        $git = [System.IO.Path]::Combine($dir.FullName, '.git')
        if ([System.IO.Directory]::Exists($git) -or [System.IO.File]::Exists($git)) {
            $main = $dir.FullName
            if ([System.IO.File]::Exists($git)) {
                # Verlinkter Worktree: .git ist eine Datei "gitdir: <haupt>/.git/worktrees/<name>".
                $target = ([System.IO.File]::ReadAllText($git) -replace '^gitdir:\s*', '').Trim()
                if (-not [System.IO.Path]::IsPathRooted($target)) { $target = [System.IO.Path]::Combine($dir.FullName, $target) }
                if ($target -match '^(.+?)[\\/]\.git[\\/]worktrees[\\/][^\\/]+[\\/]?$') { $main = [System.IO.Path]::GetFullPath($Matches[1]) }
            }
            return @{ Main = $main; Worktree = $dir.Name }
        }
        $dir = $dir.Parent
    }
    return $null
}

# Hier und im Hook .NET statt Test-Path/Join-Path: das Laden des Management-Moduls kostet je Aufruf rund 50 ms.
function Get-SessionStatusDir([string]$Main) { return [System.IO.Path]::Combine($Main, '.claude', 'session-status') }

function Get-IsoTime([datetime]$Time) {
    return $Time.ToUniversalTime().ToString("yyyy-MM-dd'T'HH:mm:ss'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
}

# Kurztext fuer Zettel und Herzschlag: ohne Farbcodes, URLs, Adressen, Pfade und Benutzernamen (Repo ist oeffentlich,
# die Ausgabe des Lesers landet in Gespraechen).
function Get-ShortText([string]$Text, [int]$Max) {
    $t = $Text -replace "$([char]27)\[[0-9;?]*[A-Za-z]", ''
    $t = $t -replace '[A-Za-z][A-Za-z0-9+.-]*://\S*', ' ' -replace '\S+@\S+', ' ' -replace '\S*[\\/]\S*', ' '
    foreach ($name in @($env:USERNAME, $env:USER)) { if ($name -and $name.Length -ge 3) { $t = $t -replace [regex]::Escape($name), ' ' } }
    # Punktreihen (prek: "hook....Passed") wuerden das Ergebnis hinter die Laengengrenze schieben.
    $t = ($t -replace '\.{3,}', ' ... ' -replace '[\x00-\x1f]', ' ' -replace '\s+', ' ').Trim()
    if ($t.Length -gt $Max) { $t = $t.Substring(0, $Max).TrimEnd() }
    return $t
}

# Temp-Datei, dann ersetzen: ein Leser sieht nie eine halbe Datei. $false = nicht geschrieben (ein Leser ohne
# Loesch-Freigabe blockiert das Ersetzen); der alte Stand bleibt, Wiederholen ist Sache des Aufrufers.
function Write-AtomicText([string]$Path, [string]$Text, [int]$Tries = 5) {
    $tmp = "$Path.$PID.tmp"
    try {
        [System.IO.File]::WriteAllText($tmp, $Text, ([System.Text.UTF8Encoding]::new($false)))
        foreach ($try in 1..$Tries) {
            try {
                # [NullString]: ein $null wuerde zum leeren Sicherungs-Pfad.
                if ([System.IO.File]::Exists($Path)) { [System.IO.File]::Replace($tmp, $Path, [NullString]::Value) }
                else { [System.IO.File]::Move($tmp, $Path) }
                return $true
            } catch { [System.Threading.Thread]::Sleep(20) }
        }
        return $false
    } finally {
        if ([System.IO.File]::Exists($tmp)) { try { [System.IO.File]::Delete($tmp) } catch { } }
    }
}
