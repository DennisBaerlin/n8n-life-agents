#Requires -Version 7.6
# approval_lint.ps1 -- Auth-Matrix-Lint (hartes Gate). Prueft die gebauten Workflow-JSONs
# (packages/*/workflows/*.json) gegen die `approval_matrix`-Bloecke der Paket-Manifeste
# (gelesen ueber scripts/build/lib/approval_matrix.ps1, dieselbe lib wie build.ps1), fail-closed:
#   (a) jeder Gate-Aufruf-Node (executeWorkflow -> cachedResultName == agent.tool_human_approval) traegt
#       einen approval_tier-Input, der Workflow steht in der Matrix, und der Wert == sein Matrix-Eintrag;
#   (b) kein Orphan: jeder Matrix-Eintrag entspricht einem real gebauten Gate-Aufrufer oder, im Dienst kern (Manifest "runtime":
#       "kern"), einem Werkzeug packages/<pkg>/kern/tools/<name>.ts;
#   (c) Matrix-Selbstkonsistenz (lib): gueltiger tier-Enum, kein Doppel-Eintrag, Verb-Praefix-Strictness;
#   (d) Besitz: der Eintrag steht im Manifest des Pakets, in dessen workflows/-Verzeichnis die gebaute Datei liegt;
#   (e) Stufe self: genau ein Postgres-Node, der $ApprovalSelfFn ruft (Ausnahme: der Lese-Node "Resolve dates"), ausser dem
#       Gate kein executeWorkflow, kein scope-Eingang (Grund am Block); im Dienst kern: ein Schreib-Werkzeug, das nur diese fn ruft, ohne scope.
# (a) und (d) uebernimmt im Dienst der Lader (provisioning/kern/src/loader.ts): Er liest die Stufe aus dem Manifest des eigenen Pakets,
# und ein Schreib-Werkzeug ohne Stufe ist ein Problem, an dem coverage.test.ts rot wird.
# Harnesses (*.test_harness) liefern approval_tier ueber den Test-Webhook -> ausgenommen.
# Aufruf: .\scripts\approval_lint.ps1
# Exit-Code = Anzahl Fehler. Kein LLM, kein Netz, kein Substrat.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$u8 = New-Object System.Text.UTF8Encoding($false)
$GATE = 'agent.tool_human_approval'
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

# --- Matrix laden + Selbstkonsistenz (c) ---
. (Join-Path $RepoRoot 'scripts\build\lib\approval_matrix.ps1')
$am = Get-ApprovalMatrix $RepoRoot
foreach ($e in $am.Errors) { Fail "matrix: $e" }
$matrix = @{}; foreach ($k in $am.Entries.Keys) { $matrix[$k] = $am.Entries[$k].Tier }

