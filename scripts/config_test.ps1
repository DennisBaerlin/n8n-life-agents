#Requires -Version 7.6
# Config-Smoke. Kein LLM, kein DB-Write -- prueft die paket-besessenen Config-Bloecke
# (packages/*/manifest.json .config) deterministisch, bevor ein kaputter Standardwert ausgeliefert wird.
#   (1) Selbsttest: der Cron-Pruefer hier und core.fn_config_cron_valid (DB) pruefen DIESELBE Fallliste
#       tests/util/util_cron_cases.sql (JSON zwischen den $cases$-Markern) -> beide koennen nicht auseinanderlaufen.
#   (2) Je Eintrag: type ∈ string|integer|number|boolean|cron, minimum/maximum nur bei integer/number (Zahlen,
#       minimum <= maximum), managed_by ∈ owner|system|instance, und der Standardwert passt zu Typ + Grenzen (dieselben Regeln
#       wie core.fn_config_value_valid). Kategorie-Pflicht: schedule -> cron, cron_enable -> boolean.
#       Werte, die der Installer je Installation setzt (telegram.bot_username), tragen managed_by instance.
#   (3) Zeitplaene: jeder scheduleKey in packages/<pkg>/kern/**/*.ts hat seine Zeile .config.schedule.<key> im Manifest DESSELBEN
#       Pakets, und jede schedule-Zeile hat ihren Zeitplan.
#   (4) Modelle wirken zur Laufzeit: configKey und modelId(<db>, '<pkg>', '<key>') sind die Leser, jeder mit Manifest-Zeile, und jede
#       Manifest-Modell-Zeile hat einen (jede Zeile in config list wirkt); ein model.<key> steht nur in einem Paket (core.config
#       UNIQUE(category,key)). Kein Modell-Name und kein api.anthropic.com in einer Quelle (die Adresse nur im Modell-Zugang des
#       Rahmens, config.ts und model.ts).
#   (5) Modell-Register packages/core/seed/ai_models.json (Quelle von agent.ai_models): mode chat|embedding, chat <=>
#       selector_index, Chat nur Anthropic, Chat-Nummern lueckenlos 1..n, und jeder Manifest-model.*-Standard ist dort
#       ein Chat-Modell. mode/Nummer spiegeln die DB (ai_models_mode_*_check, core.fn_model_value_eligible — die
#       sieht die JSON erst beim Seed); "Chat nur Anthropic" haelt nur diese Pruefung (der Dienst ruft nur Claude).
#
# Usage:  .\scripts\config_test.ps1 [-Verbose]
# Exit-Code = Anzahl fehlgeschlagener Checks. Laufende Modell-Werte (category='model') prueft die DB
# (Fremdschluessel core:V024, trg_config_check_model_value, test_config_model_selector.sql).
param([switch]$Verbose)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot  = git -C $PSScriptRoot rev-parse --show-toplevel
. (Join-Path $PSScriptRoot 'lib\config_reads.ps1')

$script:failed = 0
function Fail([string]$Msg) { Write-Host "  [FAIL] $Msg" -ForegroundColor Red; $script:failed++ }
function Pass([string]$Msg) { if ($Verbose) { Write-Host "  [PASS] $Msg" -ForegroundColor Green } }

# Erlaubt: *, n, a-b, a-b/s, */s, n/s, Listen mit ','.
function Test-CronField([string]$Field, [int]$Min, [int]$Max) {
    if ($Field -eq '') { return $false }
    foreach ($part in ($Field -split ',')) {
        $p = $part
        if ($p -cmatch '^(.+)/([0-9]{1,2})\z') { $p = $Matches[1]; if ([int]$Matches[2] -lt 1) { return $false } }
        if ($p -eq '*') { continue }
        if ($p -cmatch '^([0-9]{1,2})-([0-9]{1,2})\z') {
            $a = [int]$Matches[1]; $b = [int]$Matches[2]
            if ($a -lt $Min -or $b -gt $Max -or $a -gt $b) { return $false }
            continue
        }
        if ($p -cmatch '^[0-9]{1,2}\z') {
            $n = [int]$p
            if ($n -lt $Min -or $n -gt $Max) { return $false }
            continue
        }
        return $false   # unbekanntes Token (Name, leeres Listen-Element, Vorzeichen …)
    }
    return $true
}

