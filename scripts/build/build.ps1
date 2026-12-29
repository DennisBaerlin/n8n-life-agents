#Requires -Version 7.6
# Build-Orchestrator: generiert alle Workflow-JSONs nach packages/<pkg>/workflows/ und den /help-Katalog.
# Keine API-Calls (Deploy ins Substrat = bootstrap_test_stack.ps1 -Reset; Prod = provision.sh).
#
# Lifecycle: jede Build-Funktion liefert ein Workflow-Objekt ohne id; Save-WorkflowFile
# (lib/workflow_lifecycle.ps1) loest die ID per Name aus dem State (getrackte <id>-name.json) auf und
# backt sie ein (bzw. schreibt eine id-lose Datei; eine neue ID vergibt der Autor selbst im Dateinamen,
# import:workflow erhaelt sie). Alle Workflow-Cross-Refs loest Get-WorkflowIdByName aus dem State auf, keine Workflow-ID-Literale.
# Credentials referenzieren die Defs ueber lesbare Platzhalter-Tokens (__CRED_*__, analog
# __OWNER_CHAT_ID__), die der Deploy (inject_credentials/deploy_workflows) gegen die frisch geminteten
# ids tauscht.
#
# Voraussetzungen: PowerShell 7.6; git im PATH; .env im Repo-Root mit OWNER_CHAT_ID (eine Zahl, sonst throw; 0 = erfundener Wert; -VerifyWorkflows liest keine .env).
# Exit-Code: 0 = OK; 1 = -VerifyCatalog/-VerifyWorkflows findet Drift bzw. ein Katalog-Text fehlt; jeder throw
# (Vertragsbruch in Manifest/Build-Def) bricht den Lauf mit ungleich 0 ab.
#
# Usage:
#   .\scripts\build\build.ps1                       # alle Workflows bauen
#   .\scripts\build\build.ps1 -Only '*send_messages*'  # nur passende (Glob auf den Workflow-Namen)
#   danach: .\scripts\dev\bootstrap_test_stack.ps1 -Reset   # ins Docker-Substrat deployen (Prod: provision.sh)
#   .\scripts\build\build.ps1 -VerifyCatalog          # Drift-Check: getrackter Katalog == frisch generiert
#                                                       # (kein File-Write; Exit 1 bei Drift/Example-ohne-Case)
#   .\scripts\build\build.ps1 -CatalogOnly            # nur den /help-Katalog neu schreiben (packages/core/seed/capabilities_catalog/<lang>.md + Paket-Fragmente)
#                                                       # (keine Workflow-JSONs anfassen)
#   .\scripts\build\build.ps1 -VerifyWorkflows        # Drift-Check: getrackte packages/*/workflows/*.json == frischer Bau (byte-genau),
#                                                       # keine Datei ohne Bau-Quelle (nur beim vollen Lauf ohne -Only); kein File-Write;
#                                                       # mit -VerifyCatalog kombinierbar.
#                                                       # Test: scripts/dev/workflow_drift_test.ps1
param([string]$Only = '*', [switch]$VerifyCatalog, [switch]$CatalogOnly, [switch]$VerifyWorkflows)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$RepoRoot     = git -C $PSScriptRoot rev-parse --show-toplevel
$Utf8NoBom    = New-Object System.Text.UTF8Encoding($false)
# $WorkflowsDir wird erst nach dem Dot-Sourcen gesetzt (Get-WorkflowDirs lebt in workflow_lifecycle.ps1).

. "$PSScriptRoot\..\lib\dotenv.ps1"
$InventedOwnerId = '909000000000001'
if ($VerifyWorkflows) {
    # Kunstwert statt .env: die Redaktion in Save-WorkflowFile macht daraus __OWNER_CHAT_ID__, der Vergleich haengt so an keiner
    # lokalen Datei (ein Wert wie 0 aus einem CI-Stummel wuerde jedes Literal "0" mit-redigieren).
    $OWNER_CHAT_ID = $InventedOwnerId
} else {
    Import-DotEnvVariables "$RepoRoot\.env"
}
if ($OWNER_CHAT_ID -notmatch '^\d+$') { throw 'OWNER_CHAT_ID fehlt in der .env oder ist keine Zahl.' }
if ($OWNER_CHAT_ID -eq '0') {
    # .env-Stummel: Die Redaktion ersetzt jedes Feld mit genau diesem Wert, aus jedem "0" in den JSON wuerde der Platzhalter.
    $OWNER_CHAT_ID = $InventedOwnerId
    Write-Host 'Hinweis: OWNER_CHAT_ID ist 0. Gebaut wird mit einem erfundenen Wert, in den Dateien steht wie immer nur der Platzhalter.' -ForegroundColor Yellow
}
$NoWrite = $VerifyCatalog -or $CatalogOnly -or $VerifyWorkflows

