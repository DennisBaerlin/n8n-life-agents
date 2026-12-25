#Requires -Version 7.6
# clone_lint.ps1 -- lehnt neu kopierten Code ab (PowerShell, SQL, bash, JavaScript samt <script> in HTML, Rust).
# Typ 1: dieselben Tokens ohne Kommentare und Layout, ab 50 Tokens und 5 Zeilen.
# Typ 2: nur Namen (konsistent) und Werte anders, ab 70 Tokens und 5 Zeilen, nicht in tests/, Block mit Kontrollfluss;
#        PowerShell-@{}/@() und SQL-VALUES-Listen ohne Kontrollfluss zaehlen als ein Token. Code in jsCode und
#        Build-Pg-Abfragen zaehlt mit.
# "Neu" = die Folge kommt mindestens zweimal vor und oefter als im Vergleichs-Stand: Verschieben, Umbenennen einer Datei und
# Entfernen einer Kopie sind gruen, eine weitere Kopie ist rot, ebenso beide Seiten einer Altkopie gleich zu aendern.
# Waehrend eines Merges gilt je Folge der hoehere Stand von HEAD und MERGE_HEAD.
# Abhilfe ist ein gemeinsamer Baustein fuer wirklich gleiche Logik, keine Funktion mit Schalter-Parametern. Ist die Kopie gewollt
# (Paket nach Vorbild, eilige Korrektur an beiden Seiten einer Altkopie), steht im neuen Block oder in der Zeile darueber ein
# Kommentar `clone-lint: ok <Grund>`; ohne Grund gilt er nicht, und am Vorbild deckt er keine weitere Kopie. Er gilt fuer alle
# Treffer, die sich im Block ueberlappen (eine Aenderung in der Mitte teilt eine Kopie in mehrere Treffer).
# Ein alter Vermerk deckt das Gegenstueck nicht: Aendert man beide Seiten einer vermerkten Kopie gleich, braucht auch die andere einen.
# Neu heisst: Der Wortlaut der Zeile stand noch nicht in der Datei.
# Nicht geprueft: SQL in tests/ (jede Testdatei bringt ihren Aufbau selbst mit), packages/*/workflows/, docs/site/public/,
# vendor/, node_modules/, die erzeugten Bloecke aus dem Register in lib/ui_tokens.ps1, Vorlagen ohne bash-Shebang. Alte V__-Migrationen zaehlen als Gegenstueck, ihre Paare untereinander nicht.
# Aufruf:
#   .\scripts\clone_lint.ps1 -Staged        # Index gegen HEAD (Commit-Haken)
#   .\scripts\clone_lint.ps1 -Base <rev>    # HEAD gegen die gemeinsame Vorfahrin mit <rev> (CI)
#   .\scripts\clone_lint.ps1 -All           # jede Kopie im Index, ohne Vergleich (Nachzaehlen, Kandidaten fuer ein Audit)
#   -Root <Repo>                            # anderes Repo (nur Test)
# Exit-Code = Anzahl Funde (hoechstens 255); nicht lesbar, nicht zerlegbar, keine Datei oder Vergleich nicht aufloesbar = 1.
# Kein LLM, kein Netz, kein Docker. Test: scripts/dev/clone_lint_test.ps1.
param([switch]$Staged, [string]$Base, [switch]$All, [string]$Root)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

