#Requires -Version 7.6
# inline_allowlist_lint.ps1 -- Keine Ausnahmeliste im Code eines Lints: Ausnahmen stehen in scripts/build/<lint>_allowlist.json
# (Leser scripts/lib/lint_allowlist.ps1): Dort zeigt der Pflicht-Check rule-changes jeden neuen Eintrag in der Anfrage bei GitHub,
# wo das Ja des Owners zaehlt. Im Skript-Code saehe ihn keine Pruefung.
# Geprueft (Syntaxbaum, nicht Text): alle Skripte scripts/*lint*.ps1, scripts/lib/*lint*.ps1 und scripts/build/*lint*.ps1 ausser
# Tests. Rot ist eine Zuweisung an eine Variable, deren Name eine Ausnahme nennt (allow, except, exempt, whitelist, ignore;
# Endung Ok), wenn rechts eine Liste oder Tabelle nur aus festen Werten steht und mindestens ein Text darin vorkommt. Frei bleiben
# leere Sammler (@() / @{}), Listen aus Variablen oder Aufrufen (etwa das Einlesen einer JSON-Datei) und Beispiel-Daten der
# Selbsttests unter anderem Namen.
# Usage:  .\scripts\inline_allowlist_lint.ps1 [-Root <Baum>]   (-Root nur fuer scripts/dev/inline_allowlist_lint_test.ps1)
# Exit-Code = Anzahl Funde. Kein Docker, kein Netz.
param([string]$Root)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
if (-not $Root) { $Root = (git -C $PSScriptRoot rev-parse --show-toplevel) }
$Root = (Resolve-Path $Root).Path

$NameRx = '(?i)(allow|except|exempt|whitelist|ignore)'
$constTypes = @('StatementBlockAst', 'PipelineAst', 'CommandExpressionAst', 'ArrayExpressionAst', 'ArrayLiteralAst', 'HashtableAst',
    'StringConstantExpressionAst', 'ExpandableStringExpressionAst', 'ConstantExpressionAst', 'ParenExpressionAst')

# Liste/Tabelle nur aus festen Werten: Texte (auch mit eingesetzter Variable), Zahlen, $true/$false/$null, verschachtelt.
function Test-LiteralCollection($Rhs) {
    $hasText = $false
    foreach ($a in $Rhs.FindAll({ $true }, $true)) {
        $t = $a.GetType().Name
        if ($t -eq 'StringConstantExpressionAst' -or $t -eq 'ExpandableStringExpressionAst') { $hasText = $true; continue }
        if ($constTypes -contains $t) { continue }
        if ($t -eq 'VariableExpressionAst') {
            $inString = $false; $p = $a.Parent
            while ($p -and $p -ne $Rhs) { if ($p.GetType().Name -eq 'ExpandableStringExpressionAst') { $inString = $true; break }; $p = $p.Parent }
            if ($inString -or @('true', 'false', 'null') -contains $a.VariablePath.UserPath) { continue }
        }
        return $false
    }
    return $hasText
}

function Get-InlineAllowlists([string]$Path, [string]$Rel) {
    $tokens = $null; $errs = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errs)
    $out = @()
    foreach ($as in $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)) {
        if ($as.Left -isnot [System.Management.Automation.Language.VariableExpressionAst]) { continue }
        $name = $as.Left.VariablePath.UserPath
        if ($name -notmatch $NameRx -and $name -cnotmatch 'Ok$') { continue }
        $rhs = $as.Right
        $first = @($rhs.FindAll({ param($n) $n -is [System.Management.Automation.Language.ArrayExpressionAst] -or $n -is [System.Management.Automation.Language.HashtableAst] -or $n -is [System.Management.Automation.Language.ArrayLiteralAst] }, $true))
        if (-not $first.Count) { continue }
        if (Test-LiteralCollection $rhs) { $out += "${Rel}:$($as.Extent.StartLineNumber): `$$name" }
    }
    return , $out
}

$fails = 0
$files = @(Get-ChildItem -Path (Join-Path $Root 'scripts') -Filter '*lint*.ps1' -File -ErrorAction SilentlyContinue) +
    @(Get-ChildItem -Path (Join-Path $Root 'scripts\lib'), (Join-Path $Root 'scripts\build') -Filter '*lint*.ps1' -File -ErrorAction SilentlyContinue)
foreach ($f in ($files | Where-Object { $_.Name -notmatch '_test\.ps1$' } | Sort-Object FullName)) {
    $rel = $f.FullName.Substring($Root.Length).TrimStart('\', '/').Replace('\', '/')
    foreach ($hit in (Get-InlineAllowlists $f.FullName $rel)) {
        Write-Host "  [FAIL] Inline-Ausnahmeliste $hit -- nach scripts/build/<lint>_allowlist.json verschieben und per Get-LintAllowNames/Get-LintAllowMap lesen (scripts/lib/lint_allowlist.ps1)." -ForegroundColor Red
        $fails++
    }
}
if ($fails) { Write-Host "inline_allowlist_lint: $fails Inline-Ausnahmeliste(n)." -ForegroundColor Red } else { Write-Host "inline_allowlist_lint: OK ($($files.Count) Lint-Skripte)" }
exit ([Math]::Min($fails, 255))
