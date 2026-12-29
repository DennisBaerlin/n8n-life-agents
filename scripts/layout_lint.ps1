#Requires -Version 7.6
# layout_lint.ps1 -- Repo-Layout-/Struktur-Lint (hartes Commit-Gate). Haelt die Repo-Struktur als
# Invariante. git-ls-files-basiert, also unabhaengig vom Platten-Zustand (transiente Agent-Worktrees
# unter .claude/** und gitignorte .local/** sind nicht getrackt und damit ausgeschlossen).
# Aufruf: .\scripts\layout_lint.ps1 [-Verbose] [-Baseline]   (-Baseline druckt das L4-Allowlist-Geruest)
#         .\scripts\layout_lint.ps1 -MojibakeFile a.md,b.sql   (nur L8 auf diesen Dateien; Test: scripts/dev/layout_lint_test.ps1)
#         .\scripts\layout_lint.ps1 -Staged                    (Commit-Hook: L4/L8 nur auf gestagten Dateien, Struktur L1-L3/L5-L7/L9 baumweit;
#                                                               ohne gestagte Dateien voller Lauf; -Files a.md,b.sql nennt die Dateien selbst)
#
# Neun Checks (jeder mit synthetischen Selbst-Asserts vor dem Scan, unbedingt; stirbt
# die Extraktion/Praedikat-Logik still, wird das Lint hart rot statt leise gruen):
#   L1 Top-Level-Allowlist: jeder getrackte Root-Eintrag (Dir bzw. Datei) steht in der In-Skript-Allowlist
#      -> re-committetes db/ o.ae. failt hart.
#   L2 Paket-Contract: je packages/<pkg>/ sind manifest.json + CLAUDE.md + build/ + workflows/ Pflicht
#      (command_lint/config_test ueberspringen manifest-lose Pakete sonst still); im Dienst kern (Manifest "runtime": "kern")
#      kern/ statt build/ + workflows/, bei core dazu genau die Ablaeufe aus doubleForm (Ausnahmeliste), jeder als Def und als JSON;
#      Subdirs subset {db,build,contexts,seed,workflows,onboarding,locales,kern} (kern = Agenten, Werkzeuge und Zeitplaene fuer den
#      Dienst provisioning/kern; Paket-Code wie build/); direkt unter dem Paket nur
#      manifest.json/CLAUDE.md; direkt unter packages/ nur CLAUDE.md.
#   L3 Tests-Contract: alles unter tests/ matcht tests/(db|agent)/(<pkg>|cross)/... | util/ | fixtures/ | wizard/ | backup/ | install/ |
#      mock_*/ | CLAUDE.md. Die <pkg>-Alternation kommt zur Laufzeit aus L2 (keine Namensliste).
#   L4 Retired-Roots-Ratchet: verbotene Root-Tokens db//n8n/ in getrackten Textdateien (negative Lookbehind
#      INKL. @ -> kein FP auf @n8n/n8n-nodes-langchain; + ^/(db|n8n)/-Alternative fuer CODEOWNERS). Scope
#      deny-basiert (git ls-files minus generierte + Flyway-V-Migrations-Klassen). Zweistufige Suppression:
#      (a) 'lint-ignore' in der Zeile (Bestandsmechanik, fuer deliberate Meta-/Enforcement-Doku-Zeilen);
#      (b) scripts/build/retired_paths_allowlist.json (Ratchet nach core_literal-Muster: exakt
#      Found==Allowlist je (Datei, Token), Neues=FAIL, entferntes=count-schrumpfen, Orphan=FAIL).
#      -Baseline druckt das Allowlist-Geruest.
#   L5 CLAUDE.md-Titel-Konvention: Zeile 1 jeder Sub-CLAUDE.md traegt "(... beim Arbeiten in `<realer Pfad>/`)"
#      (Root-CLAUDE.md ausgenommen: always-loaded, kein verzeichnisgebundener Auto-Load). Das Laengen-Gate
#      jeder CLAUDE.md steht in doc_lint Check 9.
#   L6 (nur Haelfte 2) Pathspec-Listen-Check: die slashlosen Mirror-/Archiv-Listen (release.yml
#      git-archive-Pathspec, provision.sh install_cli-Mirror, $ReleasePathspec) -- jedes
#      Listen-Token loest als getracktes Root-Artefakt auf oder ist ein bekanntes Release-Artefakt
#      (VERSION). Ein Root-Eintrag ausserhalb der Listen bricht Release-Archiv bzw. Mirror. Extraktion 0 Treffer = FAIL
#      (Zeile verschoben/reformatiert = totes Gate). Dazu traegt die Pathspec in release.yml dieselben Tokens wie
#      $ReleasePathspec (scripts/lib/release_images.ps1).
#      Haelfte 1 (jeder .pre-commit-config-files:-Filter matcht >=1 Pfad) laeuft ueber die prek-nativen
#      repo:meta-Hooks check-hooks-apply + check-useless-excludes, nicht hier.
#   L7 (SOLLTE) SQL-Selbst-/Tests-Header: jeder Repo-Pfad-Token im fuehrenden Kommentar-Block einer
#      tests/db/**- oder packages/*/db/**-SQL existiert (verschobene Datei -> alter Self-Header-Pfad ist
#      weg -> Fail); ein Token mit dem eigenen Dateinamen muss dem realen Pfad gleichen.
#   L8 Kein Mojibake in getrackten Textdateien (git ls-files --eol ohne -text, auch generierter Output: er erbt den Fehler
#      der Quelle): typische Folgen von UTF-8, das als Windows-1252/Latin-1 gelesen und wieder gespeichert wurde -- Ã vor einem
#      Zeichen aus 0x80-0xBF bzw. dessen 1252-Abbild (ü -> Ã+¼), â€ + Folgezeichen, Â vor 0xA0-0xBF. Die Muster stehen als
#      \u-Escapes im Regex, damit diese Datei selbst sauber bleibt. Ausnahme nur mit Grund in $L8Allow (Pfad -> Grund).
#   L9 Werkzeug-Liste: provides.tools im Manifest und die Dateien packages/<pkg>/build/workflows/tools/*.ps1 nennen dieselben
#      Werkzeuge. Eines nur im Manifest wird nie gebaut; eines nur als Datei kennen Katalog und Paket-Vertrag nicht.
#      Im Dienst kern: jedes Werkzeug des Manifests hat packages/<pkg>/kern/tools/<name>.ts. Die Gegenrichtung prueft
#      provisioning/kern/test/coverage.test.ts, denn Lese-Werkzeuge stehen dort nicht im Manifest.
#      Ausnahmen mit Grund in $L9Allow ('<pkg>|manifest|<name>' bzw. '<pkg>|file|<name>'); ein Eintrag ohne Anlass ist ein Fehler.
#
# Erweitern der L1/L2/L3-Allowlists oder des L4-Ban-Sets = bewusster reviewter Edit der In-Skript-Arrays
# (+ Begruendung), nie ad-hoc -> docs/reference/packages.md *Struktur-Invariante*.
# Exit-Code = Anzahl Fehler (-Baseline: 0). Kein LLM, kein Netz, kein Substrat.
param([switch]$Baseline, [string[]]$MojibakeFile, [string[]]$Files, [switch]$Staged, [switch]$Verbose)