# 5 Felder oder 6 mit fester Sekunde vorn (n8n-Form). Spiegel von
# core.fn_config_cron_valid (packages/core/db/core.config_init.sql).
function Test-CronExpression([string]$Expr) {
    if ($null -eq $Expr) { return $false }
    $fields = @(($Expr.Trim(" `t")) -split '[ \t]+')
    if ($fields.Count -eq 6) {
        if ($fields[0] -cnotmatch '^[0-9]{1,2}\z' -or [int]$fields[0] -gt 59) { return $false }
        $fields = $fields[1..5]
    }
    if ($fields.Count -ne 5) { return $false }
    $bounds = @(@(0,59),@(0,23),@(1,31),@(1,12),@(0,7))
    for ($i = 0; $i -lt 5; $i++) {
        if (-not (Test-CronField $fields[$i] $bounds[$i][0] $bounds[$i][1])) { return $false }
    }
    return $true
}

# Spiegel von core.fn_config_value_valid.
function Test-ConfigValue([string]$Type, [string]$Value, $Min, $Max) {
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    switch -CaseSensitive ($Type) {
        'string'  { return $true }
        'boolean' { return ($Value -ceq 'true' -or $Value -ceq 'false') }
        'cron'    { return (Test-CronExpression $Value) }
        'integer' { if ($Value -cnotmatch '^-?[0-9]{1,10}\z' -or [long]$Value -lt -2147483648 -or [long]$Value -gt 2147483647) { return $false } }   # int4 wie core.fn_config_value_valid
        'number'  { if ($Value -cnotmatch '^-?[0-9]{1,15}([.][0-9]{1,15})?\z') { return $false } }
        default   { return $false }
    }
    $v = [decimal]::Parse($Value, $inv)
    if ($null -ne $Min -and $v -lt [decimal]$Min) { return $false }
    if ($null -ne $Max -and $v -gt [decimal]$Max) { return $false }
    return $true
}

Write-Host ""
Write-Host "Config-Smoke (packages/*/manifest.json .config)"
Write-Host ("-" * 60)

# ---------- (1) Selbsttest gegen die gemeinsame Fallliste ----------
$casesPath = Join-Path $RepoRoot 'tests\util\util_cron_cases.sql'
$casesSql  = [System.IO.File]::ReadAllText($casesPath, $Utf8NoBom)
$m = [regex]::Match($casesSql, 'lifeagents\.cron_cases'',\s*\$cases\$(.*?)\$cases\$', 'Singleline')
if (-not $m.Success) { Fail "Fallliste tests/util/util_cron_cases.sql: keine `$cases`$-Marker gefunden" }
else {
    $cases = @(ConvertFrom-Json -InputObject $m.Groups[1].Value)
    if ($cases.Count -lt 10) { Fail "Fallliste: nur $($cases.Count) Faelle gelesen" }
    foreach ($c in $cases) {
        $got = Test-CronExpression ([string]$c.cron)
        if ($got -ne [bool]$c.valid) { Fail "Cron-Fall '$($c.cron)': erwartet valid=$($c.valid), Pruefer sagt $got" }
        else { Pass "Cron-Fall '$($c.cron)' = $got" }
    }
    Write-Host "  (1) Cron-Pruefer gegen $($cases.Count) gemeinsame Faelle geprueft"
}

