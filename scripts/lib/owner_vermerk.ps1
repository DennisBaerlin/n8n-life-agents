#Requires -Version 7.6
# owner_vermerk.ps1 -- Owner-Vermerke: Die Leitung haelt ein Owner-Wort (Abnahme, Decke anheben, Push auf main/Tag, Merge nach integ ohne gruene Pruefungen) mit Wortlaut
# und Datum fest; Sperren (scripts/lib/rule_guards.ps1, scripts/ratchet_guard.ps1) pruefen nur, ob der passende Vermerk da ist.
# Schutz gegen Vergessen, nicht gegen Absicht (Owner-Charta, Root-CLAUDE.md): Wer den Vermerk ohne Owner-Wort schreibt, bricht die Regel.
# Ablage: .local/owner_vermerke/<art>-<12 hex von sha1(ref)>.md im Haupt-Checkout (gitignored, gilt fuer alle Worktrees).
# Ref: bei abnahme, push und merge-ungeprueft der volle Commit-Hash, bei decke "<datei>#<eintrag>" (genau wie ratchet_guard ihn meldet).
# Schreiber: scripts/dev/owner_vermerk.ps1. Tests: scripts/dev/rule_guards_test.ps1 (Abschnitt 7), scripts/dev/ratchet_guard_test.ps1.

$script:OwnerVermerkArten = @('abnahme', 'decke', 'push', 'merge-ungeprueft', 'sprintende')

function Get-OwnerMainRoot([string]$From) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $common = (& git -C $From rev-parse --path-format=absolute --git-common-dir 2>$null) } finally { $ErrorActionPreference = $prev }
    if (-not $common) { return $null }
    return (Split-Path -Parent ([string]$common).Trim())
}

function Get-OwnerVermerkPath([string]$MainRoot, [string]$Art, [string]$Ref) {
    $sha = [System.Security.Cryptography.SHA1]::Create()
    try { $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($Ref)) } finally { $sha.Dispose() }
    $hex = -join ($bytes[0..5] | ForEach-Object { $_.ToString('x2') })
    return (Join-Path $MainRoot (Join-Path '.local\owner_vermerke' "$Art-$hex.md"))
}

# Gueltig = Datei da, Zeile "Ref:" gleich dem Ref (Hash-Kollision ausgeschlossen) und ein nicht leerer Wortlaut.
function Test-OwnerVermerk([string]$MainRoot, [string]$Art, [string]$Ref) {
    if (-not $MainRoot -or -not $Ref) { return $false }
    $path = Get-OwnerVermerkPath $MainRoot $Art $Ref
    if (-not (Test-Path -LiteralPath $path)) { return $false }
    $text = [System.IO.File]::ReadAllText($path, [System.Text.UTF8Encoding]::new($false))
    $refOk = $false; $wortOk = $false
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^Ref:\s*(.+?)\s*$' -and $Matches[1] -eq $Ref) { $refOk = $true }
        if ($line -match '^Wortlaut:\s*\S') { $wortOk = $true }
    }
    return ($refOk -and $wortOk)
}

# Zeile fuer Sperr-Meldungen: der fertige Aufruf, den die Leitung nach dem Owner-Wort ausfuehrt.
function Get-OwnerVermerkHint([string]$Art, [string]$Ref) {
    return ".\scripts\dev\owner_vermerk.ps1 -Art $Art -Ref '$Ref' -Wortlaut '<Owner-Wortlaut>'"
}
