#Requires -Version 7.6
# test_iban_lint.ps1 -- Waechter fuer Kontonummern in Testdaten (das Repo ist oeffentlich): eine IBAN mit gueltiger Pruefziffer
# kann ein echtes Konto sein. Unter tests/ darf eine gueltige IBAN darum nur aus dem Vorrat in tests/fixtures/README.md
# (Zeile "IBAN") stammen. Eine frei erfundene mit falscher Pruefziffer ist erlaubt: sie gehoert zu keinem Konto.
# Erkannt werden zwei Buchstaben, zwei Ziffern und 11 bis 30 weitere Zeichen, auch in Vierergruppen mit Leerzeichen.
#
# Aufruf: .\scripts\test_iban_lint.ps1 [-Root <Baum>] [-Verbose]   (-Root nur fuer den Selbsttest; -Verbose listet je Datei die Anzahl)
# Selbsttest: scripts/dev/test_iban_lint_test.ps1. Kein Docker, kein Netz. Exit-Code = Anzahl Fundstellen.
param([string]$Root, [switch]$Verbose)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$u8 = New-Object System.Text.UTF8Encoding($false)

# ISO 13616: die ersten vier Zeichen ans Ende, Buchstaben als 10..35, Rest modulo 97 muss 1 sein.
function Test-IbanChecksum([string]$Iban) {
    $s = $Iban.Substring(4) + $Iban.Substring(0, 4)
    $rem = 0
    foreach ($ch in $s.ToCharArray()) {
        $v = if ($ch -ge '0' -and $ch -le '9') { [int]$ch - 48 } else { [int]$ch - 55 }
        $rem = if ($v -ge 10) { ($rem * 100 + $v) % 97 } else { ($rem * 10 + $v) % 97 }
    }
    return $rem -eq 1
}

$stock = @{}
$readme = Join-Path $Root 'tests\fixtures\README.md'
if (Test-Path $readme) {
    foreach ($line in [System.IO.File]::ReadAllLines($readme, $u8)) {
        if ($line -notmatch '^\|\s*IBAN\s*\|') { continue }
        foreach ($m in [regex]::Matches($line, '`([^`]+)`')) { $stock[($m.Groups[1].Value -replace '\s', '').ToUpperInvariant()] = $true }
    }
}

# Laenderlaengen stehen nicht hier: die Pruefziffer entscheidet. Die Form schliesst Hashes und IDs aus (Wortgrenzen, Grossbuchstaben).
$rx = [regex]'(?<![A-Za-z0-9])([A-Z]{2}\d{2}(?: ?[A-Z0-9]{4}){2,7}(?: ?[A-Z0-9]{1,3})?)(?![A-Za-z0-9])'
# .pdf: die Mock-Auszuege tragen ihren Text unkomprimiert (make_doc_fixtures.ps1); ein komprimiertes PDF faellt hier nicht auf.
$textExt = '.sql', '.json', '.sh', '.js', '.mjs', '.cjs', '.ps1', '.md', '.csv', '.txt', '.yml', '.yaml', '.html', '.xml', '.pdf'
$hits = 0; $seen = 0
$dir = Join-Path $Root 'tests'
$files = if (Test-Path $dir) { @(Get-ChildItem $dir -Recurse -File | Where-Object { $_.Extension -in $textExt -and $_.FullName -ne $readme }) } else { @() }
foreach ($f in ($files | Sort-Object FullName)) {
    $rel = [System.IO.Path]::GetRelativePath($Root, $f.FullName).Replace('\', '/')
    $n = 0; $lineNo = 0
    foreach ($line in [System.IO.File]::ReadAllLines($f.FullName, $u8)) {
        $lineNo++
        foreach ($m in $rx.Matches($line)) {
            $iban = ($m.Groups[1].Value -replace ' ', '')
            if ($iban.Length -lt 15 -or $iban.Length -gt 34) { continue }
            if (-not (Test-IbanChecksum $iban)) { continue }
            $seen++
            if ($stock.ContainsKey($iban)) { continue }
            $hits++; $n++
            # Die Nummer selbst steht nicht in der Meldung: die Ausgabe landet in Commit- und CI-Protokollen.
            Write-Host "  [FAIL] ${rel}:${lineNo}: gueltige IBAN ausserhalb des Vorrats (tests/fixtures/README.md) -> eine aus dem Vorrat nehmen oder die Pruefziffer ungueltig machen." -ForegroundColor Red
        }
    }
    if ($Verbose -and $n) { Write-Host "  $n  $rel" }
}
if ($hits -eq 0) { Write-Host "test_iban_lint: OK ($($files.Count) Datei(en), $seen gueltige IBAN, alle aus dem Vorrat)" -ForegroundColor Green }
else { Write-Host "test_iban_lint: $hits gueltige IBAN ausserhalb des Vorrats." -ForegroundColor Red }
exit $hits