# --- Credentials: lesbare Platzhalter-Tokens (__CRED_*__), keine echten ids/Secrets.
#     inject_credentials.sh legt die Credential beim Deploy frisch an, deploy_workflows.sh tauscht den
#     Platzhalter gegen die frische id. ---
# Gleiche Namen wie inject_credentials.sh::_cred_host_placeholder_names.
$CRED_POSTGRES    = @{ id = '__CRED_POSTGRES_WRITE__'; name = 'Postgres account' }
$CRED_TELEGRAM    = @{ id = '__CRED_TELEGRAM__'; name = 'Telegram account' }
$CRED_TELEGRAM_RELAY = @{ id = '__CRED_TELEGRAM_RELAY__'; name = 'Telegram relay (gateway)' }   # Bot-Token als Header fuer den Gateway-Relay (New-TelegramRelayNode)
$HostCredentialVars = @('CRED_POSTGRES', 'CRED_TELEGRAM', 'CRED_TELEGRAM_RELAY')

# --- Libs dot-sourcen (Helper + Cred-Sichtbarkeit im Script-Scope); die Workflow-Defs erst nach der
#     Cross-Ref-Aufloesung ---
. "$PSScriptRoot\lib\build_helpers.ps1"
. "$PSScriptRoot\lib\telegram_photo.ps1"   # New-TelegramSendPhotoNode (Bild-Karten)
. "$PSScriptRoot\lib\list_photos.ps1"   # New-PictureOrTextChain (Bild, sonst Text)
. "$PSScriptRoot\lib\workflow_lifecycle.ps1"
. "$PSScriptRoot\lib\agent_cases.ps1"   # Test-Case-Dateien per Glob (Katalog-Example-Pool; auch mock_lint)
. "$PSScriptRoot\lib\catalog.ps1"

# Workflow-Such-Liste packages/*/workflows: Cross-Ref-Aufloesung (Get-WorkflowIdByName) spannt alle
# Pakete; geschrieben wird je Workflow in seine Home-Dir (Get-WorkflowHomeDir, in Save-AndReport).
$WorkflowsDir = Get-WorkflowDirs $RepoRoot

# --- Core-Service-Alias-Map aus dem Provider-Manifest (script-scope -> die dot-gesourcten Build-Defs
# sehen $CoreServiceMap wie $WorkflowsDir). ConvertFrom-Json liefert ein PSCustomObject -> explizit in
# eine Hashtable pivotieren (sonst kein .ContainsKey im Resolver).
$coreManifest   = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages\core\manifest.json'), $Utf8NoBom) | ConvertFrom-Json
$CoreServiceMap = @{}
foreach ($p in $coreManifest.provides.services.PSObject.Properties) { $CoreServiceMap[$p.Name] = $p.Value }

# settings.errorWorkflow jedes Workflows (Build-Workflow), per Name aus dem State. Vor dem Dot-Sourcen der Defs.
$ErrorNotifyId = Get-RequiredWorkflowId (Resolve-CoreServiceAlias 'core:error_notify' $CoreServiceMap) 'build.ps1'

