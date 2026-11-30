#Requires -Version 5.1
# Selbsttest von scripts/lib/test_filter_hit.ps1: der sh-Umschlag um node --test / cargo test laesst einen Lauf ohne Filter
# unveraendert, macht einen Filter ohne bestandenen Test rot (Exit 3, Filter in der Meldung) und laesst treffende Filter und echte
# Fehler durch (Gegenprobe). Laeuft die erzeugte Zeile in einer echten POSIX-Shell (Git-Bash bzw. sh auf Linux), kein Docker.
# Dazu statisch: card_render_test nutzt den Umschlag, ci.yml faehrt die Gegenprobe im Container.
# Usage: .\scripts\dev\test_filter_hit_test.ps1   Exit-Code = Anzahl fehlgeschlagener Faelle.
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot '..\lib\test_filter_hit.ps1')
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')   # Get-GitBash
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
$onWindows = [System.Environment]::OSVersion.Platform -eq 'Win32NT'
$shell = if ($onWindows) { Get-GitBash } else { 'sh' }
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('tfh_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.sh')

# Fuehrt den Umschlag um <Command> mit TFH_FILTER=<Filter> aus -> @{ Code; Out }. Ueber eine Datei, nicht per -c: PS 5.1 reicht
# eingebettete doppelte Anfuehrungszeichen nicht korrekt an native Programme weiter.
function Invoke-Wrapped([string]$Command, [string]$Filter, [string]$Pattern, [string]$Lc = 'C') {
    $sh = New-FilterHitShell -Command $Command -FilterVar 'TFH_FILTER' -PassPattern $Pattern
    [System.IO.File]::WriteAllText($tmp, $sh + "`n", (New-Object System.Text.UTF8Encoding($false)))
    $env:TFH_FILTER = $Filter; $prevLc = $env:LC_ALL; $env:LC_ALL = $Lc
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & $shell $tmp 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $prev; $env:TFH_FILTER = $null; $env:LC_ALL = $prevLc }
    return @{ Code = $LASTEXITCODE; Out = ($out -join "`n") }
}
$node = $NodeTestPassPattern; $cargo = $CargoTestPassPattern

try {
    $r = Invoke-Wrapped 'echo "# pass 0"; exit 0' '' $node
    Check 'ohne Filter: Befehl unveraendert (Exit 0 trotz pass 0)' ($r.Code -eq 0) "$($r.Code)"
    $r = Invoke-Wrapped 'exit 5' '' $node
    Check 'ohne Filter: Exit-Code des Befehls bleibt' ($r.Code -eq 5) "$($r.Code)"
    $r = Invoke-Wrapped 'echo "# tests 0"; echo "# pass 0"; exit 0' 'tippfehler' $node
    Check 'node TAP, Filter ohne Treffer: Exit 3 mit Filter' ($r.Code -eq 3 -and $r.Out -match "Filter 'tippfehler' trifft keinen Test") "$($r.Code) $($r.Out)"
    $r = Invoke-Wrapped 'echo "# pass 2"; exit 0' 'karte' $node
    Check 'Gegenprobe node TAP: Filter mit Treffer gruen' ($r.Code -eq 0) "$($r.Code)"
    $r = Invoke-Wrapped 'printf "\342\204\271 pass 4\n"; exit 0' 'karte' $node
    Check 'Gegenprobe node spec (Info-Symbol): Filter mit Treffer gruen' ($r.Code -eq 0) "$($r.Code)"
    $r = Invoke-Wrapped 'echo "ok 1 - should pass 1"; printf "\342\234\224 pass 1 (2.1ms)\n"; echo "# pass 0"; exit 0' 'pass' $node
    Check 'Testname mit "pass 1" zaehlt nicht als Treffer (TAP und spec)' ($r.Code -eq 3) "$($r.Code)"
    $r = Invoke-Wrapped 'printf "\342\204\271 pass 4\n"; exit 0' 'karte' $node 'C.UTF-8'
    Check 'Gegenprobe node spec unter LC_ALL=C.UTF-8 (Info-Symbol gilt dort als Buchstabe)' ($r.Code -eq 0) "$($r.Code)"
    $r = Invoke-Wrapped 'printf "\342\234\224 pass 1 (2.1ms)\n"; echo "# pass 0"; exit 0' 'pass' $node 'C.UTF-8'
    Check 'Testname "pass 1" unter LC_ALL=C.UTF-8 zaehlt nicht' ($r.Code -eq 3) "$($r.Code)"
    $r = Invoke-Wrapped 'echo "# pass 2"; exit 1' 'karte' $node
    Check 'Filter mit Treffer, Test rot: Exit des Befehls bleibt' ($r.Code -eq 1) "$($r.Code)"
    $r = Invoke-Wrapped 'echo "test result: ok. 0 passed; 0 failed; 7 filtered out"; exit 0' 'detect' $cargo
    Check 'cargo, Filter ohne Treffer: Exit 3' ($r.Code -eq 3) "$($r.Code)"
    $r = Invoke-Wrapped 'echo "test result: ok. 0 passed; 0 failed"; echo "test result: ok. 3 passed; 0 failed; 4 filtered out"; exit 0' 'detect' $cargo
    Check 'Gegenprobe cargo: ein Binary mit Treffer genuegt' ($r.Code -eq 0) "$($r.Code)"
    $r = Invoke-Wrapped 'echo "# pass 0"; exit 0' "a 'b" $node
    Check 'Filter mit Leerzeichen und Anfuehrungszeichen steht woertlich in der Meldung' ($r.Code -eq 3 -and $r.Out.Contains("Filter 'a 'b' trifft")) $r.Out
} finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }

$threw = $false; try { [void](New-FilterHitShell -Command 'x' -FilterVar 'a;b' -PassPattern 'p') } catch { $threw = $true }
Check 'ungueltiger Variablen-Name wirft' $threw ''
$line = New-FilterHitShell -Command 'node --test "$X"' -FilterVar 'TFH_FILTER' -PassPattern $node
Check 'Rueckgabe ohne doppelte Anfuehrungszeichen (PS 5.1 an docker.exe)' (-not $line.Contains('"')) $line

# Verdrahtung: card_render_test nutzt den Umschlag, und der CI-Job card-render prueft beide Richtungen im echten Container.
$u8 = New-Object System.Text.UTF8Encoding($false)
$src = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'card_render_test.ps1'), $u8)
Check 'card_render_test.ps1 nutzt New-FilterHitShell' ($src -match 'test_filter_hit\.ps1' -and $src -match 'New-FilterHitShell') ''
$ci = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.github\workflows\ci.yml'), $u8)
Check 'ci.yml: Filter ohne Treffer erwartet Exit 3' ($ci -match "card_render_test\.ps1 -Filter '[^']+'\s+if \(\`$LASTEXITCODE -ne 3\)") ''
Check 'ci.yml: Filter mit echtem Testnamen laeuft' ($ci -match "run: \./scripts/dev/card_render_test\.ps1 -Filter '[^']+'") ''

Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
