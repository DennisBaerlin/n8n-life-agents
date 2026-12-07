#Requires -Version 7.6
# Doku-Drift-Lint -- hartes Gate als prek-Hook doc-lint (commit-stage).
#
# Constraint statt Appell: das Lint macht Drift deterministisch sichtbar. Extraktionsbasiert, keine
# hand-gepflegten Namenslisten (sonst driftet das Lint selbst).
#
# Checks (die Nummern sind stabile IDs, keine Lesereihenfolge; im Code liegt Block 6 vor Block 5):
#   1) Backtick-Tokens mit Pfad-Gestalt (scripts|tests|packages|docs|.claude) im Doku-Korpus (CLAUDE.md, SKILL.md,
#      docs/reference/*.md, .claude/rules/**/*.md, .claude/agents/*.md) -> muessen existieren (gitignorte Pfade ausgenommen).
#   2) Bare Dateinamen-Tokens (*.ps1/*.sql) in der Doku -> muessen irgendwo unter scripts/tests/packages/docs liegen.
#   3) Harte Case-Counts / ID-Ranges im gesamten Doku-Korpus -> Verstoss (Counts via .Count verifizieren).
#   3b) Gezaehlte Agenten ("sieben Spezialisten") in Doku-Korpus, README/AGENTS/CONTRIBUTING und Site-Quellen.
#   4) Set-Gleichheit: Write-Tools-Tabelle (korpusweit aus allen CLAUDE.mds extrahiert, mit
#      Fehlt-Guard statt Crash) <-> packages/*/build/workflows/tools/*.ps1
#      (Ausnahmen = Core-Host-Tools + als intern markierte Tools, siehe $InternalToolMarker).
#   5) Pfad-Literale in scripts/**/*.ps1 + packages/*/build/**/*.ps1 (gequotete Strings/Anker-Regexes auf
#      scripts|db|tests|packages|docs) -> muessen existieren (ausgenommen doc_lint.ps1, layout_lint.ps1 und Kommentarzeilen).
#   6) Fixture-Single-Source: fixtures.json subset util_seed_test_fixtures.sql.
#   7) Env-Template-Konvention (genau .env.example; envMap-Keys TEST_-praefixt + dokumentiert; jeder credentials.*.env-Key
#      eines Manifests steht als TEST_<key> in Get-TestInstallEnvMap).
#   8) Sektions-Anker: Prosa-Pointer `datei.md` *Sektion* (Datei-Token auch als Markdown-Link
#      [x](datei.md), Separator auch '->') -> Ziel-Datei existiert und traegt eine Ueberschrift/
#      einen Fett-Lead, der die Sektion (normalisiert, an Wort-/Kompositum-Grenze) enthaelt;
#      Nested-Form *A -> B* segment-weise. 8b) interne Anker (s./siehe/-> *X*, *X* oben|unten)
#      -> Sektion in derselben Datei. Korpus fuer 8/8b zusaetzlich README/AGENTS/CONTRIBUTING/SECURITY und docs/*.md
#      (nicht rekursiv, ohne fn_catalog.md) + .claude/skills/*/SKILL.md. Selbst-Asserts vor dem Scan (synthetische
#      Positiv-/Negativ-Beispiele) gegen stilles Sterben der Extraktion: schlagen sie fehl, bricht das Lint hart ab.
#   8c) Zeiger "contract_lint N" trifft eine Regel dort; "L1-Lx" in Zeilen ueber layout_lint endet auf dessen hoechster
#      Regel (Korpus wie 8 + .pre-commit-config.yaml); Sektions-Anker in .env.example-Kommentaren loesen auf.
#   9) Laengen-Gate fuer jede CLAUDE.md (hart > 200 Zeilen oder > 14 KB; Root > 10 KB; Hinweis Root > 150 Zeilen).
#   9b) SKILL.md hart > 10 KB; description hart > 300 Zeichen; kein SKILL.md oder keine description-Zeile ist ebenfalls ein Fehler.
#  10) Site-Befehls-Paritaet: Befehls-Tabelle der Showcase-Site
#      (docs/site/content/docs/befehle.md) <-> Manifest-commands (packages/*/manifest.json
#      .commands.list[].cmd) + Hidden-Allowlist (extrahiert aus scripts/command_lint.ps1 $hidden,
#      keine zweite Handliste). Prosa-Aktualitaet der Site ist nicht mechanisch pruefbar.
#  11) Pin-Anti-Drift (extraktionsbasiert): die gepinnten Tool-Versionen in
#      scripts/lib/devenv.ps1 ($DevEnvPins, Quelle der Dev-Setup-Downloads) == ihre externen Zweitquellen
#      -- gitleaks/squawk gegen .github/workflows/ci.yml, Hugo gegen scripts/build_site.ps1
#      ($PinnedHugoVersion), plus die Copy-paste-Versions-Literale in CONTRIBUTING.md *Setup*.
#      dotenv-linter ist local-only (CI: SKIP), keine Zweitquelle, nicht geprueft.
#  11b) Laufzeit-Pins (n8n / PostgreSQL / Node.js) in Doku, Skripten, Provisioning und CI == Defaults in
#       provisioning/provision.sh (scripts/lib/version_pins.ps1).
#
# Aufruf: .\scripts\doc_lint.ps1
# Suppression: Zeile mit 'lint-ignore' wird uebersprungen. Exit-Code = Anzahl Fails (CI-/Gate-faehig).

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$fails = 0

function Fail([string]$File, [string]$Msg) {
    Write-Host ("  FAIL  {0}: {1}" -f $File, $Msg) -ForegroundColor Red
    $script:fails++
}

