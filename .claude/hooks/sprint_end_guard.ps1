#Requires -Version 7.6
# PreToolUse-Waechter (Bash|PowerShell|Edit|Write|NotebookEdit hinter lib/guard_dispatch.ps1, dazu direkt fuer set_session_title, set_pinned,
# clear_session, archive_session): Die Leitung uebergibt nicht, solange die Sprint-Ende-Checkliste (/sprint-lead Abschnitt 7) etwas offen hat.
# Gesperrt ist nur ein SCHREIBWEG, Lesen bleibt frei:
#   Stand/Tagebuch nach .local/leitung-stand-archiv/ (Schritt 6)  -> verlangt Schritt 1-5 und eine Sprint-Ende-Quelle
#   Memory sprint-*-end-handover*.md (Schritt 7)                   -> verlangt Schritt 1-6
#   Uebergabe: Titel ohne [Leitung], set_pinned false, clear_session/archive_session auf sich, register_sub_session.ps1 -Handover,
#   Schreibweg auf .claude/lead_session.txt                       -> verlangt Schritt 1-7
#   Schreibweg auf die Stand-Datei leitung-stand.md, der die Zeile "Sprint:" wechselt -> nur frischer Stand nach archiviertem Vorgaenger
#   (ein Sprint zur Zeit, Logik und Meldung: scripts/lib/sprint_end_order.ps1)
# Wer ist die Leitung: CLAUDE_CODE_HOST_SESSION_ID = angemeldete Leitung im Haupt-Checkout (scripts/lib/session_role.ps1).
# Jede andere Session: kein Output. Fuer die Leitung fail-closed: eine kaputte Quelle (nicht lesbar) sperrt, es sei denn,
# der Owner hat sie per owner_vermerk.ps1 -Art sprintende entschuldigt. Kein Schalter. Logik: scripts/lib/sprint_end.ps1.
# Parameter -LeadId/-SelfId/-DataScript/-MainRoot nur fuer den Test: scripts/dev/sprint_end_guard_test.ps1.
# ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage; Umlaute der Meldung gehen als \u-Escape hinaus).
param([string]$HookInput, [string]$LeadId, [string]$SelfId, [string]$DataScript, [string]$MainRoot)
$inp = if ($PSBoundParameters.ContainsKey('HookInput')) { $HookInput } else { [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new($false)).ReadToEnd() }
try { $j = $inp | ConvertFrom-Json } catch { exit 0 }
$self = if ($SelfId) { $SelfId } else { $env:CLAUDE_CODE_HOST_SESSION_ID }
if (-not $self) { exit 0 }

$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
# Erst die reine Erkennung (billig, laeuft bei jedem Shell- und Datei-Aufruf jeder Session); Quellen-Bibliotheken und Leitungs-Abgleich nur nach einem Treffer.
. (Join-Path $repo 'scripts\lib\sprint_end.ps1')
$action = Get-SprintEndHandoverAction ([string]$j.tool_name) $j.tool_input $self
# Ein Sprint zur Zeit: jeder Schreibweg auf die Stand-Datei laeuft zusaetzlich durch die Pruefung der Zeile "Sprint:" (unten).
$tn = [string]$j.tool_name
$standHit = if ($tn -in @('Edit', 'Write')) { ([string]$j.tool_input.file_path) -match '(?i)leitung-stand\.md$' }
elseif ($tn -in @('Bash', 'PowerShell')) { ([string]$j.tool_input.command) -match '(?i)leitung-stand\.md' } else { $false }
if (-not $action -and -not $standHit) { exit 0 }
# Get-OwnerMainRoot; die Quellen-Bibliothek (sprint_end_data.ps1, laedt Docker-, Live- und Pin-Helfer) erst fuer eine Uebergabe-Handlung.
. (Join-Path $repo 'scripts\lib\owner_vermerk.ps1')
if (-not $MainRoot) { $MainRoot = Get-OwnerMainRoot $PSScriptRoot }
if (-not $MainRoot) { exit 0 }
if (-not $LeadId) {
    . (Join-Path $repo 'scripts\lib\session_role.ps1')
    # Die Sperre bindet die Leitung: Sie gilt fuer jede Kennung, die eine Quelle als Leitung nennt, und bei unlesbarer Quelle fuer jede.
    $sr = Get-SessionRole -MainRoot $MainRoot -SessionId $self
    $LeadId = if ($sr.LeadClaim -or $sr.LeadError) { $self } else { $null }
}
if (-not $LeadId -or $LeadId -ne $self) { exit 0 }

function Write-Deny([string]$Reason) {
    $o = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = $Reason } }
    [Console]::Out.Write(($o | ConvertTo-Json -Compress -Depth 5 -EscapeHandling EscapeNonAscii))
    exit 0
}

$check = "& '" + (Join-Path $MainRoot 'scripts\dev\sprint_end_check.ps1') + "'"
if ($standHit) {
    try {
        . (Join-Path $repo 'scripts\lib\sprint_end_order.ps1')
        $orderBlock = ''
        if ($tn -in @('Bash', 'PowerShell')) {
            $orderBlock = Get-SprintOrderShellBlock ([string]$j.tool_input.command) (Read-SprintOrderText (Join-Path $MainRoot '.claude\plans\leitung-stand.md'))
        } elseif (Test-SprintOrderStandPath ([string]$j.tool_input.file_path)) {
            $cur = Read-SprintOrderText ([string]$j.tool_input.file_path)
            $new = Get-SprintOrderEditResult $tn $j.tool_input $cur
            if ($null -ne $new) {
                $vorg = @((ConvertFrom-SprintEndStand $new).Vorgaenger)
                $archPath = if ($vorg.Count) { if ([System.IO.Path]::IsPathRooted($vorg[0])) { $vorg[0] } else { Join-Path $MainRoot $vorg[0] } } else { $null }
                $orderBlock = Get-SprintOrderStandBlock $cur $new (Read-SprintOrderText $archPath) $check
            }
        }
    } catch {
        Write-Deny ("EIN-SPRINT-SPERRE: Schreibweg auf den Stand - die Pruefung der Zeile 'Sprint:' ist nicht lesbar ($($_.Exception.Message)). Nicht umgehen; der Leitung bzw. dem Owner melden.")
    }
    if ($orderBlock) { Write-Deny $orderBlock }
}
if (-not $action) { exit 0 }
. (Join-Path $repo 'scripts\lib\sprint_end_data.ps1')

$what = switch ($action) {
    'archiv' { 'Stand und Tagebuch archivieren (Schritt 6)' }
    'memory' { 'Uebergabe-Memory schreiben (Schritt 7)' }
    default { 'Uebergabe (Leitung abmelden, Titel, Sitzung leeren)' }
}
try {
    $data = if ($DataScript) { & $DataScript } else { Get-SprintEndData $MainRoot $LeadId $null $null $true }
    $block = Get-SprintEndBlock (Invoke-SprintEnd $data) $action
} catch {
    Write-Deny ("SPRINT-ENDE-SPERRE: $what - die Pruefung ist nicht lesbar ($($_.Exception.Message)). Nicht umgehen; Pruefung von Hand: $check")
}
if (-not $block) { exit 0 }
Write-Deny ("SPRINT-ENDE-SPERRE: $what erst nach gruener Pruefung. $block. Pruefung: $check")
