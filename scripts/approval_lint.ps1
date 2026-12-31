#Requires -Version 7.6
# approval_lint.ps1 -- Auth-Matrix-Lint (hartes Gate). Prueft die `approval_matrix`-Bloecke der Paket-Manifeste
# (gelesen ueber scripts/build/lib/approval_matrix.ps1) gegen die Werkzeug-Dateien im Dienst kern, fail-closed:
#   (b) kein Orphan: jeder Matrix-Eintrag entspricht einem Werkzeug packages/<pkg>/kern/tools/<name>.ts des Pakets, das ihn nennt;
#   (c) Matrix-Selbstkonsistenz (lib): gueltiger tier-Enum, kein Doppel-Eintrag, Verb-Praefix-Strictness;
#   (e) Stufe self: ein Schreib-Werkzeug, das nur $ApprovalSelfFn ruft (per_user fest), ohne scope-Eingang; sonst waere self ein
#       Owner-Bypass fuer Haushalts-Kontexte.
# Die Gegenrichtung haelt der Lader (provisioning/kern/src/loader.ts): Er liest die Stufe aus dem Manifest des eigenen Pakets,
# und ein Schreib-Werkzeug ohne Stufe ist ein Problem, an dem coverage.test.ts rot wird.
# Aufruf: .\scripts\approval_lint.ps1
# Exit-Code = Anzahl Fehler. Kein LLM, kein Netz, kein Substrat.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

# --- Matrix laden + Selbstkonsistenz (c) ---
. (Join-Path $RepoRoot 'scripts\build\lib\approval_matrix.ps1')
$am = Get-ApprovalMatrix $RepoRoot
foreach ($e in $am.Errors) { Fail "matrix: $e" }
$matrix = @{}; foreach ($k in $am.Entries.Keys) { $matrix[$k] = $am.Entries[$k].Tier }

$seen  = @{}

# --- Dienst kern: Werkzeug-Dateien (b) und Stufe self (e) ---
# Name in der Matrix: agent.<pkg>.tool_<name>; core laesst den Paket-Teil weg oder traegt einen eigenen (wie workflowNames in loader.ts).
function Get-KernMatrixTool([string]$Entry, [string]$Pkg, $Tools) {
    foreach ($t in $Tools) {
        if ($Entry -ceq "agent.$Pkg.tool_$($t.Name)" -or ($Pkg -ceq 'core' -and $Entry -cmatch "^agent(\.[a-z0-9_]+)?\.tool_$($t.Name)$")) { return $t }
    }
}
function Get-KernSelfIssue([string]$Text) {
    if ($Text -cnotmatch '\bdefineWriteTool\s*\(') { 'Stufe self braucht ein Schreib-Werkzeug (defineWriteTool)' }
    # Jede genannte fn zaehlt, auch in freiem SQL; ausgenommen core.fn_resolve_fact_dates (reine Rechnung ohne Tabellenzugriff).
    $fns = @([regex]::Matches($Text, '\b[a-z_]+\.fn_[a-z0-9_]+') | ForEach-Object { $_.Value } | Where-Object { $_ -cne 'core.fn_resolve_fact_dates' } | Sort-Object -Unique)
    if (($fns -join ',') -cne $ApprovalSelfFn) { "Stufe self darf nur $ApprovalSelfFn rufen (gefunden: $($fns -join ', '))" }
    if ($Text -cmatch '\bscope\b') { 'Stufe self darf keinen scope-Eingang haben' }
}
. (Join-Path $PSScriptRoot 'lib\config_reads.ps1')   # Get-KernSources
foreach ($p in (Get-ChildItem -Path (Join-Path $RepoRoot 'packages') -Directory)) {
    $tools = @(Get-KernSources $p.FullName 'tools')
    foreach ($entry in @($matrix.Keys | Where-Object { $am.Entries[$_].Package -ceq $p.Name })) {
        $t = Get-KernMatrixTool $entry $p.Name $tools
        if (-not $t) { continue }
        $seen[$entry] = $true
        if ($matrix[$entry] -eq 'self') { foreach ($i in (Get-KernSelfIssue $t.Text)) { Fail "${entry} ($($t.Rel)): $i" } }
    }
}
# Selbst-Asserts: je Regel ein guter und ein schlechter Fall.
$okSelf = "defineWriteTool({ fields: { facts: {} }, write: { fn: '$ApprovalSelfFn', role: 'host' } })"
foreach ($sa in @(
    @{ n = 'self gut';              got = @(Get-KernSelfIssue $okSelf).Count; want = 0 },
    @{ n = 'self mit Datums-Aufloesung'; got = @(Get-KernSelfIssue ($okSelf + "; ctx.db.as('host').one('SELECT core.fn_resolve_fact_dates(1)')")).Count; want = 0 },
    @{ n = 'self mit fremder fn';   got = @(Get-KernSelfIssue $okSelf.Replace($ApprovalSelfFn, 'agent.fn_set_context_facts')).Count; want = 1 },
    @{ n = 'self mit fn im SQL';    got = @(Get-KernSelfIssue ($okSelf + "; ctx.db.as('host').one('SELECT agent.fn_set_context_facts(1)')")).Count; want = 1 },
    @{ n = 'self mit alsoWrites';   got = @(Get-KernSelfIssue $okSelf.Replace('fields:', "alsoWrites: ['demo.fn_x'], fields:")).Count; want = 1 },
    @{ n = 'self mit scope';        got = @(Get-KernSelfIssue $okSelf.Replace('facts:', 'scope:')).Count; want = 1 },
    @{ n = 'self am Sende-Werkzeug'; got = @(Get-KernSelfIssue $okSelf.Replace('defineWriteTool', 'defineSendTool')).Count; want = 1 },
    @{ n = 'Eintrag findet Datei';  got = (Get-KernMatrixTool 'agent.demo.tool_set_x' 'demo' @(@{ Name = 'x' }, @{ Name = 'set_x' })).Name; want = 'set_x' },
    @{ n = 'Eintrag ohne Datei';    got = @(Get-KernMatrixTool 'agent.demo.tool_set_x' 'demo' @(@{ Name = 'set' }, @{ Name = 'set_xy' }, @{ Name = 'x' })).Count; want = 0 },
    @{ n = 'fremdes Paket im Namen'; got = @(Get-KernMatrixTool 'agent.other.tool_set_x' 'demo' @(@{ Name = 'set_x' })).Count; want = 0 },
    @{ n = 'core mit eigenem Teil'; got = (Get-KernMatrixTool 'agent.guide.tool_set_x' 'core' @(@{ Name = 'set_x' })).Name; want = 'set_x' })) {
    if ($sa.got -cne $sa.want) { Fail "Selbst-Assert '$($sa.n)': erwartet $($sa.want), gefunden $($sa.got)" }
}

# --- Orphan-Check (b) ---
foreach ($tool in $matrix.Keys) {
    if (-not $seen.ContainsKey($tool)) { Fail "matrix: Eintrag '$tool' entspricht keinem Werkzeug im Dienst kern (Orphan/Tippfehler)" }
}

if ($fails -eq 0) { Write-Host "approval_lint: OK ($($matrix.Count) Matrix-Eintraege, alle mit Werkzeug und gueltiger Stufe)" -ForegroundColor Green }
else { Write-Host "approval_lint: $fails Fehler" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