# ---------- (2) Manifest-Eintraege ----------
$validTypes  = @('string','integer','number','boolean','cron')
$requireType = @{ schedule = 'cron'; cron_enable = 'boolean' }
$schedules   = @{}   # "<pkg>|<key>" -> $true
$modelDefaults = @{} # "<pkg>: model.<key>" -> Standard-model_key (Check 5)
$modelKeys   = @{}   # "<pkg>|<key>" -> $true (Check 4)
$entries = 0
# Werte, die der Installer je Installation setzt. Kein DB-Test kann das pruefen: db_test seedet keine Manifest-Config.
$InstanceKeys = @('telegram.bot_username'); $instanceSeen = 0
foreach ($pkgDir in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory)) {
    $mfPath = Join-Path $pkgDir.FullName 'manifest.json'
    if (-not (Test-Path $mfPath)) { continue }
    $mf = [System.IO.File]::ReadAllText($mfPath, $Utf8NoBom) | ConvertFrom-Json
    if ($null -eq $mf.config) { continue }
    foreach ($cat in $mf.config.PSObject.Properties) {
        if ($cat.Name -eq '_comment') { continue }
        foreach ($k in $cat.Value.PSObject.Properties) {
            if ($k.Name -eq '_comment') { continue }
            $entries++
            $e = $k.Value; $where = "$($mf.name): $($cat.Name).$($k.Name)"
            $names = @($e.PSObject.Properties.Name)
            $type = if ($names -contains 'type') { [string]$e.type } else { 'string' }
            $min  = if ($names -contains 'minimum') { $e.minimum } else { $null }
            $max  = if ($names -contains 'maximum') { $e.maximum } else { $null }
            if ($validTypes -cnotcontains $type) { Fail "$where.type '$type' unbekannt (erlaubt: $($validTypes -join '|'))"; continue }
            if ($requireType.ContainsKey($cat.Name) -and $type -cne $requireType[$cat.Name]) {
                Fail "$where muss type '$($requireType[$cat.Name])' tragen (Kategorie $($cat.Name)), hat '$type'"
            }
            if (($null -ne $min -or $null -ne $max) -and $type -cnotin @('integer','number')) { Fail "$where`: minimum/maximum nur bei integer/number" }
            foreach ($b in @($min, $max)) {
                if ($null -ne $b -and -not ($b -is [int] -or $b -is [long] -or $b -is [double] -or $b -is [decimal])) { Fail "$where`: minimum/maximum muss eine JSON-Zahl sein ('$b')" }
            }
            if ($null -ne $min -and $null -ne $max -and [decimal]$min -gt [decimal]$max) { Fail "$where`: minimum > maximum" }
            if ($names -contains 'managed_by' -and @('owner','system','instance') -cnotcontains [string]$e.managed_by) { Fail "$where.managed_by '$($e.managed_by)' (erlaubt: owner|system|instance)" }
            if ($InstanceKeys -ccontains "$($cat.Name).$($k.Name)") {
                $instanceSeen++
                if ([string]$e.managed_by -cne 'instance') { Fail "$where`: managed_by muss 'instance' sein (Wissen dieser Installation: core.fn_config_import ueberspringt nur dann den Wert, sonst traegt ein Umzug den Bot-Namen der alten Maschine mit)" }
            }
            $val = [string]$e.value
            if (-not (Test-ConfigValue $type $val $min $max)) { Fail "$where`: Standardwert '$val' passt nicht zu type '$type'$(if ($null -ne $min) { " min $min" })$(if ($null -ne $max) { " max $max" })" }
            else { Pass "$where = '$val' ($type)" }
            if ($cat.Name -eq 'schedule') { $schedules["$($mf.name)|$($k.Name)"] = $true }
            if ($cat.Name -eq 'model') { $modelDefaults[$where] = $val; $modelKeys["$($mf.name)|$($k.Name)"] = $true }
        }
    }
}
if ($instanceSeen -ne $InstanceKeys.Count) { Fail "Installations-Werte: $instanceSeen von $($InstanceKeys.Count) Schluesseln ($($InstanceKeys -join ', ')) in den Manifesten gefunden" }
Write-Host "  (2) $entries Config-Eintraege geprueft ($($schedules.Count) Zeitplaene)"

