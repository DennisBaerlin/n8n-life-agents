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
# -Outgoing prueft jeden Commit, den das Remote noch nicht kennt, einzeln gegen seine Eltern: So faellt auch auf, was ohne Haken entstand
# (cherry-pick, rebase, Fast-Forward eines fremden Stands). Je Commit statt ueber die ganze Spanne, damit die Kennung zum Vermerk des
# einzelnen Commits passt. Ein Merge zaehlt nur, wenn er gegenueber jedem Elternteil lockert. Gilt nur auf der Owner-Maschine.
#
# Usage:  .\scripts\ratchet_guard.ps1                     # vorgemerkter Stand gegen HEAD
#         .\scripts\ratchet_guard.ps1 -Base main -Head HEAD
#         .\scripts\ratchet_guard.ps1 -Outgoing [-Ref <ref>] [-Remote origin]   # vor dem Hochladen (prek pre-push)
#         -RepoDir/-MainRoot nur fuer den Test (scripts/dev/ratchet_guard_test.ps1).
# Exit-Code 1 = mindestens eine Anhebung ohne Vermerk (Zahl in der Ausgabe), sonst 0.
param([string]$Base = 'HEAD', [string]$Head, [switch]$Outgoing, [string]$Ref, [string]$Remote, [string]$RepoDir, [string]$MainRoot)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot 'lib\ratchet.ps1')
. (Join-Path $PSScriptRoot 'lib\owner_vermerk.ps1')

if (-not $RepoDir) { $RepoDir = $PSScriptRoot }
function Invoke-Git([string[]]$GitArgs) {
    $o = & git -C $RepoDir @GitArgs 2>$null
    if ($LASTEXITCODE -ne 0) { return $null }
    return ($o -join "`n")
}
$RepoDir = (Invoke-Git @('rev-parse', '--show-toplevel')).Trim()
if (-not $MainRoot) { $MainRoot = Get-OwnerMainRoot $RepoDir }

$pattern = '^(scripts/build/(size_budget|[^/]*allowlist[^/]*)\.json|tests/util/[^/]*allowlist[^/]*\.json)$'
$script:moved = 0

