#Requires -Version 7.6
# ratchet_guard.ps1 -- Grenzen nie anheben (Owner-Charta, Root-CLAUDE.md): Groessen-Decken (scripts/build/size_budget.json) und
# Ausnahmelisten (scripts/build/*allowlist*.json, tests/util/*allowlist*.json) duerfen nur sinken. Jede Anhebung und jeder neue
# Eintrag braucht einen Owner-Vermerk decke fuer "<datei>#<eintrag>" (scripts/lib/owner_vermerk.ps1); die Meldung nennt den
# fertigen Aufruf fuer die Leitung. Erst die Ursache loesen (Datei teilen, Fund beheben), anheben nur auf Owner-Wort.
# Vergleich (scripts/lib/ratchet.ps1): Standard Index gegen HEAD (Commit-Hook); -Base/-Head vergleicht zwei Commits.
# Umzug ist keine Anhebung: Ein Eintrag in scripts/build/<lint>_allowlist.json, dessen Texte derselbe Stand als Literale aus
# dem Code des Lints entfernt (scripts/<lint>.ps1, scripts/lib/<lint>_*.ps1; nicht wieder eingefuegte Zeilen), zaehlt nicht;
# eine neue Datei nur, wenn jeder ihrer Eintraege so umzieht (Leser: scripts/lib/lint_allowlist.ps1).
# Regeln sind ebenfalls Grenzen (/sprint-lead Abschnitt 3): Jede neue, geaenderte oder geloeschte Zeile einer Regel-Datei (jede CLAUDE.md,
# .claude/rules, Skills, Agenten, Sperren; Liste in scripts/lib/ratchet.ps1) braucht einen Vermerk decke fuer
# "regeln#<kennung aller Regel-Zeilen dieses Commits>". Leerzeilen, Leerraum und Umstellen innerhalb einer Datei zaehlen nicht.
# Jeder Lauf nennt "Regel-Dateien geaendert: ja/nein" (Zeile fuer die Merge-Karte).
# Ohne Haupt-Checkout-Vermerke (CI) zaehlt jedes Wachstum.
# -Outgoing prueft jeden Commit, den das Remote noch nicht kennt, einzeln gegen seine Eltern: So faellt auch auf, was ohne Haken entstand
# (cherry-pick, rebase, Fast-Forward eines fremden Stands). Je Commit statt ueber die ganze Spanne, damit die Kennung zum Vermerk des
# einzelnen Commits passt. Gilt nur auf der Owner-Maschine. Ein Merge (auch als laufender Merge im Commit-Haken und in pre-merge-commit)
# wird gegen alle Eltern geprueft, seine eingehenden Commits einzeln: Regel bei Get-MergeFindings.
#
# Usage:  .\scripts\ratchet_guard.ps1                     # vorgemerkter Stand gegen HEAD
#         .\scripts\ratchet_guard.ps1 -Base main -Head HEAD
#         .\scripts\ratchet_guard.ps1 -Outgoing [-Ref <ref>] [-Remote origin]   # vor dem Hochladen (prek pre-push)
#         .\scripts\ratchet_guard.ps1 -Report -Base <basis> -Head <branch>   # Merge-Karte: jeden Commit des Branches einzeln, Zeile ja/nein
#         -RepoDir/-MainRoot nur fuer den Test (scripts/dev/ratchet_guard_test.ps1).
# Exit-Code 1 = mindestens ein Fund (Anhebung oder Regel-Aenderung) ohne Vermerk (Zahl in der Ausgabe) oder ein nicht lesbarer Stand, sonst 0.
param([string]$Base = 'HEAD', [string]$Head, [switch]$Outgoing, [switch]$Report, [string]$Ref, [string]$Remote, [string]$RepoDir, [string]$MainRoot)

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

# Inhalt von $File im Stand $Rev ('' = Index); $null = die Datei gibt es dort nicht. Ein Lesefehler ist keine fehlende Datei:
# Er gaelte sonst als "geloescht" und die geaenderte Liste bliebe ungeprueft.
function Get-FileAt([string]$Rev, [string]$File) {
    $listed = if ($Rev) { Invoke-Git @('ls-tree', '--name-only', $Rev, '--', $File) } else { Invoke-Git @('ls-files', '--cached', '--', $File) }
    if ($null -eq $listed) { Write-Host "  [FAIL] $File im Stand $(if ($Rev) { $Rev } else { 'Index' }) nicht lesbar (git-Fehler)" -ForegroundColor Red; exit 1 }
    if (-not $listed.Trim()) { return $null }
    $text = Invoke-Git @('show', "${Rev}:$File")
    if ($null -eq $text) { Write-Host "  [FAIL] $File im Stand $(if ($Rev) { $Rev } else { 'Index' }) nicht lesbar (git-Fehler)" -ForegroundColor Red; exit 1 }
    return $text
}

