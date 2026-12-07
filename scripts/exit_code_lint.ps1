#Requires -Version 7.6
# exit_code_lint.ps1 -- ein Exit-Code aus einer Zaehlung wird auf 255 gedeckelt (hartes Gate, keine Ausnahmeliste).
# Unter Linux zaehlt der Exit-Code modulo 256: 256 Funde ergeben 0 und der Lauf gilt als gruen. Geprueft werden PowerShell-
# (scripts/**/*.ps1, tests/**/*.ps1, ueber den Syntaxbaum) und Shell-Dateien (scripts/**/*.sh, tests/**/*.sh, zeilenweise ohne
# Kommentare). Rot ist ein exit, dessen Wert eine Zaehlung ist (.Count oder eine Variable mit fail/error/err/hit/issue/finding/
# bad/problem/viol/miss/count im Namen) und weder 255 noch einen Vergleich enthaelt.
# Abhilfe: PowerShell exit ([Math]::Min($fails, 255)) oder exit ([int]($fails -gt 0)); bash exit $(( fails > 255 ? 255 : fails )).
# Aufruf: .\scripts\exit_code_lint.ps1 [-Root <Baum>]   (-Root nur fuer scripts/dev/exit_code_lint_test.ps1)
# Exit-Code = Anzahl Funde (hoechstens 255). Kein Docker, kein Netz.
param([string]$Root)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail([string]$Where, [string]$Expr) {
    Write-Host "  [FAIL] ${Where}: exit $Expr ohne Deckel auf 255 -- 256 Funde ergaeben Exit 0 (Abhilfe im Kopf von scripts/exit_code_lint.ps1)." -ForegroundColor Red
    $script:fails++
}
if ($Root) {
    $Root = (Resolve-Path $Root).Path
    $files = @(Get-ChildItem $Root -Recurse -File | ForEach-Object { [System.IO.Path]::GetRelativePath($Root, $_.FullName).Replace('\', '/') })
} else {
    $Root = (git -C $PSScriptRoot rev-parse --show-toplevel)
    if ($LASTEXITCODE -ne 0) { throw 'exit_code_lint: git rev-parse fehlgeschlagen' }
    $files = @(git -C $Root ls-files)
    if ($LASTEXITCODE -ne 0) { throw 'exit_code_lint: git ls-files fehlgeschlagen' }
}
$count = '(?i)\.Count\b|\$\{?\w*(fail|error|err|hit|issue|finding|bad|problem|viol|miss|count)\w*'
$capped = '255|-gt\b|-ge\b|-ne\b|-eq\b|-lt\b|-le\b|>|<|!='
function Test-Uncapped([string]$Expr) { ($Expr -match $count) -and ($Expr -notmatch $capped) }

foreach ($rel in ($files | Where-Object { $_ -match '^(scripts|tests)/.+\.ps1$' })) {
    $tk = $null; $er = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput([System.IO.File]::ReadAllText((Join-Path $Root $rel), $u8), [ref]$tk, [ref]$er)
    foreach ($x in $ast.FindAll({ param($a) $a -is [System.Management.Automation.Language.ExitStatementAst] -and $a.Pipeline }, $true)) {
        $e = $x.Pipeline.Extent.Text
        if (Test-Uncapped $e) { Fail "${rel}:$($x.Extent.StartLineNumber)" $e }
    }
}
foreach ($rel in ($files | Where-Object { $_ -match '^(scripts|tests)/.+\.sh$' })) {
    $no = 0
    foreach ($raw in ([System.IO.File]::ReadAllText((Join-Path $Root $rel), $u8) -split "`n")) {
        $no++
        $l = [regex]::Replace($raw, '(^|\s)#.*$', '')
        foreach ($m in [regex]::Matches($l, '(?<![\w-])exit\s+("?\$(?:\(\([^)]*\)\)|\{?\w+\}?)"?)')) {
            if (Test-Uncapped $m.Groups[1].Value) { Fail "${rel}:$no" $m.Groups[1].Value }
        }
    }
}
if ($fails -eq 0) { Write-Host 'exit_code_lint: OK' -ForegroundColor Green }
else { Write-Host "exit_code_lint: $fails Fund(e)" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
