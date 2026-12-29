#Requires -Version 7.6
# Dirty-Surface-Analyse -- weiche Empfehlung, blockt nie.
# Laeuft als pre-push-Hook (.pre-commit-config.yaml, id llm-suite-advice). Nennt die LLM-kostenden
# Suiten, die laut Blast-Radius-Matrix fuer den zu pushenden Diff
# laufen sollten, plus semantische Doku-Touchpoints. Exit immer 0 (rein informativ).
# Aufruf: .\scripts\llm_suite_advice.ps1 (ohne Parameter); braucht ein git-Repo, kein Docker, keine .env.

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel

Write-Host "Dirty-Surface-Analyse (LLM-Suiten-Empfehlung; NICHT erzwungen) ..." -ForegroundColor Cyan

# Bereich: gegen Upstream, sonst origin/main, sonst HEAD~1.
$range = $null
try { $up = (git -C $RepoRoot rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>$null); if ($LASTEXITCODE -eq 0 -and $up) { $range = "$up..HEAD" } } catch { }
if (-not $range) { try { git -C $RepoRoot rev-parse --verify origin/main 2>$null | Out-Null; if ($LASTEXITCODE -eq 0) { $range = 'origin/main..HEAD' } } catch { } }
if (-not $range) { $range = 'HEAD~1..HEAD' }

$changed = @()
try { $changed = git -C $RepoRoot diff --name-only $range 2>$null } catch { }
if (-not $changed) { $changed = @() }