# -Staged (Commit-Hook) bzw. -Files <rel,..>: die Inhaltsregeln je Datei (L4 Retired-Roots-Token, L8 Mojibake) laufen nur auf den
# gestagten bzw. genannten Dateien; die Strukturregeln (L1-L3, L5-L7, L9) bleiben baumweit. Ohne gestagte Dateien (CI-Checkout, prek --all-files
# auf sauberem Baum), ohne Schalter und im pre-push-Hook laeuft alles. Wird die L4-Allowlist selbst gestagt, laeuft L4 voll (ihre Zaehler
# lassen sich nur gegen den ganzen Baum pruefen).
if ($Staged -and -not $Files) {
    $RepoForStaged = git -C $PSScriptRoot rev-parse --show-toplevel
    $Files = @(git -C $RepoForStaged -c core.quotepath=false diff --cached --name-only --diff-filter=ACMR)
}
$script:FileScope = $null
if ($Files) {
    $script:FileScope = @{}
    foreach ($f in @($Files | ForEach-Object { $_ -split ',' } | Where-Object { $_ })) { $script:FileScope[($f -replace '\\', '/')] = $true }
}
function Test-InFileScope([string]$rel) { return ($null -eq $script:FileScope) -or $script:FileScope.ContainsKey($rel) }
$script:L4Full = ($null -eq $script:FileScope) -or $script:FileScope.ContainsKey('scripts/build/retired_paths_allowlist.json')
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

# --- Konfig-Sets (In-Skript = bewusster Review-Diff bei Erweiterung; docs/reference/packages.md *Struktur-Invariante*) ---
$L1Dirs  = @('.claude', '.github', 'config', 'docs', 'packages', 'provisioning', 'scripts', 'tests')
$L1Files = @('.editorconfig', '.env.example', '.gitattributes', '.gitignore', '.pre-commit-config.yaml', '.worktreeinclude',
             'AGENTS.md', 'CLAUDE.md', 'CONTRIBUTING.md', 'LICENSE', 'README.md', 'SECURITY.md', 'setup.cmd')
