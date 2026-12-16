#Requires -Version 7.6
# Selbsttest von scripts/ci_prek_shard.ps1: die Teile 1..n zusammen sind genau die Commit- und Voll-Haken (jeder einmal), kein Teil leer,
# jeder Haken der Stufe manual laeuft in einem Teil oder in dem Job, den $Elsewhere nennt, ein ungueltiger Teil wirft. Dazu: Haken mit eigener Umgebung in Teil 1,
# kein --dry-run, -Fingerprint folgt dem Inhalt von PREK_HOME. Braucht prek im PATH; startet keinen Haken.
# Usage:  .\scripts\dev\ci_prek_shard_test.ps1   Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script = Join-Path $PSScriptRoot '..\ci_prek_shard.ps1'
$fails = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" -ForegroundColor Green } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:fails++ }
}
$cfg = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.pre-commit-config.yaml'))
$n = 6
$parts = @(1..$n | ForEach-Object { , @(((& $script -Shard "$_/$n" -List | Out-String).Trim() | ConvertFrom-Json)) })
$all = @($parts | ForEach-Object { $_ })
Check 'kein Teil leer' (-not @($parts | Where-Object { $_.Count -eq 0 }).Count) (($parts | ForEach-Object { $_.Count }) -join '/')
Check 'jeder Haken genau einmal' (@($all | Group-Object | Where-Object { $_.Count -gt 1 }).Count -eq 0) (($all | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object Name) -join ',')
Check 'die Teile enthalten die Commit-Haken (Stichproben aus der Konfiguration)' ((@('end-of-file-fixer', 'ps-lint', 'gate-timing-test') | Where-Object { $_ -notin $all }).Count -eq 0) ($all -join ',')
# Teil 1 traegt fest die Haken mit eigener Umgebung; shellcheck steht fuer ihn, daneben die fuenf schwersten ohne Umgebung.
$heavy = @('privacy-lint-test', 'privacy-review-hook-test', 'ratchet-guard-test', 'sprint-evidence-test', 'ui-text-review-stamp-test', 'shellcheck')
Check 'die fuenf schwersten Haken und shellcheck stehen in sechs verschiedenen Teilen' (@($parts | Where-Object { @($_ | Where-Object { $_ -in $heavy }).Count -gt 1 }).Count -eq 0) (($parts | ForEach-Object { @($_ | Where-Object { $_ -in $heavy }) -join '+' }) -join ' | ')
# Nur ein Teil installiert Umgebungen: jeder Haken mit eigener Sprache (und der Wegwerf-Repo-Test, der eine braucht) liegt in Teil 1.
$noEnv = @('system', 'script', 'pygrep', 'fail', 'docker', 'docker_image', 'docker-image')
$listed = @(foreach ($stage in 'pre-commit', 'manual') {
        $hooks = (@(& prek list --hook-stage $stage --output-format json) -join "`n") | ConvertFrom-Json
        $hooks
    })
$envIds = @($listed | Where-Object { $noEnv -notcontains $_.language } | ForEach-Object { $_.id }) + @('shellcheck-full-test') | Select-Object -Unique
Check 'es gibt Haken mit eigener Umgebung (sonst prueft der naechste Fall nichts)' (@($envIds).Count -ge 5) "$(@($envIds).Count)"
$outside = @($envIds | Where-Object { $_ -notin $parts[0] })
Check 'alle Haken mit eigener Umgebung liegen in Teil 1' (-not $outside) ($outside -join ',')
$src = [System.IO.File]::ReadAllText($script)
Check 'Teile ohne --dry-run (der installiert alle Umgebungen)' ($src -notmatch '(?m)^[^#]*&\s*prek\s[^\r\n]*--dry-run') ''

# Kennung des Zwischenspeichers: gleich bei gleichem Inhalt, anders, sobald eine Umgebung dazukommt.
$prevHome = $env:PREK_HOME
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('ci_prek_shard_test_' + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'repos\a'), (Join-Path $tmp 'hooks\python-x') | Out-Null
    $env:PREK_HOME = $tmp
    $f1 = "$(& $script -Fingerprint)"; $f2 = "$(& $script -Fingerprint)"
    New-Item -ItemType Directory -Force -Path (Join-Path $tmp 'hooks\node-y') | Out-Null
    $f3 = "$(& $script -Fingerprint)"
    Check 'Kennung stabil bei gleichem Inhalt' ($f1 -match '^[0-9a-f]{16}$' -and $f1 -eq $f2) "$f1 $f2"
    Check 'Kennung aendert sich mit neuer Umgebung' ($f1 -ne $f3) "$f1 $f3"
} finally { $env:PREK_HOME = $prevHome; Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }
$else = (& $script -Elsewhere | Out-String) | ConvertFrom-Json
foreach ($p in $else.PSObject.Properties) {
    Check "$($p.Name) steht in keinem Teil" ($p.Name -notin $all -and $cfg -match "id: $([regex]::Escape($p.Name))\b") ''
    $wf = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "..\..\.github\workflows\$($p.Value.Workflow)"))
    Check "$($p.Name) laeuft stattdessen in $($p.Value.Workflow) ($($p.Value.Script))" ($wf.Contains($p.Value.Script.Replace('scripts/', './scripts/')) -or $wf.Contains($p.Value.Script)) ''
}
# Jeder Haken, der nicht vor dem Push laeuft, laeuft auf GitHub: Stufe manual heisst Teil oder $Elsewhere.
$manual = @([regex]::Matches($cfg, '(?m)^\s+- id:\s*(\S+)\s*\r?\n(?:(?!\s+- id:).*\r?\n)*?\s+stages:\s*\[manual\]') | ForEach-Object { $_.Groups[1].Value })
Check 'jeder manual-Haken laeuft auf GitHub (Teil oder eigener Job)' (@($manual | Where-Object { $_ -notin $all -and -not $else.PSObject.Properties[$_] }).Count -eq 0) (($manual | Where-Object { $_ -notin $all -and -not $else.PSObject.Properties[$_] }) -join ',')
$threw = $false; try { [void](& $script -Shard '5/4' -List) } catch { $threw = $true }
Check "Teil '5/4' wirft" $threw ''
if ($fails) { Write-Host "ci_prek_shard_test: $fails FAIL" -ForegroundColor Red } else { Write-Host 'ci_prek_shard_test: alles gruen' -ForegroundColor Green }
exit $fails
