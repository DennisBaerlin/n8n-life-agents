#Requires -Version 7.6
# lead_handover_guard.ps1 -- PreToolUse-Hook fuer mcp__ccd_session__start_session mit drei Sperren:
# (1) Die alte Leitung startet nie die neue (Owner-Regel). Sie macht nur die Uebergabe (Stand, Tagebuch, Memory); die neue
#     Leitung startet der Owner selbst mit "du bist die Leitung". Abgelehnt wird jeder Start, dessen Auftrag (prompt, background, title,
#     name) die neue Session zur Leitung macht: Skill /sprint-lead oder /leitung, "du bist die Leitung", "du leitest", Titel "[Leitung] ..." oder
#     "Leitung S<n>". Erwaehnungen wie "Bericht an die Leitung" oder der Pfad leitung-stand.md bleiben frei. Gilt fuer jede Session.
# (2) Ein Sprint zur Zeit: Die Leitung startet nur Sessions des laufenden Sprints (Zeile "Sprint:" des Stands) und
#     im Uebergabe-Fenster gar keine. Logik und Meldungen: scripts/lib/sprint_end_order.ps1. Nur fuer die Leitung (CLAUDE_CODE_HOST_SESSION_ID
#     = Zeile 1 von .claude/lead_session.txt im Haupt-Checkout), dort fail-closed: ein nicht lesbarer Stand sperrt. Unter-Sessions: frei.
# (3) Kein Start mit eigenem Brief (prompt) ohne model: ohne Angabe erbt die neue Session das Modell der startenden, meist das teuerste.
#     Frei: Karte nur per proposal_id, Angebot nur mit Titel, context fork und target cloud (dort gibt es kein model). Jede Session.
# Usage (Hook):  pwsh -NoProfile -File scripts/dev/lead_handover_guard.ps1   (JSON auf stdin)
#        (Test): -Json '<Hook-Eingabe>' [-LeadId -SelfId -StandFile -LeadSince 'yyyy-MM-dd HH:mm']
# Ausgabe beim Ablehnen: hookSpecificOutput mit permissionDecision deny, Umlaute als \u-Escape. Exit 0.
# Test: scripts/dev/lead_handover_guard_test.ps1.
param([string]$Json, [string]$LeadId, [string]$SelfId, [string]$StandFile, [string]$LeadSince)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Write-Deny([string]$Reason) {
    $o = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $Reason } }
    Write-Output ($o | ConvertTo-Json -Compress -Depth 4 -EscapeHandling EscapeNonAscii)
    exit 0
}

$ti = $null
try {
    . (Join-Path $PSScriptRoot '..\lib\lead_start_text.ps1')   # Test-LeadStartText
    if (-not $Json) { $Json = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd() }
    $ti = ($Json | ConvertFrom-Json).tool_input
    $texts = foreach ($k in 'prompt', 'background', 'title', 'name') { if ($ti -and $ti.PSObject.Properties[$k]) { [string]$ti.$k } }
    if (Test-LeadStartText ($texts -join "`n")) {
        Write-Deny 'LEITUNGS-UEBERGABE-SPERRE: Die alte Leitung startet nie die neue (Owner-Regel). Nur Uebergabe: Stand, Tagebuch, Memory. Die neue Leitung startet der Owner selbst mit "du bist die Leitung" (docs/reference/sessions.md *Sprint-Ende*).'
    }
} catch { exit 0 }

# Letzte Pruefung jedes Auswegs: erst nach der Sprint-Sperre, deren "gar nicht starten" sonst eine Runde spaeter kaeme.
function Complete-Start {
    $arg = { param($k) if ($ti -and $ti.PSObject.Properties[$k]) { ([string]$ti.$k).Trim() } else { '' } }
    if ((& $arg 'prompt') -and -not (& $arg 'model') -and (& $arg 'context') -ne 'fork' -and (& $arg 'target') -ne 'cloud') {
        Write-Deny 'MODELL-SPERRE: Start mit eigenem Brief ohne model; die neue Session liefe auf dem Modell dieser Session. Sonnet ist Standard (Doku, Tests, Werkzeug), Opus nur fuer Design und Architektur, dann ausdruecklich (Skill sprint-lead; Modell je Rolle in config/process.json). model setzen und den Start wiederholen.'
    }
    exit 0
}

# Die Sprint-Sperre gilt nur der Leitung. Wer sie ist, entscheidet still (kein Repo, keine Leitungs-Datei: keine Leitung); danach fail-closed.
$self = if ($SelfId) { $SelfId } else { $env:CLAUDE_CODE_HOST_SESSION_ID }
if (-not $self) { Complete-Start }
$main = $null
try { $main = Split-Path -Parent ((git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir 2>$null) | Out-String).Trim() } catch { }
if (-not $LeadId) {
    if (-not $main) { Complete-Start }
    $leadFile = Join-Path $main '.claude\lead_session.txt'
    if (-not (Test-Path -LiteralPath $leadFile)) { Complete-Start }
    $LeadId = @([System.IO.File]::ReadAllLines($leadFile) | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0]
    if (-not $LeadSince) { $LeadSince = (Get-Item -LiteralPath $leadFile).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss') }
}
if (-not $LeadId -or $LeadId -ne $self) { Complete-Start }

$check = if ($main) { "& '" + (Join-Path $main 'scripts\dev\sprint_end_check.ps1') + "'" } else { '.\scripts\dev\sprint_end_check.ps1' }
try {
    . (Join-Path $PSScriptRoot '..\lib\sprint_end_order.ps1')
    if (-not $StandFile) { $StandFile = Join-Path $main '.claude\plans\leitung-stand.md' }
    $since = if ($LeadSince) { [datetime]::Parse($LeadSince, [cultureinfo]::InvariantCulture) } else { $null }
    $block = Get-SprintOrderStartBlock $ti (Read-SprintOrderText $StandFile) $since $check
} catch {
    Write-Deny "EIN-SPRINT-SPERRE: Die Pruefung ist nicht lesbar ($($_.Exception.Message)). Nicht umgehen; der Leitung bzw. dem Owner melden."
}
if ($block) { Write-Deny $block }
Complete-Start
