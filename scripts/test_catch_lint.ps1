#Requires -Version 7.6
# test_catch_lint.ps1 -- Waechter fuer tote Pruefpunkte in DB-Tests: ein `RAISE EXCEPTION 'FAIL ...'` im Rumpf eines Blocks,
# dessen Faenger `WHEN OTHERS` ist, landet im selben Faenger. Fund ist, wenn der Test dort nie rot werden kann: der Faenger
# wirft gar nicht (`THEN NULL`, Merker setzen), oder er erkennt den erwarteten Fehler an einem LIKE-Muster, auf das auch die
# eigene FAIL-Meldung passt. Richtig ist ein Merker (im Faenger setzen, nach dem Block pruefen) oder ein enger Faenger
# (`WHEN check_violation`). Ein Faenger, der jeden anderen Fehler weiterwirft, ist kein Fund.
#
# Geprueft wird jede Datei tests/db/**/test_*.sql; auch ein RAISE in einem inneren Block ohne passenden Faenger zaehlt,
# weil er in den aeusseren Faenger faellt. Nicht geprueft: ob ein Faenger den richtigen Fehler erwartet.
#
# Aufruf: .\scripts\test_catch_lint.ps1 [-Root <Baum>] [-Path <Datei>[,<Datei>]]   (-Root nur fuer den Selbsttest)
# Selbsttest: scripts/dev/test_catch_lint_test.ps1. Kein Docker, kein Netz. Exit-Code = Anzahl Fundstellen.
param([string]$Root, [string[]]$Path)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$u8 = New-Object System.Text.UTF8Encoding($false)

# Kommentare und Text-Literale ausblenden (Laenge und Zeilen bleiben); ein Literal, das mit FAIL beginnt, wird zu 'FAIL'.
function Get-MaskedSql([string]$Text) {
    $sb = New-Object System.Text.StringBuilder $Text.Length
    $i = 0; $n = $Text.Length
    while ($i -lt $n) {
        $c = $Text[$i]
        if ($c -eq '-' -and $i + 1 -lt $n -and $Text[$i + 1] -eq '-') {
            while ($i -lt $n -and $Text[$i] -ne "`n") { [void]$sb.Append(' '); $i++ }
        } elseif ($c -eq '/' -and $i + 1 -lt $n -and $Text[$i + 1] -eq '*') {
            while ($i -lt $n -and -not ($Text[$i] -eq '*' -and $i + 1 -lt $n -and $Text[$i + 1] -eq '/')) { [void]$sb.Append($(if ($Text[$i] -eq "`n") { "`n" } else { ' ' })); $i++ }
            if ($i -lt $n) { [void]$sb.Append('  '); $i += 2 }
        } elseif ($c -eq "'") {
            $start = $i; $i++
            while ($i -lt $n) {
                if ($Text[$i] -eq "'") { if ($i + 1 -lt $n -and $Text[$i + 1] -eq "'") { $i += 2; continue }; break }
                $i++
            }
            $body = $Text.Substring($start + 1, [Math]::Max(0, [Math]::Min($i, $n) - $start - 1))
            $mark = if ($body -match '^\s*\^?FAIL') { 'FAIL' } else { '' }
            [void]$sb.Append("'").Append($mark)
            foreach ($ch in $body.Substring([Math]::Min($mark.Length, $body.Length)).ToCharArray()) { [void]$sb.Append($(if ($ch -eq "`n") { "`n" } else { ' ' })) }
            if ($i -lt $n) { [void]$sb.Append("'"); $i++ }
        } else { [void]$sb.Append($c); $i++ }
    }
    return $sb.ToString()
}

