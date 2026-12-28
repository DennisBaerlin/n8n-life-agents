#Requires -Version 7.6
# Cross-Layer-Kontrakt-Lint: hartes Pre-Push-Gate.
#
# Der Feld-Kontrakt eines Write-Tools lebt in mehreren Schichten (fn-SQL, Tool-Trigger,
# Agent-InputSpec); Laufzeit-Tests sehen Drift erst spaet. Dieser Lint prueft die Schichten
# statisch gegeneinander, auf den getrackten Workflow-JSONs (robuster als PS1-Parsing), den
# fn-SQL-Dateien und den Paket-Manifesten:
#
#   (1) TOTE fn-REFERENZEN: jeder agent./core.fn_*-Aufruf in einem Workflow-JSON muss eine
#       definierte Function treffen (packages/*/db/migrations/R__fn_*.sql ODER CREATE FUNCTION in packages/*/db/**/*.sql).
#   (2) TOOL->fn PAYLOAD-KEYS: jeder Key im JSON.stringify({...})-queryReplacement eines Postgres-Nodes wird entweder in der Query
#       selbst (->>'key') oder in einer der aufgerufenen fn-Dateien gelesen. Einen nie gelesenen Key ignoriert Postgres still.
#   (3) AGENT->TOOL INPUTS: jeder Input, den ein toolWorkflow-/executeWorkflow-Node bindet,
#       ist im executeWorkflowTrigger des Ziel-Workflows deklariert; nicht deklarierte
#       Felder verwirft n8n still (Build-Gotcha "Neuer Tool-Input muss an ZWEI Stellen rein").
#   (4) $fromAI-HYGIENE: (a) ein $fromAI-Ausdruck, der nicht dem kanonischen Muster entspricht
#       (z. B. Apostroph in der Description -> "Unbalanced parentheses"), (b) *_id-Felder mit
#       Typ 'number' (LLM quotet IDs -> Schema-Reject; Gotcha: IDs immer als 'string').
#   (5) jsonb-STANDARD: queryReplacement, das nicht ={{ JSON.stringify({...}) }} ist, ist
#       Altlast (positionale Parameter -> Leer-Drop/Parameter-Shift-Klasse).
#   (6) SERVICE-ALIAS (D9/SC1): provides/consumes.services-Integritaet (jeder provides.services-Wert
#       trifft einen Workflow; consumes ⊆ provides) + Referenz-Scan der Build-Defs (jedes Nicht-Core-Paket
#       nutzt nur Aliase aus seiner consumes.services). Paket eines Defs = physischer Ort (packages/<pkg>/build/).
#       Scannt .ps1 (Tokens werden build-time aufgeloest).
#   (6b) CROSS-PACKAGE READS: consumes.reads (nicht core.*) braucht ein passendes provides.reads im Provider-Paket.
#   (7) CRON-ENABLE: jeder Schalter, den ein Gate liest, steht im Manifest (.config.cron_enable.<key>), und umgekehrt (ORPHAN).
#       Gates = die Postgres-Knoten der Workflows, die Nicht-Kommentar-Zeilen von provisioning/lib/*.sh (Host-Schalter) und
#       core.fn_reminder_allowed('<key>') in den R__-fns, die den Merker der Nachricht reservieren (Morgen-Nachricht).
#   (8) BACKUP-BLOCK-HYGIENE (arch-3 Obj 3 + M4): der manifest-`backup`-Block darf den
#       Backup-Key und Code-Seeds nie in ein Bundle ziehen. (8a) Schema `core` nie in einem backup-Block
#       (kein `core.<tabelle>` in full_tables/filtered_tables; kein schema_dump auf einem Paket, das Schema
#       core besitzt) -> sonst rutschte core.backup_key ins Bundle (der Restore-Schluessel selbst). (8b)
#       eine code-geseedete Tabelle (agent.ai_models/core.config) gehoert in kein Bundle -> der Installer
#       seedet sie neu; im Dump wuerde ein Restore Code mit altem Stand ueberschreiben (M4, --no-seed-Vertrag).
#   (9) CRON-CONTEXT-WRITE (M1): ein Cron schreibt nie agent.core_contexts, weder direkt (INSERT/UPDATE/DELETE) noch ueber eine fn,
#       die es transitiv tut. Einziger Schreibpfad ist die owner-gegatete Approve-fn (Orchestrator-Callback learn:ok).
#   (9b) CALLBACK-PREFIX-KOLLISION: ein Manifest-callback_handlers-Prefix doppelt keinen hartkodierten Switch-Arm (Ausnahme member_permeable).
#   (10) CONTEXT-SCOPE-PARITAET: facts-Context mit context_validators braucht context_scopes (bidirektional; ein Plan-Kontext mit advisors.*.plan_validate_fn gilt nicht als ORPHAN).
#   (11) ONBOARDING-PARITAET: provides.onboarding.agent <-> onboarding/sections.json (bidirektional, Core ausgenommen).
#   (12) CREDENTIALS-BLOCK (docs/package-contract.md §3.8): (a) Schema + type-/validator-Enum + env-Key-Bezeichner-
#       Pin (^[A-Z_][A-Z0-9_]*$ — der Name fliesst in eval/grep) + httpHeaderAuth=genau-1-env-Key,
#       (b) bidirektionale Paritaet manifest-credentials <-> __CRED_*__-Referenzen der Paket-Workflows
#       (Host-Map + Rollen-Konvention allowlisted), (c) NAHT-GUARD (kein Paket-Credential-Literal/-env-Key
#       im provisioning-Host-Code), (d) PROMPT-GATE-GUARD (Eingabe-Primitive nur sanktioniert,
#       jede read-Form mit /dev/tty-Redirect + ui_interactive/UNATTENDED-Gate-Asserts),
#       (e) CONFIG-FRAGE, (f) OWNER-ANZEIGE, (g) LAUFZEIT-FRAGE (s. die Bloecke unten).
#   (13) CLI-HELP-PARITAET (die CLI-Hilfe ist die eine Befehls-Referenz): je
#       Dispatcher (lifeagents.tpl/pkg_lifecycle/config_cli/household_cli/backup_cli) bidirektional
#       Verb-Arm <-> Help-Heredoc; Flags parse_args <-> usage() (provision.sh bidirektional). Selbst-Asserts bei
#       Extraktions-Drift.
#   (14) ADVISOR metric_key-NAMING (Pattern-Paritaet -> finance-Standard "schlicht"): ein alert-metric_key
#       in packages/<pkg>/db/migrations/R__fn_advisor_review.sql darf nie mit dem eigenen Domaenen-Praefix
#       '<pkg>_' beginnen -- die Domaene traegt bereits die core.notification_state.source-Spalte
#       ('advisor:<domain>[:pid]'), ein Praefix im Key ist redundant. Deckt beide Emit-Formen
#       (jsonb 'metric_key','...' + fn_staleness_alert('...')).
#   (15)/(16) FAKTEN-SCHICHT — s. die Bloecke unten.
#   (17) E2E-HOOK (docs/package-contract.md §6): jedes Nicht-Core-Paket mit eigenem Schema definiert den
#       Konventions-Hook <pkg>.fn_clear_e2e_data(text) (der Core-Dispatcher RAISEt sonst zur Laufzeit).
#   (18) MONITOR-METHODEN-BLOCK (docs/package-contract.md §3.9): monitor_acquisition_methods — Methoden-Name (Form, kein Builtin,
#       global eindeutig), acquire_fn/validate_fn im eigenen Schema und in den Paket-R__ definiert, label +
#       params_description nicht leer, keine Backticks/'${' (beides wird in Workflow-Texte gebacken).
#   (19) AGENTEN-ROUTING: provides.agents aller Manifeste inkl. core ueber die mit build.ps1 geteilte
#       Funktion scripts/build/lib/agent_routing.ps1 — Pflicht-router_description (kein Agent ausser orchestrator
#       ohne Routing-Wissen), agent.<x>-Verweise in Beschreibungen sind deklarierte Agenten, fallback_for
#       (Liste, erlaubte Art, nicht am orchestrator, je Art hoechstens ein Agent), runtime fehlt oder kern; mit kern liegt kein
#       eigener Ablauf des Pakets mehr in n8n (Ausnahmen: $KernStaysInN8n, provides.services). Selbst-Asserts.
#   (19b) ONBOARDING-REIHENFOLGE: die aus consumes abgeleitete Paket-Reihenfolge (Get-OnboardingPackageOrder, geteilt mit
#       build.ps1) laesst sich bilden (kein Zyklus). Selbst-Asserts (Konsument nach Lieferant, Tie-Break, Zyklus).
#   (20) UTF-8-PFLICHT BEI DB-ANLAGE: jede createdb / CREATE DATABASE / pg_createcluster / initdb-Anweisung
#       in provisioning/ + packages/ + scripts/ (Test-DBs = Prod-Paritaet) nennt UTF8 ausdruecklich — sonst erbt sie
#       die Systemsprache (Proxmox: LANG="C" -> SQL_ASCII). SQL-Anweisungen bis `;`, Shell mit `\`-Fortsetzung.
#       Selbst-Asserts.
#   (21) ECHTE UMLAUTE IN SICHTBAREN TEXTEN: nutzer-sichtbare Manifest-Felder (display_name,
#       summary, cron_labels.*, commands.list[].description, catalog.categories[].description, catalog.tail[].title/body,
#       config.*.*.summary), onboarding/sections.json-Labels und die SQL-String-Literale der R__-fns (ausserhalb von
#       Kommentaren; nur Literale mit Leerzeichen oder Grossbuchstabe = Text, nicht Identifier/Enum-Wert) tragen keine
#       Ersatzschreibweise (scripts/build/lib/umlaut.ps1 + umlaut_allowlist.json). Workflow-Texte prueft workflow_lint,
#       den Katalog locale_lint.
#   (22) JQ-BOOL-DEFAULT: kein `// true` in provisioning/scripts-Shell (ersetzt ein gesetztes false).
#   (25) PERSONA-STIL-PARITAET: je Persona aus personas.list (ausser neutral) genau ein '### <code>'-Abschnitt in
#       packages/core/contexts/persona_styles.md und umgekehrt.
#   (26) LLM-RECHNET-HINWEIS (Warnung): $fromAI-Descriptions mit Rechen-Verben (compute/calculate/convert/...) — das
#       Modell soll Roh-Werte liefern, die fn rechnet (.claude/rules/sql.md "Keine ableitbaren Spalten").
#   (27) ROHER DATUMS-CAST IM TOOL-SQL: kein Tool-Build (packages/*/build/workflows/**/*.ps1) castet ein Feld des
#       Tool-Payloads ($1::jsonb->>'k') direkt nach date — das Feld kann relativ sein ("yesterday"); aufloesen ueber
#       core.fn_resolve_date bzw. die Write-fn (core.fn_resolve_input_dates). Spiegel des DB-Guards
#       tests/db/finance/test_fn_relative_dates.sql fuer Inline-SQL. Selbst-Asserts.
#   (28)/(29) BERATER-INTERVIEW-KATALOG / MINI-APP-BILDSCHIRME — s. die Bloecke unten.
#   (30) EINE FRAGE JE ABSCHNITT: jede Mini-App-Bildschirm-fn nennt im Kopf je Abschnitt
#       „-- Abschnitt <Titel-Key>: Frage: …?“ (beidseitig gegen die Titel-Literale); Ausnahmeliste (Ratchet) leer.
#   (31) SPALTEN-SPICKZETTEL: packages/finance/build/workflows/view_hints.ps1 (die Liste in der postgres_select-
#       Description) == die Kopie zwischen view-hints:begin/end in tests/db/finance/test_view_column_hints.sql
#       (Mengengleichheit; der DB-Test prueft die Spalten gegen information_schema).
#   (32) BETRIEBSART-WRAPPER: rohe runuser/systemctl und jedes docker nur in provisioning/lib/runtime.sh, dort Docker nur
#       laut Positivliste (fester Projektname, nie prune/--all/ps -q ...). Lexer erkennt die Befehls-Stellung. Selbst-Asserts.
#       Einzige Ausnahme: provisioning/setup.sh (eigenstaendiges Asset ohne lib/) mit eigener, enger Positivliste.
#   (33) COMPOSE-PINS: compose.yml/master.Dockerfile per Digest, n8n, Postgres und Node = Pins aus provision.sh, mem_limit +
#       Label + Namens-Vorsatz je Dienst, externe Volumes = LA_STATE_VOLUMES, genau ein Patch-Mount je n8n-Korrektur (subpath <id>@<N8N_VERSION>), keiner ohne. Selbst-Asserts.
#   (34) RAND-PFADE: eine Liste oeffentlicher Pfade (common.sh LA_PUBLIC_PATHS) fuer CLI und Rand, keine zweite; Editor/Wizard aus
#       dem eigenen Namensraum gesperrt, `admin off` in jeder Caddy-Konfiguration. Selbst-Asserts.
#   (35) KNOPF-STUFE: ein Registry-Prefix bzw. eine Prompt-Art, die per Knopf ohne HITL-Gate schreibt (rsug, price_up), bleibt
#       an die Freigabe-Stufe (approval_matrix) der gekoppelten Einzel-Werkzeuge gebunden. Selbst-Asserts.
#   (36) WERKZEUG BRAUCHT TESTFALL: jedes Schreib-Werkzeug (approval_matrix oder fn mit WRITE-Tag) hat einen expected_tool-Fall in tests/agent; Ausnahmeliste scripts/build/tool_case_allowlist.json (Ratchet). Selbst-Asserts.
#   (37) APP-BEFEHLE EXISTIEREN: jeder `lifeagents <verb> <sub>` der Start-App (provisioning/desktop/**/*.rs) existiert im CLI-Dispatcher (lifeagents.tpl + *_cli.sh). Selbst-Asserts.
#   (38) WERKZEUG-EINGABEN STIMMEN: die Input-Zeile einer Tool-Description nennt genau die $fromAI-Felder. Selbst-Asserts.
#   (39) Telegram nur ueber die Helfer: Bot-API-URLs in provisioning/ nur in tg_api_curl/_tg_post; Ausnahmeliste scripts/build/telegram_direct_allowlist.json (Ratchet). Selbst-Asserts.
#   (40) Lese-Knoten ohne Zeile: ein Werkzeug-Lese-Knoten mit WHERE braucht alwaysOutputData (New-RequiredRowGate); Ausnahmeliste scripts/build/read_gate_allowlist.json (Ratchet). Selbst-Asserts.
#   (41) Pruef-fn ohne Registry: jede <pkg>.fn_validate_<x>(p_facts jsonb) ist im context_validators-Block oder als advisors.*.plan_validate_fn
#       ihres Manifests gebunden; ein Kontext hat nur eine der beiden Pruefungen;
#       Ausnahmeliste scripts/build/validator_registry_allowlist.json (Ratchet). Selbst-Asserts.
#   (42) Test-Zugaenge in CI: ein Workflow, der TEST_-Secrets oder das Environment install-test nennt, laeuft nur per
#       schedule/workflow_dispatch, liest Secrets nur im env: eines Schritts eines Jobs mit environment install-test,
#       ohne Sammel-Zugriff, Eingaben im Befehl, ungepinnte Actions oder Artefakte. Selbst-Asserts.
#   (43) LISTEN IM CHAT: chat_lists-Eintraege gueltig, Handler im eigenen Schema, Keys eindeutig (scripts/lib/contract_lint_chat_lists.ps1).
#   (44) KNOPF-AUSGANG: kein Knopf-Handler ersetzt den Text der getippten Nachricht (edit.text), Gegenprobe (scripts/lib/contract_lint_button_exit.ps1).
#   (45) PROMPT-ARTEN: prompt_kinds-Eintraege gueltig, answer_fn im eigenen Schema mit R__-Datei, on_reply resend|supersede, Art eindeutig (scripts/lib/contract_lint_manifest_fn.ps1).
#   (46) WECHSELKURS-ANBIETER: rate_providers-Block gueltig, rate_fn im eigenen Schema mit R__-Datei (scripts/lib/contract_lint_manifest_fn.ps1).
#   (47) VERTRAUENSGRENZE-SCHLUESSEL (Fortsetzung von (4)): kein $fromAI-Schluessel package/p_package/*_slug/*_person_id; (48) kein reset_*-Werkzeug; (49) kein docker prune und kein --all/-a beim Loeschen in scripts/ (Fortsetzung von (32)); alle in scripts/lib/contract_lint_gate.ps1.
#
# PAKETE IM DIENST KERN (Manifest "runtime": "kern"): (1), (7), (9), (12b), (12g), (27), (48) lesen packages/<pkg>/kern/.
#   Dort uebernehmen der Lader (provisioning/kern/src/loader.ts, rot in coverage.test.ts) (3), (6) und die Form der Felder aus (4), die Tests des
#   Dienstes (2) (keyWatch in tool_bench.ts), *_id und Identitaet aus (4), (47) (coverage.test.ts), (36) (twin_coverage.test.ts).
#   Ohne Nachfolger: (38), HANDOFF in (15).
#
# Gerichtete Checks (Payload SUBSET-OF fn-Reads), bewusst keine Gleichheit: fns lesen auch
# berechnete/aufgeloeste Keys, die kein Tool sendet. Umgekehrte Luecken (deklarierter
# Trigger-Input, den kein Aufrufer liefert) sind nur Warnung (mehrere Aufrufer, optionale Felder).
#
# Voraussetzungen: git im PATH (Repo-Wurzel per rev-parse, Dateilisten per ls-files); sonst nur der
# Quellbaum, kein Container, keine .env.
# Usage:  .\scripts\contract_lint.ps1 [-Verbose]
# -Verbose zeigt Warnungen auch dann, wenn Errors vorliegen.
# Exit-Code = Anzahl Errors (Warnungen zaehlen nicht).
param([switch]$Verbose)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$RepoRoot  = git -C $PSScriptRoot rev-parse --show-toplevel

$errors = New-Object System.Collections.Generic.List[string]
$warns  = New-Object System.Collections.Generic.List[string]

# ---------------------------------------------------------------
# Quellen laden
# ---------------------------------------------------------------
# Paket-bewusst: jedes Paket besitzt seine Workflows unter packages/<pkg>/workflows/.
$wfGlobs = @((Join-Path $RepoRoot 'packages\*\workflows\*.json'))
$wfFiles = Get-ChildItem $wfGlobs -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '_*' }
$workflows = @{}   # id -> @{ Name; Json; File }
$wfIdDupes = @()   # Check 16(d): dieselbe id in zwei Dateien (z. B. Rename ohne git mv) -> import:workflow nimmt eine still
foreach ($f in $wfFiles) {
    $j = [System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom) | ConvertFrom-Json
    if ($j.id -and $workflows.ContainsKey($j.id)) { $wfIdDupes += "$($j.id): $($workflows[$j.id].File) + $($f.Name)" }
    if ($j.id) { $workflows[$j.id] = @{ Name = $j.name; Json = $j; File = $f.Name; Package = $f.Directory.Parent.Name } }
}

# Bekannte Functions: eine Datei pro fn (packages/*/db/migrations/R__fn_*.sql, Flyway-Repeatable) +
# CREATE FUNCTION in allen packages/*/db/**/*.sql.
# fnBodies: nur fuer fns mit EIGENER Datei (1 fn = 1 Datei -> Datei-Inhalt = Read-Quelle).
# Key = fn_<name> (R__-Praefix abgestreift), damit fn-in-fn-Aufrufe (fn_x(…)) matchen.
$fnKnown  = New-Object System.Collections.Generic.HashSet[string]
$fnBodies = @{}
$rFnGlobs = @((Join-Path $RepoRoot 'packages\*\db\migrations\R__fn_*.sql'))
foreach ($f in (Get-ChildItem $rFnGlobs -File -ErrorAction SilentlyContinue)) {
    $name = [System.IO.Path]::GetFileNameWithoutExtension($f.Name) -replace '^R__', ''
    [void]$fnKnown.Add($name)
    $fnBodies[$name] = [System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom)
}
# CREATE FUNCTION in allen *.sql: packages/*/db/ rekursiv.
$sqlScanDirs = @(Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory -ErrorAction SilentlyContinue | ForEach-Object { Join-Path $_.FullName 'db' } | Where-Object { Test-Path $_ })
foreach ($f in (Get-ChildItem $sqlScanDirs -Recurse -Filter '*.sql' -ErrorAction SilentlyContinue)) {
    $sql = [System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom)
    foreach ($m in [regex]::Matches($sql, '(?im)CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+(?:[a-z0-9_]+)\.([a-z0-9_]+)')) {
        [void]$fnKnown.Add($m.Groups[1].Value)
    }
}

# Schema-Praefixe fuer die fn-Referenz- (1) und Cron-Context-Write-Regexes (9): Host-Schemas agent/core plus die
# manifest.schema der Domaenen-Pakete, sonst waeren deren fn-Aufrufe unsichtbar. Vorab, weil (1) im ersten Workflow-Loop laeuft.
$schemaSet = New-Object System.Collections.Generic.HashSet[string]
[void]$schemaSet.Add('agent'); [void]$schemaSet.Add('core')
foreach ($pdir in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory -ErrorAction SilentlyContinue)) {
    $mfPath = Join-Path $pdir.FullName 'manifest.json'
    if (Test-Path $mfPath) {
        $mfJson = [System.IO.File]::ReadAllText($mfPath, $Utf8NoBom) | ConvertFrom-Json
        if ($mfJson.schema) { [void]$schemaSet.Add([string]$mfJson.schema) }
    }
}
$schemaPrefixAlt = (@($schemaSet) -join '|')   # z. B. agent|core|finance|career
# Konkatenation (nicht String-Interpolation): PSScriptAnalyzer erkennt die $schemaPrefixAlt-Nutzung so verlaesslich.
$fnRefRe = '(?:' + $schemaPrefixAlt + ')\.(fn_[a-z0-9_]+)\s*\('

# ---------------------------------------------------------------
# Helper
# ---------------------------------------------------------------
# Top-Level-Keys aus dem Inneren von JSON.stringify({ ... }) extrahieren.
# Depth-/String-aware Scan: Werte sind JS-Ausdruecke (enthalten :, Klammern, Strings).
function Get-StringifyKey([string]$Inner) {
    $keys = @()
    $depth = 0; $inStr = $null; $token = ''
    for ($i = 0; $i -lt $Inner.Length; $i++) {
        $c = $Inner[$i]
        if ($inStr) {
            if ($c -eq '\') { $i++; continue }
            if ($c -eq $inStr) { $inStr = $null }
            continue
        }
        switch -regex ([string]$c) {
            "[`"'``]"   { $inStr = $c; $token = ''; continue }
            '[\(\[\{]'  { $depth++; $token = ''; continue }
            '[\)\]\}]'  { $depth--; $token = ''; continue }
        }
        if ($depth -gt 0) { continue }
        if ($c -eq ',') { $token = ''; continue }
        if ($c -eq ':') {
            $t = $token.Trim()
            if ($t -match '^[A-Za-z_][A-Za-z0-9_]*$') { $keys += $t }
            $token = ''
            continue
        }
        $token += $c
    }
    return $keys
}

# Alle in einem SQL-/Query-Text GELESENEN jsonb-Keys (Ueberapproximation ist ok: der Check ist
# gerichtet, mehr erkannte Reads koennen nur False-Negatives ergeben, nie False-Positives).
function Get-JsonbReadKey([string]$Text) {
    $r = New-Object System.Collections.Generic.HashSet[string]
    foreach ($m in [regex]::Matches($Text, "->>?\s*'([A-Za-z0-9_]+)'"))   { [void]$r.Add($m.Groups[1].Value) }
    foreach ($m in [regex]::Matches($Text, "\?\s*'([A-Za-z0-9_]+)'"))     { [void]$r.Add($m.Groups[1].Value) }
    return ,$r   # Komma-Operator: ein HashSet wird beim Return sonst enumeriert (auch unter pwsh 7)
}

# Reads eines SQL-Texts INKLUSIVE transitiv aufgerufener fn_*-Bodies (fn delegiert p oft an
# Helper-fns, z. B. fn_create_savings_goal -> fn_savings_rate_schedule). $null = nicht
# entscheidbar (eine beteiligte fn hat keine eigene Datei in packages/*/db/migrations/R__fn_*.sql).
function Get-TransitiveReadKey([string]$Text) {
    $reads = Get-JsonbReadKey $Text
    $visited = New-Object System.Collections.Generic.HashSet[string]
    $queue = New-Object System.Collections.Generic.Queue[string]
    foreach ($m in [regex]::Matches($Text, '\b(fn_[a-z0-9_]+)\s*\(')) { $queue.Enqueue($m.Groups[1].Value) }
    while ($queue.Count -gt 0) {
        $fn = $queue.Dequeue()
        if (-not $visited.Add($fn)) { continue }
        if (-not $fnBodies.ContainsKey($fn)) { return $null }   # Body unbekannt (init.sql/UI) -> Check ueberspringen
        $body = $fnBodies[$fn]
        # Dynamischer Payload-Forwarder (z. B. core.fn_dispatch_callback: EXECUTE format('... %s($1)', v_fn) USING p):
        # reicht das ganze jsonb an einen registry-aufgeloesten Handler weiter; welche Keys der liest, ist statisch nicht
        # entscheidbar (Handler-Name ist Daten) -> Check ueberspringen wie bei unbekanntem Body ($null).
        # Signal: dyn. `EXECUTE format(...)` + `USING p` (das Payload-jsonb heisst per Konvention exakt `p`;
        # \bp\b trifft `p_domain` o. Ae. nicht).
        if ($body -match 'EXECUTE\s+format\s*\(' -and $body -match '\bUSING\s+p\b') { return $null }
        $reads.UnionWith((Get-JsonbReadKey $body))
        foreach ($m in [regex]::Matches($body, '\b(fn_[a-z0-9_]+)\s*\(')) {
            if (-not $visited.Contains($m.Groups[1].Value)) { $queue.Enqueue($m.Groups[1].Value) }
        }
    }
    return ,$reads
}

# Paket-Tool-Service '<pkg>:<alias>' -> Objekt-Form-Spezifikation aus packages/<pkg>/manifest.json provides.services
# ({workflow, description, permission, inputs}) oder $null (fehlt / String-Form / kein Manifest). Gecacht.
$script:svcSpecCache = @{}
function Get-ServiceSpec([string]$Ref) {
    if ($script:svcSpecCache.ContainsKey($Ref)) { return $script:svcSpecCache[$Ref] }
    $spec = $null
    if ($Ref -match '^([a-z][a-z0-9_]*):([a-z][a-z0-9_]*)$') {
        $mfp = Join-Path $RepoRoot "packages\$($Matches[1])\manifest.json"
        $alias = $Matches[2]
        if (Test-Path $mfp) {
            $mj = [System.IO.File]::ReadAllText($mfp, $Utf8NoBom) | ConvertFrom-Json
            $s = if ($mj.provides -and $mj.provides.services) { $mj.provides.services.$alias } else { $null }
            if ($null -ne $s -and $s -isnot [string] -and $s.workflow) { $spec = $s }
        }
    }
    $script:svcSpecCache[$Ref] = $spec
    return $spec
}

function Get-TriggerInput($WfJson) {
    $trig = $WfJson.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.executeWorkflowTrigger' } | Select-Object -First 1
    if (-not $trig) { return $null }
    return @($trig.parameters.workflowInputs.values | ForEach-Object { $_.name })
}

# ---------------------------------------------------------------
# Checks je Workflow
# ---------------------------------------------------------------
# Caller-Abdeckung sammeln fuer die Reverse-Warnung: targetId -> Set gelieferter Input-Keys
$supplied = @{}
. (Join-Path $RepoRoot 'scripts\build\lib\agent_routing.ps1')
$kernAgents = @(Get-ChildItem (Join-Path $RepoRoot 'packages\*\kern\agents\*.ts') | ForEach-Object { "$($_.Directory.Parent.Parent.Name)/$($_.BaseName)" })

foreach ($id in $workflows.Keys) {
    $wf = $workflows[$id].Json
    $wfName = $workflows[$id].Name
    foreach ($n in $wf.nodes) {
        if ($n.type -eq 'n8n-nodes-base.stickyNote') { continue }

        # --- Postgres-Nodes: (1) tote fn-Refs, (2) Payload-Keys, (5) jsonb-Standard ---
        if ($n.type -in @('n8n-nodes-base.postgres', 'n8n-nodes-base.postgresTool')) {
            $query = "$($n.parameters.query)"
            foreach ($m in [regex]::Matches($query, $fnRefRe)) {
                $fn = $m.Groups[1].Value
                if (-not $fnKnown.Contains($fn)) {
                    $errors.Add("TOTE fn-REFERENZ: $wfName :: $($n.name) ruft '$fn' -- keine Definition in packages/*/db/ gefunden.")
                }
            }
            $qr = "$($n.parameters.options.queryReplacement)"
            if ($qr) {
                if ($qr -match '(?s)^=\{\{\s*JSON\.stringify\(\{(.*)\}\)\s*\}\}\s*$') {
                    $payloadKeys = Get-StringifyKey $Matches[1]
                    $reads = Get-TransitiveReadKey $query
                    if ($null -ne $reads) {
                        foreach ($k in $payloadKeys) {
                            if (-not $reads.Contains($k)) {
                                $errors.Add("UNGELESENER PAYLOAD-KEY: $wfName :: $($n.name) sendet '$k', aber weder Query noch aufgerufene fn (transitiv) liest ihn (still ignoriert).")
                            }
                        }
                    }
                } else {
                    $errors.Add("jsonb-STANDARD VERLETZT: $wfName :: $($n.name) hat queryReplacement, das kein ={{ JSON.stringify({...}) }} ist (positionale Parameter = Leer-Drop/Shift-Klasse).")
                }
            }
        }

        # --- Aufrufer-Nodes: (3) Inputs gegen Ziel-Trigger, (4) $fromAI-Hygiene ---
        $isToolWf = ($n.type -eq '@n8n/n8n-nodes-langchain.toolWorkflow')
        $isExecWf = ($n.type -eq 'n8n-nodes-base.executeWorkflow')
        if ($isToolWf -or $isExecWf) {
            $targetId = "$($n.parameters.workflowId.value)"
            $bind = $n.parameters.workflowInputs.value
            $bindKeys = @()
            if ($bind) { $bindKeys = @($bind.PSObject.Properties | ForEach-Object { $_.Name }) }

            # Vermittler-Kante: Das echte Ziel eines agent.sub_dispatch_agent-Aufrufs ist der Agent in workflow_id; der Ausdrucks-Aufruf im
            # Vermittler zeigt es nicht. Eine workflow_id als Ausdruck (Test-Eingang, Netz) ist statisch nicht aufloesbar -> uebersprungen.
            if ($targetId -and $workflows.ContainsKey($targetId) -and $workflows[$targetId].Name -eq 'agent.sub_dispatch_agent' -and -not "$($bind.workflow_id)".StartsWith("=")) {
                $realId = "$($bind.workflow_id)"
                $targetIssue = Get-DispatchTargetIssue $bind @($workflows.Keys) $kernAgents
                if ($targetIssue) { $errors.Add("VERMITTLER-ZIEL FEHLT: $wfName :: $($n.name) $targetIssue") }
                elseif ($realId) {
                    $rtin = Get-TriggerInput $workflows[$realId].Json
                    foreach ($k in @('task', 'chat_id', 'call_depth')) {
                        if ($null -ne $rtin -and $rtin -notcontains $k) {
                            $errors.Add("VERMITTLER-INPUT GEHT INS LEERE: $wfName :: $($n.name) -> '$($workflows[$realId].Name)' deklariert '$k' nicht im Start-Trigger (der Vermittler reicht es durch).")
                        }
                    }
                }
            }
            if ($wfName -eq 'agent.sub_dispatch_agent' -and $n.name -eq 'Run agent') { $targetId = '' }   # Ausdrucks-Ziel: geprueft ueber die Vermittler-Kante oben

            # Werkzeug-Vermittler-Kante: ruft ein Agent agent.sub_dispatch_tool mit festem service='<pkg>:<alias>',
            # ist das echte Ziel das Paket-Werkzeug aus dem Provider-Manifest; es muss existieren, dem Provider-Paket
            # gehoeren und genau args + chat_id im Start-Trigger deklarieren.
            $isDispatchTool = ($targetId -and $workflows.ContainsKey($targetId) -and $workflows[$targetId].Name -eq 'agent.sub_dispatch_tool' -and $bind -and $bind.service -and -not "$($bind.service)".StartsWith('='))
            $svcSpec = $null
            if ($isDispatchTool) {
                $svcSpec = Get-ServiceSpec "$($bind.service)"
                if ($null -eq $svcSpec) {
                    $errors.Add("WERKZEUG-VERMITTLER: $wfName :: $($n.name) bindet service '$($bind.service)', den kein Provider-Manifest (provides.services, Objekt-Form) deklariert.")
                } else {
                    $realName = "$($svcSpec.workflow)"
                    $real = @($workflows.Values | Where-Object { $_.Name -eq $realName })
                    if ($real.Count -ne 1) {
                        $errors.Add("WERKZEUG-VERMITTLER-ZIEL FEHLT: $wfName :: $($n.name) -> service '$($bind.service)' zeigt auf '$realName' ($($real.Count) Workflows im State).")
                    } else {
                        $rtin = @(Get-TriggerInput $real[0].Json)
                        if (($rtin | Sort-Object) -join ',' -ne 'args,chat_id') {
                            $errors.Add("WERKZEUG-VERMITTLER-INPUT: '$realName' muss genau args + chat_id im Start-Trigger deklarieren (hat: $($rtin -join ', ')) — der Vermittler reicht nur diese durch.")
                        }
                    }
                }
            }
            if ($wfName -eq 'agent.sub_dispatch_tool' -and $n.name -eq 'Run tool') { $targetId = '' }    # Ausdrucks-Ziel aus core.services: geprueft ueber die Werkzeug-Vermittler-Kante oben

            if ($targetId -and $workflows.ContainsKey($targetId)) {
                $tin = Get-TriggerInput $workflows[$targetId].Json
                if ($null -ne $tin) {
                    foreach ($k in $bindKeys) {
                        if ($tin -notcontains $k) {
                            $errors.Add("INPUT GEHT INS LEERE: $wfName :: $($n.name) bindet '$k', aber Ziel '$($workflows[$targetId].Name)' deklariert es nicht im Start-Trigger (n8n verwirft es still).")
                        }
                    }
                    if (-not $supplied.ContainsKey($targetId)) { $supplied[$targetId] = New-Object System.Collections.Generic.HashSet[string] }
                    foreach ($k in $bindKeys) { [void]$supplied[$targetId].Add($k) }
                }
            } elseif ($targetId) {
                $warns.Add("ZIEL NICHT IM STATE: $wfName :: $($n.name) -> Workflow-Id '$targetId' nicht im State packages/*/workflows (UI-only/Infra?).")
            }

            if ($bind) {
                foreach ($p in $bind.PSObject.Properties) {
                    $v = "$($p.Value)"
                    if ($v -notmatch '\$fromAI\(') { continue }
                    # Werkzeug-Vermittler: args = JSON.stringify({ k: $fromAI('k', …), … }); jeder Treffer wird geprueft
                    # (Key == Objekt-Schluessel, Key in den Provider-inputs, Identitaetsfelder verboten, *_id nie number).
                    if ($isDispatchTool -and $p.Name -eq 'args') {
                        # Kanonisch: <obj>: $fromAI('<key>', '<desc>', '<type>'[, '<default>' | <zahl>]) — Description in '…'
                        # (Klammern darin erlaubt); ein Apostroph in der Description bricht das Muster -> Zaehl-Abgleich schlaegt an.
                        $hits = [regex]::Matches($v, "(?<obj>[A-Za-z0-9_]+):\s*\`$fromAI\('(?<key>[A-Za-z0-9_]+)',\s*'[^']*',\s*'(?<type>[a-z]+)'(?:,\s*(?:'[^']*'|-?[0-9.]+))?\s*\)")
                        if ($hits.Count -ne ([regex]::Matches($v, '\$fromAI\(')).Count) {
                            $errors.Add("\$fromAI NICHT KANONISCH: $wfName :: $($n.name) Feld 'args' -- jedes \$fromAI muss als '<key>: \$fromAI(''key'', ''desc'', ''type''[, default])' stehen (Apostroph in einer Description?).")
                        }
                        foreach ($h in $hits) {
                            $key = $h.Groups['key'].Value; $type = $h.Groups['type'].Value
                            if ($key -ne $h.Groups['obj'].Value) { $errors.Add("\$fromAI-KEY-MISMATCH: $wfName :: $($n.name) args.$($h.Groups['obj'].Value) nutzt \$fromAI-Key '$key'.") }
                            if ($key -in @('person_id', 'chat_id')) { $errors.Add("SPOOFBARES IDENTITAETS-FELD: $wfName :: $($n.name) exponiert args.$key als \$fromAI -- Identitaet kommt aus der chat_id des Start-Nodes, nie vom LLM.") }
                            if ($key -match '_id$' -and $type -eq 'number') { $errors.Add("ID ALS NUMBER: $wfName :: $($n.name) args.$key ist \$fromAI-Typ 'number' -- IDs immer als 'string'.") }
                            if ($null -ne $svcSpec -and -not ($svcSpec.inputs.PSObject.Properties.Name -contains $key)) {
                                $errors.Add("WERKZEUG-INPUT UNBEKANNT: $wfName :: $($n.name) args.$key ist kein inputs-Feld von '$($bind.service)' im Provider-Manifest.")
                            }
                        }
                        continue
                    }
                    # Identitaets-/Trusted-only-Felder nie als $fromAI-Tool-Input: sonst koennte das LLM eine fremde
                    # person_id spoofen. person_id loest die fn immer server-seitig auf (fn_resolve_sender aus chat_id oder
                    # trusted Cron, R__fn_record_job_match "-- TRUSTED CRON ONLY"), nie das Modell.
                    if ($p.Name -in @('person_id')) {
                        $errors.Add("SPOOFBARES IDENTITAETS-FELD: $wfName :: $($n.name) exponiert '$($p.Name)' als \$fromAI-Tool-Input -- Identitaet wird server-seitig aufgeloest (chat_id/trusted cron), NIE vom LLM. Feld aus dem Tool-Schema entfernen.")
                        continue
                    }
                    # Description darf '...'-quoted (Builder) ODER backtick-quoted (n8n-UI-Override) sein.
                    if ($v -notmatch "\`$fromAI\('(?<key>[A-Za-z0-9_]+)',\s*('(?<desc>[^']*)'|``[^``]*``),\s*'(?<type>[a-z]+)'") {
                        $errors.Add("\$fromAI NICHT KANONISCH: $wfName :: $($n.name) Feld '$($p.Name)' -- vermutlich Apostroph in der Description (bricht den \$fromAI-Parser).")
                        continue
                    }
                    $key = $Matches['key']; $type = $Matches['type']; $desc = "$($Matches['desc'])"
                    if ($key -ne $p.Name) {
                        $errors.Add("\$fromAI-KEY-MISMATCH: $wfName :: $($n.name) Feld '$($p.Name)' nutzt \$fromAI-Key '$key'.")
                    }
                    # (26) LLM-RECHNET-HINWEIS (nur Warnung, Ratchet-Kandidat): eine Description, die das Modell zum Rechnen/
                    # Umrechnen auffordert, verletzt "Das LLM rechnet nicht" (.claude/rules/sql.md) -> Roh-Wert nehmen, die fn rechnet.
                    # Verneinte Form ("never compute a date yourself", Get-DateParamHint) ist das Gegenteil -> keine Warnung.
                    if ($desc -match '(?i)(?<!\b(?:never|not|don''t|do not)\s+)\b(compute|calculate|convert|multiply|annuali[sz]e|work out|sum up|add up)\b') {
                        $warns.Add("LLM-RECHNET?: $wfName :: $($n.name) Feld '$key' -- Description fordert das Modell zum Rechnen auf ('$($Matches[1])'); Roh-Wert annehmen und in der fn ableiten.")
                    }
                    if ($key -match '_id$' -and $type -eq 'number') {
                        $errors.Add("ID ALS NUMBER: $wfName :: $($n.name) Feld '$key' ist \$fromAI-Typ 'number' -- LLM-quotierte IDs werden vom Schema rejected; IDs immer als 'string' (fn castet).")
                    }
                }
            }
        }
    }
}

# --- Reverse-Warnung: deklarierte Trigger-Inputs, die KEIN Aufrufer liefert ---
foreach ($targetId in $supplied.Keys) {
    $tin = Get-TriggerInput $workflows[$targetId].Json
    if ($null -eq $tin) { continue }
    foreach ($t in $tin) {
        if ($t -eq 'chat_id') { continue }   # wird strukturell immer mitgefuehrt (Build-Trigger)
        if (-not $supplied[$targetId].Contains($t)) {
            $warns.Add("UNBELIEFERTER TRIGGER-INPUT: '$($workflows[$targetId].Name)' deklariert '$t', kein getrackter Aufrufer bindet es (kommt als undefined an, falls genutzt).")
        }
    }
}

# ---------------------------------------------------------------
# (6) SERVICE-ALIAS (D9 / SC1): Pakete referenzieren Core-Dienste ueber den logischen Alias
#     'core:<name>'. Der Build-Resolver (Resolve-CoreServiceAlias) loest ihn aus dem core-Manifest
#     (provides.services) auf. Statisch geprueft:
#       - Provider-Integritaet: jeder provides.services-Wert trifft einen existierenden Core-Workflow.
#       - Consumer-Integritaet: jeder consumes.services-Eintrag (Form 'core:<alias>') ist ein realer Dienst.
#       - Referenz-Scan: jedes 'core:<alias>'-Token in den Build-Defs ist deklariert; ein Nicht-Core-Paket darf
#         nur Aliase nutzen, die sein manifest.json consumes.services fuehrt (Allow-Liste; Paket = physischer Ort).
#     Anders als (1)-(5) scannt dies die .ps1-Build-Defs (die core:-Tokens werden build-time aufgeloest,
#     stehen also nicht im generierten JSON).
#     Paket-Tool-Services: ein Nicht-Core-Paket deklariert Werkzeuge in Objekt-Form, Konsumenten
#     abonnieren '<paket>:<alias>' (gegen das Provider-Manifest geprueft, nie das eigene Paket); gebunden werden sie
#     nur ueber agent.sub_dispatch_tool (Add-ServiceTools) — die literale Bindung ist als Pruefstellen-Bypass verboten.
# ---------------------------------------------------------------
$pkgDir = Join-Path $RepoRoot 'packages'
function Read-Manifest([string]$Pkg) {
    $mf = Join-Path $pkgDir "$Pkg\manifest.json"
    if (-not (Test-Path $mf)) { return $null }
    return ([System.IO.File]::ReadAllText($mf, $Utf8NoBom) | ConvertFrom-Json)
}
$coreMf = Read-Manifest 'core'
if ($null -eq $coreMf) {
    $errors.Add("SERVICE-ALIAS: packages/core/manifest.json nicht lesbar -- D9-Lint kann nicht laufen.")
} else {
    # Provider-Aliase + ihre Workflow-Namen aus provides.services.
    $providerAliases = @{}   # alias -> workflow-name
    if ($coreMf.provides.PSObject.Properties.Name -contains 'services') {
        foreach ($p in $coreMf.provides.services.PSObject.Properties) { $providerAliases[$p.Name] = $p.Value }
    }
    # Zaehlung der Workflow-Namen (roh, per .name) fuer die Provider-Integritaet. Nicht dedupliziert, damit ein
    # doppelter .name auffaellt (_seed_services loest provides.services-Wert -> .name -> .id auf; Mehrdeutigkeit = id-Kollision).
    $wfNameCounts = @{}
    foreach ($w in $workflows.Values) {
        if ($w.Name) { if ($wfNameCounts.ContainsKey($w.Name)) { $wfNameCounts[$w.Name]++ } else { $wfNameCounts[$w.Name] = 1 } }
    }

    # Provider-Integritaet: jeder deklarierte Dienst zeigt auf genau einen Core-Workflow.
    #   0 Treffer = tote Referenz; >1 = mehrdeutige name->id-Aufloesung (core.services-Seed waere nicht eindeutig).
    foreach ($alias in $providerAliases.Keys) {
        $wn = $providerAliases[$alias]
        $cnt = if ($wfNameCounts.ContainsKey($wn)) { $wfNameCounts[$wn] } else { 0 }
        if ($cnt -eq 0) {
            $errors.Add("SERVICE-ALIAS Provider: core provides.services['$alias'] -> '$wn' trifft keinen getrackten Workflow.")
        } elseif ($cnt -gt 1) {
            $errors.Add("SERVICE-ALIAS Provider: core provides.services['$alias'] -> '$wn' ist MEHRDEUTIG ($cnt Workflows gleichen Namens) -- _seed_services-Aufloesung waere nicht eindeutig.")
        }
    }

    # Consumer-Integritaet: jeder consumes.services-Eintrag jedes Pakets ist 'core:<alias>' mit realem alias.
    # Zugleich je Paket die erlaubte Alias-Menge (Allow-Liste) fuer den Referenz-Scan aufbauen.
    $consumesByPkg = @{}   # pkg -> HashSet der erlaubten 'core:<alias>'-Tokens
    foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
        $pkg = $pdir.Name
        $mf  = Read-Manifest $pkg
        $allow = New-Object System.Collections.Generic.HashSet[string]
        if ($null -ne $mf -and $mf.consumes -and ($mf.consumes.PSObject.Properties.Name -contains 'services')) {
            foreach ($entry in @($mf.consumes.services)) {
                if ($entry -notmatch '^([a-z][a-z0-9_]*):([a-z][a-z0-9_]*)$') {
                    $errors.Add("SERVICE-ALIAS Consumer: $pkg consumes.services-Eintrag '$entry' hat nicht die Form '<paket>:<name>'.")
                    continue
                }
                $prov = $Matches[1]; $alias = $Matches[2]
                if ($prov -eq 'core') {
                    if (-not $providerAliases.ContainsKey($alias)) {
                        $errors.Add("SERVICE-ALIAS Consumer: $pkg consumes.services fuehrt '$entry', aber core provides.services kennt '$alias' nicht.")
                    }
                } elseif ($prov -eq $pkg) {
                    $errors.Add("SERVICE-ALIAS Consumer: $pkg consumes.services nennt das eigene Paket ('$entry') -- eigene Werkzeuge bindet Add-ServiceTools -Own.")
                } elseif ($null -eq (Get-ServiceSpec $entry)) {
                    $errors.Add("SERVICE-ALIAS Consumer: $pkg consumes.services fuehrt '$entry', aber packages/$prov/manifest.json provides.services deklariert '$alias' nicht in Objekt-Form.")
                }
                [void]$allow.Add($entry)
            }
        }
        $consumesByPkg[$pkg] = $allow
    }

    # Paket-Tool-Services (Nicht-Core, Objekt-Form; docs/package-contract.md §5): Provider-Integritaet je Eintrag —
    # Ziel ist genau ein Workflow des eigenen Pakets (agent.<pkg>.*), permission ist eine der drei Stufen (DB-CHECK
    # core.services), jede inputs-Beschreibung ist $fromAI-tauglich (kein ' / Backtick), Typ string|number, *_id nie
    # number, keine Identitaetsfelder. Core bleibt String-Form.
    $serviceWorkflows = @{}   # Workflow-Name -> '<pkg>:<alias>' (fuer den Umgehungs-Check unten)
    foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
        $pkg = $pdir.Name
        if ($pkg -eq 'core') { continue }
        $mf = Read-Manifest $pkg
        if ($null -eq $mf -or -not $mf.provides -or -not ($mf.provides.PSObject.Properties.Name -contains 'services')) { continue }
        if ($mf.provides.services -is [array]) {
            if (@($mf.provides.services).Count -gt 0) { $errors.Add("SERVICE-PROVIDER: $pkg provides.services muss ein Objekt { <alias>: {...} } sein.") }
            continue
        }
        foreach ($sp in $mf.provides.services.PSObject.Properties) {
            if ($sp.Name -like '_*') { continue }
            $ref = "${pkg}:$($sp.Name)"; $s = $sp.Value
            if ($s -is [string] -or -not $s.workflow) { $errors.Add("SERVICE-PROVIDER: $ref muss Objekt-Form {workflow, description, permission, inputs} haben (String-Form nur fuer core)."); continue }
            $wn = "$($s.workflow)"
            if ($wn -notlike "agent.$pkg.*") { $errors.Add("SERVICE-PROVIDER: $ref zeigt auf '$wn' -- ein Paket-Service muss ein eigener Workflow agent.$pkg.* sein.") }
            $cnt = if ($wfNameCounts.ContainsKey($wn)) { $wfNameCounts[$wn] } else { 0 }
            if ($cnt -ne 1) { $errors.Add("SERVICE-PROVIDER: $ref -> '$wn' trifft $cnt getrackte Workflows (erwartet genau 1).") }
            $serviceWorkflows[$wn] = $ref
            if ([string]::IsNullOrWhiteSpace("$($s.description)")) { $errors.Add("SERVICE-PROVIDER: $ref ohne description (wird die Tool-Description im Agenten).") }
            if ("$($s.permission)" -notin @('all_members', 'adults_only', 'owner_only')) { $errors.Add("SERVICE-PROVIDER: $ref permission '$($s.permission)' ist nicht all_members|adults_only|owner_only.") }
            $inProps = @(if ($s.inputs) { $s.inputs.PSObject.Properties })
            if ($inProps.Count -eq 0) { $errors.Add("SERVICE-PROVIDER: $ref ohne inputs.") }
            foreach ($ip in $inProps) {
                $d = "$($ip.Value.description)"; $t = "$($ip.Value.type)"
                if ([string]::IsNullOrWhiteSpace($d) -or $d -match "['``]") { $errors.Add("SERVICE-PROVIDER: $ref inputs.$($ip.Name): description leer oder mit ' / Backtick (bricht das \$fromAI-Literal).") }
                if ($t -notin @('string', 'number')) { $errors.Add("SERVICE-PROVIDER: $ref inputs.$($ip.Name): type '$t' (erlaubt string|number).") }
                if ($ip.Name -match '_id$' -and $t -eq 'number') { $errors.Add("ID ALS NUMBER: $ref inputs.$($ip.Name) -- IDs immer als string.") }
                if ($ip.Name -in @('person_id', 'chat_id')) { $errors.Add("SPOOFBARES IDENTITAETS-FELD: $ref inputs.$($ip.Name) -- Identitaet kommt aus der chat_id, nie vom LLM.") }
            }
        }
    }

    # Kein Umgehen der Pruefstelle: ein Paket-Service-Workflow wird nur ueber agent.sub_dispatch_tool (Laufzeit-
    # Lookup in core.services, Pruefung in core.fn_resolve_service) erreicht; eine literale Bindung ausserhalb der
    # Test-Harnesses waere ein Bypass von Paket-Status + Berechtigung.
    $serviceIds = @{}
    foreach ($wid in $workflows.Keys) { if ($serviceWorkflows.ContainsKey($workflows[$wid].Name)) { $serviceIds[$wid] = $workflows[$wid].Name } }
    foreach ($wid in $workflows.Keys) {
        $callerName = $workflows[$wid].Name
        if ($callerName -like '*.test_harness') { continue }
        foreach ($n in $workflows[$wid].Json.nodes) {
            if ($n.type -notin @('@n8n/n8n-nodes-langchain.toolWorkflow', 'n8n-nodes-base.executeWorkflow')) { continue }
            $tid = "$($n.parameters.workflowId.value)"
            if ($serviceIds.ContainsKey($tid)) {
                $errors.Add("PRUEFSTELLE UMGANGEN: $callerName :: $($n.name) bindet den Paket-Service-Workflow '$($serviceIds[$tid])' literal -- nur ueber agent.sub_dispatch_tool (Add-ServiceTools).")
            }
        }
    }

    # Ein Agent, der auf eine Freigabe wartet, liefert dem aufrufenden executeWorkflow [null]; n8n 2.49.8 scheitert dann an
    # output.length (ExecuteWorkflow.node.ts), obwohl der Lauf schon parkt. Nur onError=continueRegularOutput laesst ihn
    # parken; beim Tipp ersetzt n8n das Fehler-Item durch das Agent-Ergebnis. Tragfaehiger Weg: agent.sub_dispatch_agent.
    foreach ($wid in $workflows.Keys) {
        $callerName = $workflows[$wid].Name
        foreach ($n in $workflows[$wid].Json.nodes) {
            if ($n.type -ne 'n8n-nodes-base.executeWorkflow') { continue }
            $tid = "$($n.parameters.workflowId.value)"
            if (-not $workflows.ContainsKey($tid) -or "$($n.onError)" -eq 'continueRegularOutput') { continue }
            if (@($workflows[$tid].Json.nodes | Where-Object { $_.type -eq '@n8n/n8n-nodes-langchain.agent' }).Count) {
                $errors.Add("AGENT DIREKT GERUFEN: $callerName :: $($n.name) ruft den Agenten '$($workflows[$tid].Name)' ohne agent.sub_dispatch_agent -- wartet er auf eine Freigabe, stuerzt der Knoten ab.")
            }
        }
    }

    # Referenz-Scan der Build-Defs: 'core:<alias>'-Tokens als gequotetes String-Argument. Gescannt werden die Engine
    # (scripts/build/: build.ps1 nutzt core:-Aliase als Orchestrator) und die paket-eigenen Build-Defs
    # (packages/*/build/...). Die Resolver-Definitionsdatei faellt aus (ihre Regex-/Fehlertext-Literale sind keine Referenzen).
    $buildScanDirs = @((Join-Path $RepoRoot 'scripts\build')) +
                     @(Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory -ErrorAction SilentlyContinue |
                       ForEach-Object { Join-Path $_.FullName 'build' } | Where-Object { Test-Path $_ })
    foreach ($f in (Get-ChildItem $buildScanDirs -Recurse -Filter '*.ps1' -ErrorAction SilentlyContinue)) {
        if ($f.Name -eq 'workflow_lifecycle.ps1') { continue }
        $txt = [System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom)
        # Paket eines Build-Defs = sein physischer Ort (packages/<pkg>/build/... -> <pkg>; Engine in
        # scripts/build/ -> core, unconstrained).
        $pkg = if (($f.FullName -replace '\\','/') -match 'packages/([^/]+)/build/') { $Matches[1] } else { 'core' }
        foreach ($m in [regex]::Matches($txt, "['""]core:([a-z][a-z0-9_]*)['""]")) {
            $alias = $m.Groups[1].Value
            $token = "core:$alias"
            if (-not $providerAliases.ContainsKey($alias)) {
                $errors.Add("SERVICE-ALIAS Referenz: $($f.Name) nutzt '$token', aber core provides.services kennt den Dienst nicht.")
                continue
            }
            if ($pkg -ne 'core') {
                $allow = $consumesByPkg[$pkg]
                if ($null -eq $allow -or -not $allow.Contains($token)) {
                    $errors.Add("SERVICE-ALIAS SC1: $($f.Name) ($pkg) nutzt '$token', aber $pkg/manifest.json consumes.services deklariert ihn nicht.")
                }
            }
        }
    }
}

# ---------------------------------------------------------------
# (6b) CROSS-PACKAGE READS: ein Paket darf eine fremde Paket-Lese-fn nur konsumieren, wenn der
#     Provider sie in provides.reads veroeffentlicht (Spiegel zu consumes.reads). Optional-Dependency-
#     Konvention (docs/package-contract.md "Cross-package reads"): jeder consumes.reads-Eintrag, der nicht
#     'core.*' ist, braucht einen passenden provides.reads-Eintrag im Manifest des benannten Provider-Pakets
#     (fail-closed). 'core.*' ist exempt (Host-Lesefenster; Liveness deckt Check (1) toter-fn-Refs ab).
#     null-safe fuer Pakete ohne provides.reads-Key. Die Laufzeit-Optionalitaet (Provider evtl. nicht
#     installiert) traegt der Doppel-Guard in der Consumer-fn (fn_package_active + to_regprocedure); hier
#     wird nur die statische Deklarations-Paritaet erzwungen (der Quellbaum hat alle Pakete).
# ---------------------------------------------------------------
# schema-Praefix -> Paketname (Domaenen-Paket: package == schema; robust aus dem Manifest-schema-Feld).
$pkgBySchema = @{}
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -ne $mf -and $mf.schema) { $pkgBySchema[[string]$mf.schema] = $pdir.Name }
}
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    if ($null -eq $mf -or -not $mf.consumes -or -not ($mf.consumes.PSObject.Properties.Name -contains 'reads')) { continue }
    foreach ($entry in @($mf.consumes.reads)) {
        $e = [string]$entry
        if ($e -match '^core\.') { continue }   # core.* exempt (Host-Fenster; Check (1) deckt Liveness)
        if ($e -notmatch '^([a-z][a-z0-9_]*)\.') {
            $errors.Add("CROSS-PACKAGE-READS: $pkg consumes.reads-Eintrag '$e' ist nicht schema-qualifiziert (<schema>.fn...).")
            continue
        }
        $schema  = $Matches[1]
        $provPkg = $pkgBySchema[$schema]
        if ($null -eq $provPkg) {
            $errors.Add("CROSS-PACKAGE-READS: $pkg consumes.reads '$e' -> kein Paket besitzt Schema '$schema' (Provider/provides.reads fehlt).")
            continue
        }
        $provMf    = Read-Manifest $provPkg
        $provReads = @()
        if ($null -ne $provMf -and $provMf.provides -and ($provMf.provides.PSObject.Properties.Name -contains 'reads')) {
            $provReads = @($provMf.provides.reads | ForEach-Object { [string]$_ })
        }
        if ($provReads -notcontains $e) {
            $errors.Add("CROSS-PACKAGE-READS SC1: $pkg consumes.reads '$e', aber $provPkg/manifest.json provides.reads deklariert ihn nicht (fail-closed).")
        }
    }
}

# ---------------------------------------------------------------
# (7) CRON-ENABLE INTEGRITY: das Cron-Gate liest sein Enable-Flag build-time als
#     Literal core.fn_config_get('<pkg>','cron_enable','<key>'); der Seeder legt die Zeile nur an,
#     wenn das Paket-Manifest den Key deklariert (.config.cron_enable.<key>). Drift in eine Richtung
#     (Gate liest nicht-deklariertes Flag) -> stiller fail-closed; Drift andersrum (deklariertes Flag,
#     das kein Gate liest) -> tote Config. Scannt die Postgres-Node-Queries der getrackten Workflows
#     (das Literal ist eingebacken, die provides.crons<->config-Namensentkopplung ist hier egal), dazu die
#     Nicht-Kommentar-Zeilen von provisioning/lib/*.sh (Schalter, die der Host-Teil selbst liest: Kopie der Sicherung).
# ---------------------------------------------------------------
. (Join-Path $PSScriptRoot 'lib\contract_lint_manifest_fn.ps1')  # (45) Prompt-Arten, (46) Wechselkurs-Anbieter, Suche im Dienst kern
$cronEnableRefs = $kernUse.Switches   # "<pkg>|<key>", dazu die aus den Gate-Queries
$cronEnableRx = "fn_config_get\(\s*'([a-z][a-z0-9_]*)'\s*,\s*'cron_enable'\s*,\s*'([a-z][a-z0-9_]*)'\s*\)"
foreach ($w in $workflows.Values) {
    foreach ($n in $w.Json.nodes) {
        if ($n.type -notin @('n8n-nodes-base.postgres', 'n8n-nodes-base.postgresTool')) { continue }
        $q = "$($n.parameters.query)"
        foreach ($m in [regex]::Matches($q, $cronEnableRx)) {
            [void]$cronEnableRefs.Add("$($m.Groups[1].Value)|$($m.Groups[2].Value)")
        }
    }
}
foreach ($sh in (Get-ChildItem (Join-Path $RepoRoot 'provisioning\lib') -Filter '*.sh' -ErrorAction SilentlyContinue)) {
    foreach ($line in [System.IO.File]::ReadAllLines($sh.FullName, [System.Text.Encoding]::UTF8)) {
        if ($line -match '^\s*#') { continue }
        foreach ($m in [regex]::Matches($line, $cronEnableRx)) { [void]$cronEnableRefs.Add("$($m.Groups[1].Value)|$($m.Groups[2].Value)") }
    }
}
$cronEnableSqlKeys = Get-ReminderSwitchKeys $pkgDir   # Quellen der Morgen-Nachricht
$cronEnableDeclared = New-Object System.Collections.Generic.HashSet[string]   # "<pkg>|<key>" aus den Manifesten
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -eq $mf -or -not $mf.config -or -not ($mf.config.PSObject.Properties.Name -contains 'cron_enable')) { continue }
    foreach ($k in $mf.config.cron_enable.PSObject.Properties) {
        if ($k.Name -eq '_comment') { continue }
        [void]$cronEnableDeclared.Add("$($pdir.Name)|$($k.Name)")
    }
}
foreach ($ref in $cronEnableRefs) {
    if (-not $cronEnableDeclared.Contains($ref)) {
        $p = $ref -split '\|', 2
        $errors.Add("CRON-ENABLE FEHLT: ein Cron-Gate liest core.fn_config_get('$($p[0])','cron_enable','$($p[1])'), aber packages/$($p[0])/manifest.json .config.cron_enable.$($p[1]) ist nicht deklariert -- der Seeder legt die Zeile nicht an, das fail-closed-Gate schaltet den Cron STILL ab.")
    }
}
foreach ($k in @($cronEnableSqlKeys | Where-Object { $key = $_; -not @($cronEnableDeclared | Where-Object { $_.EndsWith("|$key") }).Count })) {
    $errors.Add("CRON-ENABLE FEHLT: eine Quelle der Morgen-Nachricht liest core.fn_reminder_allowed('$k'), aber kein Manifest deklariert .config.cron_enable.$k -- die Nachricht bleibt STILL aus.")
}
foreach ($decl in $cronEnableDeclared) {
    $p = $decl -split '\|', 2
    if (-not $cronEnableRefs.Contains($decl) -and -not $cronEnableSqlKeys.Contains($p[1])) {
        $errors.Add("CRON-ENABLE ORPHAN: packages/$($p[0])/manifest.json deklariert .config.cron_enable.$($p[1]), aber kein Cron-Gate liest es (tote Config -- Cron umbenannt/entfernt?).")
    }
}

# ---------------------------------------------------------------
# (9b) CALLBACK-PREFIX-KOLLISION: ein Manifest-callback_handlers-Prefix darf keinen der
#     hartkodierten 'Callback action'-Switch-Arme doppeln -- sonst faengt der Switch-Arm zuerst und die
#     core.callback_handlers-Zeile feuert nie (tote Handler-Bindung, da der generische Dispatch nur die
#     extra-Fallback-Ausgabe sieht). Quelle der hartkodierten Arme = der gebaute Orchestrator-Switch (rightValue
#     je Bedingung, wie command_lint den Command-Router liest), Quelle der Registry-Prefixes = die Manifest-
#     callback_handlers-Bloecke. Zusaetzlich: das Schema { "<prefix>": { handler_fn, member_permeable } }
#     validieren (member_permeable steuert die Member-Callback-Route).
# ---------------------------------------------------------------
#     Ausnahme (Mitglieder-Pfad): eine Kollision ist erlaubt, wenn die Registry-Zeile member_permeable=true traegt --
#     dann ist sie nicht tot: der Owner nimmt den Switch-Arm, aufgeloeste Mitglieder gehen am Switch vorbei direkt in
#     den Registry-Dispatch (Orchestrator 'Callback member?'). Beispiel: 'onboarding' (core.fn_handle_onboarding_cb).
function Test-CbCollisionAllowed($Value) {
    return ($Value -is [System.Management.Automation.PSCustomObject]) -and ($Value.member_permeable -is [bool]) -and $Value.member_permeable
}
foreach ($sa in @(@{ v = ('{"handler_fn":"core.x","member_permeable":true}' | ConvertFrom-Json); want = $true },
                  @{ v = ('{"handler_fn":"core.x","member_permeable":false}' | ConvertFrom-Json); want = $false },
                  @{ v = ('{"handler_fn":"core.x","member_permeable":"true"}' | ConvertFrom-Json); want = $false },
                  @{ v = ('{"handler_fn":"core.x"}' | ConvertFrom-Json); want = $false })) {
    if ((Test-CbCollisionAllowed $sa.v) -ne $sa.want) { $errors.Add("CALLBACK-PREFIX-KOLLISION SELBST-ASSERT: Test-CbCollisionAllowed defekt fuer $($sa.v | ConvertTo-Json -Compress)") }
}
$hardcodedCbPrefixes = New-Object System.Collections.Generic.HashSet[string]
$cbSwitchCount = 0
foreach ($id in $workflows.Keys) {
    foreach ($n in $workflows[$id].Json.nodes) {
        if ($n.type -eq 'n8n-nodes-base.switch' -and [string]$n.name -eq 'Callback action') {
            $cbSwitchCount++
            foreach ($r in $n.parameters.rules.values) {
                foreach ($cond in $r.conditions.conditions) {
                    $rv = [string]$cond.rightValue
                    if ($rv) { [void]$hardcodedCbPrefixes.Add($rv) }
                }
            }
        }
    }
}
if ($cbSwitchCount -ne 1) {
    $errors.Add("CALLBACK-DISPATCH: genau EIN 'Callback action'-Switch erwartet, $cbSwitchCount gefunden (Rename/Build-Drift -- Prefix-Kollisionscheck kann nicht laufen).")
}
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    if ($null -eq $mf -or -not $mf.callback_handlers) { continue }
    foreach ($p in $mf.callback_handlers.PSObject.Properties) {
        if ($p.Name -eq '_comment') { continue }
        if ($hardcodedCbPrefixes.Contains($p.Name) -and -not (Test-CbCollisionAllowed $p.Value)) {
            $errors.Add("CALLBACK-PREFIX-KOLLISION: packages/$pkg/manifest.json deklariert callback_handlers-Prefix '$($p.Name)', der bereits ein hartkodierter 'Callback action'-Switch-Arm ist -- der Switch faengt ihn zuerst, die Registry-Zeile feuert NIE (tote Bindung). Anderes Prefix waehlen (oder bewusst member_permeable=true: Owner nimmt den Switch, Mitglieder die Registry).")
        }
        # Schema { handler_fn, member_permeable } erzwingen (ein flacher String liesse seed_data
        # .value.handler_fn=null lesen; member_permeable steuert die fail-closed Member-Route).
        $cbVal = $p.Value
        if ($cbVal -isnot [System.Management.Automation.PSCustomObject]) {
            $errors.Add("CALLBACK-SCHEMA: packages/$pkg/manifest.json callback_handlers '$($p.Name)' muss ein Objekt { handler_fn, member_permeable } sein (nested-Schema; flat handler_fn-String ist retired).")
        } else {
            if (-not $cbVal.handler_fn -or [string]$cbVal.handler_fn -notmatch '^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$') {
                $errors.Add("CALLBACK-SCHEMA: packages/$pkg/manifest.json callback_handlers '$($p.Name)': handler_fn fehlt/ungueltig (schema.fn kleingeschrieben erwartet).")
            }
            if ($null -ne $cbVal.member_permeable -and $cbVal.member_permeable -isnot [bool]) {
                $errors.Add("CALLBACK-SCHEMA: packages/$pkg/manifest.json callback_handlers '$($p.Name)': member_permeable muss boolean (true/false) sein, got '$($cbVal.member_permeable)'.")
            }
            # app_allowed oeffnet einen Schreibweg aus der Mini-App (core.fn_app_action): strikt boolean, und die Menge
            # ist festgenagelt -- eine neue Freigabe ist eine bewusste Aenderung dieser Liste (nur Prefixe, deren Wirkung
            # ganz in der DB liegt und die ohne HITL-Karte erlaubt sind).
            if ($null -ne $cbVal.app_allowed -and $cbVal.app_allowed -isnot [bool]) {
                $errors.Add("CALLBACK-SCHEMA: packages/$pkg/manifest.json callback_handlers '$($p.Name)': app_allowed muss boolean (true/false) sein, got '$($cbVal.app_allowed)'.")
            } elseif ($cbVal.app_allowed -eq $true -and "$pkg/$($p.Name)" -notin @('finance/acem', 'core/open')) {
                $errors.Add("CALLBACK-APP-ALLOWED: packages/$pkg/manifest.json callback_handlers '$($p.Name)': app_allowed=true ist nur fuer finance/acem und core/open freigegeben (Mini-App-Schreibweg, docs/package-contract.md §3.12).")
            }
        }
    }
}

# ---------------------------------------------------------------
# (8) BACKUP-BLOCK-HYGIENE (arch-3 Obj 3 + M4): kein Paket darf den Backup-Key oder einen
#     Code-Seed in ein Export-Bundle ziehen. Geprueft wird der manifest-`backup`-Block (von backup_cli.sh
#     gelesen): die gedumpten Tabellen (full_tables + filtered_tables-Keys; exclude_tables ist die
#     entgegengesetzte Absicht = aus dem Dump nehmen, daher nicht geprueft) duerfen weder Schema `core` (ausser der
#     Positivliste $coreBackupAllowed) noch eine code-geseedete Tabelle nennen, und schema_dump darf kein core-besitzendes Paket treffen.
# ---------------------------------------------------------------
# Code-geseedete Tabellen (managed_by<>'agent' = Repo-Code, vom Installer neu geseedet): gehoeren nie
# in ein Bundle. core.* faengt schon (8a) ab; agent.ai_models ist der einzige Code-Seed ausserhalb core.
$codeSeedTables = @('agent.ai_models', 'core.config')
# Positivliste: einzelne Nutzerdaten-Tabellen im Schema core, die ein backup-Block nennen darf (Kostenverlauf und
# "schon gezeigt"-Merker, Restore-Regeln in core.fn_backup_restore_filtered). core.backup_key, core.app_secret, core.config und
# Schema core als Ganzes bleiben verboten.
. (Join-Path $PSScriptRoot 'lib\lint_allowlist.ps1')   # Ausnahmelisten aus scripts/build/<lint>_allowlist.json
$coreBackupAllowed = Get-LintAllowNames 'contract_lint' 'coreBackupAllowed'
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    if ($null -eq $mf -or -not $mf.backup) { continue }
    $bk = $mf.backup

    # Besitzt das Paket Schema 'core'? (schemas[] ODER schema)
    $ownsCore = ($mf.schema -eq 'core') -or ($mf.schemas -and (@($mf.schemas) -contains 'core'))

    # Die GEDUMPTEN Tabellen-Referenzen (full_tables + filtered_tables-Keys).
    $dumped = New-Object System.Collections.Generic.List[string]
    if ($bk.full_tables) { foreach ($t in @($bk.full_tables)) { $dumped.Add("$t") } }
    if ($bk.filtered_tables) { foreach ($p in $bk.filtered_tables.PSObject.Properties) { $dumped.Add($p.Name) } }

    foreach ($t in $dumped) {
        if ($t -match '^core\.' -and $coreBackupAllowed -notcontains $t) {
            $errors.Add("BACKUP-BLOCK core-SCHEMA: $pkg/manifest.json backup-Block dumpt '$t' (Schema core) -- Schema core darf NIE in einem backup-Block stehen, sonst rutscht core.backup_key (der Restore-Schluessel selbst) ins Bundle (arch-3 Obj 3).")
        }
        if ($codeSeedTables -contains $t) {
            $errors.Add("BACKUP-BLOCK CODE-SEED: $pkg/manifest.json backup-Block dumpt die code-geseedete Tabelle '$t' -- Code-Seeds gehoeren in KEIN Bundle (der Installer seedet sie neu; im Dump ueberschriebe ein Restore Code mit altem Stand; M4 --no-seed-Vertrag).")
        }
    }

    # schema_dump auf einem core-besitzenden Paket zoege Schema core (inkl. core.backup_key) in den Dump.
    if (($bk.schema_dump -eq $true) -and $ownsCore) {
        $errors.Add("BACKUP-BLOCK schema_dump core: $pkg/manifest.json setzt schema_dump=true und besitzt Schema 'core' -- das zoege Schema core (inkl. core.backup_key) in den Dump; verboten (arch-3 Obj 3).")
    }
}

# ---------------------------------------------------------------
# (9) CRON-CONTEXT-WRITE (M1): ein Cron (scheduleTrigger-Workflow) darf nie agent.core_contexts
#     schreiben -- weder direkt (INSERT/UPDATE/DELETE) noch ueber eine fn, die es (transitiv) tut. Strukturelle
#     Leitplanke gegen Auto-Memory-Writes: der einzige core_contexts-Schreibpfad
#     ist die owner-gegatete Approve-fn, ausgeloest vom Orchestrator-Callback (learn:ok), nie von einem Cron.
#     Zweite Schicht: BEFORE-UPDATE-Trigger auf agent.core_contexts.
# ---------------------------------------------------------------
$ctxWriteRe = '(?im)(INSERT\s+INTO|UPDATE|DELETE\s+FROM)\s+agent\.core_contexts\b'
# Closure ueber fnBodies: eine fn mit direktem DML ist Writer; eine fn, die eine Writer-fn (statisch
# sichtbar, kein dynamisches EXECUTE) aufruft, ist selbst Writer. Ohne Kommentare: "fn_x (Paket)" im Kopf ist kein Aufruf.
$ctxWriters = New-Object System.Collections.Generic.HashSet[string]; $ctxBodies = @{}
foreach ($fn in $fnBodies.Keys) { $ctxBodies[$fn] = Remove-SqlComment $fnBodies[$fn]; if ($ctxBodies[$fn] -match $ctxWriteRe) { [void]$ctxWriters.Add($fn) } }
$ctxChanged = $true
while ($ctxChanged) {
    $ctxChanged = $false
    foreach ($fn in $fnBodies.Keys) {
        if ($ctxWriters.Contains($fn)) { continue }
        foreach ($m in [regex]::Matches($ctxBodies[$fn], '\b(fn_[a-z0-9_]+)\s*\(')) {
            if ($ctxWriters.Contains($m.Groups[1].Value)) { [void]$ctxWriters.Add($fn); $ctxChanged = $true; break }
        }
    }
}
foreach ($i in (Get-KernDeadFnIssues $kernFiles $schemaPrefixAlt $fnKnown)) { $errors.Add($i) }
foreach ($c in $kernCrons) { foreach ($i in (Get-KernContextWriteIssues $c.Rel (Get-KernImportClosure @($c) $kernLoad) $ctxWriteRe $ctxWriters)) { $errors.Add($i) } }
foreach ($w in $workflows.Values) {
    # Cron = aktivierter scheduleTrigger und kein telegramTrigger (der Orchestrator schreibt ueber seine Pairing/Knock-Callbacks legitim
    # core_contexts). Ein executeWorkflowTrigger daneben zaehlt mit: die Crons mit Nachhol-Lauf haben ihn.
    $hasEnabledSchedule = @($w.Json.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.scheduleTrigger' -and -not ($_.disabled -eq $true) }).Count -gt 0
    $hasOtherTrigger    = @($w.Json.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.telegramTrigger' }).Count -gt 0
    if (-not $hasEnabledSchedule -or $hasOtherTrigger) { continue }
    foreach ($n in $w.Json.nodes) {
        if ($n.type -notin @('n8n-nodes-base.postgres', 'n8n-nodes-base.postgresTool')) { continue }
        $q = "$($n.parameters.query)"
        if ($q -match $ctxWriteRe) {
            $errors.Add("CRON-CONTEXT-WRITE (M1): $($w.Name) :: $($n.name) schreibt DIREKT agent.core_contexts -- ein Cron darf das NIE (einziger Schreibpfad = owner-gegatete Approve-fn via Orchestrator-Callback).")
        }
        foreach ($m in [regex]::Matches($q, $fnRefRe)) {
            if ($ctxWriters.Contains($m.Groups[1].Value)) {
                $errors.Add("CRON-CONTEXT-WRITE (M1): $($w.Name) :: $($n.name) ruft '$($m.Groups[1].Value)', die (transitiv) agent.core_contexts schreibt -- ein Cron darf das NIE (einziger Schreibpfad = owner-gegatete Approve-fn).")
            }
        }
    }
}

# ---------------------------------------------------------------
# (10) CONTEXT-SCOPE PARITAET: jeder facts-Context mit einem context_validators-Eintrag braucht eine
#     context_scopes-Deklaration (fail-closed, kein Default — sonst faellt agent.fn_set_context_facts auf
#     den owner_only-Backstop und die deklarierte scope/write_permission-Absicht waere still verloren).
#     Bidirektional (wie Check 7 cron_enable FEHLT/ORPHAN): ein context_scopes-Eintrag ohne Validator ist
#     eine tote Deklaration (ORPHAN), die der Seeder still upsertet. Quelle je Achse = die Manifest-Bloecke; per Paket
#     gekeyt (ein Paket besitzt seine Contexts, PK context_name) — die Durchsetzung lebt in core.context_scopes.
# ---------------------------------------------------------------
$validatorCtx = New-Object System.Collections.Generic.HashSet[string]   # "<pkg>|<context>"
$scopeCtx     = New-Object System.Collections.Generic.HashSet[string]
$planCtxScope = New-Object System.Collections.Generic.HashSet[string]   # per_user-Plan-Kontexte mit plan_validate_fn: brauchen die Scope-Zeile fuer den Basisnamen, aber keinen context_validators-Eintrag
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    if ($null -eq $mf) { continue }
    if ($mf.PSObject.Properties.Name -contains 'context_validators' -and $null -ne $mf.context_validators) {
        foreach ($p in $mf.context_validators.PSObject.Properties) { if ($p.Name -ne '_comment') { [void]$validatorCtx.Add("$pkg|$($p.Name)") } }
    }
    if ($mf.PSObject.Properties.Name -contains 'advisors' -and $null -ne $mf.advisors) {
        foreach ($p in $mf.advisors.PSObject.Properties) {
            if ($p.Name -ne '_comment' -and $p.Value.PSObject.Properties.Name -contains 'plan_validate_fn') { [void]$planCtxScope.Add("$pkg|$([string]$p.Value.plan_context)") }
        }
    }
    if ($mf.PSObject.Properties.Name -contains 'context_scopes' -and $null -ne $mf.context_scopes) {
        foreach ($p in $mf.context_scopes.PSObject.Properties) { if ($p.Name -ne '_comment') { [void]$scopeCtx.Add("$pkg|$($p.Name)") } }
    }
}
# -c: der DB-CHECK ist case-sensitiv. Gebraucht von Check 16c (Manifest-advisors) weiter unten.
function Test-PlanValidateFnName($Pkg, $Fn) { return ($Fn -cmatch "^$([regex]::Escape($Pkg))\.[a-z][a-z0-9_]*$") }
foreach ($sa in @(
    @{ n = 'eigenes Schema';  p = 'x'; f = 'x.fn_validate_a'; want = $true },
    @{ n = 'fremdes Schema';  p = 'x'; f = 'y.fn_validate_a'; want = $false },
    @{ n = 'Grossbuchstaben'; p = 'x'; f = 'x.Fn_Validate_a'; want = $false },
    @{ n = 'ohne Schema';     p = 'x'; f = 'fn_validate_a';   want = $false })) {
    if ((Test-PlanValidateFnName $sa.p $sa.f) -ne $sa.want) { $errors.Add("PLAN-VALIDATE Selbst-Assert '$($sa.n)': erwartet $($sa.want) -- Check 16c ist defekt.") }
}
foreach ($v in $validatorCtx) {
    if (-not $scopeCtx.Contains($v)) {
        $p = $v -split '\|', 2
        $errors.Add("CONTEXT-SCOPE FEHLT: packages/$($p[0])/manifest.json context_validators deklariert '$($p[1])', aber context_scopes hat keine Zeile -- fn_set_context_facts faellt auf den owner_only-Backstop, die scope/write_permission-Absicht waere still verloren (fail-closed, kein Default).")
    }
}
foreach ($s in $scopeCtx) {
    if (-not $validatorCtx.Contains($s) -and -not $planCtxScope.Contains($s)) {
        $p = $s -split '\|', 2
        $errors.Add("CONTEXT-SCOPE ORPHAN: packages/$($p[0])/manifest.json context_scopes deklariert '$($p[1])', aber kein context_validators-Eintrag dazu -- tote Scope-Deklaration (Context umbenannt/entfernt?).")
    }
}
if (-not $planCtxScope.Contains('career|career_planning') -or $validatorCtx.Contains('career|career_planning')) {
    $errors.Add("CONTEXT-SCOPE Selbst-Assert 'Plan-Kontext': career_planning muss ueber advisors.career.plan_validate_fn (nicht context_validators) gebunden erkannt werden -- Check 10 liest die advisors-Bloecke falsch.")
}

# ---------------------------------------------------------------
# (11) ONBOARDING PARITAET: ein Nicht-Core-Paket mit provides.onboarding.agent
#     braucht eine nicht-leere packages/<pkg>/onboarding/sections.json — und umgekehrt (bidirektional,
#     fail-closed). Der Sektions-Pfad ist abgeleitet (Konvention statt sections_file, arch-challenge D3, kein
#     Manifest-Feld) -> dieser Lint sichert, dass die Konvention nicht still bricht. Plus: der deklarierte
#     onboarding.agent ist ein provides.agents-Name desselben Pakets (der Orchestrator-Dispatch ruft
#     agent.<agent>; Tippfehler-Schutz). Core ausgenommen: der Core-Haushalt onboardet
#     ueber agent.guide_onboarding_state (kein packages/core/onboarding, kein provides.onboarding) = Sonderfall.
# ---------------------------------------------------------------
foreach ($mf in (Get-ChildItem (Join-Path $pkgDir '*\manifest.json'))) {
    $mj  = [System.IO.File]::ReadAllText($mf.FullName, $Utf8NoBom) | ConvertFrom-Json
    $pkg = [string]$mj.name
    if ($pkg -eq 'core') { continue }   # Core-Haushalt = hartkodierter Sonderfall
    $hasOnb = ($null -ne $mj.provides.onboarding) -and -not [string]::IsNullOrEmpty([string]$mj.provides.onboarding.agent)
    $secFile = Join-Path $pkgDir "$pkg\onboarding\sections.json"
    $hasSecs = $false
    if (Test-Path $secFile) {
        try { $secs = [System.IO.File]::ReadAllText($secFile, $Utf8NoBom) | ConvertFrom-Json; $hasSecs = (@($secs).Count -gt 0) } catch { $hasSecs = $false }
    }
    if ($hasOnb -and -not $hasSecs) {
        $errors.Add("ONBOARDING PARITAET: packages/$pkg/manifest.json deklariert provides.onboarding.agent, aber packages/$pkg/onboarding/sections.json fehlt/ist leer/ungueltig -- Menue-Builder + Seeder finden keine Sektionen (fail-closed).")
    }
    if ($hasSecs -and -not $hasOnb) {
        $errors.Add("ONBOARDING PARITAET: packages/$pkg/onboarding/sections.json existiert, aber packages/$pkg/manifest.json deklariert kein provides.onboarding.agent -- die Sektionen werden geseedet, aber der Knopf-Tap ist nicht routbar (kein Orchestrator-Dispatch-Arm).")
    }
    if ($hasOnb) {
        $onbAgent   = [string]$mj.provides.onboarding.agent
        $agentNames = @($mj.provides.agents | ForEach-Object { if ($_ -is [string]) { $_ } else { [string]$_.name } })
        if ($agentNames -notcontains $onbAgent) {
            $errors.Add("ONBOARDING AGENT: packages/$pkg/manifest.json provides.onboarding.agent='$onbAgent' ist kein provides.agents-Name dieses Pakets ($($agentNames -join ', ')) -- der Orchestrator-Dispatch riefe agent.$onbAgent ins Leere (Tippfehler?).")
        }
    }
}

# ---------------------------------------------------------------
# (12) CREDENTIALS-BLOCK (docs/package-contract.md §3.8) — Absicherung gegen ein Paket-Secret als
#     Host-Sonderlocke (der Installationsprozess bleibt generisch). Teil-Checks (12e/12f = Manifest-`.config`-Eintraege, s. dort):
#     (12a) SCHEMA: jeder manifest-`credentials`-Eintrag traegt placeholder (__CRED_*__-Form), name, type
#           (∈ Assembler-Enum aus inject_credentials.sh::_cred_assemble_data — Fail beim Commit statt
#           Install-die) + >=1 env-Key; validator ∈ geschlossenem Enum (none|url|email|live_check:<name>);
#           optionales requires_setting nennt eine fragbare `.config`-Einstellung und nur an einem optionalen Zugang.
#     (12b) PARITAET (bidirektional, Vorlage Check 7): jedes __CRED_*__-Token in den gebauten Workflows
#           eines Pakets ist Host-Map ∪ Rollen-Konvention (__CRED_POSTGRES_<PKG>_RW/RO__) ∪ deklariert
#           (FEHLT = inject legt die Cred nie an -> dangling Platzhalter beim Deploy); jeder deklarierte
#           placeholder wird von >=1 Paket-Workflow referenziert (ORPHAN = tote Deklaration).
#     (12c) NAHT-GUARD: provisioning/ traegt keine Paket-Credential-Literale — kein __CRED_*__ ausserhalb
#           der Host-Map-Quelle und keinen deklarierten Paket-env-Key als Wort (inject_credentials
#           Stufen 8/9 + _INSTALL_ENV_KEYS duerfen keinen Paket-Schluessel nennen).
#     (12d) PROMPT-GATE-GUARD: die interaktiven Eingabe-Primitive (ui_input/_read_tty + rohe
#           read</dev/tty) leben nur an den sanktionierten Stellen (Datei-Allowlist), und
#           _prompt_validated/ui_input tragen das ui_interactive-Gate (TTY ∧ ¬UNATTENDED) — kein neuer
#           Prompt kann den unattended-Pfad erreichen. Selbst-Asserts: Map/Enum/Gate nicht extrahierbar
#           -> harter Fail (nie still gruen).
#     (12e) CONFIG-FRAGE: Typisierung der fragbaren `.config`-Eintraege (prompt/help/validator/choices).
#     (12f) OWNER-ANZEIGE: jeder `.config`-Eintrag traegt ein einzeiliges deutsches `summary` (<= 100 Zeichen).
#     (12g) LAUFZEIT-FRAGE: ein `.config`-Eintrag, den ein Workflow zur Laufzeit liest (core.fn_config_get) und der leer
#           ausgeliefert wird, traegt `prompt` (Installer fragt ihn) — dazu: jeder credentials.env-Key traegt `prompt`.
# ---------------------------------------------------------------
$provDir    = Join-Path $RepoRoot 'provisioning'
$injectFile = Join-Path $provDir 'lib\inject_credentials.sh'
$hostPlaceholders = New-Object System.Collections.Generic.HashSet[string]
$assemblerTypes   = New-Object System.Collections.Generic.HashSet[string]
if (-not (Test-Path $injectFile)) {
    $errors.Add("CREDENTIALS Selbst-Assert: provisioning/lib/inject_credentials.sh fehlt -- Check 12 kann nicht laufen.")
} else {
    $injTxt = [System.IO.File]::ReadAllText($injectFile, $Utf8NoBom)
    if ($injTxt -match '(?s)_cred_host_placeholder_names\(\)\s*\{(.*?)\r?\n\}') {
        foreach ($m in [regex]::Matches($Matches[1], '__CRED_[A-Z0-9_]+__')) { [void]$hostPlaceholders.Add($m.Value) }
    }
    if ($hostPlaceholders.Count -eq 0) {
        $errors.Add("CREDENTIALS Selbst-Assert: Host-Platzhalter-Map (_cred_host_placeholder_names) nicht extrahierbar -- Regex/Struktur-Drift in inject_credentials.sh.")
    }
    if ($injTxt -match '(?s)_cred_assemble_data\(\)\s*\{(.*?)\r?\n\}') {
        foreach ($m in [regex]::Matches($Matches[1], '(?m)^\s*([A-Za-z][A-Za-z0-9]*)\)')) { [void]$assemblerTypes.Add($m.Groups[1].Value) }
    }
    if ($assemblerTypes.Count -eq 0) {
        $errors.Add("CREDENTIALS Selbst-Assert: Assembler-Typ-Enum (_cred_assemble_data case-Labels) nicht extrahierbar -- Regex/Struktur-Drift in inject_credentials.sh.")
    }
}

# (12a) Schema + Deklarations-Sammlung je Paket.
$credDeclared   = @{}   # pkg -> HashSet placeholder
$credEnvKeys    = New-Object System.Collections.Generic.HashSet[string]   # alle deklarierten env-Keys (12c)
$validatorEnumRe = '^(none|url|email|live_check:(telegram|google|anthropic))$'
# (12e) `.config`-Eintraege mit `prompt` fragt der Paket-Wizard (pkg_lifecycle.sh
#       _pkg_settings_wizard) — gleiches Vokabular wie credentials.env: prompt (Text), validator (dasselbe
#       geschlossene Enum), help (Text), optional choices [{value,label}] (Auswahlliste; Wert nicht-leer und nicht
#       `__later__` — reserviert fuer die Wizard-Option „Spaeter festlegen"). Typfehler -> Commit-Fail.
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    if ($null -eq $mf -or -not ($mf.PSObject.Properties.Name -contains 'config') -or $null -eq $mf.config) { continue }
    foreach ($cat in $mf.config.PSObject.Properties) {
        if ($cat.Name -eq '_comment') { continue }
        foreach ($k in $cat.Value.PSObject.Properties) {
            $e = $k.Value
            if ($e -isnot [System.Management.Automation.PSCustomObject]) { continue }
            $names = @($e.PSObject.Properties.Name)
            $where = "packages/$pkg config.$($cat.Name).$($k.Name)"
            $askable = $names -contains 'prompt'
            if (-not $askable) {
                foreach ($f in 'validator', 'help', 'choices') {
                    if ($names -contains $f) { $errors.Add("CONFIG-FRAGE: $where traegt '$f', aber kein 'prompt' -- ohne prompt fragt der Wizard nie, das Feld waere tot.") }
                }
                continue
            }
            if ($e.prompt -isnot [string] -or [string]::IsNullOrWhiteSpace($e.prompt)) { $errors.Add("CONFIG-FRAGE: $where.prompt muss ein nicht-leerer Text sein.") }
            if ($names -contains 'help' -and ($e.help -isnot [string] -or [string]::IsNullOrWhiteSpace($e.help))) { $errors.Add("CONFIG-FRAGE: $where.help muss ein nicht-leerer Text sein.") }
            if ($names -contains 'validator' -and ([string]$e.validator) -notmatch $validatorEnumRe) { $errors.Add("CONFIG-FRAGE: $where.validator='$($e.validator)' ist nicht im geschlossenen Enum none|url|email|live_check:(telegram|google|anthropic).") }
            if ($names -contains 'choices') {
                $ch = @($e.choices)
                if ($ch.Count -eq 0) { $errors.Add("CONFIG-FRAGE: $where.choices ist leer.") }
                foreach ($c in $ch) {
                    if ([string]::IsNullOrWhiteSpace([string]$c.value) -or [string]::IsNullOrWhiteSpace([string]$c.label)) { $errors.Add("CONFIG-FRAGE: $where.choices-Eintrag ohne value/label: $($c | ConvertTo-Json -Compress).") }
                    # __later__ = Wert der "Spaeter festlegen"-Option des Wizards (_PKG_SETTING_LATER, pkg_lifecycle.sh) -- reserviert.
                    if ([string]$c.value -eq '__later__') { $errors.Add("CONFIG-FRAGE: $where.choices-Wert '__later__' ist reserviert (Wizard-Option 'Spaeter festlegen').") }
                }
                if ($names -contains 'validator') { $errors.Add("CONFIG-FRAGE: $where traegt choices UND validator -- eine Auswahlliste braucht keinen Validator (eins von beiden).") }
            }
        }
    }
}
# (12f) Jeder `.config`-Eintrag traegt `summary` = deutscher Owner-Einzeiler fuer `lifeagents config list`/`config set`
#       (docs/package-contract.md §3.6; `description` bleibt englischer Entwickler-Text). Nicht leer, ohne Steuerzeichen
#       (die DB-CHECK config_summary_single_line ist der Backstop), <= 100 Zeichen (die Liste zeigt ihn als eine Zeile).
#       `_comment` auf Kategorie- UND Key-Ebene wird wie im Seeder (seed_data.sh _seed_package_config) uebersprungen;
#       ein Nicht-Objekt-Eintrag ist ein Fehler (der Seeder wuerde ihn als leere Zeile anlegen).
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    if ($null -eq $mf -or -not ($mf.PSObject.Properties.Name -contains 'config') -or $null -eq $mf.config) { continue }
    foreach ($cat in $mf.config.PSObject.Properties) {
        if ($cat.Name -eq '_comment') { continue }
        foreach ($k in $cat.Value.PSObject.Properties) {
            if ($k.Name -eq '_comment') { continue }
            $where = "packages/$pkg config.$($cat.Name).$($k.Name)"
            $e = $k.Value
            if ($e -isnot [System.Management.Automation.PSCustomObject]) { $errors.Add("OWNER-ANZEIGE: $where ist kein Objekt {value, description, summary}."); continue }
            $sum = if ($e.PSObject.Properties.Name -contains 'summary') { $e.summary } else { $null }
            if ($sum -isnot [string] -or [string]::IsNullOrWhiteSpace($sum)) {
                $errors.Add("OWNER-ANZEIGE: $where hat kein nicht-leeres 'summary' (deutscher Einzeiler fuer lifeagents config list, docs/package-contract.md §3.6).")
            } elseif ($sum -match '[\x00-\x1f\x7f]') {
                $errors.Add("OWNER-ANZEIGE: $where.summary enthaelt ein Steuerzeichen (Zeilenumbruch/Tab) -- muss EINE Zeile sein.")
            } elseif ($sum.Length -gt 100) {
                $errors.Add("OWNER-ANZEIGE: $where.summary ist $($sum.Length) Zeichen lang (max. 100).")
            }
        }
    }
}
# (12g) ein `.config`-Eintrag, den ein gebauter Workflow zur Laufzeit liest
#       (core.fn_config_get/fn_config_require('<pkg>','<cat>','<key>')) und der leer ausgeliefert wird, muss fragbar sein (`prompt`) —
#       sonst liefe das Feature nach jeder Installation ins Leere, bis jemand die Konsole bemueht.
$runtimeCfg = $kernUse.Config
foreach ($w in $workflows.Values) {
    foreach ($n in $w.Json.nodes) {
        $q = "$($n.parameters.query)"
        foreach ($m in [regex]::Matches($q, "fn_config_(?:get|require)\(\s*'([a-z_]+)'\s*,\s*'([a-z_]+)'\s*,\s*'([a-z_]+)'")) {
            $runtimeCfg["$($m.Groups[1].Value)|$($m.Groups[2].Value)|$($m.Groups[3].Value)"] = $w.Name
        }
    }
}
foreach ($rk in $runtimeCfg.Keys) {
    $rp, $rc, $rkey = $rk.Split('|')
    $mf = Read-Manifest $rp
    $e = if ($null -ne $mf -and $mf.config -and $mf.config.$rc) { $mf.config.$rc.$rkey } else { $null }
    if ($null -eq $e) { continue }   # Laufzeit-Zeile ohne Manifest-Deklaration faengt (12f)/der Seeder nicht — hier nur die Frage-Pflicht
    if ([string]::IsNullOrEmpty([string]$e.value) -and -not ($e.PSObject.Properties.Name -contains 'prompt')) {
        $errors.Add("LAUFZEIT-FRAGE: packages/$rp config.$rc.$rkey wird zur Laufzeit gelesen ($($runtimeCfg[$rk])), ist leer ausgeliefert und hat kein 'prompt' -- der Installer muss den Wert erfragen.")
    }
}

foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    $decl = New-Object System.Collections.Generic.HashSet[string]
    if ($null -ne $mf -and ($mf.PSObject.Properties.Name -contains 'credentials') -and $null -ne $mf.credentials) {
        foreach ($c in $mf.credentials.PSObject.Properties) {
            if ($c.Name -eq '_comment') { continue }
            $v = $c.Value
            if ([string]::IsNullOrEmpty([string]$v.placeholder) -or ([string]$v.placeholder) -notmatch '^__CRED_[A-Z0-9_]+__$') {
                $errors.Add("CREDENTIALS SCHEMA: packages/$pkg credentials.$($c.Name).placeholder fehlt/hat nicht die __CRED_*__-Form.")
            } else { [void]$decl.Add([string]$v.placeholder) }
            if ([string]::IsNullOrEmpty([string]$v.name)) { $errors.Add("CREDENTIALS SCHEMA: packages/$pkg credentials.$($c.Name).name fehlt (n8n-Credential-Name = Deploy-NAME-Aufloesung).") }
            if ([string]::IsNullOrEmpty([string]$v.type)) {
                $errors.Add("CREDENTIALS SCHEMA: packages/$pkg credentials.$($c.Name).type fehlt.")
            } elseif ($assemblerTypes.Count -gt 0 -and -not $assemblerTypes.Contains([string]$v.type)) {
                $errors.Add("CREDENTIALS TYPE-ENUM: packages/$pkg credentials.$($c.Name).type='$($v.type)' ist nicht im Assembler-Enum ($(@($assemblerTypes) -join '|')) von _cred_assemble_data -- wuerde erst beim Install sterben (die).")
            }
            $envProps = @()
            if ($null -ne $v.env) { $envProps = @($v.env.PSObject.Properties) }
            if ($envProps.Count -eq 0) {
                $errors.Add("CREDENTIALS SCHEMA: packages/$pkg credentials.$($c.Name).env ist leer (mindestens ein env-Key noetig).")
            }
            if (([string]$v.type) -eq 'httpHeaderAuth' -and $envProps.Count -gt 1) {
                # Der Assembler nimmt to_entries[0]; ein 2. env-Key ginge still verloren.
                $errors.Add("CREDENTIALS SCHEMA: packages/$pkg credentials.$($c.Name) (httpHeaderAuth) deklariert $($envProps.Count) env-Keys — der Typ traegt genau EIN Name/Value-Paar, weitere Keys wuerden still verworfen.")
            }
            if ($v.PSObject.Properties.Name -contains 'requires_setting') {
                # Der Wizard (flow.js steps) laesst den Zugang weg, wenn diese Einstellung leer bleibt; ein Tippfehler liesse ihn nie weg.
                $rs = [string]$v.requires_setting
                $rsCat, $rsKey = $rs -split '\.', 2
                $rsEntry = if ($rsKey -and $mf.config -and $mf.config.$rsCat) { $mf.config.$rsCat.$rsKey } else { $null }
                if ($v.required -eq $true) {
                    $errors.Add("CREDENTIALS SCHEMA: packages/$pkg credentials.$($c.Name) ist required und traegt requires_setting -- ein Pflicht-Zugang darf nicht entfallen.")
                } elseif ($null -eq $rsEntry -or -not ($rsEntry.PSObject.Properties.Name -contains 'prompt')) {
                    $errors.Add("CREDENTIALS SCHEMA: packages/$pkg credentials.$($c.Name).requires_setting='$rs' ist keine fragbare .config-Einstellung (<kategorie>.<schluessel> mit prompt).")
                }
            }
            foreach ($e in $envProps) {
                # Der Key-Name fliesst in bash-`eval` + grep-Regex (inject/wizard/env_has_key)
                # -> beim Commit auf Bash-Identifier-Form pinnen (Env-Konvention UPPER_SNAKE), sonst wird ein
                # Sonderzeichen erst als kryptischer Laufzeit-/eval-Fehler sichtbar.
                if ($e.Name -notmatch '^[A-Z_][A-Z0-9_]*$') {
                    $errors.Add("CREDENTIALS SCHEMA: packages/$pkg credentials.$($c.Name).env-Key '$($e.Name)' ist kein gueltiger Env-Bezeichner (^[A-Z_][A-Z0-9_]*$) — er fliesst in eval/grep (inject/wizard).")
                    continue
                }
                [void]$credEnvKeys.Add($e.Name)
                if ([string]::IsNullOrEmpty([string]$e.Value.field)) {
                    $errors.Add("CREDENTIALS SCHEMA: packages/$pkg credentials.$($c.Name).env.$($e.Name).field fehlt (Binding-Slot je Typ).")
                }
                $val = [string]$e.Value.validator
                if (-not [string]::IsNullOrEmpty($val) -and $val -notmatch $validatorEnumRe) {
                    $errors.Add("CREDENTIALS VALIDATOR-ENUM: packages/$pkg credentials.$($c.Name).env.$($e.Name).validator='$val' ist nicht im geschlossenen Enum none|url|email|live_check:(telegram|google|anthropic).")
                }
                # Der Installer-Wizard fragt jeden env-Key ab (Install + lifeagents reconfigure) — ohne prompt waere der
                # Zugang nur per Hand-Edit der <pkg>.env setzbar.
                if ([string]::IsNullOrWhiteSpace([string]$e.Value.prompt)) {
                    $errors.Add("CREDENTIALS SCHEMA: packages/$pkg credentials.$($c.Name).env.$($e.Name).prompt fehlt -- der Wizard koennte den Zugang nicht abfragen.")
                }
            }
        }
    }
    $credDeclared[$pkg] = $decl
}

# (12b) Paritaet Manifest <-> gebaute Paket-Workflows (Platzhalter in node.credentials.*.id).
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $up  = $pkg.ToUpperInvariant()
    $refs = New-Object System.Collections.Generic.HashSet[string]
    foreach ($f in (Get-ChildItem (Join-Path $pdir.FullName 'workflows\*.json') -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -notlike '_*' })) {
        $txt = [System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom)
        foreach ($m in [regex]::Matches($txt, '__CRED_[A-Z0-9_]+__')) { [void]$refs.Add($m.Value) }
    }
    $allowed = New-Object System.Collections.Generic.HashSet[string]
    foreach ($h in $hostPlaceholders) { [void]$allowed.Add($h) }
    [void]$allowed.Add("__CRED_POSTGRES_${up}_RW__"); [void]$allowed.Add("__CRED_POSTGRES_${up}_RO__")
    foreach ($d in $credDeclared[$pkg]) { [void]$allowed.Add($d) }
    if ($pkg -ne 'core') {
        foreach ($r in $refs) {
            if (-not $allowed.Contains($r)) {
                $errors.Add("CREDENTIALS FEHLT: packages/$pkg/workflows referenziert '$r', aber weder Host-Map noch Rollen-Konvention noch packages/$pkg/manifest.json credentials deklarieren ihn -- inject legt die Credential NIE an, der Platzhalter bleibt beim Deploy dangling. Den Key im credentials-Block von packages/$pkg/manifest.json deklarieren.")
            }
        }
    }
    if ($kernSources[$pkg]) { foreach ($i in (Get-KernCredentialIssues $pkg (Read-Manifest $pkg).credentials $kernUse.Secrets[$pkg] @($refs))) { $errors.Add($i) }; continue }
    foreach ($d in $credDeclared[$pkg]) {
        if (-not $refs.Contains($d)) {
            $errors.Add("CREDENTIALS ORPHAN: packages/$pkg/manifest.json deklariert credentials-placeholder '$d', aber kein Paket-Workflow referenziert ihn (tote Deklaration -- Workflow umgebaut/entfernt?).")
        }
    }
}

# (12c) NAHT-GUARD: provisioning/ ohne Paket-Credential-Literale. __CRED_*__ ausserhalb der Host-Map nur
#       aus der Host-Map selbst (inject_credentials.sh ist die Quelldatei und darf sie tragen); deklarierte
#       Paket-env-Keys duerfen nirgends in provisioning/ als Wort auftauchen (Wizard/Inject lesen sie
#       generisch aus dem Manifest -- ein Literal waere eine Paket-Sonderlocke im Host-Code).
foreach ($f in (Get-ChildItem $provDir -Recurse -Include '*.sh','*.tpl' -File -ErrorAction SilentlyContinue)) {
    $txt = [System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom)
    $rel = $f.FullName.Substring($RepoRoot.Length + 1) -replace '\\','/'
    if ($f.Name -ne 'inject_credentials.sh') {
        foreach ($m in [regex]::Matches($txt, '__CRED_[A-Z0-9_]+__')) {
            if (-not $hostPlaceholders.Contains($m.Value)) {
                $errors.Add("CREDENTIALS NAHT-GUARD: $rel traegt Nicht-Host-Platzhalter '$($m.Value)' -- Paket-Creds sind manifest-deklariert (§3.8), Host-Code bleibt paket-literal-frei.")
            }
        }
    }
    foreach ($k in $credEnvKeys) {
        if ($txt -match "\b$([regex]::Escape($k))\b") {
            $errors.Add("CREDENTIALS NAHT-GUARD: $rel referenziert den paket-deklarierten Secret-Key '$k' -- paket-deklarierte Secrets gehoeren nicht in die inject-Stufen/_INSTALL_ENV_KEYS; der Key gehoert nur ins Paket-Manifest + /etc/lifeagents/<pkg>.env.")
        }
    }
}

# (12d) PROMPT-GATE-GUARD: Eingabe-Primitive nur an sanktionierten Stellen + Gate-Assert.
$promptAllow = Get-LintAllowMap 'contract_lint' 'promptAllow' 'value'  # Datei -> erlaubte Primitive (Definition/Delegat/sanktionierte Wrapper)
foreach ($f in (Get-ChildItem $provDir -Recurse -Include '*.sh','*.tpl' -File -ErrorAction SilentlyContinue)) {
    $rel = $f.FullName.Substring($RepoRoot.Length + 1) -replace '\\','/'
    $lines = [System.IO.File]::ReadAllLines($f.FullName, $Utf8NoBom)
    $allow = if ($promptAllow.ContainsKey($rel)) { $promptAllow[$rel] } else { @() }
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $ln = $lines[$i]
        if ($ln -match '^\s*#') { continue }
        $isDef = $ln -match '^\s*(ui_input|ui_choose|ui_wait_key|_read_tty)\s*\(\)'
        if ($isDef) { continue }   # Definitionen selbst prueft der Gate-Assert unten
        if ($ln -match '(^|[^A-Za-z0-9_])(ui_input|ui_choose|ui_wait_key|_read_tty)\b' -and $allow -notcontains $Matches[2]) {
            $errors.Add("PROMPT-GATE-GUARD: $rel Zeile $($i+1) ruft '$($Matches[2])' ausserhalb der sanktionierten Wrapper -- neue Prompts laufen NUR ueber _prompt_validated/den Stage-4-Wizard (ui_interactive-Gate, unattended-sicher).")
        }
        # Jede read-Form mit /dev/tty-Redirect fangen (nicht nur `read -r`): die Gefahr
        # ist der Redirect selbst, nicht die gewaehlten read-Flags.
        if ($ln -match '\bread\b[^<]*<\s*/dev/tty' -and $allow -notcontains 'rawtty' -and $rel -ne 'provisioning/lib/common.sh') {
            $errors.Add("PROMPT-GATE-GUARD: $rel Zeile $($i+1) liest roh von /dev/tty -- Eingaben laufen ueber ui_input (gum+plain, ui_interactive-Gate); rohe Reads sind nur den --yes-Confirms/dem Bootstrap erlaubt.")
        }
    }
}
# Gate-Asserts: ui_input gatet ueber ui_interactive; ui_interactive prueft UNATTENDED; _prompt_validated nutzt beide.
$commonTxt = [System.IO.File]::ReadAllText((Join-Path $provDir 'lib\common.sh'), $Utf8NoBom)
if ($commonTxt -notmatch '(?s)ui_input\(\)\s*\{.{0,200}?ui_interactive') {
    $errors.Add("PROMPT-GATE-GUARD Selbst-Assert: common.sh ui_input() traegt kein ui_interactive-Gate (ohne das Gate fragt ui_input auch im unattended-Lauf).")
}
if ($commonTxt -notmatch 'ui_interactive\(\)\s*\{[^\n]*UNATTENDED') {
    $errors.Add("PROMPT-GATE-GUARD Selbst-Assert: common.sh ui_interactive() prueft UNATTENDED nicht (unattended-Garantie verloren?).")
}
if ($commonTxt -notmatch '(?s)ui_choose\(\)\s*\{.{0,200}?ui_interactive') {
    $errors.Add("PROMPT-GATE-GUARD Selbst-Assert: common.sh ui_choose() traegt kein ui_interactive-Gate (Picker wuerde den unattended-Pfad erreichen).")
}
if ($commonTxt -notmatch '(?s)ui_wait_key\(\)\s*\{.{0,200}?ui_interactive') {
    $errors.Add("PROMPT-GATE-GUARD Selbst-Assert: common.sh ui_wait_key() traegt kein ui_interactive-Gate (Tasten-Warten wuerde den unattended-Pfad erreichen).")
}
$relTxt = [System.IO.File]::ReadAllText((Join-Path $provDir 'lib\release_inputs.sh'), $Utf8NoBom)
if ($relTxt -notmatch '(?s)_prompt_validated\(\)\s*\{.*?ui_interactive') {
    $errors.Add("PROMPT-GATE-GUARD Selbst-Assert: release_inputs.sh _prompt_validated() nutzt ui_interactive nicht (Prompt-Gate-Kette gebrochen?).")
}

# ---------------------------------------------------------------
# (13) CLI-HELP-PARITAET: die CLI-Hilfe ist die eine Befehls-Referenz (Site/README verweisen nur
#     darauf, keine zweite Adresse) — also darf sie nie driften. Bidirektional je Dispatcher: jeder
#     case-Verb-Arm ist im help-Heredoc dokumentiert und jedes dokumentierte Verb hat einen Arm (Aliasse
#     mit '-'-Praefix + help/* exempt). Flags: provision.sh parse_args <-> usage() bidirektional. Selbst-Asserts
#     bei leerer Extraktion (nie still gruen).
# ---------------------------------------------------------------
function Get-CliCaseBlock([string]$Txt, [string]$Header) {
    $i = $Txt.IndexOf($Header)
    if ($i -lt 0) { return $null }
    $m = [regex]::Match($Txt.Substring($i), '(?m)^\s*esac\b')   # esac darf eingerueckt sein (Funktions-Body)
    if (-not $m.Success) { return $null }
    return $Txt.Substring($i, $m.Index)
}
function Get-CliArmVerbs([string]$Block) {
    $verbs = New-Object System.Collections.Generic.HashSet[string]
    # Nur lowercase-Tokens: Dispatcher-Verben sind per Konvention klein — Prosa-Woerter in
    # Meldungs-Strings ("... Abbruch)") beginnen gross und fallen so heraus.
    foreach ($m in [regex]::Matches($Block, '(?m)^\s*([a-z*][A-Za-z0-9|_*-]*)\)')) {
        $first = ($m.Groups[1].Value -split '\|')[0]
        if ($first -in @('help', '*')) { continue }
        if ($first.StartsWith('-')) { continue }   # reine Flag-Aliasse (--update, -V) sind exempt
        [void]$verbs.Add($first)
    }
    return $verbs
}
function Get-CliHelpVerbs([string]$Txt, [string]$HelpStart) {
    $i = $Txt.IndexOf($HelpStart)
    if ($i -lt 0) { return $null }
    $h = $Txt.IndexOf("<<'EOF'", $i)   # erst AB dem Heredoc-Start lesen (sonst zaehlt `cat >&2 <<'EOF'` als Verb)
    if ($h -lt 0) { return $null }
    $j = $Txt.IndexOf("`nEOF", $h)
    if ($j -lt 0) { return $null }
    $block = $Txt.Substring($h, $j - $h)
    $verbs = New-Object System.Collections.Generic.HashSet[string]
    foreach ($m in [regex]::Matches($block, '(?m)^  ([a-z][a-z-]*)\b')) {
        if ($m.Groups[1].Value -ne 'help') { [void]$verbs.Add($m.Groups[1].Value) }   # help = exempter Arm
    }
    return $verbs
}
$cliTargets = @(
    @{ Rel = 'provisioning/templates/lifeagents.tpl'; Case = 'case "$cmd" in';  Help = 'usage() {' },
    @{ Rel = 'provisioning/lib/pkg_lifecycle.sh';     Case = 'case "$verb" in'; Help = 'help|--help|-h)' },
    @{ Rel = 'provisioning/lib/config_cli.sh';        Case = 'case "$verb" in'; Help = 'help|--help|-h)' },
    @{ Rel = 'provisioning/lib/household_cli.sh';     Case = 'case "$verb" in'; Help = 'help|--help|-h)' },
    @{ Rel = 'provisioning/lib/backup_cli.sh';        Case = 'case "$verb" in'; Help = 'help|--help|-h)' }
)
foreach ($t in $cliTargets) {
    $p = Join-Path $RepoRoot ($t.Rel -replace '/', '\')
    if (-not (Test-Path $p)) { $errors.Add("CLI-HELP Selbst-Assert: $($t.Rel) fehlt."); continue }
    $txt = [System.IO.File]::ReadAllText($p, $Utf8NoBom)
    $block = Get-CliCaseBlock $txt $t.Case
    $arms  = if ($null -ne $block) { Get-CliArmVerbs $block } else { $null }
    $docs  = Get-CliHelpVerbs $txt $t.Help
    if ($null -eq $arms -or $arms.Count -lt 2) { $errors.Add("CLI-HELP Selbst-Assert: $($t.Rel) Dispatcher-Arme nicht extrahierbar (Struktur-Drift?)."); continue }
    if ($null -eq $docs -or $docs.Count -lt 2) { $errors.Add("CLI-HELP Selbst-Assert: $($t.Rel) Help-Text nicht extrahierbar (Struktur-Drift?)."); continue }
    foreach ($v in $arms) {
        if (-not $docs.Contains($v)) {
            $errors.Add("CLI-HELP FEHLT: $($t.Rel) hat den Verb-Arm '$v', aber die Hilfe dokumentiert ihn nicht -- niemand erfaehrt, dass der Befehl existiert (die Hilfe ist die eine Befehls-Referenz). Den Verb im help-Heredoc ergaenzen.")
        }
    }
    foreach ($v in $docs) {
        if (-not $arms.Contains($v)) {
            $errors.Add("CLI-HELP ORPHAN: $($t.Rel) Hilfe dokumentiert '$v', aber der Dispatcher hat keinen Arm dazu (toter Doku-Eintrag/Tippfehler).")
        }
    }
}
# Flag-Paritaet: provision.sh bidirektional.
function Get-CliFlags([string]$Txt, [string]$Start, [string]$End) {
    $i = $Txt.IndexOf($Start); if ($i -lt 0) { return $null }
    $j = $Txt.IndexOf($End, $i); if ($j -lt 0) { $j = $Txt.Length }
    $flags = New-Object System.Collections.Generic.HashSet[string]
    foreach ($m in [regex]::Matches($Txt.Substring($i, $j - $i), '--[a-z][a-z-]+')) { [void]$flags.Add($m.Value) }
    return $flags
}
$provTxt = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning\provision.sh'), $Utf8NoBom)
$provArm = Get-CliFlags $provTxt 'parse_args() {' "`n}"
$provDoc = Get-CliFlags $provTxt 'usage() {' "`nEOF"
if ($null -eq $provArm -or $provArm.Count -lt 3 -or $null -eq $provDoc -or $provDoc.Count -lt 3) {
    $errors.Add("CLI-HELP Selbst-Assert: provision.sh Flags nicht extrahierbar (parse_args/usage-Struktur-Drift?).")
} else {
    foreach ($f in $provArm) { if (-not $provDoc.Contains($f)) { $errors.Add("CLI-HELP FEHLT: provision.sh parse_args kennt '$f', aber usage() dokumentiert es nicht.") } }
    foreach ($f in $provDoc) { if (-not $provArm.Contains($f)) { $errors.Add("CLI-HELP ORPHAN: provision.sh usage() dokumentiert '$f', aber parse_args kennt es nicht.") } }
}

# ---------------------------------------------------------------
# (14) ADVISOR metric_key-NAMING (Pattern-Paritaet -> finance-Standard "schlicht"): ein alert-metric_key in
#     packages/<pkg>/db/migrations/R__fn_advisor_review.sql darf nie mit dem eigenen Domaenen-Praefix '<pkg>_'
#     beginnen. Die Domaene lebt bereits in core.notification_state.source ('advisor:<domain>[:pid]', vom
#     Wrapper fn_advisor_review_evaluate gesetzt) -- ein Domaenen-Praefix im metric_key ist redundant
#     (finance-Beispiele: plan_staleness/emergency_reserve). Deckt beide Emit-Formen: die
#     jsonb_build_object-Form ('metric_key','<val>') und die Helfer-Form
#     core.fn_staleness_alert('<val>',...) (erstes Argument). pkg = physischer Ort (== advisor-domain).
# ---------------------------------------------------------------
foreach ($f in (Get-ChildItem (Join-Path $pkgDir '*\db\migrations\R__fn_advisor_review.sql') -File -ErrorAction SilentlyContinue)) {
    $pkg = if (($f.FullName -replace '\\','/') -match 'packages/([^/]+)/db/') { $Matches[1] } else { $null }
    if (-not $pkg) { continue }
    $sql = [System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom)
    # metric_key-Emit-Positionen mit dem eigenen '<pkg>_'-Praefix (String-Konkatenation statt Interpolation,
    # damit '$pfx_' nicht als Variable gelesen wird):
    $re = "(?:'metric_key'\s*,\s*|fn_staleness_alert\s*\(\s*)'" + [regex]::Escape($pkg) + "_"
    if ([regex]::IsMatch($sql, $re)) {
        $errors.Add("ADVISOR metric_key-NAMING: packages/$pkg/db/migrations/R__fn_advisor_review.sql emittiert einen metric_key mit dem eigenen Domaenen-Praefix '${pkg}_' -- die Domaene traegt bereits core.notification_state.source ('advisor:$pkg'); der Praefix ist redundant. Schlicht benennen (finance-Standard, s. packages/core/CLAUDE.md Advisor-Registry).")
    }
}

# ---------------------------------------------------------------
# (15) OWNER-ANZEIGE + FAKTEN-SKELETTE (docs/package-contract.md §2):
#     (a) jedes Paket traegt Anzeigename + Einzeiler im Textkatalog (<pkg>.package.name|summary in locales/de.json;
#         Recap, Picker, /help, Begruessung, Onboarding-Menue, §3.11). Die Manifest-Felder display_name/summary,
#         cron_labels-Texte, commands.description, catalog-Texte und sections.json label sind retired (Muster
#         facts_display, 16b) -> ein Rueckfall ist ein Fehler (sonst zwei Adressen fuer einen Fakt).
#     (b) jeder `context_skeletons`-Key ist auch ein `context_validators`-Key desselben Pakets (ein Skelett ohne
#         Validator waere vom Haushalts-Schreibpfad core.fn_facts_context_allowed nie beschreibbar = tote Zeile)
#         und traegt ein `facts`-Objekt (der Seeder schreibt es als Start-Sidecar); er ist nicht per_user (das
#         unsuffigierte Basis-Skelett wuerde nie beschrieben, docs/package-contract.md §3.3).
# ---------------------------------------------------------------
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    if ($null -eq $mf) { continue }
    $deF  = Join-Path $pdir.FullName 'locales\de.json'
    $deLc = if (Test-Path $deF) { [System.IO.File]::ReadAllText($deF, $Utf8NoBom) | ConvertFrom-Json } else { [pscustomobject]@{} }
    foreach ($sfx in 'name', 'summary') {
        if ([string]::IsNullOrWhiteSpace([string]$deLc."$pkg.package.$sfx")) {
            $errors.Add("OWNER-ANZEIGE: packages/$pkg/locales/de.json hat keinen Text '$pkg.package.$sfx' (Anzeigename/Einzeiler fuer Recap/Picker/Begruessung/Menue, docs/package-contract.md §3.11).")
        }
    }
    foreach ($fld in 'display_name', 'summary') {
        if ($mf.PSObject.Properties.Name -contains $fld) { $errors.Add("RETIRED: packages/$pkg/manifest.json traegt noch '$fld' — der Text steht im Katalog ($pkg.package.*, §3.11).") }
    }
    if ($mf.cron_labels) {
        foreach ($p in $mf.cron_labels.PSObject.Properties) {
            if ($p.Name -notin @('_comment', 'list', 'person', 'mandatory')) { $errors.Add("RETIRED: packages/$pkg/manifest.json cron_labels.$($p.Name) — nur noch cron_labels.list (Haushalt) + .person (je Person) + .mandatory (Pflicht, nur Anzeige), Texte im Katalog ($pkg.cron.<key>.*).") }
        }
    }
    if ($mf.catalog) {
        foreach ($c in @($mf.catalog.categories) + @($mf.catalog.tail)) {
            if ($null -eq $c) { continue }
            foreach ($fld in 'key', 'title', 'description', 'body') {
                if ($c.PSObject.Properties.Name -contains $fld) { $errors.Add("RETIRED: packages/$pkg/manifest.json catalog-Eintrag traegt noch '$fld' — Struktur {id, ord}, Texte im Katalog ($pkg.help.<id>.*).") }
            }
            if ([string]::IsNullOrEmpty([string]$c.id)) { $errors.Add("CATALOG: packages/$pkg/manifest.json catalog-Eintrag ohne 'id'.") }
        }
        if ($mf.catalog.PSObject.Properties.Name -contains 'fragment') { $errors.Add("RETIRED: packages/$pkg/manifest.json catalog.fragment — der Fragment-Pfad ist Konvention (seed/capabilities_catalog/<lang>.fragment.md).") }
    }
    $secF = Join-Path $pdir.FullName 'onboarding\sections.json'
    if (Test-Path $secF) {
        $secs = [System.IO.File]::ReadAllText($secF, $Utf8NoBom) | ConvertFrom-Json
        foreach ($s in $secs) {
            if ($s.PSObject.Properties.Name -contains 'label') { $errors.Add("RETIRED: packages/$pkg/onboarding/sections.json '$($s.key)' traegt noch 'label' — der Text steht im Katalog ($pkg.onboarding.$($s.key)).") }
            elseif ([string]::IsNullOrWhiteSpace([string]$deLc."$pkg.onboarding.$($s.key)")) { $errors.Add("ONBOARDING: packages/$pkg/locales/de.json hat keinen Text '$pkg.onboarding.$($s.key)'.") }
        }
    }
    if ($mf.PSObject.Properties.Name -contains 'context_skeletons' -and $null -ne $mf.context_skeletons) {
        $vals = @()
        if ($mf.PSObject.Properties.Name -contains 'context_validators' -and $null -ne $mf.context_validators) {
            $vals = @($mf.context_validators.PSObject.Properties | Where-Object { $_.Name -ne '_comment' } | ForEach-Object { $_.Name })
        }
        foreach ($p in $mf.context_skeletons.PSObject.Properties) {
            if ($p.Name -eq '_comment') { continue }
            if ($vals -notcontains $p.Name) {
                $errors.Add("FACTS-SKELETT: packages/$pkg/manifest.json context_skeletons '$($p.Name)' hat keinen context_validators-Eintrag -- das Skelett waere ueber den Haushalts-Schreibpfad nie beschreibbar.")
            }
            $scope = if ($mf.PSObject.Properties.Name -contains 'context_scopes' -and $null -ne $mf.context_scopes -and $mf.context_scopes.PSObject.Properties.Name -contains $p.Name) { [string]$mf.context_scopes.($p.Name).scope } else { '' }
            if ($scope -eq 'per_user') {
                $errors.Add("FACTS-SKELETT: packages/$pkg/manifest.json context_skeletons '$($p.Name)' ist per_user -- ein Skelett ohne Personen-Suffix wuerde nie beschrieben (per_user legt fn_set_context_facts beim ersten Schreiben als <base>__<person_id> an).")
            }
            if ($null -eq $p.Value.facts -or $p.Value.facts -isnot [System.Management.Automation.PSCustomObject]) {
                $errors.Add("FACTS-SKELETT: packages/$pkg/manifest.json context_skeletons '$($p.Name)' braucht ein 'facts'-Objekt (Start-Sidecar).")
            }
        }
    }
}

# Vormerkungen schliessen: advisors.<domain>.handoff_tools nennt je Art aus
# dem kind-CHECK von agent.handoff_tasks die Werkzeuge, die eine Vormerkung erfuellen koennen. Jedes muss handoff_task_id
# im Start-Knoten (Build-Trigger), in der Schreib-Nutzlast (-Params von New-FnWriteGate) und in der Bindung des
# handoff_agent tragen, und seine Write-fn muss <pkg>.fn_with_handoff mit der eigenen Signatur rufen (sonst bleibt die
# Vormerkung still offen). Gegenrichtung: ein Werkzeug des Pakets mit handoff_task_id im Start-Knoten steht in der Liste.
function Test-HandoffTools([string]$Pkg, [string]$PkgDir, [string]$Domain, $Adv) {
    $out = New-Object System.Collections.Generic.List[string]
    $where = "advisors '$Domain'.handoff_tools in packages/$pkg/manifest.json"
    $init = Join-Path $RepoRoot 'packages\core\db\agent.advisor_init.sql'
    $kinds = @()
    $km = [regex]::Match([System.IO.File]::ReadAllText($init), "kind\s+text\s+NOT NULL CHECK \(kind IN \(([^)]*)\)\)")
    if ($km.Success) { $kinds = @([regex]::Matches($km.Groups[1].Value, "'([a-z_]+)'") | ForEach-Object { $_.Groups[1].Value }) }
    if (-not $kinds.Count) { $out.Add("HANDOFF-TOOLS: kind-CHECK von agent.handoff_tasks in packages/core/db/agent.advisor_init.sql nicht lesbar -- Pruefung kann nicht laufen."); return $out }
    $ht = if ($Adv.PSObject.Properties.Name -contains 'handoff_tools') { $Adv.handoff_tools } else { $null }
    if ($null -eq $ht) { $out.Add("HANDOFF-TOOLS: $where fehlt -- ohne Liste prueft niemand, ob ein Schreib-Werkzeug die Vormerkung abschliesst."); return $out }
    $listed = @()
    foreach ($k in $kinds) {
        if ($ht.PSObject.Properties.Name -notcontains $k -or @($ht.$k).Count -eq 0) { $out.Add("HANDOFF-TOOLS: $where nennt fuer die Art '$k' kein Werkzeug."); continue }
        $listed += @($ht.$k)
    }
    foreach ($k in @($ht.PSObject.Properties.Name)) { if ($kinds -notcontains $k) { $out.Add("HANDOFF-TOOLS: $where nennt die Art '$k', die agent.handoff_tasks nicht kennt.") } }
    $toolsDir = Join-Path $PkgDir 'build\workflows\tools'
    $agentFile = Join-Path $PkgDir ('build\workflows\' + [string]$Adv.handoff_agent + '.ps1')
    $agentSrc = if (Test-Path $agentFile) { [System.IO.File]::ReadAllText($agentFile) } else { '' }
    foreach ($tool in @($listed | Sort-Object -Unique)) {
        $f = Join-Path $toolsDir "$tool.ps1"
        if (-not (Test-Path $f)) { $out.Add("HANDOFF-TOOLS: $where nennt '$tool', aber packages/$pkg/build/workflows/tools/$tool.ps1 fehlt."); continue }
        $src = [System.IO.File]::ReadAllText($f)
        $trig = [regex]::Match($src, 'Build-Trigger\s+@\(([^)]*)\)', 'Singleline')
        if (-not $trig.Success -or $trig.Groups[1].Value -notmatch "'handoff_task_id'") { $out.Add("HANDOFF-TOOLS: tools/$tool.ps1 hat handoff_task_id nicht im Build-Trigger -- der Wert kaeme als undefined an.") }
        if ($src -notmatch "handoff_task_id\s*=\s*'\`$\(''Start''\)\.item\.json\.handoff_task_id'") { $out.Add("HANDOFF-TOOLS: tools/$tool.ps1 reicht handoff_task_id nicht in die Schreib-Nutzlast (-Params) -- die fn sieht ihn nie.") }
        if ($src -notmatch "chat_id\s*=\s*'\`$\(''Start''\)\.item\.json\.chat_id'") { $out.Add("HANDOFF-TOOLS: tools/$tool.ps1 reicht chat_id nicht in die Schreib-Nutzlast -- fn_with_handoff prueft die Person daraus.") }
        $fnm = [regex]::Match($src, "New-FnWriteGate\s+-Fn\s+'([a-z_]+)\.(fn_[a-z0-9_]+)'")
        if (-not $fnm.Success) { $out.Add("HANDOFF-TOOLS: tools/$tool.ps1 hat keinen New-FnWriteGate -Fn '<schema>.fn_<name>' -- Write-fn nicht bestimmbar."); continue }
        $sig = "$($fnm.Groups[1].Value).$($fnm.Groups[2].Value)(jsonb)"
        $rf = Join-Path $PkgDir ("db\migrations\R__" + $fnm.Groups[2].Value + '.sql')
        $rsrc = if (Test-Path $rf) { [System.IO.File]::ReadAllText($rf) } else { '' }
        if ($rsrc -notmatch ([regex]::Escape("$Pkg.fn_with_handoff('$sig'::regprocedure"))) { $out.Add("HANDOFF-TOOLS: $sig (tools/$tool.ps1) ruft $Pkg.fn_with_handoff('$sig'::regprocedure, p) nicht -- ein gesetzter handoff_task_id wuerde still verschluckt, die Vormerkung bliebe offen.") }
        $bind = [regex]::Match($agentSrc, "New-ToolWorkflowNode\s+'tool_$([regex]::Escape($tool))'[\s\S]*?\)\s+@\(\s*-?\d+\s*,\s*-?\d+\s*\)")
        if (-not $bind.Success -or $bind.Value -notmatch "@\('handoff_task_id'") { $out.Add("HANDOFF-TOOLS: Bindung tool_$tool in $([string]$Adv.handoff_agent).ps1 ohne handoff_task_id -- der Buchhalter kann die Vormerkung nicht mitgeben.") }
    }
    foreach ($tf in @(Get-ChildItem $toolsDir -Filter '*.ps1' -ErrorAction SilentlyContinue)) {
        $tn = $tf.BaseName
        if ($tn -like '*handoff*' -or $listed -contains $tn) { continue }
        $trig = [regex]::Match([System.IO.File]::ReadAllText($tf.FullName), 'Build-Trigger\s+@\(([^)]*)\)', 'Singleline')
        if ($trig.Success -and $trig.Groups[1].Value -match "'handoff_task_id'") { $out.Add("HANDOFF-TOOLS: tools/$tn.ps1 nimmt handoff_task_id, steht aber nicht in $where -- Art zuordnen.") }
    }
    return $out
}

# Teile des Plan-Gespraechs (advisors.<domain>.stages) = Katalog-Keys <pkg>.plan_section.*: ohne stages reiht core.fn_advisor_parts
# alphabetisch (career: Weg vor Ausgangslage), ein fehlender Teil kaeme nie an die Reihe, ein unbekannter haette keinen Namen.
function Test-AdvisorStages([string]$Pkg, $Spec, [string[]]$CatalogKeys) {
    $pre = "$Pkg.plan_section."
    $want = @($CatalogKeys | Where-Object { $_ -cmatch "^$([regex]::Escape($pre))[a-z0-9_]+$" } | ForEach-Object { $_.Substring($pre.Length) })
    if (-not $want.Count) { return }
    $have = @(foreach ($s in @($Spec.stages)) { foreach ($k in @($s.sections)) { if ($k -is [string]) { $k } elseif ($k) { [string]$k.key } } })
    $miss = @($want | Where-Object { $have -cnotcontains $_ }); $extra = @($have | Where-Object { $want -cnotcontains $_ })
    if ($miss.Count) { "stages ohne Teil: $($miss -join ', ') (steht als $pre* im Katalog)" }
    if ($extra.Count) { "stages mit Teil ohne Katalog-Text: $($extra -join ', ')" }
}
$stSpec = '{"stages":[{"key":"plan","sections":["b",{"key":"a"}]}]}' | ConvertFrom-Json
if (@(Test-AdvisorStages 'x' $stSpec @('x.plan_section.a', 'x.plan_section.b')).Count -or @(Test-AdvisorStages 'x' ([pscustomobject]@{}) @('x.plan_section.a')).Count -ne 1 -or
    @(Test-AdvisorStages 'x' $stSpec @('x.plan_section.a', 'x.plan_section.c')).Count -ne 2) { $errors.Add("ADVISOR-STAGES Selbst-Assert: fehlende oder fremde Teile werden nicht erkannt.") }

# Paket-fns rund um die Vormerkungen (advisors.<domain>.handoff_check_fn, handoff_diff_fn, entry_effects_fn, handoff_item_fn): Core ruft sie
# dynamisch und behandelt eine fehlende oder falsch signierte fn, als gaebe es keine; ein Tippfehler bliebe also still. Darum:
# eigene Paket-fn <pkg>.fn_*, nur mit handoff_agent (sonst traegt niemand ein), feste Signatur und RETURNS jsonb.
$script:HandoffFnArgs = @{ handoff_check_fn = '(?:\w+\s+)?jsonb'; handoff_diff_fn = '(?:\w+\s+)?(?:int|integer|int4)'; entry_effects_fn = '(?:\w+\s+)?text'; handoff_item_fn = '(?:\w+\s+)?jsonb' }
$script:HandoffFnSignature = @{ handoff_check_fn = '(jsonb)'; handoff_diff_fn = '(int)'; entry_effects_fn = '(text)'; handoff_item_fn = '(jsonb)' }
function Test-HandoffFnField([string]$Pkg, [string]$Field, [string]$Fn, [bool]$HasAgent, [string]$SqlText) {
    if (-not $HasAgent) { return "$Field ohne handoff_agent -- niemand traegt die Vormerkungen ein, die fn liefe ins Leere." }
    if ($Fn -cnotmatch "^$([regex]::Escape($Pkg))\.fn_[a-z0-9_]+$") { return "$Field '$Fn' muss eine fn im eigenen Schema sein ($Pkg.fn_<name>, lowercase) -- Seeder und DB-CHECK lehnen die Zeile sonst ab." }
    $arg = $script:HandoffFnArgs[$Field]
    $want = "(?is)CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+$([regex]::Escape($Fn))\s*\(\s*$arg\s*\)\s*RETURNS\s+jsonb\b"
    $code = [regex]::Replace([regex]::Replace($SqlText, '(?s)/\*.*?\*/', ' '), '(?m)--.*$', '')
    if ($code -notmatch $want) {
        return "$Field '$Fn' ist nicht als $Fn$($script:HandoffFnSignature[$Field]) RETURNS jsonb im Paket definiert -- Core faende sie nicht und taete, als gaebe es keine."
    }
}
foreach ($sa in @(
    @{ n = 'Vorpruefung passt';   f = 'handoff_check_fn'; fn = 'x.fn_c'; a = $true;  sql = 'CREATE OR REPLACE FUNCTION x.fn_c(p jsonb) RETURNS jsonb';             bad = $false },
    @{ n = 'Unterschied passt';   f = 'handoff_diff_fn';  fn = 'x.fn_d'; a = $true;  sql = "CREATE OR REPLACE FUNCTION x.fn_d(p_task_id int)`nRETURNS jsonb";     bad = $false },
    @{ n = 'Folge-Zeile passt';   f = 'entry_effects_fn'; fn = 'x.fn_e'; a = $true;  sql = 'CREATE OR REPLACE FUNCTION x.fn_e(p_domain text) RETURNS jsonb';       bad = $false },
    @{ n = 'Folge-Zeile falsch';  f = 'entry_effects_fn'; fn = 'x.fn_e'; a = $true;  sql = 'CREATE FUNCTION x.fn_e(p jsonb) RETURNS jsonb';                        bad = $true },
    @{ n = 'Bild-Zeile passt';    f = 'handoff_item_fn'; fn = 'x.fn_i'; a = $true;  sql = 'CREATE OR REPLACE FUNCTION x.fn_i(p jsonb) RETURNS jsonb';             bad = $false },
    @{ n = 'Bild-Zeile falsch';   f = 'handoff_item_fn'; fn = 'x.fn_i'; a = $true;  sql = 'CREATE FUNCTION x.fn_i(p_domain text) RETURNS jsonb';                bad = $true },
    @{ n = 'ohne handoff_agent';  f = 'handoff_check_fn'; fn = 'x.fn_c'; a = $false; sql = 'CREATE FUNCTION x.fn_c(p jsonb) RETURNS jsonb';                        bad = $true },
    @{ n = 'fremdes Schema';      f = 'handoff_check_fn'; fn = 'y.fn_c'; a = $true;  sql = 'CREATE FUNCTION y.fn_c(p jsonb) RETURNS jsonb';                        bad = $true },
    @{ n = 'ohne fn_-Vorsilbe';   f = 'handoff_diff_fn';  fn = 'x.diff'; a = $true;  sql = 'CREATE FUNCTION x.diff(p int) RETURNS jsonb';                          bad = $true },
    @{ n = 'fn fehlt';            f = 'handoff_check_fn'; fn = 'x.fn_c'; a = $true;  sql = 'CREATE FUNCTION x.fn_other(p jsonb) RETURNS jsonb';                    bad = $true },
    @{ n = 'falsche Signatur';    f = 'handoff_diff_fn';  fn = 'x.fn_d'; a = $true;  sql = 'CREATE FUNCTION x.fn_d(p jsonb) RETURNS jsonb';                        bad = $true },
    @{ n = 'zweites Argument';    f = 'handoff_check_fn'; fn = 'x.fn_c'; a = $true;  sql = 'CREATE FUNCTION x.fn_c(p jsonb, q text) RETURNS jsonb';                bad = $true },
    @{ n = 'nur im Zeilenkommentar'; f = 'handoff_check_fn'; fn = 'x.fn_c'; a = $true; sql = '-- CREATE FUNCTION x.fn_c(p jsonb) RETURNS jsonb';                  bad = $true },
    @{ n = 'nur im Blockkommentar';  f = 'handoff_check_fn'; fn = 'x.fn_c'; a = $true; sql = "/*`nCREATE FUNCTION x.fn_c(p jsonb) RETURNS jsonb`n*/";               bad = $true })) {
    if ([bool](Test-HandoffFnField 'x' $sa.f $sa.fn $sa.a $sa.sql) -ne $sa.bad) { $errors.Add("HANDOFF-FN Selbst-Assert '$($sa.n)': erwartet Fund=$($sa.bad) -- Check 16c ist defekt.") }
}

# Werkzeug-Form der Vorpruefung: definiert ein Paket <pkg>.fn_handoff_tool_spec() (Vorpruefung, Unterschied und Abschluss der
# Vormerkung lesen sie), muss sie zu den Werkzeugen passen: dieselben Werkzeuge wie handoff_tools, je Werkzeug 'kinds' = die Arten,
# unter denen es dort steht, und 'inputs' = die Build-Trigger-Felder ohne handoff_task_id. Sonst baute die Vorpruefung Aufrufe, die
# das Werkzeug nicht versteht. Erwartete Form je Eintrag: '<tool>', jsonb_build_object('kinds', jsonb_build_array(...), ...,
# 'inputs', jsonb_build_array(...), ...).
function Get-HandoffSpecFindings([string]$SpecSql, [hashtable]$ToolKinds, [hashtable]$ToolInputs) {
    $out = New-Object System.Collections.Generic.List[string]
    $code = [regex]::Replace([regex]::Replace($SpecSql, '(?s)/\*.*?\*/', ' '), '(?m)--.*$', '')
    $heads = @([regex]::Matches($code, "'([a-z_]+)'\s*,\s*jsonb_build_object\s*\(\s*'kinds'\s*,\s*jsonb_build_array\s*\(([^)]*)\)"))
    if (-not $heads.Count) { $out.Add('Werkzeug-Eintraege nicht lesbar (erwartet je Werkzeug zuerst kinds) -- die Pruefung kann nicht laufen.'); return $out }
    $names = { param($text) @([regex]::Matches($text, "'([a-z_0-9]+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique) }
    $seen = @()
    for ($i = 0; $i -lt $heads.Count; $i++) {
        $tool = $heads[$i].Groups[1].Value; $seen += $tool
        $end = if ($i + 1 -lt $heads.Count) { $heads[$i + 1].Index } else { $code.Length }
        $body = $code.Substring($heads[$i].Index, $end - $heads[$i].Index)
        if (-not $ToolKinds.ContainsKey($tool)) { $out.Add("'$tool' steht in keiner Liste von handoff_tools."); continue }
        $kinds = @(& $names $heads[$i].Groups[2].Value)
        $wantKinds = @($ToolKinds[$tool] | Sort-Object -Unique)
        if (($kinds -join ',') -cne ($wantKinds -join ',')) { $out.Add("'$tool': kinds '$($kinds -join ', ')', handoff_tools nennt es unter '$($wantKinds -join ', ')'.") }
        $in = [regex]::Match($body, "'inputs'\s*,\s*jsonb_build_array\s*\(([^)]*)\)")
        if (-not $in.Success) { $out.Add("'$tool' ohne inputs."); continue }
        if (-not $ToolInputs.ContainsKey($tool)) { $out.Add("'$tool': kein Build-Trigger gefunden."); continue }
        $have = @(& $names $in.Groups[1].Value)
        $want = @($ToolInputs[$tool] | Where-Object { $_ -ne 'handoff_task_id' } | Sort-Object -Unique)
        $missing = @($want | Where-Object { $have -cnotcontains $_ })
        $extra = @($have | Where-Object { $want -cnotcontains $_ })
        if ($missing.Count) { $out.Add("'$tool': inputs ohne Start-Knoten-Feld(er) $($missing -join ', ').") }
        if ($extra.Count) { $out.Add("'$tool': inputs nennt $($extra -join ', '), der Start-Knoten kennt das nicht.") }
    }
    foreach ($tool in @($ToolKinds.Keys | Sort-Object)) { if ($seen -cnotcontains $tool) { $out.Add("'$tool' (handoff_tools) fehlt.") } }
    return $out
}
$hsSpec = "SELECT jsonb_build_object('create_x', jsonb_build_object('kinds', jsonb_build_array('goal'), 'type', 'goal',`n 'inputs', jsonb_build_array('name','amount'), 'refs', jsonb_build_object('name', jsonb_build_object('type','goal'))),`n 'set_x', jsonb_build_object('kinds', jsonb_build_array('goal','other'), 'inputs', jsonb_build_array('name')));"
$hsKinds = @{ create_x = @('goal'); set_x = @('other', 'goal') }
$hsIn = @{ create_x = @('name', 'amount', 'handoff_task_id'); set_x = @('name', 'handoff_task_id') }
foreach ($sa in @(
    @{ n = 'passt';                sql = $hsSpec; k = $hsKinds; i = $hsIn; bad = $false },
    @{ n = 'neues Start-Feld';     sql = $hsSpec; k = $hsKinds; i = @{ create_x = @('name', 'amount', 'day'); set_x = @('name') }; bad = $true },
    @{ n = 'Feld nur in der Liste'; sql = $hsSpec; k = $hsKinds; i = @{ create_x = @('name'); set_x = @('name') }; bad = $true },
    @{ n = 'andere Art';           sql = $hsSpec; k = @{ create_x = @('other'); set_x = @('goal', 'other') }; i = $hsIn; bad = $true },
    @{ n = 'Werkzeug fehlt';       sql = $hsSpec; k = @{ create_x = @('goal'); set_x = @('goal', 'other'); del_x = @('goal') }; i = $hsIn; bad = $true },
    @{ n = 'Werkzeug zu viel';     sql = $hsSpec; k = @{ create_x = @('goal') }; i = $hsIn; bad = $true },
    @{ n = 'unlesbare Form';       sql = 'SELECT 1;'; k = $hsKinds; i = $hsIn; bad = $true })) {
    if ([bool]@(Get-HandoffSpecFindings $sa.sql $sa.k $sa.i).Count -ne $sa.bad) { $errors.Add("HANDOFF-SPEC Selbst-Assert '$($sa.n)': erwartet Fund=$($sa.bad) -- Check 16c ist defekt.") }
}
function Test-HandoffToolSpec([string]$Pkg, [string]$PkgDir, $Adv) {
    $spec = Join-Path $PkgDir 'db\migrations\R__fn_handoff_tool_spec.sql'
    if (-not (Test-Path $spec) -or $Adv.PSObject.Properties.Name -notcontains 'handoff_tools') { return }
    $toolKinds = @{}
    foreach ($k in $Adv.handoff_tools.PSObject.Properties) { foreach ($t in @($k.Value)) { $toolKinds["$t"] = @($toolKinds["$t"] | Where-Object { $_ }) + $k.Name } }
    $toolInputs = @{}
    foreach ($t in $toolKinds.Keys) {
        $f = Join-Path $PkgDir "build\workflows\tools\$t.ps1"
        if (-not (Test-Path $f)) { continue }
        $trig = [regex]::Match([System.IO.File]::ReadAllText($f, $Utf8NoBom), 'Build-Trigger\s+@\(([^)]*)\)', 'Singleline')
        if ($trig.Success) { $toolInputs[$t] = @([regex]::Matches($trig.Groups[1].Value, "'([a-z_0-9]+)'") | ForEach-Object { $_.Groups[1].Value }) }
    }
    foreach ($m in @(Get-HandoffSpecFindings ([System.IO.File]::ReadAllText($spec, $Utf8NoBom)) $toolKinds $toolInputs)) {
        "HANDOFF-SPEC: packages/$Pkg/db/migrations/R__fn_handoff_tool_spec.sql $m"
    }
}

# ---------------------------------------------------------------
# (16) FAKTEN-SCHICHT (docs/package-contract.md §2/§3.3):
#     (a) Gegenrichtung zu 15b: jeder household-skopierte context_validators-Key braucht ein context_skeletons-
#         Eintrag — agent.fn_set_context_facts legt household-Zeilen nie selbst an (Sichtbarkeit agent_name ist
#         paket-deklariert); ohne Skelett waere der Kontext im Betrieb nie beschreibbar.
#     (b) kein facts_display-Block mehr: die HITL-Beschriftungen der Fakten-Kontexte stehen im Textkatalog des
#         Pakets (<pkg>.facts.<ctx>.title/.<feld>; locale_lint prueft den Titel je context_validators-Kontext).
#     (c) advisors.<domain>.learn_notes=true nur fuer einen household-Plan-Kontext (per_user-Plan-Dokumente
#         sind suffigiert, core.fn_note_context_allowed vergleicht exakt -> ein Opt-in waere tot);
#         plan_step boolean, gaps_fn/readiness_fn im eigenen Schema und nur mit plan_step=true;
#         handoff_agent nur mit plan_step und nur ein Agent aus provides.agents des eigenen Pakets.
#         handoff_tools (Pflicht mit handoff_agent): je Vormerkungs-Art die Werkzeuge, die sie abschliessen (Test-HandoffTools).
#         handoff_check_fn/handoff_diff_fn/entry_effects_fn/handoff_item_fn: nur mit handoff_agent, eigene Paket-fn in fester Signatur (Test-HandoffFnField).
#         <pkg>.fn_handoff_tool_spec(): Werkzeuge, kinds und inputs passen zu handoff_tools und Start-Knoten (Test-HandoffToolSpec).
#     (d) keine Workflow-id in zwei Dateien (Rename ohne git mv -> import:workflow nimmt eine der beiden still).
#     (e) retired_workflows: eine stillgelegte id liegt nicht mehr im Baum und kein getrackter Workflow verweist
#         auf sie (sonst loeschte retire_workflows einen lebenden Pfad).
#     (f) retired_credentials: jeder Eintrag traegt name + type (Typ-Abgleich beim Loeschen) + env_keys-Liste; ein
#         stillgelegter Name steht NICHT im aktuellen credentials-Block und ein stillgelegter env-Key gehoert keinem
#         aktuellen Credential (sonst loeschte retire_credentials eine lebende Credential / einen lebenden Schluessel).
#     (Der Ratchet "Core nennt keinen Paket-Kontext-Namen" lebt in scripts/core_literal_lint.ps1; dessen Literal-Set
#      enthaelt die manifest-deklarierten Kontext-Namen, kein zweiter Mechanismus.)
# ---------------------------------------------------------------
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    if ($null -eq $mf) { continue }
    $prop = { param($o, $n) if ($o.PSObject.Properties.Name -contains $n -and $null -ne $o.$n) { $o.$n } else { $null } }
    $vals   = @(); $v = & $prop $mf 'context_validators'; if ($v) { $vals = @($v.PSObject.Properties | Where-Object { $_.Name -ne '_comment' } | ForEach-Object { $_.Name }) }
    $scopes = & $prop $mf 'context_scopes'
    $skels  = @(); $s = & $prop $mf 'context_skeletons'; if ($s) { $skels = @($s.PSObject.Properties | Where-Object { $_.Name -ne '_comment' } | ForEach-Object { $_.Name }) }
    $scopeOf = { param($n) if ($scopes -and $scopes.PSObject.Properties.Name -contains $n) { [string]$scopes.$n.scope } else { 'household' } }
    # (a)
    foreach ($n in $vals) {
        if ((& $scopeOf $n) -eq 'household' -and $skels -notcontains $n) {
            $errors.Add("FACTS-SKELETT FEHLT: packages/$pkg/manifest.json context_validators '$n' ist household-skopiert, hat aber kein context_skeletons-Eintrag -- agent.fn_set_context_facts legt household-Zeilen nie selbst an (Kontext waere nie beschreibbar).")
        }
    }
    # (b) facts_display ist abgeloest: die Beschriftungen leben im Textkatalog (<pkg>.facts.<ctx>.*, locale_lint)
    if ($null -ne (& $prop $mf 'facts_display')) {
        $errors.Add("FACTS-DISPLAY: packages/$pkg/manifest.json traegt noch einen facts_display-Block -- die Beschriftungen gehoeren in packages/$pkg/locales/*.json ($pkg.facts.<kontext>.title / .<feld>).")
    }
    # (c)
    $adv = & $prop $mf 'advisors'
    if ($adv) {
        foreach ($p in $adv.PSObject.Properties) {
            if ($p.Name -eq '_comment') { continue }
            # Typ-Check (Muster CALLBACK-SCHEMA member_permeable): der Seeder liest learn_notes strikt boolean -> ein
            # "true"-String/1 wuerde still als false geseedet; hier laut melden.
            if ($p.Value.PSObject.Properties.Name -contains 'learn_notes' -and $p.Value.learn_notes -isnot [bool]) {
                $errors.Add("LEARN-NOTES: packages/$pkg/manifest.json advisors '$($p.Name)'.learn_notes muss boolean sein (true/false), nicht '$($p.Value.learn_notes)' -- der Seeder wertet sonst still false.")
            }
            # own_review_cron (eigener Review-Cron -> die geteilten Advisor-Crons lassen die Domaene aus)
            # liest der Seeder ebenso strikt boolean.
            if ($p.Value.PSObject.Properties.Name -contains 'own_review_cron' -and $p.Value.own_review_cron -isnot [bool]) {
                $errors.Add("OWN-REVIEW-CRON: packages/$pkg/manifest.json advisors '$($p.Name)'.own_review_cron muss boolean sein (true/false), nicht '$($p.Value.own_review_cron)' -- der Seeder wertet sonst still false.")
            }
            # Onboarding-Plan-Schritt: plan_step strikt boolean (Seeder); gaps_fn/readiness_fn optional,
            # schema-qualifiziert im EIGENEN Paket-Schema (Seeder-Boundary + CHECK) und nur zusammen mit plan_step=true
            # (sonst liest sie niemand: core.fn_advisor_plan_status kennt nur plan_step-Zeilen).
            if ($p.Value.PSObject.Properties.Name -contains 'plan_step' -and $p.Value.plan_step -isnot [bool]) {
                $errors.Add("PLAN-STEP: packages/$pkg/manifest.json advisors '$($p.Name)'.plan_step muss boolean sein (true/false), nicht '$($p.Value.plan_step)' -- der Seeder wertet sonst still false.")
            }
            # plan_step braucht ein Router-Ziel (der Orchestrator-Arm startet advisor_agent) und Onboarding-Abschnitte im
            # Paket (der Plan-Schritt steht hinter ihnen; sonst bricht erst build.ps1 in Get-AdvisorPlanStepList).
            if ($p.Value.plan_step -eq $true) {
                if ([string]$p.Value.advisor_agent -cnotmatch '^agent\.[a-z][a-z0-9_]*$') {
                    $errors.Add("PLAN-STEP: packages/$pkg/manifest.json advisors '$($p.Name)' hat plan_step=true, aber kein gueltiges advisor_agent (agent.<name>) -- der Plan-Knopf haette kein Ziel.")
                }
                if (-not (Test-Path (Join-Path $pdir.FullName 'onboarding\sections.json'))) {
                    $errors.Add("PLAN-STEP: packages/$pkg/manifest.json advisors '$($p.Name)' hat plan_step=true, aber packages/$pkg/onboarding/sections.json fehlt -- der Plan-Schritt steht hinter den Onboarding-Abschnitten des Pakets.")
                }
            }
            # Uebergabe Berater -> Buchhalter: handoff_agent ist Build-Datum (Orchestrator-Arm 'Handoff route?',
            # Parameter handoff_tasks am Plan-Tool) und muss ein Agent DIESES Pakets sein (provides.agents) -- sonst startete
            # [Durchgehen] einen fremden oder nicht existierenden Agenten. Nur mit plan_step (der Arm haengt am Plan-Weg).
            if ($p.Value.PSObject.Properties.Name -contains 'handoff_agent') {
                $ha = [string]$p.Value.handoff_agent
                $own = @(@($mf.provides.agents) | Where-Object { $null -ne $_ } | ForEach-Object { 'agent.' + $(if ($_ -is [string]) { $_ } else { [string]$_.name }) })
                if ($ha -cnotmatch '^agent\.[a-z][a-z0-9_]*$' -or $own -cnotcontains $ha) {
                    $errors.Add("HANDOFF-AGENT: packages/$pkg/manifest.json advisors '$($p.Name)'.handoff_agent '$ha' muss ein Agent aus provides.agents dieses Pakets sein (agent.<name>) -- [Durchgehen] haette sonst kein gueltiges Ziel.")
                }
                if ($p.Value.plan_step -ne $true) {
                    $errors.Add("HANDOFF-AGENT: packages/$pkg/manifest.json advisors '$($p.Name)'.handoff_agent ohne plan_step=true -- der Uebergabe-Arm haengt am Plan-Weg und wuerde nie gebaut.")
                }
                foreach ($e in @(Test-HandoffTools $pkg $pdir.FullName $p.Name $p.Value)) { $errors.Add($e) }
                foreach ($e in @(Test-HandoffToolSpec $pkg $pdir.FullName $p.Value)) { $errors.Add($e) }
            } elseif ($p.Value.PSObject.Properties.Name -contains 'handoff_tools') {
                $errors.Add("HANDOFF-TOOLS: packages/$pkg/manifest.json advisors '$($p.Name)'.handoff_tools ohne handoff_agent -- niemand traegt die Vormerkungen ein.")
            }
            $deJson = Join-Path $pdir.FullName 'locales\de.json'
            $deKeys = if (Test-Path $deJson) { @(([System.IO.File]::ReadAllText($deJson, $Utf8NoBom) | ConvertFrom-Json).PSObject.Properties.Name) } else { @() }
            foreach ($e in @(Test-AdvisorStages $pkg $p.Value $deKeys)) { $errors.Add("ADVISOR-STAGES: packages/$pkg/manifest.json advisors '$($p.Name)': $e") }
            # Das Karriere-Gespraech beginnt bei der Ausgangslage, der Weg kommt zuletzt.
            if ($p.Name -eq 'career' -and (@($p.Value.stages.sections) -join ',') -cne 'situation,targets,path') { $errors.Add("ADVISOR-STAGES: career muss die Teile situation, targets, path in dieser Reihenfolge fuehren.") }
            # plan_validate_fn braucht kein plan_step (liest nur die Pruefstelle); ein Tippfehler liesse den Seeder die ganze Zeile ueberspringen.
            if ($p.Value.PSObject.Properties.Name -contains 'plan_validate_fn') {
                if (-not (Test-PlanValidateFnName $pkg ([string]$p.Value.plan_validate_fn))) {
                    $errors.Add("PLAN-VALIDATE: packages/$pkg/manifest.json advisors '$($p.Name)'.plan_validate_fn '$($p.Value.plan_validate_fn)' muss eine fn im eigenen Schema sein ($pkg.<fn>, lowercase) -- der Seeder ueberspringt die Zeile sonst (Boundary).")
                }
            }
            foreach ($fk in @('gaps_fn', 'readiness_fn', 'rollout_fn', 'ask_data_fn')) {
                if ($p.Value.PSObject.Properties.Name -notcontains $fk) { continue }
                $fv = [string]$p.Value.$fk
                if ($fv -cnotmatch "^$([regex]::Escape($pkg))\.[a-z][a-z0-9_]*$") {   # -c: der DB-CHECK ist case-sensitiv
                    $errors.Add("PLAN-STEP: packages/$pkg/manifest.json advisors '$($p.Name)'.$fk '$fv' muss eine fn im eigenen Schema sein ($pkg.<fn>, lowercase) -- der Seeder ueberspringt die Zeile sonst (Boundary).")
                }
                if ($p.Value.plan_step -ne $true) {
                    $errors.Add("PLAN-STEP: packages/$pkg/manifest.json advisors '$($p.Name)'.$fk ohne plan_step=true -- wird nie gelesen (core.fn_advisor_plan_status kennt nur plan_step-Domains).")
                }
            }
            # ask_data_fn: core.fn_handle_plan_cb ruft sie als (text topic, text ref, text chat_id) -> jsonb; eine andere Signatur
            # faende to_regprocedure nicht, jeder Knopf bekaeme still "nichts mehr zu tun".
            if ($p.Value.PSObject.Properties.Name -contains 'ask_data_fn') {
                $askFn = [string]$p.Value.ask_data_fn
                $askSql = (Get-ChildItem (Join-Path $pdir.FullName 'db') -Recurse -Filter '*.sql' -ErrorAction SilentlyContinue | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName, $Utf8NoBom) }) -join "`n"
                $askCode = [regex]::Replace([regex]::Replace($askSql, '(?s)/\*.*?\*/', ' '), '(?m)--.*$', '')
                if ($askCode -notmatch "(?is)CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+$([regex]::Escape($askFn))\s*\(\s*\w+\s+text\s*,\s*\w+\s+text\s*,\s*\w+\s+text\s*\)\s*RETURNS\s+jsonb\b") {
                    $errors.Add("PLAN-STEP: packages/$pkg/manifest.json advisors '$($p.Name)'.ask_data_fn '$askFn' ist nicht als $askFn(text,text,text) RETURNS jsonb im Paket definiert -- der Berater-Knopf bekaeme nie Daten.")
                }
            }
            # alert_prompt_fn: core.fn_advisor_alert_prompts ruft sie als (jsonb alert, text chat_id) -> jsonb; eine andere Signatur
            # faende to_regprocedure nicht, jeder Punkt bliebe still Zeile der Sammel-Meldung.
            if ($p.Value.PSObject.Properties.Name -contains 'alert_prompt_fn') {
                $apFn = [string]$p.Value.alert_prompt_fn
                if ($apFn -cnotmatch "^$([regex]::Escape($pkg))\.fn_[a-z0-9_]+$") {
                    $errors.Add("ALERT-PROMPT: packages/$pkg/manifest.json advisors '$($p.Name)'.alert_prompt_fn '$apFn' muss eine fn im eigenen Schema sein ($pkg.fn_<name>, lowercase) -- der Seeder ueberspringt die Zeile sonst (Boundary).")
                }
                $apSql = (Get-ChildItem (Join-Path $pdir.FullName 'db') -Recurse -Filter '*.sql' -ErrorAction SilentlyContinue | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName, $Utf8NoBom) }) -join "`n"
                $apCode = [regex]::Replace([regex]::Replace($apSql, '(?s)/\*.*?\*/', ' '), '(?m)--.*$', '')
                if ($apCode -notmatch "(?is)CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+$([regex]::Escape($apFn))\s*\(\s*\w+\s+jsonb\s*,\s*\w+\s+text\s*\)\s*RETURNS\s+jsonb\b") {
                    $errors.Add("ALERT-PROMPT: packages/$pkg/manifest.json advisors '$($p.Name)'.alert_prompt_fn '$apFn' ist nicht als $apFn(jsonb,text) RETURNS jsonb im Paket definiert -- der Punkt bliebe still Zeile der Sammel-Meldung.")
                }
            }
            foreach ($fk in @($script:HandoffFnArgs.Keys | Sort-Object)) {
                if ($p.Value.PSObject.Properties.Name -notcontains $fk) { continue }
                $sqlText = (Get-ChildItem (Join-Path $pdir.FullName 'db') -Recurse -Filter '*.sql' -ErrorAction SilentlyContinue | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName, $Utf8NoBom) }) -join "`n"
                $msg = Test-HandoffFnField $pkg $fk ([string]$p.Value.$fk) ($p.Value.PSObject.Properties.Name -contains 'handoff_agent') $sqlText
                if ($msg) { $errors.Add("HANDOFF-FN: packages/$pkg/manifest.json advisors '$($p.Name)'.$msg") }
            }
            if ($p.Value.PSObject.Properties.Name -contains 'learn_notes' -and $p.Value.learn_notes -eq $true -and (& $scopeOf ([string]$p.Value.plan_context)) -ne 'household') {
                $errors.Add("LEARN-NOTES: packages/$pkg/manifest.json advisors '$($p.Name)' setzt learn_notes=true fuer den per_user-Plan-Kontext '$($p.Value.plan_context)' -- core.fn_note_context_allowed vergleicht exakt (suffigierte Plan-Dokumente) -> wirkungslos.")
            }
        }
    }
    # (e)
    $rw = & $prop $mf 'retired_workflows'
    if ($rw -and $rw.PSObject.Properties.Name -contains 'list') {
        foreach ($r in @($rw.list)) {
            $rid = [string]$r.id
            if ([string]::IsNullOrEmpty($rid) -or [string]::IsNullOrEmpty([string]$r.name)) { $errors.Add("RETIRED-WORKFLOW: packages/$pkg/manifest.json retired_workflows-Eintrag ohne id/name."); continue }
            if ($workflows.ContainsKey($rid)) { $errors.Add("RETIRED-WORKFLOW: packages/$pkg/manifest.json retired id '$rid' ($($r.name)) liegt noch im Baum ($($workflows[$rid].File)) -- retire_workflows wuerde einen ausgelieferten Workflow loeschen.") }
            foreach ($w in $workflows.Values) {
                if ((ConvertTo-Json $w.Json -Depth 50 -Compress) -match [regex]::Escape($rid)) {
                    $errors.Add("RETIRED-WORKFLOW: $($w.Name) verweist auf die stillgelegte id '$rid' ($($r.name)) -- erst den Verweis entfernen.")
                }
            }
        }
    }
    # (f)
    $rc = & $prop $mf 'retired_credentials'
    if ($rc -and $rc.PSObject.Properties.Name -contains 'list') {
        $liveNames = @(); $liveKeys = @()
        $cr = & $prop $mf 'credentials'
        if ($cr) {
            foreach ($c in @($cr.PSObject.Properties | Where-Object { $_.Name -ne '_comment' })) {
                $liveNames += [string]$c.Value.name
                if ($null -ne $c.Value.env) { $liveKeys += @($c.Value.env.PSObject.Properties | ForEach-Object { $_.Name }) }
            }
        }
        foreach ($r in @($rc.list)) {
            $rn = [string]$r.name
            if ([string]::IsNullOrEmpty($rn) -or [string]::IsNullOrEmpty([string]$r.type) -or
                -not ($r.PSObject.Properties.Name -contains 'env_keys') -or $r.env_keys -isnot [array]) {
                $errors.Add("RETIRED-CREDENTIAL: packages/$pkg/manifest.json retired_credentials-Eintrag braucht name, type und eine env_keys-Liste (ggf. leer).")
                continue
            }
            if ($liveNames -contains $rn) { $errors.Add("RETIRED-CREDENTIAL: packages/$pkg/manifest.json '$rn' ist stillgelegt UND im aktuellen credentials-Block -- retire_credentials wuerde eine lebende Credential loeschen.") }
            foreach ($k in @($r.env_keys)) {
                if ($liveKeys -contains [string]$k) { $errors.Add("RETIRED-CREDENTIAL: packages/$pkg/manifest.json env-Key '$k' ('$rn') ist stillgelegt, gehoert aber einem aktuellen Credential -- retire_credentials wuerde einen lebenden Schluessel loeschen.") }
            }
        }
    }
}
# (d)
foreach ($d in $wfIdDupes) { $errors.Add("WORKFLOW-ID DOPPELT: $d -- eine id gehoert genau einer Datei (Rename per git mv, nicht kopieren).") }

# ---------------------------------------------------------------
# (17) E2E-HOOK + (18) MONITOR-METHODEN-BLOCK (Core kennt kein Paket)
# ---------------------------------------------------------------
$seenMethods = @{}
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne 'core' })) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    if ($null -eq $mf) { continue }
    $migDir = Join-Path $pdir.FullName 'db\migrations'
    $fnText = ''
    if (Test-Path $migDir) {
        $fnText = (Get-ChildItem $migDir -Filter 'R__*.sql' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName, $Utf8NoBom) }) -join "`n"
    }
    # (17) eigenes Schema = eine Baseline-Init legt CREATE SCHEMA <pkg> an
    $ownsSchema = @(Get-ChildItem (Join-Path $pdir.FullName 'db') -Filter '*_init.sql' -ErrorAction SilentlyContinue |
        Where-Object { [System.IO.File]::ReadAllText($_.FullName, $Utf8NoBom) -match "(?im)CREATE\s+SCHEMA\s+IF\s+NOT\s+EXISTS\s+$([regex]::Escape($pkg))\s*;" }).Count -gt 0
    if ($ownsSchema -and $fnText -notmatch "(?is)CREATE\s+(OR\s+REPLACE\s+)?FUNCTION\s+$([regex]::Escape($pkg))\.fn_clear_e2e_data\s*\(\s*p_runid\s+text") {
        $errors.Add("E2E-HOOK FEHLT: packages/$pkg hat ein eigenes Schema, aber keinen Konventions-Hook $pkg.fn_clear_e2e_data(p_runid text) in packages/$pkg/db/migrations/R__*.sql -- agent.fn_clear_e2e_data bricht sonst ab (paperless-Muster: expliziter No-op, wenn das Paket keine E2E-Daten hat).")
    }
    # (18)
    if ($mf.PSObject.Properties.Name -contains 'monitor_acquisition_methods' -and $null -ne $mf.monitor_acquisition_methods) {
        foreach ($p in $mf.monitor_acquisition_methods.PSObject.Properties) {
            if ($p.Name -eq '_comment') { continue }
            $m = $p.Name
            if ($p.Value -isnot [PSCustomObject]) {
                $errors.Add("MONITOR-METHODE-SCHEMA: packages/$pkg/manifest.json monitor_acquisition_methods '$m' muss ein Objekt {acquire_fn, validate_fn, params_description} sein.")
                continue
            }
            if ($m -notmatch '^[a-z][a-z0-9_]*$' -or $m -in 'web_search', 'sql', 'none') {
                $errors.Add("MONITOR-METHODE: packages/$pkg/manifest.json monitor_acquisition_methods '$m' -- Name muss ^[a-z][a-z0-9_]*`$ sein und darf kein Core-Builtin (web_search|sql|none) ueberschreiben.")
            }
            if ($seenMethods.ContainsKey($m)) { $errors.Add("MONITOR-METHODE: '$m' von zwei Paketen deklariert ($($seenMethods[$m]), $pkg) -- Methoden sind global eindeutig (PK).") } else { $seenMethods[$m] = $pkg }
            foreach ($k in 'acquire_fn', 'validate_fn') {
                $fn = [string]$p.Value.$k
                if ($fn -notmatch "^$([regex]::Escape($pkg))\.fn_[a-z0-9_]+$") {
                    $errors.Add("MONITOR-METHODE: packages/$pkg/manifest.json '$m'.$k='$fn' muss eine fn im eigenen Schema sein ($pkg.fn_...).")
                } elseif ($fnText -notmatch "(?is)CREATE\s+(OR\s+REPLACE\s+)?FUNCTION\s+$([regex]::Escape($fn))\s*\(\s*p\s+jsonb\s*\)") {
                    $errors.Add("MONITOR-METHODE: packages/$pkg/manifest.json '$m'.$k -> $fn(p jsonb) ist in packages/$pkg/db/migrations/R__*.sql nicht definiert (tote Registry-Zeile).")
                }
            }
            # Die nutzer-sichtbare Bezeichnung steht im Textkatalog (<pkg>.monitor_method.<methode>, locale_lint prueft
            # die Vollstaendigkeit); im Manifest nur die LLM-Beschreibung (wird in die Monitor-Tool-Beschreibungen gebacken).
            $t = [string]$p.Value.params_description
            if ([string]::IsNullOrWhiteSpace($t) -or $t.Contains('`') -or $t.Contains('${')) {
                $errors.Add("MONITOR-METHODE: packages/$pkg/manifest.json '$m'.params_description leer oder mit Backtick/'`${' -- wird in die Tool-Beschreibung gebacken.")
            }
            if ($p.Value.PSObject.Properties.Name -contains 'label') {
                $errors.Add("MONITOR-METHODE: packages/$pkg/manifest.json '$m'.label -- die Bezeichnung gehoert in den Textkatalog ($pkg.monitor_method.$m in packages/$pkg/locales/*.json), nicht ins Manifest.")
            }
        }
    }
}
# (18b) core deklariert keinen Block: Core-Methoden sind Builtin-Zeilen in core.monitor_acquisition_methods_init.sql
# (der Seed wuerde einen core-Block sonst ungeprueft annehmen).
$coreMf = Read-Manifest 'core'
if ($null -ne $coreMf -and $coreMf.PSObject.Properties.Name -contains 'monitor_acquisition_methods') {
    $errors.Add("MONITOR-METHODE: packages/core/manifest.json darf keinen Block monitor_acquisition_methods tragen -- Core-Methoden sind Builtin-Zeilen in packages/core/db/core.monitor_acquisition_methods_init.sql.")
}

# ---------------------------------------------------------------
# (19) AGENTEN-ROUTING: Regeln im Kopf von lib/agent_routing.ps1 (gelten auch in build.ps1); ZWEI FORMEN meldet nur dieser Lint.
# ---------------------------------------------------------------
$routingMfs = @(Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue | ForEach-Object {
    $mfr = Read-Manifest $_.Name
    if ($null -ne $mfr) { @{ Path = "packages/$($_.Name)/manifest.json"; Json = $mfr } }
})
$routingRes = Get-AgentRouting $routingMfs
foreach ($re in $routingRes.Errors)   { $errors.Add("AGENTEN-ROUTING: $re") }
foreach ($rw in $routingRes.Warnings) { $warns.Add("AGENTEN-ROUTING: $rw") }
$wfByPackage = @{}
foreach ($w in $workflows.Values) { $wfByPackage[$w.Package] = @($wfByPackage[$w.Package]) + $w.Name }
foreach ($di in @(Get-DoubleFormIssue $routingMfs $wfByPackage)) { $errors.Add("ZWEI FORMEN: $di") }
function New-SynthMf([string]$Agents, [string]$Top = '') { @{ Path = 'synthetic'; Json = ('{"name":"zzp",' + $Top + '"provides":{"services":{"a":"agent.tool_y","b":{"workflow":"agent.zzp.tool_x"}},"agents":[' + $Agents + ']}}' | ConvertFrom-Json) } }
$synthOk = 'ok sentence. NOT for x -> agent.zzb.'
$synth = @(
    @{ n = 'sauber';                 mfs = @((New-SynthMf ('{"name":"zza","router_description":"' + $synthOk + '","order":1,"fallback_for":["attachment"]},{"name":"zzb","router_description":"b","order":2}'))); want = 0 },
    @{ n = 'leere Beschreibung';     mfs = @((New-SynthMf '{"name":"zza","router_description":"","order":1}')); want = 1 },
    @{ n = 'Tippfehler (Paket vorhanden)'; mfs = @((New-SynthMf '{"name":"zza","router_description":"NOT -> agent.zzp_advisr.","order":1}')); want = 1 },
    @{ n = 'Verweis auf abwesendes Paket'; mfs = @((New-SynthMf '{"name":"zza","router_description":"NOT -> agent.qqqqqq_advisor.","order":1}')); want = 0; warn = 1 },
    @{ n = 'Beinahe-Treffer (Tippfehler Agent)'; mfs = @((New-SynthMf '{"name":"zza","router_description":"x","order":1},{"name":"zzb","router_description":"NOT -> agent.zzaa.","order":2}')); want = 1 },
    @{ n = 'fallback_for als String'; mfs = @((New-SynthMf '{"name":"zza","router_description":"a","order":1,"fallback_for":"attachment"}')); want = 1 },
    @{ n = 'fallback_for unbekannt';  mfs = @((New-SynthMf '{"name":"zza","router_description":"a","order":1,"fallback_for":["voice"]}')); want = 1 },
    @{ n = 'fallback_for doppelt beansprucht'; mfs = @((New-SynthMf '{"name":"zza","router_description":"a","order":1,"fallback_for":["attachment"]},{"name":"zzb","router_description":"b","order":2,"fallback_for":["attachment"]}')); want = 1 },
    @{ n = 'runtime unbekannt'; mfs = @((New-SynthMf '{"name":"zza","router_description":"a","order":1}' '"runtime":"n8n",')); want = 1 },
    @{ n = 'fallback_for am orchestrator'; mfs = @((New-SynthMf '{"name":"orchestrator","router_description":"","order":0,"fallback_for":["attachment"]}')); want = 1 }
)
foreach ($sc in $synth) {
    $res = Get-AgentRouting $sc.mfs
    $got = @($res.Errors).Count
    if ($got -ne $sc.want) { $errors.Add("AGENTEN-ROUTING SELBST-ASSERT '$($sc.n)': erwartet $($sc.want) Fehler, gefunden $got -- die Pruefung in lib/agent_routing.ps1 ist defekt.") }
    $wantW = if ($sc.ContainsKey('warn')) { $sc.warn } else { 0 }
    if (@($res.Warnings).Count -ne $wantW) { $errors.Add("AGENTEN-ROUTING SELBST-ASSERT '$($sc.n)': erwartet $wantW Warnung(en), gefunden $(@($res.Warnings).Count) -- lib/agent_routing.ps1 defekt.") }
}
$mfN8n, $mfKern = '', '"runtime":"kern",' | ForEach-Object { New-SynthMf '{"name":"zza","router_description":"a","order":1}' $_ }
foreach ($sc in @(
    @{ n = 'Runtime je Eintrag'; got = @($mfN8n, $mfKern | ForEach-Object { (Get-AgentRouting @($_)).List[0].Runtime }) -join ','; want = 'n8n,kern' },
    @{ n = 'n8n mit Agenten-Ablauf'; got = @(Get-DoubleFormIssue @($mfN8n) @{ zzp = @('agent.zza') }).Count; want = 0 },
    @{ n = 'kern mit Agenten-Ablauf, Test-Eingang, Zeitplan'; got = @(Get-DoubleFormIssue @($mfKern) @{ zzp = @('agent.zza', 'agent.zza.test_harness', 'agent.zzp.cron_z') }).Count; want = 3 },
    @{ n = 'kern mit ausgenommenen Ablaeufen'; got = @(Get-DoubleFormIssue @($mfKern) @{ zzp = @('agent.orchestrator.main_route', 'agent.tool_y.test_harness', 'agent.zzp.tool_x', 'core.sub_zz') }).Count; want = 0 },
    @{ n = 'Vermittler-Ziele'; want = '0,1,1,0,1'; got = @(@('W1', ''), @('W2', ''), @('', ''), @('', 'kern'), @('', 'kern', 'zzb') | ForEach-Object {
        @(Get-DispatchTargetIssue ([pscustomobject]@{ workflow_id = $_[0]; runtime = $_[1]; package = 'zzp'; agent = ($_[2] ?? 'zza') }) @('W1') @('zzp/zza')).Count }) -join ',' })) {
    if ([string]$sc.got -cne [string]$sc.want) { $errors.Add("AGENTEN-ROUTING SELBST-ASSERT '$($sc.n)': erwartet $($sc.want), gefunden $($sc.got) -- lib/agent_routing.ps1 defekt.") }
}

# ---------------------------------------------------------------
# (19b) ONBOARDING-REIHENFOLGE (Menue/Weiter-Knopf); Gleichstand: haushaltsweit vor per_user, dann Name.
# ---------------------------------------------------------------
try { $null = Get-OnboardingPackageOrder $RepoRoot } catch { $errors.Add("ONBOARDING-REIHENFOLGE: $($_.Exception.Message)") }
function New-SynthOnbMf([string]$Name, [string]$Body) { @{ Path = "synthetic/$Name"; Json = ('{"name":"' + $Name + '"' + $Body + '}' | ConvertFrom-Json) } }
$onbSynth = @(
    @{ n = 'Konsument nach Lieferant'; want = 'zza,zzb'
       mfs = @((New-SynthOnbMf 'zzb' ',"consumes":{"reads":["zza.fn_x()"]}'), (New-SynthOnbMf 'zza' '')) },
    @{ n = 'Dienst-Konsum zaehlt';     want = 'zzb,zza'
       mfs = @((New-SynthOnbMf 'zza' ',"consumes":{"services":["zzb:svc"]}'), (New-SynthOnbMf 'zzb' '')) },
    @{ n = 'haushaltsweit vor per_user'; want = 'zzb,zza'
       mfs = @((New-SynthOnbMf 'zza' ',"context_scopes":{"c":{"scope":"per_user"}}'), (New-SynthOnbMf 'zzb' '')) },
    @{ n = 'Gleichstand nach Name';    want = 'zza,zzb'
       mfs = @((New-SynthOnbMf 'zzb' ''), (New-SynthOnbMf 'zza' '')) }
)
foreach ($sc in $onbSynth) {
    $got = (@(Get-OnboardingOrderFromManifests $sc.mfs) | ForEach-Object { $_.Package }) -join ','
    if ($got -ne $sc.want) { $errors.Add("ONBOARDING-REIHENFOLGE SELBST-ASSERT '$($sc.n)': erwartet $($sc.want), gefunden $got -- lib/agent_routing.ps1 defekt.") }
}
$cycThrown = $false
try { $null = Get-OnboardingOrderFromManifests @((New-SynthOnbMf 'zza' ',"consumes":{"reads":["zzb.f()"]}'), (New-SynthOnbMf 'zzb' ',"consumes":{"reads":["zza.f()"]}')) } catch { $cycThrown = $true }
if (-not $cycThrown) { $errors.Add("ONBOARDING-REIHENFOLGE SELBST-ASSERT 'Zyklus': kein Abbruch -- lib/agent_routing.ps1 defekt.") }

# ---------------------------------------------------------------
# (20) UTF-8-PFLICHT BEI DB-ANLAGE: postgresql-common/initdb/createdb erben sonst die Systemsprache — auf einer
# Proxmox-Debian-Vorlage (LANG="C") wird daraus SQL_ASCII, Umlaute sind nur noch Bytes (Symptom: Abbruch am
# config_summary_single_line-CHECK). Fortsetzungszeilen (`\` am Ende) werden zu einer Anweisung verbunden.
# ---------------------------------------------------------------
#   Anweisungs-Grenzen: Shell/PS = Zeile (+ `\`-Fortsetzung), SQL = bis `;` (mehrzeiliges CREATE DATABASE … ENCODING).
#   pg_restore --create matcht die Stichwoerter nicht -> braucht keine Ausnahme (uebernimmt die Kodierung der Sicherung).
function Get-NonUtf8DbCreate([string[]]$Lines, [switch]$Sql) {
    $stmts = New-Object System.Collections.Generic.List[string]
    $buf = ''
    foreach ($l in $Lines) {
        $t = $l.Trim()
        if ($buf -eq '' -and ($t.StartsWith('#') -or $t.StartsWith('--'))) { continue }
        if ($Sql) {
            $buf += $t + ' '
            if ($t.EndsWith(';')) { $stmts.Add($buf); $buf = '' }
            continue
        }
        if ($t.EndsWith('\')) { $buf += $t.TrimEnd('\') + ' '; continue }
        $stmts.Add($buf + $t); $buf = ''
    }
    if ($buf) { $stmts.Add($buf) }
    @($stmts | Where-Object { $_ -match '(?i)\b(createdb|pg_createcluster|initdb)\b|\bCREATE\s+DATABASE\b' -and $_ -notmatch '(?i)UTF-?8' })
}
$utf8Files = @(git -C $RepoRoot ls-files -- 'provisioning' 'packages' 'scripts' | Where-Object { $_ -match '\.(sh|sql|tpl|conf|ps1)$' -and $_ -ne 'scripts/contract_lint.ps1' })
foreach ($f in $utf8Files) {
    $lines = [System.IO.File]::ReadAllLines((Join-Path $RepoRoot $f), $Utf8NoBom)
    foreach ($s in (Get-NonUtf8DbCreate $lines -Sql:($f -like '*.sql'))) {
        $errors.Add("UTF-8-PFLICHT: $f legt eine Datenbank/einen Cluster ohne ausdrueckliches UTF8 an -- '$($s.Substring(0, [Math]::Min(120, $s.Length)))'. Encoding UTF8 + Locale C.UTF-8 angeben (sonst erbt sie die Systemsprache).")
    }
}
$utf8Synth = @(
    @{ n = 'createdb ohne Kodierung';      l = @('  _pg_super createdb -O "$U" "$DB"');                                   want = 1 },
    @{ n = 'createdb mit UTF8';            l = @('  _pg_super createdb -O "$U" -E UTF8 --locale=C.UTF-8 -T template0 "$DB"'); want = 0 },
    @{ n = 'Fortsetzungszeile ohne UTF8';  l = @('createdb -O u \', '  -T template0 db');                                 want = 1 },
    @{ n = 'Fortsetzungszeile mit UTF8';   l = @('createdb -O u \', '  -E UTF8 -T template0 db');                         want = 0 },
    @{ n = 'CREATE DATABASE ohne';         l = @("psql -c 'CREATE DATABASE x'");                                          want = 1 },
    @{ n = 'pg_createcluster ohne';        l = @('pg_createcluster 17 main --start');                                     want = 1 },
    @{ n = 'Fortsetzung mit pg_restore';   l = @('createdb -O u db \', '  && pg_restore -d db dump');                    want = 1 },
    @{ n = 'Kommentar frei';               l = @('# createdb legt die DB an');                                            want = 0 },
    @{ n = 'SQL mehrzeilig mit UTF8';      l = @('CREATE DATABASE x', "  ENCODING 'UTF8' TEMPLATE template0;");          want = 0; sql = $true },
    @{ n = 'SQL mehrzeilig ohne';          l = @('CREATE DATABASE x', '  TEMPLATE template0;');                           want = 1; sql = $true }
)
foreach ($sc in $utf8Synth) {
    $got = @(Get-NonUtf8DbCreate $sc.l -Sql:([bool]$sc.sql)).Count
    if ($got -ne $sc.want) { $errors.Add("UTF-8-PFLICHT SELBST-ASSERT '$($sc.n)': erwartet $($sc.want) Treffer, gefunden $got -- Check 20 ist defekt.") }
}

# (21) ECHTE UMLAUTE IN SICHTBAREN TEXTEN (Manifest-config-summary, SQL-Text-Literale der R__-fns). Die festen
#      Nutzertexte (Paketnamen, Menues, Toasts, /help, Onboarding-Labels) stehen im Textkatalog -> dort
#      prueft locale_lint die Umlaute.
. (Join-Path $RepoRoot 'scripts\build\lib\umlaut.ps1')
foreach ($mfFile in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\manifest.json'))) {
    $mj = [System.IO.File]::ReadAllText($mfFile.FullName, $Utf8NoBom) | ConvertFrom-Json
    $pkg = [string]$mj.name
    $vis = @()
    if ($mj.config) { foreach ($cat in $mj.config.PSObject.Properties) { if ($cat.Value -is [psobject]) {
        foreach ($k in $cat.Value.PSObject.Properties) { if ($k.Value -is [psobject] -and $k.Value.summary) { $vis += ,@("config.$($cat.Name).$($k.Name).summary", $k.Value.summary) } } } } }
    foreach ($v in $vis) {
        $h = @(Find-UmlautSubstitute ([string]$v[1]))
        if ($h.Count) { $errors.Add("UMLAUTE: packages/$pkg/manifest.json $($v[0]) -- Ersatzschreibweise statt echter Umlaute: $($h -join ', ')") }
    }
}
foreach ($f in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\db\migrations\R__*.sql'))) {
    $ln = 0
    foreach ($l in [System.IO.File]::ReadAllLines($f.FullName, $Utf8NoBom)) {
        $ln++
        $code = ($l -replace '--.*$', '')
        foreach ($m in [regex]::Matches($code, "'((?:[^']|'')*)'")) {
            if ($m.Groups[1].Value -cnotmatch '[A-Z ]') { continue }
            $h = @(Find-UmlautSubstitute $m.Groups[1].Value)
            if ($h.Count) { $errors.Add("UMLAUTE: $($f.Directory.Parent.Parent.Name)/$($f.Name):$ln -- Ersatzschreibweise im Text-Literal: $($h -join ', ')") }
        }
    }
}

# (22) JQ-BOOL-DEFAULT: `.x // true` ersetzt auch ein gesetztes false (jq-`//` greift bei null und false), z. B.
#      wurde cron_labels.person.score_jobs.default_enabled=false so still zu true. Boolesche
#      Defaults mit true per `if has("x") then .x else true end`; `// false` ist harmlos (false bleibt false).
function Get-JqTrueDefault([string[]]$Lines) {
    @($Lines | Where-Object { -not $_.Trim().StartsWith('#') -and $_ -match '//\s*true\b' })
}
foreach ($f in @(git -C $RepoRoot ls-files -- 'provisioning' 'scripts' | Where-Object { $_ -match '\.sh$' })) {
    foreach ($l in (Get-JqTrueDefault ([System.IO.File]::ReadAllLines((Join-Path $RepoRoot $f), $Utf8NoBom)))) {
        $errors.Add("JQ-BOOL-DEFAULT: $f -- '$($l.Trim())': jq '// true' macht aus einem gesetzten false ein true. Stattdessen: if has(""<feld>"") then .<feld> else true end.")
    }
}
foreach ($sc in @(
    @{ n = 'true-Default';   l = @('jq -r ''.value.default_enabled // true'' f'); want = 1 },
    @{ n = 'false-Default';  l = @('jq -r ''.value.required // false'' f');       want = 0 },
    @{ n = 'has-Form';       l = @('jq -r ''if has("x") then .x else true end'''); want = 0 },
    @{ n = 'Kommentar frei'; l = @('  # jq: `// true` waere falsch');              want = 0 })) {
    $got = @(Get-JqTrueDefault $sc.l).Count
    if ($got -ne $sc.want) { $errors.Add("JQ-BOOL-DEFAULT SELBST-ASSERT '$($sc.n)': erwartet $($sc.want) Treffer, gefunden $got -- Check 22 ist defekt.") }
}

# ---------------------------------------------------------------
# (25) PERSONA-STIL-PARITAET
# ---------------------------------------------------------------
# Jede Persona aus dem Core-Manifest personas.list (ausser neutral = keine Persona) hat genau einen Abschnitt
# '### <code>' in packages/core/contexts/persona_styles.md, und jeder Abschnitt dort ist eine Persona der Liste —
# sonst waehlte der Picker eine Persona ohne Stil-Regeln (das Modell erfaende sie) bzw. laege toter Stil-Text im Prompt.
$personaMf = ([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages\core\manifest.json'), $Utf8NoBom) | ConvertFrom-Json).personas
$personaCodes = @(@($personaMf.list) | ForEach-Object { [string]$_.code } | Where-Object { $_ -ne 'neutral' })
$styleFile = Join-Path $RepoRoot 'packages\core\contexts\persona_styles.md'
if (-not (Test-Path $styleFile)) {
    if ($personaCodes.Count) { $errors.Add("PERSONA-STIL: packages/core/contexts/persona_styles.md fehlt, personas.list nennt $($personaCodes -join ', ').") }
} else {
    $styleSections = @([regex]::Matches([System.IO.File]::ReadAllText($styleFile, $Utf8NoBom), '(?m)^### ([a-z_]+)\s*$') | ForEach-Object { $_.Groups[1].Value })
    foreach ($c in $personaCodes) {
        $n = @($styleSections | Where-Object { $_ -eq $c }).Count
        if ($n -ne 1) { $errors.Add("PERSONA-STIL: Persona '$c' (personas.list) hat $n Abschnitt(e) '### $c' in persona_styles.md (erwartet genau 1).") }
    }
    foreach ($s in ($styleSections | Sort-Object -Unique)) {
        if ($personaCodes -notcontains $s) { $errors.Add("PERSONA-STIL: Abschnitt '### $s' in persona_styles.md ist keine Persona aus personas.list (neutral hat keinen Abschnitt).") }
    }
}

# ---------------------------------------------------------------
# (27) ROHER DATUMS-CAST IM TOOL-SQL
# ---------------------------------------------------------------
$rawDateRe = '\$1::jsonb\)?\s*->>\s*''([a-z_]+)''\s*(?:,\s*''''\s*\))?\)*\s*::\s*date\b'
foreach ($sc in @(
    @{ n = 'NULLIF-Cast';  t = 'NULLIF((`$1::jsonb)->>''reconciliation_date'', '''')::date'; want = 1 },
    @{ n = 'nackter Cast'; t = '((`$1::jsonb)->>''due_date'')::date';                        want = 1 },
    @{ n = 'im Dienst';    t = '(`$1::jsonb->>''d'')::date';                                 want = 1 },
    @{ n = 'aufgeloest';   t = 'core.fn_resolve_date(NULLIF((`$1::jsonb)->>''d'', ''''))';  want = 0 })) {
    $got = [regex]::Matches($sc.t, $rawDateRe).Count
    if ($got -ne $sc.want) { $errors.Add("ROHER-DATUMS-CAST SELBST-ASSERT '$($sc.n)': erwartet $($sc.want), gefunden $got -- Check 27 ist defekt.") }
}
@(Get-ChildItem -Path (Join-Path $RepoRoot 'packages') -Recurse -Filter '*.ps1' | Where-Object { $_.FullName -match '[\\/]build[\\/]workflows[\\/]' } |
    ForEach-Object { @{ Rel = $_.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/'; Text = [System.IO.File]::ReadAllText($_.FullName, $Utf8NoBom) } }) + $kernFiles | ForEach-Object {
        foreach ($m in [regex]::Matches($_.Text, $rawDateRe)) {
            $errors.Add("ROHER-DATUMS-CAST: $($_.Rel) castet das Tool-Feld '$($m.Groups[1].Value)' direkt nach date -- relative Angaben (""yesterday"") brechen; core.fn_resolve_date nutzen bzw. der Write-fn ueberlassen (core.fn_resolve_input_dates).")
        }
    }

# ---------------------------------------------------------------
# (28) BERATER-INTERVIEW-KATALOG: finance.fn_plan_gaps traegt den Katalog der Interview-
#     Sektionen + ihrer Pflicht-Bloecke als Konstante (die DB meldet daraus die Luecken), der Berater-Prompt nennt
#     dieselben Keys unter "### Interview catalog" ("N. `key` ... **-> emits the `block` ...**"). Beide muessen in
#     Keys, Reihenfolge und Bloecken gleich sein — sonst gilt eine im Prompt umbenannte Sektion fuer immer als offen.
#     Dazu: "gates_advisor" in onboarding/sections.json ist, falls vorhanden, ein Boolean (fehlt = sperrt); "for_roles"
#     ein nicht-leeres Array aus owner/partner/child mit Spalte im Paket-Schema; der Vorschlags-callback passt in 64 Byte.
# ---------------------------------------------------------------
$gapFn  = Join-Path $pkgDir 'finance\db\migrations\R__fn_plan_gaps.sql'
$advCtx = Join-Path $pkgDir 'finance\contexts\finance_advisor_instructions.md'
if ((Test-Path $gapFn) -and (Test-Path $advCtx)) {
    $fnCat = @([regex]::Matches([System.IO.File]::ReadAllText($gapFn, $Utf8NoBom), '\{"key":"([a-z_]+)",\s*"blocks":\[([^\]]*)\]\}') |
        ForEach-Object { $_.Groups[1].Value + '=' + ((@([regex]::Matches($_.Groups[2].Value, '"([a-z_]+)"') | ForEach-Object { $_.Groups[1].Value })) -join '+') })
    $ctxText = [System.IO.File]::ReadAllText($advCtx, $Utf8NoBom)
    $catBody = (($ctxText -split '(?m)^### Interview catalog', 2)[-1] -split '(?m)^### ', 2)[0]
    $mdCat = @([regex]::Matches($catBody, '(?m)^\d+\. `([a-z_]+)`(.*)$') | ForEach-Object {
        $em = [regex]::Match($_.Groups[2].Value, 'emits the (.+?) blocks?\.')
        $_.Groups[1].Value + '=' + ((@(if ($em.Success) { [regex]::Matches($em.Groups[1].Value, '`([a-z_]+)`') | ForEach-Object { $_.Groups[1].Value } })) -join '+') })
    if ($fnCat.Count -eq 0 -or $mdCat.Count -eq 0) {
        $errors.Add("BERATER-KATALOG: Katalog nicht lesbar (fn_plan_gaps: $($fnCat.Count), Prompt: $($mdCat.Count) Eintraege) -- Check 28 ist defekt oder das Format hat sich geaendert.")
    } elseif (($fnCat -join ',') -ne ($mdCat -join ',')) {
        $errors.Add("BERATER-KATALOG: finance.fn_plan_gaps [$($fnCat -join ', ')] != finance_advisor_instructions.md 'Interview catalog' [$($mdCat -join ', ')] -- Keys, Reihenfolge und emittierte Bloecke muessen gleich sein.")
    }
}
# (28b) PLAN-TEXTE (Plan-Karte): jedes Paket mit Plan-Interview (bindet core:propose_plan_topics) traegt den Plan-
#     und jeden Abschnittsnamen in jeder Sprache; die Karte zeigt sie (Get-PlanNameValue/Get-PlanSectionValue), der Rueckfall
#     waere der rohe Schluessel. Quelle der Abschnitte = die Liste unter "Use exactly these ... `section_key`s" im Berater-Prompt.
foreach ($mf in (Get-ChildItem (Join-Path $pkgDir '*\manifest.json'))) {
    if (-not [System.IO.File]::ReadAllText($mf.FullName, $Utf8NoBom).Contains('"core:propose_plan_topics"')) { continue }
    $pName = $mf.Directory.Name
    $promptFile = Join-Path $mf.Directory.FullName "contexts\${pName}_advisor_instructions.md"
    $secKeys = @()
    if (Test-Path $promptFile) {
        $tail = ([System.IO.File]::ReadAllText($promptFile, $Utf8NoBom) -split 'Use exactly these (?:plan )?`section_key`s', 2)
        if ($tail.Count -eq 2) { $secKeys = @([regex]::Matches(($tail[1] -split '(?m)^### ', 2)[0], '(?m)^\s*(?:\d+\.|-) `([a-z_]+)`') | ForEach-Object { $_.Groups[1].Value }) }
    }
    if ($secKeys.Count -eq 0) {
        $errors.Add("PLAN-TEXTE: $pName bindet core:propose_plan_topics, aber im Prompt contexts/${pName}_advisor_instructions.md steht keine Liste unter 'Use exactly these ... section_key s' -- Check 28b ist defekt oder das Format hat sich geaendert.")
        continue
    }
    foreach ($locFile in (Get-ChildItem (Join-Path $mf.Directory.FullName 'locales\*.json'))) {
        $loc = @{}
        foreach ($lp in ([System.IO.File]::ReadAllText($locFile.FullName, $Utf8NoBom) | ConvertFrom-Json).PSObject.Properties) { $loc[$lp.Name] = [string]$lp.Value }
        foreach ($want in (@("$pName.plan.name") + @($secKeys | ForEach-Object { "$pName.plan_section.$_" }))) {
            if ([string]::IsNullOrWhiteSpace($loc[$want])) { $errors.Add("PLAN-TEXTE: $pName/locales/$($locFile.Name): '$want' fehlt -- die Plan-Karte zeigte sonst den rohen Schluessel.") }
        }
        foreach ($have in @($loc.Keys | Where-Object { $_.StartsWith("$pName.plan_section.") })) {
            if ($secKeys -notcontains $have.Substring("$pName.plan_section.".Length)) { $errors.Add("PLAN-TEXTE: $pName/locales/$($locFile.Name): '$have' gehoert zu keinem Abschnitt im Prompt -- umbenannt? In allen Sprachen entfernen.") }
        }
    }
}
foreach ($sf in (Get-ChildItem (Join-Path $pkgDir '*\onboarding\sections.json') -ErrorAction SilentlyContinue)) {
    $secList = [System.IO.File]::ReadAllText($sf.FullName, $Utf8NoBom) | ConvertFrom-Json
    foreach ($s in $secList) {
        if ($s.PSObject.Properties.Name -contains 'gates_advisor' -and $s.gates_advisor -isnot [bool]) {
            $errors.Add("ONBOARDING gates_advisor: $($sf.Directory.Parent.Name)/onboarding/sections.json '$($s.key)' -- gates_advisor muss true/false sein (fehlt = sperrt den Berater).")
        }
        # for_roles (fehlt = alle Rollen): nicht-leeres Array aus dem Rollen-Vorrat; derselbe Vorrat steht im CHECK der
        # Paket-Tabelle (<pkg>.onboarding_state.for_roles), die ein Paket mit for_roles darum auch haben muss.
        if ($s.PSObject.Properties.Name -contains 'for_roles') {
            $fr = @($s.for_roles)
            $bad = @($fr | Where-Object { @('owner', 'partner', 'child') -cnotcontains [string]$_ })
            if ($fr.Count -eq 0 -or $bad.Count -gt 0) {
                $errors.Add("ONBOARDING for_roles: $($sf.Directory.Parent.Name)/onboarding/sections.json '$($s.key)' -- for_roles muss ein nicht-leeres Array aus owner/partner/child sein (fehlt = alle Rollen).")
            }
            $dbDir = Join-Path $sf.Directory.Parent.FullName 'db'
            $hasCol = @(Get-ChildItem $dbDir -Filter '*.sql' -Recurse -ErrorAction SilentlyContinue |
                Where-Object { [System.IO.File]::ReadAllText($_.FullName, $Utf8NoBom) -match 'onboarding_state\s+ADD\s+COLUMN\s+IF\s+NOT\s+EXISTS\s+for_roles' }).Count -gt 0
            if (-not $hasCol) {
                $errors.Add("ONBOARDING for_roles: $($sf.Directory.Parent.Name)/onboarding/sections.json '$($s.key)' setzt for_roles, aber packages/$($sf.Directory.Parent.Name)/db legt die Spalte onboarding_state.for_roles nicht an -- der Seed scheiterte.")
            }
        }
        # Vorschlags-Knopf: callback_data 'onboarding:<pkg>:<key>:next' darf Telegrams 64 Byte nicht ueberschreiten.
        # (Paket-Beispielfrage <pkg>.fn_next_step_example: Pruefung im Block direkt nach dieser Schleife.)
        $cb = "onboarding:$($sf.Directory.Parent.Name):$($s.key):next"
        if ([System.Text.Encoding]::UTF8.GetByteCount($cb) -gt 64) {
            $errors.Add("ONBOARDING callback: '$cb' ist laenger als 64 Byte (Telegram-Grenze fuer callback_data) -- kuerzeren Abschnitts-Key waehlen.")
        }
    }
}
# LOAD-CONTEXT-CHAT (Kinder-Sicht): core.fn_fetch_context sperrt Paket-Kontexte nur, wenn sie die chat_id des Absenders
# bekommt; ohne sie gilt der Systempfad (voller Inhalt). Jedes Agenten-Werkzeug ruft darum die 2-Arg-Form.
foreach ($bf in (Get-ChildItem (Join-Path $pkgDir '*\build\workflows') -Recurse -Filter '*.ps1' -ErrorAction SilentlyContinue)) {
    $bt = [System.IO.File]::ReadAllText($bf.FullName, $Utf8NoBom)
    if ($bt -match "fn_fetch_context\(\(``?\`$1::jsonb\)->>'name'\)") {
        $errors.Add("LOAD-CONTEXT-CHAT: $($bf.Name) ruft core.fn_fetch_context ohne chat_id -- Kinder-Sicht wuerde umgangen; zweites Argument (`$1::jsonb)->>'chat_id' aus dem Start-Knoten uebergeben.")
    }
}
# Paket-Beispielfrage: core.fn_get_next_step_example ruft <pkg>.fn_next_step_example(text) nur, wenn sie SECURITY DEFINER
# mit gepinntem search_path ist (Laufzeit-Pruefung ueber pg_proc) -> eine sonst angelegte fn waere still wirkungslos.
foreach ($ef in (Get-ChildItem (Join-Path $pkgDir '*\db\migrations\R__fn_next_step_example.sql') -ErrorAction SilentlyContinue)) {
    $et = [System.IO.File]::ReadAllText($ef.FullName, $Utf8NoBom)
    if ($et -notmatch '(?i)SECURITY\s+DEFINER' -or $et -notmatch '(?i)SET\s+search_path\s*=') {
        $errors.Add("NEXT-STEP-EXAMPLE: $($ef.FullName.Substring($RepoRoot.Length + 1)) -- <pkg>.fn_next_step_example muss SECURITY DEFINER mit SET search_path sein, sonst ruft core.fn_get_next_step_example sie nie.")
    }
}

# ---------------------------------------------------------------
# (29) MINI-APP-BILDSCHIRME (docs/package-contract.md §3.12): jeder app_screens-Eintrag ist ein Objekt {handler_fn,
#     ord, icon}; handler_fn zeigt ins eigene Paket-Schema (core: core.*/agent.*) und hat eine R__fn-Datei; der
#     Bildschirm-Key ist paket-uebergreifend eindeutig (core.app_screens.screen ist PK, der Seeder wuerde sonst
#     still umhaengen); der Tab-Titel <pkg>.app.screen.<screen> steht im Katalog (de.json; locale_lint haelt en/ko
#     gleich). (29b) Die Seite rendert Namen aus Importen -> kein HTML-Parser auf Daten: innerHTML/outerHTML/
#     insertAdjacentHTML/document.write/eval sind in packages/*/build/app/*.html verboten (XSS: die Seite haelt
#     die initData, ein eingeschleustes Skript koennte Daten abziehen).
# ---------------------------------------------------------------
# (30) EINE FRAGE JE ABSCHNITT (docs/package-contract.md §3.12 Structure rules): der
#     Kopf jeder Bildschirm-fn (Handler aus app_screens, s. 29) traegt je Abschnitt eine Zeile
#       --   Abschnitt <Titel-Key>: Frage: <Satz>?
#     beidseitig geprueft: jeder Key einer Kopfzeile steht als Literal im SQL, und jedes Literal
#     'title', core.fn_ui_tpl('<key>' (ausser dem Seitentitel <…>.title) hat seine Kopfzeile; mindestens eine Kopfzeile.
#     Ratchet: Ausnahmen stehen je Handler in $appHeadExcept (leer); wer einen Handler umbaut, streicht sie.
#     Eine Ausnahme fuer einen Handler ohne Verstoss oder ohne app_screens-Eintrag ist ein Fehler („Zeile streichen“).
$appHeadExcept = Get-LintAllowNames 'contract_lint' 'appHeadExcept'   # neue Zeile nur mit Owner-Freigabe
$appHeadLineRe = '(?m)^--\s+Abschnitt\s+([a-z0-9_.]+):\s+Frage:\s+.+\?\s*$'
# Abschnittstitel = Literal hinter 'title', core.fn_ui_tpl(  oder  jedes App-Key-Literal mit Namensteil section*
# (faengt auch per CASE gewaehlte Titel); der Seitentitel <…>.title zaehlt nicht.
$appTitleLitRe = "'title',\s*core\.fn_ui_tpl\('([a-z0-9_.]+)'"
$appSectionKeyRe = "'([a-z0-9_]+\.app\.[a-z0-9_.]*\.section[a-z0-9_]*)'"
function Get-AppHeadIssues([string]$Sql) {
    $heads = @([regex]::Matches($Sql, $appHeadLineRe) | ForEach-Object { $_.Groups[1].Value })
    $code  = [regex]::Replace($Sql, '(?m)--.*$', '')
    $titles = @(@([regex]::Matches($code, $appTitleLitRe)) + @([regex]::Matches($code, $appSectionKeyRe)) |
        ForEach-Object { $_.Groups[1].Value } | Where-Object { $_ -notmatch '\.title$' } | Sort-Object -Unique)
    if ($heads.Count -eq 0) { 'keine Kopfzeile [-- Abschnitt <Titel-Key>: Frage: …?]' }
    foreach ($h in $heads) { if ($titles -notcontains $h) { "Kopfzeile nennt '$h', der im SQL kein Abschnittstitel ist" } }
    foreach ($t in $titles) { if ($heads -notcontains $t) { "Abschnitt '$t' ohne Kopfzeile [-- Abschnitt ${t}: Frage: …?]" } }
}
$appHeadSeen = @{}
$appScreenOwner = @{}
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $mf  = Read-Manifest $pkg
    if ($null -eq $mf -or -not $mf.app_screens) { continue }
    $deF  = Join-Path $pdir.FullName 'locales\de.json'
    $deLc = if (Test-Path $deF) { [System.IO.File]::ReadAllText($deF, $Utf8NoBom) | ConvertFrom-Json } else { [pscustomobject]@{} }
    foreach ($p in $mf.app_screens.PSObject.Properties) {
        if ($p.Name -eq '_comment') { continue }
        $ctx = "APP-SCREEN: packages/$pkg/manifest.json app_screens '$($p.Name)'"
        if ($p.Name -notmatch '^[a-z][a-z0-9_]*$') { $errors.Add("${ctx}: Key muss ^[a-z][a-z0-9_]*$ sein.") }
        if ($appScreenOwner.ContainsKey($p.Name)) { $errors.Add("${ctx}: Key schon von Paket '$($appScreenOwner[$p.Name])' belegt (Bildschirm-Keys sind paket-uebergreifend eindeutig).") }
        else { $appScreenOwner[$p.Name] = $pkg }
        $v = $p.Value
        if ($v -isnot [System.Management.Automation.PSCustomObject]) { $errors.Add("${ctx}: muss ein Objekt { handler_fn, ord, icon } sein."); continue }
        $fn = [string]$v.handler_fn
        if ($fn -notmatch '^([a-z][a-z0-9_]*)\.([a-z][a-z0-9_]*)$') { $errors.Add("${ctx}: handler_fn fehlt/ungueltig (schema.fn erwartet)."); continue }
        $sch = $Matches[1]; $fname = $Matches[2]
        $okSchema = if ($pkg -eq 'core') { $sch -in @('core', 'agent') } else { $sch -eq $pkg }
        if (-not $okSchema) { $errors.Add("${ctx}: handler_fn '$fn' liegt nicht im eigenen Schema (Boundary wie callback_handlers).") }
        elseif (-not (Test-Path (Join-Path $pdir.FullName "db\migrations\R__$fname.sql"))) { $errors.Add("${ctx}: handler_fn '$fn' hat keine Datei packages/$pkg/db/migrations/R__$fname.sql.") }
        else {
            $appHeadSeen[$fn] = $true
            $issues = @(Get-AppHeadIssues ([System.IO.File]::ReadAllText((Join-Path $pdir.FullName "db\migrations\R__$fname.sql"), $Utf8NoBom)))
            if ($appHeadExcept -contains $fn) {
                if ($issues.Count -eq 0) { $errors.Add("APP-FRAGE: scripts/contract_lint.ps1 Ausnahme '$fn' ist ueberfluessig (Kopf vollstaendig) -- Zeile streichen.") }
            } else {
                foreach ($i in $issues) { $errors.Add("APP-FRAGE: packages/$pkg/db/migrations/R__$fname.sql: $i") }
            }
        }
        if ($null -ne $v.ord -and $v.ord -isnot [int] -and $v.ord -isnot [long]) { $errors.Add("${ctx}: ord muss eine ganze Zahl sein.") }
        if ([string]$v.icon -and ([string]$v.icon).Length -gt 16) { $errors.Add("${ctx}: icon laenger als 16 Zeichen.") }
        if ([string]::IsNullOrWhiteSpace([string]$deLc."$pkg.app.screen.$($p.Name)")) { $errors.Add("${ctx}: Tab-Titel '$pkg.app.screen.$($p.Name)' fehlt in packages/$pkg/locales/de.json.") }
    }
}
foreach ($fn in $appHeadExcept) {
    if (-not $appHeadSeen.ContainsKey($fn)) { $errors.Add("APP-FRAGE: scripts/contract_lint.ps1 Ausnahme '$fn' ist ueberfluessig (kein app_screens-Handler mehr) -- Zeile streichen.") }
}
. (Join-Path $RepoRoot 'scripts\lib\contract_lint_chat_lists.ps1')   # (43) Listen im Chat
. (Join-Path $RepoRoot 'scripts\lib\contract_lint_button_exit.ps1')   # (44) Knopf-Ausgang
$saHead = "--   Abschnitt x.app.s.section_a: Frage: Was?`nSELECT jsonb_build_object('title', core.fn_ui_tpl('x.app.s.section_a'), 'title', core.fn_ui_tpl('x.app.s.title'))"
foreach ($sa in @(@{ t = $saHead; want = 0 },
                  @{ t = $saHead + "`n, 'title', core.fn_ui_tpl('x.app.s.section_b')"; want = 1 },
                  @{ t = "--   Abschnitt x.app.s.gone: Frage: Was?`nSELECT 1"; want = 1 },
                  @{ t = "--   Abschnitt x.app.s.section_a: Frage: Was`nSELECT core.fn_ui_tpl('x.app.s.section_a')"; want = 2 },
                  @{ t = "--   Abschnitt x.app.s.pill_a: Frage: Was?`nSELECT 'title', CASE WHEN a THEN core.fn_ui_tpl('x.app.s.section_a') ELSE core.fn_ui_tpl('x.app.s.section_b') END, core.fn_ui_tpl('x.app.s.pill_a')"; want = 3 })) {
    if (@(Get-AppHeadIssues $sa.t).Count -ne $sa.want) { $errors.Add("APP-FRAGE SELBST-ASSERT: Check 30 ist defekt ($(@(Get-AppHeadIssues $sa.t) -join '; ')).") }
}
$htmlParserRe = '\b(innerHTML|outerHTML|insertAdjacentHTML|document\.write|eval)\b'
foreach ($hf in (Get-ChildItem (Join-Path $pkgDir '*\build\app\*.html') -ErrorAction SilentlyContinue)) {
    $rel = $hf.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/'
    foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText($hf.FullName, $Utf8NoBom), $htmlParserRe)) {
        $errors.Add("APP-XSS: $rel nutzt '$($m.Value)' -- Daten nur per createElement/textContent in die Seite (Namen kommen aus Importen).")
    }
}
foreach ($sa in @(@{ t = 'el.innerHTML = x'; want = 1 }, @{ t = 'el.textContent = x'; want = 0 }, @{ t = 'document.write(x)'; want = 1 })) {
    if ([regex]::Matches($sa.t, $htmlParserRe).Count -ne $sa.want) { $errors.Add("APP-XSS SELBST-ASSERT '$($sa.t)': Check 29b ist defekt.") }
}

# ---------------------------------------------------------------
# (31) SPALTEN-SPICKZETTEL: die Liste Ansicht -> Spalten, die in die postgres_select-Description
#     beider finance-Agenten geht (view_hints.ps1), steht als Kopie im DB-Test (der prueft sie gegen information_schema).
#     Beide muessen als Menge "Ansicht.Spalte" gleich sein, sonst prueft der Test eine andere Liste als die, die das Modell liest.
# ---------------------------------------------------------------
$hintsPs1 = Join-Path $pkgDir 'finance\build\workflows\view_hints.ps1'
$hintsSql = Join-Path $RepoRoot 'tests\db\finance\test_view_column_hints.sql'
if ((Test-Path $hintsPs1) -and (Test-Path $hintsSql)) {
    . $hintsPs1
    $hintPs = @((Get-FinanceViewHintColumns).GetEnumerator() | ForEach-Object { $v = $_.Key; $_.Value | ForEach-Object { "$v.$_" } } | Sort-Object -Unique)
    $hintBody = [regex]::Match([System.IO.File]::ReadAllText($hintsSql, $Utf8NoBom), '(?s)view-hints:begin(.*?)view-hints:end').Groups[1].Value
    $hintDb = @([regex]::Matches($hintBody, "'([a-z_]+)\|([^']*)'") | ForEach-Object {
        $v = $_.Groups[1].Value; $_.Groups[2].Value -split ', ' | ForEach-Object { "$v.$_" } } | Sort-Object -Unique)
    if ($hintPs.Count -eq 0 -or $hintDb.Count -eq 0) {
        $errors.Add("SPICKZETTEL: Liste nicht lesbar (view_hints.ps1: $($hintPs.Count), DB-Test: $($hintDb.Count) Spalten) -- Check 31 ist defekt oder das Format hat sich geaendert.")
    } else {
        foreach ($x in @($hintPs | Where-Object { $_ -notin $hintDb })) { $errors.Add("SPICKZETTEL: '$x' steht in view_hints.ps1, aber nicht im DB-Test (Kopie zwischen view-hints:begin/end nachziehen).") }
        foreach ($x in @($hintDb | Where-Object { $_ -notin $hintPs })) { $errors.Add("SPICKZETTEL: '$x' steht im DB-Test, aber nicht in view_hints.ps1 (Liste und Kopie muessen gleich sein).") }
    }
}

# ---------------------------------------------------------------
# (32) BETRIEBSART-WRAPPER: rohe `runuser`, `systemctl` und jedes
#     `docker` stehen in provisioning/ nur in lib/runtime.sh (eine Datei, Positivliste). Sonst driften CLI (systemd) und
#     Docker-Verbund still auseinander, und ein breiter Docker-Befehl traefe fremde Container (Paperless & Co.).
#     Erkannt wird die Befehls-Stellung (Zeilenanfang, nach ; & | ( $( `, nach if/then/do/! ...), nicht Text in Strings,
#     Heredocs oder Kommentaren (gedruckte Anleitungen wie der Rueckweg in upgrade_guard.sh bleiben erlaubt).
#     In runtime.sh: jeder docker-Aufruf startet mit einem Unterbefehl der Positivliste; `docker compose` nur mit festem
#     Projekt (-p "$LA_PROJECT" -f "$LA_COMPOSE_FILE"); _rt_compose nur mit up|start|stop|restart|ps|config|pull|version;
#     nie prune/--all/-a/-q/--quiet/-v/--volumes/--rmi. Die Start-App (provisioning/desktop) uebernimmt dieselbe Liste.
# ---------------------------------------------------------------
function Get-ShellCommandWords([string]$Text, [string[]]$Targets) {
    # Kleiner Shell-Lexer: Zustaende c (Code), p ($( ) / ( )), b (Backticks), d ("..."), s ('...'); Heredoc-Koerper werden
    # uebersprungen. Liefert je Ziel-Wort in Befehls-Stellung @{ Word; Line; Rest } (Rest = Rest der physischen Zeile).
    $out = New-Object System.Collections.Generic.List[object]
    $kw = @('if', 'then', 'else', 'elif', 'do', 'while', 'until', '!', '{', '}', 'function')
    $noCmdAfter = @('for', 'case', 'in', 'select')
    $prefixCmds = @('env', 'sudo', 'timeout', 'xargs', 'nice', 'ionice', 'stdbuf', 'setsid', 'nohup', 'exec', 'command', 'builtin', 'time')
    $prefix = ''
    $stack = New-Object System.Collections.Generic.Stack[string]; $stack.Push('c')
    $cmdPos = $true; $line = 1; $i = 0; $n = $Text.Length
    $pending = New-Object System.Collections.Generic.List[object]
    while ($i -lt $n) {
        $ch = $Text[$i]; $top = $stack.Peek()
        $next = if ($i + 1 -lt $n) { $Text[$i + 1] } else { [char]0 }
        if ($ch -eq "`n") {
            $line++; $i++
            if ($pending.Count -and $top -ne 's' -and $top -ne 'd') {
                foreach ($h in $pending.ToArray()) {
                    while ($i -lt $n) {
                        $e = $Text.IndexOf("`n", $i); if ($e -lt 0) { $e = $n }
                        $l = $Text.Substring($i, $e - $i); $i = [Math]::Min($e + 1, $n); $line++
                        $cmp = if ($h.Dash) { $l.TrimStart("`t") } else { $l }
                        if ($cmp -ceq $h.Delim) { break }
                    }
                }
                $pending.Clear()
            }
            if ($top -ne 's' -and $top -ne 'd') { $cmdPos = $true; $prefix = '' }
            continue
        }
        if ($top -eq 's') { if ($ch -eq "'") { [void]$stack.Pop() }; $i++; continue }
        if ($top -eq 'd') {
            if ($ch -eq '\') { if ($next -eq "`n") { $line++ }; $i += 2; continue }
            if ($ch -eq '"') { [void]$stack.Pop(); $i++; continue }
            if ($ch -eq '$' -and $next -eq '(') { $stack.Push('p'); $cmdPos = $true; $i += 2; continue }
            if ($ch -eq '`') { $stack.Push('b'); $cmdPos = $true; $i++; continue }
            $i++; continue
        }
        if ($top -eq 'e') {   # ${...}: Text, aber ein $(...) im Standardwert (${X:-$(cmd)}) ist ein Befehl
            if ($ch -eq '\') { $i += 2; continue }
            if ($ch -eq '}') { [void]$stack.Pop(); $i++; continue }
            if ($ch -eq "'") { $stack.Push('s'); $i++; continue }
            if ($ch -eq '"') { $stack.Push('d'); $i++; continue }
            if ($ch -eq '$' -and $next -eq '(') { $stack.Push('p'); $cmdPos = $true; $i += 2; continue }
            if ($ch -eq '$' -and $next -eq '{') { $stack.Push('e'); $i += 2; continue }
            $i++; continue
        }
        # Code-Zustaende c / p / b
        $prev = if ($i -gt 0) { $Text[$i - 1] } else { "`n" }
        if ($ch -eq '#' -and ($prev -match '[\s;&|(]')) { $e = $Text.IndexOf("`n", $i); $i = if ($e -lt 0) { $n } else { $e }; continue }
        if ($ch -eq "'") { $stack.Push('s'); $cmdPos = $false; $i++; continue }
        if ($ch -eq '"') { $stack.Push('d'); $cmdPos = $false; $i++; continue }
        if ($ch -eq '\') { if ($next -eq "`n") { $line++ }; $i += 2; continue }
        if ($ch -eq '$' -and $next -eq '(') { $stack.Push('p'); $cmdPos = $true; $i += 2; continue }
        if ($ch -eq '$' -and $next -eq '{') { $stack.Push('e'); $cmdPos = $false; $i += 2; continue }
        if ($ch -eq '`') { if ($top -eq 'b') { [void]$stack.Pop(); $cmdPos = $false } else { $stack.Push('b'); $cmdPos = $true }; $i++; continue }
        if ($ch -eq '(') { $stack.Push('p'); $cmdPos = $true; $i++; continue }
        if ($ch -eq ')') { if ($top -eq 'p') { [void]$stack.Pop(); $cmdPos = $false } else { $cmdPos = $true }; $i++; continue }
        if ($ch -eq ';' -or $ch -eq '&' -or $ch -eq '|') { $cmdPos = $true; $i++; continue }
        if ($ch -eq '<' -and $next -eq '<') {
            $m = [regex]::Match($Text.Substring($i, [Math]::Min(80, $n - $i)), '^<<(-?)\s*([''"]?)([A-Za-z_][A-Za-z0-9_]*)\2')
            if ($m.Success) { $pending.Add(@{ Dash = ($m.Groups[1].Value -eq '-'); Delim = $m.Groups[3].Value }); $i += $m.Length; continue }
            $i += 2; continue
        }
        if ($ch -match '[\s<>]') { $i++; continue }
        $m = [regex]::Match($Text.Substring($i, [Math]::Min(400, $n - $i)), '^[^\s;&|()<>''"`]+')
        $w = $m.Value
        if (-not $w) { $i++; continue }
        $i += $m.Length
        if ($i + 1 -lt $n -and $Text[$i] -eq '(' -and $Text[$i + 1] -eq ')') { $i += 2; $cmdPos = $true; continue }   # Funktions-Definition
        if ($cmdPos) {
            if ($w -match '^[A-Za-z_][A-Za-z0-9_]*=') { continue }      # Zuweisung vor dem Befehl
            if ($prefix) {   # Vorsatz-Befehl (env/sudo/timeout/xargs ...): seine Schalter und Zahlen ueberspringen
                if ($prefix -eq 'command' -and $w -match '^-[vV]$') { $prefix = ''; $cmdPos = $false; continue }   # command -v X = Abfrage
                if ($w -match '^-|^[0-9][0-9.]*[smhd]?$') { continue }
            }
            if ($prefixCmds -contains $w) { $prefix = $w; continue }
            $prefix = ''
            if ($kw -contains $w) { continue }
            if ($noCmdAfter -contains $w) { $cmdPos = $false; continue }
            if ($Targets -contains $w) {
                $e = $Text.IndexOf("`n", $i); $rest = if ($e -lt 0) { $Text.Substring($i) } else { $Text.Substring($i, $e - $i) }
                $out.Add(@{ Word = $w; Line = $line; Rest = $rest })
            }
            $cmdPos = $false
        }
    }
    return , $out
}
$rtRel = 'provisioning/lib/runtime.sh'
$rtTargets = @('runuser', 'systemctl', 'docker', '_rt_compose')
# Deinstaller: `volume rm` nur mit einem Namen aus "$1" (rt_volume_rm_own prueft davor unser Label an genau diesem Namen) und
# `compose down` nur fest ohne -v/--rmi (rt_stack_down), damit kein breiterer Aufruf durchrutscht. `ps` nur mit festem JSON-Objekt
# (rt_published_ports_json, Wizard): liefert keine Kennungen, die ein zweiter Befehl (rm, stop) weiterverarbeiten koennte.
# `stop` nur fuer den eigenen Wechsel-Helfer mit festem Namen (rt_swap_helper_stop, haengender Helfer). `image rm` nur mit
# "$1" und ohne -f (rt_image_rm_own: Docker lehnt ab, solange ein Container das Abbild nutzt); `info` nur mit festem Format.
$dockerAllow = '^\s+(exec|inspect|version|restart|logs)\b|^\s+stop\s+"\$\{LA_PROJECT\}-swap"\s|^\s+ps\s+--format\s+''\{"image":|^\s+info\s+--format\s+''\{\{\.MemTotal\}\}''|^\s+(image|volume)\s+(inspect|create)\b|^\s+(volume|image)\s+rm\s+"\$1"\s*(2>&1\s+)?(>|\)|$)|^\s+run\s+--rm\b|^\s+compose\s+-p\s+"\$LA_PROJECT"\s+-f\s+"\$LA_COMPOSE_FILE"'
$composeAllow = '^\s+(up|start|stop|restart|ps|config|pull|version)\b|^\s+down\s+--remove-orphans\s*(;|\}|$)'
$dockerBanned = '(^|\s)(prune|-a|--all|-q|--quiet|-aq|-qa|-v|--volumes|--rmi)(\s|=|$)'
# Einzige Ausnahme von "docker/systemctl nur in runtime.sh": setup.sh, ein Release-Asset ohne lib/, richtet Docker ein und startet
# den Kern. Nur die Formen unten; `docker "${a[@]}"` ist die Zeile in core() (Feld-Kopf per Selbst-Pruefung).
$setupRel = 'provisioning/setup.sh'
$setupDockerAllow = '^\s+version\s+>/dev/null|^\s+inspect\s+(-f\s+''\{\{\.Config\.Image\}\}''\s+)?"\$P-(master|core)"\s+>?|^\s+image\s+inspect\s+"\$IMAGE"\s+>/dev/null|^\s+image\s+rm\s+"\$img"\s+>/dev/null|^\s+"\$\{a\[@\]\}"\s+<\s+"\$in"\s+\|\s+tee\s+"\$OUT"\s+\||^\s+exec\s+-i\s+"\$P-master"\s+stack\s+wizard-url\s+--hints-stdin\s+--json|^\s+exec\s+"\$P-master"\s+bash\s+/opt/lifeagents/provisioning/compose/reach_ctl\.sh\s+status\b'
$setupSystemctlAllow = '^\s+enable\s+(--now\s+docker|(--now\s+)?"\$UNIT_NAME")\s+>&2|^\s+start\s+"\$UNIT_NAME"\s+>&2|^\s+is-active\s+--quiet\s+"\$UNIT_NAME"|^\s+disable\s+"\$UNIT_NAME"\s+>&2|^\s+daemon-reload\s+>&2|^\s+is-enabled\s+--quiet\s+"\$UNIT_NAME"'
function Get-RuntimeWrapperIssues([string]$Rel, [string]$Text) {
    $iss = New-Object System.Collections.Generic.List[string]
    foreach ($c in (Get-ShellCommandWords $Text $rtTargets)) {
        $at = "${Rel}:$($c.Line)"
        if ($Rel -eq $setupRel) {
            if ($c.Word -eq 'docker' -and $c.Rest -notmatch $setupDockerAllow) { $iss.Add("$at -- docker-Aufruf in setup.sh ausserhalb der Ausnahme: 'docker$($c.Rest.TrimEnd())'.") }
            elseif ($c.Word -eq 'systemctl' -and $c.Rest -notmatch $setupSystemctlAllow) { $iss.Add("$at -- systemctl-Aufruf in setup.sh ausserhalb der Ausnahme: 'systemctl$($c.Rest.TrimEnd())'.") }
            elseif ($c.Word -in @('runuser', '_rt_compose')) { $iss.Add("$at -- '$($c.Word)' hat in setup.sh nichts zu suchen.") }
            if ($c.Word -eq 'docker' -and $c.Rest -match $dockerBanned) { $iss.Add("$at -- breiter Docker-Schalter '$($Matches[2])' (traefe fremde Objekte).") }
            continue
        }
        if ($Rel -ne $rtRel) {
            if ($c.Word -eq '_rt_compose') { $iss.Add("$at -- _rt_compose ist intern in lib/runtime.sh (dort eine rt_*-Funktion anlegen).") }
            else { $iss.Add("$at -- '$($c.Word)' ausserhalb von lib/runtime.sh: Wrapper nutzen (pg_su_psql/pg_su_exec, svc_*, n8n_cli_env, rt_*).") }
            continue
        }
        if ($c.Word -eq 'docker' -and $c.Rest -notmatch $dockerAllow) { $iss.Add("$at -- docker-Aufruf ausserhalb der Positivliste: 'docker$($c.Rest.TrimEnd())'.") }
        if ($c.Word -eq '_rt_compose' -and $c.Rest -notmatch $composeAllow) { $iss.Add("$at -- Compose-Unterbefehl ausserhalb der Positivliste: '_rt_compose$($c.Rest.TrimEnd())'.") }
        if (($c.Word -eq 'docker' -or $c.Word -eq '_rt_compose') -and $c.Rest -match $dockerBanned) { $iss.Add("$at -- breiter Docker-Schalter '$($Matches[2])' (traefe fremde Objekte).") }
    }
    return , $iss
}
foreach ($f in @(git -C $RepoRoot ls-files -- 'provisioning' | Where-Object { $_ -match '\.sh$|templates/lifeagents\.tpl$' })) {
    foreach ($m in (Get-RuntimeWrapperIssues $f ([System.IO.File]::ReadAllText((Join-Path $RepoRoot $f), $Utf8NoBom)))) { $errors.Add("BETRIEBSART-WRAPPER: $m") }
}
foreach ($sa in @(
    @{ n = 'roher runuser';          r = 'x.sh'; t = "  runuser -u postgres -- psql -c 1`n";                       want = 1 },
    @{ n = 'in $() im String';       r = 'x.sh'; t = "  v=`"`$(runuser -u postgres -- psql)`"`n";                 want = 1 },
    @{ n = 'nach if/!';              r = 'x.sh'; t = "if ! systemctl is-active n8n; then :; fi`n";                want = 1 },
    @{ n = 'Text im String';         r = 'x.sh'; t = "  t=`"`n    systemctl stop n8n`n    K=\`"\`$(runuser -u postgres)\`"`n`"`n"; want = 0 },
    @{ n = 'Heredoc';                r = 'x.sh'; t = "cat <<'TXT'`nsystemctl stop n8n`nTXT`necho`n";              want = 0 },
    @{ n = 'Kommentar';              r = 'x.sh'; t = "  # danach: systemctl reload caddy`n";                       want = 0 },
    @{ n = 'Argument (need_cmd)';    r = 'x.sh'; t = "  need_cmd docker || die x`n";                               want = 0 },
    @{ n = 'docker ausserhalb';      r = 'x.sh'; t = "  docker ps`n";                                              want = 1 },
    @{ n = 'in ${X:-$()}';           r = 'x.sh'; t = "  v=`${A:-`$(runuser -u postgres -- psql)}`n";             want = 1 },
    @{ n = 'Vorsatz timeout/env';    r = 'x.sh'; t = "  timeout 5 docker ps`n  env -i FOO=1 systemctl stop x`n";  want = 2 },
    @{ n = 'xargs/sudo';             r = 'x.sh'; t = "  printf x | xargs -r docker rm`n  sudo runuser -u x -- id`n"; want = 2 },
    @{ n = 'command -v ist Abfrage'; r = 'x.sh'; t = "  command -v docker >/dev/null`n";                         want = 0 },
    @{ n = 'Parameter ohne Befehl';  r = 'x.sh'; t = "  v=`${A:-docker}; w=`${#B[@]}`n";                         want = 0 },
    @{ n = 'runtime: exec ok';       r = $rtRel; t = "  docker exec -u postgres `"`$c`" psql`n";                  want = 0 },
    @{ n = 'runtime: prune';         r = $rtRel; t = "  docker system prune -f`n";                                 want = 2 },
    @{ n = 'runtime: ps -q';         r = $rtRel; t = "  docker ps -q`n";                                           want = 2 },
    @{ n = 'runtime: ps json ok';    r = $rtRel; t = "  r=`"`$(docker ps --format '{`"image`":{{json .Image}}}')`"`n"; want = 0 },
    @{ n = 'runtime: ps Kennungen';  r = $rtRel; t = "  docker ps --format '{{.ID}}'`n";                         want = 1 },
    @{ n = 'runtime: compose frei';  r = $rtRel; t = "  docker compose down -v`n";                                 want = 2 },
    @{ n = 'runtime: compose down';  r = $rtRel; t = "  _rt_compose down`n";                                       want = 1 },
    @{ n = 'runtime: down fest ok';  r = $rtRel; t = "rt_stack_down() { _rt_compose down --remove-orphans; }`n";   want = 0 },
    @{ n = 'runtime: down -v';       r = $rtRel; t = "  _rt_compose down --remove-orphans -v`n";                   want = 2 },
    @{ n = 'runtime: volume rm ok';  r = $rtRel; t = "  docker volume rm `"`$1`" >/dev/null`n";                    want = 0 },
    @{ n = 'runtime: volume rm Grund'; r = $rtRel; t = "  err=`"`$(docker volume rm `"`$1`" 2>&1 >/dev/null)`"`n"; want = 0 },
    @{ n = 'runtime: down Profile';  r = $rtRel; t = "  COMPOSE_PROFILES=`"`$p`" _rt_compose down --remove-orphans`n"; want = 0 },
    @{ n = 'runtime: volume rm frei';r = $rtRel; t = "  docker volume rm `"`$name`"`n";                           want = 1 },
    @{ n = 'runtime: volume prune';  r = $rtRel; t = "  docker volume prune -f`n";                                 want = 2 },
    @{ n = 'runtime: compose up ok'; r = $rtRel; t = "  _rt_compose up -d --no-deps n8n`n";                        want = 0 },
    @{ n = 'runtime: run ohne --rm'; r = $rtRel; t = "  docker run busybox true`n";                                want = 1 },
    @{ n = 'runtime: stop Helfer ok'; r = $rtRel; t = "  docker stop `"`${LA_PROJECT}-swap`" >/dev/null`n";       want = 0 },
    @{ n = 'runtime: stop frei';     r = $rtRel; t = "  docker stop `"`$c`"`n";                                    want = 1 },
    @{ n = 'runtime: info Speicher'; r = $rtRel; t = "  docker info --format '{{.MemTotal}}' 2>/dev/null`n";       want = 0 },
    @{ n = 'runtime: info frei';     r = $rtRel; t = "  docker info`n";                                              want = 1 },
    @{ n = 'runtime: image rm ok';   r = $rtRel; t = "  docker image rm `"`$1`" >/dev/null 2>&1`n";               want = 0 },
    @{ n = 'runtime: image rm -f';   r = $rtRel; t = "  docker image rm -f `"`$1`"`n";                             want = 1 },
    @{ n = 'runtime: image rm frei'; r = $rtRel; t = "  docker image rm `"`$img`"`n";                              want = 1 },
    @{ n = 'setup: version ok';      r = $setupRel; t = "  docker version >/dev/null 2>&1 || die x`n";           want = 0 },
    @{ n = 'setup: Kern-Aufruf ok';  r = $setupRel; t = "  docker `"`${a[@]}`" < `"`$in`" | tee `"`$OUT`" | jq x`n";  want = 0 },
    @{ n = 'setup: image rm ok';     r = $setupRel; t = "  docker image rm `"`$img`" >/dev/null 2>&1`n";          want = 0 },
    @{ n = 'setup: exec Link ok';    r = $setupRel; t = "  docker exec -i `"`$P-master`" stack wizard-url --hints-stdin --json`n"; want = 0 },
    @{ n = 'setup: exec frei';       r = $setupRel; t = "  docker exec -i `"`$P-master`" sh -c x`n";              want = 1 },
    @{ n = 'setup: enable Docker ok'; r = $setupRel; t = "  systemctl enable --now docker >&2`n";                 want = 0 },
    @{ n = 'setup: kill frei';       r = $setupRel; t = "  docker kill `"`$P-core`"`n";                             want = 1 },
    @{ n = 'setup: run frei';        r = $setupRel; t = "  docker run busybox true`n";                             want = 1 },
    @{ n = 'setup: compose';         r = $setupRel; t = "  docker compose down`n";                                  want = 1 },
    @{ n = 'setup: prune';           r = $setupRel; t = "  docker system prune -f`n";                               want = 2 },
    @{ n = 'setup: enable --now Einheit ok'; r = $setupRel; t = "  systemctl enable --now `"`$UNIT_NAME`" >&2 || warn x`n"; want = 0 },
    @{ n = 'setup: start Einheit ok'; r = $setupRel; t = "  systemctl start `"`$UNIT_NAME`" >&2`n";             want = 0 },
    @{ n = 'setup: start fremd';     r = $setupRel; t = "  systemctl start nginx`n";                                want = 1 },
    @{ n = 'setup: systemctl stop';  r = $setupRel; t = "  systemctl stop docker`n";                                want = 1 },
    @{ n = 'setup: runuser';         r = $setupRel; t = "  runuser -u x -- id`n";                                   want = 1 })) {
    $got = (Get-RuntimeWrapperIssues $sa.r $sa.t).Count
    if ($got -ne $sa.want) { $errors.Add("BETRIEBSART-WRAPPER SELBST-ASSERT '$($sa.n)': erwartet $($sa.want) Treffer, gefunden $got -- Check 32 ist defekt.") }
}
. (Join-Path $RepoRoot 'scripts\lib\contract_lint_gate.ps1')  # (47)-(49) Tor-Pruefungen; nach (32), nutzt dessen Lexer

# ---------------------------------------------------------------
# (33) COMPOSE-PINS: provisioning/compose/compose.yml + master.Dockerfile gegen die eine Adresse der Versions-Pins
#     (provision.sh N8N_VERSION/PG_VERSION/NODE_MAJOR) und gegen die Schutzregeln des Verbunds: jedes Image per Digest
#     (ein Pull verschiebt nie ein Tag des Nachbarn), jeder Dienst mit mem_limit, Label und Namens-Vorsatz, keine
#     Bind-Mounts ausser dem Docker-Socket, die externen Volumes = LA_STATE_VOLUMES (lib/runtime.sh), je n8n-Korrektur
#     (lib/n8n_patches.sh) genau ein Patch-Mount auf das Verzeichnis der Datei, subpath <id>@<N8N_VERSION>, kein Mount ohne Korrektur. Sonst liefe der Docker-Weg still mit einer
#     anderen n8n-/Postgres-Fassung als die CLI.
# ---------------------------------------------------------------
function Get-ComposePinIssues([string]$Cy, [hashtable]$Pin, [string[]]$StateVols, [object[]]$Patches) {
    $iss = New-Object System.Collections.Generic.List[string]
    $imgs = @{}
    foreach ($m in [regex]::Matches($Cy, '(?m)^\s+(\w+):\s*&img_\w+\s+(\S+)\s*$')) { $imgs[$m.Groups[1].Value] = $m.Groups[2].Value }
    if ($imgs.Count -lt 4) { $iss.Add("x-images-Block nicht lesbar ($($imgs.Count) Images) -- Check 33 ist defekt."); return , $iss }
    $imgs.Remove('master')   # eigene Pruefung unten (Get-MasterPin)
    foreach ($k in $imgs.Keys) { if ($imgs[$k] -notmatch '@sha256:[0-9a-f]{64}$') { $iss.Add("Image '$k' ($($imgs[$k])) ohne Digest -- nur per @sha256 pinnen (ein Tag allein kann sich verschieben).") } }
    if ($imgs['n8n'] -notmatch "^n8nio/n8n:$([regex]::Escape($Pin.N8N_VERSION))@") { $iss.Add("n8n-Image '$($imgs['n8n'])' passt nicht zu N8N_VERSION=$($Pin.N8N_VERSION) (provision.sh).") }
    if ($imgs['postgres'] -notmatch "^postgres:$([regex]::Escape($Pin.PG_VERSION))[.@]") { $iss.Add("Postgres-Image '$($imgs['postgres'])' passt nicht zu PG_VERSION=$($Pin.PG_VERSION).") }
    if ($imgs['node'] -notmatch "^node:$([regex]::Escape($Pin.NODE_MAJOR))[-.@]") { $iss.Add("Gateway-Image '$($imgs['node'])' passt nicht zu NODE_MAJOR=$($Pin.NODE_MAJOR).") }
    foreach ($m in [regex]::Matches($Cy, '(?m)^\s+image:\s*(\S+)')) {
        if ($m.Groups[1].Value -notmatch '^\*img_\w+$') { $iss.Add("image '$($m.Groups[1].Value)' -- nur ueber einen &img_-Anker aus x-images (Digest; master = &img_master).") }
    }
    # master: genau eine Pin-Zeile in einer der zwei Formen (scripts/lib/release_images.ps1); Dienst und Umgebung ueber den Anker,
    # sonst laesen der Helfer (master_swap) und rt_master_image_of verschiedene Werte.
    try { $null = Get-MasterPin $Cy } catch { $iss.Add("master-Pin: $($_.Exception.Message)") }
    if ([regex]::Matches($Cy, '(?m)^\s+(?:image|LA_MASTER_IMAGE):\s*\*img_master\s*$').Count -ne 2) { $iss.Add("master-Dienst: image und LA_MASTER_IMAGE muessen beide *img_master sein.") }
    $svcBlock = [regex]::Match($Cy, '(?ms)^services:[ \t]*\r?\n(.*?)(?=^\S|\z)').Groups[1].Value
    $svcs = [regex]::Matches($svcBlock, '(?ms)^  ([a-z0-9_]+):[ \t]*\r?\n(.*?)(?=^  [a-z0-9_]+:[ \t]*\r?$|\z)')
    if ($svcs.Count -lt 6) { $iss.Add("services-Block nicht lesbar ($($svcs.Count) Dienste) -- Check 33 ist defekt.") }
    foreach ($s in $svcs) {
        $nm = $s.Groups[1].Value; $b = $s.Groups[2].Value
        if ($b -notmatch '(?m)^\s+mem_limit:') { $iss.Add("Dienst '$nm' ohne mem_limit (Docker teilt den Speicher mit fremden Programmen).") }
        if ($b -notmatch '(?m)^\s+labels:\s*\*labels|<<:\s*\*pod') { $iss.Add("Dienst '$nm' ohne Label io.lifeagents.install (labels: *labels).") }
        if ($b -notmatch ('(?m)^\s+container_name:\s*\$\{LA_PROJECT:-lifeagents\}-' + [regex]::Escape($nm) + '\s*$')) { $iss.Add("Dienst '$nm' ohne container_name `${LA_PROJECT:-lifeagents}-$nm.") }
        foreach ($bm in [regex]::Matches($b, '(?m)^\s+-\s+"?([/.~][^:"]*):')) {
            if ($bm.Groups[1].Value -ne '/var/run/docker.sock') { $iss.Add("Dienst '$nm' mit Bind-Mount '$($bm.Groups[1].Value)' -- der master ruft compose aus dem Container auf, Host-Pfade gibt es dort nicht.") }
        }
    }
    $ext = @([regex]::Matches($Cy, '(?m)^  ([a-z_0-9]+):[ \t]*\r?\n\s+external:\s*true') | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
    if ((@($ext) -join ' ') -ne (@($StateVols | Sort-Object) -join ' ')) { $iss.Add("externe Volumes in compose.yml ($($ext -join ', ')) != LA_STATE_VOLUMES in lib/runtime.sh ($($StateVols -join ', ')).") }
    foreach ($v in $ext) {
        if ($Cy -notmatch ("(?m)^  ${v}:[ \t]*\r?\n\s+external:\s*true[ \t]*\r?\n\s+name:\s*\`$\{LA_PROJECT:-lifeagents\}_${v}\s*$")) { $iss.Add("externes Volume '$v' ohne name `${LA_PROJECT:-lifeagents}_$v (rt_volumes_ensure legt genau diesen Namen an).") }
    }
    # subpath = <id>@<N8N_VERSION>: sonst hinge ein vergessener oder alter Eintrag Dateien einer anderen n8n-Fassung ein (lib/n8n_patches.sh).
    $mounts = @(foreach ($m in [regex]::Matches($Cy, '(?m)^\s+source:\s*n8n_patches\s*\r?\n((?:[ \t]+(?!-\s)\S[^\n]*\n?){1,6})')) {
        @{ Target = [regex]::Match($m.Groups[1].Value, '(?m)^\s+target:\s*(\S+)').Groups[1].Value; Sub = [regex]::Match($m.Groups[1].Value, '(?m)^\s+subpath:\s*(\S+)').Groups[1].Value } })
    foreach ($mt in $mounts) {
        $mid = $mt.Sub -replace '@.*$', ''
        if (@($Patches | ForEach-Object { $_.Id }) -notcontains $mid) { $iss.Add("Patch-Mount '$($mt.Sub)' ohne Korrektur in lib/n8n_patches.sh -- Mount streichen.") }
        elseif ($mt.Sub -ne "$mid@$($Pin.N8N_VERSION)") { $iss.Add("Patch-Mount '$($mt.Sub)': subpath muss '$mid@$($Pin.N8N_VERSION)' lauten (Ordner aus dem Image der gepinnten n8n-Fassung).") } }
    foreach ($p in $Patches) {
        $tail = (($p.Path -split 'node_modules/')[-1]) -replace '/[^/]+$', ''   # Verzeichnis der Datei (Mount = Verzeichnis)
        $mm = @($mounts | Where-Object { ($_.Sub -replace '@.*$', '') -eq $p.Id })
        if ($mm.Count -ne 1) { $iss.Add("n8n-Korrektur '$($p.Id)' hat $($mm.Count) Patch-Mount(s) (subpath $($p.Id)@$($Pin.N8N_VERSION), erwartet genau 1).") }
        elseif (-not $mm[0].Target.EndsWith("/$tail")) { $iss.Add("Patch-Mount '$($p.Id)' zielt auf '$($mm[0].Target)', passt nicht zu '$tail' (lib/n8n_patches.sh).") }
    }
    return , $iss
}
. (Join-Path $RepoRoot 'scripts\lib\release_images.ps1')
$composePath = Join-Path $provDir 'compose\compose.yml'
$masterDf    = Join-Path $provDir 'compose\master.Dockerfile'
$provTxt = [System.IO.File]::ReadAllText((Join-Path $provDir 'provision.sh'), $Utf8NoBom)
$cPin = @{}
foreach ($k in 'N8N_VERSION', 'PG_VERSION', 'NODE_MAJOR') {
    $m = [regex]::Match($provTxt, "(?m)^$k=`"\`$\{${k}:-([^}]+)\}`"")
    if ($m.Success) { $cPin[$k] = $m.Groups[1].Value } else { $errors.Add("COMPOSE-PINS: $k-Pin in provision.sh nicht lesbar -- Check 33 ist defekt.") }
}
$rtTxt = [System.IO.File]::ReadAllText((Join-Path $provDir 'lib\runtime.sh'), $Utf8NoBom)
$cState = @(([regex]::Match($rtTxt, '(?m)^LA_STATE_VOLUMES="([^"]+)"').Groups[1].Value -split '\s+') | Where-Object { $_ })
if (-not $cState.Count) { $errors.Add("COMPOSE-PINS: LA_STATE_VOLUMES in lib/runtime.sh nicht lesbar -- Check 33 ist defekt.") }
# Kern (lib/stack_core.sh) und Helfer des master-Wechsels (lib/master_swap.sh) setzen die Werte aus einer Liste: jede
# Variable, die compose.yml interpoliert, muss in LA_STACK_VARS stehen — sonst entstuende der master mit anderer Definition
# (oder gar nicht).
if (Test-Path $composePath) {
    $stackVars = @(([regex]::Match($rtTxt, '(?m)^LA_STACK_VARS="([^"]+)"').Groups[1].Value -split '\s+') | Where-Object { $_ })
    if (-not $stackVars.Count) { $errors.Add("COMPOSE-PINS: LA_STACK_VARS in lib/runtime.sh nicht lesbar -- Check 33 ist defekt.") }
    else {
        $cyVars = @([regex]::Matches([System.IO.File]::ReadAllText($composePath, $Utf8NoBom), '\$\{(LA_[A-Z0-9_]+)') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        foreach ($v in $cyVars) { if ($stackVars -notcontains $v) { $errors.Add("COMPOSE-PINS: compose.yml interpoliert $v, LA_STACK_VARS (lib/runtime.sh) kennt es nicht -- Kern und Helfer legten den master anders an.") } }
    }
}
# Kern-Aufruf der Start-App (DockerCall::CoreRun) = setup.sh boot-start: dieselbe Form. Der Container-Name ist Vertrag (der
# Kern findet darueber sein Abbild, rt_core_container); Werte, Volumes und Container legt nur der Kern an.
# Datei fehlt (Branch ohne App) = nichts zu pruefen.
$appContract = Join-Path $provDir 'desktop\core\src\contract.rs'
function Get-RsConst([string]$Rs, [string]$Name) {
    $m = [regex]::Match($Rs, "(?m)^pub const $Name\s*:\s*&(?:'static\s+)?str\s*=\s*`"([^`"]+)`";")
    if ($m.Success) { return $m.Groups[1].Value } else { return $null }
}
function Get-BootStartBlock([string]$Sh) {
    return [regex]::Match($Sh, '(?ms)^\s*boot-start\)\s*\r?\n(.*?);;').Groups[1].Value
}
function Get-CoreRunArm([string]$Rs) {
    return [regex]::Match($Rs, '(?ms)DockerCall::CoreRun \{ verb, image \} => \{(.*?)\r?\n\s*\}').Groups[1].Value
}
$setupPath = Join-Path $provDir 'setup.sh'
if ((Test-Path $appContract) -and (Test-Path $setupPath)) {
    $appRs = [System.IO.File]::ReadAllText($appContract, $Utf8NoBom)
    $coreName = Get-RsConst $appRs 'CORE_CONTAINER'; $sockMount = Get-RsConst $appRs 'DOCKER_SOCKET_MOUNT'
    $rtSuffix = [regex]::Match($rtTxt, "(?m)^rt_core_container\(\)\s*\{\s*printf '%s(-[a-z]+)%s'").Groups[1].Value
    $boot = Get-BootStartBlock ([System.IO.File]::ReadAllText($setupPath, $Utf8NoBom))
    if (-not $coreName -or -not $sockMount) { $errors.Add("COMPOSE-PINS: CORE_CONTAINER/DOCKER_SOCKET_MOUNT in provisioning/desktop/core/src/contract.rs nicht lesbar -- Check 33 ist defekt oder die Form hat sich geaendert.") }
    elseif (-not $rtSuffix -or -not $boot) { $errors.Add("COMPOSE-PINS: rt_core_container (lib/runtime.sh) oder boot-start (setup.sh) nicht lesbar -- Check 33 ist defekt.") }
    else {
        if ($coreName -ne "lifeagents$rtSuffix") { $errors.Add("COMPOSE-PINS: CORE_CONTAINER der Start-App ($coreName) != rt_core_container in lib/runtime.sh (lifeagents$rtSuffix) -- der Kern faende sein Abbild nicht.") }
        foreach ($t in @('--rm', "--name `"`$P$rtSuffix`"", "--label `"io.lifeagents.install=`$P`"", '--env LA_CORE=1', "--mount $sockMount", "{{.Config.Image}}' `"`$P-master`"", 'stack start --json')) {
            if (-not $boot.Contains($t)) { $errors.Add("COMPOSE-PINS: setup.sh boot-start ohne '$t' -- Kern-Aufruf der Start-App (DockerCall::CoreRun) und boot-start sind dieselbe Form.") }
        }
        $rsArm = Get-CoreRunArm ([System.IO.File]::ReadAllText((Join-Path $provDir 'desktop\core\src\docker.rs'), $Utf8NoBom))
        foreach ($t in @('"run", "--rm", "--name", CORE_CONTAINER, "--label"', '{LABEL}={PROJECT}', '"--env", "LA_CORE=1", "--mount", DOCKER_SOCKET_MOUNT, image, "stack"', 'verb.args()', '"--json"')) {
            if (-not $rsArm.Contains($t)) { $errors.Add("COMPOSE-PINS: DockerCall::CoreRun (provisioning/desktop/core/src/docker.rs) ohne '$t' -- Kern-Aufruf der Start-App und setup.sh boot-start sind dieselbe Form.") }
        }
    }
}
foreach ($sa in @(
    @{ n = 'Konstante lesbar'; got = (Get-RsConst "pub const CORE_CONTAINER: &str = `"lifeagents-core`";`n" 'CORE_CONTAINER'); want = 'lifeagents-core' },
    @{ n = 'boot-start-Block'; got = (Get-BootStartBlock "case x in`n  boot-start)`n    exec docker run --rm img stack start --json ;;`n  *) y ;;`n").Trim(); want = 'exec docker run --rm img stack start --json' },
    @{ n = 'CoreRun-Arm'; got = (Get-CoreRunArm "            DockerCall::CoreRun { verb, image } => {`n                p(&mut a, &[`"run`"]);`n            }`n            DockerCall::X => {}`n").Trim(); want = 'p(&mut a, &["run"]);' })) {
    if ($sa.got -ne $sa.want) { $errors.Add("COMPOSE-PINS SELBST-ASSERT '$($sa.n)': erwartet '$($sa.want)', gefunden '$($sa.got)' -- Check 33 ist defekt.") }
}
# Linux-Einrichter: im Baum nur der Platzhalter MASTER_IMAGE_PIN='' (das master-Image traegt die neutrale Form, den Pin setzt erst
# das Release-Asset ein: scripts/release_setup_asset.ps1, geprueft vom Job sign in release.yml).
if (Test-Path $setupPath) {
    try { if ((Get-SetupPin ([System.IO.File]::ReadAllText($setupPath, $Utf8NoBom))) -ne '') { $errors.Add("COMPOSE-PINS: provisioning/setup.sh traegt im Baum einen Abbild-Pin -- erwartet MASTER_IMAGE_PIN='' (den Pin setzt das Release-Asset).") } }
    catch { $errors.Add("COMPOSE-PINS: provisioning/setup.sh: $($_.Exception.Message)") }
}
foreach ($sa in @(
    @{ n = 'Platzhalter';     t = "MASTER_IMAGE_PIN=''`n";                        want = '' },
    @{ n = 'Pin gesetzt';     t = "MASTER_IMAGE_PIN='r.example/o/m@sha256:$('a' * 64)'`n"; want = "r.example/o/m@sha256:$('a' * 64)" })) {
    $got = Get-SetupPin $sa.t
    if ($got -ne $sa.want) { $errors.Add("COMPOSE-PINS SELBST-ASSERT 'setup.sh $($sa.n)': erwartet '$($sa.want)', gefunden '$got' -- Check 33 ist defekt.") }
}
$cPatches = @([regex]::Matches([System.IO.File]::ReadAllText((Join-Path $provDir 'lib\n8n_patches.sh'), $Utf8NoBom), '(?m)^\s+"([a-z0-9-]+)\|([^|]+)\|') |
    ForEach-Object { @{ Id = $_.Groups[1].Value; Path = $_.Groups[2].Value } })
if (-not (Test-Path $composePath)) { $errors.Add("COMPOSE-PINS: provisioning/compose/compose.yml fehlt.") }
elseif ($cPin.Count -eq 3) {
    foreach ($m in (Get-ComposePinIssues ([System.IO.File]::ReadAllText($composePath, $Utf8NoBom)) $cPin $cState $cPatches)) { $errors.Add("COMPOSE-PINS: $m") }
}
# Abgeleitete Volumes (von Compose verwaltet, nicht external) = LA_DERIVED_VOLUMES: sonst liesse der Deinstaller ein neues
# Volume stehen, und `--delete-data` fiele spaeter ueber den Rest.
function Get-ComposeDerivedVolumes([string]$Cy) {
    $blk = [regex]::Match($Cy, '(?ms)^volumes:[ \t]*\r?\n(.*?)(?=^\S|\z)').Groups[1].Value
    return @([regex]::Matches($blk, '(?ms)^  ([a-z_0-9]+):[^\n]*\n((?:(?!  [a-z_0-9]+:)[^\n]*\n?)*)') |
        Where-Object { $_.Groups[2].Value -notmatch '(?m)^\s+external:\s*true' } | ForEach-Object { $_.Groups[1].Value } | Sort-Object)
}
$cDerived = @(([regex]::Match($rtTxt, '(?m)^LA_DERIVED_VOLUMES="([^"]+)"').Groups[1].Value -split '\s+') | Where-Object { $_ } | Sort-Object)
if (-not $cDerived.Count) { $errors.Add("COMPOSE-PINS: LA_DERIVED_VOLUMES in lib/runtime.sh nicht lesbar -- Check 33 ist defekt.") }
elseif (Test-Path $composePath) {
    $cyDerived = Get-ComposeDerivedVolumes ([System.IO.File]::ReadAllText($composePath, $Utf8NoBom))
    if (($cyDerived -join ' ') -ne ($cDerived -join ' ')) { $errors.Add("COMPOSE-PINS: abgeleitete Volumes in compose.yml ($($cyDerived -join ', ')) != LA_DERIVED_VOLUMES in lib/runtime.sh ($($cDerived -join ', ')) -- der Deinstaller liesse sie stehen.") }
}
$saCy = "volumes:`n  a:`n    external: true`n    name: x`n  b:`n    labels: *labels`n  c:     # Kommentar`n    labels: *labels`nx-end: 1`n"
if (((Get-ComposeDerivedVolumes $saCy) -join ' ') -ne 'b c') { $errors.Add("COMPOSE-PINS SELBST-ASSERT 'abgeleitete Volumes': erwartet 'b c', gefunden '$((Get-ComposeDerivedVolumes $saCy) -join ' ')' -- Check 33 ist defekt.") }
if (Test-Path $masterDf) {
    foreach ($m in [regex]::Matches([System.IO.File]::ReadAllText($masterDf, $Utf8NoBom), '(?m)^FROM\s+(\S+)')) {
        $img = $m.Groups[1].Value
        if ($img -notmatch '@sha256:[0-9a-f]{64}$') { $errors.Add("COMPOSE-PINS: master.Dockerfile FROM '$img' ohne Digest.") }
        if ($img -match '^node:(\d+)' -and $cPin.NODE_MAJOR -and $Matches[1] -ne $cPin.NODE_MAJOR) { $errors.Add("COMPOSE-PINS: master.Dockerfile Node $($Matches[1]) != NODE_MAJOR=$($cPin.NODE_MAJOR).") }
    }
}
$saPin = @{ N8N_VERSION = '2.45.7'; PG_VERSION = '17'; NODE_MAJOR = '24' }
$saD = '@sha256:' + ('a' * 64)
$saValid = "x-images:`n  busybox: &img_busybox busybox:1$saD`n  postgres: &img_postgres postgres:17$saD`n  n8n: &img_n8n n8nio/n8n:2.45.7$saD`n  node: &img_node node:24-alpine$saD`n  master: &img_master $MasterPinNeutral`n" +
        "services:`n" + ((@('sa', 'sb', 'sc', 'sd', 'se') | ForEach-Object { "  ${_}:`n    image: *img_busybox`n    container_name: `${LA_PROJECT:-lifeagents}-$_`n    labels: *labels`n    mem_limit: 8m`n" }) -join '') +
        "  master:`n    image: *img_master`n    container_name: `${LA_PROJECT:-lifeagents}-master`n    labels: *labels`n    mem_limit: 8m`n    environment:`n      LA_MASTER_IMAGE: *img_master`n" +
        "  n8n:`n    image: *img_n8n`n    container_name: `${LA_PROJECT:-lifeagents}-n8n`n    labels: *labels`n    mem_limit: 1g`n    volumes:`n      - type: volume`n        source: n8n_patches`n        target: /x/node_modules/@n8n/p`n        read_only: true`n        volume:`n          subpath: fix-a@2.45.7`n" +
        "volumes:`n  pgdata:`n    external: true`n    name: `${LA_PROJECT:-lifeagents}_pgdata`n"
$saP = @(@{ Id = 'fix-a'; Path = 'pkg/node_modules/@n8n/p/f.js' })
foreach ($sa in @(
    @{ n = 'gueltig';          t = $saValid;                                              want = 0 },
    @{ n = 'ohne Digest';      t = $saValid -replace 'busybox:1@sha256:a+', 'busybox:1';  want = 1 },
    @{ n = 'n8n-Pin';          t = $saValid -replace 'n8n:2\.45\.7', 'n8n:2.44.4';        want = 1 },
    @{ n = 'ohne mem_limit';   t = $saValid -replace '    mem_limit: 1g\n', '';           want = 1 },
    @{ n = 'Bind-Mount';       t = $saValid -replace '      - type: volume', "      - /srv/x:/y`n      - type: volume"; want = 1 },
    @{ n = 'Volume-Liste';     t = $saValid -replace 'pgdata', 'pgdatax';                 want = 1 },
    @{ n = 'Patch-Mount fehlt'; t = $saValid -replace 'subpath: fix-a', 'subpath: fix-b';  want = 2 },   # fix-a ohne Mount + fix-b ohne Korrektur
    @{ n = 'Patch-Mount ohne Version'; t = $saValid -replace 'subpath: fix-a@2\.45\.7', 'subpath: fix-a'; want = 1 },
    @{ n = 'Patch-Mount alte Version'; t = $saValid -replace 'subpath: fix-a@2\.45\.7', 'subpath: fix-a@2.44.4'; want = 1 },
    @{ n = 'Patch-Mount ohne Korrektur'; t = $saValid -replace '(subpath: fix-a@2\.45\.7\n)', "`$1      - type: volume`n        source: n8n_patches`n        target: /x/node_modules/@n8n/q`n        read_only: true`n        volume:`n          subpath: fix-z@2.45.7`n"; want = 1 },
    @{ n = 'master-Pin gesetzt'; t = $saValid.Replace($MasterPinNeutral, '${LA_MASTER_IMAGE:-ghcr.io/o/r/master' + $saD + '}'); want = 0 },
    @{ n = 'master-Pin mit Tag'; t = $saValid.Replace($MasterPinNeutral, '${LA_MASTER_IMAGE:-ghcr.io/o/r/master:v1}'); want = 1 },
    @{ n = 'master ohne Anker'; t = $saValid.Replace('      LA_MASTER_IMAGE: *img_master', '      LA_MASTER_IMAGE: x'); want = 1 })) {
    $got = (Get-ComposePinIssues $sa.t $saPin @('pgdata') $saP).Count
    if ($got -ne $sa.want) { $errors.Add("COMPOSE-PINS SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got ($((Get-ComposePinIssues $sa.t $saPin @('pgdata') $saP) -join '; ')) -- Check 33 ist defekt.") }
}

# ---------------------------------------------------------------
# (34) RAND-PFADE: eine Liste oeffentlicher Pfade fuer beide Installationswege. Quelle ist allein
#     LA_PUBLIC_PATHS in provisioning/lib/common.sh: das Caddyfile der CLI (templates/Caddyfile.tpl, Platzhalter
#     @@PUBLIC_PATHS@@), die Hilfetexte (owner_connect.sh) und der Rand des Docker-Verbunds (lib/reach.sh schreibt den
#     Baustein, edge importiert ihn) lesen sie. Verboten ist eine zweite, von Hand gepflegte Liste: eine Zeile mit
#     '/webhook/*' und '/webhook-waiting/*' darf in provisioning/ nur die LA_PUBLIC_PATHS-Zeile sein. '/webhook-test/*'
#     (Test-Laeufe des Editors) darf nirgends in provisioning/ stehen: der Pfad ist nie oeffentlich. Dazu die Sperren des Rands: Editor-
#     und Wizard-Eingang brechen Verbindungen aus dem eigenen Namensraum (= Tailnet) ab, :8088 importiert den Baustein,
#     jede Caddy-Konfiguration hat `admin off`. Selbst-Asserts.
# ---------------------------------------------------------------
function Get-EdgePathIssues([hashtable]$Files) {
    # $Files: relativer Pfad -> Inhalt (provisioning/**); Pflicht: lib/common.sh, templates/Caddyfile.tpl, compose/compose.yml.
    $iss = New-Object System.Collections.Generic.List[string]
    $common = $Files['provisioning/lib/common.sh']; $tpl = $Files['provisioning/templates/Caddyfile.tpl']; $cy = $Files['provisioning/compose/compose.yml']
    if ($null -eq $common -or $null -eq $tpl -or $null -eq $cy) { $iss.Add('common.sh, Caddyfile.tpl oder compose.yml fehlt.'); return , $iss }
    $def = @([regex]::Matches($common, "(?m)^LA_PUBLIC_PATHS='([^']+)'\s*$"))
    if ($def.Count -ne 1) { $iss.Add("lib/common.sh: $($def.Count) Zeilen LA_PUBLIC_PATHS='...' (erwartet 1).") }
    elseif ($def[0].Groups[1].Value -notmatch '(^| )/webhook-waiting/\*( |$)') { $iss.Add("LA_PUBLIC_PATHS ohne /webhook-waiting/* (Pflicht fuer die Bestaetigungs-Knoepfe).") }
    if ([regex]::Matches($tpl, '(?m)^\s*@lifeagents\s+path\s+@@PUBLIC_PATHS@@\s*$').Count -ne 1) { $iss.Add("templates/Caddyfile.tpl: Matcher muss genau '@lifeagents path @@PUBLIC_PATHS@@' sein.") }
    foreach ($k in $Files.Keys) {
        $lines = @($Files[$k] -split "`n" | Where-Object { $_ -like '*/webhook/`**' -and $_ -like '*/webhook-waiting/`**' -and $_ -notmatch "^LA_PUBLIC_PATHS='" })
        if ($lines.Count) { $iss.Add("${k}: zweite Liste oeffentlicher Pfade ($($lines.Count) Zeile(n) mit '/webhook/*' und '/webhook-waiting/*') -- LA_PUBLIC_PATHS (common.sh) nutzen.") }
        $open = @($Files[$k] -split "`n" | Where-Object { $_ -like '*/webhook-test/`**' })
        if ($open.Count) { $iss.Add("${k}: '/webhook-test/*' ($($open.Count) Zeile(n)) -- der Pfad startet Test-Laeufe des Editors und ist nie oeffentlich.") }
    }
    if ([regex]::Matches($cy, '(?m)^\s+import /tmp/public\.caddy\s*$').Count -ne 1) { $iss.Add("compose.yml: Eingang :8088 importiert den Baustein nicht genau einmal ('import /tmp/public.caddy').") }
    $aborts = [regex]::Matches($cy, '(?m)^\s+abort @own_netns\s*$').Count
    if ($aborts -ne 2) { $iss.Add("compose.yml: $aborts Sperre(n) 'abort @own_netns' (erwartet 2: Editor :8080 und Wizard :8081).") }
    $caddies = [regex]::Matches($cy, '(?m)^\s+LA_CADDYFILE:\s*\|').Count
    $admins  = [regex]::Matches($cy, '(?m)^\s+admin off\s*$').Count
    if ($admins -lt $caddies) { $iss.Add("compose.yml: $caddies Caddy-Konfiguration(en), aber nur $admins mit 'admin off'.") }
    return , $iss
}
$edgeFiles = @{}
foreach ($fi in (Get-ChildItem -Path $provDir -Recurse -File | Where-Object { $_.Extension -in '.sh', '.tpl', '.yml', '.js' })) {
    $rel = 'provisioning/' + $fi.FullName.Substring($provDir.Length).TrimStart('\', '/').Replace('\', '/')
    $edgeFiles[$rel] = [System.IO.File]::ReadAllText($fi.FullName, $Utf8NoBom)
}
foreach ($m in (Get-EdgePathIssues $edgeFiles)) { $errors.Add("RAND-PFADE: $m") }
$saValid = @{
    'provisioning/lib/common.sh'            = "LA_PUBLIC_PATHS='/webhook/* /webhook-waiting/*'`n"
    'provisioning/templates/Caddyfile.tpl'  = "x {`n`t@lifeagents path @@PUBLIC_PATHS@@`n}`n"
    'provisioning/compose/compose.yml'      = "    LA_CADDYFILE: |`n        {`n          admin off`n        }`n        :8080 {`n          abort @own_netns`n        }`n        :8081 {`n          abort @own_netns`n        }`n        :8088 {`n          import /tmp/public.caddy`n        }`n"
}
function Copy-EdgeSa([hashtable]$Base, [string]$Key, [string]$Val) { $h = @{}; foreach ($k in $Base.Keys) { $h[$k] = $Base[$k] }; $h[$Key] = $Val; return $h }
foreach ($sa in @(
    @{ n = 'gueltig';            f = $saValid;                                                                                                       want = 0 },
    @{ n = 'zweite Liste';       f = (Copy-EdgeSa $saValid 'provisioning/lib/owner_connect.sh' "    /webhook/*   /webhook-waiting/*`n");                 want = 1 },
    @{ n = 'Liste im Rand';      f = (Copy-EdgeSa $saValid 'provisioning/compose/compose.yml' ($saValid['provisioning/compose/compose.yml'] -replace 'import /tmp/public\.caddy', '@lifeagents path /webhook/* /webhook-waiting/*')); want = 2 },
    @{ n = 'Test-Pfad offen';    f = (Copy-EdgeSa $saValid 'provisioning/lib/common.sh' "LA_PUBLIC_PATHS='/webhook/* /webhook-test/* /webhook-waiting/*'`n"); want = 1 },
    @{ n = 'Vorlage fest';       f = (Copy-EdgeSa $saValid 'provisioning/templates/Caddyfile.tpl' "x {`n`t@lifeagents path /webhook/*`n}`n");             want = 1 },
    @{ n = 'ohne waiting';       f = (Copy-EdgeSa $saValid 'provisioning/lib/common.sh' "LA_PUBLIC_PATHS='/webhook/*'`n");                               want = 1 },
    @{ n = 'Sperre fehlt';       f = (Copy-EdgeSa $saValid 'provisioning/compose/compose.yml' ($saValid['provisioning/compose/compose.yml'] -replace '(?s)(:8081 \{\n)\s+abort @own_netns\n', '$1')); want = 1 },
    @{ n = 'admin fehlt';        f = (Copy-EdgeSa $saValid 'provisioning/compose/compose.yml' ($saValid['provisioning/compose/compose.yml'] -replace '\s+admin off\n', "`n")); want = 1 })) {
    $got = (Get-EdgePathIssues $sa.f).Count
    if ($got -ne $sa.want) { $errors.Add("RAND-PFADE SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got ($((Get-EdgePathIssues $sa.f) -join '; ')) -- Check 34 ist defekt.") }
}

# ---------------------------------------------------------------
# (35) KNOPF-ANLAGE AN DIE FREIGABE-STUFE GEKOPPELT: Ein Registry-Prefix, der per Knopf ohne HITL-Gate anlegt, darf eine
#     spaetere Verschaerfung der Stufe der Einzel-Werkzeuge nicht still umgehen. Solange ein Paket den Prefix traegt, muessen
#     die gekoppelten Werkzeuge im approval_matrix-Block die Stufe haben, die der Knopf-Weg nachbildet (owner_info = der
#     Owner bekommt bei Mitgliedern einen Hinweis, result.owner_notice). Wird die Stufe verschaerft, muss der Handler mit.
#     price_up (Prompt-Art der offenen Frage): ein Mitglied uebernimmt per Knopf nur den neuen Betrag einer Zahlung am eigenen
#     Konto, der Owner bekommt owner_notice; gekoppelt an die heutige Stufe owner_approval von
#     tool_set_recurring_payment: aendert sich die Stufe, muss die answer_fn mit (docs/reference/packages.md *Knopf statt Karte*).
#     Selbst-Asserts.
# ---------------------------------------------------------------
$knopfKopplung = @{ 'rsug' = @{ tier = 'owner_info'; tools = @('tool_create_recurring_payment', 'tool_create_recurring_transfer') }
                   'price_up' = @{ tier = 'owner_approval'; tools = @('tool_set_recurring_payment') } }
function Get-ButtonTierIssues($Manifest, [string]$Pkg, [hashtable]$Coupling) {
    $iss = New-Object System.Collections.Generic.List[string]
    $cb = $Manifest.callback_handlers
    $pk = $Manifest.prompt_kinds
    foreach ($prefix in $Coupling.Keys) {
        $has = ($null -ne $cb -and $cb.PSObject.Properties[$prefix]) -or ($null -ne $pk -and $pk.PSObject.Properties[$prefix])
        if (-not $has) { continue }
        foreach ($tool in $Coupling[$prefix].tools) {
            $wf = "agent.$Pkg.$tool"
            $e = if ($Manifest.approval_matrix) { $Manifest.approval_matrix.PSObject.Properties[$wf] } else { $null }
            $tier = if ($e) { "$($e.Value.tier)" } else { '' }
            if ($tier -ne $Coupling[$prefix].tier) {
                $iss.Add("${Pkg}: Prefix '$prefix' legt per Knopf an, aber $wf hat Stufe '$tier' (erwartet '$($Coupling[$prefix].tier)') -- Handler und Stufe gemeinsam aendern.")
            }
        }
    }
    return , $iss
}
foreach ($mf in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\manifest.json'))) {
    $m = [System.IO.File]::ReadAllText($mf.FullName, $Utf8NoBom) | ConvertFrom-Json
    foreach ($i in (Get-ButtonTierIssues $m $mf.Directory.Name $knopfKopplung)) { $errors.Add("KNOPF-STUFE: $i") }
}
$saMf = '{"callback_handlers":{"rsug":{}},"approval_matrix":{"agent.x.tool_create_recurring_payment":{"tier":"owner_info"},"agent.x.tool_create_recurring_transfer":{"tier":"owner_info"}}}' | ConvertFrom-Json
foreach ($sa in @(
    @{ n = 'gueltig'; m = $saMf; want = 0 },
    @{ n = 'verschaerft'; m = ($saMf | ConvertTo-Json -Depth 5).Replace('"owner_info"', '"owner_approval"') | ConvertFrom-Json; want = 2 },
    @{ n = 'ohne Prefix'; m = ('{"callback_handlers":{},"approval_matrix":{}}' | ConvertFrom-Json); want = 0 },
    @{ n = 'Stufe fehlt'; m = ('{"callback_handlers":{"rsug":{}},"approval_matrix":{}}' | ConvertFrom-Json); want = 2 },
    @{ n = 'Prompt-Art gueltig'; m = ('{"prompt_kinds":{"price_up":{}},"approval_matrix":{"agent.x.tool_set_recurring_payment":{"tier":"owner_approval"}}}' | ConvertFrom-Json); want = 0 },
    @{ n = 'Prompt-Art Stufe geaendert'; m = ('{"prompt_kinds":{"price_up":{}},"approval_matrix":{"agent.x.tool_set_recurring_payment":{"tier":"owner_only"}}}' | ConvertFrom-Json); want = 1 })) {
    $got = (Get-ButtonTierIssues $sa.m 'x' $knopfKopplung).Count
    if ($got -ne $sa.want) { $errors.Add("KNOPF-STUFE SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 35 ist defekt.") }
}

# ---------------------------------------------------------------
# (36) WERKZEUG BRAUCHT TESTFALL (Regel "Neues Tool => Golden-Case", CLAUDE.md Testing): jedes Schreib-Werkzeug
#      agent.<pkg>.tool_* (Nicht-Core) wird von mindestens einem Fall in tests/agent/<pkg|cross|core>/*_cases.json
#      per expected_tool erwartet. Schreib-Werkzeug (maschinenlesbar, keine Namensliste) = Workflow, der im
#      approval_matrix-Block des Manifests steht (HITL-Karte) ODER eine fn aufruft, deren R__-Kopf-Tag "WRITE"
#      traegt (Karte-lose Writes: Fortschritts-Flag, Staging). Fail-closed mit Ausnahmeliste (Ratchet)
#      scripts/build/tool_case_allowlist.json: ein Werkzeug ohne Fall und ohne Eintrag = Fehler; ein Eintrag,
#      dessen Werkzeug einen Fall hat / kein Schreib-Werkzeug / nicht existiert = ebenfalls Fehler (Liste schrumpft nur).
#      Selbst-Asserts. Dateien = provides.tools prueft layout_lint L9.
# ---------------------------------------------------------------
function Get-ToolCaseIssues([string[]]$WriteTools, [string[]]$Covered, [string[]]$Allow, [string[]]$AllTools) {
    $iss = New-Object System.Collections.Generic.List[string]
    foreach ($t in $WriteTools) {
        if (($Covered -notcontains $t) -and ($Allow -notcontains $t)) {
            $iss.Add("Schreib-Werkzeug '$t' hat keinen Fall (expected_tool in tests/agent/<pkg>/*_cases.json) und steht nicht in der Ausnahmeliste -- Fall bauen (neue Eintraege in die Liste sind verboten, sie darf nur schrumpfen).")
        }
    }
    foreach ($a in $Allow) {
        if ($AllTools -notcontains $a)         { $iss.Add("Ausnahmeliste: '$a' ist kein Werkzeug (mehr) -- Eintrag streichen.") }
        elseif ($WriteTools -notcontains $a)   { $iss.Add("Ausnahmeliste: '$a' ist kein Schreib-Werkzeug -- Eintrag streichen.") }
        elseif ($Covered -contains $a)         { $iss.Add("Ausnahmeliste: '$a' hat inzwischen einen Fall -- Eintrag streichen (Ratchet).") }
    }
    return , $iss
}

# fn-Kopf-Tags: "-- <schema>.fn_x (TAG ...)" in den ersten Zeilen jeder R__fn_*.sql
$fnWrite = @{}
foreach ($sf in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\db\migrations\R__fn_*.sql'))) {
    $head = (([System.IO.File]::ReadAllLines($sf.FullName, $Utf8NoBom) | Select-Object -First 6) -join "`n")
    $hm = [regex]::Match($head, '(?m)^--\s+(?:[a-z_]+\.)?(fn_[a-z0-9_]+)\s*\(([^\r\n]*)')
    if ($hm.Success) { $fnWrite[$hm.Groups[1].Value] = ($hm.Groups[2].Value -match '(?i)write') }
}
$allToolsT = @(); $writeToolsT = @()
foreach ($pd in (Get-ChildItem $pkgDir -Directory | Where-Object { $_.Name -ne 'core' })) {
    $pk = $pd.Name
    $mfT = [System.IO.File]::ReadAllText((Join-Path $pd.FullName 'manifest.json'), $Utf8NoBom) | ConvertFrom-Json
    $matrixT = if ($mfT.PSObject.Properties['approval_matrix'] -and $mfT.approval_matrix) { @($mfT.approval_matrix.PSObject.Properties.Name) } else { @() }
    foreach ($wf in (Get-ChildItem (Join-Path $pd.FullName 'workflows\*.json') -ErrorAction SilentlyContinue)) {
        $raw = [System.IO.File]::ReadAllText($wf.FullName, $Utf8NoBom)
        $wn = [string](($raw | ConvertFrom-Json).name)
        $wm = [regex]::Match($wn, "^agent\.$pk\.(tool_[a-z0-9_]+)$")
        if (-not $wm.Success) { continue }
        $tn = "$pk.$($wm.Groups[1].Value)"
        $allToolsT += $tn
        $isWrite = ($matrixT -contains $wn)
        if (-not $isWrite) {
            foreach ($fm in [regex]::Matches($raw, 'fn_[a-z0-9_]+')) { if ($fnWrite[$fm.Value]) { $isWrite = $true; break } }
        }
        if ($isWrite) { $writeToolsT += $tn }
    }
}
$coveredT = @()
. (Join-Path $RepoRoot 'scripts\build\lib\agent_cases.ps1')
foreach ($cf in (Get-AgentCaseFile $RepoRoot)) {
    $cdir = ($cf.Rel -split '/')[2]
    foreach ($c in $cf.Cases) {
        if (-not $c.PSObject.Properties['expected_tool']) { continue }
        foreach ($et in @($c.expected_tool)) {
            if (-not $et) { continue }
            if ($cdir -in @('cross', 'core')) { foreach ($pd in (Get-ChildItem $pkgDir -Directory)) { $coveredT += "$($pd.Name).$et" } }
            else { $coveredT += "$cdir.$et" }
        }
    }
}
$allowT = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'scripts\build\tool_case_allowlist.json'), $Utf8NoBom) | ConvertFrom-Json
$allowList = @($allowT.allow | ForEach-Object { [string]$_.tool })
foreach ($i in (Get-ToolCaseIssues ($writeToolsT | Sort-Object -Unique) ($coveredT | Sort-Object -Unique) $allowList ($allToolsT | Sort-Object -Unique))) { $errors.Add("TOOL-TESTFALL: $i") }
foreach ($sa in @(
    @{ n = 'alles gedeckt';      w = @('p.tool_a'); c = @('p.tool_a'); a = @();            all = @('p.tool_a'); want = 0 },
    @{ n = 'ohne Fall';          w = @('p.tool_a'); c = @();           a = @();            all = @('p.tool_a'); want = 1 },
    @{ n = 'Ausnahme gilt';      w = @('p.tool_a'); c = @();           a = @('p.tool_a');  all = @('p.tool_a'); want = 0 },
    @{ n = 'Ausnahme ueberfl.';  w = @('p.tool_a'); c = @('p.tool_a'); a = @('p.tool_a');  all = @('p.tool_a'); want = 1 },
    @{ n = 'Ausnahme Lesetool';  w = @();           c = @();           a = @('p.tool_r');  all = @('p.tool_r'); want = 1 },
    @{ n = 'Ausnahme verwaist';  w = @();           c = @();           a = @('p.tool_x');  all = @();           want = 1 })) {
    $got = (Get-ToolCaseIssues $sa.w $sa.c $sa.a $sa.all).Count
    if ($got -ne $sa.want) { $errors.Add("TOOL-TESTFALL SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 36 ist defekt.") }
}

# ---------------------------------------------------------------
# (37) APP-BEFEHLE EXISTIEREN: jeder `lifeagents <verb> [<unterbefehl>]`, den die Start-App im Master-Container aufruft
#      (provisioning/desktop/**/*.rs, Form "lifeagents", "verb", "sub"), existiert im CLI-Dispatcher: das Verb als case-Arm
#      in provisioning/templates/lifeagents.tpl, der Unterbefehl als case-Arm in der lib, die dieser Arm sourct
#      (*_cli.sh, pkg_lifecycle.sh, update_runner.sh). Ein Aufruf ins Leere scheitert sonst erst auf dem Rechner des Nutzers
#      ("unbekannter Befehl"). Keine Ausnahmeliste. Selbst-Asserts.
# ---------------------------------------------------------------
function Get-CaseArmLabels([string]$Text) {
    # Labels der case-Arme "  name)" / "  a|b)" (eine Zeile, Einrueckung, kein Mustertext mit Leerzeichen/Klammer).
    $l = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($Text, '(?m)^[ \t]+([A-Za-z0-9_\-|]+(?:\*)?)\)')) {
        foreach ($p in ($m.Groups[1].Value -split '\|')) { if ($p) { $l.Add($p) } }
    }
    return , $l
}
function Get-AppCommandIssues([string]$RustText, [string]$Rel, [string]$Tpl, [hashtable]$LibText) {
    $iss = New-Object System.Collections.Generic.List[string]
    $arms = @{}   # verb -> Arm-Text (bis zum naechsten Arm auf Verb-Ebene)
    $cm = [regex]::Match($Tpl, '(?s)case "\$cmd" in\r?\n(.*?)\r?\nesac')
    if (-not $cm.Success) { $iss.Add("lifeagents.tpl: kein case `"`$cmd`"-Dispatcher gefunden -- Check 37 kann nicht pruefen."); return , $iss }
    $body = $cm.Groups[1].Value
    $starts = [regex]::Matches($body, '(?m)^  ([A-Za-z0-9_\-|]+)\)[ \t]*\r?$')
    for ($k = 0; $k -lt $starts.Count; $k++) {
        $end = if ($k + 1 -lt $starts.Count) { $starts[$k + 1].Index } else { $body.Length }
        $txt = $body.Substring($starts[$k].Index, $end - $starts[$k].Index)
        foreach ($v in ($starts[$k].Groups[1].Value -split '\|')) { $arms[$v] = $txt }
    }
    $seen = @{}
    foreach ($m in [regex]::Matches($RustText, '"lifeagents"\s*,\s*"([a-z][a-z0-9\-]*)"(?:\s*,\s*"([a-z][a-z0-9\-]*)")?')) {
        $verb = $m.Groups[1].Value; $sub = $m.Groups[2].Value
        $key = "$verb $sub"; if ($seen[$key]) { continue }; $seen[$key] = $true
        if (-not $arms.ContainsKey($verb)) { $iss.Add("$Rel ruft 'lifeagents $key' auf, aber lifeagents.tpl kennt das Verb '$verb' nicht -- Befehl bauen oder den Aufruf streichen."); continue }
        if (-not $sub -or $sub.StartsWith('-')) { continue }
        $libs = @([regex]::Matches($arms[$verb], '\b([a-z_]+_cli\.sh|pkg_lifecycle\.sh|update_runner\.sh)\b') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
        if ($libs.Count -eq 0) { continue }
        $found = $false
        foreach ($lb in $libs) { if ($LibText.ContainsKey($lb) -and ((Get-CaseArmLabels $LibText[$lb]) -contains $sub)) { $found = $true } }
        if (-not $found) { $iss.Add("$Rel ruft 'lifeagents $key' auf, aber der Dispatcher von '$verb' ($($libs -join ', ')) kennt den Unterbefehl '$sub' nicht -- Befehl bauen oder den Aufruf streichen.") }
    }
    return , $iss
}
$tplText = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning\templates\lifeagents.tpl'), $Utf8NoBom)
$libText = @{}
foreach ($lf in (Get-ChildItem (Join-Path $RepoRoot 'provisioning\lib\*.sh'))) { $libText[$lf.Name] = [System.IO.File]::ReadAllText($lf.FullName, $Utf8NoBom) }
foreach ($rf in (Get-ChildItem (Join-Path $RepoRoot 'provisioning\desktop') -Recurse -Filter *.rs | Where-Object { $_.FullName -notmatch '\\(target|node_modules)\\' })) {
    $rel = $rf.FullName.Substring($RepoRoot.Length + 1).Replace('\', '/')
    foreach ($i in (Get-AppCommandIssues ([System.IO.File]::ReadAllText($rf.FullName, $Utf8NoBom)) $rel $tplText $libText)) { $errors.Add("APP-BEFEHL: $i") }
}
$saTpl = "case `"`$cmd`" in`n  backup)`n    for f in common.sh backup_cli.sh; do :; done`n    backup_cli `"`$@`"`n    ;;`n  doctor)`n    exec bash x`n    ;;`n  *)`n    exit 1`n    ;;`nesac"
$saLib = @{ 'backup_cli.sh' = "  case `"`$verb`" in`n    list)    x ;;`n    key|k)   y ;;`n    help|--help) z ;;`n  esac" }
foreach ($sa in @(
    @{ n = 'bekannt';            r = '["lifeagents", "backup", "list", "--json"]'; want = 0 },
    @{ n = 'Alias-Arm';          r = '["lifeagents", "backup", "k"]';              want = 0 },
    @{ n = 'Verb fehlt';         r = '["lifeagents", "telegram", "release-webhook"]'; want = 1 },
    @{ n = 'Unterbefehl fehlt';  r = '["lifeagents", "backup", "nope"]';           want = 1 },
    @{ n = 'Verb ohne Lib';      r = '["lifeagents", "doctor", "x"]';              want = 0 },
    @{ n = 'kein lifeagents';    r = '["lifeagents-db", "telegram"]';              want = 0 })) {
    $got = (Get-AppCommandIssues $sa.r 'x.rs' $saTpl $saLib).Count
    if ($got -ne $sa.want) { $errors.Add("APP-BEFEHL SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 37 ist defekt.") }
}

# ---------------------------------------------------------------
# (38) WERKZEUG-EINGABEN STIMMEN: traegt die Description eines Agent-Werkzeugs (toolWorkflow-Knoten in
#      packages/*/workflows/*.json, alle Pakete) eine Zeile "Input: ..." / "Inputs: ...", nennt sie genau die $fromAI-Felder
#      des Werkzeugs. Sonst ruft das Modell mit Feldern, die es nicht gibt (tool_delete_holding nannte holding_id statt
#      depot_name + position), oder kennt ein Feld nicht, das der Knoten verlangt. Zeilenende = erster Punkt ausserhalb von
#      Klammern; Klammer-Text zaehlt nicht; "optional x" / "and y" sind Felder. Gebaut wird aus den Build-Defs, geprueft
#      wird das Gebaute. Selbst-Asserts.
# ---------------------------------------------------------------
function Get-InputLineFields([string]$Desc) {
    $m = [regex]::Match($Desc, '(?<![A-Za-z])Inputs?:\s*')
    if (-not $m.Success) { return $null }
    $s = $Desc.Substring($m.Index + $m.Length)
    $depth = 0; $seg = ''; $segs = New-Object System.Collections.Generic.List[string]; $done = $false
    for ($i = 0; $i -lt $s.Length -and -not $done; $i++) {
        $ch = $s[$i]
        if ($ch -eq '(') { $depth++; continue }
        if ($ch -eq ')') { if ($depth -gt 0) { $depth-- }; continue }
        if ($depth -gt 0) { continue }
        if ($ch -eq '.' -and ($i + 1 -ge $s.Length -or $s[$i + 1] -match '\s')) { $done = $true; continue }
        if ($ch -eq ',' -or $ch -eq ';') { $segs.Add($seg); $seg = ''; continue }
        $seg += $ch
    }
    $segs.Add($seg)
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($sg in $segs) {
        foreach ($part in ($sg -split '\s+and\s+')) {
            $t = ($part.Trim() -replace '^(?i)(and|optional)\s+', '')
            $mm = [regex]::Match($t, '^[a-z][a-z0-9_]*')
            if ($mm.Success) { $out.Add($mm.Value) }
        }
    }
    return , $out
}
function Get-ToolInputIssues([string]$Desc, [string[]]$AiFields, [string]$Name) {
    $iss = New-Object System.Collections.Generic.List[string]
    $listed = Get-InputLineFields $Desc
    if ($null -eq $listed) { return , $iss }
    $a = @($listed | Sort-Object -Unique); $b = @($AiFields | Sort-Object -Unique)
    $miss = @($a | Where-Object { $b -notcontains $_ }); $extra = @($b | Where-Object { $a -notcontains $_ })
    if ($miss.Count -or $extra.Count) {
        $iss.Add("$Name : die Input-Zeile der Description nennt [$($a -join ', ')], die `$fromAI-Felder sind [$($b -join ', ')]" +
            $(if ($miss.Count) { " -- nur in der Description: $($miss -join ', ')" } else { '' }) +
            $(if ($extra.Count) { " -- nur als `$fromAI: $($extra -join ', ')" } else { '' }) + '.')
    }
    return , $iss
}
foreach ($wf in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\workflows\*.json'))) {
    $wj = [System.IO.File]::ReadAllText($wf.FullName, $Utf8NoBom) | ConvertFrom-Json
    foreach ($nd in $wj.nodes) {
        if ($nd.type -ne '@n8n/n8n-nodes-langchain.toolWorkflow') { continue }
        $ai = @()
        foreach ($pp in $nd.parameters.workflowInputs.value.PSObject.Properties) {
            $am = [regex]::Match([string]$pp.Value, '\$fromAI\(''([a-z0-9_]+)''')
            if ($am.Success) { $ai += $am.Groups[1].Value }
        }
        foreach ($i in (Get-ToolInputIssues ([string]$nd.parameters.description) $ai "$($wf.Name) / $($nd.name)")) { $errors.Add("TOOL-EINGABEN: $i") }
    }
}
foreach ($sa in @(
    @{ n = 'gleich';             d = 'Do x. Input: depot_name, position.';                          f = @('depot_name', 'position'); want = 0 },
    @{ n = 'falsches Feld';      d = 'Do x. Input: holding_id.';                                    f = @('depot_name', 'position'); want = 1 },
    @{ n = 'Feld fehlt';         d = 'Do x. Inputs: account_name.';                                 f = @('account_name', 'notes'); want = 1 },
    @{ n = 'ohne Input-Zeile';   d = 'Do x. Identify it by name.';                                  f = @('a', 'b'); want = 0 },
    @{ n = 'Klammer-Text';       d = 'Inputs: amount (positive, e.g. 0.82. ok), optional purpose (free text).'; f = @('amount', 'purpose'); want = 0 },
    @{ n = 'and-Feld';           d = 'Inputs: a; optional b (empty = today) and notes (reason). Only for X.'; f = @('a', 'b', 'notes'); want = 0 })) {
    $got = (Get-ToolInputIssues $sa.d $sa.f 't').Count
    if ($got -ne $sa.want) { $errors.Add("TOOL-EINGABEN SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 38 ist defekt.") }
}

# ---------------------------------------------------------------
# (39) Telegram nur ueber die Helfer: in provisioning/lib/*.sh und provisioning/*.sh baut nur `tg_api_curl` (common.sh,
#      Token im Config-Kanal) und `_tg_post` (deploy_workflows.sh, ein Wiederholversuch) eine Bot-API-URL
#      (`.../bot<token>/<methode>` bzw. das Literal api.telegram.org ohne LIFEAGENTS_TELEGRAM_API). Jeder andere Aufruf
#      umgeht Grund-Protokoll (LIFEAGENTS_TELEGRAM_API fuer Tests) und Wiederholversuch. Bestehende Direktaufrufe stehen mit
#      Grund in scripts/build/telegram_direct_allowlist.json (Ratchet: Liste schrumpft nur, ein Eintrag ohne Treffer ist ein
#      Fehler). Kommentarzeilen zaehlen nicht. Selbst-Asserts.
# ---------------------------------------------------------------
function Get-TelegramDirectHits([string]$Text, [string]$Rel) {
    $hits = New-Object System.Collections.Generic.List[object]
    $fn = ''
    foreach ($ln in ($Text -split "`r?`n")) {
        $fm = [regex]::Match($ln, '^(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*\(\)\s*\{?')
        if ($fm.Success) { $fn = $fm.Groups[1].Value }
        if ($ln -match '^\s*#') { continue }
        if (($ln -match '/bot[\$%\{]') -or (($ln -match 'api\.telegram\.org') -and ($ln -notmatch 'LIFEAGENTS_TELEGRAM_API'))) {
            $hits.Add(@{ file = $Rel; fn = $fn })
        }
    }
    return , $hits
}
function Get-TelegramDirectIssues($Hits, [string[]]$Helpers, $Allow) {
    $iss = New-Object System.Collections.Generic.List[string]
    $used = @{}
    foreach ($h in $Hits) {
        if ($Helpers -contains $h.fn) { continue }
        $k = "$($h.file)::$($h.fn)"
        $hit = @($Allow | Where-Object { "$($_.file)::$($_.fn)" -eq $k })
        if ($hit.Count) { $used[$k] = $true }
        else { $iss.Add("$($h.file): Funktion '$($h.fn)' baut eine Bot-API-URL selbst -- ueber tg_api_curl (oder _tg_post) rufen, damit Grund-Protokoll und Wiederholversuch gelten (neue Eintraege in die Ausnahmeliste sind verboten).") }
    }
    foreach ($a in $Allow) { if (-not $used["$($a.file)::$($a.fn)"]) { $iss.Add("Ausnahmeliste: '$($a.file)::$($a.fn)' hat keinen Direktaufruf mehr -- Eintrag streichen (Ratchet).") } }
    return , $iss
}
$tgHelpers = @('tg_api_curl', '_tg_post')
$tgHits = New-Object System.Collections.Generic.List[object]
foreach ($sf in (@(Get-ChildItem (Join-Path $RepoRoot 'provisioning\lib\*.sh')) + @(Get-ChildItem (Join-Path $RepoRoot 'provisioning\*.sh')))) {
    $rel = $sf.FullName.Substring($RepoRoot.Length + 1).Replace('\', '/')
    $fileHits = Get-TelegramDirectHits ([System.IO.File]::ReadAllText($sf.FullName, $Utf8NoBom)) $rel
    foreach ($h in $fileHits) { $tgHits.Add($h) }
}
$tgAllow = @(([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'scripts\build\telegram_direct_allowlist.json'), $Utf8NoBom) | ConvertFrom-Json).allow)
foreach ($i in (Get-TelegramDirectIssues $tgHits $tgHelpers $tgAllow)) { $errors.Add("TELEGRAM-DIREKT: $i") }
$saH = @(@{ file = 'a.sh'; fn = 'tg_api_curl' }, @{ file = 'a.sh'; fn = 'my_fn' })
$saA = @([pscustomobject]@{ file = 'a.sh'; fn = 'my_fn'; reason = 'x' })
foreach ($sa in @(
    @{ n = 'nur Helfer';        h = @(@{ file = 'a.sh'; fn = 'tg_api_curl' }); a = @();    want = 0 },
    @{ n = 'Direktaufruf';      h = $saH;                                      a = @();    want = 1 },
    @{ n = 'Ausnahme gilt';     h = $saH;                                      a = $saA;   want = 0 },
    @{ n = 'Ausnahme stale';    h = @(@{ file = 'a.sh'; fn = 'tg_api_curl' }); a = $saA;   want = 1 })) {
    $got = (Get-TelegramDirectIssues $sa.h $tgHelpers $sa.a).Count
    if ($got -ne $sa.want) { $errors.Add("TELEGRAM-DIREKT SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 39 ist defekt.") }
}
$saL = "foo() {`n  curl `"`$u`"/bot`${t}/getMe`n}`n# /bot`${x} im Kommentar`nbar() { echo `"`${LIFEAGENTS_TELEGRAM_API:-https://api.telegram.org}`"; }`nbaz() { curl https://api.telegram.org/x; }"
$saN = Get-TelegramDirectHits $saL 'a.sh'
if ($saN.Count -ne 2 -or $saN[0].fn -ne 'foo' -or $saN[1].fn -ne 'baz') { $errors.Add("TELEGRAM-DIREKT SELBST-ASSERT 'Zeilen-Erkennung': erwartet foo+baz, gefunden $($saN.Count) -- Check 39 ist defekt.") }

# ---------------------------------------------------------------
# (40) Lese-Knoten ohne Zeile: ein Postgres-Knoten eines Werkzeug-Workflows, der per FROM/WHERE einen Datensatz sucht (keine
#      Aggregation der aeussersten Abfrage, die immer eine Zeile liefert), braucht alwaysOutputData (New-RequiredRowGate setzt
#      es). Ohne liefert n8n bei 0 Treffern kein Item, der Lauf endet still ("did not return a response") statt mit {ok:false}. Bestehende Knoten
#      stehen in scripts/build/read_gate_allowlist.json (Ratchet: Liste schrumpft nur, ein Eintrag ohne Treffer ist ein
#      Fehler). Selbst-Asserts, darunter der Rueckbau des echten cancel_case-Workflows.
# ---------------------------------------------------------------
$rgAggRx = '(?i)\b(count|jsonb_agg|json_agg|bool_or|bool_and|array_agg|string_agg|sum|max|min)\s*'
# Garantiert die aeusserste Abfrage eine Zeile? Unterabfragen zaehlen nicht (ihr Aggregat sagt nichts ueber die Zeilen
# aussen), gruppierte und Fenster-Aggregate liefern bei 0 Treffern nichts. Funktions-Klammern werden zu {}.
function Test-OuterAlwaysRow([string]$Q) {
    $s = [regex]::Replace($Q, "(?s)\{\{.*?\}\}|'(?:[^']|'')*'|--[^\n]*|/\*.*?\*/", ' ')
    $paren = [regex]'\(([^()]*)\)'
    while ($paren.IsMatch($s)) {
        $s = $paren.Replace($s, [System.Text.RegularExpressions.MatchEvaluator] { param($m)
            if ($m.Groups[1].Value -match '(?i)^\s*(SELECT|WITH)\b') { ' _sub_ ' } else { '{' + $m.Groups[1].Value + '}' } })
    }
    if ($s -match '(?i)\bGROUP\s+BY\b|\bHAVING\b|\bOVER\b') { return $false }
    if ($s -match ($rgAggRx + '\{')) { return $true }
    # FROM in EXTRACT/substring steht innerhalb {} und ist keine Zeilenquelle.
    while ($s -match '\{[^{}]*\}') { $s = $s -replace '\{[^{}]*\}', ' ' }
    return $s -notmatch '(?i)(?<!\bDISTINCT\s+)\bFROM\b|\bWHERE\b'
}
function Get-ReadGateFindings($Wf) {
    $res = New-Object System.Collections.Generic.List[object]
    if ([string]$Wf.name -notmatch '\.tool_') { return , $res }
    foreach ($n in $Wf.nodes) {
        if ($n.type -ne 'n8n-nodes-base.postgres') { continue }
        $q = [string]$n.parameters.query
        if ($q -notmatch '(?is)\bFROM\s+[a-z_]+\.[a-z_]+\s' -or $q -notmatch '(?i)\bWHERE\b') { continue }
        if ($q -match ($rgAggRx + '\(') -and (Test-OuterAlwaysRow $q)) { continue }
        if (-not $n.alwaysOutputData) { $res.Add(@{ workflow = [string]$Wf.name; node = [string]$n.name }) }
    }
    return , $res
}
function Get-ReadGateIssues($Findings, $Allow) {
    $iss = New-Object System.Collections.Generic.List[string]
    $used = @{}
    foreach ($h in $Findings) {
        $k = "$($h.workflow)::$($h.node)"
        if (@($Allow | Where-Object { "$($_.workflow)::$($_.node)" -eq $k }).Count) { $used[$k] = $true }
        else { $iss.Add("$($h.workflow): Lese-Knoten '$($h.node)' sucht per WHERE ohne alwaysOutputData -- 0 Treffer beenden den Lauf still; New-RequiredRowGate verwenden (neue Eintraege in die Ausnahmeliste sind verboten).") }
    }
    foreach ($a in $Allow) { if (-not $used["$($a.workflow)::$($a.node)"]) { $iss.Add("Ausnahmeliste: '$($a.workflow)::$($a.node)' hat keinen Treffer mehr -- Eintrag streichen (Ratchet).") } }
    return , $iss
}
$rgFindings = New-Object System.Collections.Generic.List[object]
$rgCancel = $null
foreach ($wfFile in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\workflows\*.json'))) {
    $wfObj = [System.IO.File]::ReadAllText($wfFile.FullName, $Utf8NoBom) | ConvertFrom-Json
    if ($wfObj.name -eq 'agent.estate.tool_cancel_case') { $rgCancel = $wfObj }
    $found = Get-ReadGateFindings $wfObj
    foreach ($h in $found) { $rgFindings.Add($h) }
}
$rgAllow = @(([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'scripts\build\read_gate_allowlist.json'), $Utf8NoBom) | ConvertFrom-Json).allow)
foreach ($i in (Get-ReadGateIssues $rgFindings $rgAllow)) { $errors.Add("LESE-KNOTEN: $i") }
function New-SaWf([string]$Q, $Aoo) {
    $nd = @{ type = 'n8n-nodes-base.postgres'; name = 'Read x'; parameters = @{ query = $Q } }
    if ($Aoo) { $nd['alwaysOutputData'] = $true }
    return [pscustomobject]@{ name = 'agent.x.tool_y'; nodes = @([pscustomobject]$nd) }
}
$saQ = '=SELECT a FROM s.t WHERE id = 1;'
$saAl = @([pscustomobject]@{ workflow = 'agent.x.tool_y'; node = 'Read x' })
foreach ($sa in @(
    @{ n = 'ohne Gate';        w = (New-SaWf $saQ $false);                                        a = @();    want = 1 },
    @{ n = 'mit Gate';         w = (New-SaWf $saQ $true);                                         a = @();    want = 0 },
    @{ n = 'Aggregation';      w = (New-SaWf '=SELECT count(*) FROM s.t WHERE id = 1;' $false);   a = @();    want = 0 },
    @{ n = 'Aggregat nur in Unterabfrage'; w = (New-SaWf '=SELECT t.a, (SELECT count(*) FROM s.u WHERE u.t_id = t.id) AS n FROM s.t t WHERE t.id = 1;' $false); a = @(); want = 1 },
    @{ n = 'Aggregat in Funktion'; w = (New-SaWf '=SELECT coalesce(sum(a), 0) FROM s.t WHERE id = 1;' $false); a = @(); want = 0 },
    @{ n = 'nur Unterabfragen';    w = (New-SaWf '=SELECT (SELECT count(*) FROM s.t WHERE id = 1) AS n, extract(epoch FROM now()) AS e;' $false); a = @(); want = 0 },
    @{ n = 'gruppiert';            w = (New-SaWf '=SELECT a, count(*) FROM s.t WHERE id = 1 GROUP BY a;' $false); a = @(); want = 1 },
    @{ n = 'Fensterfunktion';      w = (New-SaWf '=SELECT a, count(*) OVER () FROM s.t WHERE id = 1;' $false); a = @(); want = 1 },
    @{ n = 'ohne WHERE';       w = (New-SaWf '=SELECT a FROM s.t;' $false);                       a = @();    want = 0 },
    @{ n = 'Ausnahme gilt';    w = (New-SaWf $saQ $false);                                        a = $saAl;  want = 0 },
    @{ n = 'Ausnahme stale';   w = (New-SaWf $saQ $true);                                         a = $saAl;  want = 1 })) {
    $got = (Get-ReadGateIssues (Get-ReadGateFindings $sa.w) $sa.a).Count
    if ($got -ne $sa.want) { $errors.Add("LESE-KNOTEN SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 40 ist defekt.") }
}
if ($null -eq $rgCancel) { $errors.Add("LESE-KNOTEN SELBST-ASSERT 'Rueckbau': agent.estate.tool_cancel_case nicht gebaut gefunden -- Check 40 ist defekt.") }
else {
    $rgBase = (Get-ReadGateFindings $rgCancel).Count
    foreach ($rn in $rgCancel.nodes) { if ($rn.name -eq 'Read case') { $rn.alwaysOutputData = $false } }
    $rgBack = (Get-ReadGateFindings $rgCancel).Count
    if ($rgBase -ne 0 -or $rgBack -ne 1) { $errors.Add("LESE-KNOTEN SELBST-ASSERT 'Rueckbau': cancel_case gebaut=$rgBase (erwartet 0), ohne alwaysOutputData=$rgBack (erwartet 1) -- Check 40 ist defekt.") }
}

# ---------------------------------------------------------------
# (41) Pruef-fn ohne Registry: eine Paket-fn <pkg>.fn_validate_<x>(p_facts jsonb) prueft Fakten nur, wenn ein
#      manifest-context_validators-Eintrag desselben Pakets oder ein advisors.<d>.plan_validate_fn sie bindet; die Pruefstelle
#      agent.fn_validate_context_facts dispatcht allein ueber core.context_validators und core.advisors, sonst laeuft sie im
#      Betrieb nie und nur ihre Tests rufen sie. Ein Plan-Kontext traegt nur eine der beiden Bindungen (nur eine gaelte,
#      context_validators hat Vorrang und macht ihn zum Fakten-Kontext). Bestehende Luecken stehen in
#      scripts/build/validator_registry_allowlist.json (Ratchet: nur schrumpfend; Eintrag ohne Grund, fuer eine gebundene
#      oder fehlende fn ist ein Fehler). Core-Validatoren (agent.*) ruft der Trigger direkt und sind nicht Gegenstand.
# ---------------------------------------------------------------
function Get-ValidatorRegistryIssues($Defined, $Bound, $Allow) {
    $iss = New-Object System.Collections.Generic.List[string]
    foreach ($fn in $Defined) {
        if ($Bound -contains $fn) { continue }
        if (@($Allow | Where-Object { $_.fn -eq $fn }).Count) { continue }
        $iss.Add("$fn ist definiert, aber weder ein manifest-context_validators-Eintrag noch ein advisors.<d>.plan_validate_fn bindet sie -- die Pruefung laeuft im Betrieb nie (Eintrag im Manifest des Pakets oder fn loeschen; neue Ausnahmen sind verboten).")
    }
    foreach ($a in $Allow) {
        if ([string]::IsNullOrWhiteSpace([string]$a.reason)) { $iss.Add("Ausnahmeliste: '$($a.fn)' ohne reason.") }
        if ($Bound -contains $a.fn) { $iss.Add("Ausnahmeliste: '$($a.fn)' ist inzwischen gebunden -- Eintrag streichen (Ratchet).") }
        elseif ($Defined -notcontains $a.fn) { $iss.Add("Ausnahmeliste: '$($a.fn)' ist nicht mehr definiert -- Eintrag streichen (Ratchet).") }
    }
    return , $iss
}
function Test-DoublePlanCheck($ContextValidatorKeys, $PlanContext) { return (@($ContextValidatorKeys) -contains $PlanContext) }
foreach ($sa in @(
    @{ n = 'nur Berater-Eintrag';    k = @('finance_profile');                 c = 'financial_planning'; want = $false },
    @{ n = 'beide Wege';             k = @('finance_profile', 'financial_planning'); c = 'financial_planning'; want = $true },
    @{ n = 'keine Validatoren';      k = @();                                  c = 'financial_planning'; want = $false })) {
    if ((Test-DoublePlanCheck $sa.k $sa.c) -ne $sa.want) { $errors.Add("Pruef-fn Selbst-Assert '$($sa.n)': erwartet $($sa.want) -- Check 41 (zwei Pruefungen je Kontext) ist defekt.") }
}
$vrDefined = New-Object System.Collections.Generic.List[string]
$vrBound   = New-Object System.Collections.Generic.List[string]
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $pkg = $pdir.Name
    $dbDir = Join-Path $pdir.FullName 'db'
    if (Test-Path $dbDir) {
        foreach ($f in (Get-ChildItem $dbDir -Recurse -Filter '*.sql')) {
            $txt = [System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom)
            foreach ($m in [regex]::Matches($txt, "(?i)CREATE\s+(?:OR\s+REPLACE\s+)?FUNCTION\s+($pkg\.fn_validate_[a-z0-9_]+)\s*\(\s*p_facts\s+jsonb\s*\)")) {
                $n = $m.Groups[1].Value.ToLower()
                if (-not $vrDefined.Contains($n)) { $vrDefined.Add($n) }
            }
        }
    }
    $mf = Read-Manifest $pkg
    if ($null -ne $mf -and $mf.PSObject.Properties.Name -contains 'context_validators' -and $null -ne $mf.context_validators) {
        foreach ($p in $mf.context_validators.PSObject.Properties) { if ($p.Name -ne '_comment') { $vrBound.Add(([string]$p.Value).ToLower()) } }
    }
    if ($null -ne $mf -and $mf.PSObject.Properties.Name -contains 'advisors' -and $null -ne $mf.advisors) {
        $cvKeys = @()
        if ($mf.PSObject.Properties.Name -contains 'context_validators' -and $null -ne $mf.context_validators) {
            $cvKeys = @($mf.context_validators.PSObject.Properties | Where-Object { $_.Name -ne '_comment' } | ForEach-Object { $_.Name })
        }
        foreach ($p in $mf.advisors.PSObject.Properties) {
            if ($p.Name -eq '_comment' -or $p.Value.PSObject.Properties.Name -notcontains 'plan_validate_fn') { continue }
            $vrBound.Add(([string]$p.Value.plan_validate_fn).ToLower())
            if (Test-DoublePlanCheck $cvKeys ([string]$p.Value.plan_context)) {
                $errors.Add("Pruef-fn ohne Registry: packages/$pkg/manifest.json fuehrt '$($p.Value.plan_context)' zugleich in context_validators und als advisors.$($p.Name).plan_validate_fn -- zwei Pruefungen, nur eine gilt (context_validators hat Vorrang und macht den Plan zum Fakten-Kontext).")
            }
        }
    }
}
$vrAllow = @(([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'scripts\build\validator_registry_allowlist.json'), $Utf8NoBom) | ConvertFrom-Json).allow)
foreach ($i in (Get-ValidatorRegistryIssues $vrDefined $vrBound $vrAllow)) { $errors.Add("Pruef-fn ohne Registry: $i") }
$vrA = @([pscustomobject]@{ fn = 'x.fn_validate_a'; reason = 'offen' })
foreach ($sa in @(
    @{ n = 'gebunden';          d = @('x.fn_validate_a'); b = @('x.fn_validate_a'); a = @();   want = 0 },
    @{ n = 'ungebunden';        d = @('x.fn_validate_a'); b = @();                  a = @();   want = 1 },
    @{ n = 'Ausnahme gilt';     d = @('x.fn_validate_a'); b = @();                  a = $vrA;  want = 0 },
    @{ n = 'Ausnahme gebunden'; d = @('x.fn_validate_a'); b = @('x.fn_validate_a'); a = $vrA;  want = 1 },
    @{ n = 'Ausnahme verwaist'; d = @();                  b = @();                  a = $vrA;  want = 1 },
    @{ n = 'Ausnahme ohne Grund'; d = @('x.fn_validate_a'); b = @();                a = @([pscustomobject]@{ fn = 'x.fn_validate_a'; reason = '' }); want = 1 })) {
    $got = (Get-ValidatorRegistryIssues $sa.d $sa.b $sa.a).Count
    if ($got -ne $sa.want) { $errors.Add("Pruef-fn Selbst-Assert '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 41 ist defekt.") }
}
if ($vrDefined -notcontains 'finance.fn_validate_finance_profile' -or $vrBound -notcontains 'finance.fn_validate_finance_profile') {
    $errors.Add("Pruef-fn Selbst-Assert 'Bestand': finance.fn_validate_finance_profile nicht als definiert und gebunden erkannt -- Check 41 liest Dateien oder Manifeste falsch.")
}

# (42) TEST-ZUGAENGE IN CI: Die Secrets im Environment install-test (Test-Bot, Tailscale-OAuth, Anthropic) liest ein Job nur,
#      der das Environment nennt; dessen Branch-Regel (nur main) schuetzt aber nicht vor Ausloesern, die auf main mit fremdem
#      Inhalt laufen (pull_request_target, workflow_run, issue_comment). Darum Positivliste statt Sperrliste. Zeilenbasiert
#      (kein YAML-Parser in PowerShell): erwartet Block-Stil mit Leerzeichen-Einrueckung, wie alle Workflows im Repo.
#      Regeln und Begruendung: docs/reference/scripts.md *Test-Zugänge*.
function Get-CiSecretIssues([string[]]$L) {
    $iss = New-Object System.Collections.Generic.List[string]
    $txt = $L -join "`n"
    # Jede Erwaehnung (auch in Anfuehrungszeichen) zaehlt: GitHub loest environment: "install-test" genauso auf.
    if ($txt -notmatch 'secrets\.TEST_|install-test') { return @() }
    $ind = { param($s) $s.Length - $s.TrimStart(' ').Length }
    $skip = { param($s) (-not $s.Trim()) -or $s -match '^\s*#' }
    # Ausloeser: Schluessel eine Ebene unter `on:` (Einrueckung des ersten Schluessels; oder `on: x` / `on: [a, b]`).
    for ($i = 0; $i -lt $L.Count; $i++) {
        if ($L[$i] -match '^(on|"on"|''on''):\s*(.*)$') {
            $rest = $Matches[2].Trim(); $trig = @(); $lvl = -1
            if ($rest) { $trig = @($rest.Trim('[', ']') -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
            else {
                for ($j = $i + 1; $j -lt $L.Count; $j++) {
                    if (& $skip $L[$j]) { continue }
                    if ($L[$j] -match '^\S') { break }
                    if ($lvl -lt 0) { $lvl = & $ind $L[$j] }
                    if ((& $ind $L[$j]) -eq $lvl -and $L[$j] -match '^\s*([A-Za-z_]+):') { $trig += $Matches[1] }
                }
            }
            foreach ($t in $trig) { if ($t -notin @('schedule', 'workflow_dispatch')) { $iss.Add("Ausloeser '$t' (erlaubt nur schedule, workflow_dispatch)") } }
        }
    }
    if ($txt -match 'toJSON\(\s*secrets\s*\)|secrets\s*\[|secrets:\s*inherit') { $iss.Add('Sammel-Zugriff auf Secrets (toJSON(secrets), secrets[...] oder secrets: inherit)') }
    if ($txt -match 'upload-artifact') { $iss.Add('upload-artifact (Artefakte werden nicht geschwaerzt)') }
    for ($i = 0; $i -lt $L.Count; $i++) {
        $s = $L[$i]
        if ($s -match '\$\{\{\s*(inputs|github\.event)\.' -and $s -notmatch '^\s*(-\s*)?if:') { $iss.Add("Zeile $($i + 1): `${{ inputs.* }}/`${{ github.event.* }} ausserhalb von if:") }
        if ($s -match '^\s*(-\s*)?uses:\s*([^\s#]+)') {
            $u = $Matches[2]
            if ($u -notmatch '^\./' -and $u -notmatch '@[0-9a-f]{40}$') { $iss.Add("Zeile $($i + 1): Action '$u' nicht per SHA gepinnt") }
        }
        if ($s -match 'secrets\.') {
            if ($s -notmatch '^\s*[A-Z_][A-Z0-9_]*:\s*\$\{\{\s*secrets\.[A-Z0-9_]+\s*\}\}\s*$') { $iss.Add("Zeile $($i + 1): Secret nicht als eigene env:-Zeile NAME: `${{ secrets.NAME }}"); continue }
            # Eltern-Schluessel muss env: sein, und env: muss zu einem Listeneintrag (Schritt) gehoeren.
            $me = & $ind $s; $envAt = -1
            for ($j = $i - 1; $j -ge 0; $j--) { if ($L[$j].Trim() -and (& $ind $L[$j]) -lt $me) { $envAt = $j; break } }
            $okStep = $false
            if ($envAt -ge 0 -and $L[$envAt] -match '^\s*-\s+env:\s*$') { $okStep = $true }
            elseif ($envAt -ge 0 -and $L[$envAt] -match '^\s*env:\s*$') {
                $ei = & $ind $L[$envAt]
                for ($j = $envAt - 1; $j -ge 0; $j--) { if ($L[$j].Trim() -and (& $ind $L[$j]) -lt $ei) { $okStep = ($L[$j] -match '^\s*-\s'); break } }
            }
            if (-not $okStep) { $iss.Add("Zeile $($i + 1): Secret nicht im env: eines Schritts (Job-/Workflow-Ebene sieht jede Action)") }
        }
    }
    # Je Job: Secrets nur mit environment install-test; permissions contents: read; checkout ohne gespeicherte Zugangsdaten.
    $jobsAt = [array]::IndexOf($L, ($L | Where-Object { $_ -match '^jobs:\s*$' } | Select-Object -First 1))
    if ($jobsAt -ge 0) {
        $lvl = -1; $last = $L.Count
        $starts = @(for ($i = $jobsAt + 1; $i -lt $L.Count; $i++) {
            if (& $skip $L[$i]) { continue }
            if ($L[$i] -match '^\S') { $last = $i; break }
            if ($lvl -lt 0) { $lvl = & $ind $L[$i] }
            if ((& $ind $L[$i]) -eq $lvl -and $L[$i] -match '^\s*[A-Za-z0-9_-]+:\s*$') { $i }
        })
        $q = '["'']?'
        for ($k = 0; $k -lt $starts.Count; $k++) {
            $end = if ($k + 1 -lt $starts.Count) { $starts[$k + 1] } else { $last }
            $job = ($L[$starts[$k]..($end - 1)] -join "`n"); $jn = $L[$starts[$k]].Trim().TrimEnd(':')
            if ($job -notmatch 'secrets\.|environment:') { continue }
            if ($job -notmatch "environment:\s*${q}install-test${q}\s*(\n|$)" -and $job -notmatch "environment:\s*\n\s+name:\s*${q}install-test${q}") { $iss.Add("Job '$jn': liest Secrets ohne environment: install-test") }
            $perm = ($txt -match '(?m)^permissions:\s*\n\s+contents:\s*read') -or ($job -match 'permissions:\s*\n\s+contents:\s*read')
            # Schreibrechte irgendwo in der Datei (Workflow- oder Job-Ebene) gaelten auch fuer diesen Job.
            if (-not $perm -or $txt -match 'write-all|:\s*write\s*(\n|$)') { $iss.Add("Job '$jn': permissions nicht auf contents: read begrenzt") }
            $co = ([regex]::Matches($job, 'uses:\s*actions/checkout@')).Count
            if ($co -gt ([regex]::Matches($job, 'persist-credentials:\s*false')).Count) { $iss.Add("Job '$jn': actions/checkout ohne persist-credentials: false") }
        }
    }
    return @($iss)
}
foreach ($wf in (Get-ChildItem (Join-Path $RepoRoot '.github\workflows') -File | Where-Object { $_.Extension -in '.yml', '.yaml' })) {
    foreach ($i in (Get-CiSecretIssues ([System.IO.File]::ReadAllLines($wf.FullName, $Utf8NoBom)))) { $errors.Add("CI-Test-Zugaenge: .github/workflows/$($wf.Name): $i") }
}
$sha = '0123456789abcdef0123456789abcdef01234567'
$ciValid = @('name: t', 'on:', '  schedule:', "    - cron: '0 3 * * 1'", '  workflow_dispatch:', 'permissions:', '  contents: read', 'jobs:', '  install:',
    '    runs-on: ubuntu-24.04', '    environment: install-test', '    steps:', "      - uses: actions/checkout@$sha", '        with:', '          persist-credentials: false',
    '      - name: answers', '        env:', '          TEST_TELEGRAM_BOT_TOKEN: ${{ secrets.TEST_TELEGRAM_BOT_TOKEN }}', '        run: bash scripts/ci/install_test_answers.sh x')
function Set-CiLine([string[]]$a, [int]$i, [string]$v) { $b = @($a); $b[$i] = $v; return $b }
foreach ($sc in @(
    @{ n = 'gruen';              l = $ciValid; want = 0 },
    @{ n = 'ohne Secrets egal';  l = @('on:', '  pull_request:', 'jobs:', '  a:', '    steps:', '      - run: echo'); want = 0 },
    @{ n = 'pull_request_target'; l = (Set-CiLine $ciValid 4 '  pull_request_target:'); want = 1 },
    @{ n = 'push inline';        l = (Set-CiLine $ciValid 1 'on: [push, workflow_dispatch]'); want = 1 },
    @{ n = 'kein environment';   l = (Set-CiLine $ciValid 10 '    timeout-minutes: 30'); want = 1 },
    @{ n = 'Secret im run';      l = (Set-CiLine $ciValid 18 '        run: echo ${{ secrets.TEST_TELEGRAM_BOT_TOKEN }}'); want = 1 },
    @{ n = 'Job-env';            l = @($ciValid[0..9]) + @('    env:', '      TEST_X: ${{ secrets.TEST_X }}') + @($ciValid[10..12]) + @($ciValid[13..14]); want = 1 },
    @{ n = 'toJSON';             l = $ciValid + @('      - run: echo "${{ toJSON(secrets) }}" > /dev/null'); want = 1 },
    @{ n = 'inputs im run';      l = $ciValid + @('      - run: echo ${{ inputs.ref }}'); want = 1 },
    @{ n = 'ungepinnt';          l = (Set-CiLine $ciValid 12 '      - uses: actions/checkout@v4'); want = 1 },
    @{ n = 'Artefakt';           l = $ciValid + @("      - uses: actions/upload-artifact@$sha"); want = 1 },
    @{ n = 'Zugangsdaten bleiben'; l = (Set-CiLine $ciValid 14 '          fetch-depth: 1'); want = 1 },
    @{ n = 'permissions fehlt';  l = @($ciValid[0..4]) + @($ciValid[7..18]); want = 1 },
    @{ n = 'Schreibrecht oben';  l = @($ciValid[0..6]) + @('  packages: write') + @($ciValid[7..18]); want = 1 },
    @{ n = 'environment quotiert + pull_request_target'; l = (Set-CiLine (Set-CiLine $ciValid 10 '    environment: "install-test"') 4 '  pull_request_target:'); want = 1 },
    @{ n = '4 Leerzeichen unter on'; l = @('on:', '    pull_request_target:') + @($ciValid[5..18]); want = 1 },
    @{ n = 'Kommentar zwischen Jobs'; l = $ciValid + @('# --- zweiter Job ---', '  b:', '    runs-on: ubuntu-24.04', '    steps:', '      - name: x', '        env:',
        '          TEST_X: ${{ secrets.TEST_X }}', '        run: true'); want = 1 })) {
    $got = @(Get-CiSecretIssues $sc.l).Count
    if ($got -ne $sc.want) { $errors.Add("CI-Test-Zugaenge Selbst-Assert '$($sc.n)': erwartet $($sc.want), gefunden $got ($((Get-CiSecretIssues $sc.l) -join ' | ')) -- Check 42 ist defekt.") }
}

# ---------------------------------------------------------------
# Report
# ---------------------------------------------------------------
Write-Host ""
Write-Host "Contract-Lint (fn-SQL <-> Tool-Payload <-> Agent-Inputs, statisch)"
Write-Host ("-" * 60)
foreach ($e in ($errors | Sort-Object -Unique)) { Write-Host "  [FAIL] $e" -ForegroundColor Red }
if ($Verbose -or $errors.Count -eq 0) {
    foreach ($w in ($warns | Sort-Object -Unique)) { Write-Host "  [WARN] $w" -ForegroundColor Yellow }
} elseif ($warns.Count -gt 0) {
    Write-Host "  ($($warns.Count) Warnung(en) unterdrueckt -- mit -Verbose anzeigen)" -ForegroundColor DarkGray
}
Write-Host ("-" * 60)
$color = if ($errors.Count -eq 0) { 'Green' } else { 'Red' }
Write-Host "$($errors.Count) Contract-Lint-Error(s), $($warns.Count) Warnung(en)." -ForegroundColor $color
Write-Host ""
exit $errors.Count
