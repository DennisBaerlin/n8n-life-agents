#Requires -Version 7.6
# test_catch_lint.ps1 -- Waechter fuer tote Pruefpunkte in DB-Tests: ein `RAISE EXCEPTION 'FAIL ...'` im Rumpf eines Blocks,
# dessen Faenger `WHEN OTHERS` oder `WHEN raise_exception` (P0001) ist, landet im selben Faenger. Fund ist, wenn der Test dort nie rot werden kann: der Faenger
# wirft gar nicht (`THEN NULL`, Merker setzen), oder er erkennt den erwarteten Fehler an einem LIKE-/ILIKE-Muster, auf das auch die
# eigene FAIL-Meldung passt. Richtig ist ein Merker (im Faenger setzen, nach dem Block pruefen) oder ein enger Faenger
# (`WHEN check_violation`). Ein Faenger, der jeden anderen Fehler weiterwirft, ist kein Fund.
#
# Geprueft wird jede Datei tests/db/**/test_*.sql; auch ein RAISE in einem inneren Block ohne passenden Faenger zaehlt,
# weil er in den aeusseren Faenger faellt. Nicht geprueft: ob ein Faenger den richtigen Fehler erwartet.
#
# Aufruf: .\scripts\test_catch_lint.ps1 [-Root <Baum>] [-Path <Datei>[,<Datei>]]   (-Root nur fuer den Selbsttest)
# Selbsttest: scripts/dev/test_catch_lint_test.ps1. Kein Docker, kein Netz. Exit-Code = Anzahl Fundstellen; keine
# Testdatei gefunden = 1.
param([string]$Root, [string[]]$Path)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$u8 = New-Object System.Text.UTF8Encoding($false)

# Kommentare und Text-Literale ausblenden (Laenge und Zeilen bleiben); ein Literal, das mit FAIL beginnt, wird zu 'FAIL'.
$SqlQuiet = [regex]::new("--[^\n]*|/\*.*?(?:\*/|\z)|'((?>[^']+|'')*)(?:'|\z)", 'Singleline, Compiled')
function Get-MaskedSql([string]$Text) {
    return $SqlQuiet.Replace($Text, [System.Text.RegularExpressions.MatchEvaluator] {
            param($m)
            $blank = $m.Value -replace '[^\n]', ' '
            if ($m.Value[0] -ne "'") { return $blank }
            $mark = if ($m.Groups[1].Value -match '^\s*\^?FAIL') { 'FAIL' } else { '' }
            $rest = $m.Groups[1].Value
            return "'" + $mark + ($rest.Substring([Math]::Min($mark.Length, $rest.Length)) -replace '[^\n]', ' ') + $(if ($m.Length -gt $rest.Length + 1) { "'" })
        })
}
# Vorausschau ab einer Stelle (\G), ohne den Rest der Datei zu kopieren.
$AheadSemicolon = [regex]'\G\s*;'
$AheadFail = [regex]"(?i)\G\s+EXCEPTION\s+E?'FAIL"
$AheadIfLoop = [regex]'(?i)\G\s+(IF|LOOP)\b'
$AheadThen = [regex]'(?is)\G.*?\bTHEN\b'
$LoopWhen = [regex]::new('(?i)\b(EXIT|CONTINUE)(\s+\w+)?\s+\G', 'RightToLeft')   # EXIT/CONTINUE [Marke] WHEN ist kein Zweig

