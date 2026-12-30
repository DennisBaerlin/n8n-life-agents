#Requires -Version 7.6
# config_fallback_lint.ps1 -- Einstellungen haben genau einen Standard: den im Manifest (hartes Gate). Ein Code-Standard an der
# Lese-Stelle (Rueckfall) rechnete still weiter, wenn die Zeile in core.config fehlt; Pflicht-Leser nehmen core.fn_config_require
# (fehlend -> laut). Scanner und Lese-Formen: scripts/lib/config_reads.ps1.
# Regeln:
#   R1 kein Rueckfall: jede Lese-Stelle mit erkanntem Rueckfall ist rot (auch gleich dem Manifest). Eingebaut erlaubt: cron_enable
#      mit Rueckfall 'false' (fail-closed, Kopf von R__fn_config_get.sql).
#   R2 Pflicht-Getter: fn_config_get bzw. SELECT value FROM core.config ohne Rueckfall braucht einen Eintrag; fn_config_require und
#      Ausdruecke .json.<kategorie>.<key> ohne Rueckfall nicht.
#   R3 Key existiert: Key ohne Manifest-Zeile oder aus fremdem Paket ist rot (nicht per Allowlist zu halten).
#   R4 rueckwaerts: jeder Manifest-Key hat mindestens einen Leser (SQL, Workflow, Dienst kern, Shell, Prompt-Token). Ausgenommen: Kategorien schedule
#      (Bau-Platzhalter, config_test 3) und model (config_test 4b).
# Allowlist scripts/build/config_fallback_allowlist.json je (where, read, fallback) mit count und reason:
#   none:<warum>        Lese-Stelle ohne Rueckfall (fallback '-'), z. B. dynamischer Key, eigene NULL-Logik
#   failclosed:<warum>  Rueckfall 'false' oder keiner: fehlend = aus (Notschalter)
#   optional:<warum>    Merkmal, das nur ein Paket deklariert; fehlende Zeile = Merkmal aus
#   unread:<warum>      Manifest-Key ohne Leser (where = packages/<pkg>/manifest.json, fallback '-')
#   debt:<warum>        Bestands-Rueckfall, der noch nicht umgebaut werden darf, mit Ausloeser; die Liste schrumpft nur
# Rot dort: reason passt nicht, doppelter Eintrag, count weicht ab, Eintrag ohne Fund. Selbst- und Scope-Asserts (Erkennung defekt,
# nichts gelesen) sind ebenfalls Fehler.
# Aufruf: .\scripts\config_fallback_lint.ps1 [-Verbose] [-Baseline] [-Root <Baum>]   (-Root nur fuer den Test)
#   -Baseline druckt fehlende Eintraege als JSON-Zeilen mit reason 'TODO' (Exit 0), -Verbose listet jede Lese-Stelle.
# Test: scripts/dev/config_fallback_lint_test.ps1. Exit-Code = Anzahl Fehler. Kein LLM, kein Netz, kein Docker.
param([string]$Root, [switch]$Baseline, [switch]$Verbose)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib\config_reads.ps1')
. (Join-Path $PSScriptRoot 'lib\ordinal.ps1')
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$Root = (Resolve-Path $Root).Path.TrimEnd('\', '/')
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

foreach ($e in (Test-ConfigReadScanner)) { Fail $e }
if ($fails -gt 0) { Write-Host "config_fallback_lint: $fails Fehler (Selbst-Asserts)" -ForegroundColor Red; exit ([Math]::Min($fails, 255)) }

$manifest = Get-ConfigManifest $Root
if ($manifest.Count -eq 0) { Fail 'keine Manifest-Config gelesen -- Scan tot (Pfad?)' }
$scan = Get-ConfigReads $Root $manifest
$reads = $scan.reads
if ($scan.sqlCount -eq 0 -or $scan.wfCount + $scan.kernCount -eq 0) { Fail "Scope-Selbst-Assert: $($scan.sqlCount) SQL-Dateien, $($scan.wfCount) Workflows, $($scan.kernCount) Dienst-Quellen -- Scan tot (Pfad?)" }

# --- Abgleich ----------------------------------------------------------------------------------------------------------
$findings = @{}   # "where|read|fallback" -> @{count; text; where; read; fallback}
function Add-Finding($Where, [string]$Read, [string]$Fallback, [string]$Why) {
    $k = "$Where|$Read|$Fallback"
    if ($script:findings.ContainsKey($k)) { $script:findings[$k].count++ }
    else { $script:findings[$k] = @{ count = 1; text = "${Where}: $Read $Why"; where = $Where; read = $Read; fallback = $Fallback } }
}
$fixMsg = 'Standard steht im Manifest -> core.fn_config_require ohne Rueckfall'
$readKeys = @{}
foreach ($r in $reads) {
    if ($r.ContainsKey('prefix')) {
        $rx = '^' + [regex]::Escape("$($r.cat).$($r.prefix)") + '(.+)' + [regex]::Escape($r.suffix) + '$'
        foreach ($mk in $manifest.Keys) {
            $mm = [regex]::Match($mk, $rx)
            if (-not $mm.Success -or $r.except -contains $mm.Groups[1].Value) { continue }
            $readKeys[$mk] = $true
            Add-Finding $r.where $r.label $r.fallback "ELSE-Rueckfall '$($r.fallback)' ($mk) -- $fixMsg"
        }
        continue
    }
    if ($r.cat -eq 'model') { continue }   # Modell-Zeilen laedt ein Knoten ohne Rueckfall; config_test (4b) prueft sie
    if ($null -eq $r.key) {
        if ($r.kind -eq 'sql' -and -not $r.required) { Add-Finding $r.where $r.label '-' 'dynamischer Schluessel ohne erkannten Rueckfall' }
        continue
    }
    $id = "$($r.cat).$($r.key)"
    $entry = $manifest[$id]
    if ($null -eq $entry) { Fail "$($r.where): $($r.label) steht in keinem Manifest (.config)"; continue }
    if ($null -ne $r.pkg -and $r.pkg -ne $entry.pkg) { Fail "$($r.where): $($r.label) liest Paket '$($r.pkg)', die Zeile gehoert '$($entry.pkg)'"; continue }
    $readKeys[$id] = $true
    if ($r.kind -in @('shell', 'token')) { continue }
    if ($null -eq $r.fallback) {
        if ($r.required -or $r.kind -eq 'js') { continue }
        Add-Finding $r.where $r.label '-' 'fn_config_get ohne Rueckfall -- Pflichtwert: core.fn_config_require; sonst begruendet (none:/failclosed:/optional:)'
        continue
    }
    if ($r.cat -eq 'cron_enable' -and $r.fallback -eq 'false') { continue }
    Add-Finding $r.where $r.label $r.fallback "Rueckfall '$($r.fallback)' -- $fixMsg"
}
foreach ($mk in $manifest.Keys) {
    $e = $manifest[$mk]
    if ($e.cat -in @('schedule', 'model') -or $readKeys.ContainsKey($mk)) { continue }
    Add-Finding "packages/$($e.pkg)/manifest.json" $mk '-' 'hat keinen Leser -- Key entfernen oder begruendet (unread:)'
}

$alPath = Join-Path $Root 'scripts\build\config_fallback_allowlist.json'
$allow = @{}
if (Test-Path $alPath) {
    foreach ($e in ([System.IO.File]::ReadAllText($alPath, $u8) | ConvertFrom-Json).allow) {
        $k = "$($e.where)|$($e.read)|$($e.fallback)"
        $fb = [string]$e.fallback; $isManifest = [string]$e.where -match '^packages/[^/]+/manifest\.json$'
        $want = if ($isManifest) { '^unread:\s*\S' }
                elseif ($fb -eq '-') { '^(none|failclosed|optional):\s*\S' }
                elseif ($fb -eq 'false') { '^(failclosed|optional|debt):\s*\S' }
                else { '^(optional|debt):\s*\S' }
        if ([string]$e.reason -notmatch $want) { Fail "allowlist: '$k' braucht reason passend zu where/fallback ($want), ist '$($e.reason)'" }
        if ($allow.ContainsKey($k)) { Fail "allowlist: doppelter Eintrag '$k'"; continue }
        $allow[$k] = [int]$e.count
    }
}

if ($Baseline) {
    foreach ($k in (Sort-Ordinal @($findings.Keys))) {
        if ($allow.ContainsKey($k)) { continue }
        $x = $findings[$k]
        $j = [ordered]@{ where = $x.where; read = $x.read; fallback = $x.fallback; count = $x.count; reason = 'TODO' } | ConvertTo-Json -Compress
        Write-Output "    $j,"
    }
    exit 0
}

foreach ($k in (Sort-Ordinal @($findings.Keys))) {
    if (-not $allow.ContainsKey($k)) { Fail "$($findings[$k].text)" }
    elseif ($allow[$k] -ne $findings[$k].count) { Fail "$($findings[$k].text): $($findings[$k].count)x gefunden, allowlist sagt $($allow[$k]) -- count anpassen" }
}
foreach ($k in (Sort-Ordinal @($allow.Keys))) { if (-not $findings.ContainsKey($k)) { Fail "allowlist-ORPHAN '$k' -- nicht (mehr) vorhanden, Eintrag entfernen" } }
if ($Verbose) { foreach ($r in $reads) { Write-Host "  $($r.where): $($r.label) = $(if ($null -ne $r.fallback) { $r.fallback } else { '-' })$(if ($r.required) { ' (Pflicht)' })" -ForegroundColor DarkGray } }
if ($fails -eq 0) { Write-Host "config_fallback_lint: OK ($($reads.Count) Lese-Stellen aus $($scan.sqlCount) SQL-Dateien + $($scan.wfCount) Workflows + $($scan.kernCount) Dienst-Quellen, $($manifest.Count) Manifest-Keys, $($allow.Count) begruendete Ausnahmen)" -ForegroundColor Green }
else { Write-Host "config_fallback_lint: $fails Fehler" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
