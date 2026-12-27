#Requires -Version 7.6
# =====================================================================================================
# run_free_gates.ps1 — alle kostenlosen Gates auf dem laufenden (oder frisch gebauten) Substrat in einem Lauf
#
# Die eine Adresse fuer "freie Gates auf dem Gesamtstand": richtige Reihenfolge ([Substrat] -> Mocks llm, telegram, paperless -> Suiten aus $Gates; db_test im Eltern-Prozess), alle Mocks,
# jede Suite einzeln geloggt, Zusammenfassung am Ende. Bezahlte Suiten laufen hier nie (Owner-Fenster).
# Unterbau: Docker-Verbund (bootstrap_test_stack.ps1, braucht N8NTEST_STACK_PORTS; -Reset = Schnappschuss, als CI-Kind mit
# GITHUB_ACTIONS=true kalt ohne Schnappschuss (-NoSnapshot); -Cold = vorher -Down).
# Voraussetzung: .env im Checkout (TEST_HARNESS_SECRET u. a.; ein frischer Worktree hat keine, CI legt sie mit new_ci_env.ps1 an).
# Fallen bei Handarbeit: fehlende Mock-Vorbedingung (infra_test braucht mock_paperless), ein aus Bash
# uebergebenes -WriteTools kommt als ein String an, und eine psql-NOTICE bricht unter *>-Umleitung ab.
#
# Parallel: -Parallel verteilt die Substrat-Suiten auf zwei Substrate
# (das eigene + <N8NTEST_CONTAINER>-b auf Port +1; -b bekommt die obere Haelfte von N8NTEST_STACK_PORTS, darum dort
# mindestens vier Ports), je ein Kind-Prozess mit eigenen Mocks und eigener Zustandsdatei
# (.local/n8ntest_state.<container>.json, Get-TestN8nStateFile); db_test laeuft derweil im Eltern-Prozess. Die Gruppen
# sind nach Dauer balanciert ($GroupA/$GroupB). Belegt zwei Substrat-Plaetze nur fuer den Lauf: das
# zweite Substrat baut jeder -Parallel-Lauf frisch auf (auch ohne -Reset) und am Ende wieder ab.
#
# Wo es laeuft: Ein Lauf ist ein voller Lauf und laeuft auf GitHub (.github/workflows/free-gates.yml, auch einzelne Suiten:
#   .\scripts\dev\workflow_run.ps1 -Workflow free-gates -Ref <branch> -Field suites=<suite>). Auf dem eigenen Rechner bricht jeder
#   Lauf vor dem ersten Container mit der Sperre aus scripts/lib/local_runs.ps1 ab, auch gegen einen schon laufenden Verbund;
#   frei bleiben dort nur -ListSuites, -ListJobs, -ListPlan und -ListScripts. Ausnahme nur im offenen Owner-Fenster (Kopf von
#   local_runs.ps1). Die Aufrufe unten gelten auf einem GitHub-Runner oder im Fenster.
# Usage (eigene Container, Pflicht — nie die geteilten Defaults):
#   $env:N8NTEST_CONTAINER='stackxx'; $env:N8NTEST_PORT='57xx'; $env:N8NTEST_STACK_PORTS='57xx0-57xx9'
#   $env:DBTEST_CONTAINER='dbtest-xx'; $env:DBTEST_PG_PORT='554xx'
#   .\scripts\dev\run_free_gates.ps1                    # gegen den laufenden Verbund
#   .\scripts\dev\run_free_gates.ps1 -Reset             # Verbund vorher frisch (Schnappschuss, sonst kalt)
#   .\scripts\dev\run_free_gates.ps1 -Reset -Parallel   # zwei Verbuende parallel (schnellster Komplettlauf)
#   .\scripts\dev\run_free_gates.ps1 -Reset -Cold       # vorher abbauen, dann kalt installieren (Install-Kern geaendert)
# Exit-Code = Anzahl roter Suiten (0 = alles gruen). Logs: $env:TEMP\free_gate_<N8NTEST_CONTAINER>_<suite>.log
# (je Container benannt: den TEMP-Ordner teilen alle Sessions desselben Windows-Nutzers).
# Sperre je Container (scripts/lib/container_lock.ps1): ein zweiter Lauf auf denselben Containern bricht ab, Kind-Laeufe nutzen sie mit.
#   .\scripts\dev\run_free_gates.ps1 -Suites mr_estate,hitl_gate   # nur diese Substrat-Suiten, ohne db_test (mit -Reset frisches Substrat)
#   .\scripts\dev\run_free_gates.ps1 -Suites backup              # ein Name ohne _<n> faehrt alle Teile backup_<n> (ausser OnRequest)
# -Child / -ResultFile sind intern (Kind-Prozess eines -Parallel-Laufs, je Stueck ein Job in .github/workflows/free-gates.yml).
#   Ein Kind schreibt Minuten und SKIP-Zeilen je Suite ins Log und, in GitHub Actions, in die Job-Zusammenfassung.
# -ListPlan gibt die Suiten aus, die dieser Aufruf fahren wuerde (Selbsttest: scripts/dev/run_free_gates_filter_test.ps1).
# -ListSuites gibt die Substrat-Suiten als JSON aus: jede Suite einmal (Selbsttest-Grundlage).
# -ListScripts gibt je Suite ihr Treiber-Skript aus ([{Suite, Script}], fuer scripts/lib/ci_suite_paths.ps1).
# -ListJobs gibt die CI-Jobs als JSON aus (Stuecke der Gruppen, Trennmarke `|`): daraus baut free-gates.yml seine Matrix; eine neue
#   Suite muss in einer Gruppe stehen und fehlt dort darum nie still.
#   Mit -Suites nur die Jobs, die eine dieser Suiten tragen, gekuerzt auf sie (Handstart mit Auswahl).
# =====================================================================================================
param(
    [switch]$Reset,
    [switch]$Cold,
    [switch]$Parallel,
    [switch]$Child,
    [string[]]$Suites,
    [string]$ResultFile,
    [switch]$ListSuites,
    [switch]$ListJobs,
    [switch]$ListPlan,
    [switch]$ListScripts,
    [double]$ChunkBudgetMin
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
Set-Location $RepoRoot
# Ueber pwsh -File kommt eine Liste als ein String an ("a,b,c") -> aufteilen (Muster mock_route_test -WriteTools).
$Suites = @($Suites | ForEach-Object { $_ -split ',' } | ForEach-Object { $_.Trim() } | Where-Object { $_ })

. (Join-Path $RepoRoot 'scripts\lib\test_stack.ps1')
. (Join-Path $RepoRoot 'scripts\lib\substrate_reservations.ps1')
# Eigene Container sind Pflicht (Root-CLAUDE.md *Scripts*): ohne die Variablen liefe alles gegen die geteilten
# Defaults und risse fremde Substrate ab.
$missing = @('N8NTEST_CONTAINER', 'N8NTEST_PORT', 'N8NTEST_STACK_PORTS', 'DBTEST_CONTAINER', 'DBTEST_PG_PORT') |
    Where-Object { [string]::IsNullOrEmpty([Environment]::GetEnvironmentVariable($_)) }
if ($missing -and -not ($ListSuites -or $ListJobs -or $ListScripts)) { throw "Eigene Test-Container setzen, fehlt: $($missing -join ', ') (siehe Usage im Skript-Kopf)." }

# --- Die Substrat-Suiten (Reihenfolge = Laufreihenfolge je Gruppe) ------------------------------------------------
$Gates = [ordered]@{
    # Min = Richtwert der reinen Pruefzeit in Minuten: die Zeile "| <suite> | <Minuten> | ..." der Job-Zusammenfassung eines Kind-Laufs
    # (Invoke-Gate misst von Suite-Start bis -Ende), Mittel der vollen gruenen free-gates-Laeufe 46899540838 und 46879029414.
    # Nicht enthalten ist die Ruestzeit des Jobs (Checkout, Abbilder laden, Verbund einspielen, Attrappen: 1,3 bis 2,2 Min, Median 1,7): die Jobdauer liegt darum darueber (real_ingress_3: 6,9 Min Suite, 8,9 Min Job).
    # Nur fuer den Schnitt der CI-Stuecke unten; die echte Dauer misst der Schluss-Job job-budget (scripts/ci_job_budget.ps1).
    release_fetch = @{ Min = 0.1; Script = 'scripts\dev\release_fetch_test.ps1' }   # Release-Download gegen Mock-GitHub (nur Container)
    reachability  = @{ Min = 0.4; Script = 'scripts\dev\reachability_test.ps1' }   # Geraete-Erreichbarkeit IPv4/IPv6 gegen Mock (nur Container)
    # runtime: Docker-Naht des Installers, Antwort-Datei, Telegram-Pruefung (nur Container); Teil 2 = Rueckweg-Faelle. Min aus dem Lauf 51962458767
    # (ungeteilt rund 9 Min) nach der lokal gemessenen Zeit verteilt, nach dem ersten geteilten Lauf messen.
    runtime_1     = @{ Min = 4.0; Script = 'scripts\dev\runtime_test.ps1'; Params = @{ Part = '1' } }
    runtime_2     = @{ Min = 5.0; Script = 'scripts\dev\runtime_test.ps1'; Params = @{ Part = '2' } }
    # Suiten mit Endung _<n> sind Teile einer Suite (je ein CI-Job auf eigenem Substrat, lokal nacheinander); zusammen jeder Fall
    # eines Laufs ohne Teil (Faelle, die die Ausgaben pruefen, je Teil). -Suites <name> faehrt alle Teile.
    # backup: Abschnitte von tests/backup/cases.sh (1 E, 2 R, 3 P, 4 + 9 V, 5 S B, 6 N, 7 K U, 8 F, 10 M; Abhaengigkeiten dort).
    backup_1      = @{ Min = 1.5; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '1' } }   # Notfallblatt + Schluessel-Uebernahme gegen das echte PostgreSQL (nur Container)
    backup_2      = @{ Min = 4.4; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '2' } }
    backup_3      = @{ Min = 1.5; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '3' } }
    backup_4      = @{ Min = 4.8; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '4' } }
    backup_9      = @{ Min = 2.6; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '9' } }
    backup_5      = @{ Min = 2.7; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '5' } }
    backup_6      = @{ Min = 4.7; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '6' } }
    backup_7      = @{ Min = 3.0; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '7' } }
    backup_8      = @{ Min = 2.0; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '8' } }   # Min geschaetzt (eine volle Wiederherstellung), nach dem ersten Lauf messen
    backup_10     = @{ Min = 4.0; Script = 'scripts\dev\backup_test.ps1'; Params = @{ Part = '10' } }   # Min geschaetzt (zwei volle Wiederherstellungen), nach dem ersten Lauf messen
    n8n_patch     = @{ Min = 0.1; Script = 'scripts\dev\n8n_patch_test.ps1' }   # n8n-Korrektur Bestaetigungs-Karten gegen das installierte n8n (nur Container)
    infra        = @{ Min = 4.6; Script = 'scripts\infra_test.ps1' }   # gemessen 0,6 ohne die Faelle zum Dienst kern; mit ihnen geschaetzt, nach dem ersten Lauf messen
    # twin_<Paket>: derselbe Auftrag unter n8n und im Dienst kern. Die Teile bildet Get-TwinPlan (scripts/lib/twin_run.ps1) nach geschaetzter Dauer; Min = Summe der
    # gemessenen Durchgaenge plus 0,5 fuer Umschalten und Aufwaermen. So viele Teile, dass jeder samt Ruestzeit (rund 2 min) unter 5 min bleibt.
    # OnRequest: laeuft nur, wenn -Suites es mit Nummer nennt. Alle Faelle der Finanzen braucht nur die Umstellung, sonst reichen die vier Teile: In sie faellt,
    # weil die laengsten Faelle zuerst verteilt werden, auch der Fall mit den eingebauten Fehlern und der mit Ablauf.
    twin_career_1 = @{ Min = 2.4; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'career'; Shard = '1/6' } }
    twin_career_2 = @{ Min = 2.1; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'career'; Shard = '2/6' } }
    twin_career_3 = @{ Min = 2.2; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'career'; Shard = '3/6' } }
    twin_career_4 = @{ Min = 2.4; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'career'; Shard = '4/6' } }
    twin_career_5 = @{ Min = 2.8; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'career'; Shard = '5/6' } }
    twin_career_6 = @{ Min = 2.6; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'career'; Shard = '6/6' } }
    # Uebrige Bereiche: Min geschaetzt, nach dem ersten Lauf messen.
    twin_paperless_1 = @{ Min = 1.6; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'paperless'; Shard = '1/1' } }
    twin_core_1 = @{ Min = 4.3; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'core'; Shard = '1/4' } }
    twin_core_2 = @{ Min = 4.3; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'core'; Shard = '2/4' } }
    twin_core_3 = @{ Min = 4.3; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'core'; Shard = '3/4' } }
    twin_core_4 = @{ Min = 4.3; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'core'; Shard = '4/4' } }
    twin_estate_1 = @{ Min = 3.4; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'estate'; Shard = '1/4' } }
    twin_estate_2 = @{ Min = 3.4; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'estate'; Shard = '2/4' } }
    twin_estate_3 = @{ Min = 3.4; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'estate'; Shard = '3/4' } }
    twin_estate_4 = @{ Min = 3.4; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'estate'; Shard = '4/4' } }
    twin_finance_1 = @{ Min = 5.0; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '1/28' } }
    twin_finance_2 = @{ Min = 5.0; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '2/28' } }
    twin_finance_3 = @{ Min = 5.0; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '3/28' } }
    twin_finance_4 = @{ Min = 5.0; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '4/28' } }
    twin_finance_5 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '5/28' } }
    twin_finance_6 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '6/28' } }
    twin_finance_7 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '7/28' } }
    twin_finance_8 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '8/28' } }
    twin_finance_9 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '9/28' } }
    twin_finance_10 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '10/28' } }
    twin_finance_11 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '11/28' } }
    twin_finance_12 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '12/28' } }
    twin_finance_13 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '13/28' } }
    twin_finance_14 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '14/28' } }
    twin_finance_15 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '15/28' } }
    twin_finance_16 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '16/28' } }
    twin_finance_17 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '17/28' } }
    twin_finance_18 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '18/28' } }
    twin_finance_19 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '19/28' } }
    twin_finance_20 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '20/28' } }
    twin_finance_21 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '21/28' } }
    twin_finance_22 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '22/28' } }
    twin_finance_23 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '23/28' } }
    twin_finance_24 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '24/28' } }
    twin_finance_25 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '25/28' } }
    twin_finance_26 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '26/28' } }
    twin_finance_27 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '27/28' } }
    twin_finance_28 = @{ Min = 5.0; OnRequest = $true; Script = 'scripts\infra_test.ps1'; Params = @{ Twin = 'finance'; Shard = '28/28' } }
    hitl_gate     = @{ Min = 5.0; Script = 'scripts\dev\hitl_gate_test.ps1' }
    hitl_card     = @{ Min = 5.0; Script = 'scripts\dev\hitl_card_test.ps1' }   # Karten als Bild und ihr Schutz; Min geschaetzt, nach dem ersten Lauf messen
    cron_text_1   = @{ Min = 2.0; Script = 'scripts\dev\cron_text_test.ps1'; Params = @{ Shard = '1/2' } }   # Datums-Paritaet nur hier
    cron_text_2   = @{ Min = 3.4; Script = 'scripts\dev\cron_text_test.ps1'; Params = @{ Shard = '2/2' } }
    bot_menu      = @{ Min = 0.8; Script = 'scripts\dev\bot_menu_test.ps1' }
    bot_profile_photo = @{ Min = 0.2; Script = 'scripts\dev\bot_profile_photo_test.ps1' }   # Bot-Profilbild gegen Mock-Telegram (nur Container)
    app_endpoint  = @{ Min = 0.1; Script = 'scripts\dev\app_endpoint_test.ps1' }   # Mini-App-Eingang (HTTP, initData, CORS)
    update_chat   = @{ Min = 3.1; Script = 'scripts\dev\update_chat_test.ps1' }   # Update im Chat gegen Mock-GitHub + Mock-Telegram
    llm_gateway   = @{ Min = 0.9; Script = 'scripts\dev\llm_gateway_test.ps1' }
    # Mock-Routing je Agent-Ziel (Default-Erkennung tool_* deckt alle Write-Tools; -WriteTools wuerde nur verengen). Die festen
    # Zusatzfaelle von mock_route_test laufen nur im Teil 1.
    mr_orch_1     = @{ Min = 3.1; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ Shard = '1/3' } }
    mr_orch_2     = @{ Min = 1.7; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ Shard = '2/3' } }
    mr_orch_3     = @{ Min = 1.9; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ Shard = '3/3' } }
    mr_finance_1  = @{ Min = 1.5; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.finance'; WebhookPath = 'finance-test'; CasesFile = 'tests\agent\finance\finance_cases.json'; Shard = '1/2' } }
    mr_finance_2  = @{ Min = 2.2; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.finance'; WebhookPath = 'finance-test'; CasesFile = 'tests\agent\finance\finance_cases.json'; Shard = '2/2' } }
    mr_advisor    = @{ Min = 1.6; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.finance_advisor'; WebhookPath = 'advisor-test'; CasesFile = 'tests\agent\finance\advisor_cases.json' } }
    mr_guide      = @{ Min = 0.2; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.guide'; WebhookPath = 'guide-test'; CasesFile = 'tests\agent\core\guide_cases.json' } }
    mr_monitor    = @{ Min = 0.2; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.monitor'; WebhookPath = 'monitor-test'; CasesFile = 'tests\agent\core\monitor_cases.json' } }
    mr_career     = @{ Min = 0.2; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.career_advisor'; WebhookPath = 'career-test'; CasesFile = 'tests\agent\career\career_cases.json' } }
    mr_estate     = @{ Min = 0.7; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.estate_advisor'; WebhookPath = 'estate-test'; CasesFile = 'tests\agent\estate\estate_cases.json' } }
    mr_paperless  = @{ Min = 0.1; Script = 'scripts\dev\mock_route_test.ps1'; Params = @{ TargetWorkflow = 'agent.paperless_assistant'; WebhookPath = 'paperless-test'; CasesFile = 'tests\agent\paperless\paperless_cases.json'; AgentNode = 'Document Agent' } }
    # real_ingress: fuenf Teile, weil zwei Faelle allein rund 2,5 Min brauchen (ri116, ri132) und das Teil mit ihnen unter der Grenze bleiben
    # muss. Min der Teile aus den Fall-Zeiten der frueheren drei Teile gerechnet (Select-TestShard teilt nach Fallzahl); nach dem ersten
    # Lauf mit fuenf Teilen aus der Job-Zusammenfassung nachziehen.
    real_ingress_1  = @{ Min = 1.4; Script = 'scripts\dev\real_ingress_test.ps1'; Params = @{ Shard = '1/5' } }
    real_ingress_2  = @{ Min = 1.0; Script = 'scripts\dev\real_ingress_test.ps1'; Params = @{ Shard = '2/5' } }
    real_ingress_3  = @{ Min = 1.9; Script = 'scripts\dev\real_ingress_test.ps1'; Params = @{ Shard = '3/5' } }
    real_ingress_4  = @{ Min = 4.6; Script = 'scripts\dev\real_ingress_test.ps1'; Params = @{ Shard = '4/5' } }
    real_ingress_5  = @{ Min = 3.0; Script = 'scripts\dev\real_ingress_test.ps1'; Params = @{ Shard = '5/5' } }
    plan_rollout  = @{ Min = 1.4; Script = 'scripts\dev\plan_rollout_test.ps1' }   # Gefuehrte Abfolge am Laufende gegen die Mocks
    monitor_probe = @{ Min = 1.5; Script = 'scripts\dev\monitor_probe_test.ps1' }   # Waechter-Heartbeat Ende-zu-Ende gegen die Mocks
    conversation_1  = @{ Min = 3.1; Script = 'scripts\conversation_test.ps1'; Params = @{ Shard = '1/2' } }
    conversation_2  = @{ Min = 1.9; Script = 'scripts\conversation_test.ps1'; Params = @{ Shard = '2/2' } }   # Ablauf-Faelle ueber den echten Eingang samt Laien-Messung (Mock-Modell)
}
# Gruppen fuer -Parallel: je ein Substrat, nach Dauer verteilt.
# '|' schneidet die Gruppen in die CI-Jobs (free-gates.yml, -ListJobs): je Stueck ein Runner mit eigenem Substrat. Stuecke statt
# freier Buendel, weil jedes Stueck dann ein Ausschnitt einer Reihenfolge ist, die lokal schon auf einem Substrat laeuft. Ein Stueck
# bleibt klein (Summe der Richtwerte Min <= $ChunkBudgetMin, Pruefung unten): die Ruestzeit je Job ist mit dem eingespielten Verbund
# (free-gates.yml stack-seed) kurz, und ein langes Stueck bestimmt allein die Wanduhr des Laufs.
$GroupA = @('infra', '|', 'twin_career_1', '|', 'twin_career_2', '|', 'twin_career_3', '|', 'twin_career_4', '|', 'twin_career_5', '|', 'twin_career_6', '|',
    'twin_paperless_1', '|', 'twin_core_1', '|', 'twin_core_2', '|', 'twin_core_3', '|', 'twin_core_4', '|', 'twin_estate_1', '|', 'twin_estate_2', '|', 'twin_estate_3', '|', 'twin_estate_4', '|', 'twin_finance_1', '|',
    'twin_finance_2', '|', 'twin_finance_3', '|', 'twin_finance_4', '|', 'twin_finance_5', '|', 'twin_finance_6', '|', 'twin_finance_7', '|',
    'twin_finance_8', '|', 'twin_finance_9', '|', 'twin_finance_10', '|', 'twin_finance_11', '|', 'twin_finance_12', '|', 'twin_finance_13', '|',
    'twin_finance_14', '|', 'twin_finance_15', '|', 'twin_finance_16', '|', 'twin_finance_17', '|', 'twin_finance_18', '|', 'twin_finance_19', '|',
    'twin_finance_20', '|', 'twin_finance_21', '|', 'twin_finance_22', '|', 'twin_finance_23', '|', 'twin_finance_24', '|', 'twin_finance_25', '|', 'twin_finance_26', '|', 'twin_finance_27', '|', 'twin_finance_28', '|',
            'cron_text_1', '|', 'cron_text_2', '|', 'bot_menu', 'update_chat', '|', 'llm_gateway', 'mr_finance_1', '|', 'mr_finance_2', 'mr_advisor',
            'mr_guide', 'mr_monitor', 'mr_career', 'mr_paperless')
$GroupB = @('release_fetch', 'reachability', 'backup_1', '|', 'backup_2', '|', 'backup_3', '|', 'backup_4', '|', 'backup_9', '|', 'runtime_1', '|', 'runtime_2', '|',
            'backup_5', '|', 'backup_6', '|', 'backup_7', 'backup_8', '|', 'backup_10', 'n8n_patch', 'bot_profile_photo', '|', 'hitl_gate', '|', 'hitl_card', '|', 'mr_estate',
            'mr_orch_1', '|', 'mr_orch_2', '|', 'mr_orch_3', '|', 'real_ingress_1', 'real_ingress_2', 'real_ingress_3', '|', 'real_ingress_4', '|', 'real_ingress_5', '|',
            'app_endpoint', 'monitor_probe', 'plan_rollout', '|', 'conversation_1', '|', 'conversation_2')
# Obergrenze je Stueck in Minuten reiner Pruefzeit (Summe Min): mit der gemessenen Ruestzeit (1,3 bis 2,2 Min je Job) bleibt jeder Job unter der Sperr-Grenze von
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
# Teile einer Suite (Params.Shard 'k/n'): Suiten mit gleichem Treiber und gleichen uebrigen Params sind eine Familie; sie tragen dasselbe n
# und jedes k von 1 bis n genau einmal, sonst liefe ein Fall zweimal oder keinmal. Rueckgabe: Liste der Befunde (leer = in Ordnung).
function Get-ShardPartProblems([System.Collections.IDictionary]$Table) {
    $fam = [ordered]@{}
    foreach ($name in $Table.Keys) {
        $p = $Table[$name].Params
        if (-not $p -or -not $p.Contains('Shard')) { continue }
        $keys = [string[]]@($p.Keys | Where-Object { $_ -ne 'Shard' }); [array]::Sort($keys, [StringComparer]::Ordinal)
        $id = "$($Table[$name].Script)" + ' ' + (($keys | ForEach-Object { "$_=$($p[$_])" }) -join ' ')
        if (-not $fam.Contains($id)) { $fam[$id] = New-Object System.Collections.Generic.List[object] }
        $fam[$id].Add([pscustomobject]@{ Name = $name; Shard = [string]$p.Shard })
    }
    foreach ($id in $fam.Keys) {
        $who = ($fam[$id] | ForEach-Object { $_.Name }) -join ','
        $kn = @()
        foreach ($m in $fam[$id]) {
            if ($m.Shard -notmatch '^([1-9][0-9]*)/([1-9][0-9]*)$' -or [int]$Matches[1] -gt [int]$Matches[2]) { "Teil $($m.Name): Shard '$($m.Shard)' ungueltig (k/n mit 1 <= k <= n)"; continue }
            $kn += [pscustomobject]@{ K = [int]$Matches[1]; N = [int]$Matches[2] }
        }
        if (-not $kn.Count) { continue }
        $ns = @($kn | ForEach-Object { $_.N } | Sort-Object -Unique)
        if ($ns.Count -gt 1) { "Teile $who haben verschiedene Teilzahlen ($($ns -join ', ')): jeder Teil braucht dasselbe n"; continue }
        foreach ($k in 1..$ns[0]) {
            $c = @($kn | Where-Object { $_.K -eq $k }).Count
            if ($c -eq 0) { "Teile ${who}: Teil $k/$($ns[0]) fehlt, seine Faelle liefen nie" }
            elseif ($c -gt 1) { "Teile ${who}: Teil $k/$($ns[0]) kommt ${c}-mal vor, seine Faelle liefen mehrfach" }
        }
    }
}
$shardProblems = @(Get-ShardPartProblems $Gates)
if ($shardProblems) { throw "run_free_gates: Fall-Teile unvollstaendig oder uneinheitlich (jeder Fall muss genau einmal laufen): $($shardProblems -join '; ')" }
$GroupA = @($GroupA | Where-Object { $_ -ne '|' }); $GroupB = @($GroupB | Where-Object { $_ -ne '|' })
$Always = @($Gates.Keys | Where-Object { -not $Gates[$_].OnRequest })
# -Suites <name> ohne eigene Suite, aber mit Teilen <name>_<n>: alle Teile in Reihenfolge, die von selbst laufen.
$Suites = @(foreach ($s in $Suites) {
    $parts = @($Always | Where-Object { $_ -match ('^' + [regex]::Escape($s) + '_[0-9]+$') })
    if ($Gates.Contains($s) -or -not $parts) { $s } else { $parts }
})
$unknown = @($GroupA + $GroupB + $Suites | Where-Object { -not $Gates.Contains($_) })
if ($unknown) { throw "Unbekannte Suite(n): $($unknown -join ', ')" }
$twice = @($GroupA + $GroupB | Group-Object | Where-Object { $_.Count -gt 1 } | ForEach-Object { $_.Name })
$absent = @($Gates.Keys | Where-Object { $_ -notin ($GroupA + $GroupB) })
if ($twice -or $absent) { throw "run_free_gates: jede Suite muss in genau einer Gruppe stehen (`$GroupA/`$GroupB). Doppelt: $($twice -join ', '); fehlt: $($absent -join ', ')" }
$GroupA = @($GroupA | Where-Object { $_ -in $Always }); $GroupB = @($GroupB | Where-Object { $_ -in $Always })
if ($ListSuites) { ConvertTo-Json -InputObject @($Gates.Keys) -Compress; exit 0 }
# Je CI-Job ein Eintrag "suite,suite,..." (Reihenfolge = Laufreihenfolge); free-gates.yml reicht ihn an -Suites weiter. Mit -Suites
# (Handstart mit Auswahl) nur die Jobs, die eine gewaehlte Suite tragen, gekuerzt auf diese; die Stuecke bleiben Ausschnitte.
if ($ListJobs) {
    $out = foreach ($j in $Jobs) {
        $keep = @(if ($Suites.Count) { $j | Where-Object { $_ -in $Suites } } else { $j | Where-Object { $_ -in $Always } })
        if ($keep.Count) { $keep -join ',' }
    }
    ConvertTo-Json -InputObject @($out) -Compress; exit 0
}
# Ein -Suites-Filter im normalen Lauf (ohne -Child/-Parallel) faehrt nur diese Suiten und kein db_test; -Parallel verteilt
# immer alle Suiten, ein Filter dazu waere still wirkungslos -> Fehler statt Ignorieren.
if ($Parallel -and $Suites.Count -gt 0 -and -not $Child) { throw '-Suites und -Parallel schliessen sich aus (Parallel verteilt immer alle Suiten).' }
$Filtered = ($Suites.Count -gt 0 -and -not $Child)
$Planned = if ($Filtered) { @($Suites) } else { $Always }
if ($ListPlan) { ConvertTo-Json -InputObject @($Planned) -Compress; exit 0 }
if ($ListScripts) { ConvertTo-Json -InputObject @($Gates.Keys | ForEach-Object { [ordered]@{ Suite = $_; Script = $Gates[$_].Script } }) -Compress; exit 0 }
# Vor der Sperre: ein Abbruch hier liesse sonst die Sperrdatei liegen.
$ranges = if ($Parallel -and -not $Child) { Split-StackPortRange $env:N8NTEST_STACK_PORTS ([int]$env:N8NTEST_PORT) } else { @($null, $null) }
. (Join-Path $RepoRoot 'scripts\lib\local_runs.ps1')
Assert-LocalFullRunAllowed -What 'run_free_gates'   # voller Lauf: auf GitHub; die -List*-Ausgaben oben bleiben lokal frei

# Vorab-Pruefung: ein frischer Worktree hat keine .env (gitignored). Ohne sie wuerden Substrat-Aufbau und fast jede Suite
# einzeln rot (TEST_HARNESS_SECRET fehlt) -- eine klare Meldung vorn ersetzt die vielen roten Suiten. In CI legt new_ci_env.ps1 sie an.
if (-not $Child -and -not (Test-Path (Join-Path $RepoRoot '.env'))) {
    throw ".env fehlt in $RepoRoot (frischer Worktree?). Aus dem Haupt-Checkout kopieren (Copy-Item <Haupt-Checkout>\.env $RepoRoot\.env) oder scripts\dev\new_ci_env.ps1 nutzen; Keys siehe .env.example."
}

# Sperre je Container gegen parallele Laeufe (ein git push waehrend des Skripts: Pre-Push-db_test und infra-softcheck
# kollidierten mit den Suiten). Suiten per & laufen im selben Prozess, Kind-Prozesse (-Parallel) erben die Sperre; ein -Child als
# eigener CI-Job nimmt sie selbst. Mit -Parallel haelt der Eltern-Lauf auch das zweite Substrat.
. (Join-Path $RepoRoot 'scripts\lib\container_lock.ps1')
$lockN8n = if ($env:N8NTEST_CONTAINER) { $env:N8NTEST_CONTAINER } else { 'lifeagents-n8ntest' }
$lockNames = @($lockN8n, $(if ($env:DBTEST_CONTAINER) { $env:DBTEST_CONTAINER } else { 'lifeagents-dbtest' }))
if ($Parallel -and -not $Child) { $lockNames += "$lockN8n-b" }
foreach ($n in $lockNames) { Enter-TestContainerLock $n -Purpose 'run_free_gates.ps1' }

$results = New-Object System.Collections.Generic.List[object]
function Invoke-Gate {
    param([string]$Name, [string]$Script, [hashtable]$Params = @{})
    $log = Join-Path $env:TEMP "free_gate_$($env:N8NTEST_CONTAINER)_$Name.log"
    Write-Host ("==> {0,-12} {1}" -f $Name, $Script) -ForegroundColor Cyan
    $start = Get-Date
    $prevEAP = $ErrorActionPreference; $ErrorActionPreference = 'Continue'   # die Suiten laufen im selben Prozess und erben das: ein Fehler in einer Suite bricht den Sammellauf nicht ab
    # In der CI zusaetzlich ins Job-Protokoll: GitHub stempelt jede Zeile mit der Uhrzeit, daraus kommt die Dauer je Fall
    # (Grundlage fuer die Fall-Teile <suite>_<n>). Lokal nur die Datei, die Konsole bleibt die Zusammenfassung.
    try {
        if ($env:GITHUB_ACTIONS -eq 'true') { & (Join-Path $RepoRoot $Script) @Params *>&1 | Tee-Object -FilePath $log | Out-Host }
        else { & (Join-Path $RepoRoot $Script) @Params *> $log }
        $code = $LASTEXITCODE
    }
    # Ohne -Encoding: der Anhang nimmt dieselbe Standard-Kodierung wie `*>` (UTF-8); gemischt waere der Grund unlesbar.
    catch { $_ | Out-File -FilePath $log -Append; $code = 99 }
    finally { $ErrorActionPreference = $prevEAP }
    if ($null -eq $code) { $code = 0 }
    $summary = (Select-String -Path $log -Pattern 'bestanden|FAIL' -ErrorAction SilentlyContinue | Select-Object -Last 1).Line
    $results.Add([pscustomobject]@{ Suite = $Name; Substrat = $env:N8NTEST_CONTAINER; Ok = ($code -eq 0); Exit = $code
                                    Minuten = [math]::Round(((Get-Date) - $start).TotalMinutes, 1); Ergebnis = "$summary".Trim() })
    $color = if ($code -eq 0) { 'Green' } else { 'Red' }
    Write-Host ("    exit={0}  {1}" -f $code, "$summary".Trim()) -ForegroundColor $color
}

# Substrat frisch aufbauen (Gate 'substrat'); $false = rot. -Cold heisst: vorher abbauen (der Bootstrap installiert
# dann kalt und legt einen neuen Schnappschuss an), -Reset allein spielt den Schnappschuss zurueck.
$BootScript = 'scripts\dev\bootstrap_test_stack.ps1'
function Invoke-SubstrateBoot {
    $boot = @{ Reset = $true }
    # Ein CI-Runner ist ein Wegwerf-Rechner: einen Schnappschuss spielte dort niemand zurueck (keine Suite setzt selbst zurueck).
    if ($Child -and $env:GITHUB_ACTIONS -eq 'true') { $boot['NoSnapshot'] = $true }
    if ($Cold) { Invoke-Gate 'abbau' $BootScript @{ Down = $true }; if (-not $results[-1].Ok) { return $false } }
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
    # SKIP-Zeilen je Suite (ein SKIP faellt in der Job-Zusammenfassung auf), case-sensitiv nur die Marken der Suiten
    # ('SKIP', 'uebersprungen'), nicht 'skipping' aus npm/docker; Aufbau und Attrappen zaehlen nicht.
    $md = @("### $($Suites -join ',')", '', '| Schritt | Minuten | ok | SKIP-Zeilen |', '|---|---|---|---|') + @($results | ForEach-Object {
        $log = Join-Path $env:TEMP "free_gate_$($env:N8NTEST_CONTAINER)_$($_.Suite).log"
        $skip = if ($_.Suite -match '^(substrat|abbau|mock_)' -or -not (Test-Path $log)) { '-' } else { @(Select-String -Path $log -Pattern 'SKIP|uebersprungen' -CaseSensitive).Count }
        "| $($_.Suite) | $($_.Minuten) | $($_.Ok) | $skip |" })
    $md | Write-Host
    if ($env:GITHUB_STEP_SUMMARY) { Add-Content -Path $env:GITHUB_STEP_SUMMARY -Value $md -Encoding utf8 }
    exit @($results | Where-Object { -not $_.Ok }).Count
}

if ($Parallel) {
    # Zweites Substrat: eigenes Projekt aus dem Namen/Port des ersten (nie geteilte Defaults), dazu die Spanne
    # des Kerns geteilt (Split-StackPortRange), damit die zwei Verbuende nie um einen Port konkurrieren.
    $b = "$($env:N8NTEST_CONTAINER)-b"; $bPort = [string]([int]$env:N8NTEST_PORT + 1)
    # Belegte Plaetze aller laufenden Verbuende (Get-RunningSubstrates).
    $others = @(Get-RunningSubstrates | ForEach-Object { $_.Name } | Where-Object { $_ -and $_ -ne $env:N8NTEST_CONTAINER -and $_ -ne $b })
    if ($others.Count -gt 0) {
        Exit-TestContainerLock $lockNames
        throw "-Parallel braucht beide Substrat-Plaetze, belegt: $($others -join ', ') -- seriell laufen lassen (ohne -Parallel) oder abwarten."
    }
    $ps = (Get-Process -Id $PID).Path
    $script = Join-Path $RepoRoot 'scripts\dev\run_free_gates.ps1'
    $children = @()
    # Das zweite Substrat ist nie "laufend" (am Ende abgebaut) -> immer frisch; das eigene nur mit -Reset.
    foreach ($spec in @(@{ C = $env:N8NTEST_CONTAINER; P = $env:N8NTEST_PORT; K = $ranges[0]; S = $GroupA; R = [bool]$Reset }, @{ C = $b; P = $bPort; K = $ranges[1]; S = $GroupB; R = $true })) {
        $res = Join-Path $env:TEMP "free_gates_$($spec.C)_results.json"; Remove-Item $res -Force -ErrorAction SilentlyContinue
        $out = Join-Path $env:TEMP "free_gates_$($spec.C)_child.log"
        # Start-Process verbindet -ArgumentList ungequotet mit Leerzeichen (auch in pwsh) -> Pfade selbst quoten (TEMP/Repo mit Leerzeichen).
        $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$script`"", '-Child', '-Suites', ($spec.S -join ','), '-ResultFile', "`"$res`"")
        if ($spec.R) { $argv += '-Reset' }; if ($Cold) { $argv += '-Cold' }
        $prevC = $env:N8NTEST_CONTAINER; $prevP = $env:N8NTEST_PORT; $prevK = $env:N8NTEST_STACK_PORTS
        $env:N8NTEST_CONTAINER = $spec.C; $env:N8NTEST_PORT = $spec.P   # vom Kind-Prozess geerbt
        $env:N8NTEST_STACK_PORTS = $spec.K
        $proc = Start-Process -FilePath $ps -ArgumentList ($argv -join ' ') -NoNewWindow -PassThru -RedirectStandardOutput $out -RedirectStandardError "$out.err"
        $env:N8NTEST_CONTAINER = $prevC; $env:N8NTEST_PORT = $prevP; $env:N8NTEST_STACK_PORTS = $prevK
        $children += @{ Proc = $proc; Result = $res; Container = $spec.C; Log = $out }
        Write-Host ("==> Kind {0} (Port {1}): {2}" -f $spec.C, $spec.P, ($spec.S -join ', ')) -ForegroundColor Cyan
        Start-Sleep -Seconds 5   # versetzt starten: zwei gleichzeitige Abbild-Bauten und docker run kollidieren sonst
    }
    Invoke-Gate 'db' 'scripts\db_test.ps1'   # derweil im Eltern-Prozess (eigener DB-Container)
    foreach ($c in $children) {
        $c.Proc.WaitForExit()
        if (Test-Path $c.Result) {
            $parsed = [System.IO.File]::ReadAllText($c.Result, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json
            foreach ($r in $parsed) { $results.Add($r) }
        } else {
            $results.Add([pscustomobject]@{ Suite = 'kind'; Substrat = $c.Container; Ok = $false; Exit = 99; Minuten = 0; Ergebnis = "kein Ergebnis -- Log: $($c.Log)" })
        }
    }
    # Zweites Substrat abbauen: sonst hielte es bis Session-Ende einen der zwei globalen Plaetze (Wait-SubstrateSlot anderer
    # Sessions liefe ins Parallel-Limit). Das eigene bleibt stehen (wie im seriellen Lauf, fuer Nachtests).
    $prevC = $env:N8NTEST_CONTAINER; $prevP = $env:N8NTEST_PORT; $prevK = $env:N8NTEST_STACK_PORTS
    $env:N8NTEST_CONTAINER = $b; $env:N8NTEST_PORT = $bPort; $env:N8NTEST_STACK_PORTS = $ranges[1]
    try { & (Join-Path $RepoRoot $BootScript) -Down | Out-Null }
    catch { Write-Host "Abbau $b fehlgeschlagen: $_ -- von Hand: $(Split-Path -Leaf $BootScript) -Down (N8NTEST_CONTAINER=$b)" -ForegroundColor Yellow }
    finally { $env:N8NTEST_CONTAINER = $prevC; $env:N8NTEST_PORT = $prevP; $env:N8NTEST_STACK_PORTS = $prevK }
} else {
    if ($Reset -and -not (Invoke-SubstrateBoot)) { Exit-TestContainerLock $lockNames; exit 1 }
    if (-not $Filtered) { Invoke-Gate 'db' 'scripts\db_test.ps1' }
    $Reset = $false   # Substrat steht -> Invoke-SubstrateSuites baut nicht erneut
    [void](Invoke-SubstrateSuites $Planned)
}

Exit-TestContainerLock $lockNames

# Vollstaendigkeit: jede Suite hat genau ein Ergebnis (ein fehlendes Kind-Ergebnis oder ein verschlucktes rotes darf nie
# als "alles gruen" durchgehen).
foreach ($n in $(if ($Filtered) { $Planned } else { $Always + 'db' })) {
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
