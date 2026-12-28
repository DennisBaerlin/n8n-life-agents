#Requires -Version 7.6
# gen_config_catalog.ps1 -- Generator der Einstellungs-Uebersicht docs/config_catalog.md (nur Entwicklung, Nutzer sehen sie nicht).
# Je Paket und Kategorie eine Tabelle: Key, Standard, Typ samt Grenzen, managed_by (nur wenn nicht owner), Kurztext (summary, der
# deutsche Einzeiler von `lifeagents config list`) und Leser. Quelle: packages/*/manifest.json (.config); die Leser kommen aus
# demselben Scanner wie config_fallback_lint (scripts/lib/config_reads.ps1). In n8n ist schedule ein Bau-Platzhalter (config_test 3) und
# model ein Modell-Knoten (config_test 4b); ein Paket im Dienst kern nennt auch dafuer seine .ts-Dateien. description (englisch, lang)
# steht nur im Manifest.
# Deterministisch (ordinal sortiert, LF, kein Zeitstempel):
#   .\scripts\gen_config_catalog.ps1            # Uebersicht (neu) schreiben
#   .\scripts\gen_config_catalog.ps1 -Verify    # kein Write; Exit 1 wenn getrackt != frisch erzeugt (Haken config-catalog)
#   -Root <Baum> nur fuer den Test (scripts/dev/gen_config_catalog_test.ps1).
# Exit-Code: 0 = ok/geschrieben, 1 = Drift (-Verify). Kein LLM, kein Netz, kein Docker.
param([switch]$Verify, [string]$Root)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot 'lib\config_reads.ps1')
. (Join-Path $PSScriptRoot 'lib\ordinal.ps1')
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$Root = (Resolve-Path $Root).Path.TrimEnd('\', '/')
$u8 = New-Object System.Text.UTF8Encoding($false)
$outPath = Join-Path $Root 'docs\config_catalog.md'

$manifest = Get-ConfigManifest $Root
$reads = (Get-ConfigReads $Root $manifest).reads

# "kategorie.key" -> Leser (Datei bzw. "<workflow> / <knoten>"), zusammengesetzte Keys ueber Praefix/Suffix aufgeloest.
$readers = @{}
function Add-Reader([string]$Id, [string]$Where) {
    if (-not $script:readers.ContainsKey($Id)) { $script:readers[$Id] = New-Object System.Collections.Generic.HashSet[string] }
    [void]$script:readers[$Id].Add($Where)
}
foreach ($r in $reads) {
    if ($r.ContainsKey('prefix')) {
        $rx = '^' + [regex]::Escape("$($r.cat).$($r.prefix)") + '(.+)' + [regex]::Escape($r.suffix) + '$'
        foreach ($mk in $manifest.Keys) { if ($mk -match $rx) { Add-Reader $mk $r.where } }
        continue
    }
    if ($null -ne $r.key) { Add-Reader "$($r.cat).$($r.key)" $r.where }
}

function Format-Cell([string]$s) { return $s.Replace('|', '\|').Replace("`r", ' ').Replace("`n", ' ') }
# Fliesstext-Zelle: * waere Markdown-Hervorhebung (Cron-Beispiele im Kurztext), eine nackte Adresse ein Lint-Fund (MD034).
function Format-Text([string]$s) { return ((Format-Cell $s).Replace('*', '\*') -replace '(?<![<(])(https?://[^\s)]+)', '<$1>') }
function Format-Type($def) {
    $t = if ($def.type) { [string]$def.type } else { 'text' }
    $min = $def.minimum; $max = $def.maximum
    if ($null -ne $min -and $null -ne $max) { return "$t $min..$max" }
    if ($null -ne $min) { return "$t >= $min" }
    if ($null -ne $max) { return "$t <= $max" }
    return $t
}

$nl = "`n"
$sb = New-Object System.Text.StringBuilder
[void]$sb.Append('# Einstellungs-Übersicht' + $nl + $nl)
[void]$sb.Append('GENERIERT von `scripts/gen_config_catalog.ps1` aus `packages/*/manifest.json` (`.config`) und den Lese-Stellen ' +
    '(`scripts/lib/config_reads.ps1`), nie hand-editieren. Wert ändern: `lifeagents config set <kategorie> <key> <wert>`. ' +
    'Der Standard steht nur im Manifest; Leser nehmen `core.fn_config_require` (fehlt die Zeile: Fehler statt Ersatzwert, ' +
    'Wächter `config_fallback_lint`).' + $nl)
$byPkg = @{}
foreach ($mk in $manifest.Keys) { $p = $manifest[$mk].pkg; if (-not $byPkg.ContainsKey($p)) { $byPkg[$p] = @() }; $byPkg[$p] += $mk }
foreach ($pkg in (Sort-Ordinal @($byPkg.Keys))) {
    [void]$sb.Append($nl + "## $pkg" + $nl)
    $inKern = @(Get-KernSources (Join-Path $Root "packages\$pkg")).Count -gt 0
    $cats = Sort-Ordinal @($byPkg[$pkg] | ForEach-Object { $manifest[$_].cat } | Select-Object -Unique)
    foreach ($cat in $cats) {
        [void]$sb.Append($nl + "### $pkg / $cat" + $nl + $nl + '| Key | Standard | Typ | Bedeutung | Leser |' + $nl + '|---|---|---|---|---|' + $nl)
        $keys = Sort-Ordinal @($byPkg[$pkg] | Where-Object { $manifest[$_].cat -eq $cat } | ForEach-Object { $manifest[$_].key })
        foreach ($key in $keys) {
            $e = $manifest["$cat.$key"]
            $type = Format-Type $e.def
            if ($e.def.managed_by -and [string]$e.def.managed_by -ne 'owner') { $type += " (verwaltet: $($e.def.managed_by))" }
            $who = if ($cat -eq 'schedule' -and -not $inKern) { 'Bau-Platzhalter im Cron-Workflow' }
                   elseif ($cat -eq 'model' -and -not $inKern) { 'Modell-Knoten (config_test 4b)' }
                   elseif ($readers.ContainsKey("$cat.$key")) { (Sort-Ordinal @($readers["$cat.$key"])) -join '<br>' }
                   else { '-' }
            $val = if ($e.value -eq '') { '(leer)' } else { '`' + (Format-Cell $e.value) + '`' }
            [void]$sb.Append("| ``$key`` | $val | $(Format-Cell $type) | $(Format-Text ([string]$e.def.summary)) | $(Format-Cell $who) |" + $nl)
        }
    }
}
$text = $sb.ToString()

if ($Verify) {
    $cur = if (Test-Path $outPath) { [System.IO.File]::ReadAllText($outPath, $u8).Replace("`r`n", "`n") } else { '' }
    if ($cur -ne $text) { Write-Host 'docs/config_catalog.md ist veraltet -> .\scripts\gen_config_catalog.ps1' -ForegroundColor Red; exit 1 }
    Write-Host "docs/config_catalog.md aktuell ($($manifest.Count) Einstellungen)." -ForegroundColor Green
    exit 0
}
[System.IO.File]::WriteAllText($outPath, $text, $u8)
Write-Host "docs/config_catalog.md generiert ($($manifest.Count) Einstellungen)."
exit 0
