#Requires -Version 7.6
# PreToolUse-Waechter (Bash|PowerShell|Edit|Write|NotebookEdit hinter lib/guard_dispatch.ps1, dazu direkt fuer set_session_title, set_pinned,
# clear_session, archive_session): Die Leitung uebergibt nicht, solange die Sprint-Ende-Checkliste (/leitung Abschnitt 4) etwas offen hat.
# Gesperrt ist nur ein SCHREIBWEG, Lesen bleibt frei:
#   Stand/Tagebuch nach .local/leitung-stand-archiv/ (Schritt 7)  -> verlangt Schritt 1-6 und eine Sprint-Ende-Quelle
#   Memory sprint-*-end-handover*.md (Schritt 8)                   -> verlangt Schritt 1-7
#   Uebergabe: Titel ohne [Leitung], set_pinned false, clear_session/archive_session auf sich, register_sub_session.ps1 -Handover,
#   Schreibweg auf .claude/lead_session.txt                       -> verlangt Schritt 1-8
# Wer ist die Leitung: CLAUDE_CODE_HOST_SESSION_ID = Zeile 1 von .claude/lead_session.txt im Haupt-Checkout (-Clear loescht sie nicht,
# nur -Handover). Jede andere Session: kein Output. Fuer die Leitung fail-closed: eine kaputte Quelle (nicht lesbar) sperrt, es sei denn,
# der Owner hat sie per owner_vermerk.ps1 -Art sprintende entschuldigt. Kein Schalter. Logik: scripts/lib/sprint_end.ps1.
# Parameter -LeadId/-SelfId/-DataScript/-MainRoot nur fuer den Test: scripts/dev/sprint_end_guard_test.ps1.
# ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage; Umlaute der Meldung gehen als \u-Escape hinaus).
param([string]$HookInput, [string]$LeadId, [string]$SelfId, [string]$DataScript, [string]$MainRoot)
$inp = if ($PSBoundParameters.ContainsKey('HookInput')) { $HookInput } else { [Console]::In.ReadToEnd() }
try { $j = $inp | ConvertFrom-Json } catch { exit 0 }
$self = if ($SelfId) { $SelfId } else { $env:CLAUDE_CODE_HOST_SESSION_ID }
if (-not $self) { exit 0 }

$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
# Erst die reine Erkennung (billig, laeuft bei jedem Shell- und Datei-Aufruf jeder Session); Quellen-Bibliotheken und Leitungs-Abgleich nur nach einem Treffer.
. (Join-Path $repo 'scripts\lib\sprint_end.ps1')
$action = Get-SprintEndHandoverAction ([string]$j.tool_name) $j.tool_input $self
if (-not $action) { exit 0 }
. (Join-Path $repo 'scripts\lib\sprint_end_data.ps1')
if (-not $MainRoot) { $MainRoot = Get-OwnerMainRoot $PSScriptRoot }
if (-not $MainRoot) { exit 0 }
if (-not $LeadId) {
    $leadFile = Join-Path $MainRoot '.claude\lead_session.txt'
    if (-not (Test-Path -LiteralPath $leadFile)) { exit 0 }
    $LeadId = @([System.IO.File]::ReadAllLines($leadFile) | ForEach-Object { $_.Trim() } | Where-Object { $_ })[0]
}
if (-not $LeadId -or $LeadId -ne $self) { exit 0 }

function Write-Deny([string]$Reason) {
    $o = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $Reason } }
    [Console]::Out.Write(($o | ConvertTo-Json -Compress -Depth 5 -EscapeHandling EscapeNonAscii))
    exit 0
}

$what = switch ($action) {
    'archiv' { 'Stand und Tagebuch archivieren (Schritt 7)' }
    'memory' { 'Uebergabe-Memory schreiben (Schritt 8)' }
    default { 'Uebergabe (Leitung abmelden, Titel, Sitzung leeren)' }
}
$check = "& '" + (Join-Path $MainRoot 'scripts\dev\sprint_end_check.ps1') + "'"
try {
    $data = if ($DataScript) { & $DataScript } else { Get-SprintEndData $MainRoot $LeadId $self $null $null $true }
    $block = Get-SprintEndBlock (Invoke-SprintEnd $data) $action
} catch {
    Write-Deny ("SPRINT-ENDE-SPERRE: $what - die Pruefung ist nicht lesbar ($($_.Exception.Message)). Nicht umgehen; Pruefung von Hand: $check")
}
if (-not $block) { exit 0 }
Write-Deny ("SPRINT-ENDE-SPERRE: $what erst nach gruener Pruefung. $block. Pruefung: $check")
