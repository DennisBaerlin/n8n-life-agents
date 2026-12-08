#Requires -Version 7.6
# pipe_grep_lint.ps1 -- Waechter fuer Shell-Runner unter tests/: kein stilles grep (-q, --quiet, --silent) am Ende einer Pipe.
# grep -q endet beim ersten Treffer; schreibt der Vorgaenger noch, stirbt er an SIGPIPE, und unter `set -o pipefail` zaehlt der
# Treffer dann als "nicht gefunden" (tritt nur unter Last auf, der Fall wackelt). Ob eine Datei pipefail setzt, prueft der Lint
# nicht: Fall-Dateien werden in Runner mit pipefail eingebunden.
# Stattdessen: grep -q <muster> <<<"$(schreiber)" bzw. <<<"$variable", oder die Ausgabe mit einem festen Wert vergleichen ([ "$(schreiber)" = wert ]).
#
# Aufruf: .\scripts\pipe_grep_lint.ps1 [-Root <Baum>]   (-Root nur fuer den Selbsttest)
# Selbsttest: scripts/dev/pipe_grep_lint_test.ps1. Kein Docker, kein Netz. Exit-Code = Anzahl Fundstellen.
param([string]$Root)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$u8 = New-Object System.Text.UTF8Encoding($false)

$quiet = 'grep\s+(?:-{1,2}[^\s]+\s+)*?(?:-[A-Za-z]*q[A-Za-z]*|--quiet|--silent)(?=\s|$)'
$rxInline = [regex]"(?<!\|)\|&?(?!\|)\s*$quiet"
$rxStart = [regex]"^\s*$quiet"
$hits = 0
$dir = Join-Path $Root 'tests'
$files = if (Test-Path $dir) { @(Get-ChildItem $dir -Recurse -File -Filter *.sh | Sort-Object FullName) } else { @() }
foreach ($f in $files) {
    $rel = [System.IO.Path]::GetRelativePath($Root, $f.FullName).Replace('\', '/')
    $lineNo = 0; $openPipe = $false
    foreach ($line in [System.IO.File]::ReadAllLines($f.FullName, $u8)) {
        $lineNo++
        if ($line -match '^\s*#') { continue }
        if ($rxInline.IsMatch($line) -or ($openPipe -and $rxStart.IsMatch($line))) {
            $hits++
            Write-Host "  [FAIL] ${rel}:${lineNo}: stilles grep am Ende einer Pipe -> grep -q <muster> <<<`"`$(schreiber)`" (Grund im Kopf von scripts/pipe_grep_lint.ps1)." -ForegroundColor Red
        }
        $openPipe = $line -match '(?<!\|)\|\s*$'
    }
}
if ($hits -eq 0) { Write-Host "pipe_grep_lint: OK ($($files.Count) Datei(en), kein stilles grep am Ende einer Pipe)" -ForegroundColor Green }
else { Write-Host "pipe_grep_lint: $hits Stelle(n) mit stillem grep am Ende einer Pipe." -ForegroundColor Red }
exit $hits
