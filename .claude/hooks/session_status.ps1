#Requires -Version 7.6
# Hook PostToolUse, Stop, Notification, StopFailure, SessionEnd: haelt den Status-Zettel dieser Session unter
# <Haupt-Checkout>/.claude/session-status/<session_id>.json (gitignored). Vertrag mit dem Leser der Leitung
# (scripts/lib/session_watch.ps1): state, since, last_beat, worktree, bg[{name,type}], waiting_for, hook, mode (permission_mode,
# nur Buchstaben; das Lagebild markiert Sessions, deren Modus von dem der Leitung abweicht); keine Pfade,
# keine Befehlszeilen, kein Nachrichtentext. Blockiert nie: keine Ausgabe, immer Exit 0; nach PostToolUse async (settings.json). ASCII-only.
# Test: scripts/dev/session_status_hook_test.ps1.
$ErrorActionPreference = 'Stop'
try {
    . "$PSScriptRoot\..\..\scripts\lib\session_status.ps1"

    $reader = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false))
    $raw = $reader.ReadToEnd().Trim()
    if (-not ($raw.StartsWith('{') -and $raw.EndsWith('}'))) { exit 0 }
    if ($raw.Length -lt 1000000) {
        $in = $raw | ConvertFrom-Json
    } else {
        # Grosse Werkzeug-Ausgaben (ab 1 MB) nicht ganz parsen (verschachteltes JSON von 1,6 MB braucht fast eine Sekunde je Hook-Aufruf): nur die Kopf-Felder greifen.
        $head = @{}
        foreach ($k in 'session_id', 'hook_event_name', 'agent_id', 'cwd', 'permission_mode') {
            $m = [regex]::Match($raw, '"' + $k + '"\s*:\s*"((?:[^"\\]|\\.)*)"')
            if ($m.Success) { $head[$k] = $m.Groups[1].Value.Replace('\\', '\') }
        }
        $in = [pscustomobject]$head
    }

    $id = [string]$in.session_id
    $hook = [string]$in.hook_event_name
    if ($id -notmatch '^[A-Za-z0-9-]{1,64}$') { exit 0 }
    # Falle: In Desktop-Sessions mit eigenem Worktree zeigt CLAUDE_PROJECT_DIR auf den Haupt-Checkout (die Hooks laufen
    # von dort). Den Worktree nennt nur cwd; cwd wandert aber mit cd, auch aus dem Repo hinaus.
    $project = Get-SessionRepoPlace $env:CLAUDE_PROJECT_DIR
    $here = Get-SessionRepoPlace ([string]$in.cwd)
    if ($here -and $project -and $here.Main -ne $project.Main) { $here = $null }
    $place = if ($here) { $here } else { $project }
    if (-not $place) { exit 0 }

    $dir = Get-SessionStatusDir $place.Main
    $file = [System.IO.Path]::Combine($dir, "$id.json")
    $oldState = ''; $oldSince = ''; $oldBg = @(); $oldWorktree = ''; $oldMode = ''
    if ([System.IO.File]::Exists($file)) {
        try {
            $text = [System.IO.File]::ReadAllText($file)
            $old = $text | ConvertFrom-Json
            $oldState = [string]$old.state
            $oldWorktree = [string]$old.worktree
            $oldMode = [string]$old.mode
            $oldBg = @($old.bg | Where-Object { $_ })
            # Aus dem Text, weil PowerShell 7 ISO-Zeiten beim Parsen in DateTime wandelt.
            if ($text -match '"since":\s*"([^"]+)"') { $oldSince = $Matches[1] }
        } catch { }
    }

    $bg = @()
    $waiting = ''
    switch ($hook) {
        'PostToolUse' {
            # Laeuft async (settings.json) und kann darum nach dem Stop/Notification-Hook ankommen: wurde der Zettel nach dem
            # Start dieses Prozesses geschrieben, ist dieser Aufruf veraltet (sonst stuende eine fertige Session auf working).
            # Geprueft hier und noch einmal direkt vor dem Schreiben; ein zweiter PostToolUse, der so ausfaellt, schadet nicht.
            $started = [System.Diagnostics.Process]::GetCurrentProcess().StartTime.ToUniversalTime()
            $isStale = { [System.IO.File]::Exists($file) -and [System.IO.File]::GetLastWriteTimeUtc($file) -gt $started }
            if (& $isStale) { exit 0 }
            # Ein Unteragent arbeitet neben dem beendeten Zug: die Hintergrund-Laeufe bleiben stehen.
            if ($in.agent_id -and $oldState -eq 'waiting_bg') { $state = 'waiting_bg'; $bg = $oldBg } else { $state = 'working' }
        }
        'Stop' {
            foreach ($t in @($in.background_tasks)) {
                if (-not $t -or [string]$t.status -match '^(completed|failed|killed|stopped)$') { continue }
                $type = Get-ShortText ([string]$t.type) 20
                $name = Get-ShortText ([string]$t.description) 40
                if (-not $name) { $name = if ($type) { $type } else { 'bg' } }
                $bg += [ordered]@{ name = $name; type = $type }
            }
            $state = if ($bg.Count) { 'waiting_bg' } else { 'done' }
        }
        'Notification' {
            switch ([string]$in.notification_type) {
                'permission_prompt' { $state = 'blocked'; $waiting = 'permission' }
                'idle_prompt' {
                    # Eine Antwort-Pause beendet keinen Hintergrund-Lauf.
                    if ($oldState -eq 'waiting_bg') { exit 0 }
                    $state = 'idle'; $waiting = 'input'
                }
                default { exit 0 }
            }
        }
        'StopFailure' { $state = 'api_error' }
        'SessionEnd' { $state = 'ended' }
        default { exit 0 }
    }

    $now = Get-IsoTime ([datetime]::Now)
    $since = if ($state -eq $oldState -and $oldSince) { $oldSince } else { $now }
    # Ausserhalb des Repos und bei Unteragenten (eigener Worktree moeglich) bleibt der bekannte Name.
    $worktree = if ($oldWorktree -and (-not $here -or $in.agent_id)) { $oldWorktree } else { $place.Worktree }
    # Fehlt das Feld oder ist es unerwartet, bleibt der bekannte Modus (nie freier Text im Zettel).
    $mode = [string]$in.permission_mode
    if ($mode -notmatch '^[A-Za-z]{1,24}$') { $mode = $oldMode }
    $note = [ordered]@{
        state = $state; since = $since; last_beat = $now; worktree = $worktree
        bg = [object[]]$bg; waiting_for = $waiting; hook = $hook; mode = $mode
    }
    $text = ConvertTo-Json $note -Depth 4 -Compress
    $null = [System.IO.Directory]::CreateDirectory($dir)
    if ($hook -eq 'PostToolUse' -and (& $isStale)) { exit 0 }
    $null = Write-AtomicText $file $text
} catch { }
exit 0