# Liefert je geschlucktem RAISE die Zeile des RAISE und die des Faengers.
function Find-SwallowedFail([string]$Text) {
    $masked = Get-MaskedSql $Text
    $lineOf = { param($pos) ($masked.Substring(0, $pos) -split "`n").Count }
    $tokens = [regex]::Matches($masked, "(?i)\b(BEGIN|EXCEPTION|END|RAISE|WHEN|CASE)\b|;")
    $stack = New-Object System.Collections.Generic.List[object]
    $found = New-Object System.Collections.Generic.List[object]
    for ($t = 0; $t -lt $tokens.Count; $t++) {
        $tok = $tokens[$t]; $word = $tok.Value.ToUpperInvariant()
        $next = if ($t + 1 -lt $tokens.Count) { $tokens[$t + 1] } else { $null }
        $prev = if ($t -gt 0) { $tokens[$t - 1].Value.ToUpperInvariant() } else { '' }
        $rest = $masked.Substring($tok.Index + $tok.Length)
        switch ($word) {
            'BEGIN' {
                if ($rest -match '^\s*;') { break }   # Transaktions-BEGIN
                $stack.Add([pscustomobject]@{ Kind = 'block'; Phase = 'body'; Fails = (New-Object System.Collections.Generic.List[int]); Handler = 0; HandlerText = '' })
            }
            'CASE' { if ($prev -ne 'END') { $stack.Add([pscustomobject]@{ Kind = 'case' }) } }
            'EXCEPTION' {
                if ($prev -eq 'RAISE') { break }
                $top = if ($stack.Count) { $stack[$stack.Count - 1] } else { $null }
                if ($top -and $top.Kind -eq 'block' -and $top.Phase -eq 'body') { $top.Phase = 'handler'; $top.Handler = $tok.Index }
            }
            'RAISE' {
                if ($rest -notmatch "^\s+EXCEPTION\s+'FAIL") { break }
                foreach ($b in $stack) { if ($b.Kind -eq 'block' -and $b.Phase -eq 'body') { $b.Fails.Add($tok.Index) } }
            }
            'END' {
                if ($rest -match '^\s+(IF|LOOP)\b') { break }
                if (-not $stack.Count) { break }
                $top = $stack[$stack.Count - 1]; $stack.RemoveAt($stack.Count - 1)
                if ($top.Kind -ne 'block' -or $top.Phase -ne 'handler') { break }
                $handler = $masked.Substring($top.Handler, $tok.Index - $top.Handler)
                if ($handler -notmatch '(?i)\bWHEN\s+OTHERS\b') { break }
                $raises = $handler -match '(?i)\bRAISE\s*(;|EXCEPTION\b)'
                # Muster, an denen der Faenger die Meldung erkennt (aus dem Originaltext; die Maske blendet Literale aus).
                $likes = @([regex]::Matches($Text.Substring($top.Handler, $tok.Index - $top.Handler), "(?i)\bLIKE\s+'((?:[^']|'')*)'") | ForEach-Object { $_.Groups[1].Value } |
                    Where-Object { $_ -notmatch '^FAIL' })   # 'FAIL%' ist das Weiterreich-Muster (IF SQLERRM LIKE 'FAIL%' THEN RAISE)
                foreach ($pos in $top.Fails) {
                    $msg = [regex]::Match($Text.Substring($pos), "(?is)^RAISE\s+EXCEPTION\s+'((?:[^']|'')*)'").Groups[1].Value
                    $why = $null
                    if (-not $raises) { $why = 'der Faenger wirft nie' }
                    else {
                        foreach ($p in $likes) {
                            $rx = '(?s)^' + (([regex]::Escape($p)) -replace '%', '.*' -replace '_', '.') + '$'
                            if ($msg -match $rx) { $why = "die eigene Meldung passt auf das Muster '$p' des Faengers"; break }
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
$hits = 0
foreach ($f in ($files | Sort-Object FullName)) {
    $rel = [System.IO.Path]::GetRelativePath($Root, $f.FullName).Replace('\', '/')
    foreach ($h in @(Find-SwallowedFail ([System.IO.File]::ReadAllText($f.FullName, $u8)))) {
        $hits++
        Write-Host "  [FAIL] ${rel}:$($h.Line): RAISE EXCEPTION 'FAIL ...' faellt in den eigenen Faenger WHEN OTHERS (Zeile $($h.HandlerLine)) und macht den Test nicht rot: $($h.Why) -> Merker im Faenger setzen und nach dem Block pruefen." -ForegroundColor Red
    }
}
if ($hits -eq 0) { Write-Host "test_catch_lint: OK ($($files.Count) Datei(en), kein geschluckter Pruefpunkt)" -ForegroundColor Green }
else { Write-Host "test_catch_lint: $hits geschluckte(r) Pruefpunkt(e)." -ForegroundColor Red }
exit $hits
