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
function Invoke-Wrapped([string]$Command, [string]$Filter, [string]$Pattern, [string]$Lc = 'C', [string]$Ignore = '') {
    $sh = New-FilterHitShell -Command $Command -FilterVar 'TFH_FILTER' -PassPattern $Pattern -IgnorePattern $Ignore
    [System.IO.File]::WriteAllText($tmp, $sh + "`n", (New-Object System.Text.UTF8Encoding($false)))
    $env:TFH_FILTER = $Filter; $prevLc = $env:LC_ALL; $env:LC_ALL = $Lc
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & $shell $tmp 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $prev; $env:TFH_FILTER = $null; $env:LC_ALL = $prevLc }
    return @{ Code = $LASTEXITCODE; Out = ($out -join "`n") }
}
$node = $NodeTestPassPattern; $nodeIgn = $NodeTestIgnorePattern; $cargo = $CargoTestPassPattern
# Echte Ausgabe von node 24 (spec und TAP), nachgestellt mit zwei Dateien a/b: Filter ohne Treffer meldet jede Datei als
# bestandenen Test mit ihrem Pfad ("pass 2"), ein treffender Filter den Test selbst plus die Datei ohne Treffer.
$H = '\342\234\224'; $I = '\342\204\271'
$specMiss = "printf `"$H t/a.test.mjs (72.4ms)\n$H t/b.test.mjs (67.7ms)\n$I tests 2\n$I pass 2\n$I fail 0\n`"; exit 0"
$specHit  = "printf `"$H Sparziel-Balken x (0.9ms)\n$H t/b.test.mjs (65.5ms)\n$I tests 2\n$I pass 2\n`"; exit 0"
$tapMiss  = 'printf "ok 1 - t/a.test.mjs\nok 2 - t/b.test.mjs\n# pass 2\n"; exit 0'
$tapHit   = 'printf "ok 1 - Sparziel-Balken x\nok 2 - t/b.test.mjs\n# pass 2\n"; exit 0'

try {
    $r = Invoke-Wrapped 'echo "# pass 0"; exit 0' '' $node 'C' $nodeIgn
    Check 'ohne Filter: Befehl unveraendert (Exit 0 ohne Testzeile)' ($r.Code -eq 0) "$($r.Code)"
    $r = Invoke-Wrapped 'exit 5' '' $node 'C' $nodeIgn
    Check 'ohne Filter: Exit-Code des Befehls bleibt' ($r.Code -eq 5) "$($r.Code)"
    $r = Invoke-Wrapped $specMiss 'tippfehler' $node 'C' $nodeIgn
    Check 'node spec, nur Datei-Eintraege (pass 2): Exit 3 mit Filter' ($r.Code -eq 3 -and $r.Out -match "Filter 'tippfehler' trifft keinen Test") "$($r.Code) $($r.Out)"
    $r = Invoke-Wrapped $specMiss 'tippfehler' $node 'C.UTF-8' $nodeIgn
    Check 'node spec, nur Datei-Eintraege, LC_ALL=C.UTF-8: Exit 3' ($r.Code -eq 3) "$($r.Code)"
    $r = Invoke-Wrapped $tapMiss 'tippfehler' $node 'C' $nodeIgn
    Check 'node TAP, nur Datei-Eintraege: Exit 3' ($r.Code -eq 3) "$($r.Code)"
    $r = Invoke-Wrapped $specHit 'Sparziel' $node 'C' $nodeIgn
    Check 'Gegenprobe node spec: echter Test neben Datei-Eintrag gruen' ($r.Code -eq 0) "$($r.Code)"
    $r = Invoke-Wrapped $specHit 'Sparziel' $node 'C.UTF-8' $nodeIgn
    Check 'Gegenprobe node spec unter LC_ALL=C.UTF-8 gruen' ($r.Code -eq 0) "$($r.Code)"
    $r = Invoke-Wrapped $tapHit 'Sparziel' $node 'C' $nodeIgn
    Check 'Gegenprobe node TAP: echter Test gruen' ($r.Code -eq 0) "$($r.Code)"
    $r = Invoke-Wrapped "printf `"  $H unter (1ms)\n$H t/b.test.mjs (5ms)\n`"; exit 0" 'unter' $node 'C' $nodeIgn
    Check 'Gegenprobe: eingerueckter Unter-Test zaehlt' ($r.Code -eq 0) "$($r.Code)"
    $r = Invoke-Wrapped 'printf "ok 1 - weg # SKIP\nok 2 - t/b.test.mjs\n"; exit 0' 'weg' $node 'C' $nodeIgn
    Check 'uebersprungener Test zaehlt nicht' ($r.Code -eq 3) "$($r.Code)"
    $r = Invoke-Wrapped "printf `"$H Sparziel x (1ms)\n`"; exit 1" 'Sparziel' $node 'C' $nodeIgn
    Check 'Filter mit Treffer, Test rot: Exit des Befehls bleibt' ($r.Code -eq 1) "$($r.Code)"
    $r = Invoke-Wrapped 'echo "test result: ok. 0 passed; 0 failed; 7 filtered out"; exit 0' 'detect' $cargo
    Check 'cargo, Filter ohne Treffer: Exit 3' ($r.Code -eq 3) "$($r.Code)"
    $r = Invoke-Wrapped 'echo "test result: ok. 0 passed; 0 failed"; echo "test result: ok. 3 passed; 0 failed; 4 filtered out"; exit 0' 'detect' $cargo
    Check 'Gegenprobe cargo: ein Binary mit Treffer genuegt' ($r.Code -eq 0) "$($r.Code)"
    $r = Invoke-Wrapped $specMiss "a 'b" $node 'C' $nodeIgn
    Check 'Filter mit Leerzeichen und Anfuehrungszeichen steht woertlich in der Meldung' ($r.Code -eq 3 -and $r.Out.Contains("Filter 'a 'b' trifft")) $r.Out
} finally { Remove-Item $tmp -Force -ErrorAction SilentlyContinue }

$threw = $false; try { [void](New-FilterHitShell -Command 'x' -FilterVar 'a;b' -PassPattern 'p') } catch { $threw = $true }
Check 'ungueltiger Variablen-Name wirft' $threw ''
$line = New-FilterHitShell -Command 'node --test "$X"' -FilterVar 'TFH_FILTER' -PassPattern $node -IgnorePattern $nodeIgn
Check 'Rueckgabe ohne doppelte Anfuehrungszeichen (PS 5.1 an docker.exe)' (-not $line.Contains('"')) $line

# Verdrahtung: card_render_test nutzt den Umschlag, und der CI-Job card-render prueft beide Richtungen im echten Container.
$u8 = New-Object System.Text.UTF8Encoding($false)
$src = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'card_render_test.ps1'), $u8)
Check 'card_render_test.ps1 nutzt New-FilterHitShell mit Ignorier-Muster' ($src -match 'test_filter_hit\.ps1' -and $src -match 'New-FilterHitShell[^\r\n]*-IgnorePattern \$NodeTestIgnorePattern') ''
$ci = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.github\workflows\ci.yml'), $u8)
Check 'ci.yml: Filter ohne Treffer erwartet Exit 3' ($ci -match "card_render_test\.ps1 -Filter '[^']+'\s+if \(\`$LASTEXITCODE -ne 3\)") ''
Check 'ci.yml: Filter mit echtem Testnamen laeuft' ($ci -match "run: \./scripts/dev/card_render_test\.ps1 -Filter '[^']+'") ''

Write-Host ''
if ($fails) { Write-Host "$fails Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $fails
