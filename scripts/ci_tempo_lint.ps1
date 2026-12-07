#Requires -Version 7.6
# ci_tempo_lint.ps1 -- Waechter fuer die Tempo-Regeln der schweren CI-Workflows (ci.yml, free-gates.yml, genericity.yml):
#   (Q) Warteschlange: concurrency auf Workflow-Ebene mit der gemeinsamen Gruppe heavy-feat-<workflow> fuer feat-Branches und PRs,
#       eigener Gruppe je Ref fuer main, integ/* und Tags, cancel-in-progress: false und queue: max. Ein voller Satz belegt
#       ~250 Platz-Minuten, zwei zugleich ueberlaufen die 40 Plaetze; queue haelt die Reihenfolge statt den Wartenden zu ersetzen.
#   (S) Seed: main, integ/* und Tags pruefen vom kalten Stand. Ein aelteres Seed-Paket als Basis (restore-keys) kommt in
#       free-gates.yml nur ueber den Praefix, den Test-TestStackReleaseRef fuer diese Refs leer laesst; -Incremental steht in keinem
#       anderen Workflow; bootstrap_test_stack.ps1 verweigert -Incremental selbst auf diesen Refs.
# Aufruf: .\scripts\ci_tempo_lint.ps1 [-Root <Baum>]   (-Root nur fuer scripts/dev/ci_tempo_lint_test.ps1)
# Exit-Code = Anzahl Fehler. Kein Netz, kein Docker.
param([string]$Root)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$Root = (Resolve-Path $Root).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

$Heavy = @('ci.yml', 'free-gates.yml', 'genericity.yml')
# Die Ausnahmen von der gemeinsamen Gruppe, woertlich wie im Workflow (jede Abweichung soll hier auffallen).
$Release = "(github.ref == 'refs/heads/main' || startsWith(github.ref, 'refs/heads/integ/') || startsWith(github.ref, 'refs/tags/') || startsWith(github.head_ref, 'integ/') || github.base_ref == 'main')"

foreach ($wf in $Heavy) {
    $path = Join-Path $Root ".github/workflows/$wf"
    if (-not (Test-Path $path)) { Fail "${wf}: fehlt"; continue }
    $lines = [System.IO.File]::ReadAllText($path, $u8) -split "\r?\n"
    $start = [array]::IndexOf($lines, 'concurrency:')
    if ($start -lt 0) { Fail "${wf}: kein concurrency-Block auf Workflow-Ebene"; continue }
    $block = @()
    for ($i = $start + 1; $i -lt $lines.Count -and ($lines[$i] -match '^\s' -or $lines[$i] -eq ''); $i++) {
        if ($lines[$i] -notmatch '^\s*(#|$)') { $block += $lines[$i].Trim() }
    }
    $group = @($block | Where-Object { $_ -like 'group:*' }) | Select-Object -First 1
    if (-not $group) { Fail "${wf}: concurrency ohne group"; continue }
    if (-not $group.Contains("format('heavy-feat-{0}', github.workflow)")) { Fail "${wf}: group ohne die gemeinsame Gruppe heavy-feat-<workflow> fuer feat-Branches" }
    if (-not $group.Contains("`${{ $Release && format(")) { Fail "${wf}: group nimmt main, integ/* und Tags nicht woertlich aus ($Release)" }
    if ($block -notcontains 'cancel-in-progress: false') { Fail "${wf}: cancel-in-progress muss false sein (ein Lauf eines anderen Branches beendet sonst den laufenden)" }
    if ($block -notcontains 'queue: max') { Fail "${wf}: queue: max fehlt (ohne ersetzt ein neuer Wartender den alten)" }
}

# --- (S) Seed kalt auf Release-Refs ---------------------------------------------------------------------------------------
$fg = Join-Path $Root '.github/workflows/free-gates.yml'
$fgText = if (Test-Path $fg) { [System.IO.File]::ReadAllText($fg, $u8) } else { '' }
if (-not $fgText.Contains('$prefix = if (Test-TestStackReleaseRef $env:GITHUB_REF $env:GITHUB_HEAD_REF $env:GITHUB_BASE_REF) { '''' } else {')) {
    Fail 'free-gates.yml: der Seed-Praefix (restore-keys) wird nicht ueber Test-TestStackReleaseRef fuer main/integ/Tags geleert'
}
foreach ($m in [regex]::Matches($fgText, '(?m)^\s*restore-keys:\s*(.*)$')) {
    if ($m.Groups[1].Value.Trim() -ne '${{ steps.key.outputs.prefix }}') { Fail "free-gates.yml: restore-keys '$($m.Groups[1].Value.Trim())' statt `${{ steps.key.outputs.prefix }}" }
}
foreach ($wf in @(Get-ChildItem (Join-Path $Root '.github/workflows') -Filter *.yml -ErrorAction SilentlyContinue)) {
    if ($wf.Name -ne 'free-gates.yml' -and [System.IO.File]::ReadAllText($wf.FullName, $u8).Contains('-Incremental')) { Fail "$($wf.Name): -Incremental nur im Seed-Job von free-gates.yml" }
}
$boot = Join-Path $Root 'scripts/dev/bootstrap_test_stack.ps1'
if (-not (Test-Path $boot) -or -not [System.IO.File]::ReadAllText($boot, $u8).Contains('if ($Incremental -and (Test-TestStackReleaseRef $env:GITHUB_REF $env:GITHUB_HEAD_REF $env:GITHUB_BASE_REF)) { throw')) {
    Fail 'bootstrap_test_stack.ps1: die Sperre gegen -Incremental auf main/integ/Tags fehlt'
}

if ($fails) { Write-Host "ci_tempo_lint: $fails Fehler" -ForegroundColor Red } else { Write-Host 'ci_tempo_lint: gruen' -ForegroundColor Green }
exit ([Math]::Min($fails, 255))