$L2Subdirs     = @('db', 'build', 'contexts', 'seed', 'workflows', 'onboarding', 'locales', 'kern')
$L2Required    = @('manifest.json', 'CLAUDE.md', 'build', 'workflows')   # je Paket Pflicht
$L2KernRequired = @('manifest.json', 'CLAUDE.md', 'kern')                # dasselbe fuer ein Paket im Dienst kern
$L2DirectFiles = @('manifest.json', 'CLAUDE.md')                         # einzige direkt-im-Paket erlaubten Dateien
$L6Generated   = @('VERSION')   # Release-Zeit-Artefakt, nicht getrackt (provision.sh install_cli-Mirror)
$placeholderRx = '[<>{}\*\$\s]|http|\.\.\.'
$L4Rx  = [regex]'((?<![\w./@-])(?:db|n8n)/)|(^/(?:db|n8n)/)'
# L8: Abbild der Bytes 0x80-0x9F in Windows-1252 (in Latin-1 bleiben sie Steuerzeichen U+0080-U+009F, die der Bereich mit abdeckt).
$L8Cp1252 = '\u20AC\u201A\u0192\u201E\u2026\u2020\u2021\u02C6\u2030\u0160\u2039\u0152\u017D\u2018\u2019\u201C\u201D\u2022\u2013\u2014\u02DC\u2122\u0161\u203A\u0153\u017E\u0178'
$L8Rx = [regex]('\u00C3[\u0080-\u00BF' + $L8Cp1252 + ']|\u00E2[\u20AC\u0080][\u0080-\u00BF' + $L8Cp1252 + ']|\u00C2[\u00A0-\u00BF]')
. (Join-Path $PSScriptRoot 'lib\lint_allowlist.ps1')   # Ausnahmelisten aus scripts/build/<lint>_allowlist.json
$L8Allow = Get-LintAllowMap 'layout_lint' 'L8Allow'   # 'pfad' = 'Grund' (z. B. Testdaten fuer genau diesen Fehler)
$L9Allow = Get-LintAllowMap 'layout_lint' 'L9Allow'
$DoubleForm = Get-LintAllowNames 'layout_lint' 'doubleForm'   # Ablaeufe von core, die bis zum Ende von n8n bleiben (auch contract_lint 19)
# L9: Abweichungen eines Pakets als Schluessel '<pkg>|manifest|<name>' (nur im Manifest) bzw. '<pkg>|file|<name>' (nur als Datei).
function Get-L9Gaps([string]$Pkg, [string[]]$Declared, [string[]]$Defs) {
    @($Declared | Where-Object { $Defs -cnotcontains $_ } | ForEach-Object { "$Pkg|manifest|$_" }) +
    @($Defs | Where-Object { $Declared -cnotcontains $_ } | ForEach-Object { "$Pkg|file|$_" })
}
$L7PathRx = [regex]'(?:packages/[^/\s<>]+/db|tests/db/[a-z]+|tests/(?:util|fixtures))/[A-Za-z0-9_./-]+\.(?:sql|md|json)'

function Test-L1TopLevel([string]$rel) {
    if ($rel -match '/') { return ($script:L1Dirs -contains (($rel -split '/', 2)[0])) }
    return ($script:L1Files -contains $rel)
}
function Test-L2Path([string]$rel) {
    $parts = $rel -split '/'
    if ($parts.Count -eq 2) { return ($parts[1] -eq 'CLAUDE.md') }                  # packages/<datei>
    if ($parts.Count -eq 3) { return ($script:L2DirectFiles -contains $parts[2]) }  # packages/<pkg>/<datei>
    return ($script:L2Subdirs -contains $parts[2])                                  # packages/<pkg>/<subdir>/...
}
function Test-L3Path([string]$rel, $pkgSet) {
    $parts = $rel -split '/'
    if ($parts.Count -eq 2) { return ($parts[1] -eq 'CLAUDE.md') }                  # tests/CLAUDE.md
    $top = $parts[1]
    if ($top -eq 'db' -or $top -eq 'agent') {
        if ($parts.Count -lt 4) { return $false }                                   # muss paket-/cross-bucketed sein
        return ($pkgSet -contains $parts[2]) -or ($parts[2] -eq 'cross')
    }
    # wizard/ = Gratis-Tests des Einrichtungs-Wizards (provisioning/wizard, node --test): Installer-Baustein, kein Paket
    # backup/ = Fall-Runner fuer `lifeagents backup` gegen das echte PostgreSQL des Substrats (kein Mock, kein Paket)
    # install/ = Klicktest und Debian-VM-Lauf des Linux-Einstiegs (CI linux-setup-debian.yml, braucht KVM/Browser, kein Substrat)
    # cards/ = Gratis-Tests des Bild-Malers (provisioning/card_renderer, node --test): Dienst-Baustein, kein Paket
    if ($top -eq 'util' -or $top -eq 'fixtures' -or $top -eq 'wizard' -or $top -eq 'backup' -or $top -eq 'install' -or $top -eq 'cards') { return $true }
    if ($top -like 'mock_*') { return $true }
    return $false
}
function Get-L4Token([string]$val) { if ($val -match 'n8n') { return 'n8n/' } else { return 'db/' } }
# Tokens einer Zeile (leer, wenn 'lint-ignore' in der Zeile = Stage-1-Suppression). Als Funktion,
# damit der Scan UND der Selbst-Assert dieselbe Logik teilen (die lint-ignore-Wirkung ist so testbar).
function Get-L4LineTokens([string]$line) {
    if ($line -match 'lint-ignore') { return @() }
    return @($script:L4Rx.Matches($line) | ForEach-Object { Get-L4Token $_.Value })
}
function Test-L4Skip([string]$rel) {
    if ($rel -match '/migrations/V[0-9]+__') { return $true }                        # eingefrorene Flyway-V-Migrationen
    if ($rel -eq 'docs/fn_catalog.md') { return $true }                              # generiert (gen_fn_catalog)
    if ($rel -match '^docs/site/') { return $true }                                  # Showcase-Site: public/ generiert (build_site.ps1 -Verify), Quellen = Nutzer-Prosa
    if ($rel -match '^packages/[^/]+/seed/capabilities_catalog') { return $true }    # generiert (build.ps1 -VerifyCatalog)
    if ($rel -match '^packages/[^/]+/workflows/.*\.json$') { return $true }          # generiert (build.ps1)
    if ($rel -eq 'scripts/layout_lint.ps1') { return $true }                         # self (eigenes Regex/Beispiele)
    if ($rel -eq 'scripts/build/retired_paths_allowlist.json') { return $true }      # die Allowlist-Daten selbst
    return $false
}
# L6-Sites: file + per-Zeile-Extraktions-Regex + Token-Split ('ws' = Whitespace; 'psarray' = 'a','b')
$L6Sites = @(
    @{ file = '.github/workflows/release.yml';      rx = '^\s*HEAD\s+(.+)$';                 split = 'ws' },
    @{ file = 'provisioning/provision.sh';          rx = 'for\s+d\s+in\s+(.+?);\s*do';       split = 'ws' },
    @{ file = 'scripts/lib/release_images.ps1';     rx = '^\$ReleasePathspec\s*=\s*@\((.+?)\)'; split = 'psarray' }
)
function Get-L6Tokens([string]$group, [string]$split) {
    if ($split -eq 'psarray') { return @([regex]::Matches($group, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value }) }
    return @(($group.Trim() -split '\s+') | Where-Object { $_ })
}
function Get-LeadingCommentTokens([string[]]$Lines) {
    $toks = New-Object System.Collections.Generic.List[string]
    foreach ($l in $Lines) {
        if ($l -match '^\s*$') { continue }                                          # Leerzeile im Header-Block: ueberspringen, nicht abbrechen
        if ($l -notmatch '^\s*--') { break }                                         # erst ein echtes Code-Statement (CREATE ...) beendet den Header-Block
        foreach ($mm in $script:L7PathRx.Matches($l)) {
            if ($mm.Value -notmatch $script:placeholderRx) { $toks.Add($mm.Value) }
        }
    }
    return $toks
}