# ---------- (3) Zeitplaene <-> schedule-Zeilen ----------
foreach ($e in (Test-ConfigReadScanner)) { Fail $e }
# Zeitplan- und Modell-Angaben im Dienst, fuer (3) und (4)
$kernReads = @(); $kernCount = 0
# Modell-Name oder Adresse des Anbieters im Code. Die Adresse kennt nur der Modell-Zugang des Rahmens, einen Modell-Namen niemand.
function Get-KernModelIssue([string]$Rel, [string]$Text) {
    $rx = if ($Rel -cin 'provisioning/kern/src/config.ts', 'provisioning/kern/src/model.ts') { "['""``]claude-" } else { "['""``]claude-|api\.anthropic\.com" }
    if ($Text -match $rx) { "${Rel}: '$($Matches[0])' im Code -- Modell per configKey oder modelId zur Laufzeit lesen, Aufrufe gehen ueber ctx.model" }
}
foreach ($c in @(
        @{ rel = 'provisioning/kern/src/ingress/router.ts'; ts = "const m = 'claude-zz';"; bad = $true }, @{ rel = 'provisioning/kern/src/ingress/router.ts'; ts = "fetch('https://api.anthropic.com/v1')"; bad = $true }
        @{ rel = 'provisioning/kern/src/model.ts'; ts = "const m = 'claude-zz';"; bad = $true }, @{ rel = 'provisioning/kern/src/model.ts'; ts = "const A = 'https://api.anthropic.com';"; bad = $false })) {
    if ([bool](Get-KernModelIssue $c.rel $c.ts) -ne $c.bad) { Fail "Selbst-Assert Modell im Dienst: '$($c.ts)' in $($c.rel) -> erwartet Fund=$($c.bad) -- Erkennung defekt" }
}
foreach ($pkgDir in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory)) {
    foreach ($src in (Get-KernSources $pkgDir.FullName)) {
        $kernCount++
        foreach ($r in (Get-TsReads $src.Text $pkgDir.Name)) { if ($r.kind -eq 'ts') { $r.where = $src.Rel; $kernReads += $r } }
        foreach ($e in (Get-KernModelIssue $src.Rel $src.Text)) { Fail $e }
    }
}
# Die Lese-Stellen einer Kategorie im Dienst; jede braucht einen festen Key und ihre Zeile im Manifest.
function Get-DeclaredKernReads([string]$Cat, $Declared) {
    foreach ($r in @($kernReads | Where-Object { $_.cat -eq $Cat })) {
        if (-not $r.key) { Fail "$($r.where): $Cat mit berechnetem Paket oder Key -- beide als Text schreiben, sonst ist der Leser nicht pruefbar"; continue }
        if (-not $Declared.ContainsKey("$($r.pkg)|$($r.key)")) { Fail "$($r.where): liest $Cat.$($r.key), im Manifest von '$($r.pkg)' fehlt die Zeile .config.$Cat.$($r.key)" }
        $r
    }
}
$used = @{}
foreach ($r in @(Get-DeclaredKernReads 'schedule' $schedules)) { $used["$($r.pkg)|$($r.key)"] = $true }
foreach ($id in $schedules.Keys) {
    if (-not $used.ContainsKey($id)) {
        $p = $id -split '\|'
        Fail "$($p[0]): .config.schedule.$($p[1]) hat keinen scheduleKey im Dienst kern — tote Zeile?"
    }
}
Write-Host "  (3) $($used.Count) Zeitplaene im Dienst geprueft"