# --- Workflow-Definitionen finden + dot-sourcen (nach der Cross-Ref-Aufloesung) ---
# Jedes Paket haelt seine Build-Defs unter packages/<pkg>/build/workflows/. Die Engine
# (build.ps1 + lib/) kennt keine Builder-Liste: lib/builder_discovery.ps1 parst jede Def-Datei
# (PowerShell-AST, ohne Ausfuehrung) und leitet die Top-Level-Build-*-Funktionen ab.
# Die Reihenfolge ist fuer das Ergebnis wirkungslos: IDs kommen nur aus den gespeicherten <id>-<name>.json
# (ein im selben Lauf neu gebauter Workflow ist ohnehin id-los -> 2-Pass-Bootstrap).
. "$PSScriptRoot\lib\builder_discovery.ps1"
$Discovery = Find-WorkflowBuilder $RepoRoot
# Netz gegen still leere Credentials: jede $CRED_*-Variable in Defs + Engine-libs ist ein bekannter Deskriptor
# oder in derselben Datei zugewiesen (lokaler Alias).
$libFiles = foreach ($lf in (Get-ChildItem "$PSScriptRoot\lib\*.ps1")) {
    $t = $null; $e = $null
    [pscustomobject]@{ Path = $lf.FullName; Rel = "scripts/build/lib/$($lf.Name)"; Ast = [System.Management.Automation.Language.Parser]::ParseFile($lf.FullName, [ref]$t, [ref]$e) }
}
Assert-CredentialReference -Files (@($Discovery.Files) + @($libFiles)) -Known $HostCredentialVars
foreach ($df in $Discovery.Files) { . $df.Path }

Write-Host ""
Write-Host "Build-Orchestrator -> $WorkflowsDir   (Filter: $Only)"
Write-Host ("-" * 64)

$built = 0; $new = 0
$script:driftFiles    = New-Object System.Collections.Generic.List[string]   # -VerifyWorkflows: abweichende bzw. fehlende Dateien
$script:expectedFiles = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
function Save-AndReport([object]$Wf, [object]$Def) {
    if ($null -eq $Wf -or $Wf -is [array] -or [string]::IsNullOrEmpty([string]$Wf.name) -or $null -eq $Wf.nodes) {
        throw "$($Def.Function) ($($Def.File)) liefert kein einzelnes Workflow-Objekt mit .name/.nodes."
    }
    if ($Wf.name -notlike $Only) { return }
    $wfHome = Get-WorkflowHomeDir $Wf.name $RepoRoot    # Ziel-Dir des Pakets ($home ist PS-Automatik-Var -> nicht shadowen)
    $res = Save-WorkflowFile $Wf $Wf.name $wfHome $OWNER_CHAT_ID -Verify:$VerifyWorkflows
    if ($VerifyWorkflows) {
        $full = [System.IO.Path]::GetFullPath($res.File)
        [void]$script:expectedFiles.Add($full)
        if ($res.Drift) { $script:driftFiles.Add($full) }
        return
    }
    $tag = if ($res.IsNew) { '[NEU id-los -> ID selbst im Dateinamen vergeben]' } else { "[id=$($res.Id)]" }
    Write-Host ("  {0,-44} {1}" -f $res.Name, $tag) -ForegroundColor $(if ($res.IsNew) { 'Yellow' } else { 'Green' })
    $script:built++; if ($res.IsNew) { $script:new++ }
}

if ($VerifyWorkflows -or -not $NoWrite) { foreach ($d in $Discovery.Builders) { Save-AndReport (& $d.Function) $d } }

# --- Workflow-Drift (-VerifyWorkflows) --------------------------------------------
$workflowFail = $false
if ($VerifyWorkflows) {
    $rootFull = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\', '/')
    $toRel = { param($p) $p.Substring($rootFull.Length + 1) -replace '\\', '/' }
    foreach ($f in $script:driftFiles) {
        Write-Host "Workflow weicht vom Bau ab: $(& $toRel $f)" -ForegroundColor Red
        $workflowFail = $true
    }
    # Datei ohne Bau-Quelle (Def entfernt oder umbenannt, JSON liegengeblieben) -- nur beim vollen Lauf aussagekraeftig.
    if ($Only -eq '*') {
        foreach ($dir in (Get-WorkflowDirs $RepoRoot)) {
            foreach ($f in (Get-ChildItem -LiteralPath $dir -Filter '*.json' -File)) {
                $full = [System.IO.Path]::GetFullPath($f.FullName)
                if ($script:expectedFiles.Contains($full)) { continue }
                Write-Host "Workflow ohne Bau-Quelle: $(& $toRel $full)" -ForegroundColor Red
                $workflowFail = $true
            }
        }
    }
    if ($script:expectedFiles.Count -eq 0) { Write-Host "Workflow-Verify: kein Workflow passt zu '$Only'." -ForegroundColor Red; $workflowFail = $true }
    if ($workflowFail) {
        Write-Host "Workflow-Verify FEHLGESCHLAGEN: generierte JSON nie von Hand aendern -- Bauquelle aendern, '.\scripts\build\build.ps1' ausfuehren und beides committen." -ForegroundColor Red
    } else {
        Write-Host "Workflow-Verify OK ($($script:expectedFiles.Count) Workflows gleich dem Bau)." -ForegroundColor Green
    }
    if (-not $VerifyCatalog) { exit ([int]$workflowFail) }
}

