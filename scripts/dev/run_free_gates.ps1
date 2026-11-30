#Requires -Version 5.1
# =====================================================================================================
# run_free_gates.ps1 — alle kostenlosen Gates auf dem laufenden (oder frisch gebauten) Substrat in einem Lauf
#
# Die eine Adresse fuer "freie Gates auf dem Gesamtstand" (/coordinate): richtige Reihenfolge ([Substrat] -> Mocks llm, telegram, paperless -> Suiten aus $Gates; db_test im Eltern-Prozess), alle Mocks,
# jede Suite einzeln geloggt, Zusammenfassung am Ende. Bezahlte Suiten laufen hier nie (Owner-Fenster).
# retire/move halten n8n im Substrat voruebergehend an (seriell innerhalb ihrer Gruppe, nie gleichzeitig mit anderen Suiten desselben Substrats).
# Unterbau: -Runtime classic|compose (ohne Angabe N8NTEST_RUNTIME, ohne Wert classic; Get-TestSuiteRuntime). classic = systemd-Substrat
# (bootstrap_test_n8n.ps1), compose = Docker-Verbund (bootstrap_test_stack.ps1, braucht N8NTEST_STACK_PORTS; -Reset = Schnappschuss,
# als CI-Kind mit GITHUB_ACTIONS=true kalt ohne Schnappschuss (-NoSnapshot); -Cold = vorher -Down). Der Wert geht als N8NTEST_RUNTIME
# an jede Suite (nur um den Aufruf) und als -Runtime an Kind-Prozesse.
# Voraussetzung: .env im Checkout (TEST_HARNESS_SECRET u. a.; ein frischer Worktree hat keine, CI legt sie mit new_ci_env.ps1 an).
# Fallen bei Handarbeit: fehlende Mock-Vorbedingung (infra_test braucht mock_paperless), ein aus Bash
# uebergebenes -WriteTools kommt als ein String an, und eine psql-NOTICE bricht unter *>-Umleitung ab.
#
# Parallel: -Parallel verteilt die Substrat-Suiten auf zwei Substrate
# (das eigene + <N8NTEST_CONTAINER>-b auf Port +1; im Verbund bekommt -b die obere Haelfte von N8NTEST_STACK_PORTS, darum dort
# mindestens vier Ports), je ein Kind-Prozess mit eigenen Mocks und eigener Zustandsdatei
# (.local/n8ntest_state.<container>.json, Get-TestN8nStateFile); db_test laeuft derweil im Eltern-Prozess. Die Gruppen
# sind nach Dauer balanciert ($GroupA/$GroupB). Belegt beide Substrat-Plaetze (Limit 2) nur fuer den Lauf: das
# zweite Substrat baut jeder -Parallel-Lauf frisch auf (auch ohne -Reset) und am Ende wieder ab.
#
# Usage (eigene Container, Pflicht — nie die geteilten Defaults):
#   $env:N8NTEST_CONTAINER='n8ntest-xx'; $env:N8NTEST_PORT='57xx'; $env:DBTEST_CONTAINER='dbtest-xx'; $env:DBTEST_PG_PORT='554xx'
#   .\scripts\dev\run_free_gates.ps1                    # gegen das laufende Substrat
#   .\scripts\dev\run_free_gates.ps1 -Reset             # Substrat vorher frisch (Basis-Image)
#   .\scripts\dev\run_free_gates.ps1 -Reset -Parallel   # zwei Substrate parallel (schnellster Komplettlauf)
#   .\scripts\dev\run_free_gates.ps1 -Reset -Cold       # vorher kalt (nur wenn der Install-Kern geaendert wurde)
#   $env:N8NTEST_STACK_PORTS='57xx0-57xx9'; .\scripts\dev\run_free_gates.ps1 -Runtime compose -Reset   # auf dem Docker-Verbund
# Exit-Code = Anzahl roter Suiten (0 = alles gruen). Logs: $env:TEMP\free_gate_<N8NTEST_CONTAINER>_<suite>.log
# (je Container benannt: den TEMP-Ordner teilen alle Sessions desselben Windows-Nutzers).
# Sperre: .local/run_free_gates.lock (PID, Container); ein zweiter Lauf bricht ab, solange der erste lebt (db_test.ps1 prueft dieselbe Datei).
#   .\scripts\dev\run_free_gates.ps1 -Suites mr_estate,hitl_gate   # nur diese Substrat-Suiten, ohne db_test (mit -Reset frisches Substrat)
#   .\scripts\dev\run_free_gates.ps1 -Suites backup              # ein Name ohne _<n> faehrt alle Teile backup_<n>
# -Child / -ResultFile sind intern (Kind-Prozess eines -Parallel-Laufs, je Stueck ein Job in .github/workflows/free-gates.yml).
#   Ein Kind schreibt Minuten und SKIP-Zeilen je Suite ins Log und, in GitHub Actions, in die Job-Zusammenfassung.
# -ListPlan gibt die Suiten aus, die dieser Aufruf fahren wuerde (Selbsttest: scripts/dev/run_free_gates_filter_test.ps1).
# -ListSuites gibt die Substrat-Suiten als JSON aus: jede Suite einmal (Selbsttest-Grundlage).
# -ListJobs gibt die CI-Jobs als JSON aus (Stuecke der Gruppen, Trennmarke `|`): daraus baut free-gates.yml seine Matrix; eine neue
#   Suite muss in einer Gruppe stehen und fehlt dort darum nie still.
#   Mit -Suites nur die Jobs, die eine dieser Suiten tragen, gekuerzt auf sie (Handstart mit Auswahl).
# =====================================================================================================
param(
    [switch]$Reset,
    [switch]$Cold,
    [switch]$Parallel,
    [switch]$Child,
    [ValidateSet('classic', 'compose')][string]$Runtime,
    [string[]]$Suites,
    [string]$ResultFile,
    [switch]$ListSuites,
    [switch]$ListJobs,
    [switch]$ListPlan,
    [double]$ChunkBudgetMin
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
Set-Location $RepoRoot
# Ueber powershell.exe -File kommt eine Liste als ein String an ("a,b,c") -> aufteilen (Muster mock_route_test -WriteTools).
$Suites = @($Suites | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

. (Join-Path $RepoRoot 'scripts\lib\test_stack.ps1')
. (Join-Path $RepoRoot 'scripts\lib\substrate_reservations.ps1')
# Kleingeschrieben: ValidateSet nimmt 'Compose' an, Get-TestSuiteRuntime in den Suiten vergleicht case-sensitiv. Gesetzt wird
# N8NTEST_RUNTIME nur um jeden Suiten-Aufruf (Invoke-Gate) und als -Runtime an Kind-Prozesse, nie dauerhaft in der Shell des Aufrufers.
$Runtime = if ($Runtime) { $Runtime.ToLowerInvariant() } else { Get-TestSuiteRuntime }

# Eigene Container sind Pflicht (Root-CLAUDE.md *Scripts*): ohne die vier Variablen liefe alles gegen die geteilten
# Defaults und risse fremde Substrate ab.
$missing = @('N8NTEST_CONTAINER', 'N8NTEST_PORT', 'DBTEST_CONTAINER', 'DBTEST_PG_PORT') |
    Where-Object { [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($_)) }
if ($Runtime -eq 'compose' -and -not $env:N8NTEST_STACK_PORTS) { $missing = @($missing) + 'N8NTEST_STACK_PORTS' }
if ($missing -and -not ($ListSuites -or $ListJobs)) { throw "Eigene Test-Container setzen, fehlt: $($missing -join ', ') (siehe Usage im Skript-Kopf)." }

# --- Die Substrat-Suiten (Reihenfolge = Laufreihenfolge je Gruppe) ------------------------------------------------
$Gates = [ordered]@{
    # Min = Richtwert der reinen Pruefzeit im Docker-Verbund auf einem GitHub-Runner (Lauf 46289781028; Teile anteilig geschaetzt).
    # Nur fuer den Schnitt der CI-Stuecke unten; die echte Dauer misst der Schluss-Job job-budget (scripts/ci_job_budget.ps1).
    release_fetch = @{ Min = 0.1; Script = 'scripts\dev\release_fetch_test.ps1' }   # Release-Download gegen Mock-GitHub (nur Container)
    reachability  = @{ Min = 0.6; Script = 'scripts\dev\reachability_test.ps1' }   # Geraete-Erreichbarkeit IPv4/IPv6 gegen Mock (nur Container)
    runtime       = @{ Min = 2.7; Script = 'scripts\dev\runtime_test.ps1' }   # Betriebsart-Naht systemd/compose, Antwort-Datei, Telegram-Pruefung (nur Container)
    # Suiten mit Endung _<n> sind Teile einer Suite (je ein CI-Job auf eigenem Substrat, lokal nacheinander); zusammen jeder Fall
    # eines Laufs ohne Teil (Faelle, die die Ausgaben pruefen, je Teil). -Suites <name> faehrt alle Teile.
    # backup: Abschnitte von tests/backup/cases.sh (1 E, 2 R, 3 P, 4 + 9 V, 5 S B, 6 N, 7 K U, 8 F; Abhaengigkeiten dort).
    backup_1      = @{ Min = 2.5; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '1' } }   # Notfallblatt + Schluessel-Uebernahme gegen das echte PostgreSQL (nur Container)
    backup_2      = @{ Min = 3.6; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '2' } }
    backup_3      = @{ Min = 1.6; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '3' } }
    backup_4      = @{ Min = 3.0; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '4' } }
    backup_9      = @{ Min = 2.5; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '9' } }
    backup_5      = @{ Min = 3.0; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '5' } }
    backup_6      = @{ Min = 2.9; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '6' } }
    backup_7      = @{ Min = 2.0; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '7' } }
    backup_8      = @{ Min = 1.5; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '8' } }
    n8n_patch     = @{ Min = 0.1; Script = 'scripts\dev\n8n_patch_test.ps1' }   # n8n-Korrektur Bestaetigungs-Karten gegen das installierte n8n (nur Container)
    retire        = @{ Min = 1.3; Script = 'scripts\dev\retire_test.ps1' }   # Umzug: `lifeagents retire` (haelt n8n voruebergehend an; Mock-Telegram)
    move          = @{ Min = 3.3; Script = 'scripts\dev\move_test.ps1' }   # Umzug: `lifeagents move`/`config import` (wie retire)
    infra        = @{ Min = 0.6; Script = 'scripts\infra_test.ps1' }
    hitl_gate     = @{ Min = 5.2; Script = 'scripts\dev\hitl_gate_test.ps1' }
    cron_text     = @{ Min = 3.9; Script = 'scripts\dev\cron_text_test.ps1' }
    bot_menu      = @{ Min = 0.8; Script = 'scripts\dev\bot_menu_test.ps1' }
    bot_profile_photo = @{ Min = 0.2; Script = 'scripts\dev\bot_profile_photo_test.ps1' }   # Bot-Profilbild gegen Mock-Telegram (nur Container)
    app_endpoint  = @{ Min = 0.1; Script = 'scripts\dev\app_endpoint_test.ps1' }   # Mini-App-Eingang (HTTP, initData, CORS)
    update_chat   = @{ Min = 2.7; Script = 'scripts\dev\update_chat_test.ps1' }   # Update im Chat gegen Mock-GitHub + Mock-Telegram
    llm_gateway   = @{ Min = 0.9; Script = 'scripts\dev\llm_gateway_test.ps1' }
    # Mock-Routing je Agent-Ziel (Default-Erkennung tool_* deckt alle Write-Tools; -WriteTools wuerde nur verengen). Die festen
    # Zusatzfaelle von mock_route_test laufen nur im Teil 1.
    mr_orch_1     = @{ Min = 2.8; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ Shard = '1/3' } }
    mr_orch_2     = @{ Min = 1.7; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ Shard = '2/3' } }
    mr_orch_3     = @{ Min = 1.7; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ Shard = '3/3' } }
    mr_finance_1  = @{ Min = 2.0; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.finance'; WebhookPath = 'finance-test'; CasesFile = 'tests\agent\finance\finance_cases.json'; Shard = '1/2' } }
    mr_finance_2  = @{ Min = 2.0; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.finance'; WebhookPath = 'finance-test'; CasesFile = 'tests\agent\finance\finance_cases.json'; Shard = '2/2' } }
    mr_advisor    = @{ Min = 1.4; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.finance_advisor'; WebhookPath = 'advisor-test'; CasesFile = 'tests\agent\finance\advisor_cases.json' } }
    mr_guide      = @{ Min = 0.2; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.guide'; WebhookPath = 'guide-test'; CasesFile = 'tests\agent\core\guide_cases.json' } }
    mr_monitor    = @{ Min = 0.1; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.monitor'; WebhookPath = 'monitor-test'; CasesFile = 'tests\agent\core\monitor_cases.json' } }
    mr_career     = @{ Min = 0.2; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.career_advisor'; WebhookPath = 'career-test'; CasesFile = 'tests\agent\career\career_cases.json' } }
    mr_estate     = @{ Min = 0.7; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.estate_advisor'; WebhookPath = 'estate-test'; CasesFile = 'tests\agent\estate\estate_cases.json' } }
    mr_paperless  = @{ Min = 0.1; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.paperless_assistant'; WebhookPath = 'paperless-test'; CasesFile = 'tests\agent\paperless\paperless_cases.json'; AgentNode = 'Document Agent' } }
    real_ingress_1  = @{ Min = 2.9; Script = 'scripts\dev\real_ingress_test.ps1'; Params = @{ Shard = '1/3' } }
    real_ingress_2  = @{ Min = 2.9; Script = 'scripts\dev\real_ingress_test.ps1'; Params = @{ Shard = '2/3' } }
    real_ingress_3  = @{ Min = 2.9; Script = 'scripts\dev\real_ingress_test.ps1'; Params = @{ Shard = '3/3' } }
    plan_rollout  = @{ Min = 1.4; Script = 'scripts\dev\plan_rollout_test.ps1' }   # Gefuehrte Abfolge am Laufende gegen die Mocks
    monitor_probe = @{ Min = 1.7; Script = 'scripts\dev\monitor_probe_test.ps1' }   # Waechter-Heartbeat Ende-zu-Ende gegen die Mocks
    conversation_1  = @{ Min = 2.5; Script = 'scripts\conversation_test.ps1'; Params = @{ Shard = '1/2' } }
    conversation_2  = @{ Min = 2.5; Script = 'scripts\conversation_test.ps1'; Params = @{ Shard = '2/2' } }   # Ablauf-Faelle ueber den echten Eingang samt Laien-Messung (Mock-Modell)
}
# Gruppen fuer -Parallel: je ein Substrat, nach Dauer verteilt.
# '|' schneidet die Gruppen in die CI-Jobs (free-gates.yml, -ListJobs): je Stueck ein Runner mit eigenem Substrat. Stuecke statt
# freier Buendel, weil jedes Stueck dann ein Ausschnitt einer Reihenfolge ist, die lokal schon auf einem Substrat laeuft. Ein Stueck
# bleibt klein (Summe der Richtwerte Min <= $ChunkBudgetMin, Pruefung unten): die Ruestzeit je Job ist mit dem eingespielten Verbund
# (free-gates.yml stack-seed) kurz, und ein langes Stueck bestimmt allein die Wanduhr des Laufs.
$GroupA = @('infra', 'cron_text', '|', 'bot_menu', 'update_chat', '|', 'llm_gateway', 'mr_finance_1', '|', 'mr_finance_2', 'mr_advisor',
            'mr_guide', 'mr_monitor', 'mr_career', 'mr_paperless')
$GroupB = @('release_fetch', 'reachability', 'backup_1', '|', 'backup_2', '|', 'backup_3', '|', 'backup_4', '|', 'backup_9', '|', 'runtime', '|',
            'backup_5', '|', 'backup_6', '|', 'backup_7', 'backup_8', 'n8n_patch', 'bot_profile_photo', '|', 'hitl_gate', '|', 'mr_estate',
            'mr_orch_1', '|', 'mr_orch_2', '|', 'mr_orch_3', '|', 'real_ingress_1', '|', 'real_ingress_2', '|', 'real_ingress_3', '|',
            'app_endpoint', 'monitor_probe', 'plan_rollout', '|', 'conversation_1', '|', 'conversation_2', '|', 'retire', 'move')
# Obergrenze je Stueck in Minuten reiner Pruefzeit (Summe Min): mit ~2 Min Ruestzeit bleibt jeder Job unter der Sperr-Grenze von
# job-budget (10 Min). Ein Stueck darueber bricht -ListJobs und jeden Lauf ab: dann teilen. -ChunkBudgetMin nur fuer den Selbsttest.
if (-not $ChunkBudgetMin) { $ChunkBudgetMin = 5.5 }
function Split-GateJobs([string[]]$Group) {
    $job = @()
    foreach ($s in $Group) { if ($s -eq '|') { if ($job) { , $job }; $job = @() } else { $job += $s } }
    if ($job) { , $job }
}
# Split-StackPortRange 'von-bis' <bruecken-port> -> zwei Spannen (untere Haelfte fuer das eigene, obere fuer das -b-Substrat); der
# Kern braucht je zwei Ports (edge, wizard), darum mindestens vier. Die Bruecken liegen auf <port> und <port>+1: jedes Kind prueft
# nur seine Bruecke gegen seine Haelfte, darum hier beide gegen die ganze Spanne.
function Split-StackPortRange([string]$Range, [int]$Bridge) {
    if ($Range -notmatch '^(\d{4,5})-(\d{4,5})$') { throw "N8NTEST_STACK_PORTS '$Range' ungueltig (von-bis)." }
    $lo = [int]$Matches[1]; $hi = [int]$Matches[2]
    if ($hi - $lo + 1 -lt 4) { throw "-Parallel im Verbund braucht in N8NTEST_STACK_PORTS mindestens vier Ports (zwei je Verbund), hat '$Range'." }
    if (@($Bridge, ($Bridge + 1) | Where-Object { $_ -ge $lo -and $_ -le $hi }).Count) { throw "-Parallel im Verbund: N8NTEST_PORT $Bridge und $($Bridge + 1) (Bruecke des -b-Verbunds) muessen ausserhalb von N8NTEST_STACK_PORTS '$Range' liegen." }
    $mid = $lo + [math]::Floor(($hi - $lo + 1) / 2)
    return @("$lo-$($mid - 1)", "$mid-$hi")
}
$Jobs = @(Split-GateJobs $GroupA) + @(Split-GateJobs $GroupB)
$noMin = @($Gates.Keys | Where-Object { -not $Gates[$_].Min })
if ($noMin) { throw "run_free_gates: Suite ohne Richtwert Min: $($noMin -join ', ')" }
foreach ($j in $Jobs) {
    $sum = ($j | ForEach-Object { [double]$Gates[$_].Min } | Measure-Object -Sum).Sum
    if ($sum -gt $ChunkBudgetMin) { throw "run_free_gates: Stueck '$($j -join ',')' hat $sum Min Pruefzeit (Grenze $ChunkBudgetMin): teilen (Trennmarke '|' oder Fall-Teile <suite>_<n>)." }
}
$GroupA = @($GroupA | Where-Object { $_ -ne '|' }); $GroupB = @($GroupB | Where-Object { $_ -ne '|' })
# -Suites <name> ohne eigene Suite, aber mit Teilen <name>_<n>: alle Teile in Reihenfolge.
$Suites = @(foreach ($s in $Suites) {
    $parts = @($Gates.Keys | Where-Object { $_ -match ('^' + [regex]::Escape($s) + '_[0-9]+$') })
    if ($Gates.Contains($s) -or -not $parts) { $s } else { $parts }
})
$unknown = @($GroupA + $GroupB + $Suites | Where-Object { -not $Gates.Contains($_) })
if ($unknown) { throw "Unbekannte Suite(n): $($unknown -join ', ')" }
$twice = @($GroupA + $GroupB | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
$absent = @($Gates.Keys | Where-Object { $_ -notin ($GroupA + $GroupB) })
if ($twice -or $absent) { throw "run_free_gates: jede Suite muss in genau einer Gruppe stehen (`$GroupA/`$GroupB). Doppelt: $($twice -join ', '); fehlt: $($absent -join ', ')" }
if ($ListSuites) { ConvertTo-Json -InputObject @($Gates.Keys) -Compress; exit 0 }
# Je CI-Job ein Eintrag "suite,suite,..." (Reihenfolge = Laufreihenfolge); free-gates.yml reicht ihn an -Suites weiter. Mit -Suites
# (Handstart mit Auswahl) nur die Jobs, die eine gewaehlte Suite tragen, gekuerzt auf diese; die Stuecke bleiben Ausschnitte.
if ($ListJobs) {
    $out = foreach ($j in $Jobs) {
        $keep = @(if ($Suites.Count) { $j | Where-Object { $_ -in $Suites } } else { $j })
        if ($keep.Count) { $keep -join ',' }
    }
    ConvertTo-Json -InputObject @($out) -Compress; exit 0
}
# Ein -Suites-Filter im normalen Lauf (ohne -Child/-Parallel) faehrt nur diese Suiten und kein db_test; -Parallel verteilt
# immer alle Suiten, ein Filter dazu waere still wirkungslos -> Fehler statt Ignorieren.
if ($Parallel -and $Suites.Count -gt 0 -and -not $Child) { throw '-Suites und -Parallel schliessen sich aus (Parallel verteilt immer alle Suiten).' }
$Filtered = ($Suites.Count -gt 0 -and -not $Child)
$Planned = if ($Filtered) { @($Suites) } else { @($Gates.Keys) }
if ($ListPlan) { ConvertTo-Json -InputObject @($Planned) -Compress; exit 0 }
# Vor der Sperre: ein Abbruch hier liesse sonst die Sperrdatei liegen.
$ranges = if ($Parallel -and -not $Child -and $Runtime -eq 'compose') { Split-StackPortRange $env:N8NTEST_STACK_PORTS ([int]$env:N8NTEST_PORT) } else { @($null, $null) }

# Vorab-Pruefung: ein frischer Worktree hat keine .env (gitignored). Ohne sie wuerden Substrat-Aufbau und fast jede Suite
# einzeln rot (TEST_HARNESS_SECRET fehlt) -- eine klare Meldung vorn ersetzt die vielen roten Suiten. In CI legt new_ci_env.ps1 sie an.
if (-not $Child -and -not (Test-Path (Join-Path $RepoRoot '.env'))) {
    throw ".env fehlt in $RepoRoot (frischer Worktree?). Aus dem Haupt-Checkout kopieren (Copy-Item <Haupt-Checkout>\.env $RepoRoot\.env) oder scripts\dev\new_ci_env.ps1 nutzen; Keys siehe .env.example."
}

# Sperre gegen parallele Laeufe auf denselben Containern (ein git push waehrend des Skripts:
# Pre-Push-db_test und infra-softcheck kollidieren mit den Suiten). db_test.ps1 prueft dieselbe Datei. Ein Kind-Prozess
# laeuft unter der Sperre seines Eltern-Laufs.
$lock = Join-Path $RepoRoot '.local\run_free_gates.lock'
if (-not $Child) {
    if (Test-Path $lock) {
        $held = [System.IO.File]::ReadAllText($lock, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json
        if (Get-Process -Id $held.pid -ErrorAction SilentlyContinue) {
            throw "run_free_gates laeuft bereits (PID $($held.pid), Container $($held.n8n)/$($held.db)) -- abwarten statt parallel starten."
        }
    }
    New-Item -ItemType Directory -Force (Split-Path $lock) | Out-Null
    $lockJson = @{ pid = $PID; n8n = $env:N8NTEST_CONTAINER; db = $env:DBTEST_CONTAINER } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($lock, $lockJson, (New-Object System.Text.UTF8Encoding($false)))
}

$results = New-Object System.Collections.Generic.List[object]
function Invoke-Gate {
    param([string]$Name, [string]$Script, [hashtable]$Params = @{})
    $log = Join-Path $env:TEMP "free_gate_$($env:N8NTEST_CONTAINER)_$Name.log"
    Write-Host ("==> {0,-12} {1}" -f $Name, $Script) -ForegroundColor Cyan
    $start = Get-Date
    $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'   # native stderr der Suiten nicht als Abbruch werten
    $prevRt = $env:N8NTEST_RUNTIME; $env:N8NTEST_RUNTIME = $Runtime
    try { & (Join-Path $RepoRoot $Script) @Params *> $log; $code = $LASTEXITCODE }
    # Ohne -Encoding: der Anhang nimmt dieselbe Standard-Kodierung wie `*>` (5.1 UTF-16, pwsh UTF-8); gemischt waere der Grund unlesbar.
    catch { $_ | Out-File -FilePath $log -Append; $code = 99 }
    finally { $ErrorActionPreference = $prevEAP; $env:N8NTEST_RUNTIME = $prevRt }
    if ($null -eq $code) { $code = 0 }
    $summary = (Select-String -Path $log -Pattern 'bestanden|FAIL' -ErrorAction SilentlyContinue | Select-Object -Last 1).Line
    $results.Add([pscustomobject]@{ Suite = $Name; Substrat = $env:N8NTEST_CONTAINER; Ok = ($code -eq 0); Exit = $code
                                    Minuten = [math]::Round(((Get-Date) - $start).TotalMinutes, 1); Ergebnis = "$summary".Trim() })
    $color = if ($code -eq 0) { 'Green' } else { 'Red' }
    Write-Host ("    exit={0}  {1}" -f $code, "$summary".Trim()) -ForegroundColor $color
}

# Substrat frisch aufbauen (Gate 'substrat'); $false = rot. Im Verbund heisst -Cold: vorher abbauen (der Bootstrap installiert
# dann kalt und legt einen neuen Schnappschuss an), -Reset allein spielt den Schnappschuss zurueck.
$BootScript = if ($Runtime -eq 'compose') { 'scripts\dev\bootstrap_test_stack.ps1' } else { 'scripts\dev\bootstrap_test_n8n.ps1' }
function Invoke-SubstrateBoot {
    $boot = @{ Reset = $true }
    # Ein CI-Runner ist ein Wegwerf-Rechner: einen Schnappschuss spielte dort niemand zurueck (keine Suite setzt selbst zurueck).
    if ($Runtime -eq 'compose' -and $Child -and $env:GITHUB_ACTIONS -eq 'true') { $boot['NoSnapshot'] = $true }
    if ($Cold -and $Runtime -eq 'compose') { Invoke-Gate 'abbau' $BootScript @{ Down = $true }; if (-not $results[-1].Ok) { return $false } }
    elseif ($Cold) { $boot['Cold'] = $true }
    Invoke-Gate 'substrat' $BootScript $boot
    if ($results[-1].Ok) { return $true }
    Write-Host "Substrat-Aufbau rot -> Abbruch (Log: $env:TEMP\free_gate_$($env:N8NTEST_CONTAINER)_substrat.log)" -ForegroundColor Red
    return $false
}

# Ein Substrat vorbereiten + Suiten fahren (seriell oder als Kind eines -Parallel-Laufs).
function Invoke-SubstrateSuites([string[]]$Names) {
    if ($Reset -and -not (Invoke-SubstrateBoot)) { return $false }
    # Alle Mocks vor den Substrat-Suiten (infra_test-Faelle verlangen mock_paperless/mock_llm/mock_telegram im State;
    # ein Substrat-Redeploy setzt sie zurueck -> hier immer neu einschalten).
    foreach ($m in 'enable_mock_llm', 'enable_mock_telegram', 'enable_mock_paperless') {
        Invoke-Gate ($m -replace '^enable_', '') "scripts\dev\$m.ps1"
    }
    foreach ($n in $Names) {
        $g = $Gates[$n]; $p = if ($g.Params) { $g.Params } else { @{} }
        Invoke-Gate $n $g.Script $p
    }
    return $true
}

# --- Kind-Prozess: nur die genannten Suiten auf seinem Substrat, Ergebnis als JSON an den Eltern-Lauf ------------
if ($Child) {
    [void](Invoke-SubstrateSuites $Suites)
    [System.IO.File]::WriteAllText($ResultFile, ($results | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding($false)))
    # Vergleich klassisch/Verbund (kein SKIP nur wegen des Unterbaus): SKIP-Zeilen je Suite, case-sensitiv nur die Marken der Suiten
    # ('SKIP', 'uebersprungen'), nicht 'skipping' aus npm/docker; Aufbau und Attrappen zaehlen nicht.
    $md = @("### $Runtime`: $($Suites -join ',')", '', '| Schritt | Minuten | ok | SKIP-Zeilen |', '|---|---|---|---|') + @($results | ForEach-Object {
        $log = Join-Path $env:TEMP "free_gate_$($env:N8NTEST_CONTAINER)_$($_.Suite).log"
        $skip = if ($_.Suite -match '^(substrat|abbau|mock_)' -or -not (Test-Path $log)) { '-' } else { @(Select-String -Path $log -Pattern 'SKIP|uebersprungen' -CaseSensitive).Count }
        "| $($_.Suite) | $($_.Minuten) | $($_.Ok) | $skip |" })
    $md | Write-Host
    if ($env:GITHUB_STEP_SUMMARY) { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $md -Encoding utf8 }
    exit @($results | Where-Object { -not $_.Ok }).Count
}

if ($Parallel) {
    # Zweites Substrat: eigenes Container-Paar aus dem Namen/Port des ersten (nie geteilte Defaults); im Verbund dazu die Spanne
    # des Kerns geteilt (Split-StackPortRange), damit die zwei Verbuende nie um einen Port konkurrieren.
    $b = "$($env:N8NTEST_CONTAINER)-b"; $bPort = [string]([int]$env:N8NTEST_PORT + 1)
    # Belegte Plaetze beider Unterbauten (Container und Verbund-Volumes), nicht nur die klassischen Container.
    $others = @(Get-RunningSubstrates | ForEach-Object { $_.Name } | Where-Object { $_ -and $_ -ne $env:N8NTEST_CONTAINER -and $_ -ne $b })
    if ($others.Count -gt 0) {
        Remove-Item $lock -Force -ErrorAction SilentlyContinue
        throw "-Parallel braucht beide Substrat-Plaetze, belegt: $($others -join ', ') -- seriell laufen lassen (ohne -Parallel) oder abwarten."
    }
    $ps = (Get-Process -Id $PID).Path
    $script = Join-Path $RepoRoot 'scripts\dev\run_free_gates.ps1'
    $children = @()
    # Das zweite Substrat ist nie "laufend" (am Ende abgebaut) -> immer frisch; das eigene nur mit -Reset.
    foreach ($spec in @(@{ C = $env:N8NTEST_CONTAINER; P = $env:N8NTEST_PORT; K = $ranges[0]; S = $GroupA; R = [bool]$Reset }, @{ C = $b; P = $bPort; K = $ranges[1]; S = $GroupB; R = $true })) {
        $res = Join-Path $env:TEMP "free_gates_$($spec.C)_results.json"; Remove-Item $res -Force -ErrorAction SilentlyContinue
        $out = Join-Path $env:TEMP "free_gates_$($spec.C)_child.log"
        # PS 5.1 Start-Process verbindet -ArgumentList ungequotet mit Leerzeichen -> Pfade selbst quoten (TEMP/Repo mit Leerzeichen).
        $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$script`"", '-Child', '-Runtime', $Runtime, '-Suites', ($spec.S -join ','), '-ResultFile', "`"$res`"")
        if ($spec.R) { $argv += '-Reset' }; if ($Cold) { $argv += '-Cold' }
        $prevC = $env:N8NTEST_CONTAINER; $prevP = $env:N8NTEST_PORT; $prevK = $env:N8NTEST_STACK_PORTS
        $env:N8NTEST_CONTAINER = $spec.C; $env:N8NTEST_PORT = $spec.P   # vom Kind-Prozess geerbt
        if ($spec.K) { $env:N8NTEST_STACK_PORTS = $spec.K }
        $proc = Start-Process -FilePath $ps -ArgumentList ($argv -join ' ') -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError "$out.err"
        $env:N8NTEST_CONTAINER = $prevC; $env:N8NTEST_PORT = $prevP; $env:N8NTEST_STACK_PORTS = $prevK
        $children += @{ Proc = $proc; Result = $res; Container = $spec.C; Log = $out }
        Write-Host ("==> Kind {0} (Port {1}): {2}" -f $spec.C, $spec.P, ($spec.S -join ', ')) -ForegroundColor Cyan
        Start-Sleep -Seconds 5   # versetzt starten: zwei gleichzeitige docker run/Basis-Image-Pruefungen kollidieren sonst
    }
    Invoke-Gate 'db' 'scripts\db_test.ps1'   # derweil im Eltern-Prozess (eigener DB-Container)
    foreach ($c in $children) {
        $c.Proc.WaitForExit()
        if (Test-Path $c.Result) {
            # PS 5.1: ConvertFrom-Json gibt ein JSON-Array als ein Objekt in die Pipeline -> erst zuweisen, dann iterieren
            # (sonst landete das ganze Array als ein Ergebnis und rote Suiten zaehlten nicht).
            $parsed = [System.IO.File]::ReadAllText($c.Result, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json
            foreach ($r in $parsed) { $results.Add($r) }
        } else {
            $results.Add([pscustomobject]@{ Suite = 'kind'; Substrat = $c.Container; Ok = $false; Exit = 99; Minuten = 0; Ergebnis = "kein Ergebnis -- Log: $($c.Log)" })
        }
    }
    # Zweites Substrat abbauen: sonst hielte es bis Session-Ende einen der zwei globalen Plaetze (Wait-SubstrateSlot anderer
    # Sessions liefe ins Parallel-Limit). Das eigene bleibt stehen (wie im seriellen Lauf, fuer Nachtests).
    $prevC = $env:N8NTEST_CONTAINER; $prevP = $env:N8NTEST_PORT; $prevK = $env:N8NTEST_STACK_PORTS
    $env:N8NTEST_CONTAINER = $b; $env:N8NTEST_PORT = $bPort; if ($ranges[1]) { $env:N8NTEST_STACK_PORTS = $ranges[1] }
    try { & (Join-Path $RepoRoot $BootScript) -Down | Out-Null }
    catch { Write-Host "Abbau $b fehlgeschlagen: $_ -- von Hand: $(Split-Path -Leaf $BootScript) -Down (N8NTEST_CONTAINER=$b)" -ForegroundColor Yellow }
    finally { $env:N8NTEST_CONTAINER = $prevC; $env:N8NTEST_PORT = $prevP; $env:N8NTEST_STACK_PORTS = $prevK }
} else {
    if ($Reset -and -not (Invoke-SubstrateBoot)) { Remove-Item $lock -Force -ErrorAction SilentlyContinue; exit 1 }
    if (-not $Filtered) { Invoke-Gate 'db' 'scripts\db_test.ps1' }
    $Reset = $false   # Substrat steht -> Invoke-SubstrateSuites baut nicht erneut
    [void](Invoke-SubstrateSuites $Planned)
}

Remove-Item $lock -Force -ErrorAction SilentlyContinue

# Vollstaendigkeit: jede Suite hat genau ein Ergebnis (ein fehlendes Kind-Ergebnis oder ein verschlucktes rotes darf nie
# als "alles gruen" durchgehen).
foreach ($n in $(if ($Filtered) { $Planned } else { @($Gates.Keys) + 'db' })) {
    if (-not ($results | Where-Object { $_.Suite -eq $n })) {
        $results.Add([pscustomobject]@{ Suite = $n; Substrat = '-'; Ok = $false; Exit = 98; Minuten = 0; Ergebnis = 'kein Ergebnis (nicht gelaufen?)' })
    }
}

Write-Host ""
Write-Host "================ Freie Gates ================"
$results | Format-Table -AutoSize | Out-String -Width 220 | Write-Host
$red = @($results | Where-Object { -not $_.Ok }).Count
if ($red -gt 0) { Write-Host "$red Suite(n) rot -- Logs: $env:TEMP\free_gate_<container>_<suite>.log" -ForegroundColor Red }
else { Write-Host "Alle freien Gates gruen." -ForegroundColor Green }
exit $red