# =====================================================================================================
# Selbst-Asserts: synthetische Fixtures je Check vor dem Scan (unbedingt, kein Schalter)
# =====================================================================================================
$st = 0
# L1
if (-not (Test-L1TopLevel 'packages/x/y.ps1')) { $st++ }
if (-not (Test-L1TopLevel 'README.md'))        { $st++ }
if (Test-L1TopLevel 'db/x.sql')                { $st++ }
if (Test-L1TopLevel 'evil.md')                 { $st++ }
# L2
if (-not (Test-L2Path 'packages/CLAUDE.md'))              { $st++ }
if (-not (Test-L2Path 'packages/core/manifest.json'))     { $st++ }
if (-not (Test-L2Path 'packages/core/build/x.ps1'))       { $st++ }
if (-not (Test-L2Path 'packages/core/db/migrations/x.sql')) { $st++ }
if (Test-L2Path 'packages/core/stray.txt')                { $st++ }   # direkte Fremd-Datei
if (-not (Test-L2Path 'packages/core/kern/tools/x.ts')) { $st++ }
if (Test-L2Path 'packages/core/kernel/x.ts')               { $st++ }   # nur genau kern/, kein Ordner mit gleichem Anfang
if (Test-L2Path 'packages/core/badsub/x.ps1')             { $st++ }   # Fremd-Subdir
if (Test-L2Path 'packages/evil.md')                       { $st++ }   # Fremd-Datei direkt unter packages/
# L3
if (-not (Test-L3Path 'tests/db/core/x.sql' @('core')))       { $st++ }
if (-not (Test-L3Path 'tests/agent/cross/y.json' @('core')))  { $st++ }
if (-not (Test-L3Path 'tests/util/z.sql' @('core')))          { $st++ }
if (-not (Test-L3Path 'tests/mock_llm/s.js' @('core')))       { $st++ }
if (-not (Test-L3Path 'tests/wizard/a.test.js' @('core')))    { $st++ }
if (-not (Test-L3Path 'tests/install/debian_vm.sh' @('core')))    { $st++ }
if (-not (Test-L3Path 'tests/CLAUDE.md' @('core')))           { $st++ }
if (Test-L3Path 'tests/db/bogus/x.sql' @('core'))             { $st++ }   # unbekanntes Bucket
if (Test-L3Path 'tests/random/x.txt' @('core'))               { $st++ }   # unbekannter Top-Ordner
if (Test-L3Path 'tests/db/x.sql' @('core'))                   { $st++ }   # nicht paket-bucketed
# L4
if ($L4Rx.IsMatch('packages/core/db/x'))   { $st++ }   # innerhalb Pfad -> kein Treffer
if ($L4Rx.IsMatch('@n8n/n8n-nodes'))       { $st++ }   # @-praefixt -> kein Treffer
if ($L4Rx.IsMatch('foo-db/bar'))           { $st++ }   # bindestrich-praefixt -> kein Treffer
if (-not $L4Rx.IsMatch('vgl. `db/`'))      { $st++ }   # backtick-gequotet -> Treffer
if (-not $L4Rx.IsMatch('laeuft n8n/foo'))  { $st++ }   # freistehend -> Treffer
if (-not $L4Rx.IsMatch('/db/migrations @x')) { $st++ } # CODEOWNERS-Form (Zeilenanfang) -> Treffer
if ((Get-L4Token 'n8n/') -ne 'n8n/')       { $st++ }
if ((Get-L4Token 'db/')  -ne 'db/')        { $st++ }
if ((Get-L4LineTokens 'vgl. `db/` und n8n/foo').Count -ne 2)    { $st++ }   # zwei Tokens je Zeile
if ((Get-L4LineTokens 'vgl. `db/` -- lint-ignore').Count -ne 0) { $st++ }   # lint-ignore -> Zeile uebersprungen
if ((Get-L4LineTokens 'packages/core/db/x').Count -ne 0)        { $st++ }   # innerhalb Pfad -> nichts
# L5 (Titel-Substring, ASCII-Teil)
if (('# Scripts (laedt beim Arbeiten in `scripts/`)').IndexOf('beim Arbeiten in `scripts/`') -lt 0) { $st++ }
if (('# Ohne Titelmarker').IndexOf('beim Arbeiten in `scripts/`') -ge 0) { $st++ }
# L6
$st6a = Get-L6Tokens ((([regex]'^\s*HEAD\s+(.+)$').Match('            HEAD provisioning packages .gitattributes')).Groups[1].Value) 'ws'
if (($st6a -join ',') -ne 'provisioning,packages,.gitattributes') { $st++ }
$st6b = Get-L6Tokens ((([regex]'foreach\s*\(\s*\$d\s+in\s+(.+?)\)').Match("foreach (`$d in 'provisioning','packages') {")).Groups[1].Value) 'psarray'
if (($st6b -join ',') -ne 'provisioning,packages') { $st++ }
$st6c = Get-L6Tokens ((([regex]'for\s+d\s+in\s+(.+?);\s*do').Match('  for d in provisioning packages VERSION; do')).Groups[1].Value) 'ws'
if (($st6c -join ',') -ne 'provisioning,packages,VERSION') { $st++ }
# L7
$st7 = Get-LeadingCommentTokens @('-- packages/finance/db/migrations/R__fn_x.sql',
                                  '',                                                # Leerzeile mitten im Header -> NICHT abbrechen (sonst wird der Tests:-Token verpasst)
                                  '--   Tests: tests/db/finance/test_fn_x.sql',
                                  '-- siehe packages/<pkg>/db/migrations/R__x.sql (Platzhalter)',
                                  'CREATE FUNCTION finance.fn_x() ...')
