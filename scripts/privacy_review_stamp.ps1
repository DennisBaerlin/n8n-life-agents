#Requires -Version 7.6
# privacy_review_stamp.ps1 -- schreibt den Pruefstempel der Modell-Pruefung (Skill /privacy-review) fuer genau einen Push nach
# .local/privacy_review_stamps/<hash>.json im Haupt-Checkout. Der Hash kommt aus scripts/privacy_outgoing.ps1, je Hash eine Datei:
# parallele Sessions ueberschreiben sich nicht. Die Sperre .claude/hooks/dev_cycle_guard.ps1 und prek pre-push verlangen ihn.
# Der Stempel enthaelt nur Hashes (Push, Commits, Kopf-Einheiten) und den Zeitpunkt, nie einen Fund oder Text. Das Skript prueft, was es pruefen kann: Der Arbeitsbaum ist
# sauber (bis auf ungestagte Vorschau-Eintraege in .claude/launch.json), privacy_lint und owner_fact_lint sind gruen.
# Ob die Pruefung wirklich gelaufen ist, kann es nicht sehen; der Skill schreibt vor, wann es laufen darf.
# Mit -AllTags gilt der Stempel auch fuer denselben Push ohne Tags (prek sieht --tags nicht; der Text ist eine Teilmenge des Gepruefften).
# Anfrage-Text (-Title und/oder -BodyFile): Stempel text-<hash>.json fuer genau diesen Titel und Text, ebenfalls nur Hash und
# Zeitpunkt; die Sperre verlangt ihn beim Oeffnen und Aendern einer Anfrage. -OutFile schreibt nur den Pruef-Text (kein Stempel),
# -Check prueft nur (nur auf der Owner-Maschine verlangt, ohne Ausgabe). Test: scripts/dev/privacy_review_stamp_test.ps1.
# Usage:  .\scripts\privacy_review_stamp.ps1 [-Ref <ref>] [-Remote <name>] [-DestRef <zielname>] [-AllTags]
#         .\scripts\privacy_review_stamp.ps1 -Title '<titel>' -BodyFile <datei> [-OutFile <pruef-text> | -Check]
# Exit 0 = Stempel gesetzt (bzw. vorhanden) oder nichts Neues ausgehend; 1 = kein Stempel (Stand nicht aufloesbar, Arbeitsbaum nicht
# sauber, Lint rot, Ausgehendes nicht bestimmbar); 2 = Anfrage-Text nicht lesbar oder nicht angegeben.
param([string]$Ref = 'HEAD', [string]$Remote = 'origin', [string]$DestRef, [switch]$AllTags,
    [string]$Title, [string]$BodyFile, [string]$OutFile, [switch]$Check)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$u8 = New-Object System.Text.UTF8Encoding($false)
$MainRoot = Split-Path ([string](& git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir)) -Parent
$stampStore = Join-Path $MainRoot '.local\privacy_review_stamps'

# --- Anfrage-Text -----------------------------------------------------------------------------------------------------------
$hasTitle = $PSBoundParameters.ContainsKey('Title')
if ($hasTitle -or $BodyFile -or $OutFile -or $Check) {
    function Stop-Text([int]$Code, [string]$Why) { if (-not $Check) { Write-Host "Kein Stempel: $Why" -ForegroundColor Red }; exit $Code }
    function Get-TextHash([string]$Text) { -join ([System.Security.Cryptography.SHA256]::HashData($u8.GetBytes($Text)) | ForEach-Object { $_.ToString('x2') }) }
    if (-not ($hasTitle -or $BodyFile)) { Stop-Text 2 '-Title oder -BodyFile fehlt.' }
    $bodyText = ''
    if ($BodyFile) {
        $bodyPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BodyFile)
        if (-not (Test-Path -LiteralPath $bodyPath -PathType Leaf)) { Stop-Text 2 "Datei '$BodyFile' fehlt." }
        $bodyText = [System.IO.File]::ReadAllText($bodyPath, $u8)
    }
    # Eine fehlende Haelfte ist die feste Marke '-': Titel und Text einzeln gestempelt ergeben nie das Paar.
    $titleHash = if ($hasTitle) { Get-TextHash $Title } else { '-' }
    $bodyHash = if ($BodyFile) { Get-TextHash $bodyText } else { '-' }
    $hash = Get-TextHash "pr-text`n$titleHash`n$bodyHash"
    $stampFile = Join-Path $stampStore "text-$hash.json"
    if ($Check) {
        . (Join-Path $PSScriptRoot 'lib\owner_machine.ps1')
        if (-not (Test-OwnerMachine $MainRoot) -or (Test-Path -LiteralPath $stampFile)) { exit 0 }
        exit 1
    }
    $review = "=== Titel ===`n$Title`n=== Text ===`n$bodyText"
    if ($OutFile) {
        [System.IO.File]::WriteAllText($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutFile), $review, $u8)
        Write-Host 'Pruef-Text geschrieben, noch kein Stempel.' -ForegroundColor DarkGray
        exit 0
    }
    $tmp = [System.IO.Path]::GetTempFileName()
    try {
        [System.IO.File]::WriteAllText($tmp, $review, $u8)
        & (Join-Path $PSScriptRoot 'privacy_lint.ps1') -TextFile $tmp
        $lintCode = $LASTEXITCODE
    } finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }
    if ($lintCode -ne 0) { Stop-Text 1 'privacy_lint ist rot (Zeilen zaehlen ueber den Pruef-Text).' }
    New-Item -ItemType Directory -Force $stampStore | Out-Null
    $body = @{ hash = $hash; kind = 'pr-text'; reviewed_at = [datetime]::UtcNow.ToString('o') } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($stampFile, $body, $u8)
    Write-Host 'Pruefstempel gesetzt fuer diesen Anfrage-Text.' -ForegroundColor Green
    exit 0
}