$recs = @()
$docTouchpoints = @()
# Agenten je Paket aus den Manifesten (geteilte lib wie build.ps1). Der Orchestrator hat seine eigene
# Suite (conversation_test, unten) und zaehlt hier nicht.
. (Join-Path $PSScriptRoot 'build\lib\agent_routing.ps1')
# Umgezogene Pakete (Manifest runtime kern): Ihre Agenten gibt es in n8n nicht mehr, die bezahlten n8n-Suiten finden dort nichts.
$agentsByPkg = @{}
$kernPkgs = @(); $kernRecs = @()
foreach ($m in (Get-PackageManifest $RepoRoot)) {
    if ($m.Json.runtime -ceq 'kern') { $kernPkgs += [string]$m.Json.name }
    $names = @(@($m.Json.provides.agents) | Where-Object { $_ -and $_ -isnot [string] -and $_.name -and $_.name -ne 'orchestrator' } |
        ForEach-Object { "agent.$($_.name)" })
    if ($names.Count -gt 0) { $agentsByPkg[[string]$m.Json.name] = $names }
}
$toolPkgs = @($changed | ForEach-Object {
    if ($_ -match '^packages/([^/]+)/build/workflows/(tools/|agent\.(?!orchestrator))') { $Matches[1] }
    elseif ($_ -match '^packages/([^/]+)/kern/(tools|agents)/' -and $Matches[1] -cin $kernPkgs) { $Matches[1] }
} | Select-Object -Unique)
foreach ($p in $toolPkgs) {
    if (-not $agentsByPkg.ContainsKey($p)) { continue }   # Paket ohne Agenten: kein Agent-Routing zu pruefen
    if ($p -cin $kernPkgs) {
        $kernRecs += "provisioning/kern/test.ps1 -Only $p,cases,e2e_runner: Werkzeuge/Agenten von '$p' geaendert (Attrappe; ob das echte Modell sie waehlt, prueft keine Suite)."
    } else {
        $recs += "n8n_test.ps1 (+ judge_eval.ps1) je Agent von '$p' ($($agentsByPkg[$p] -join ', '); -TargetWorkflow/-WebhookPath/-CasesFile): Tool-Descriptions/Bindings geaendert -> Routing-/Verhaltens-Regress moeglich."
        $recs += "e2e_test.ps1: Tool-Payload-Pfad in '$p' geaendert -> Schema-Fidelity gegen die DB pruefen."
    }
    $docTouchpoints += "Tool in '$p' beruehrt -> provides.tools im Manifest, Golden-Case (tests/agent/$p/*_cases.json), 'Not yet available'-Liste im Prompt pruefen."
}
if ($changed | Where-Object { $_ -match '^packages/[^/]+/manifest\.json$' -or $_ -match '^packages/core/seed/ai_models\.json$' }) {
    $recs += "n8n_test.ps1 + conversation_test.ps1 -Real -Id oc..: Manifest-/Modell-/Config-Wechsel -> Routing kann still kippen (Config lebt in den Manifesten)."
}
if ($changed | Where-Object { $_ -match 'orchestrator' }) {
    $recs += "conversation_test.ps1 -Real -Id oc..: Orchestrator-Workflow geaendert -> Routing-Entscheidung pruefen."
}
# Case-Dateien -> die Suite, die sie faehrt (Zuordnung nach Dateiname; Aufrufe mit Parametern: docs/reference/scripts.md *Aufrufe je Fall-Datei*).
# Eine Teil-Datei x_cases_<teil>.json zaehlt zur Suite ihrer Haupt-Datei; die Treiber laden die Teile ueber die Haupt-Datei mit.
. (Join-Path $PSScriptRoot 'build\lib\agent_cases.ps1')
foreach ($cf in @($changed | Where-Object { $_ -match '^tests/agent/[^/]+/[^/]+_cases(_[^/]+)?\.json$' -and (Test-Path -LiteralPath (Join-Path $RepoRoot $_)) })) {   # geloeschte Dateien faehrt keine Suite
    $main = Get-SuiteMainName (Split-Path $cf -Leaf)
    $mainRel = "$(($cf -split '/')[0..2] -join '/')/$main"
    if ($main -ceq 'cron_text_cases.json') { $kernRecs += "provisioning/kern/test.ps1 -Only crons: Faelle geaendert ($cf)."; continue }
    if ($main -ceq 'orch_cases.json') {   # Im freien Lauf gibt das Drehbuch das Ziel vor; ob das echte Modell es waehlt, zeigt nur der bezahlte.
        $kernRecs += "provisioning/kern/test.ps1 -Only ingress_cases: Faelle geaendert ($cf)."
        $recs += "conversation_test.ps1 -Real -Id oc..: Routing-Cases geaendert ($cf) -> neuen/geaenderten Golden gegenpruefen."
        continue
    }
    if (($cf -split '/')[2] -cin $kernPkgs) {
        $kernRecs += "provisioning/kern/test.ps1 -Only $(if ($main -cmatch 'e2e_cases') { 'e2e_runner' } else { 'cases' }): Faelle geaendert ($cf)."
        continue
    }
    switch -Regex ($main) {
        'e2e_cases\.json$'                   { $recs += "e2e_test.ps1 -CasesFile $mainRel : E2E-Cases geaendert ($cf) -> Schreibpfad gegenpruefen." }
        '^(security|real_ingress)_cases\.json$' { $kernRecs += "provisioning/kern/test.ps1 -Only cases: Faelle geaendert ($cf)." }
        '^multiturn_cases\.json$'            { }   # Treiber ausser Betrieb, Nachfolger stehen in conversation_cases_import.json
        '^conversation_cases\.json$'         { $recs += "conversation_test.ps1 -Real: Durchspiel-Faelle geaendert ($cf); gratis vorher ohne -Real." }
        default                              { $recs += "n8n_test.ps1 -CasesFile $mainRel (+ judge_eval.ps1): Agent-Cases geaendert ($cf) -> neuen/geaenderten Golden gegenpruefen." }
    }
}
if ($changed | Where-Object { $_ -match '^packages/[^/]+/db/.*\.sql$' }) {
    $docTouchpoints += "Paket-SQL beruehrt -> packages/<pkg>/CLAUDE.md-Sync pruefen (Tabellen/Views/Invarianten); neue fn_* -> test_fn_*.sql Pflicht."
}
if ($changed | Where-Object { $_ -match '^scripts/build/' -or $_ -match '^packages/[^/]+/build/' }) {
    $docTouchpoints += "Build-Generator/Engine beruehrt -> Sticky-Notes des Workflows gegen den neuen Graphen gegenlesen (vor dem Substrat-Deploy via bootstrap_test_stack.ps1 -Reset)."
}
# Site-Touchpoint: nutzer-sichtbare Oberflaechen -> Showcase-Site mitziehen.
# Die Befehls-Tabelle prueft doc_lint Check 10; Prosa/Beispiele bleiben semantisch -> Erinnerung.
if ($toolPkgs.Count -or ($changed | Where-Object { $_ -match '^packages/[^/]+/(manifest\.json$|contexts/|onboarding/|build/workflows/(tools/|agent\.))' })) {
    $docTouchpoints += "Nutzer-sichtbare Oberflaeche beruehrt -> Showcase-Site pruefen: passende Docs-Seite (docs/site/content/docs/), beispiele.md, ggf. Landing-Sektion (docs/site/layouts/index.html); danach scripts/build_site.ps1 + Output committen."
}

