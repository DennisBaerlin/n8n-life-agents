#Requires -Version 7.6
# ratchet_guard.ps1 -- Grenzen nie anheben (Owner-Charta, Root-CLAUDE.md): Groessen-Decken (scripts/build/size_budget.json) und
# Ausnahmelisten (scripts/build/*allowlist*.json, tests/util/*allowlist*.json) duerfen nur sinken. Jede Anhebung und jeder neue
# Eintrag braucht einen Owner-Vermerk decke fuer "<datei>#<eintrag>" (scripts/lib/owner_vermerk.ps1); die Meldung nennt den
# fertigen Aufruf fuer die Leitung. Erst die Ursache loesen (Datei teilen, Fund beheben), anheben nur auf Owner-Wort.
# Vergleich (scripts/lib/ratchet.ps1): Standard Index gegen HEAD (Commit-Hook); -Base/-Head vergleicht zwei Commits.
# Umzug ist keine Anhebung: Ein Eintrag in scripts/build/<lint>_allowlist.json, dessen Texte derselbe Stand als Literale aus
# dem Code des Lints entfernt (scripts/<lint>.ps1, scripts/lib/<lint>_*.ps1; nicht wieder eingefuegte Zeilen), zaehlt nicht;
# eine neue Datei nur, wenn jeder ihrer Eintraege so umzieht (Leser: scripts/lib/lint_allowlist.ps1).
# Regeln der Root-CLAUDE.md sind ebenfalls Grenzen: Eine geloeschte oder geaenderte Zeile (nicht leer, nicht an anderer Stelle derselben
# Datei wieder eingefuegt) braucht einen Vermerk decke fuer "CLAUDE.md#<kennung der entfernten Zeilen>-entfernt". Anlass: Platz unter
# der Byte-Grenze (doc_lint) wurde durch stilles Kuerzen fremder Regeln geschaffen. Neue Saetze bleiben frei.
# Ohne Haupt-Checkout-Vermerke (CI) zaehlt jedes Wachstum.
#
# Usage:  .\scripts\ratchet_guard.ps1                     # vorgemerkter Stand gegen HEAD
#         .\scripts\ratchet_guard.ps1 -Base main -Head HEAD
#         -RepoDir/-MainRoot nur fuer den Test (scripts/dev/ratchet_guard_test.ps1).
# Exit-Code 1 = mindestens eine Anhebung ohne Vermerk (Zahl in der Ausgabe), sonst 0.
param([string]$Base = 'HEAD', [string]$Head, [string]$RepoDir, [string]$MainRoot)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot 'lib\ratchet.ps1')
. (Join-Path $PSScriptRoot 'lib\owner_vermerk.ps1')

if (-not $RepoDir) { $RepoDir = $PSScriptRoot }
function Invoke-Git([string[]]$GitArgs) {
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try {
        $o = & git -C $RepoDir @GitArgs 2>$null
        if ($LASTEXITCODE -ne 0) { return $null }
        return ($o -join "`n")
    } finally { $ErrorActionPreference = $prev }
}
$RepoDir = (Invoke-Git @('rev-parse', '--show-toplevel')).Trim()
if (-not $MainRoot) { $MainRoot = Get-OwnerMainRoot $RepoDir }

$pattern = '^(scripts/build/(size_budget|[^/]*allowlist[^/]*)\.json|tests/util/[^/]*allowlist[^/]*\.json)$'
$listArgs = if ($Head) { @('ls-tree', '-r', '--name-only', $Head) } else { @('ls-files', '--cached') }
$files = @((Invoke-Git $listArgs) -split "`n" | Where-Object { $_ -match $pattern })
$baseFiles = @((Invoke-Git @('ls-tree', '-r', '--name-only', $Base)) -split "`n" | Where-Object { $_ -match $pattern })

