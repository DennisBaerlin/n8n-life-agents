#Requires -Version 7.6
# routine_check.ps1 -- vergleicht die geplanten Aufgaben der Desktop-App mit der Liste
# .claude/skills/routine-rahmen/routinen.json und die Liste mit dem Skill-Baum. Nur lesen.
#
# Usage:
#   .\scripts\dev\routine_check.ps1              # Liste, Skills und Kalender
#   .\scripts\dev\routine_check.ps1 -NurRepo     # ohne Kalender (Commit-Haken, GitHub)
#   .\scripts\dev\routine_check.ps1 -Umstellung  # solange die Eintraege noch nicht auf den Zeiger umgestellt sind
#
# Voraussetzung: Der Kalender-Vergleich braucht Windows mit der Desktop-App und git; -NurRepo laeuft ueberall.
# Die Ablage der geplanten Aufgaben ist ein internes Format der App ohne Zusage. Fehlen Datei, scheduledTasks oder
# enabled oder ist sie kein JSON, meldet das Skript "nicht geprüft" mit Exit 255; das bleibt rot, auch als Nachweis
# fuer "fertig", bis das Lesen angepasst ist.
# Ausgegeben werden nur Kennungen und Takt, nie Texte der Eintraege; Eintraege anderer Projekte erscheinen gar nicht.
# Exit-Code = Zahl der Abweichungen, 255 = nicht geprueft. Test: scripts/dev/routine_check_test.ps1.
param(
    [string]$Root = (Join-Path $PSScriptRoot '..' '..'),
    # Haupt-Checkout: Dorthin zeigen die Eintraege, auch wenn der Lauf in einem Worktree steht.
    [string]$MainRoot,
    [string]$Registry,
    [switch]$NurRepo,
    [switch]$Umstellung
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

# Ein unerwarteter Fehler nennt nur die Zeile: Die Meldung selbst koennte aus der Ablage zitieren.
trap { Write-Host "nicht geprüft: Skriptfehler in Zeile $($_.InvocationInfo.ScriptLineNumber)" -ForegroundColor Red; exit 255 }

$script:gaps = 0

function Write-Gap([string]$Subject, [string]$Text) {
    Write-Host "ABWEICHUNG  ${Subject}: $Text" -ForegroundColor Red
    $script:gaps++
}

# Was erst die Umstellung der Eintraege herstellt, zaehlt mit -Umstellung nicht.
function Write-Unswitched([string]$Subject, [string]$Text) {
    if ($Umstellung) { Write-Host "ERWARTET    ${Subject}: $Text" -ForegroundColor Yellow } else { Write-Gap $Subject $Text }
}

function Stop-Unchecked([string]$Why) {
    Write-Host "Kalender nicht geprüft: $Why" -ForegroundColor Red
    exit 255
}

# Text einer SKILL.md ohne Frontmatter; $null, wenn die Datei fehlt oder nicht lesbar ist.
function Read-TaskBody([string]$Path) {
    if (-not $Path) { return $null }
    try { $text = [System.IO.File]::ReadAllText($Path) } catch { return $null }
    return ($text.Replace("`r`n", "`n") -replace '(?s)\A---\n.*?\n---\n', '').Trim()
}

# --- Liste und Skill-Baum -----------------------------------------------------------------------------------------------
$skills = Join-Path (Resolve-Path -LiteralPath $Root).ProviderPath '.claude' 'skills'
try { $list = Get-Content -LiteralPath (Join-Path $skills 'routine-rahmen' 'routinen.json') -Raw | ConvertFrom-Json }
catch { Write-Gap 'Liste' 'routine-rahmen/routinen.json fehlt oder ist kein gültiges JSON'; exit 1 }

$routines = @($list.routines | Where-Object { $_ })
$retired = @($list.retired | Where-Object { $_ })
if (@('{repo}', '{skill}', '{taskId}' | Where-Object { -not "$($list.pointer)".Contains($_) })) { Write-Gap 'Liste' 'pointer braucht {repo}, {skill} und {taskId}' }
foreach ($r in $routines) {
    $missing = @('name', 'taskId', 'skill', 'cron', 'rhythm', 'result' | Where-Object { -not "$($r.$_)" })
    if ($missing) { Write-Gap 'Liste' "$($r.taskId): Feld fehlt: $($missing -join ', ')" }
}
$listed = @(@($routines) + @($retired) | ForEach-Object { "$($_.taskId)" } | Where-Object { $_ })
foreach ($double in @($listed | Group-Object | Where-Object Count -gt 1)) { Write-Gap 'Liste' "taskId $($double.Name) steht doppelt" }

foreach ($r in $routines) {
    $file = Join-Path $skills "$($r.skill)" 'SKILL.md'
    if (-not (Test-Path -LiteralPath $file)) { Write-Gap $r.skill "Skill fehlt (.claude/skills/$($r.skill)/SKILL.md)" }
    elseif ([System.IO.File]::ReadAllText($file) -notmatch '/routine-rahmen\b') { Write-Gap $r.skill 'verweist nicht auf /routine-rahmen' }
}
foreach ($dir in @(Get-ChildItem -LiteralPath $skills -Directory -Filter 'routine-*')) {
    if ($dir.Name -ne 'routine-rahmen' -and $dir.Name -notin @($routines | ForEach-Object { $_.skill })) { Write-Gap $dir.Name 'Skill steht nicht in der Liste' }
}

if ($NurRepo) {
    Write-Host "$($routines.Count) Routinen der Liste gegen die Skills geprüft, $script:gaps Abweichung(en)."
    exit ([Math]::Min($script:gaps, 254))
}

# --- Kalender ------------------------------------------------------------------------------------------------------------
if (-not $MainRoot) {
    $common = git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir
    if ($LASTEXITCODE -ne 0) { Stop-Unchecked 'Haupt-Checkout nicht bestimmbar (git)' }
    $MainRoot = Split-Path -Parent $common
}
$MainRoot = [System.IO.Path]::GetFullPath($MainRoot).TrimEnd('\', '/')
if (-not $Registry) {
    if (-not $env:LOCALAPPDATA) { Stop-Unchecked 'die Ablage der App gibt es nur unter Windows' }
    $Registry = Join-Path $env:LOCALAPPDATA 'Claude-Data' 'claude_*' 'claude-code-sessions' '*' '*' 'scheduled-tasks.json'
}
$files = @(Get-ChildItem -Path $Registry -File -ErrorAction SilentlyContinue)
if (-not $files) { Stop-Unchecked 'keine Ablage der geplanten Aufgaben gefunden' }
$entries = @(foreach ($f in $files) {
        try { $data = Get-Content -LiteralPath $f.FullName -Raw | ConvertFrom-Json } catch { Stop-Unchecked 'die Ablage ist kein gültiges JSON' }
        if ($null -eq $data -or -not $data.PSObject.Properties['scheduledTasks']) { Stop-Unchecked 'die Ablage hat ein unbekanntes Format' }
        $data.scheduledTasks
    })

# Zum Repo gehoert ein Eintrag, wenn die Liste seine Kennung nennt, er im Haupt-Checkout laeuft oder sein Text den
# Ordner des Repos nennt. Alle anderen fallen hier raus und erscheinen nirgends.
$mention = '[\\/]' + [regex]::Escape((Split-Path -Leaf $MainRoot)) + '(?![\w-])'
$own = @(foreach ($e in $entries) {
        $body = Read-TaskBody "$($e.filePath)"
        $inRepo = "$($e.cwd)" -and [System.IO.Path]::GetFullPath("$($e.cwd)").TrimEnd('\', '/') -eq $MainRoot
        if (-not ($inRepo -or "$($e.id)" -in $listed -or $body -match $mention)) { continue }
        if (-not $e.PSObject.Properties['enabled']) { Stop-Unchecked "Eintrag $($e.id) sagt nicht, ob er an ist" }
        [pscustomobject]@{ Id = "$($e.id)"; Cron = "$($e.cronExpression)"; Enabled = [bool]$e.enabled; Body = $body }
    })

foreach ($r in $routines) {
    $found = @($own | Where-Object Id -eq $r.taskId)
    if (-not $found) { Write-Gap $r.taskId 'fehlt im Kalender'; continue }
    $pointer = "$($list.pointer)".Replace('{repo}', $MainRoot).Replace('{skill}', "$($r.skill)").Replace('{taskId}', "$($r.taskId)")
    foreach ($e in $found) {
        $ok = $true
        if (-not $e.Enabled) { Write-Gap $r.taskId 'im Kalender abgeschaltet'; $ok = $false }
        if ($e.Cron -ne $r.cron) { Write-Gap $r.taskId "Takt ist '$($e.Cron)', die Liste sagt '$($r.cron)'"; $ok = $false }
        if ($null -eq $e.Body) { Write-Gap $r.taskId 'SKILL.md des Eintrags fehlt oder ist nicht lesbar'; $ok = $false }
        elseif ($e.Body -cne $pointer) { Write-Unswitched $r.taskId 'Text des Eintrags ist nicht der Zeiger aus der Liste'; $ok = $false }
        if ($ok) { Write-Host "ok          $($r.taskId)" }
    }
}

foreach ($e in @($own | Where-Object { $_.Id -notin @($routines | ForEach-Object { $_.taskId }) })) {
    $old = @($retired | Where-Object taskId -eq $e.Id)
    if ($old) {
        # "pending": faellt erst spaeter weg und darf bis dahin an sein.
        if (-not $old[0].pending -and $e.Enabled) { Write-Unswitched $e.Id 'fällt weg und ist noch an' }
    }
    # Eintraege ohne Takt laufen einmal und sind keine Routine.
    elseif ($e.Enabled -and $e.Cron) { Write-Gap $e.Id 'läuft für dieses Repo und steht weder in der Liste noch unter den weggefallenen' }
}

Write-Host "$($routines.Count) Routinen geprüft, $script:gaps Abweichung(en)."
exit ([Math]::Min($script:gaps, 254))