if ($recs.Count -gt 0) {
    Write-Host "  EMPFEHLUNG (LLM-kostend, NICHT erzwungen) fuer Bereich $range :" -ForegroundColor Yellow
    foreach ($r in ($recs | Select-Object -Unique)) { Write-Host "    - $r" -ForegroundColor Yellow }
} else {
    Write-Host "  Keine LLM-relevante Oberflaeche im Diff ($range) beruehrt." -ForegroundColor Green
}
if ($kernRecs.Count -gt 0) {
    Write-Host "  KOSTENLOS (Dienst kern, laeuft auch auf GitHub):" -ForegroundColor Cyan
    foreach ($r in ($kernRecs | Select-Object -Unique)) { Write-Host "    - $r" -ForegroundColor Cyan }
}
if ($docTouchpoints.Count -gt 0) {
    Write-Host "  DOKU-TOUCHPOINTS (semantisch, kein Lint prueft das -- kurz checken):" -ForegroundColor DarkYellow
    foreach ($d in ($docTouchpoints | Select-Object -Unique)) { Write-Host "    - $d" -ForegroundColor DarkYellow }
}

# Zwei zusaetzliche, rein informative Signale (Exit bleibt 0):
#   (B) Neue Pattern-Paritaets-Oberflaeche (package-contract Abschnitt 8) -> Paritaets-Checkliste im Review-Pass faellig.
#   (A) Neues Paket / neuer Route-Agent gelandet -> Owner-Doku (README + Showcase-Site) geschuldet.
# Beide werten nur git-ADDED Pfade (--diff-filter=A) bzw. neu hinzugefuegte provides.agents-Zeilen aus
# (selten, hoch-signalhaft); ein blosser Config-/Bestands-Edit triggert sie nicht.
$added = @()
try { $added = git -C $RepoRoot diff --diff-filter=A --name-only $range 2>$null } catch { }
if (-not $added) { $added = @() }

