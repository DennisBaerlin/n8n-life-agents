#Requires -Version 7.6
# lint_allowlist.ps1 -- Ausnahmelisten der Lints stehen in scripts/build/<lint>_allowlist.json, nie inline im Skript
# (Waechter: scripts/inline_allowlist_lint.ps1). Dort zaehlt scripts/ratchet_guard.ps1 jeden neuen Eintrag als Anhebung, die
# ein Owner-Vermerk decken muss; im Skript-Code saehe er keine Sperre.
# Form je Liste: [{ "name": <Eintrag>, ["value": <Wert>,] "reason": <Grund> }]. Fehlt Datei oder Liste, bricht der Lint laut ab.
# Dot-sourcen; der Pfad haengt am Ort dieser Datei, nicht am geprueften Baum (Lints mit -Root pruefen fremde Baeume mit
# denselben Ausnahmen).

$script:LintAllowlistDir = Join-Path $PSScriptRoot '..\build'

function Read-LintAllowlist([string]$Lint, [string]$List) {
    $path = Join-Path $script:LintAllowlistDir "${Lint}_allowlist.json"
    if (-not (Test-Path -LiteralPath $path)) { throw "Ausnahmeliste fehlt: scripts/build/${Lint}_allowlist.json" }
    $json = [System.IO.File]::ReadAllText($path, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json
    $p = $json.PSObject.Properties[$List]
    if (-not $p) { throw "Liste '$List' fehlt in scripts/build/${Lint}_allowlist.json" }
    return , @($p.Value | Where-Object { $null -ne $_ })
}

# Nur die Namen, in der Reihenfolge der Datei.
function Get-LintAllowNames([string]$Lint, [string]$List) {
    # foreach statt Pipeline: Read-LintAllowlist gibt die Liste als ein Objekt zurueck, die Pipeline saehe nur dieses eine.
    $names = @()
    foreach ($e in (Read-LintAllowlist $Lint $List)) { $names += [string]$e.name }
    return , $names
}

# Name -> Feld (Standard: der Grund). Ein Listen-Wert bleibt eine Liste, auch leer oder mit einem Element.
function Get-LintAllowMap([string]$Lint, [string]$List, [string]$ValueField = 'reason') {
    $h = @{}
    foreach ($e in (Read-LintAllowlist $Lint $List)) {
        $v = $e.PSObject.Properties[$ValueField]
        if ($v -and $v.Value -is [array]) { $h[[string]$e.name] = @($v.Value) }
        elseif ($v) { $h[[string]$e.name] = $v.Value }
        else { $h[[string]$e.name] = $null }
    }
    return $h
}
