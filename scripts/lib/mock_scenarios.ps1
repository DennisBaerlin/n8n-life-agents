#Requires -Version 7.6
# mock_scenarios.ps1 -- liest die Szenarien der KI-Attrappe (Haupt-Datei samt Teil-Dateien). Eigene Datei neben build/lib/agent_cases.ps1:
# die laden auch Haken, die keine Szenarien lesen. Per Dot-Sourcing laden (mock_lint.ps1); Selbsttest dev/suite_cases_test.ps1.

# Get-MockScenarioFile -> die Szenario-Dateien der KI-Attrappe: tests/mock_llm/scenarios.json zuerst, dann scenarios_<teil>.json nach
# Namen (ordinal), je @{ Path; Rel; Scenarios }. Zwilling von scenarioFiles in tests/mock_llm/server.js.
function Get-MockScenarioFile {
    param([Parameter(Mandatory)][string]$RepoRoot)
    $u8 = New-Object System.Text.UTF8Encoding($false)
    $dir = Join-Path $RepoRoot.TrimEnd('\', '/') 'tests' 'mock_llm'
    [string[]]$names = @(Get-ChildItem (Join-Path $dir 'scenarios_*.json') -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
    [Array]::Sort($names, [StringComparer]::Ordinal)
    foreach ($n in (@('scenarios.json') + $names)) {
        $p = Join-Path $dir $n
        [pscustomobject]@{ Path = $p; Rel = (@('tests', 'mock_llm', $n) -join '/'); Scenarios = @([System.IO.File]::ReadAllText($p, $u8) | ConvertFrom-Json) }
    }
}

# Szenarien haben keine id, eindeutig ist ihr match (gross/klein egal, wie die Attrappe vergleicht). Rueckgabe: je Dublette ein Text.
function Get-MockScenarioDuplicate {
    param([Parameter(Mandatory)][object[]]$Files)
    $seen = @{}
    foreach ($f in $Files) {
        foreach ($s in $f.Scenarios) {
            $k = "$($s.match)".ToLowerInvariant()
            if (-not $k) { continue }
            if ($seen.ContainsKey($k)) { "match '$($s.match)' doppelt: $($seen[$k]) und $($f.Rel)" } else { $seen[$k] = $f.Rel }
        }
    }
}

# Get-KernCaseAgent -> die Agenten umgezogener Pakete (Runtime 'kern' in $Route = Get-TestRouteAgent), die diese Faelle treffen; leer = keiner.
# Drei Spuren: der Fall nennt den Agenten, er erwartet den Einrichtungs-Knopf seines Pakets, oder ein Szenario, dessen match im Fall
# steht, ruft ihn oder gibt an ihn ab. Lieber ein Treffer zu viel: Ein fehlender wartete 30 s auf den Dienst und bekaeme den festen Satz.
function Get-KernCaseAgent {
    param([Parameter(Mandatory)][string]$RepoRoot, [object[]]$Case = @(), [object[]]$Route = @())
    $moved = @($Route | Where-Object { $_.Runtime -ceq 'kern' })
    if (-not $moved.Count -or -not $Case.Count) { return }
    if ($script:KernScenarioRoot -cne $RepoRoot) {
        $script:KernScenarios = @(Get-MockScenarioFile $RepoRoot | ForEach-Object { $_.Scenarios } | Where-Object { $_.match } | ForEach-Object {
            @{ Match = (ConvertTo-Json ([string]$_.match)).Trim('"'); Text = ($_ | Select-Object * -ExcludeProperty '_*' | ConvertTo-Json -Depth 20 -Compress) } })
        $script:KernScenarioRoot = $RepoRoot
    }
    # name und notes beschreiben nur, forbid_node und expected_not_node nennen, was nicht laeuft.
    $text = @($Case | ForEach-Object { $_ | Select-Object * -ExcludeProperty name, notes, forbid_node, expected_not_node, '_*' | ConvertTo-Json -Depth 20 -Compress }) -join "`n"
    $said = @($text) + @($script:KernScenarios | Where-Object { $text.Contains($_.Match, [StringComparison]::OrdinalIgnoreCase) } | ForEach-Object { $_.Text }) -join "`n"
    foreach ($m in $moved) {
        if ($said -cmatch "(?:agent[._]|agent\W+|HANDOVER:\W*|`")$($m.Name)_?(?![a-z0-9_])|Run onboarding $($m.Package)`"") { $m.Name }
    }
}

# Get-KernToolName -> die Werkzeug-Namen, die umgezogene Pakete ihren Agenten geben. Zwilling von nameOf in provisioning/kern/src/agent.ts.
function Get-KernToolName {
    param([Parameter(Mandatory)][string]$RepoRoot)
    . (Join-Path $PSScriptRoot 'config_reads.ps1')   # Get-KernSources
    $sources = Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory | ForEach-Object { Get-KernSources $_.FullName 'agents' }
    foreach ($b in $sources | ForEach-Object { [regex]::Matches($_.Text, "\b(?:use: '[a-z0-9_]+:(?<t>[a-z0-9_]+)'|agent: '(?<a>[a-z0-9_]+)')(?:,\s*as: '(?<as>[^']+)')?") }) {
        if ($b.Groups['as'].Success) { $b.Groups['as'].Value } elseif ($b.Groups['a'].Success) { "Call_agent_$($b.Groups['a'].Value)" } else { "tool_$($b.Groups['t'].Value)" }
    }
}
