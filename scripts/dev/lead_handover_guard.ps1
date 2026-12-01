#Requires -Version 5.1
# lead_handover_guard.ps1 -- PreToolUse-Hook fuer mcp__ccd_session__start_session: Die alte Leitung startet nie die neue (Owner-Regel
# 01.12.2026). Sie macht nur die Uebergabe (Stand, Tagebuch, Memory); die neue Leitung startet der Owner selbst mit "du bist die
# Leitung". Abgelehnt wird jeder Start, dessen Auftrag (prompt, background, title, name) die neue Session zur Leitung macht:
# Skill /leitung, "du bist die Leitung", "du leitest", Titel "[Leitung] ..." oder "Leitung S<n>". Erwaehnungen wie "Bericht an die
# Leitung" oder der Pfad leitung-stand.md bleiben frei. Gilt fuer jede Session; still bei Fehlern.
# Usage (Hook):  powershell -NoProfile -File scripts/dev/lead_handover_guard.ps1   (JSON auf stdin)
#        (Test): -Json '<Hook-Eingabe>'
# Ausgabe beim Ablehnen: hookSpecificOutput mit permissionDecision deny. Exit 0. Test: scripts/dev/lead_handover_guard_test.ps1.
param([string]$Json)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$script:LeadStartRx = '(?i)(^|[\s(''"`])/leitung\b|du\s+bist\s+(jetzt\s+)?die\s+leitung|\bdu\s+leitest\b|\[leitung\]|\bleitung\s+(f(ue|ü)r\s+)?(sprint\s+)?s\d+\b'

function Test-LeadStartText([string]$Text) { return [bool]($Text -match $script:LeadStartRx) }

try {
    if (-not $Json) { $Json = [Console]::In.ReadToEnd() }
    $ti = ($Json | ConvertFrom-Json).tool_input
    $texts = foreach ($k in 'prompt', 'background', 'title', 'name') { if ($ti -and $ti.PSObject.Properties[$k]) { [string]$ti.$k } }
    if (Test-LeadStartText ($texts -join "`n")) {
        @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = 'LEITUNGS-UEBERGABE-SPERRE: Die alte Leitung startet nie die neue (Owner-Regel). Nur Uebergabe: Stand, Tagebuch, Memory. Die neue Leitung startet der Owner selbst mit "du bist die Leitung" (docs/reference/sessions.md *Sprint-Ende*).' } } | ConvertTo-Json -Compress -Depth 4
    }
} catch { }
exit 0