$open = 0; $approved = 0; $moved = 0
foreach ($f in $files) {
    $newJson = if ($Head) { Invoke-Git @('show', "${Head}:$f") } else { Invoke-Git @('show', ":$f") }
    # Code, den derselbe Stand aus dem Lint dieser Liste entfernt: Quelle umgezogener Inline-Ausnahmen (Test-RatchetMoved).
    $removed = ''
    $src = @(Get-RatchetLintSources $f)
    if ($src.Count) {
        $diffArgs = if ($Head) { @('diff', '-U0', $Base, $Head, '--') + $src } else { @('diff', '--cached', '-U0', $Base, '--') + $src }
        $removed = Get-RatchetRemovedCode @((Invoke-Git $diffArgs) -split "`n")
    }
    if ($baseFiles -notcontains $f) {
        # Neue Datei: frei nur, wenn sie Eintraege hat und jeder aus dem Skript-Code umzieht; sonst braucht sie den Vermerk.
        $nf = Get-RatchetNewFileElements $newJson
        $stay = @($nf.Elements | Where-Object { -not (Test-RatchetMoved $_ $nf.Leaves $removed) })
        if ($nf.Elements.Count -and -not $stay.Count -and -not $nf.Opaque) {
            $moved += $nf.Elements.Count
            Write-Host "  [UMZUG] $f`: $($nf.Elements.Count) Eintrag/Eintraege aus dem Skript-Code, keine neue Ausnahme"
            continue
        }
        foreach ($s in $stay) { Write-Host "         nicht aus Skript-Code umgezogen: $s" }
        $items = @(@{ Key = 'neue-datei'; Old = $null; New = 1 })
    } else {
        # In size_budget.json sind rules und die Einzelwerte selbst Grenzen: Entfernen lockert, Hinzufuegen verschaerft.
        $limit = if ($f -eq 'scripts/build/size_budget.json') { '^(rules\[|sticky_chars$|headroom_pct$)' } else { $null }
        $items = Compare-RatchetJson (Invoke-Git @('show', "${Base}:$f")) $newJson $limit
        $leaves = Get-RatchetLeaves $newJson
        $items = @($items | Where-Object {
                $isMoved = ($null -eq $_.Old) -and ($null -ne $_.New) -and $_.Key.EndsWith(']') -and (Test-RatchetMoved $_.Key $leaves $removed)
                if ($isMoved) { $script:moved++; Write-Host "  [UMZUG] $f -> $($_.Key) (aus dem Skript-Code)" }
                -not $isMoved
            })
    }
    foreach ($it in $items) {
        # Kurz-Kennung statt Klartext: Eintraege enthalten Anfuehrungszeichen, die einen kopierten PowerShell-Aufruf brechen.
        # Der neue Wert gehoert zur Kennung: Ein Vermerk deckt genau eine Anhebung, nicht jede spaetere desselben Eintrags.
        $ref = "$f#$(Get-RatchetKeyId $it.Key)"
        if ($null -eq $it.New) { $ref += '-entfernt' } elseif ($null -ne $it.Old) { $ref += "=$($it.New)" }
        if (Test-OwnerVermerk $MainRoot 'decke' $ref) { $approved++; continue }
        $open++
        $what = if ($null -eq $it.Old) { 'neuer Eintrag' } elseif ($null -eq $it.New) { 'Grenze entfernt' } else { "steigt $($it.Old) -> $($it.New)" }
        Write-Host "  [FAIL] Grenze/Ausnahme ${what}: $f -> $($it.Key)" -ForegroundColor Red
        Write-Host "         Erst die Ursache loesen (Datei teilen, Fund beheben). Nur auf Owner-Wort: $(Get-OwnerVermerkHint 'decke' $ref)"
    }
}
$ruleArgs = if ($Head) { @('diff', '-U0', $Base, $Head, '--', 'CLAUDE.md') } else { @('diff', '--cached', '-U0', $Base, '--', 'CLAUDE.md') }
$ruleGone = @(Get-RatchetRuleRemovals @((Invoke-Git $ruleArgs) -split "`n"))
if ($ruleGone.Count) {
    # Eine Kennung fuer genau diese Entfernung: Ein Vermerk deckt nicht die naechste, andere Kuerzung.
    $ref = "CLAUDE.md#$(Get-RatchetKeyId ($ruleGone -join "`n"))-entfernt"
    if (Test-OwnerVermerk $MainRoot 'decke' $ref) { $approved++ }
    else {
        $open++
        Write-Host "  [FAIL] Regel entfernt oder geaendert: CLAUDE.md ($($ruleGone.Count) Zeile(n))" -ForegroundColor Red
        foreach ($l in $ruleGone) { $s = $l.Trim(); if ($s.Length -gt 90) { $s = $s.Substring(0, 90) + '...' }; Write-Host "         - $s" }
        Write-Host "         Platz nie durch Kuerzen fremder Regeln schaffen, sondern melden. Nur auf Owner-Wort: $(Get-OwnerVermerkHint 'decke' $ref)"
    }
}
if ($open) { Write-Host "ratchet_guard: $open Anhebung(en) ohne Owner-Wort (Owner-Charta: Grenzen nie anheben)." -ForegroundColor Red }
else { Write-Host "ratchet_guard: OK ($approved mit Owner-Vermerk, $moved aus Skript-Code umgezogen)" }
# Exit-Codes zaehlen modulo 256: 256 Funde ergaeben sonst 0 = gruen.
exit ([int]($open -gt 0))
