#Requires -Version 7.6
# Wegwerf-Baum-Treiber der doc_lint-Bibliotheks-Tests (doc_lint_*_test.ps1). Dot-sourcen.
# Invoke-DocCase <Name> <Anzahl Meldungen> <rel -> Inhalt> <Teil der Meldung> <Pruefung: { param($Root) }>
# Exit-DocCases beendet mit Exit-Code = Anzahl roter Faelle (hoechstens 255).

$script:DocCaseFails = 0
$script:DocCaseCount = 0

function Invoke-DocCase([string]$Name, [int]$Want, [hashtable]$Files, [string]$Says, [scriptblock]$Check) {
    $u8 = New-Object System.Text.UTF8Encoding($false)
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('dlt_' + [guid]::NewGuid().ToString('N').Substring(0, 10))
    $script:DocCaseCount++
    try {
        New-Item -ItemType Directory -Force $dir | Out-Null
        foreach ($rel in $Files.Keys) {
            $p = Join-Path $dir $rel
            New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null
            [System.IO.File]::WriteAllText($p, [string]$Files[$rel], $u8)
        }
        try { $got = @(& $Check $dir) } catch { $got = @("Ausnahme: $($_.Exception.Message)") }
        $text = $got -join "`n"
        if ($got.Count -eq $Want -and (-not $Says -or $text.Contains($Says))) { Write-Host "  [PASS] $Name" }
        else { Write-Host "  [FAIL] $Name (erwartet $Want Meldung(en) '$Says', war $($got.Count)): $text" -ForegroundColor Red; $script:DocCaseFails++ }
    } finally { Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue }
}

function Exit-DocCases {
    if ($script:DocCaseCount -eq 0) { Write-Host '  [FAIL] kein Fall gelaufen' -ForegroundColor Red; exit 1 }
    Write-Host "$($script:DocCaseCount) Faelle, $($script:DocCaseFails) rot."
    exit [Math]::Min($script:DocCaseFails, 255)
}
