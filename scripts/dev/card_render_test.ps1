#Requires -Version 7.6
# card_render_test.ps1 -- gratis Tests des Bild-Malers (provisioning/card_renderer) mit den Vorlagen packages/core/build/cards:
# Maler (jede Vorlage mit Beispiel-Daten hell/dunkel, Aussehen per golden.json, Gruende missing_glyph/too_tall/bad_*), Huelle
# (Grenzen, busy, Ruhezustand, Zeitgrenze), Zuordnung Listen-Karte -> Bild (list_picture.js, Teilung langer Listen).
# Vorher: build_card_renderer.ps1 -Verify (Pruefsummen der Fremd-Dateien, Emoji-Kette). Kein LLM, kein Substrat, kein n8n:
# ein Wegwerf-Container (--rm, --network none) aus node:24-alpine (Digest aus provisioning/compose/compose.yml), Repo-Baum
# schreibgeschuetzt eingehaengt. uiRender kommt aus der Bau-Engine (Get-UiRenderLibJs) als Datei in einen Temp-Ordner.
# gate: CI (Job card-render in .github/workflows/ci.yml ruft dieses Skript)
#   .\scripts\dev\card_render_test.ps1                      alle Faelle
#   .\scripts\dev\card_render_test.ps1 -Filter Ruhezustand  nur Tests, deren Name passt (node --test-name-pattern)
#   -Out <ordner>        legt jedes gemalte PNG dort ab (zum Ansehen; Vorschau: scripts/dev/card_preview.ps1)
#   -UpdateGolden        schreibt tests/cards/golden.json neu (nur nach bewusster, angesehener Aenderung des Aussehens)
#   -Container <name>    eigener Containername (Standard: $env:CARDTEST_CONTAINER, sonst cardtest-<pid>)
#   -Verbose             zeigt Bild und Container
# Voraussetzung: Docker; das Image laedt Docker beim ersten Lauf (danach laeuft der Test ohne Netz).
# Exit = Exit-Code von node --test bzw. 1, wenn -Verify scheitert (0 = gruen).
param([string]$Filter = '', [string]$Out = '', [switch]$UpdateGolden, [string]$Container = '', [switch]$Verbose)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
if (-not $Container) { $Container = if ($env:CARDTEST_CONTAINER) { $env:CARDTEST_CONTAINER } else { "cardtest-$PID" } }

& (Join-Path $PSScriptRoot 'build_card_renderer.ps1') -Verify
if ($LASTEXITCODE -ne 0) { Write-Host '  [FAIL] card_render_test (Fremd-Dateien passen nicht)' -ForegroundColor Red; exit 1 }

. (Join-Path $RepoRoot 'scripts/build/lib/build_helpers.ps1')
$compose = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning/compose/compose.yml'), $Utf8NoBom)
$image = [regex]::Match($compose, 'node:24-alpine@sha256:[0-9a-f]{64}').Value
if (-not $image) { throw 'node:24-alpine-Digest in provisioning/compose/compose.yml nicht gefunden' }
# Das Abbild kommt in der CI ueber den Spiegel: erst laden (mit Wiederholung bei Netzfehlern), dann laeuft der Test; sein Exit-Code bleibt
# der des Tests (ein Netzfehler beim Laden endete sonst als Exit 125 von docker run).
. (Join-Path $RepoRoot 'scripts/lib/ci_retry.ps1')
Install-DockerImage $image

$gen = Join-Path ([System.IO.Path]::GetTempPath()) ('lifeagents_cardtest_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $gen 'out') | Out-Null
try {
    [System.IO.File]::WriteAllText((Join-Path $gen 'ui_render.js'), (Get-UiRenderLibJs), $Utf8NoBom)
    # Filter als Umgebungsvariable, nie in den Shell-Text geklebt (Anfuehrungszeichen im Muster braechen sonst den Befehl)
    # Ein Filter ohne Treffer endet rot (Exit 3) statt mit null Tests gruen (scripts/lib/test_filter_hit.ps1).
    . (Join-Path $RepoRoot 'scripts/lib/test_filter_hit.ps1')
    $cmd = New-FilterHitShell -FilterVar 'CARDS_FILTER' -PassPattern $NodeTestPassPattern -IgnorePattern $NodeTestIgnorePattern `
        -Command 'cd /repo && node --test --test-concurrency=1 ${CARDS_FILTER:+--test-name-pattern="$CARDS_FILTER"} tests/cards/*.test.mjs'
    $env:MSYS_NO_PATHCONV = '1'
    $dockerArgs = @('run', '--rm', '--name', $Container, '--network', 'none', '-v', "${RepoRoot}:/repo:ro", '-v', "${gen}:/gen",
                    '-e', 'UI_RENDER_JS=/gen/ui_render.js', '-e', 'CARDS_OUT=/gen/out', '-e', "CARDS_FILTER=$Filter")
    if ($UpdateGolden) { $dockerArgs += @('-v', "$(Join-Path $RepoRoot 'tests/cards'):/repo/tests/cards", '-e', 'CARDS_GOLDEN_UPDATE=1') }
    $dockerArgs += @($image, 'sh', '-c', $cmd)
    if ($Verbose) { Write-Host "  Image $image, Container $Container" -ForegroundColor DarkGray }
    & docker @dockerArgs
    $code = $LASTEXITCODE
    if ($Out) {
        if (-not (Test-Path $Out)) { New-Item -ItemType Directory -Path $Out | Out-Null }
        Copy-Item (Join-Path $gen 'out/*') $Out -Force
    } elseif ($code -ne 0 -and (Get-ChildItem (Join-Path $gen 'out') -File).Count) {
        $keep = Join-Path ([System.IO.Path]::GetTempPath()) "lifeagents_cardtest_out_$PID"
        Copy-Item (Join-Path $gen 'out') $keep -Recurse -Force
        Write-Host "  gemalte Bilder zum Ansehen: $keep" -ForegroundColor Yellow
    }
} finally {
    Remove-Item $gen -Recurse -Force -ErrorAction SilentlyContinue
}
if ($code -eq 0) { Write-Host '  [PASS] card_render_test' -ForegroundColor Green } else { Write-Host "  [FAIL] card_render_test (Exit $code)" -ForegroundColor Red }
exit $code