$pattern = '^(scripts/build/(size_budget|[^/]*allowlist[^/]*)\.json|tests/util/[^/]*allowlist[^/]*\.json)$'
$script:moved = 0

# Lockerungen von $From nach $To ('' = Index), ohne Vermerk-Pruefung. Je Fund: Ref (Vermerk), File, Key, Old, New; fuer Regel-Dateien
# ein Fund mit Key = 'regeln' und Lines = geaenderte Zeilen ("<datei> +<text>" / "<datei> -<text>"). Nur geaenderte Dateien lesen: Eine gleiche Datei kann nicht lockern.
function Get-RatchetFindings([string]$From, [string]$To) {
    $range = if ($To) { @($From, $To) } else { @('--cached', $From) }
    $names = Invoke-Git (@('-c', 'core.quotepath=off', 'diff', '--name-only', '--no-renames') + $range)
    # Ein nicht lesbarer Vergleich ist nie gruen: Ohne Dateiliste gaebe es keinen Fund.
    if ($null -eq $names) { Write-Host "  [FAIL] Vergleich $From .. $(if ($To) { $To } else { 'Index' }) nicht lesbar" -ForegroundColor Red; exit 1 }
    $changed = @($names -split "`n" | Where-Object { $_ })
    foreach ($f in @($changed | Where-Object { $_ -match $pattern })) {
        $newJson = Get-FileAt $To $f
        $oldJson = Get-FileAt $From $f
        if ($null -eq $newJson) {
            # Geloescht: Eine Ausnahmeliste weniger verschaerft, die Decken-Datei weniger lockert alles.
            if ($f -eq 'scripts/build/size_budget.json') { [pscustomobject]@{ Ref = "$f#datei-entfernt"; File = $f; Key = 'datei'; Old = 1; New = $null; Lines = $null } }
            continue
        }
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
    # Je Regel-Datei ein eigener Diff: Ein Umstellen zaehlt nur innerhalb derselben Datei als Verschiebung. :(literal), damit [ oder *
    # im Dateinamen kein Muster wird, das nichts trifft (leerer Diff = kein Fund).
    $ruleLines = @(foreach ($f in @($changed | Where-Object { Test-RatchetRuleFile $_ })) {
            $diff = Invoke-Git (@('-c', 'core.quotepath=off', 'diff', '-U0', '--no-renames', '--no-ext-diff', '--no-color') + $range + @('--', ":(literal)$f"))
            if ($null -eq $diff) { Write-Host "  [FAIL] Diff von $f nicht lesbar (git-Fehler)" -ForegroundColor Red; exit 1 }
            Get-RatchetRuleChanges $f @($diff -split "`n")
        })
    if ($ruleLines.Count) { New-RuleFinding $ruleLines }
}
# Eine Kennung fuer genau diese Aenderung aller Regel-Dateien: Ein Vermerk deckt nicht die naechste, andere.
function New-RuleFinding([string[]]$Lines) {
    return [pscustomobject]@{ Ref = "regeln#$(Get-RatchetKeyId ($Lines -join "`n"))"; File = 'regeln'; Key = 'regeln'; Old = $null; New = $null; Lines = $Lines }
}
# Zwei Funde meinen dieselbe Stelle: gleicher Schluessel, ein neues Element gegenueber einem Wert darin, oder eine neue Datei gegenueber
# jedem Eintrag darin.
function Test-SameSpot($A, $B) {
    if ($A.File -ne $B.File) { return $false }
    return $A.Key -eq $B.Key -or 'neue-datei' -in @($A.Key, $B.Key) -or $A.Key.StartsWith($B.Key) -or $B.Key.StartsWith($A.Key)
}
# Ein Merge ($To, '' = Index) lockert gegenueber einem Elternteil nur dann erlaubt, wenn ein anderer Elternteil dieselbe Stelle seit dem
# gemeinsamen Vorfahren selbst gelockert hat (dort je Commit geprueft) und das Ergebnis nicht lockerer ist als dort. Sonst verwirft der
# Merge eine Verschaerfung (-s ours, Aufloesung mit der alten Seite) oder hebt ueber beide Seiten.
function Get-MergeFindings([string[]]$Parents, [string]$To) {
    $found = @{}; foreach ($p in $Parents) { $found[$p] = @(Get-RatchetFindings $p $To) }
    $own = @{}
    $out = @(foreach ($p in $Parents) {
            foreach ($f in $found[$p]) {
                $lines = $f.Lines; $excused = $false
                foreach ($q in @($Parents | Where-Object { $_ -ne $p })) {
                    $here = @($found[$q] | Where-Object { Test-SameSpot $f $_ })
                    if (-not $own.ContainsKey("$p $q")) {
                        $base = Invoke-Git @('merge-base', $p, $q)
                        $own["$p $q"] = if ($base) { @(Get-RatchetFindings $base $q) } else { @() }
                    }
                    $did = @($own["$p $q"] | Where-Object { Test-SameSpot $f $_ })
                    if ($f.Lines) {
                        # Zeilenweise (Datei und Richtung gehoeren zur Zeile): erlaubt ist nur, was die andere Seite selbst eingebracht hat.
                        $gone = @($here | ForEach-Object { $_.Lines }); $cut = @($did | ForEach-Object { $_.Lines })
                        $lines = @($lines | Where-Object { ($gone -ccontains $_) -or ($cut -cnotcontains $_) })
                    } elseif (-not $here.Count -and $did.Count) { $excused = $true }
                }
                if ($f.Lines) { if ($lines.Count) { New-RuleFinding $lines } } elseif (-not $excused) { $f }
            }
        })
    # Derselbe Fund gegen mehrere Eltern zaehlt einmal; ein genauer Eintrag sagt mehr als die neue Datei um ihn herum.
    $seenRefs = @{}
    foreach ($f in $out) {
        if ($seenRefs.ContainsKey($f.Ref)) { continue }
        if ($f.Key -eq 'neue-datei' -and @($out | Where-Object { $_.File -eq $f.File -and $_.Key -ne 'neue-datei' }).Count) { continue }
        $seenRefs[$f.Ref] = $true; $f
    }
}
# Prueft jeden Commit aus $Revs (git-log-Auswahl) einzeln: gegen seinen Elternteil, einen Merge gegen alle.
function Test-RatchetCommits([string[]]$Revs) {
    # Nur Commits mit Bezug zu den Grenz- und Regel-Dateien; --full-history zeigt auch Merges, die von beiden Eltern abweichen.
    $log = Invoke-Git (@('log', '--full-history', '--reverse', '--diff-merges=off', '--format=%H %P') + $Revs + @('--', 'scripts/build', 'tests/util') + $script:RatchetRulePathspecs)
    if ($null -eq $log) { Write-Host '  [FAIL] Commits nicht lesbar' -ForegroundColor Red; exit 1 }
    foreach ($row in @($log -split "`n" | Where-Object { $_ })) {
        $ids = @($row -split ' ' | Where-Object { $_ })   # Wurzel-Commit: kein Elternteil, nichts zu vergleichen
        $parents = @($ids | Select-Object -Skip 1)
        if (-not $parents.Count) { continue }
        $script:seen++
        $found = if ($parents.Count -gt 1) { @(Get-MergeFindings $parents $ids[0]) } else { @(Get-RatchetFindings $parents[0] $ids[0]) }
        Show-Findings $found "$($ids[0].Substring(0, 9)): "
    }
}
# Eingehende Koepfe eines laufenden Merges: MERGE_HEAD (Commit nach Konflikt, --no-commit) oder GITHEAD_<hash>, das git dem Haken
# pre-merge-commit mitgibt (dort gibt es MERGE_HEAD noch nicht).
function Get-IncomingHeads {
    $file = Invoke-Git @('rev-parse', '--path-format=absolute', '--git-path', 'MERGE_HEAD')
    if ($file -and (Test-Path -LiteralPath $file)) { return @([System.IO.File]::ReadAllLines($file) | Where-Object { $_.Trim() }) }
    return @(Get-ChildItem Env: | Where-Object { $_.Name -match '^GITHEAD_([0-9a-f]{40,64})$' } | ForEach-Object { $_.Name.Substring(8) })
}

$open = 0; $approved = 0; $seen = 0; $ruleCount = 0; $ruleCommits = 0; $ruleOpen = 0
function Show-Findings([object[]]$Found, [string]$Where) {
    foreach ($it in $Found) {
        if ($it.Lines) { $script:ruleCount += $it.Lines.Count; $script:ruleCommits++ }
        if (Test-OwnerVermerk $MainRoot 'decke' $it.Ref) { $script:approved++; continue }
        $script:open++
        if ($it.Lines) {
            $script:ruleOpen++
            Write-Host "  [FAIL] ${Where}Regel-Dateien geaendert ohne Owner-Wort ($($it.Lines.Count) Zeile(n))" -ForegroundColor Red
            foreach ($l in $it.Lines) { $s = $l.Trim(); if ($s.Length -gt 110) { $s = $s.Substring(0, 110) + '...' }; Write-Host "         $s" }
            Write-Host "         Regeln aendert eine Session nur, wenn der Owner es selbst getippt hat; sonst zuruecknehmen. Nach seinem Wort: $(Get-OwnerVermerkHint 'decke' $it.Ref)"
            continue
        }
        $what = if ($null -eq $it.Old) { 'neuer Eintrag' } elseif ($null -eq $it.New) { 'Grenze entfernt' } else { "steigt $($it.Old) -> $($it.New)" }
        Write-Host "  [FAIL] ${Where}Grenze/Ausnahme ${what}: $($it.File) -> $($it.Key)" -ForegroundColor Red
        Write-Host "         Erst die Ursache loesen (Datei teilen, Fund beheben). Nur auf Owner-Wort: $(Get-OwnerVermerkHint 'decke' $it.Ref)"
    }
}

# Zeile fuer die Merge-Karte ("aendert Regeln: ja/nein"); gezaehlt auch, was einen Vermerk hat.
function Show-RuleSummary {
    if ($script:ruleCommits) { Write-Host "Regel-Dateien geaendert: ja ($script:ruleCount Zeile(n), $script:ruleCommits Fund(e), davon $script:ruleOpen ohne Vermerk)" }
    else { Write-Host 'Regel-Dateien geaendert: nein' }
}

if ($Report) {
    # Jeden Commit von <basis>..<branch> einzeln: Ein Vergleich ueber die ganze Spanne haette eine Sammel-Kennung, die zu keinem Vermerk passt.
    if (-not $Head) { Write-Host '  [FAIL] -Report braucht -Base <basis> und -Head <branch>' -ForegroundColor Red; exit 1 }
    foreach ($r in @($Base, $Head)) { if (-not (Invoke-Git @('rev-parse', '--verify', '--quiet', "$r^{commit}"))) { Write-Host "  [FAIL] Stand '$r' nicht aufloesbar" -ForegroundColor Red; exit 1 } }
    Test-RatchetCommits @("$Base..$Head")
    Show-RuleSummary
    if ($open) { Write-Host "ratchet_guard -Report: $open Fund(e) ohne Owner-Wort in $Base..$Head." -ForegroundColor Red }
    else { Write-Host "ratchet_guard -Report: OK ($seen Commit(s) mit Bezug zu Grenz- oder Regel-Dateien, $approved mit Owner-Vermerk)" }
    exit ([int]($open -gt 0))
}

if ($Outgoing) {
    . (Join-Path $PSScriptRoot 'lib\owner_machine.ps1')
    if (-not (Test-OwnerMachine $MainRoot)) { Write-Host '  [skip] keine Owner-Maschine: dort liegen die Vermerke' -ForegroundColor DarkGray; exit 0 }
    if (-not $Ref) { $Ref = if ($env:PRE_COMMIT_TO_REF) { $env:PRE_COMMIT_TO_REF } else { 'HEAD' } }
    if (-not $Remote) { $Remote = if ($env:PRE_COMMIT_REMOTE_NAME) { $env:PRE_COMMIT_REMOTE_NAME } else { 'origin' } }
    if ($Ref -match '^0+$') { exit 0 }   # Loeschen eines Branches macht keinen Commit oeffentlich
    if (-not (Invoke-Git @('rev-parse', '--verify', '--quiet', "$Ref^{commit}"))) { Write-Host "  [FAIL] Stand '$Ref' nicht aufloesbar" -ForegroundColor Red; exit 1 }
    Test-RatchetCommits @($Ref, '--not', "--remotes=$Remote")
    Show-RuleSummary
    if ($open) { Write-Host "ratchet_guard -Outgoing: $open Fund(e) ohne Owner-Wort in ausgehenden Commits (Owner-Charta: Grenzen nie anheben, Regeln nur auf Owner-Wort)." -ForegroundColor Red }
    else { Write-Host "ratchet_guard -Outgoing: OK ($seen Commit(s) mit Bezug zu Grenz- oder Regel-Dateien, $approved mit Owner-Vermerk)" }
    exit ([int]($open -gt 0))
}

$heads = if ($Head -or $Base -ne 'HEAD') { @() } else { @(Get-IncomingHeads) }
if ($heads.Count) {
    # Merge: die eingehenden, noch nicht veroeffentlichten Commits einzeln (Kennung wie ihr Vermerk), das Ergebnis gegen alle Eltern.
    Test-RatchetCommits (@($heads) + @('--not', 'HEAD', '--remotes'))
    Show-Findings @(Get-MergeFindings (@((Invoke-Git @('rev-parse', 'HEAD'))) + $heads) '') 'Merge: '
} else {
    Show-Findings @(Get-RatchetFindings $Base $Head) ''
}
Show-RuleSummary
if ($open) { Write-Host "ratchet_guard: $open Fund(e) ohne Owner-Wort (Owner-Charta: Grenzen nie anheben, Regeln nur auf Owner-Wort)." -ForegroundColor Red }
else { Write-Host "ratchet_guard: OK ($approved mit Owner-Vermerk, $script:moved aus Skript-Code umgezogen)" }
# Exit-Codes zaehlen modulo 256: 256 Funde ergaeben sonst 0 = gruen.
exit ([int]($open -gt 0))
