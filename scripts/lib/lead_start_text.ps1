#Requires -Version 7.6
# lead_start_text.ps1 -- erkennt einen Auftrag, der die neue Session zur Leitung macht: Skill /sprint-lead oder /leitung, "du bist die Leitung",
# "du leitest", Titel "[Leitung] ..." oder "Leitung S<n>". Eine Quelle fuer die Sperre scripts/dev/lead_handover_guard.ps1 und fuer
# scripts/dev/new_brief.ps1, das einen solchen Brief schon beim Schreiben ablehnt. Dot-sourcen.
# Test: scripts/dev/lead_handover_guard_test.ps1 (ueber das Hook-Skript), scripts/dev/new_brief_test.ps1.

$script:LeadStartRx = '(?i)(^|[\s(''"`])/(leitung|sprint-lead)\b|du\s+bist\s+(jetzt\s+)?die\s+leitung|\bdu\s+leitest\b|\[leitung\]|\bleitung\s+(f(ue|ü)r\s+)?(sprint\s+)?s\d+\b'

function Test-LeadStartText([string]$Text) { return [bool]($Text -match $script:LeadStartRx) }

# Die getroffene Stelle (fuer Meldungen); $null ohne Treffer.
function Get-LeadStartMatch([string]$Text) {
    $m = [regex]::Match($Text, $script:LeadStartRx)
    if ($m.Success) { return $m.Value.Trim() } else { return $null }
}