# Lockerungen von $From nach $To ('' = Index), ohne Vermerk-Pruefung. Je Fund: Ref (Vermerk), File, Key, Old, New; fuer Root-Regeln
# Key = 'CLAUDE.md' und Lines = entfernte Zeilen. Nur geaenderte Dateien lesen: Eine gleiche Datei kann nicht lockern.
function Get-RatchetFindings([string]$From, [string]$To) {
    $range = if ($To) { @($From, $To) } else { @('--cached', $From) }
    $changed = @((Invoke-Git (@('-c', 'core.quotepath=off', 'diff', '--name-only', '--no-renames', '--diff-filter=d') + $range)) -split "`n" | Where-Object { $_ })
    foreach ($f in @($changed | Where-Object { $_ -match $pattern })) {
        $newJson = Invoke-Git @('show', "${To}:$f")
        $oldJson = Invoke-Git @('show', "${From}:$f")
        # Code, den derselbe Stand aus dem Lint dieser Liste entfernt: Quelle umgezogener Inline-Ausnahmen (Test-RatchetMoved).
        $removed = ''
        $src = @(Get-RatchetLintSources $f)
        if ($src.Count) { $removed = Get-RatchetRemovedCode @((Invoke-Git (@('diff', '-U0') + $range + @('--') + $src)) -split "`n") }
        if ($null -eq $oldJson) {
            # Neue Datei: frei nur, wenn sie Eintraege hat und jeder aus dem Skript-Code umzieht; sonst braucht sie den Vermerk.
            $nf = Get-RatchetNewFileElements $newJson
            $stay = @($nf.Elements | Where-Object { -not (Test-RatchetMoved $_ $nf.Leaves $removed) })
            if ($nf.Elements.Count -and -not $stay.Count -and -not $nf.Opaque) {
                $script:moved += $nf.Elements.Count
                Write-Host "  [UMZUG] $f`: $($nf.Elements.Count) Eintrag/Eintraege aus dem Skript-Code, keine neue Ausnahme"
                continue
            }
            foreach ($s in $stay) { Write-Host "         nicht aus Skript-Code umgezogen: $s" }
            $items = @(@{ Key = 'neue-datei'; Old = $null; New = 1 })
        } else {
            # In size_budget.json sind rules und die Einzelwerte selbst Grenzen: Entfernen lockert, Hinzufuegen verschaerft.
            $limit = if ($f -eq 'scripts/build/size_budget.json') { '^(rules\[|sticky_chars$|headroom_pct$)' } else { $null }
            $leaves = Get-RatchetLeaves $newJson
            $items = Compare-RatchetJson $oldJson $newJson $limit   # erst zuweisen: direkt weitergeleitet kaeme die Liste als ein Objekt
            $items = @($items | Where-Object {
                    $isMoved = ($null -eq $_.Old) -and ($null -ne $_.New) -and $_.Key.EndsWith(']') -and (Test-RatchetMoved $_.Key $leaves $removed)
                    if ($isMoved) { $script:moved++; Write-Host "  [UMZUG] $f -> $($_.Key) (aus dem Skript-Code)" }
                    -not $isMoved
                })
        }
        foreach ($it in $items) {
            # Kurz-Kennung statt Klartext: Eintraege enthalten Anfuehrungszeichen, die einen kopierten PowerShell-Aufruf brechen.
            # Der neue Wert gehoert zur Kennung: Ein Vermerk deckt genau eine Anhebung, nicht jede spaetere desselben Eintrags.
            $id = "$f#$(Get-RatchetKeyId $it.Key)"
            if ($null -eq $it.New) { $id += '-entfernt' } elseif ($null -ne $it.Old) { $id += "=$($it.New)" }
            [pscustomobject]@{ Ref = $id; File = $f; Key = $it.Key; Old = $it.Old; New = $it.New; Lines = $null }
        }
    }
    if ($changed -contains 'CLAUDE.md') {
        $gone = @(Get-RatchetRuleRemovals @((Invoke-Git (@('diff', '-U0') + $range + @('--', 'CLAUDE.md'))) -split "`n"))
        if ($gone.Count) { New-RuleFinding $gone }
    }
}
# Eine Kennung fuer genau diese Entfernung: Ein Vermerk deckt nicht die naechste, andere Kuerzung.
function New-RuleFinding([string[]]$Lines) {
    return [pscustomobject]@{ Ref = "CLAUDE.md#$(Get-RatchetKeyId ($Lines -join "`n"))-entfernt"; File = 'CLAUDE.md'; Key = 'CLAUDE.md'; Old = $null; New = $null; Lines = $Lines }
}
# Zwei Funde meinen dieselbe Stelle: gleicher Schluessel oder ein neues Element gegenueber einem Wert darin.
function Test-SameSpot($A, $B) {
    return $A.File -eq $B.File -and ($A.Key -eq $B.Key -or $A.Key.StartsWith($B.Key) -or $B.Key.StartsWith($A.Key))
}
# Ein Merge lockert nur, was er gegenueber JEDEM Elternteil lockert: Was eine Seite schon hat, wurde dort geprueft.
function Get-MergeFindings([object[]]$PerParent) {
    $first = @($PerParent[0].Found); $rest = @($PerParent | Select-Object -Skip 1)
    foreach ($a in $first) {
        if ($a.Key -eq 'CLAUDE.md') {
            $lines = $a.Lines
            foreach ($p in $rest) { $other = @($p.Found | Where-Object { $_.Key -eq 'CLAUDE.md' } | ForEach-Object { $_.Lines }); $lines = @($lines | Where-Object { $other -ccontains $_ }) }
            if ($lines.Count) { New-RuleFinding $lines }
            continue
        }
        $same = @(foreach ($p in $rest) { , @($p.Found | Where-Object { $_.Key -ne 'CLAUDE.md' -and (Test-SameSpot $a $_) }) })
        if (@($same | Where-Object { -not @($_).Count }).Count) { continue }
        # Ein Wert mit Vorgaenger nennt die Anhebung genauer als ein neues Element.
        @(@($a) + @($same | ForEach-Object { $_ }) | Where-Object { $null -ne $_.Old }) + @($a) | Select-Object -First 1
    }
}

$open = 0; $approved = 0
function Show-Findings([object[]]$Found, [string]$Where) {
    foreach ($it in $Found) {
        if (Test-OwnerVermerk $MainRoot 'decke' $it.Ref) { $script:approved++; continue }
        $script:open++
        if ($it.Lines) {
            Write-Host "  [FAIL] ${Where}Regel entfernt oder geaendert: CLAUDE.md ($($it.Lines.Count) Zeile(n))" -ForegroundColor Red
            foreach ($l in $it.Lines) { $s = $l.Trim(); if ($s.Length -gt 90) { $s = $s.Substring(0, 90) + '...' }; Write-Host "         - $s" }
            Write-Host "         Platz nie durch Kuerzen fremder Regeln schaffen, sondern melden. Nur auf Owner-Wort: $(Get-OwnerVermerkHint 'decke' $it.Ref)"
            continue
        }
        $what = if ($null -eq $it.Old) { 'neuer Eintrag' } elseif ($null -eq $it.New) { 'Grenze entfernt' } else { "steigt $($it.Old) -> $($it.New)" }
        Write-Host "  [FAIL] ${Where}Grenze/Ausnahme ${what}: $($it.File) -> $($it.Key)" -ForegroundColor Red
        Write-Host "         Erst die Ursache loesen (Datei teilen, Fund beheben). Nur auf Owner-Wort: $(Get-OwnerVermerkHint 'decke' $it.Ref)"
    }
}

if ($Outgoing) {
    . (Join-Path $PSScriptRoot 'lib\owner_machine.ps1')
    if (-not (Test-OwnerMachine $MainRoot)) { Write-Host '  [skip] keine Owner-Maschine: dort liegen die Vermerke' -ForegroundColor DarkGray; exit 0 }
    if (-not $Ref) { $Ref = if ($env:PRE_COMMIT_TO_REF) { $env:PRE_COMMIT_TO_REF } else { 'HEAD' } }
    if (-not $Remote) { $Remote = if ($env:PRE_COMMIT_REMOTE_NAME) { $env:PRE_COMMIT_REMOTE_NAME } else { 'origin' } }
    if ($Ref -match '^0+$') { exit 0 }   # Loeschen eines Branches macht keinen Commit oeffentlich
    if (-not (Invoke-Git @('rev-parse', '--verify', '--quiet', "$Ref^{commit}"))) { Write-Host "  [FAIL] Stand '$Ref' nicht aufloesbar" -ForegroundColor Red; exit 1 }
    # Nur Commits mit Bezug zu den Grenz-Dateien; --full-history zeigt auch Merges, die von beiden Eltern abweichen.
    $log = Invoke-Git @('log', '--full-history', '--reverse', '--format=%H %P', $Ref, '--not', "--remotes=$Remote", '--', 'CLAUDE.md', 'scripts/build', 'tests/util')
    if ($null -eq $log) { Write-Host '  [FAIL] ausgehende Commits nicht lesbar' -ForegroundColor Red; exit 1 }
    $seen = 0
    foreach ($row in @($log -split "`n" | Where-Object { $_ })) {
        $ids = $row -split ' '
        $parents = @($ids | Select-Object -Skip 1)
        if (-not $parents.Count) { continue }
        $seen++
        $per = @(foreach ($p in $parents) { [pscustomobject]@{ Found = @(Get-RatchetFindings $p $ids[0]) } })
        $found = if ($parents.Count -gt 1) { @(Get-MergeFindings $per) } else { $per[0].Found }
        Show-Findings $found "$($ids[0].Substring(0, 9)): "
    }
    if ($open) { Write-Host "ratchet_guard -Outgoing: $open Anhebung(en) ohne Owner-Wort in ausgehenden Commits (Owner-Charta: Grenzen nie anheben)." -ForegroundColor Red }
    else { Write-Host "ratchet_guard -Outgoing: OK ($seen Commit(s) mit Bezug zu Grenz-Dateien, $approved mit Owner-Vermerk)" }
    exit ([int]($open -gt 0))
}

Show-Findings @(Get-RatchetFindings $Base $Head) ''
if ($open) { Write-Host "ratchet_guard: $open Anhebung(en) ohne Owner-Wort (Owner-Charta: Grenzen nie anheben)." -ForegroundColor Red }
else { Write-Host "ratchet_guard: OK ($approved mit Owner-Vermerk, $script:moved aus Skript-Code umgezogen)" }
# Exit-Codes zaehlen modulo 256: 256 Funde ergaeben sonst 0 = gruen.
exit ([int]($open -gt 0))