try {
    if (@($Staged, $All, [bool]$Base).Where({ $_ }).Count -ne 1) { throw 'Genau eins von -Staged, -Base <rev>, -All angeben.' }
    . (Join-Path $PSScriptRoot 'lib\clone_find.ps1')
    $repo = if ($Root) { $Root } else { Invoke-CloneGit $PSScriptRoot @('rev-parse', '--show-toplevel') }

    $current = Get-CloneTree $repo $(if ($Base) { 'HEAD' } else { '' })
    if ($current.Count -eq 0) { throw "Keine pruefbare Datei in $repo." }

    $baseTrees = @()
    $changed = $null
    $frozen = $null
    if ($All) {
        $frozen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        & git -C $repo rev-parse -q --verify refs/remotes/origin/main *> $null
        if ($LASTEXITCODE -eq 0) {
            foreach ($p in (Get-CloneTree $repo 'refs/remotes/origin/main').Keys) { if ($p -cmatch '/migrations/V\d[^/]*\.sql$|^V\d[^/]*\.sql$') { [void]$frozen.Add($p) } }
        }
    } else {
        $revs = if ($Base) { @(Invoke-CloneGit $repo @('merge-base', 'HEAD', $Base)) }
        else {
            $r = @('HEAD')
            & git -C $repo rev-parse -q --verify MERGE_HEAD *> $null
            if ($LASTEXITCODE -eq 0) { $r += 'MERGE_HEAD' }
            $r
        }
        $baseTrees = @(foreach ($r in $revs) { Get-CloneTree $repo $r })
        $changed = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::Ordinal)
        foreach ($t in $baseTrees) {
            foreach ($p in $current.Keys) { if (-not $t.ContainsKey($p) -or $t[$p] -cne $current[$p]) { [void]$changed.Add($p) } }
            foreach ($p in $t.Keys) { if (-not $current.ContainsKey($p)) { [void]$changed.Add($p) } }
        }
        if ($changed.Count -eq 0 -or -not @($changed | Where-Object { $current.ContainsKey($_) })) {
            Write-Host 'clone_lint: OK (keine geaenderte Programm-Datei)' -ForegroundColor Green
            exit 0
        }
    }

    # Zuerst die geaenderten Dateien: nur die Sprachen ihrer Segmente koennen einen neuen Treffer haben.
    $need = $null
    $paths = @($current.Keys)
    $segments = [System.Collections.Generic.List[CloneScan.Segment]]::new()
    if (-not $All) {
        $mine = @($changed | Where-Object { $current.ContainsKey($_) })
        $segments = Get-CloneSegments $repo $current $mine
        $need = [System.Collections.Generic.HashSet[string]]::new()
        foreach ($s in $segments) { [void]$need.Add($s.Lang) }
        $paths = @($paths | Where-Object { -not $changed.Contains($_) })
    }
    if ($null -eq $need -or $need.Count -gt 0) { $segments.AddRange((Get-CloneSegments $repo $current $paths $need)) }
    $bases = [System.Collections.Generic.List[System.Collections.Generic.IList[CloneScan.Segment]]]::new()
    foreach ($t in $baseTrees) { $bases.Add((Get-CloneSegments $repo $t @($changed | Where-Object { $t.ContainsKey($_) }))) }

    $exact = @([CloneScan.Finder]::Find($segments, $changed, $bases, $frozen, 1, 50, 5))
    $loose = @([CloneScan.Finder]::Find($segments, $changed, $bases, $frozen, 2, 70, 5))
    # Datei -> Zeilen mit gueltigem Vermerk; New = stand in keinem Vergleichs-Stand dieser Datei.
    $marks = @{}
    $hitPaths = @(@($exact) + @($loose) | ForEach-Object Path | Sort-Object -Unique)
    if ($hitPaths -and -not $All) {
        $texts = [CloneScan.Git]::Blobs($repo, [string[]]@(foreach ($p in $hitPaths) { $current[$p]; foreach ($t in $baseTrees) { if ($t.ContainsKey($p)) { $t[$p] } } }))
        foreach ($p in $hitPaths) {
            $no = 0
            $old = @(foreach ($t in $baseTrees) { if ($t.ContainsKey($p)) { $texts[$t[$p]].Split("`n").Trim() -cmatch 'clone-lint: ok' } })
            $marks[$p] = @(foreach ($l in $texts[$current[$p]].Split("`n")) { $no++; if ($l -cmatch '(#|--|//|/\*).*clone-lint: ok\s+\w') { [pscustomobject]@{ Line = $no; New = $old -cnotcontains $l.Trim() } } })
        }
    }
}
catch {
    Write-Host "  [FAIL] clone_lint: Pruefung nicht moeglich -- $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

function Test-Overlap($H, $O) { return $O.Path -ceq $H.OtherPath -and $O.OtherPath -ceq $H.Path -and $O.Line -le $H.OtherLine -and $O.End -ge $H.OtherLine }
# Ein Vermerk gilt fuer den Block, in dem er steht (alle Treffer, die sich ueberlappen), und nur ein neuer auch fuer dessen Gegenstueck:
# sonst deckte ein alter Vermerk am mitgeaenderten Vorbild jede weitere Kopie.
$wanted = [System.Collections.Generic.List[object]]::new()
$covers = [System.Collections.Generic.List[object]]::new()
foreach ($g in (@($exact) + @($loose) | Group-Object Path -CaseSensitive)) {
    $blocks = [System.Collections.Generic.List[object]]::new()
    foreach ($h in ($g.Group | Sort-Object Line)) {
        if ($blocks.Count -and $h.Line -le $blocks[-1].End) { $blocks[-1].Hits.Add($h); $blocks[-1].End = [Math]::Max($blocks[-1].End, $h.End) }
        else { $blocks.Add([pscustomobject]@{ Line = $h.Line; End = $h.End; Hits = [System.Collections.Generic.List[object]]@($h) }) }
    }
    foreach ($b in $blocks) {
        $own = @($marks[$g.Name] | Where-Object { $_.Line -ge $b.Line - 1 -and $_.Line -le $b.End })
        if ($own) { $wanted.AddRange($b.Hits) }
        if ($own.New -contains $true) { $covers.AddRange($b.Hits) }
    }
}
$exact, $loose = foreach ($set in $exact, $loose) { , @($set | Where-Object { $h = $_; $wanted -notcontains $h -and -not @($covers | Where-Object { Test-Overlap $h $_ }) }) }

# Ein Typ-2-Fund, der einen Typ-1-Fund derselben Datei beruehrt, ist derselbe Block. Zwei neue Kopien melden sich gegenseitig:
# je Paar eine Zeile.
$findings = [System.Collections.Generic.List[object]]::new()
foreach ($h in @($exact) + @($loose)) {
    if ($h.Type -eq 2 -and @($exact | Where-Object { $_.Path -ceq $h.Path -and $_.Line -le $h.End -and $_.End -ge $h.Line })) { continue }
    if (-not $All -and @($findings | Where-Object { Test-Overlap $h $_ })) { continue }
    $findings.Add($h)
}
foreach ($h in ($findings | Sort-Object Path, Line)) {
    Write-Host "  [FAIL] Typ $($h.Type): $($h.Path):$($h.Line)-$($h.End) gleicht $($h.OtherPath):$($h.OtherLine)" -ForegroundColor Red
}
if ($findings.Count -eq 0) {
    Write-Host "clone_lint: OK ($(@($segments.Path | Sort-Object -Unique).Count) Dateien verglichen)" -ForegroundColor Green
    exit 0
}
Write-Host "clone_lint: $($findings.Count) kopierte(r) Block/Bloecke. Abhilfe: die gleiche Logik in einen gemeinsamen Baustein legen (keine Funktion mit Schalter-Parametern). Gewollt: Kommentar 'clone-lint: ok <Grund>' am neuen Block." -ForegroundColor Red
exit [Math]::Min($findings.Count, 255)
