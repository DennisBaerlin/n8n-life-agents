#Requires -Version 7.6
# app_window_commit_guard.ps1 -- Commit-Haken: Ein Commit aus einer Claude-Session, der die Mini-App beruehrt, braucht das offene
# App-Fenster (Root-CLAUDE.md). Ergaenzt den PreToolUse-Backstop (3) in .claude/hooks/enforce_app_window.ps1: Der
# laeuft vor dem Befehl und sieht bei "git add -A; git commit" noch nichts Vorgemerktes; dieser Haken laeuft nach dem Vormerken
# und sieht den echten Stand, auch nach einem Generator-Lauf.
# App-Flaeche wie im Hook (dieselben Muster, scripts/dev/app_window_commit_guard_test.ps1 prueft die Gleichheit): build/app,
# core.main_app_serve, kern/src/app.ts, fn_app_-Migrationen, Locale-Zeilen <pkg>.app.*, manifest app_screens samt Bildschirm-Zeilen.
# Merge-Commit: nur was sich gegenueber beiden Eltern unterscheidet (aufgeloeste Konflikte).
# Nur Claude-Sessions (CLAUDECODE=1): Commits des Owners im Terminal bleiben frei, wie beim Hook.
# Fenster: .claude/app_grant.txt im Haupt-Checkout, Zeile 1 = UTC-Ende (scripts/grant_app_window.ps1, nur der Owner). Liest nur,
# loescht nichts; keine GIT_*-Bereinigung, denn im Commit zeigt GIT_INDEX_FILE auf den richtigen Index.
#
# Usage:  (prek, Commit-Stufe)  pwsh -File scripts/app_window_commit_guard.ps1
#         -Force (auch ohne CLAUDECODE), -RepoDir, -MainRoot nur fuer den Test.
# Exit-Code 1 = App-Aenderung ohne offenes Fenster oder git nicht lesbar, sonst 0.
param([switch]$Force, [string]$RepoDir, [string]$MainRoot)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
if (-not $Force -and $env:CLAUDECODE -ne '1') { exit 0 }
if (-not $RepoDir) { $RepoDir = (Get-Location).Path }

$Sep = '[/\\]+(?:\.[/\\]+)*'
$AppPath = "(packages${Sep}[^/\\\s""']+${Sep}build${Sep}app${Sep}|core\.main_app_serve|provisioning${Sep}kern${Sep}src${Sep}app\.ts\b|migrations${Sep}[^/\\\s""']*fn_app_)"
$LocaleText = '[a-z_]+\.app\.'
$ManifestText = 'app_screens'
# Der Diff laeuft mit -U0: Aendert sich nur eine Bildschirm-Zeile, steht die Kopfzeile app_screens nicht darin.
$ManifestScreenText = '"handler_fn"\s*:\s*"[a-z][a-z0-9_]*\.fn_app_'

# Ein git-Fehler sperrt: Ohne lesbaren Stand waeren die Listen leer und der Haken gruen. -AllowExit: Exit-Codes, die eine Antwort
# sind (rev-parse --verify: 1 = gibt es nicht).
function Invoke-Git([string[]]$GitArgs, [int[]]$AllowExit = @()) {
    $o = @(& git -C $RepoDir @GitArgs 2>$null)
    if ($LASTEXITCODE -ne 0 -and $AllowExit -notcontains $LASTEXITCODE) {
        Write-Host "  [FAIL] App-Fenster-Pruefung: git $($GitArgs[0]) nicht lesbar (Exit $LASTEXITCODE); ohne lesbaren Stand kein Commit." -ForegroundColor Red
        exit 1
    }
    $o
}

if (-not $MainRoot) {
    $common = [string](Invoke-Git @('rev-parse', '--path-format=absolute', '--git-common-dir') | Select-Object -First 1)
    $MainRoot = if ($common) { Split-Path -Parent $common.Trim() } else { $null }
}

function Test-AppWindowOpen {
    if (-not $MainRoot) { return $false }
    $f = Join-Path $MainRoot '.claude\app_grant.txt'
    if (-not (Test-Path -LiteralPath $f)) { return $false }
    try {
        $until = [datetime]::Parse((Get-Content -LiteralPath $f -TotalCount 1), [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::RoundtripKind)
        return ([datetime]::UtcNow -lt $until.ToUniversalTime())
    } catch { return $false }
}

$isMerge = @(Invoke-Git @('rev-parse', '-q', '--verify', 'MERGE_HEAD') -AllowExit 1).Count -gt 0
# Zuweisung je Zweig: ein "= if {..} else { @($null) }" rollt zu $null auf, die Schleife liefe dann nie.
if ($isMerge) { $bases = @('HEAD', 'MERGE_HEAD') } else { $bases = @('') }
$sets = @(); $lineSets = @()
foreach ($b in $bases) {
    # --no-renames: Sonst nennt git bei einer Umbenennung nur den neuen Namen und keine der Zeilen.
    $a = @('diff', '--cached', '--no-renames'); if ($b) { $a += $b }
    $sets += , @(Invoke-Git ($a + '--name-only') | Where-Object { $_ -match $AppPath })
    $lines = @(Invoke-Git ($a + @('-U0', '--', 'packages/*/locales/*.json', 'packages/*/manifest.json')))
    $lineSets += , @($lines | Where-Object { $_ -match "^[+-]\s.*(`"$LocaleText|$ManifestText|$ManifestScreenText)" })
}
# Schleifen statt Pipeline: Eine leere Teil-Liste kaeme in der Pipeline als $null-Element an und zaehlte als Treffer.
$files = @(foreach ($f in $sets[0]) { if ($f -and ($sets.Count -eq 1 -or $sets[1] -contains $f)) { $f } })
$lineHit = $true
foreach ($s in $lineSets) { if (@($s | Where-Object { $_ }).Count -eq 0) { $lineHit = $false } }

if (-not $files.Count -and -not $lineHit) { exit 0 }
if (Test-AppWindowOpen) { exit 0 }
$what = if ($files.Count) { ($files | Select-Object -First 5) -join ', ' } else { 'App-Texte (<pkg>.app.*) bzw. app_screens' }
Write-Host "  [FAIL] App-Aenderung ohne App-Fenster: $what" -ForegroundColor Red
Write-Host '         Die Mini-App aendert sich nur mit Zustimmung des Owners (eigener Plan, Vorher/Nachher). Nach seinem Ja oeffnet er im Terminal .\scripts\grant_app_window.ps1; dann erneut committen. Kam die Aenderung ungewollt (Generator, gemeinsamer Baustein), die App-Datei zuruecknehmen.'
exit 1