if ($st7.Count -ne 2) { $st++ }   # 2 echte Pfade trotz Leerzeile; Platzhalter (<pkg>) verworfen; Break erst an CREATE
# L8 (Proben per [char], damit die Datei selbst kein Mojibake enthaelt)
if (-not $L8Rx.IsMatch('d' + [char]0xC3 + [char]0xBC + 'rfen'))       { $st++ }   # ue als Ã+¼
if (-not $L8Rx.IsMatch('x' + [char]0xC3 + [char]0x201E))              { $st++ }   # Ae, 1252-Abbild von 0x84
if (-not $L8Rx.IsMatch([string][char]0xE2 + [char]0x20AC + [char]0x201C)) { $st++ }   # typografisches Anfuehrungszeichen
if (-not $L8Rx.IsMatch('1' + [char]0xC2 + [char]0xB0 + 'C'))         { $st++ }   # Grad-Zeichen mit Â davor
if ($L8Rx.IsMatch('d' + [char]0xFC + 'rfen, Gr' + [char]0xF6 + [char]0xDF + 'e, 5 ' + [char]0x20AC)) { $st++ }   # echte Umlaute, Euro
if ($L8Rx.IsMatch('S' + [char]0xC3 + 'O Paulo, ' + [char]0xC2 + '-Taste'))  { $st++ }   # Ã/Â vor normalen Zeichen
# L9
if ((@(Get-L9Gaps 'p' @('a', 'b') @('b', 'c')) -join ',') -cne 'p|manifest|a,p|file|c') { $st++ }
if (@(Get-L9Gaps 'p' @('a') @('a')).Count -ne 0)                                      { $st++ }
if (@(Get-L9Gaps 'p' @() @()).Count -ne 0)                                            { $st++ }
if ($st -gt 0) {
    Fail "Selbst-Assert fehlgeschlagen ($st) -- Praedikat-/Extraktions-Logik defekt, Scan abgebrochen."
    Write-Host "layout_lint: $fails Fehler (Selbst-Assert)." -ForegroundColor Red
    exit ([Math]::Min($fails, 255))
}

# L8 Dateizeilen mit Mojibake: Liste "pfad:zeile".
function Get-L8Hits([string]$rel, [string]$full) {
    $i = 0
    foreach ($line in [System.IO.File]::ReadAllLines($full, $script:u8)) { $i++; if ($script:L8Rx.IsMatch($line)) { "${rel}:$i" } }
}
if ($MojibakeFile) {
    foreach ($f in @($MojibakeFile | ForEach-Object { $_ -split ',' } | Where-Object { $_ })) {
        foreach ($h in (Get-L8Hits $f $f)) { Fail "L8: Mojibake in $h" }
    }
    exit ([Math]::Min($fails, 255))
}

# =====================================================================================================
# Getrackte Datei-Liste + Paketnamen (L2/L3-Alternation zur Laufzeit)
# =====================================================================================================
$tracked = @(git -C $RepoRoot ls-files)
if ($LASTEXITCODE -ne 0) { Write-Host "  [FAIL] layout_lint: git ls-files nicht lesbar (Exit $LASTEXITCODE); ohne Dateiliste keine Pruefung." -ForegroundColor Red; exit 1 }
$pkgNames = @($tracked | Where-Object { $_ -match '^packages/[^/]+/' } | ForEach-Object { ($_ -split '/')[1] } | Sort-Object -Unique)