# --- Push --------------------------------------------------------------------------------------------------------------------
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
$sha =[string](& git -C $RepoRoot rev-parse --verify "$Ref^{commit}")
if ($LASTEXITCODE -ne 0 -or -not $sha) { Write-Host "Kein Stempel: Stand '$Ref' nicht aufloesbar." -ForegroundColor Red; exit 1 }
# Ausnahme: ungestagte Vorschau-Eintraege in .claude/launch.json (Worktree-Vorschauen stehen absichtlich uncommittet im
# Haupt-Checkout); der Push enthaelt sie nicht, privacy_lint liest die Datei im Arbeitsbaum trotzdem mit.
$dirty = @(& git -C $RepoRoot status --porcelain | Where-Object { $_ -and $_ -cne ' M .claude/launch.json' })
if ($dirty.Count -gt 0) { Write-Host "Kein Stempel: Der Arbeitsbaum ist nicht sauber ($($dirty[0]))." -ForegroundColor Red; exit 1 }
foreach ($lint in 'privacy_lint.ps1', 'owner_fact_lint.ps1') {
    & (Join-Path $PSScriptRoot $lint)
    if ($LASTEXITCODE -ne 0) { Write-Host "Kein Stempel: $lint ist rot." -ForegroundColor Red; exit 1 }
}

$outgoing = Join-Path $PSScriptRoot 'privacy_outgoing.ps1'
$target = @{ Ref = $Ref; Remote = $Remote }
if ($DestRef) { $target.DestRef = $DestRef }
$lines = @(& $outgoing @target -AllTags:$AllTags -Manifest)
if ($LASTEXITCODE -ne 0) { Write-Host 'Kein Stempel: Das Ausgehende ist nicht bestimmbar.' -ForegroundColor Red; exit 1 }
if ($AllTags) {
    $lines += @(& $outgoing @target -Manifest)
    if ($LASTEXITCODE -ne 0) { Write-Host 'Kein Stempel: Das Ausgehende ist nicht bestimmbar.' -ForegroundColor Red; exit 1 }
}
$manifests = @($lines | Where-Object { $_ -match '^\{' } | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.hash -match '^[0-9a-f]{64}$' })
if ($manifests.Count -eq 0) { Write-Host 'Kein Stempel noetig: Nichts Neues ausgehend.' -ForegroundColor Green; exit 0 }

# commits/header: was der Stempel deckt, wenn das Remote spaeter einen Teil davon kennt (Teilmengen-Regel in privacy_outgoing.ps1 -Check).
New-Item -ItemType Directory -Force $stampStore | Out-Null
foreach ($m in $manifests) {
    $body = @{ hash = $m.hash; commit = $sha; reviewed_at = [datetime]::UtcNow.ToString('o'); commits = @($m.commits); header = @($m.header) } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText((Join-Path $stampStore "$($m.hash).json"), $body, $u8)
}
Write-Host "Pruefstempel gesetzt fuer $($sha.Substring(0, 8))." -ForegroundColor Green
exit 0