# ---------- (4) Modelle zur Laufzeit: Leser <-> Manifest ----------
# Modell-Keys sind paket-uebergreifend eindeutig (core.config UNIQUE(category,key)) -> die Lese-Pruefung (b) darf nach
# dem Key-Namen zaehlen; eine Doppel-Deklaration failt hier statt erst beim Seed.
$anyModelKey = @{}
foreach ($id in $modelKeys.Keys) {
    $p = $id -split '\|'
    if ($anyModelKey.ContainsKey($p[1])) { Fail "model.$($p[1]) ist in mehreren Paketen deklariert ($($anyModelKey[$p[1]]), $($p[0])) — core.config verlangt UNIQUE(category,key)" }
    $anyModelKey[$p[1]] = $p[0]
}
$readKeys = @{}; $refCount = 0
foreach ($r in @(Get-DeclaredKernReads 'model' $modelKeys)) { $refCount++; $readKeys[$r.key] = $true }
foreach ($id in $modelKeys.Keys) {
    $k = ($id -split '\|')[1]
    if (-not $readKeys.ContainsKey($k)) { Fail "$($id -replace '\|', ': model.'): wird im Dienst kern nicht gelesen — die Zeile in config list wirkt nicht" }
}
if ($refCount -eq 0) { Fail '(4) kein Modell-Bezug im Dienst gefunden — Erkennung tot?' }
Write-Host "  (4) $refCount Modell-Bezuege in $kernCount Dienst-Quellen geprueft; $($readKeys.Count) Keys gelesen, $($modelKeys.Count) Manifest-Modell-Zeilen"

# ---------- (5) Modell-Register packages/core/seed/ai_models.json ----------
# Die DB-CHECKs sehen die JSON erst beim Seed -> hier dieselben Regeln VOR dem Commit.
$aiPath = Join-Path $RepoRoot 'packages\core\seed\ai_models.json'
$ai = @([System.IO.File]::ReadAllText($aiPath, $Utf8NoBom) | ConvertFrom-Json)
$aiKeys = @{}
foreach ($r in $ai) {
    $mk = [string]$r.model_key
    if ($mk -eq '' -or $aiKeys.ContainsKey($mk)) { Fail "ai_models.json: model_key '$mk' leer oder doppelt"; continue }
    $aiKeys[$mk] = $r
    if (@('chat','embedding') -cnotcontains [string]$r.mode) { Fail "ai_models.json $mk`: mode '$($r.mode)' (erlaubt: chat|embedding)" }
    if (($r.mode -ceq 'chat') -ne ($null -ne $r.selector_index)) { Fail "ai_models.json $mk`: chat braucht selector_index, embedding nie" }
    if ($r.mode -ceq 'chat' -and $r.provider -cne 'Anthropic') { Fail "ai_models.json $mk`: Chat-Modelle laufen nur ueber Anthropic (provider '$($r.provider)')" }
}
$idx = @($ai | Where-Object { $_.mode -ceq 'chat' } | ForEach-Object { [int]$_.selector_index } | Sort-Object)
for ($n = 0; $n -lt $idx.Count; $n++) {
    if ($idx[$n] -ne $n + 1) { Fail "ai_models.json: Chat-selector_index nicht lueckenlos 1..$($idx.Count) ($($idx -join ','))"; break }
}
foreach ($w in $modelDefaults.Keys) {
    $d = $modelDefaults[$w]
    if (-not $aiKeys.ContainsKey($d)) { Fail "$w`: Standard '$d' fehlt in packages/core/seed/ai_models.json" }
    elseif ($aiKeys[$d].mode -cne 'chat') { Fail "$w`: Standard '$d' ist kein Chat-Modell" }
    else { Pass "$w = '$d' (Register)" }
}
Write-Host "  (5) $($ai.Count) Register-Zeilen + $($modelDefaults.Count) Modell-Standards geprueft"

Write-Host ("-" * 60)
$color = if ($script:failed -eq 0) { 'Green' } else { 'Red' }
Write-Host "$($script:failed) Config-Check(s) fehlgeschlagen." -ForegroundColor $color
Write-Host ""
exit $script:failed
