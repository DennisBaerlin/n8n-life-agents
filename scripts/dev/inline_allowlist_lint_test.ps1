#Requires -Version 5.1
# inline_allowlist_lint_test.ps1 -- scripts/inline_allowlist_lint.ps1: Eine Ausnahmeliste aus festen Werten im Code eines Lints
# ist rot (Liste, Tabelle mit Schluesseln ohne Anfuehrungszeichen, Endung Ok, verschachtelt); leere Sammler, eingelesene Listen,
# Listen aus Variablen, andere Namen, Tests und Nicht-Lint-Skripte bleiben gruen. Wegwerf-Baum, kein Docker, kein Netz.
# Usage: .\scripts\dev\inline_allowlist_lint_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = Join-Path $PSScriptRoot '..\inline_allowlist_lint.ps1'
$script:fails = 0; $script:passes = 0
function Assert([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:passes++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:fails++; Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red }
}
$root = Join-Path ([System.IO.Path]::GetTempPath()) ('inline_allow_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$u8 = [System.Text.UTF8Encoding]::new($true)
function Invoke-Case([string]$Rel, [string]$Code) {
    if (Test-Path $root) { Remove-Item -Recurse -Force $root }
    $p = Join-Path $root $Rel
    New-Item -ItemType Directory -Force (Split-Path -Parent $p) | Out-Null
    [System.IO.File]::WriteAllText($p, $Code, $u8)
    $prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
    try { $out = & (Get-Process -Id $PID).Path -NoProfile -File $lint -Root $root *>&1 | Out-String } finally { $ErrorActionPreference = $prev }
    return @{ Code = $LASTEXITCODE; Out = $out }
}
function Red([string]$Name, [string]$Rel, [string]$Code, [string]$Var) {
    $r = Invoke-Case $Rel $Code
    Assert $Name ($r.Code -ge 1 -and $r.Out -match ([regex]::Escape("`$$Var"))) "(Exit $($r.Code): $($r.Out))"
}
function Green([string]$Name, [string]$Rel, [string]$Code) {
    $r = Invoke-Case $Rel $Code
    Assert $Name ($r.Code -eq 0) "(Exit $($r.Code): $($r.Out))"
}

# Erfundene Pfade im Wegwerf-Baum:
$top = 'scripts/demo_lint.ps1'  # lint-ignore: erfundener Pfad im Wegwerf-Baum
$libPart = 'scripts/lib/demo_lint_part.ps1'  # lint-ignore: erfundener Pfad im Wegwerf-Baum
$buildLint = 'scripts/build/demo_lint.ps1'  # lint-ignore: erfundener Pfad im Wegwerf-Baum
$devTest = 'scripts/dev/demo_lint_test.ps1'  # lint-ignore: erfundener Pfad im Wegwerf-Baum
$guardFile = 'scripts/demo_guard.ps1'  # lint-ignore: erfundener Pfad im Wegwerf-Baum

try {
    Write-Host '(1) Rot: Ausnahmen im Code'
    Red 'Text-Liste' $top "`$fooAllow = @('a', 'b')`n" 'fooAllow'
    Red 'mehrzeilig mit Kommentaren' $top "`$staleExempt = @(`n    # Grund`n    'wf.a'`n)`n" 'staleExempt'
    Red 'Tabelle mit nackten Schluesseln' $top "`$budgetExempt = @{`n    plan_review = 'Grund'`n}`n" 'budgetExempt'
    Red 'Tabelle mit Listen-Werten' $top "`$promptAllow = @{ 'x.sh' = @('ui_input'); 'y.sh' = @() }`n" 'promptAllow'
    Red 'Endung Ok' $libPart "`$beGenericOk = @{ 'core.a' = 'Grund' }`n" 'beGenericOk'
    Red 'Text mit eingesetzter Variable' $top "`$hostAllow = @(`"`$x.example`")`n" 'hostAllow'
    Red 'Kurzform ohne @()' $top "`$geminiAllowed = 'a', 'b'`n" 'geminiAllowed'
    Red 'Build-Lint' $buildLint "`$WhitelistX = @('a')`n" 'WhitelistX'

    Write-Host '(2) Gruen: kein Inline-Bestand'
    Green 'leerer Sammler' $top "`$allow = @{}`n`$allowed = @()`n"
    Green 'eingelesene Liste' $top "`$tgAllow = @(([System.IO.File]::ReadAllText('scripts/build/a_allowlist.json') | ConvertFrom-Json).allow)`n"
    Green 'ueber den Leser' $top "`$fooAllow = Get-LintAllowNames 'demo_lint' 'fooAllow'`n"
    Green 'Liste aus Variablen' $top "`$allowed = @(`$a, `$b)`n"
    Green 'anderer Name' $top "`$skipKeys = @('chatId')`n`$hook = @('a')`n`$saValid = @{ 'x' = 'y' }`n"
    Green 'nur Zahlen, kein Text' $top "`$portsAllowed = @(1, 2)`n"
    Green 'Test-Skript' $devTest "`$fooAllow = @('a')`n"
    Green 'kein Lint-Skript' $guardFile "`$fooAllow = @('a')`n"
} finally { if (Test-Path $root) { Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue } }

Write-Host "inline_allowlist_lint_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