# Doku-Korpus: alle CLAUDE.md.
# .claude ausgeschlossen: dort liegen u. a. transiente Agent-Worktrees (.claude/worktrees/**); ohne den
# Ausschluss scannt das Lint fremde Repo-Kopien und blockt Commits waehrend Multi-Agent-Laeufen.
# Der Ausschluss matcht relativ zu $RepoRoot (nicht den absoluten Pfad): laeuft das Lint in einem
# Worktree unter .claude/worktrees/<x>, schloesse der absolute Match das ganze eigene Repo aus (0-Dateien-Korpus).
# Die ausgeschlossenen Ordner werden gar nicht erst betreten: ein rekursiver Lauf ueber .git, node_modules und die
# Worktree-Kopien mit nachtraeglichem Filter kostete Minuten je Commit.
function Get-DocTreeFiles([string]$Dir, [string]$Name) {
    $skip = '.local', '.claude', 'node_modules', '.git'
    $todo = [System.Collections.Generic.Stack[string]]::new(); $todo.Push($Dir); $hits = @()
    while ($todo.Count) {
        $d = $todo.Pop()
        $f = Join-Path $d $Name
        if (Test-Path -LiteralPath $f -PathType Leaf) { $hits += Get-Item -LiteralPath $f -Force }
        foreach ($sub in [System.IO.DirectoryInfo]::new($d).EnumerateDirectories()) {
            if ($skip -notcontains $sub.Name -and -not ($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) { $todo.Push($sub.FullName) }
        }
    }
    return @($hits | Sort-Object FullName)
}
$docFiles = @(Get-DocTreeFiles $RepoRoot 'CLAUDE.md')

# Dateinamen unter scripts/ tests/ packages/ docs/, einmal eingelesen (Check 2 fragt je Backtick-Token).
$script:treeNames = $null
function Test-TreeHasFile([string]$Name) {
    if ($null -eq $script:treeNames) {
        $cmp = if ($IsWindows) { [StringComparer]::OrdinalIgnoreCase } else { [StringComparer]::Ordinal }
        $script:treeNames = [System.Collections.Generic.HashSet[string]]::new($cmp)
        foreach ($root in @('scripts', 'tests', 'packages', 'docs')) {
            $p = Join-Path $RepoRoot $root
            if (-not (Test-Path -LiteralPath $p -PathType Container)) { continue }
            foreach ($f in [System.IO.Directory]::EnumerateFiles($p, '*', [System.IO.SearchOption]::AllDirectories)) { [void]$script:treeNames.Add([System.IO.Path]::GetFileName($f)) }
        }
    }
    return $script:treeNames.Contains($Name)
}
# Skills (.claude/skills/*/SKILL.md) tragen Pfad-/Sektions-Zeiger -> derselbe Korpus. Nur der Skills-Ordner,
# relativ zu $RepoRoot; die transienten Worktrees unter .claude/worktrees/** bleiben draussen.
$docFiles += @(Get-ChildItem -Path (Join-Path $RepoRoot '.claude\skills') -Recurse -Filter 'SKILL.md' -ErrorAction SilentlyContinue)
# Agenten-Typen (.claude/agents/*.md) tragen ihren Pruef-Massstab als Zeiger -> derselbe Korpus.
$docFiles += @(Get-ChildItem -Path (Join-Path $RepoRoot '.claude\agents') -Recurse -Filter '*.md' -ErrorAction SilentlyContinue)
# Referenz-Doku (docs/reference/*.md) + pfad-gebundene Regeln (.claude/rules/*.md) tragen den aus den Sub-CLAUDE.mds
# ausgelagerten Text -> derselbe Korpus: Pfad-Tokens, Counts, Write-Tools-Tabelle (Check 4) und Sektions-Zeiger (Check 8).
$docFiles += @(Get-ChildItem -Path (Join-Path $RepoRoot 'docs\reference') -Filter '*.md' -ErrorAction SilentlyContinue)
$docFiles += @(Get-ChildItem -Path (Join-Path $RepoRoot '.claude\rules') -Recurse -Filter '*.md' -ErrorAction SilentlyContinue)

Write-Host "=== doc_lint: $($docFiles.Count) Doku-Dateien ===" -ForegroundColor Cyan

# ---------------------------------------------------------------
# 1+2) Backtick-Tokens: Pfade + bare .ps1/.sql-Dateinamen muessen existieren
# ---------------------------------------------------------------
# Platzhalter/Globs/Expressions ausschliessen: <>, {}, *, $, Leerzeichen, http
$placeholderRx = '[<>{}\*\$\s]|http|\.\.\.'

foreach ($doc in $docFiles) {
    $rel = $doc.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/'
    $lineNo = 0
    foreach ($line in [System.IO.File]::ReadAllLines($doc.FullName)) {
        $lineNo++
        if ($line -match 'lint-ignore') { continue }
        foreach ($m in [regex]::Matches($line, '`([^`]+)`')) {
            $tok = $m.Groups[1].Value.Trim()
            if ($tok -match $placeholderRx) { continue }

            # 1) Pfad-Gestalt: enthaelt '/', beginnt mit bekanntem Root-Segment (auch .claude: Zeiger
            #    auf .claude/rules/*.md und .claude/hooks/*.ps1 sollen beim Umbenennen rot werden).
            if ($tok -match '^(scripts|tests|packages|docs|\.claude)/[\w./\\-]+$') {
                $p = Join-Path $RepoRoot ($tok.TrimEnd('/') -replace '/', '\')
                if (-not (Test-Path $p)) {
                    # Gitignorte Pfade (z. B. tests/agent/judge_bundle.json, .local/**) fehlen in einem
                    # frischen Checkout (CI) bewusst, kein Drift. check-ignore nur im Nicht-Existenz-
                    # Fall aufrufen (selten); exit 0 = ignoriert = ok.
                    & git -C $RepoRoot check-ignore -q -- $tok
                    if ($LASTEXITCODE -ne 0) { Fail "$rel`:$lineNo" "Pfad existiert nicht: ``$tok``" }
                }
                continue
            }
            # 2) Bare Dateiname .ps1/.sql (keine Pfadtrenner): muss unter scripts/ tests/ packages/ docs/ existieren.
            #    Erste Stelle alphanumerisch -- Suffix-Fragmente wie `_functions.sql` (Naming-Pattern) sind keine Dateien.
            if ($tok -match '^[A-Za-z0-9][\w.-]*\.(ps1|sql)$') {
                if (-not (Test-TreeHasFile $tok)) { Fail "$rel`:$lineNo" "Datei nirgends gefunden: ``$tok``" }
            }
        }
    }
}

# ---------------------------------------------------------------
# 3) Harte Counts / ID-Ranges im gesamten Doku-Korpus verboten
# ---------------------------------------------------------------
foreach ($doc in $docFiles) {
    $rel = $doc.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/'
    $lineNo = 0
    foreach ($line in [System.IO.File]::ReadAllLines($doc.FullName)) {
        $lineNo++
        if ($line -match 'lint-ignore') { continue }
        # Suite-Counts wie "38 Finance-Agent-Cases" (Bindestrich-Kompositum), nicht Prosa wie "2 Cases".
        # Token vor '-Cases' muss mit Wortzeichen beginnen: schliesst Klammer-Prosa wie
        # "Recherche-Pass 2 (Edge-Cases: ...)" aus (sonst falsch-positiv).
        if ($line -match '\b\d+\s+\w[\w-]*-[Cc]ases\b') {
            Fail "$rel`:$lineNo" "Harter Case-Count in Prosa (driftet -- via .Count verifizieren statt dokumentieren)."
        }
        if ($line -match '\((tc|e2e|oc|ic|ac|ae|sec)\d+\s*[–-]\s*(tc|e2e|oc|ic|ac|ae|sec)?\d+\)') {
            Fail "$rel`:$lineNo" "Erschoepfender ID-Range (driftet -- markante Beispiele als 'u. a.' statt Range)."
        }
    }
}

# ---------------------------------------------------------------
# 3b) Gezaehlte Agenten ("sieben Spezialisten", "seven specialist agents") verboten -- die Agenten-Tabellen
#     (README, docs/site ueberblick) sind die eine Adresse. Korpus = Doku-Korpus + OSS-Doku + Site-Quellen (nicht public/).
#     Optional "specialist "/"Fach-" dazwischen; "Multi-Agent-…" oder "zwei … agent.*-Views" treffen nicht.
# ---------------------------------------------------------------
$agentCountRx = [regex]'(?i)\b(zwei|drei|vier|f(?:ü|ue)nf|sechs|sieben|acht|neun|zehn|two|three|four|five|six|seven|eight|nine|ten|\d+)\s+(?:specialist\s+|fach-?)?(spezialist|agent|specialist)'
$st3b = 0
foreach ($pos in @('ein Telegram-Bot, sieben Spezialisten', 'seven specialist agents', '3 Fach-Agenten', "F$([char]0xFC)nf Spezialisten")) { if (-not $agentCountRx.IsMatch($pos)) { $st3b++ } }
foreach ($neg in @('Multi-Agent-Assistent', 'zwei zeilen-gefilterten agent.x-Views', 'die passenden Spezialisten')) { if ($agentCountRx.IsMatch($neg)) { $st3b++ } }
if ($st3b -gt 0) { Fail 'doc_lint.ps1' "Check-3b-Selbst-Assert fehlgeschlagen ($st3b) -- Agenten-Zahl-Regex defekt." }
$countDocs = @($docFiles)
foreach ($extra in @('README.md', 'AGENTS.md', 'CONTRIBUTING.md')) {
    $p = Join-Path $RepoRoot $extra
    if (Test-Path $p) { $countDocs += Get-Item $p }
}
$siteSrc = Join-Path $RepoRoot 'docs\site'
foreach ($sub in @('content', 'layouts', 'data')) {
    $countDocs += @(Get-ChildItem -Path (Join-Path $siteSrc $sub) -Recurse -File -ErrorAction SilentlyContinue)
}
foreach ($doc in $countDocs) {
    $rel = $doc.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/'
    $lineNo = 0
    foreach ($line in [System.IO.File]::ReadAllLines($doc.FullName)) {
        $lineNo++
        if ($line -match 'lint-ignore') { continue }
        $m = $agentCountRx.Match($line)
        if ($m.Success) {
            Fail "$rel`:$lineNo" "Gezaehlte Agenten '$($m.Value)' (driftet -- die Agenten-Tabelle ist die eine Adresse; zahlfrei formulieren)."
        }
    }
}

# ---------------------------------------------------------------
# 4) Set-Gleichheit: Write-Tools-Tabelle <-> packages/*/build/workflows/tools/*.ps1
# ---------------------------------------------------------------
# Nicht in der Write-Tools-Tabelle (generisch, keine Namensliste): (a) Core-Host-Tools
# (packages/core/: Gate, Advisor-/Monitor-/Guide-Cross-Agent-Tools, Infra-Bausteine) und (b) jedes als intern
# markierte Tool (`Build-Workflow ... @{ Internal = $true }`, derselbe co-located Marker wie im Capabilities-Katalog).
$InternalToolMarker = '@\{\s*Internal\s*=\s*\$true\s*\}'

# Tabellen-Extraktion korpusweit ueber alle CLAUDE.mds (ein Doku-Move darf das Lint nicht crashen, sondern failt es).
# '| `tool_'-Zeilen existieren nur in der einen Katalog-Tabelle. Tool-Build-Defs liegen paketweise unter
# packages/*/build/workflows/tools/; Core- + interne Tools filtert die Regel oben heraus.
$tableTools = @(); $tableDocRel = $null
foreach ($doc in $docFiles) {
    $docText = [System.IO.File]::ReadAllText($doc.FullName)
    $hits = [regex]::Matches($docText, '(?m)^\|\s*`tool_([a-z0-9_]+)`') | ForEach-Object { $_.Groups[1].Value }
    if ($hits) {
        $tableTools += $hits
        if (-not $tableDocRel) { $tableDocRel = $doc.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/' }
    }
}
$tableTools = $tableTools | Sort-Object -Unique
if (-not $tableTools) {
    Fail 'CLAUDE.md-Korpus' "Write-Tools-Tabelle in KEINER CLAUDE.md gefunden (Zeilen ``| tool_...``) -- Tabelle verschoben/geloescht ohne Lint-Nachzug."
}
$fileTools  = Get-ChildItem (Join-Path $RepoRoot 'packages\*\build\workflows\tools\*.ps1') |
              Where-Object { ($_.FullName -replace '\\', '/') -notmatch '/packages/core/build/' -and
                             [System.IO.File]::ReadAllText($_.FullName) -notmatch $InternalToolMarker } |
              ForEach-Object { $_.BaseName } | Sort-Object -Unique

foreach ($t in $fileTools)  { if ($tableTools -notcontains $t) { Fail $tableDocRel "Tool ``tool_$t`` (packages/*/build/workflows/tools/$t.ps1) fehlt in der Write-Tools-Tabelle." } }
foreach ($t in $tableTools) { if ($fileTools  -notcontains $t) { Fail $tableDocRel "Tabellen-Zeile ``tool_$t`` hat keine Build-Datei packages/*/build/workflows/tools/$t.ps1." } }

# ---------------------------------------------------------------
# 10) Site-Befehls-Paritaet: befehle.md-Tabelle <-> Manifest-commands + Hidden-Allowlist
# ---------------------------------------------------------------
# Fail statt Silent-Skip: bewegt sich eine der Quellen, muss das Lint schreien.
$siteCmdPage = Join-Path $RepoRoot 'docs\site\content\docs\befehle.md'
$cmdLintFile = Join-Path $RepoRoot 'scripts\command_lint.ps1'
if (-not (Test-Path $siteCmdPage)) { Fail 'docs/site/content/docs/befehle.md' 'Site-Befehlsseite fehlt (bewegt/geloescht ohne Lint-Nachzug?) -- Check 10 kann nicht greifen.' }
if (-not (Test-Path $cmdLintFile)) { Fail 'scripts/command_lint.ps1' 'command_lint.ps1 fehlt -- Hidden-Allowlist fuer Check 10 nicht extrahierbar.' }
if ((Test-Path $siteCmdPage) -and (Test-Path $cmdLintFile)) {
    # Soll = Manifest-commands aller Pakete + Hidden-Allowlist ($hidden in command_lint.ps1)
    $sollCmds = @()
    foreach ($mfFile in (Get-ChildItem (Join-Path $RepoRoot 'packages\*\manifest.json'))) {
        $mf10 = [System.IO.File]::ReadAllText($mfFile.FullName, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json
        if ($mf10.PSObject.Properties.Name -contains 'commands' -and $mf10.commands.PSObject.Properties.Name -contains 'list') {
            $sollCmds += @($mf10.commands.list | ForEach-Object { $_.cmd })
        }
    }
    $hiddenM = [regex]::Match([System.IO.File]::ReadAllText($cmdLintFile), '\$hidden\s*=\s*@\(([^\)]+)\)')
    if ($hiddenM.Success) { $sollCmds += @([regex]::Matches($hiddenM.Groups[1].Value, "'(/[a-z]+)'") | ForEach-Object { $_.Groups[1].Value }) }
    $sollCmds = $sollCmds | Sort-Object -Unique
    # Leeres Soll = Extraktion kaputt, nie "alles gruen".
    if (-not $sollCmds) { Fail 'packages/*/manifest.json' 'Check 10: KEIN Befehl aus Manifesten/Hidden-Allowlist extrahiert -- Extraktion gebrochen.' }
    # Ist = Befehls-Tokens in Tabellen-Zeilen der Site-Seite (nur '|'-Zeilen, nicht Prosa)
    $siteText = [System.IO.File]::ReadAllText($siteCmdPage, (New-Object System.Text.UTF8Encoding($false)))
    $istCmds = @([regex]::Matches($siteText, '(?m)^\|\s*`(/[a-z]+)`') | ForEach-Object { $_.Groups[1].Value }) | Sort-Object -Unique
    foreach ($c in $sollCmds) { if ($istCmds -notcontains $c) { Fail 'docs/site/content/docs/befehle.md' "Befehl ``$c`` (Manifest/Hidden-Allowlist) fehlt in der Site-Befehlstabelle -- Seite nachziehen." } }
    foreach ($c in $istCmds)  { if ($sollCmds -notcontains $c) { Fail 'docs/site/content/docs/befehle.md' "Site-Tabelle nennt ``$c``, aber kein Manifest/keine Hidden-Allowlist deklariert ihn -- Geister-Befehl entfernen." } }
}

# ---------------------------------------------------------------
# 6) Fixture-Single-Source: jede Entitaet aus tests/fixtures/fixtures.json kommt im Seed
#    tests/fixtures/util_seed_test_fixtures.sql vor (Manifest subset Seed -> der Pre-Flight prueft nie
#    eine Entitaet, die der Seed nicht anlegt). Eine Namensliste der Routing-Suite statt zweier.
# ---------------------------------------------------------------
$fixManifest = Join-Path $RepoRoot 'tests\fixtures\fixtures.json'
$fixSeed     = Join-Path $RepoRoot 'tests\fixtures\util_seed_test_fixtures.sql'
# Fail statt Silent-Skip: bewegt sich eine der beiden Dateien, wuerde der Check sonst still uebersprungen.
if (-not (Test-Path $fixManifest)) { Fail 'tests/fixtures/fixtures.json' 'Fixture-Manifest fehlt (bewegt/geloescht ohne Lint-Nachzug?) -- Check 6 kann nicht greifen.' }
if (-not (Test-Path $fixSeed))     { Fail 'tests/fixtures/util_seed_test_fixtures.sql' 'Fixture-Seed fehlt (bewegt/geloescht ohne Lint-Nachzug?) -- Check 6 kann nicht greifen.' }
if ((Test-Path $fixManifest) -and (Test-Path $fixSeed)) {
    $mf = [System.IO.File]::ReadAllText($fixManifest, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json
    $seedText = [System.IO.File]::ReadAllText($fixSeed)
    foreach ($f in $mf.fixtures) {
        # Bezug = der unterscheidende Wert (Name/ISIN/Vorname), den der Seed als Literal traegt
        $needle = if ($f.check.type -eq 'family_person') { $f.check.first_name } else { $f.check.value }
        if ($seedText.IndexOf("$needle", [System.StringComparison]::OrdinalIgnoreCase) -lt 0) {
            Fail 'tests/fixtures/util_seed_test_fixtures.sql' "Fixture '$($f.name)' (Bezug '$needle') aus tests/fixtures/fixtures.json fehlt im Seed."
        }
    }
}

# ---------------------------------------------------------------
# 5) Pfad-Literale in scripts/**/*.ps1 muessen existieren
# ---------------------------------------------------------------
# Scannt scripts/**/*.ps1 (Engine + Skripte) und die Build-Defs packages/*/build/**/*.ps1.
$psScanDirs = @((Join-Path $RepoRoot 'scripts')) +
              @(Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory -ErrorAction SilentlyContinue |
                ForEach-Object { Join-Path $_.FullName 'build' } | Where-Object { Test-Path $_ })
foreach ($ps in (Get-ChildItem -Path $psScanDirs -Recurse -Filter '*.ps1' -ErrorAction SilentlyContinue)) {
    if ($ps.Name -eq 'doc_lint.ps1' -or $ps.Name -eq 'layout_lint.ps1') { continue }   # eigene Beispiel-/Fixture-Strings + Pfad-Regex-Tokens (synthetische Pfade); layout_lint validiert seine echten Pfade zur Laufzeit via L4/L6
    $rel = $ps.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/'
    $lineNo = 0
    foreach ($line in [System.IO.File]::ReadAllLines($ps.FullName)) {
        $lineNo++
        if ($line -match 'lint-ignore' -or $line -match '^\s*#') { continue }
        foreach ($m in [regex]::Matches($line, "['""]([^'""]+)['""]")) {
            $tok = $m.Groups[1].Value
            # Anker-Regex- oder Plain-Form auf Repo-Verzeichnisse; komplexe Regexes (Klassen/Alternation) skippen
            if ($tok -notmatch '^\^?(scripts|db|tests|packages|docs)/') { continue }
            if ($tok -match '[\[\]\(\)\|\+\*\?\{\}]') { continue }
            $isPrefix = $tok.StartsWith('^') -and -not $tok.EndsWith('$')
            $clean = $tok.TrimStart('^').TrimEnd('$').TrimEnd('/') -replace '\\\.', '.'
            if ($clean -match '[<>]') { continue }
            if ($isPrefix) {
                # Anker-Regex ohne $ = Praefix-Semantik: irgendein Repo-Pfad muss damit beginnen
                $dir = Split-Path $clean -Parent
                $leaf = Split-Path $clean -Leaf
                $hit = (Test-Path (Join-Path $RepoRoot ($clean -replace '/', '\'))) -or
                       ((Test-Path (Join-Path $RepoRoot $dir)) -and
                        (Get-ChildItem -Path (Join-Path $RepoRoot $dir) -ErrorAction SilentlyContinue |
                         Where-Object { $_.Name -like "$leaf*" } | Select-Object -First 1))
                if (-not $hit) { Fail "$rel`:$lineNo" "Pfad-Praefix matcht nichts: '$tok'" }
            } else {
                $p = Join-Path $RepoRoot ($clean -replace '/', '\')
                if (-not (Test-Path $p)) { Fail "$rel`:$lineNo" "Pfad-Literal zeigt ins Leere: '$tok'" }
            }
        }
    }
}

# ---------------------------------------------------------------
# 7) Env-Template-Konvention: genau eine Vorlagen-Datei (.env.example); jeder
#    Quell-Key der Test-Installation (Get-TestInstallEnvMap, scripts/lib/test_install_env.ps1) ist TEST_-praefixt
#    und in .env.example dokumentiert. Grund: ein zweites Template (.env.template) driftet still;
#    unpraefixte Test-Keys sind von den Kern-Prozess-Env-Namen (OWNER_*) nicht unterscheidbar.
# ---------------------------------------------------------------
# 7a) Genau eine Env-Vorlage, und das ist .env.example (kein .env.template/.sample/.dist-Duplikat).
$tmplFiles = @(Get-ChildItem -Path $RepoRoot -File -Force |
               Where-Object { $_.Name -match '^\.env\.(example|template|sample|dist)$' } |
               ForEach-Object { $_.Name } | Sort-Object)
if (($tmplFiles -join ',') -ne '.env.example') {
    if ($tmplFiles.Count -eq 0) {
        Fail '.env.example' "Keine Env-Vorlage gefunden (erwartet genau .env.example)."
    } else {
        Fail ($tmplFiles -join ', ') "Es muss genau EINE Env-Vorlage geben (.env.example). Gefunden: $($tmplFiles -join ', ')."
    }
}

# 7b) Quell-Keys der Test-Installation (Get-TestInstallEnvMap): TEST_-praefixt + dokumentiert. Die Test-Schalter
#     (Get-TestDevSwitches, z. B. TEST_HARNESS_HEADER) sind feste Werte, kein .env-Input, und zaehlen hier nicht.
$envLib     = Join-Path $RepoRoot 'scripts\lib\test_install_env.ps1'
$exampleEnv = Join-Path $RepoRoot '.env.example'
if ((Test-Path $envLib) -and (Test-Path $exampleEnv)) {
    $exampleText = [System.IO.File]::ReadAllText($exampleEnv)
    . $envLib
    $envMapLib = Get-TestInstallEnvMap $RepoRoot
    $srcKeys = @($envMapLib.Keys)
    # Gegenprobe mit eigener Ableitung: TEST_<envKey> je packages/*/manifest.json credentials.*.env-Property
    # (Property-Name = Kern-Env-Key) muss in der Zuordnung stehen und in .env.example dokumentiert sein. Bewusst eine
    # zweite, unabhaengige Ableitung: ein Lint, der nur die Ausgabe der Bibliothek prueft, saehe einen stillen
    # Ableitungs-Bruch dort nie (der Selbst-Assert unten faengt 0 Treffer).
    $pkgKeys = New-Object System.Collections.Generic.List[string]
    foreach ($mfPath in (Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory | ForEach-Object { Join-Path $_.FullName 'manifest.json' })) {
        if (-not (Test-Path $mfPath)) { continue }
        $mfObj = [System.IO.File]::ReadAllText($mfPath) | ConvertFrom-Json
        if ($null -eq $mfObj.credentials) { continue }
        foreach ($credProp in ($mfObj.credentials.PSObject.Properties | Where-Object { $_.Name -notlike '_*' })) {
            if ($null -eq $credProp.Value.env) { continue }
            foreach ($envKeyProp in $credProp.Value.env.PSObject.Properties) { $pkgKeys.Add("TEST_$($envKeyProp.Name)") }
        }
    }
    # Selbst-Assert: die Ableitung darf nicht still leerlaufen, solange ein credentials-Block existiert
    # (0 Treffer hiesse Extraktions-Bruch, nicht "keine Pakete").
    $hasCredBlock = @(Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory | Where-Object {
        $p = Join-Path $_.FullName 'manifest.json'
        (Test-Path $p) -and (([System.IO.File]::ReadAllText($p) | ConvertFrom-Json).PSObject.Properties.Name -contains 'credentials')
    }).Count -gt 0
    if ($hasCredBlock -and $pkgKeys.Count -eq 0) {
        Fail 'scripts/doc_lint.ps1' 'Selbst-Assert 7b: credentials-Block vorhanden, aber 0 abgeleitete TEST_*-Paket-Keys (Manifest-Ableitung gebrochen).'
    }
    foreach ($k in @($pkgKeys)) {
        if ($srcKeys -notcontains $k) {
            Fail 'scripts/lib/test_install_env.ps1' "Paket-Zugang '$k' (Manifest credentials) fehlt in Get-TestInstallEnvMap."
        }
    }
    foreach ($k in (@($srcKeys) + @($pkgKeys) | Select-Object -Unique)) {
        if ($k -notmatch '^TEST_') {
            Fail 'scripts/lib/test_install_env.ps1' "envMap-Quell-Key '$k' ist nicht TEST_-praefixt (Substrat-Test-Input -> TEST_*; Kern-Zielname bleibt rechts unveraendert)."
        }
        if ($exampleText -notmatch ("(?m)^\s*#?\s*" + [regex]::Escape($k) + "=")) {
            Fail '.env.example' "envMap-Quell-Key '$k' fehlt in .env.example (Vorlage muss jeden Test-Substrat-Schluessel dokumentieren)."
        }
    }
}

# ---------------------------------------------------------------
# 8) Sektions-Anker-Validierung: Prosa-Pointer `datei.md` *Sektion* muessen aufloesen --
#    Ziel-Datei existiert und traegt eine Ueberschrift (#..####) oder einen Fett-Lead (**X** am
#    Zeilen-/Bullet-Anfang), der die Sektion normalisiert (Backticks/Marker strippen, Umlaut-
#    Faltung, Substring) enthaelt. Nested-Form *A -> B* wird segment-weise geprueft.
# 8b) Interne Anker (s./siehe *X* bzw. *X* oben|unten) muessen in derselben Datei aufloesen
#    (typisches Fossil nach einem Doku-Split). Cross-File-Verweise gehoeren als Datei-Pointer
#    geschrieben (`datei.md` *Sektion*), nie als nackter interner Anker.
# ---------------------------------------------------------------

# Anker-Normalisierung: Markdown-Marker raus, lowercase, Umlaut-Faltung, Whitespace kollabieren.
function ConvertTo-AnchorNorm([string]$s) {
    $t = $s -replace '[`*_]', ''
    $t = $t.ToLowerInvariant()
    $t = $t -replace 'ä', 'ae' -replace 'ö', 'oe' -replace 'ü', 'ue' -replace 'ß', 'ss'
    $t = ($t -replace '\s+', ' ').Trim()
    return $t.TrimEnd(':', '.').Trim()
}

# Sektions-Kandidaten einer Datei: ATX-Ueberschriften + Fett-Leads (erste **...**-Gruppe einer
# Zeile, die -- ggf. nach Bullet/Blockquote/Tabellen-Pipe -- mit ** beginnt; hart umbrochene
# Leads, deren ** erst auf einer Folgezeile schliesst, zaehlen mit dem Zeilenrest). Normalisiert.
function Get-SectionsFromLines([string[]]$Lines) {
    $secs = New-Object System.Collections.Generic.List[string]
    foreach ($l in $Lines) {
        if ($l -match '^\s{0,3}#{1,6}\s+(.+)$') { $secs.Add((ConvertTo-AnchorNorm $Matches[1])); continue }
        if ($l -match '^\s*(?:[-*+]\s+|\d+\.\s+|>\s*|\|\s*)*\*\*(.+?)\*\*') { $secs.Add((ConvertTo-AnchorNorm $Matches[1])); continue }
        if ($l -match '^\s*(?:[-*+]\s+|\d+\.\s+|>\s*|\|\s*)*\*\*([^*]+)$') { $secs.Add((ConvertTo-AnchorNorm $Matches[1])) }
    }
    return $secs
}
$script:sectionCache = @{}
function Get-DocSections([string]$Path) {
    if ($script:sectionCache.ContainsKey($Path)) { return $script:sectionCache[$Path] }
    $secs = Get-SectionsFromLines ([System.IO.File]::ReadAllLines($Path))
    $script:sectionCache[$Path] = $secs
    return $secs
}

# Anker gegen die Sektions-Liste testen; Nested-Form 'A -> B' (Pfeil) segment-weise.
# Match nur an Wort-Anfaengen (Lookbehind auf \w und '-'): der Anker 'Verb-Taxonomie' darf nicht
# still im anderen Kompositum 'fn-Verb-Taxonomie' aufloesen (ein Substring-Doppeltreffer maskierte
# Renames der gemeinten Sektion). Bewusste Rest-Grenze: gleich-thematische Doppel-Treffer an
# Wortgrenzen (z. B. Ankuendigungs-Zeile + Ziel-Lead) unterscheidet Substring-Matching nicht.
function Test-AnchorResolves($Sections, [string]$Anchor) {
    foreach ($seg in ($Anchor -split '→|->')) {
        $n = ConvertTo-AnchorNorm $seg
        if (-not $n) { continue }
        $rx = '(?<![\w-])' + [regex]::Escape($n)
        $hit = $false
        foreach ($s in $Sections) { if ([regex]::IsMatch($s, $rx)) { $hit = $true; break } }
        if (-not $hit) { return $false }
    }
    return $true
}

# Pointer-Extraktion: Datei-Token als `datei.md` oder Markdown-Link [x](datei.md) (so verweist AGENTS.md
# per [CLAUDE.md](CLAUDE.md) -> *Sektion*), danach optional '->'/Klammer, dann *Sektion* [/ *Sektion2* ...].
$anchorPointerRx = [regex]'(?:`(?<file>[^`]+\.md)`|\[[^\]]*\]\((?<file>[^)\s]+\.md)\))\s*(?:(?:→|->)\s*)?\(?\s*(?<secs>\*[^*]+\*(?:\s*/\s*\*[^*]+\*)*)'
# Interne Anker: s./siehe/-> *X* (kursiv, nicht **fett**) bzw. *X* oben|unten. Der Pfeil gilt in
# beiden Schreibweisen (typografisch + ASCII), sonst wuerde die ASCII-Form still uebersprungen.
$innerAnchorRxA = [regex]'(?:\bs\.|\bsiehe\b|\bSiehe\b|→|->)\s*(?<!\*)\*([^*]+)\*(?!\*)'
$innerAnchorRxB = [regex]'(?<!\*)\*([^*]+)\*(?!\*)\s+(?:oben|unten)\b'

# 8c) Zeiger auf nummerierte Lint-Regeln und die Anker der Env-Vorlage.
# Regel = (N) auf einer Kommentarzeile, die mit (N) beginnt ("(15)/(16)", "(17) ... + (18)"). Ihre Unterpunkte (a)
# stehen in den folgenden Kommentarzeilen desselben Blocks und ergeben die Kennung Na.
function Get-ContractRuleIds([string[]]$Lines) {
    $ids = New-Object System.Collections.Generic.List[string]
    $open = @()
    foreach ($l in $Lines) {
        if ($l -notmatch '^#') { $open = @(); continue }
        if ($l -match '^#\s*\(\d+[a-z]?\)') {
            $open = @()
            foreach ($m in [regex]::Matches($l, '\((\d+)([a-z]?)\)')) {
                $ids.Add($m.Groups[1].Value); $open += $m.Groups[1].Value
                if ($m.Groups[2].Value) { $ids.Add($m.Groups[1].Value + $m.Groups[2].Value) }
            }
        }
        foreach ($n in $open) { foreach ($m in [regex]::Matches($l, '(?<![\w.])\(([a-z])\)')) { $ids.Add($n + $m.Groups[1].Value) } }
        foreach ($m in [regex]::Matches($l, '\((\d+[a-z])\)')) { if ($open.Count) { $ids.Add($m.Groups[1].Value) } }
    }
    $ids | Select-Object -Unique
}
$contractRefRx = [regex]'contract_lint(?:\.ps1)?`?\*{0,2}[ -]*(?:\(\s*)?(?:(?i:checks?|regel|rules?)\s+)?(\d{1,2}[a-z]?(?:(?:/|\s+(?:und|and)\s+)\d{1,2}[a-z]?)*)(?![\w%]|\.\d)'
function Get-ContractRefs([string]$Line) {
    foreach ($m in $contractRefRx.Matches($Line)) { $m.Groups[1].Value -split '/|\s+(?:und|and)\s+' }
}
function Test-ContractRef([string]$Id, $Declared) { return (@($Declared) -ccontains $Id) }
# Nur Zeilen ueber layout_lint: andere Lints haben eigene L-Nummern.
function Get-LayoutRangeEnds([string]$Line) {
    if ($Line -notmatch 'layout[_-]lint') { return }
    foreach ($m in [regex]::Matches($Line, '\bL1\s*(?:–|-|\.\.|bis)\s*L(\d+)\b')) { $m.Groups[1].Value }
}
function Get-LayoutRuleMax([string[]]$Lines) {
    $max = 0
    foreach ($l in $Lines) { if ($l -match '^#\s+L(\d+)\s' -and [int]$Matches[1] -gt $max) { $max = [int]$Matches[1] } }
    return $max
}
# Vorlagen-Kommentare tragen kein Markdown: Datei auch ohne Backticks, Sektion in *…* oder "…".
$envAnchorRx = [regex]'`?(?<file>[\w./-]+\.md)`?\s*(?:(?:→|->)\s*)?(?<secs>(?:"[^"]+"|\*[^*]+\*)(?:\s*/\s*(?:"[^"]+"|\*[^*]+\*))*)'
function Get-EnvAnchors([string]$Line) {
    if ($Line -notmatch '^\s*#') { return }
    foreach ($m in $envAnchorRx.Matches($Line)) {
        foreach ($s in [regex]::Matches($m.Groups['secs'].Value, '"([^"]+)"|\*([^*]+)\*')) {
            [pscustomobject]@{ File = $m.Groups['file'].Value; Anchor = $s.Groups[1].Value + $s.Groups[2].Value }
        }
    }
}

# --- Selbst-Asserts (Positiv-/Negativ-Beispiele) vor dem Scan: stirbt die Extraktion oder das
# --- Matching still (Regex-Edit, PS-Verhalten), wird das Lint hart rot statt leise gruen.
$selfTestFails = 0
$stSecs = Get-SectionsFromLines @('## Zins-Gutschrift (Beispiel)', '- **Fett-Lead (`code`) mit Zusatz:** Prosa',
                                  '**Mehrzeilen-Lead hart umbrochen, schliesst', 'erst hier.**', 'kein Anker')
if ($stSecs.Count -ne 3)                                        { $selfTestFails++ }
if (-not (Test-AnchorResolves $stSecs 'Zins-Gutschrift'))       { $selfTestFails++ }
if (-not (Test-AnchorResolves $stSecs 'fett-lead'))             { $selfTestFails++ }   # Case-Faltung
if (-not (Test-AnchorResolves $stSecs 'Mehrzeilen-Lead'))       { $selfTestFails++ }   # Wrap-Lead
if (Test-AnchorResolves $stSecs 'Nicht-Existent')               { $selfTestFails++ }   # Negativ
$stSecs2 = Get-SectionsFromLines @('- **fn-Verb-Taxonomie:** Lese-Verben')
if (Test-AnchorResolves $stSecs2 'Verb-Taxonomie')              { $selfTestFails++ }   # Kompositum-Grenze
if (-not (Test-AnchorResolves $stSecs2 'fn-Verb-Taxonomie'))    { $selfTestFails++ }   # Positiv am Wort-Anfang
$stM = $anchorPointerRx.Matches('vgl. `packages/CLAUDE.md` *Alpha* / *Beta* dazu')
if ($stM.Count -ne 1 -or ([regex]::Matches($stM[0].Groups['secs'].Value, '\*([^*]+)\*').Count -ne 2)) { $selfTestFails++ }
$stM2 = $anchorPointerRx.Matches('root [CLAUDE.md](CLAUDE.md) → *Alpha*')
if ($stM2.Count -ne 1 -or $stM2[0].Groups['file'].Value -ne 'CLAUDE.md') { $selfTestFails++ }   # MD-Link-Form
if ($innerAnchorRxA.Matches('… s. *Gamma* …').Count -ne 1)      { $selfTestFails++ }
if ($innerAnchorRxA.Matches('State ignoriert → *Gamma* …').Count -ne 1) { $selfTestFails++ }   # Pfeil-Form
if ($innerAnchorRxA.Matches('State ignoriert -> *Gamma* …').Count -ne 1) { $selfTestFails++ }  # ASCII-Pfeil
if ((Test-AnchorResolves $stSecs 'Zins-Gutschrift -> fett-lead') -ne $true) { $selfTestFails++ }   # Nested-Split ASCII
$stM3 = $anchorPointerRx.Matches('vgl. `packages/CLAUDE.md` -> *Alpha*')
if ($stM3.Count -ne 1)                                          { $selfTestFails++ }   # Pointer-Separator ASCII
if ($innerAnchorRxB.Matches('… *Delta* oben …').Count -ne 1)    { $selfTestFails++ }
if ($innerAnchorRxB.Matches('… **Fett** oben …').Count -ne 0)   { $selfTestFails++ }   # fett != Anker
# Nummern-Zeiger und Vorlagen-Anker: je Form ein Treffer und ein Nicht-Treffer.
$stDecl = @(Get-ContractRuleIds @('#   (6) Alpha', '#   (12) Block: (a) Schema', '#       (b) Paritaet', '', '# (15)/(16) Doppel', '# (17) E2E + (18) Methoden', '$x = 99 # (99)'))
if ((($stDecl | Sort-Object) -join ',') -ne '12,12a,12b,15,16,17,18,6')       { $selfTestFails++ }
if (((Get-ContractRefs '`contract_lint` (9b)') -join ',') -ne '9b')            { $selfTestFails++ }
if (((Get-ContractRefs 'Gate: contract_lint 12e/12f.') -join ',') -ne '12e,12f') { $selfTestFails++ }
if (((Get-ContractRefs '`contract_lint.ps1` Check 28') -join ',') -ne '28')    { $selfTestFails++ }
if (@(Get-ContractRefs '`contract_lint` (SC1 Objekt-Form)').Count -ne 0)      { $selfTestFails++ }
if (((Get-ContractRefs '`contract_lint` check 13') -join ',') -ne '13')       { $selfTestFails++ }
if (((Get-ContractRefs 'contract_lint Checks 36 und 37') -join ',') -ne '36,37') { $selfTestFails++ }
if (((Get-ContractRefs 'contract_lint 28 and 29') -join ',') -ne '28,29')     { $selfTestFails++ }
if (-not (Test-ContractRef '12' $stDecl))                                     { $selfTestFails++ }
if (-not (Test-ContractRef '12a' $stDecl))                                    { $selfTestFails++ }
if (Test-ContractRef '12z' $stDecl)                                           { $selfTestFails++ }
if (Test-ContractRef '16a' $stDecl)                                           { $selfTestFails++ }   # kein (a) unter 16
if (Test-ContractRef '99' $stDecl)                                            { $selfTestFails++ }
if (((Get-LayoutRangeEnds 'layout_lint (Invarianten L1-L7)') -join ',') -ne '7') { $selfTestFails++ }
if (((Get-LayoutRangeEnds '`layout_lint` L1–L9') -join ',') -ne '9')           { $selfTestFails++ }
if (@(Get-LayoutRangeEnds 'mock_lint haelt L1-L3 ein').Count -ne 0)           { $selfTestFails++ }   # anderes L-Schema
if ((Get-LayoutRuleMax @('#   L1 a', '#   L9 b', '# sonst L12')) -ne 9)       { $selfTestFails++ }
$stEnv = @(Get-EnvAnchors '# repo (root CLAUDE.md "Alte-Policy").')
if ($stEnv.Count -ne 1 -or $stEnv[0].File -ne 'CLAUDE.md' -or $stEnv[0].Anchor -ne 'Alte-Policy') { $selfTestFails++ }
$stEnv2 = @(Get-EnvAnchors '# see `docs/x.md` -> *Alpha*')
if ($stEnv2.Count -ne 1 -or $stEnv2[0].File -ne 'docs/x.md' -or $stEnv2[0].Anchor -ne 'Alpha')    { $selfTestFails++ }
if (((@(Get-EnvAnchors '# x.md *A* / "B"') | ForEach-Object { $_.Anchor }) -join ',') -ne 'A,B') { $selfTestFails++ }
if (@(Get-EnvAnchors '# (docs/package-contract.md §3.8)').Count -ne 0)        { $selfTestFails++ }
if (@(Get-EnvAnchors 'KEY=CLAUDE.md "x"').Count -ne 0)                        { $selfTestFails++ }   # nur Kommentarzeilen
if ($selfTestFails -gt 0) {
    Fail 'doc_lint.ps1' "Check-8-Selbst-Assert fehlgeschlagen ($selfTestFails) -- Anker-Extraktion/-Matching defekt, Scan abgebrochen."
    Write-Host ""; Write-Host "doc_lint: $fails Drift-Befund(e)." -ForegroundColor Red
    exit ([Math]::Min($fails, 255))
}

# Korpus fuer 8/8b: Doku-Korpus + OSS-Doku + docs/ (ohne generierte Kataloge)
$anchorDocs = @($docFiles)
foreach ($extra in @('README.md', 'AGENTS.md', 'CONTRIBUTING.md', 'SECURITY.md')) {
    $p = Join-Path $RepoRoot $extra
    if (Test-Path $p) { $anchorDocs += Get-Item $p }
}
$anchorDocs += @(Get-ChildItem (Join-Path $RepoRoot 'docs') -Filter '*.md' -ErrorAction SilentlyContinue |
                 Where-Object { $_.Name -ne 'fn_catalog.md' })

foreach ($doc in $anchorDocs) {
    $rel = $doc.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/'
    $ownSections = $null
    $lineNo = 0
    foreach ($line in [System.IO.File]::ReadAllLines($doc.FullName)) {
        $lineNo++
        if ($line -match 'lint-ignore') { continue }

        # 8) Datei-Pointer `x.md` *Sektion*
        $pointerSpans = @()
        foreach ($m in $anchorPointerRx.Matches($line)) {
            $pointerSpans += , @($m.Index, ($m.Index + $m.Length))
            $tok = $m.Groups['file'].Value.Trim()
            if ($tok -match $placeholderRx) { continue }
            $target = Join-Path $RepoRoot ($tok -replace '/', '\')
            if (-not (Test-Path $target)) {
                & git -C $RepoRoot check-ignore -q -- $tok
                if ($LASTEXITCODE -ne 0) { Fail "$rel`:$lineNo" "Sektions-Pointer-Ziel existiert nicht: ``$tok``" }
                continue
            }
            $secs = Get-DocSections $target
            foreach ($sm in [regex]::Matches($m.Groups['secs'].Value, '\*([^*]+)\*')) {
                $anchor = $sm.Groups[1].Value
                if (-not (Test-AnchorResolves $secs $anchor)) {
                    Fail "$rel`:$lineNo" "Sektions-Anker loest nicht auf: ``$tok`` *$anchor* (keine passende Ueberschrift/Fett-Lead im Ziel)."
                }
            }
        }

        # 8b) interne Anker -- nur ausserhalb der Check-8-Pointer-Spans
        $cands = @{}
        foreach ($m in $innerAnchorRxA.Matches($line)) { $cands[$m.Groups[1].Index] = $m.Groups[1].Value }
        foreach ($m in $innerAnchorRxB.Matches($line)) { $cands[$m.Groups[1].Index] = $m.Groups[1].Value }
        foreach ($idx in $cands.Keys) {
            $inPointer = $false
            foreach ($span in $pointerSpans) { if ($idx -ge $span[0] -and $idx -lt $span[1]) { $inPointer = $true; break } }
            if ($inPointer) { continue }
            if ($null -eq $ownSections) { $ownSections = Get-DocSections $doc.FullName }
            $anchor = $cands[$idx]
            if (-not (Test-AnchorResolves $ownSections $anchor)) {
                Fail "$rel`:$lineNo" "Interner Anker *$anchor* loest in $rel nicht auf -- Sektion umbenannt/verschoben? Cross-File-Verweis als ``datei.md`` *Sektion* schreiben."
            }
        }
    }
}

# 8c) Quelle sind die Kopf-/Block-Kommentare der beiden Lints; leere Extraktion = Fail.
$contractLint = Join-Path $RepoRoot 'scripts\contract_lint.ps1'
$layoutLint   = Join-Path $RepoRoot 'scripts\layout_lint.ps1'
$contractIds  = @(Get-ContractRuleIds ([System.IO.File]::ReadAllLines($contractLint)))
$layoutMax    = Get-LayoutRuleMax ([System.IO.File]::ReadAllLines($layoutLint))
if ($contractIds.Count -eq 0) { Fail 'scripts/contract_lint.ps1' 'Check 8c: keine Regel-Nummer extrahierbar.' }
if ($layoutMax -eq 0)         { Fail 'scripts/layout_lint.ps1' 'Check 8c: keine L-Regel extrahierbar.' }
foreach ($doc in (@($anchorDocs) + @(Get-Item (Join-Path $RepoRoot '.pre-commit-config.yaml')))) {
    $rel = $doc.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/'
    $lineNo = 0
    foreach ($line in [System.IO.File]::ReadAllLines($doc.FullName)) {
        $lineNo++
        if ($line -match 'lint-ignore') { continue }
        foreach ($id in @(Get-ContractRefs $line)) {
            if (-not (Test-ContractRef $id $contractIds)) { Fail "$rel`:$lineNo" "Zeiger 'contract_lint $id': diese Regel gibt es in scripts/contract_lint.ps1 nicht." }
        }
        foreach ($end in @(Get-LayoutRangeEnds $line)) {
            if ([int]$end -ne $layoutMax) { Fail "$rel`:$lineNo" "Regel-Bereich L1-L$end, scripts/layout_lint.ps1 reicht bis L$layoutMax." }
        }
    }
}
$lineNo = 0
foreach ($line in [System.IO.File]::ReadAllLines((Join-Path $RepoRoot '.env.example'))) {
    $lineNo++
    if ($line -match 'lint-ignore') { continue }
    foreach ($a in @(Get-EnvAnchors $line)) {
        $target = Join-Path $RepoRoot ($a.File -replace '/', '\')
        if (-not (Test-Path $target)) { Fail ".env.example:$lineNo" "Sektions-Pointer-Ziel existiert nicht: $($a.File)"; continue }
        if (-not (Test-AnchorResolves (Get-DocSections $target) $a.Anchor)) { Fail ".env.example:$lineNo" "Sektions-Anker loest nicht auf: $($a.File) *$($a.Anchor)*." }
    }
}

# ---------------------------------------------------------------
# 9) Laengen-Gate fuer jede CLAUDE.md (Anthropic-Guidance: "target under 200 lines per CLAUDE.md;
#    longer files reduce adherence"). Hart > 200 Zeilen oder > 14 KB (Root > 10 KB), Hinweis Root > 150 Zeilen.
#    Ratchet: die Grenzen liegen knapp ueber dem Ist-Stand; eine neue Regel ersetzt eine alte.
#    Bytes sind der ehrliche Massstab fuer geladenen Kontext (wenige absatz-lange Zeilen koennen zig KB sein);
#    eine Sub-CLAUDE.md laedt komplett, sobald irgendeine Datei ihres Ordners geoeffnet wird.
#    Zweck + Regeln + Zeiger bleiben; Mechanik -> docs/reference/, ordner-uebergreifende Regeln -> .claude/rules/.
# ---------------------------------------------------------------
foreach ($cf in ($docFiles | Where-Object { $_.Name -eq 'CLAUDE.md' })) {
    $cfRel  = $cf.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/'
    $isRoot = ($cfRel -eq 'CLAUDE.md')
    $cfLines = (Get-Content $cf.FullName).Count
    $cfMaxKb = if ($isRoot) { 10 } else { 14 }
    if ($cfLines -gt 200) {
        Fail "${cfRel}:$cfLines" "> 200 Zeilen (Anthropic: 'target under 200; longer reduces adherence') -- Mechanik/Historie nach docs/reference/, Prozeduren in Skills, kurze Regelzeilen."
    } elseif ($isRoot -and $cfLines -gt 150) {
        Write-Host "  [Hinweis] Root-CLAUDE.md = $cfLines Zeilen (> 150; Anthropic-Optimum ~150) -- bei Wachstum verschlanken." -ForegroundColor Yellow
    }
    # Groesse wie committet (LF): ein Windows-Checkout mit core.autocrlf=true haengt je Zeile ein CR an und liesse die
    # Datei je nach Worktree ueber die Grenze springen.
    $cfSize = [System.Text.Encoding]::UTF8.GetByteCount(([System.IO.File]::ReadAllText($cf.FullName, (New-Object System.Text.UTF8Encoding($false))) -replace "`r", ''))
    if ($cfSize -gt ($cfMaxKb * 1KB)) {
        Fail $cfRel ("{0:N1} KB (> {1} KB): Zweck + Regeln + Zeiger bleiben, Mechanik/Fallgeschichten nach docs/reference/<bereich>.md -- kurze Zeilen." -f ($cfSize / 1KB), $cfMaxKb)
    }
}

# ---------------------------------------------------------------
# 9b) Skills: SKILL.md hart > 10 KB; die description (steht in jeder Session im Kontext) hart > 300 Zeichen.
#     Kein SKILL.md gefunden oder keine description-Zeile = Fail (Extraktion tot).
# ---------------------------------------------------------------
$skillFiles = @(Get-ChildItem (Join-Path $RepoRoot '.claude\skills') -Recurse -Filter 'SKILL.md' -ErrorAction SilentlyContinue)
if ($skillFiles.Count -eq 0) { Fail '.claude/skills' 'Check 9b: kein SKILL.md gefunden -- Pfad geaendert?' }
foreach ($sf in $skillFiles) {
    $sfRel  = $sf.FullName.Substring($RepoRoot.Length + 1) -replace '\\', '/'
    $sfText = [System.IO.File]::ReadAllText($sf.FullName, (New-Object System.Text.UTF8Encoding($false))) -replace "`r", ''
    if ([System.Text.Encoding]::UTF8.GetByteCount($sfText) -gt 10KB) { Fail $sfRel 'Check 9b: > 10 KB -- Mechanik nach docs/reference/, Wiederholungen durch Verweise ersetzen.' }
    $dm = [regex]::Match($sfText, '(?m)^description: (.*)$')
    if (-not $dm.Success) { Fail $sfRel 'Check 9b: keine description-Zeile im Frontmatter.' }
    elseif ($dm.Groups[1].Value.Length -gt 300) { Fail $sfRel ("Check 9b: description {0} Zeichen (> 300) -- sie steht in jeder Session im Kontext." -f $dm.Groups[1].Value.Length) }
}

# Get-Pin <text> <regex> <was> -> erste Gruppe des Treffers; kein Treffer = Fail (Extraktion tot).
function Get-Pin([string]$Text, [string]$Rx, [string]$What) {
    $m = [regex]::Match($Text, $Rx)
    if (-not $m.Success) { Fail 'doc_lint.ps1' "Pin-Check: $What nicht extrahierbar (Regex traf nichts) -- Quelle umgeschrieben?"; return $null }
    return $m.Groups[1].Value
}

# ---------------------------------------------------------------
# 11) Pin-Anti-Drift: $DevEnvPins (scripts/lib/devenv.ps1) == externe Zweitquellen. Fail statt
#     Silent-Skip: bewegt sich eine Quelle, muss das Lint schreien.
# ---------------------------------------------------------------
$devenvLib = Join-Path $RepoRoot 'scripts\lib\devenv.ps1'
$ciYml     = Join-Path $RepoRoot '.github\workflows\ci.yml'
$siteDrv   = Join-Path $RepoRoot 'scripts\build_site.ps1'
if (-not (Test-Path $devenvLib)) { Fail 'scripts/lib/devenv.ps1' 'Pin-SoT fehlt (bewegt/geloescht?) -- Check 11 kann nicht greifen.' }
if (-not (Test-Path $ciYml))     { Fail '.github/workflows/ci.yml' 'CI-Workflow fehlt -- gitleaks/squawk-Pins fuer Check 11 nicht extrahierbar.' }
if (-not (Test-Path $siteDrv))   { Fail 'scripts/build_site.ps1' 'build_site.ps1 fehlt -- Hugo-Pin fuer Check 11 nicht extrahierbar.' }
if ((Test-Path $devenvLib) -and (Test-Path $ciYml) -and (Test-Path $siteDrv)) {
    $libText  = [System.IO.File]::ReadAllText($devenvLib)
    $ciText   = [System.IO.File]::ReadAllText($ciYml)
    $siteText11 = [System.IO.File]::ReadAllText($siteDrv)
    $pinGitleaks = Get-Pin $libText "gitleaks\s*=\s*'([0-9][0-9.]+)'"      'devenv.ps1 gitleaks-Pin'
    $pinSquawk   = Get-Pin $libText "squawk\s*=\s*'([0-9][0-9.]+)'"        'devenv.ps1 squawk-Pin'
    $pinHugo     = Get-Pin $libText "hugo\s*=\s*'([0-9][0-9.]+)'"          'devenv.ps1 hugo-Pin'
    # Externe Zweitquellen. gitleaks = die bare bash-Zuweisung am Zeilenanfang (kein '$'); squawk hat
    # dieselbe '$ver'-Form wie der prek-Pin daneben, daher auf den "Install squawk"-Block eingegrenzt (lazy, (?s)).
    $ciGitleaks  = Get-Pin $ciText  "(?m)^\s*ver=([0-9][0-9.]+)"                            'ci.yml gitleaks-Pin'
    $ciSquawk    = Get-Pin $ciText  "(?s)Install squawk.*?\`$ver\s*=\s*'v([0-9][0-9.]+)'"    'ci.yml squawk-Pin'
    $siteHugo    = Get-Pin $siteText11 "\`$PinnedHugoVersion\s*=\s*'([0-9][0-9.]+)'"         'build_site.ps1 Hugo-Pin'
    if ($pinGitleaks -and $ciGitleaks -and ($pinGitleaks -ne $ciGitleaks)) { Fail 'scripts/lib/devenv.ps1' "gitleaks-Pin '$pinGitleaks' != ci.yml '$ciGitleaks' -- Pins synchron halten." }
    if ($pinSquawk   -and $ciSquawk   -and ($pinSquawk   -ne $ciSquawk))   { Fail 'scripts/lib/devenv.ps1' "squawk-Pin '$pinSquawk' != ci.yml 'v$ciSquawk' -- Pins synchron halten." }
    if ($pinHugo     -and $siteHugo   -and ($pinHugo     -ne $siteHugo))   { Fail 'scripts/lib/devenv.ps1' "hugo-Pin '$pinHugo' != build_site.ps1 '$siteHugo' -- Pins synchron halten." }

    # CONTRIBUTING.md-Copy-paste-Download-Befehle: jedes gepinnte Download-Artefakt
    # == der Pin aus devenv.ps1 (alle Vorkommen, ein vergessener Teil-Bump faellt auf; Fail bei 0 = Extraktion tot).
    $contribPath = Join-Path $RepoRoot 'CONTRIBUTING.md'
    if (-not (Test-Path $contribPath)) { Fail 'CONTRIBUTING.md' 'CONTRIBUTING.md fehlt -- Check-11-Copy-paste-Pin-Abgleich nicht moeglich.' }
    else {
        $contribText = [System.IO.File]::ReadAllText($contribPath)
        function Assert-DocPins([string]$Text, [string]$Rx, [string]$Pin, [string]$What, [string]$File = 'CONTRIBUTING.md') {
            if (-not $Pin) { return }   # SoT-Extraktion oben schon gefailt
            $ms = [regex]::Matches($Text, $Rx)
            if ($ms.Count -eq 0) { Fail $File "Check 11: $What (Regex '$Rx') traf nichts -- Download-Befehl umgeschrieben?"; return }
            foreach ($mm in $ms) { if ($mm.Groups[1].Value -ne $Pin) { Fail $File "$What '$($mm.Groups[1].Value)' != Pin '$Pin' (scripts/lib/devenv.ps1) -- Download-Befehl nachziehen." } }
        }
        Assert-DocPins $contribText 'gitleaks_([0-9][0-9.]+)_windows'          $pinGitleaks 'CONTRIBUTING gitleaks-Download'
        Assert-DocPins $contribText 'squawk/releases/download/v([0-9][0-9.]+)' $pinSquawk   'CONTRIBUTING squawk-Download'
        Assert-DocPins $contribText 'hugo_([0-9][0-9.]+)_windows'             $pinHugo     'CONTRIBUTING hugo-Download'
        $pinPwshMin = Get-Pin $libText "pwsh_min\s*=\s*'([0-9]+\.[0-9]+)\."       'devenv.ps1 pwsh_min-Pin'
        $pinPwsh    = Get-Pin $libText "pwsh_install\s*=\s*'([0-9][0-9.]+)'"      'devenv.ps1 pwsh_install-Pin'
        Assert-DocPins $contribText 'Microsoft\.PowerShell -e --version ([0-9]+\.[0-9]+\.[0-9]+)\.0 --installer-type wix' $pinPwsh 'CONTRIBUTING PowerShell-Installationsbefehl'
        # setup.cmd laeuft vor jeder PowerShell und traegt beide Werte selbst.
        $setupCmd = Join-Path $RepoRoot 'setup.cmd'
        $setupText = if (Test-Path $setupCmd) { [System.IO.File]::ReadAllText($setupCmd) } else { '' }
        Assert-DocPins $setupText 'Microsoft\.PowerShell -e --version ([0-9]+\.[0-9]+\.[0-9]+)\.0 --installer-type wix' $pinPwsh 'setup.cmd PowerShell-Installationsbefehl' 'setup.cmd'
        Assert-DocPins $setupText "-lt \[version\]'([0-9]+\.[0-9]+)'" $pinPwshMin 'setup.cmd PowerShell-Mindestversion' 'setup.cmd'
        # Dieselbe Mindest-Version in beiden Einstiegs-Dokus (AGENTS.md verweist fuer den Befehl auf CONTRIBUTING).
        $agentsPath = Join-Path $RepoRoot 'AGENTS.md'
        $entryText = $contribText + $(if (Test-Path $agentsPath) { [System.IO.File]::ReadAllText($agentsPath) } else { '' })
        Assert-DocPins $entryText 'PowerShell ([0-9]+\.[0-9]+) or newer' $pinPwshMin 'PowerShell-Mindestversion (CONTRIBUTING/AGENTS)'
    }
}

# ---------------------------------------------------------------
# 11b) Laufzeit-Pins (n8n / PostgreSQL / Node.js): Quelle = die Defaults in provisioning/provision.sh; Umfang, Muster
#      und Ausnahmen stehen im Kopf von scripts/lib/version_pins.ps1.
# ---------------------------------------------------------------
. (Join-Path $RepoRoot 'scripts\lib\version_pins.ps1')
try { foreach ($issue in (Get-VersionPinIssues $RepoRoot)) { Fail 'Check 11b' $issue } }
catch { Fail 'Check 11b' $_.Exception.Message }

# ---------------------------------------------------------------
Write-Host ""
if ($fails -eq 0) { Write-Host "doc_lint: alles konsistent (0 Fails)." -ForegroundColor Green }
else              { Write-Host "doc_lint: $fails Drift-Befund(e) -- Doku gegen den Datei-Bestand abgleichen." -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