# --- gebaute JSONs scannen (a): jedes Paket unter packages/*/workflows
$wfDirs = @()
foreach ($p in (Get-ChildItem -Path (Join-Path $RepoRoot 'packages') -Directory -ErrorAction SilentlyContinue)) {
    $w = Join-Path $p.FullName 'workflows'; if (Test-Path $w) { $wfDirs += $w }
}
$seen  = @{}
foreach ($file in (Get-ChildItem $wfDirs -Filter '*.json')) {
    $wf = [System.IO.File]::ReadAllText($file.FullName, $u8) | ConvertFrom-Json
    $name = [string]$wf.name
    if ($name -like '*.test_harness') { continue }
    foreach ($n in $wf.nodes) {
        if ($n.type -ne 'n8n-nodes-base.executeWorkflow') { continue }
        if ([string]$n.parameters.workflowId.cachedResultName -ne $GATE) { continue }
        $val = $n.parameters.workflowInputs.value
        $tier = if ($val.PSObject.Properties.Name -contains 'approval_tier') { [string]$val.approval_tier } else { $null }
        if (-not $tier) { Fail "${name} / Node '$($n.name)': Gate-Aufruf OHNE approval_tier (fail-closed)"; continue }
        if (-not $matrix.ContainsKey($name)) { Fail "${name}: Gate-Aufrufer fehlt im approval_matrix-Block seines Paket-Manifests"; continue }
        if ($tier -ne $matrix[$name]) { Fail "${name}: approval_tier='$tier' != Matrix '$($matrix[$name])'" }
        $filePkg = if (($file.FullName -replace '\\', '/') -match '/packages/([^/]+)/workflows/') { $Matches[1] } else { '' }
        if ($filePkg -ne $am.Entries[$name].Package) { Fail "${name}: im Manifest von '$($am.Entries[$name].Package)' getiert, die gebaute Datei liegt aber in packages/$filePkg/workflows (Besitz)" }
        $seen[$name] = $true
    }
    # (e) Stufe self: der Workflow darf nur ueber die selbst-beschraenkende fn schreiben ($ApprovalSelfFn, per_user fest)
    #     und keinen scope-Eingang haben, sonst waere self ein Owner-Bypass fuer Haushalts-Kontexte.
    if ($matrix.ContainsKey($name) -and $matrix[$name] -eq 'self') {
        # Genau ein Postgres-Node, und der ruft $ApprovalSelfFn (kein zweiter Write daneben); ausser dem Gate kein
        # executeWorkflow (sonst liefe ein anderes Werkzeug hinter einer reinen Selbst-Bestaetigung).
        # Einzige Ausnahme: der reine Lese-Knoten "Resolve dates" (core.fn_resolve_fact_dates ist eine Funktion ohne
        # Tabellenzugriff; Karte = Speicher bei relativen Daten), exakt diese Query-Form, sonst zaehlt er mit.
        $queries = @($wf.nodes | Where-Object { $_.type -like 'n8n-nodes-base.postgres*' } | ForEach-Object { [string]$_.parameters.query } |
                     Where-Object { $_ -notmatch "^=SELECT core\.fn_resolve_fact_dates\(\(\`$1::jsonb\)->'facts'\)::text AS facts_resolved;$" })
        if ($queries.Count -ne 1 -or $queries[0] -notmatch [regex]::Escape($ApprovalSelfFn)) { Fail "${name}: Stufe self braucht GENAU einen Postgres-Node, der $ApprovalSelfFn ruft (gefunden: $($queries.Count))" }
        foreach ($q in $queries) { if ($q -match 'fn_set_context_facts') { Fail "${name}: Stufe self ruft agent.fn_set_context_facts direkt (nur $ApprovalSelfFn erlaubt)" } }
        $otherCalls = @($wf.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.executeWorkflow' -and [string]$_.parameters.workflowId.cachedResultName -ne $GATE })
        if ($otherCalls.Count -gt 0) { Fail "${name}: Stufe self darf ausser dem Gate keine Workflows aufrufen ($(($otherCalls | ForEach-Object { $_.name }) -join ', '))" }
        $start = $wf.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.executeWorkflowTrigger' } | Select-Object -First 1
        $inputs = @($start.parameters.workflowInputs.values | ForEach-Object { [string]$_.name })
        if ($inputs -contains 'scope') { Fail "${name}: Stufe self darf keinen scope-Eingang haben" }
    }
}

# --- Dienst kern: Werkzeug-Dateien (b) und Stufe self (e) ---
# Name in der Matrix: agent.<pkg>.tool_<name>; core laesst den Paket-Teil weg oder traegt einen eigenen (wie workflowNames in loader.ts).
function Get-KernMatrixTool([string]$Entry, [string]$Pkg, $Tools) {
    foreach ($t in $Tools) {
        if ($Entry -ceq "agent.$Pkg.tool_$($t.Name)" -or ($Pkg -ceq 'core' -and $Entry -cmatch "^agent(\.[a-z0-9_]+)?\.tool_$($t.Name)$")) { return $t }
    }
}
function Get-KernSelfIssue([string]$Text) {
    if ($Text -cnotmatch '\bdefineWriteTool\s*\(') { 'Stufe self braucht ein Schreib-Werkzeug (defineWriteTool)' }
    # Jede genannte fn zaehlt, auch in freiem SQL; ausgenommen dieselbe reine Lese-fn wie oben.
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
    if (-not $seen.ContainsKey($tool)) { Fail "matrix: Eintrag '$tool' entspricht KEINEM gebauten Gate-Aufrufer und keinem Werkzeug im Dienst kern (Orphan/Tippfehler)" }
}

if ($fails -eq 0) { Write-Host "approval_lint: OK ($($matrix.Count) Gate-Aufrufer, alle approval_tier konsistent)" -ForegroundColor Green }
else { Write-Host "approval_lint: $fails Fehler" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
