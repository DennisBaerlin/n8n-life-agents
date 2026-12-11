#Requires -Version 7.6
# ci_tempo_lint.ps1 -- Waechter fuer die Tempo-Regeln der schweren CI-Workflows (ci.yml, free-gates.yml, genericity.yml):
#   (Q) Warteschlange: free-gates.yml und genericity.yml haben auf Workflow-Ebene die gemeinsame Gruppe heavy-feat-<workflow> fuer
#       feat-Branches und PRs, eigene Gruppe je Ref fuer main, integ/* und Tags; ein grosser Satz belegt die meisten der 40 Plaetze.
#       ci.yml (kurz, auf jedem Arbeits-Zweig vor dem Sammel-Zweig) hat eine eigene Gruppe je Ref, keine gemeinsame Schlange.
#       Alle drei: cancel-in-progress: false und queue: max (ohne queue ersetzt ein neuer Wartender den alten; eine Reihenfolge
#       garantiert GitHub nicht).
#   (R) Kein Doppel-Lauf auf main: free-gates.yml und genericity.yml haben den Job seen, dessen Schritt nur bei
#       github.event_name == 'push' && github.ref == 'refs/heads/main' laeuft und mit continue-on-error nie rot wird; jeder andere
#       Job ausser seen und den Speicher-Fuellern stack-seed/linux-setup haengt per needs an seen und traegt
#       needs.seen.outputs.green != 'true' im if. ci.yml hat keinen seen-Job (laeuft auf main voll: prek, Zwischenspeicher).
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
    if ($wf -eq 'ci.yml') {
        if ($group -ne "group: `${{ format('{0}-{1}', github.workflow, github.ref) }}") { Fail "${wf}: group muss je Ref sein (format('{0}-{1}', github.workflow, github.ref)), ci steht in keiner gemeinsamen Schlange" }
    } else {
        if (-not $group.Contains("format('heavy-feat-{0}', github.workflow)")) { Fail "${wf}: group ohne die gemeinsame Gruppe heavy-feat-<workflow> fuer feat-Branches" }
        if (-not $group.Contains("`${{ $Release && format(")) { Fail "${wf}: group nimmt main, integ/* und Tags nicht woertlich aus ($Release)" }
    }
    if ($block -notcontains 'cancel-in-progress: false') { Fail "${wf}: cancel-in-progress muss false sein (ein Lauf eines anderen Branches beendet sonst den laufenden)" }
    if ($block -notcontains 'queue: max') { Fail "${wf}: queue: max fehlt (ohne ersetzt ein neuer Wartender den alten)" }
}

# --- (R) Kein Doppel-Lauf auf main -----------------------------------------------------------------------------------------
# Jobs der obersten Ebene unter jobs: mit ihren Zeilen (Einrueckung 2 = Job, 4 = Schluessel).
function Get-WorkflowJobs([string[]]$Lines) {
    $jobs = [ordered]@{}; $in = $false; $cur = $null
    foreach ($l in $Lines) {
        if ($l -eq 'jobs:') { $in = $true; continue }
        if (-not $in) { continue }
        if ($l -match '^#') { continue }  # Kommentar in Spalte 0 beendet jobs: nicht
        if ($l -match '^\S') { break }
        if ($l -match '^  ([A-Za-z0-9_-]+):\s*(#.*)?$') { $cur = $Matches[1]; $jobs[$cur] = [System.Collections.Generic.List[string]]::new(); continue }
        if ($cur) { $jobs[$cur].Add($l) }
    }
    return $jobs
}
$SeenStepIf = "if: github.event_name == 'push' && github.ref == 'refs/heads/main'"
$SeenCond = "needs.seen.outputs.green != 'true'"
$CacheFillers = @('stack-seed', 'linux-setup')
foreach ($wf in $Heavy) {
    $path = Join-Path $Root ".github/workflows/$wf"
    if (-not (Test-Path $path)) { continue }
    $jobs = Get-WorkflowJobs ([System.IO.File]::ReadAllText($path, $u8) -split "\r?\n")
    if ($wf -eq 'ci.yml') {
        if ($jobs.Contains('seen')) { Fail "${wf}: kein seen-Job (ci laeuft auf main voll: Pflicht-Check prek, Zwischenspeicher fuer Arbeits-Zweige)" }
        continue
    }
    if (-not $jobs.Contains('seen')) { Fail "${wf}: Job seen fehlt (Pruef-Jobs ueberspringen auf main, wenn der Stand schon gruen war)"; continue }
    $seen = @($jobs['seen'] | ForEach-Object { $_.Trim() })
    if ($jobs['seen'] | Where-Object { $_ -match '^    (if|needs):' }) { Fail "${wf}: seen ohne eigenes if/needs auf Job-Ebene (sonst uebersprungen, und alle Pruef-Jobs fielen mit)" }
    if ($seen -notcontains $SeenStepIf) { Fail "${wf}: der Schritt in seen laeuft nicht genau bei $SeenStepIf" }
    # Genau der Schritt mit $SeenStepIf: seen hat weitere Schritte (gate fuer Anfragen), deren continue-on-error zaehlt hier nicht.
    $at = [array]::IndexOf($seen, $SeenStepIf); $stepLines = @()
    if ($at -ge 0) {
        $from = $at; while ($from -gt 0 -and $seen[$from] -notmatch '^- ') { $from-- }
        $to = $at + 1; while ($to -lt $seen.Count -and $seen[$to] -notmatch '^- ') { $to++ }
        $stepLines = @($seen[$from..($to - 1)])
    }
    if (-not ($stepLines | Where-Object { $_ -like 'continue-on-error: true*' })) { Fail "${wf}: der Schritt in seen braucht continue-on-error: true (Fehler = voller Lauf, nie rot)" }
    if (-not ($seen | Where-Object { $_ -match '^actions: read(\s|$)' })) { Fail "${wf}: seen braucht permissions actions: read (Laeufe desselben Stands lesen)" }
    foreach ($name in $jobs.Keys) {
        if ($name -eq 'seen' -or $CacheFillers -contains $name) { continue }
        $body = @($jobs[$name] | Where-Object { $_ -match '^    \S' } | ForEach-Object { $_.Trim() })
        $needs = @($body | Where-Object { $_ -like 'needs:*' }) | Select-Object -First 1
        $cond = @($body | Where-Object { $_ -like 'if:*' }) | Select-Object -First 1
        if (-not $needs -or $needs -notmatch '(^needs:\s*seen\s*$)|([\[,]\s*seen\s*[\],])') { Fail "${wf}: Job $name haengt nicht per needs an seen" }
        if (-not $cond -or -not $cond.Contains($SeenCond)) { Fail "${wf}: Job $name ohne $SeenCond im if" }
    }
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