# --- Capabilities-Katalog je Sprache (Fragmente je Paket) ------------------------
# Generierung nur bei vollem Build (-Only '*') oder -Verify/-CatalogOnly. Jedes Paket besitzt
# seine Katalog-Struktur im manifest.json-`catalog`-Block (ord/categories/tail), die Texte im Textkatalog
# (<pkg>.help.*). build.ps1 rendert je Paket und Katalogsprache ein Fragment
# (packages/<pkg>/seed/capabilities_catalog/<lang>.fragment.md) + composet sie je Sprache nach Paket-`ord` in die
# getrackte packages/core/seed/capabilities_catalog/<lang>.md (Kopf-Quelle des Install-Compose, seed_data.sh).
# Drift-Check je Fragment (nennt Paket + Sprache) + Compose-Integritaet je Sprache.
$catDir = "$RepoRoot\packages\core\seed\capabilities_catalog"
if ($VerifyCatalog -or $CatalogOnly -or $Only -eq '*') {
    $pkgCatalogs = @{}
    foreach ($mf in (Get-ChildItem "$RepoRoot\packages\*\manifest.json")) {
        $mjson = [System.IO.File]::ReadAllText($mf.FullName, $Utf8NoBom) | ConvertFrom-Json
        if (-not $mjson.catalog) { continue }
        # Ohne ein Werkzeug traegt ein Paket keine Kategorie in /help.
        if (-not (Test-Path "$($mf.Directory.FullName)\kern\tools\*.ts")) { $mjson.catalog | Add-Member categories @() -Force }
        $pkgCatalogs[$mf.Directory.Name] = $mjson.catalog
    }
    $missingTexts = @()
    foreach ($p in ($pkgCatalogs.Keys | Sort-Object)) {
        $missingTexts += (Find-MissingCatalogTexts $RepoRoot $p $pkgCatalogs[$p])
    }

    # Je Sprache: Fragmente rendern + composen (Laengen-Assert im Compose). Fehlende Texte -> kein Render (Verify meldet sie).
    $fragments = @()
    $composed  = @()
    if ($missingTexts.Count -eq 0) {
        foreach ($lang in (Get-CatalogLanguages $RepoRoot)) {
            $langFrags = @()
            foreach ($p in ($pkgCatalogs.Keys | Sort-Object)) {
                $body = Build-CatalogFragment $p $pkgCatalogs[$p] $lang $RepoRoot
                $langFrags += @{ Package = $p; Lang = $lang; Ord = [int]$pkgCatalogs[$p].ord; Body = $body
                                 Path = "$RepoRoot\packages\$p\seed\capabilities_catalog\$lang.fragment.md" }
            }
            $fragments += $langFrags
            $composed  += @{ Lang = $lang; Md = (Build-ComposedCatalog $langFrags $lang $RepoRoot); Path = "$catDir\$lang.md" }
        }
    }
    $missing = Find-CatalogExamplesWithoutCase $RepoRoot

    if ($VerifyCatalog) {
        $fail = 0
        if ($missing.Count -gt 0) {
            Write-Host "DRIFT: $($missing.Count) deutsche Katalog-Beispiel(e) ohne Routing-Case:" -ForegroundColor Red
            foreach ($m in $missing) { Write-Host "    - $m" -ForegroundColor Red }
            $fail = 1
        }
        if ($missingTexts.Count -gt 0) {
            Write-Host "DRIFT: $($missingTexts.Count) Katalog-Text(e) der /help-Struktur fehlen im Textkatalog:" -ForegroundColor Red
            foreach ($u in $missingTexts) { Write-Host "    - $u" -ForegroundColor Red }
            $fail = 1
        }
        # Per-Fragment-Drift (nennt Paket + Sprache) ... Ordinal wie Save-WorkflowFile: -ne uebergeht Gross-/Kleinschreibung und Zeichen ohne Gewicht.
        foreach ($f in $fragments) {
            $onDisk = if (Test-Path $f.Path) { (([System.IO.File]::ReadAllText($f.Path, $Utf8NoBom)) -replace "`r`n","`n").TrimEnd() + "`n" } else { '' }
            if (-not [string]::Equals($onDisk, $f.Body, [System.StringComparison]::Ordinal)) {
                Write-Host "DRIFT: Fragment packages/$($f.Package)/seed/capabilities_catalog/$($f.Lang).fragment.md != frisch generiert. 'build.ps1' (voll) + commit." -ForegroundColor Red
                $fail = 1
            }
        }
        # ... und Compose-Integritaet je Sprache (komponierte .md == compose(on-disk-Fragmente)).
        foreach ($c in $composed) {
            $onDiskCat = if (Test-Path $c.Path) { (([System.IO.File]::ReadAllText($c.Path, $Utf8NoBom)) -replace "`r`n","`n").TrimEnd() + "`n" } else { '' }
            if (-not [string]::Equals($onDiskCat, $c.Md, [System.StringComparison]::Ordinal)) {
                Write-Host "DRIFT: packages/core/seed/capabilities_catalog/$($c.Lang).md != compose(Fragmente). 'build.ps1' (voll) + commit." -ForegroundColor Red
                $fail = 1
            }
        }
        if ($fail) { Write-Host "Catalog-Verify FEHLGESCHLAGEN." -ForegroundColor Red; exit 1 }
        Write-Host "Catalog-Verify OK ($($composed.Count) Sprachen, $($fragments.Count) Fragmente, Compose stimmt, jedes deutsche Beispiel hat einen Case)." -ForegroundColor Green
        exit ([int]$workflowFail)
    } else {
        if ($missing.Count -gt 0) {
            Write-Host ("-" * 64)
            Write-Host "WARNUNG: $($missing.Count) deutsche Katalog-Beispiel(e) ohne Routing-Case (Pre-Push-Lint wird blocken):" -ForegroundColor Yellow
            foreach ($m in $missing) { Write-Host "    - $m" -ForegroundColor Yellow }
        }
        if ($missingTexts.Count -gt 0) {
            Write-Host "FEHLER: $($missingTexts.Count) Katalog-Text(e) fehlen — /help nicht generiert:" -ForegroundColor Red
            foreach ($u in $missingTexts) { Write-Host "    - $u" -ForegroundColor Red }
            exit 1
        }
        foreach ($f in $fragments) {
            $fragDir = Split-Path $f.Path -Parent
            if (-not (Test-Path $fragDir)) { New-Item -ItemType Directory -Path $fragDir -Force | Out-Null }
            [System.IO.File]::WriteAllText($f.Path, $f.Body, $Utf8NoBom)
        }
        if (-not (Test-Path $catDir)) { New-Item -ItemType Directory -Path $catDir -Force | Out-Null }
        foreach ($c in $composed) { [System.IO.File]::WriteAllText($c.Path, $c.Md, $Utf8NoBom) }
        Write-Host "  capabilities_catalog: $($composed.Count) Sprache(n) + $($fragments.Count) Fragment(e) generiert" -ForegroundColor Green
        if ($CatalogOnly) { exit 0 }
    }
}

Write-Host ("-" * 64)
# Tippfehler in -Only baute sonst still nichts und endete gruen (Gegenstueck zu -VerifyWorkflows oben).
if ($built -eq 0) { Write-Host "Kein Workflow passt zu '$Only' -- nichts gebaut." -ForegroundColor Red; exit 1 }
Write-Host "$built Workflow(s) gebaut + gespeichert ($new neu/id-los)."
Write-Host "Naechster Schritt: .\scripts\dev\bootstrap_test_stack.ps1  (installiert ueber den laufenden Verbund, nur geaenderte Workflows; frisch: -Reset; Prod: provision.sh)."
Write-Host ""