# (B) Paritaets-Trigger: neu gelandete Pattern-Paritaets-Oberflaechen (package-contract Abschnitt 8) -> die
#     Paritaets-Checkliste gegen das Referenz-Analog fahren (Skill /build; Core-Single-Paket-Naht
#     suchen). Rein hinweisend.
#     Oberflaechen = neues Write-Tool, neuer agent.*/cron.*-Build-Def, neues Paket (manifest.json) oder
#     eine neue Abschnitt-8-foermige Registry-/Window-/Enumerator-fn (R__fn_*).
$genSurfaces = @()
$genSurfaces += @($added | Where-Object { $_ -match '^packages/[^/]+/build/workflows/tools/[^/]+\.ps1$' })
$genSurfaces += @($added | Where-Object { $_ -match '^packages/[^/]+/build/workflows/agent\.[^/]+\.ps1$' })
$genSurfaces += @($added | Where-Object { $_ -match '^packages/[^/]+/build/workflows/cron\.[^/]+\.ps1$' })
$genSurfaces += @($added | Where-Object { $_ -match '^packages/([^/]+)/kern/(tools|agents|crons)/[^/]+\.ts$' -and $Matches[1] -cin $kernPkgs })
$genSurfaces += @($added | Where-Object { $_ -match '^packages/[^/]+/manifest\.json$' })
$genSurfaces += @($added | Where-Object { $_ -match '/R__fn_.*(registr|window|scope|handler|catalog|dispatch|enumerat|search_path|context_persons).*\.sql$' })
$genSurfaces = @($genSurfaces | Select-Object -Unique)
if ($genSurfaces.Count -gt 0) {
    Write-Host "  Paritaets-Check faellig fuer: $($genSurfaces -join ', ')" -ForegroundColor DarkCyan
    Write-Host "    -> neue Pattern-Paritaets-Oberflaeche gelandet; Paritaets-Checkliste (package-contract Abschnitt 8) gegen das Referenz-Analog pruefen (Core-Single-Paket-Naht?)." -ForegroundColor DarkCyan
}

# (A) Neues Paket/neuer Agent gelandet -> Owner-Doku-Schuld. Laut (rot), weil ein neues Paket / ein neuer
#     Route-Agent nach aussen sichtbar ist und kein Lint die Prosa-Seiten (README/Site) prueft.
#     Landing = neue packages/<pkg>/manifest.json oder eine neu hinzugefuegte provides.agents-Objektzeile
#     (eine +Zeile mit "name" und "router_description" -> reine Config-Edits matchen nicht). Feuert nur,
#     wenn der Diff weder ^README\.md$ noch ^docs/site/ beruehrt (sonst ist die Schuld schon adressiert).
$addedManifests = @($added | Where-Object { $_ -match '^packages/[^/]+/manifest\.json$' })
$addedAgentLines = @()
try {
    $addedAgentLines = @(git -C $RepoRoot diff $range -- 'packages/*/manifest.json' 2>$null |
        Where-Object { $_ -match '^\+' -and $_ -notmatch '^\+\+\+' -and $_ -match '"name"\s*:' -and $_ -match '"router_description"\s*:' })
} catch { }
$landing = ($addedManifests.Count -gt 0) -or ($addedAgentLines.Count -gt 0)
$docsOwedTouched = @($changed | Where-Object { $_ -match '^README\.md$' -or $_ -match '^docs/site/' }).Count -gt 0
if ($landing -and -not $docsOwedTouched) {
    Write-Host ""
    Write-Host "  ####################################################################" -ForegroundColor Red
    Write-Host "  ##  NEUES PAKET / NEUER AGENT GELANDET -- OWNER-DOKU FEHLT         ##" -ForegroundColor Red
    Write-Host "  ####################################################################" -ForegroundColor Red
    if ($addedManifests.Count -gt 0) {
        Write-Host "    Neue manifest.json: $($addedManifests -join ', ')" -ForegroundColor Red
    }
    if ($addedAgentLines.Count -gt 0) {
        Write-Host "    Neue provides.agents-Zeile(n) im Diff (neuer Route-Agent)." -ForegroundColor Red
    }
    Write-Host "    Der Diff beruehrt WEDER README.md NOCH docs/site/ -> GESCHULDET:" -ForegroundColor Red
    Write-Host "      - README.md   (Agenten-/Paket-Uebersicht aktualisieren)" -ForegroundColor Red
    Write-Host "      - docs/site/  (Showcase-Site: Docs-Seite + ggf. Landing; danach scripts/build_site.ps1 + Output committen)" -ForegroundColor Red
    Write-Host "  ####################################################################" -ForegroundColor Red
}

exit 0