# Liefert je geschlucktem RAISE die Zeile des RAISE und die des Faengers.
function Find-SwallowedFail([string]$Text) {
    if ($Text -notmatch '(?i)\b(OTHERS|raise_exception|P0001)\b') { return @() }   # ohne solchen Faenger kein Fund
    $masked = Get-MaskedSql $Text
    $lineOf = { param($pos) ($masked.Substring(0, $pos) -split "`n").Count }
    $tokens = [regex]::Matches($masked, "(?i)\b(BEGIN|EXCEPTION|END|RAISE|WHEN|CASE)\b|;")
    $stack = New-Object System.Collections.Generic.List[object]
    $found = New-Object System.Collections.Generic.List[object]
    for ($t = 0; $t -lt $tokens.Count; $t++) {
        $tok = $tokens[$t]; $word = $tok.Value.ToUpperInvariant()

        $prev = if ($t -gt 0) { $tokens[$t - 1].Value.ToUpperInvariant() } else { '' }
        $after = $tok.Index + $tok.Length
        switch ($word) {
            'BEGIN' {
                if ($AheadSemicolon.IsMatch($masked, $after)) { break }   # Transaktions-BEGIN
                $stack.Add([pscustomobject]@{ Kind = 'block'; Phase = 'body'; Fails = (New-Object System.Collections.Generic.List[int]); Handler = 0; Branches = (New-Object System.Collections.Generic.List[int]) })
            }
            'CASE' { if ($prev -ne 'END') { $stack.Add([pscustomobject]@{ Kind = 'case' }) } }
            'EXCEPTION' {
                if ($prev -eq 'RAISE') { break }
                $top = if ($stack.Count) { $stack[$stack.Count - 1] } else { $null }
                if ($top -and $top.Kind -eq 'block' -and $top.Phase -eq 'body') { $top.Phase = 'handler'; $top.Handler = $tok.Index }
            }
            'WHEN' {
                $top = if ($stack.Count) { $stack[$stack.Count - 1] } else { $null }
                if ($top -and $top.Kind -eq 'block' -and $top.Phase -eq 'handler' -and -not $LoopWhen.IsMatch($masked, $tok.Index)) { $top.Branches.Add($tok.Index) }
            }
            'RAISE' {
                if (-not $AheadFail.IsMatch($masked, $after)) { break }
                foreach ($b in $stack) { if ($b.Kind -eq 'block' -and $b.Phase -eq 'body') { $b.Fails.Add($tok.Index) } }
            }
            'END' {
                if ($AheadIfLoop.IsMatch($masked, $after)) { break }
                if (-not $stack.Count) { break }
                $top = $stack[$stack.Count - 1]; $stack.RemoveAt($stack.Count - 1)
                if ($top.Kind -ne 'block' -or $top.Phase -ne 'handler') { break }
                # Es zaehlt nur der erste Zweig, der die eigene Meldung (P0001) faengt; die anderen erreicht sie nicht.
                $from = -1
                for ($i = 0; $i -lt $top.Branches.Count; $i++) {
                    $length = $AheadThen.Match($masked, $top.Branches[$i]).Length
                    if ($masked.Substring($top.Branches[$i], $length) -match '(?i)\b(OTHERS|raise_exception)\b' -or
                        $Text.Substring($top.Branches[$i], $length) -match "(?i)\bSQLSTATE\s+'P0001'") {
                        $from = $top.Branches[$i]
                        $to = if ($i + 1 -lt $top.Branches.Count) { $top.Branches[$i + 1] } else { $tok.Index }
                        break
                    }
                }
                if ($from -lt 0) { break }
                $handler = $masked.Substring($from, $to - $from)
                $source = $Text.Substring($from, $to - $from)
                $raises = $handler -match '(?i)\bRAISE\s*(;|EXCEPTION\b)'
                # Muster, an denen der Faenger die Meldung erkennt (aus dem Originaltext; die Maske blendet Literale aus).
                $likes = @([regex]::Matches($source, "(?i)\b(I?)LIKE\s+'((?:[^']|'')*)'") | ForEach-Object { [pscustomobject]@{ Text = $_.Groups[2].Value; Fold = [bool]$_.Groups[1].Value } } |
                    Where-Object { $_.Text -notmatch '^FAIL' })   # 'FAIL%' ist das Weiterreich-Muster (IF SQLERRM LIKE 'FAIL%' THEN RAISE)
                foreach ($pos in $top.Fails) {
                    $msg = [regex]::Match($Text.Substring($pos), "(?is)^RAISE\s+EXCEPTION\s+E?'((?:[^']|'')*)'").Groups[1].Value
                    $why = $null
                    if (-not $raises) { $why = 'der Faenger wirft nie' }
                    else {
                        foreach ($p in $likes) {
                            $rx = $(if ($p.Fold) { '(?is)^' } else { '(?s)^' }) + (([regex]::Escape($p.Text)) -replace '%', '.*' -replace '_', '.') + '$'
                            if ($msg -cmatch $rx) { $why = "die eigene Meldung passt auf das Muster '$($p.Text)' des Faengers"; break }
                        }
                    }
                    if ($why) { $found.Add([pscustomobject]@{ Line = (& $lineOf $pos); HandlerLine = (& $lineOf $top.Handler); Why = $why }) }
                }
            }
        }
    }
    return @($found | Sort-Object Line -Unique)
}

$files = if ($Path) { @($Path | ForEach-Object { $_ -split ',' } | Where-Object { $_ } | ForEach-Object { Get-Item -LiteralPath $_ }) }
         else { @(Get-ChildItem (Join-Path $Root 'tests\db') -Recurse -Filter 'test_*.sql' -File) }
if (-not $files) { Write-Host '  [FAIL] test_catch_lint: keine Datei tests/db/**/test_*.sql gefunden -- ohne Dateien keine Pruefung.' -ForegroundColor Red; exit 1 }
$hits = 0
foreach ($f in ($files | Sort-Object FullName)) {
    $rel = [System.IO.Path]::GetRelativePath($Root, $f.FullName).Replace('\', '/')
    foreach ($h in @(Find-SwallowedFail ([System.IO.File]::ReadAllText($f.FullName, $u8)))) {
        $hits++
        Write-Host "  [FAIL] ${rel}:$($h.Line): RAISE EXCEPTION 'FAIL ...' faellt in den eigenen Faenger (Zeile $($h.HandlerLine)) und macht den Test nicht rot: $($h.Why) -> Merker im Faenger setzen und nach dem Block pruefen." -ForegroundColor Red
    }
}
if ($hits -eq 0) { Write-Host "test_catch_lint: OK ($($files.Count) Datei(en), kein geschluckter Pruefpunkt)" -ForegroundColor Green }
else { Write-Host "test_catch_lint: $hits geschluckte(r) Pruefpunkt(e)." -ForegroundColor Red }
exit $hits
