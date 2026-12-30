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

# Get-KernToolName -> die Werkzeug-Namen, die umgezogene Pakete ihren Agenten geben. Zwilling von nameOf in provisioning/kern/src/agent.ts.
function Get-KernToolName {
    param([Parameter(Mandatory)][string]$RepoRoot)
    . (Join-Path $PSScriptRoot 'config_reads.ps1')   # Get-KernSources
    $sources = Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory | ForEach-Object { Get-KernSources $_.FullName 'agents' }
    foreach ($b in $sources | ForEach-Object { [regex]::Matches($_.Text, "\b(?:use: '[a-z0-9_]+:(?<t>[a-z0-9_]+)'|agent: '(?<a>[a-z0-9_]+)')(?:,\s*as: '(?<as>[^']+)')?") }) {
        if ($b.Groups['as'].Success) { $b.Groups['as'].Value } elseif ($b.Groups['a'].Success) { "Call_agent_$($b.Groups['a'].Value)" } else { "tool_$($b.Groups['t'].Value)" }
    }
}
