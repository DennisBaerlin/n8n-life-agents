#Requires -Version 7.6
# exec_shape.ps1 -- Form eines n8n-Laufs ohne Inhalt: je Knoten Name, Zahl der Laeufe, Status des letzten Laufs und je Feld von
# data.main[0][0].json den Typ mit Laenge oder Anzahl (Zahl und Wahrheitswert als Wert, nie ein Text), dazu die gelaufenen
# Route-Knoten und das Symptom eines Laufs ohne Weiterleitung. Mit -Usage die main_route-Zeilen der Gateway-Mitschrift im
# Zeitfenster des Laufs (stop, tool_uses, texts, output_tokens, tool_miss) und die Klasse. Kern: scripts/dev/lib/run_outcome_checks.ps1.
# Aufruf:
#   .\scripts\dev\exec_shape.ps1 -ExecutionId <id>                 # eigener Test-Verbund ($env:N8NTEST_CONTAINER), API mit includeData
#   .\scripts\dev\exec_shape.ps1 -ExecutionDataFile <datei> [-Usage <datei>]
#     <datei> = Inhalt der Spalte execution_data.data, z. B. live_read.ps1 -SqlFile mit
#     SELECT data FROM execution_data WHERE "executionId" = <id>;  per Umleitung in eine Datei;
#     -Usage = rohe Ausgabe von live_read.ps1 -Usage (Antwort von /__usage); fehlen einer Zeile die neuen Felder: "missing", Klasse open.
# Ausgabe: Zeilen "node <name> | runs=<n> | status=<s>", "  <feld>=<form>", "route=...", "symptom=...", [main_route ..., class=...].
# Fehler nur als eine Zeile "error=<code>" (not_found, parse_error, no_rundata, fetch_error = API nicht
#   erreichbar, usage = weder oder beide von -ExecutionId und -ExecutionDataFile), nie ein Stueck der Eingabe.
# Exit-Code: 0 = gelesen, 1 = Fehler. Test: scripts/dev/exec_shape_test.ps1.
param(
    [string]$ExecutionId,
    [string]$ExecutionDataFile,
    [string]$Usage
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$u8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot 'lib\run_outcome_checks.ps1')
$codes = @('not_found', 'parse_error', 'no_rundata', 'fetch_error', 'usage')

try {
    if ([bool]$ExecutionId -eq [bool]$ExecutionDataFile) { throw 'usage' }
    if ($ExecutionId) {
        . (Join-Path $PSScriptRoot 'test_n8n_state.ps1')
        $conn = Get-TestN8nConnection
        $shape = Get-ExecShapeById $ExecutionId $conn.Url $conn.ApiKey
    } else {
        if (-not (Test-Path -LiteralPath $ExecutionDataFile)) { throw 'not_found' }
        $text = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $ExecutionDataFile).Path, $u8)
        if (-not $text.Trim()) { throw 'not_found' }
        $flat = ConvertFrom-ShapeJson $text
        if ($flat -isnot [System.Collections.IList] -or $flat.Count -eq 0) { throw 'parse_error' }
        $shape = Get-ExecShape $flat[0] $flat
    }
    $lines = Format-ExecShape $shape
    if ($Usage) {
        $u = ConvertFrom-ShapeJson ([System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $Usage).Path, $u8))
        $rows = @(foreach ($r in @(Get-UsageRowField $u 'rows')) {
                if ((Get-UsageRowField $r 'wf') -cne 'agent.orchestrator.main_route' -or $null -eq $shape.start_ms) { continue }
                $t = [DateTimeOffset]::MinValue
                if (-not [DateTimeOffset]::TryParse([string](Get-UsageRowField $r 't'), [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$t)) { continue }
                $ms = $t.ToUnixTimeMilliseconds()
                # Die usage-Zeile entsteht am Ende der Anfrage, innerhalb des Agent-Laufs; Spielraum fuer Uhr und Rundung.
                if ($ms -ge $shape.start_ms - 1000 -and $ms -le $shape.end_ms + 2000) { $r }
            })
        $lines += @($rows | ForEach-Object { Format-UsageShapeRow $_ })
        $lines += "class=$(Get-RouterFailClass $rows -Symptom (Get-RouterFailSymptom $shape))"
    }
    $lines
    exit 0
} catch {
    $c = "$($_.Exception.Message)"
    Write-Output "error=$(if ($c -in $codes) { $c } else { 'parse_error' })"
    exit 1
}