# =====================================================================================================
# L4 zuerst berechnen (fuer -Baseline und Ratchet-Vergleich): Found je (relfile|token) -> count
# =====================================================================================================
$found = @{}
foreach ($rel in $tracked) {
    if (Test-L4Skip $rel) { continue }
    if (-not $script:L4Full -and -not (Test-InFileScope $rel)) { continue }
    $full = Join-Path $RepoRoot ($rel -replace '/', '\')
    if (-not (Test-Path $full)) { continue }
    foreach ($line in [System.IO.File]::ReadAllLines($full, $u8)) {
        foreach ($tok in (Get-L4LineTokens $line)) {
            $key = "$rel|$tok"
            if ($found.ContainsKey($key)) { $found[$key]++ } else { $found[$key] = 1 }
        }
    }
}
if ($Baseline) {
    $entries = foreach ($k in ($found.Keys | Sort-Object)) {
        $p = $k -split '\|', 2
        [ordered]@{ file = $p[0]; token = $p[1]; count = $found[$k]; reason = 'TODO' }
    }
    [ordered]@{ _comment = 'Baseline -- Begruendung je Eintrag eintragen (retired-note|package-relative|prose-FP).'; allow = @($entries) } |
        ConvertTo-Json -Depth 6
    exit 0
}

# =====================================================================================================
# L1 -- Top-Level-Allowlist
# =====================================================================================================
foreach ($rel in $tracked) {
    if (-not (Test-L1TopLevel $rel)) {
        $seg = if ($rel -match '/') { (($rel -split '/', 2)[0]) + '/' } else { $rel }
        Fail "L1: Top-Level-Eintrag nicht in der Allowlist: '$seg' (aus $rel) -- Struktur-Invariante; Array in layout_lint.ps1 bewusst erweitern ODER Datei umziehen."
    }
}

# =====================================================================================================
# L2 -- Paket-Contract
# =====================================================================================================
$manifests = @{}   # fehlendes Manifest: Eintrag $null
foreach ($pkg in $pkgNames) {
    $mfPath = Join-Path $RepoRoot 'packages' $pkg 'manifest.json'
    if (Test-Path -LiteralPath $mfPath) { $manifests[$pkg] = [System.IO.File]::ReadAllText($mfPath, $u8) | ConvertFrom-Json }
}
function Test-InKern([string]$Pkg) { return ([string]$script:manifests[$Pkg].runtime -ceq 'kern') }
$trackedSet = New-Object System.Collections.Generic.HashSet[string]
foreach ($t in $tracked) { [void]$trackedSet.Add($t) }
foreach ($pkg in $pkgNames) {
    $inKern = Test-InKern $pkg
    if ($inKern) {
        $stays = @(if ($pkg -ceq 'core') { $DoubleForm })
        foreach ($form in @(@('workflows', '[A-Za-z0-9]+-(.+)\.json'), @('build/workflows', '([^/]+)\.ps1'))) {
            $dir = "packages/$pkg/$($form[0])/"
            $have = @(foreach ($rel in @($tracked -clike "$dir*")) {
                $name = if ($rel.Substring($dir.Length) -cmatch "^$($form[1])$") { $Matches[1] }
                if ($stays -ccontains $name) { $name } else { Fail "L2: $rel -- $pkg laeuft im Dienst kern: alte Fassung loeschen (Tombstone in retired_workflows)." }
            })
            foreach ($n in @($stays | Where-Object { $have -cnotcontains $_ })) { Fail "L2: $dir fehlt '$n' aus doubleForm (scripts/build/layout_lint_allowlist.json)." }
        }
    }
    foreach ($req in $(if ($inKern) { $L2KernRequired } else { $L2Required })) {
        if ($req -eq 'manifest.json' -or $req -eq 'CLAUDE.md') {
            if (-not $trackedSet.Contains("packages/$pkg/$req")) {
                Fail "L2: packages/$pkg/ fehlt Pflicht-Datei '$req' (Fail-Open-Luecke: manifest-lose Pakete werden von command_lint/config_test still uebersprungen)."
            }
        } else {
            if (-not ($tracked | Where-Object { $_ -like "packages/$pkg/$req/*" } | Select-Object -First 1)) {
                Fail "L2: packages/$pkg/ fehlt Pflicht-Verzeichnis '$req/'."
            }
        }
    }
}
foreach ($rel in ($tracked | Where-Object { $_ -like 'packages/*' })) {
    if (-not (Test-L2Path $rel)) {
        Fail "L2: Paket-Pfad verletzt den Contract: '$rel' (erlaubt: packages/CLAUDE.md; je Paket manifest.json/CLAUDE.md + Subdirs {$($L2Subdirs -join ',')})."
    }
}

# =====================================================================================================
# L3 -- Tests-Contract
# =====================================================================================================
foreach ($rel in ($tracked | Where-Object { $_ -like 'tests/*' })) {
    if (-not (Test-L3Path $rel $pkgNames)) {
        Fail "L3: Tests-Pfad verletzt den Contract: '$rel' (erlaubt: tests/(db|agent)/(<pkg>|cross)/... | util/ | fixtures/ | wizard/ | backup/ | install/ | mock_*/ | CLAUDE.md)."
    }
}

# =====================================================================================================
# L4 -- Retired-Roots-Ratchet: Found <-> retired_paths_allowlist.json (exakt je (Datei, Token))
# =====================================================================================================
$alPath = Join-Path $RepoRoot 'scripts\build\retired_paths_allowlist.json'
if (-not (Test-Path $alPath)) {
    Fail "L4: Allowlist fehlt: $alPath (mit -Baseline erzeugen + Begruendungen eintragen)."
} else {
    $al = [System.IO.File]::ReadAllText($alPath, $u8) | ConvertFrom-Json
    $allow = @{}
    foreach ($e in $al.allow) {
        $key = "$([string]$e.file)|$([string]$e.token)"
        if ([string]::IsNullOrWhiteSpace([string]$e.reason)) { Fail "L4-allowlist: Eintrag '$key' ohne reason (jede Ausnahme braucht eine Begruendung)." }
        if ($allow.ContainsKey($key)) { Fail "L4-allowlist: doppelter Eintrag '$key'."; continue }
        $allow[$key] = [int]$e.count
    }
    foreach ($key in ($found.Keys | Sort-Object)) {
        $p = $key -split '\|', 2
        if (-not $allow.ContainsKey($key)) {
            Fail "L4: NEUES Retired-Root-Token '$($p[1])' in $($p[0]) ($($found[$key])x) -- Root db//n8n/ ist verboten; umschreiben, 'lint-ignore' setzen ODER mit Begruendung in scripts/build/retired_paths_allowlist.json."
        } elseif ($allow[$key] -ne $found[$key]) {
            Fail "L4: Anzahl '$($p[1])' in $($p[0]): gefunden $($found[$key]), Allowlist $($allow[$key]) -- Allowlist-count anpassen (bei Entfernung schrumpfen)."
        }
    }
    foreach ($key in ($allow.Keys | Sort-Object)) {
        if (-not $found.ContainsKey($key)) {
            $p = $key -split '\|', 2
            # Dateibegrenzter Lauf: Eintraege fremder, nicht uebergebener Dateien bleiben unberuehrt (der volle Lauf prueft sie).
            if (-not $script:L4Full -and -not (Test-InFileScope $p[0]) -and (Test-Path -LiteralPath (Join-Path $RepoRoot ($p[0] -replace '/', '\')))) { continue }
            Fail "L4: allowlist-ORPHAN '$($p[1])' in $($p[0]) -- Token nicht (mehr) vorhanden, Eintrag entfernen (Ratchet schrumpft)."
        }
    }
}

# =====================================================================================================
# L5 -- CLAUDE.md-Titel-Konvention (Sub-CLAUDE.mds; Root ausgenommen; Laengen-Gate = doc_lint Check 9)
# =====================================================================================================
foreach ($rel in ($tracked | Where-Object { $_ -match '(^|/)CLAUDE\.md$' -and $_ -ne 'CLAUDE.md' })) {
    $full  = Join-Path $RepoRoot ($rel -replace '/', '\')
    $lines = [System.IO.File]::ReadAllLines($full, $u8)
    $dir   = ($rel -replace '/CLAUDE\.md$', '')
    $needle = 'beim Arbeiten in `' + $dir + '/`'
    if ($lines.Count -eq 0 -or $lines[0].IndexOf($needle) -lt 0) {
        Fail "L5: $rel Zeile 1 traegt nicht die Titel-Konvention '(... beim Arbeiten in ``$dir/``)' -- verzeichnisgebundener Auto-Load-Hinweis fehlt/driftet."
    }
}

# =====================================================================================================
# L6 (Haelfte 2) -- Pathspec-/Mirror-Listen: jedes Token = getracktes Root-Artefakt oder Release-Artefakt
# =====================================================================================================
foreach ($site in $L6Sites) {
    $path = Join-Path $RepoRoot ($site.file -replace '/', '\')
    if (-not (Test-Path $path)) { Fail "L6: Pathspec-Listen-Site fehlt: $($site.file)"; continue }
    $rx = [regex]$site.rx
    $matched = $false
    foreach ($line in [System.IO.File]::ReadAllLines($path, $u8)) {
        $m = $rx.Match($line)
        if (-not $m.Success) { continue }
        $matched = $true
        foreach ($t in (Get-L6Tokens $m.Groups[1].Value $site.split)) {
            if (($script:L1Dirs -contains $t) -or ($script:L1Files -contains $t) -or ($script:L6Generated -contains $t)) { continue }
            Fail "L6: $($site.file): Pathspec-Token '$t' ist kein getracktes Top-Level-Artefakt (Root db/ o.ae. re-eingefuehrt? -> Release/Mirror braeche)."
        }
    }
    if (-not $matched) { Fail "L6: $($site.file): Pathspec-Liste nicht gefunden (Zeile verschoben/reformatiert = totes Gate)." }
}
# Release-Asset (release.yml) und Bau-Kontext des master-Images / Archiv-Pruefung im Job sign ($ReleasePathspec) muessen dieselbe Liste sein,
# sonst enthielte das Image einen anderen Baum als der Tarball.
$L6Same = foreach ($s in $L6Sites | Where-Object { $_.file -in '.github/workflows/release.yml', 'scripts/lib/release_images.ps1' }) {
    $hit = [System.IO.File]::ReadAllLines((Join-Path $RepoRoot ($s.file -replace '/', '\')), $u8) | ForEach-Object { ([regex]$s.rx).Match($_) } | Where-Object { $_.Success } | Select-Object -First 1
    if ($hit) { ((Get-L6Tokens $hit.Groups[1].Value $s.split) | Sort-Object) -join ' ' } else { '' }
}
if (@($L6Same).Count -ne 2 -or $L6Same[0] -ne $L6Same[1]) { Fail "L6: Pathspec in release.yml ('$($L6Same[0])') != `$ReleasePathspec in scripts/lib/release_images.ps1 ('$($L6Same[1])')." }

# =====================================================================================================
# L7 (SOLLTE) -- SQL-Selbst-/Tests-Header: Pfad-Tokens im fuehrenden Kommentar-Block existieren
# =====================================================================================================
foreach ($rel in ($tracked | Where-Object { $_ -match '^(packages/[^/]+/db|tests/db)/.*\.sql$' })) {
    $full  = Join-Path $RepoRoot ($rel -replace '/', '\')
    $lines = [System.IO.File]::ReadAllLines($full, $u8)
    $base  = Split-Path $rel -Leaf
    foreach ($t in (Get-LeadingCommentTokens $lines)) {
        $tp = Join-Path $RepoRoot ($t -replace '/', '\')
        if (-not (Test-Path $tp)) {
            Fail "L7: ${rel}: Header-Pfad-Token existiert nicht: '$t' (verschoben/umbenannt -> Header nachziehen)."
        } elseif ((Split-Path $t -Leaf) -eq $base -and $t -ne $rel) {
            Fail "L7: ${rel}: Selbst-Header-Pfad '$t' != realer Pfad '$rel'."
        }
    }
}

# =====================================================================================================
# L8 -- kein Mojibake in getrackten Textdateien
# =====================================================================================================
$eolLines = @(git -C $RepoRoot -c core.quotepath=false ls-files --eol)
if ($LASTEXITCODE -ne 0) { Write-Host "  [FAIL] layout_lint: git ls-files nicht lesbar (Exit $LASTEXITCODE); ohne Dateiliste keine Pruefung." -ForegroundColor Red; exit 1 }
foreach ($e in $eolLines) {
    if ($e -match '^i/-text') { continue }                                          # Binaerdatei laut git
    $rel = ($e -split "`t", 2)[1]
    if (-not (Test-InFileScope $rel)) { continue }
    if ($L8Allow.ContainsKey($rel)) { continue }
    $full = Join-Path $RepoRoot ($rel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full)) { continue }
    foreach ($h in (Get-L8Hits $rel $full)) { Fail "L8: Mojibake in $h -- UTF-8 wurde als Windows-1252/Latin-1 gelesen; Zeichen wiederherstellen (Datei UTF-8 lesen und schreiben)." }
}

# =====================================================================================================
# L9 -- Werkzeug-Liste im Manifest == Defs unter build/workflows/tools/ (im Dienst kern: kern/tools/)
# =====================================================================================================
$l9Seen = @{}
foreach ($pkg in $pkgNames) {
    if ($null -eq $manifests[$pkg]) { continue }   # fehlendes Manifest meldet L2
    $declared = @($manifests[$pkg].provides.tools | Where-Object { $_ })
    $dir, $ext = if (Test-InKern $pkg) { 'kern/tools', 'ts' } else { 'build/workflows/tools', 'ps1' }
    $defRx = '^packages/' + [regex]::Escape($pkg) + "/$dir/([^/]+)\.$ext`$"
    $defs = @($tracked | ForEach-Object { if ($_ -match $defRx) { $Matches[1] } })
    if ($ext -eq 'ts') { $defs = @($defs | Where-Object { $declared -ccontains $_ }) }
    foreach ($gap in (Get-L9Gaps $pkg $declared $defs)) {
        $l9Seen[$gap] = $true
        if ($L9Allow.ContainsKey($gap)) { continue }
        $name = ($gap -split '\|')[2]
        if ($gap -like '*|manifest|*') { Fail "L9: packages/$pkg/manifest.json nennt das Werkzeug '$name' in provides.tools, aber $dir/$name.$ext fehlt -- Def anlegen oder Eintrag streichen." }
        else { Fail "L9: packages/$pkg/build/workflows/tools/$name.ps1 steht nicht in provides.tools des Manifests -- eintragen (Katalog und Paket-Vertrag lesen die Liste) oder Datei entfernen." }
    }
}
foreach ($k in ($L9Allow.Keys | Sort-Object)) {
    if (-not $l9Seen.ContainsKey($k)) { Fail "L9: Ausnahme '$k' in L9Allow hat keinen Anlass mehr -- Eintrag entfernen." }
}

# =====================================================================================================
if ($Verbose) { foreach ($k in ($found.Keys | Sort-Object)) { Write-Host "  L4 $k = $($found[$k])" -ForegroundColor DarkGray } }
Write-Host ""
if ($fails -eq 0) { Write-Host "layout_lint: OK (L1-L9 konsistent; $($tracked.Count) getrackte Pfade, $($pkgNames.Count) Pakete, $($found.Count) allowlistete Retired-Root-Stelle(n))." -ForegroundColor Green }
else              { Write-Host "layout_lint: $fails Fehler -- Layout/Struktur gegen die Invarianten abgleichen." -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
