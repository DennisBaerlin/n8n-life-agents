#Requires -Version 7.6
# ci_download_lint.ps1 -- In der CI wiederholt sich jeder Download, und was eine feste Version hat, kommt aus dem Zwischenspeicher
# (hartes Gate). Ein CI-Runner startet leer: ohne Speicher laedt jeder Lauf neu, und ein einzelner Aussetzer (HTTP 618
# "jwt:expired") macht ihn rot. Gelesen: .github/workflows/*.yml, .github/actions/**/*.yml, scripts/ci/*.sh, scripts/ci_*.ps1,
# tests/install/*.sh (ohne Kommentare und name:-Zeilen).
#   (R) Jeder direkte Download wiederholt sich: scripts/ci_download.ps1, curl mit --retry und --retry-all-errors (allein --retry
#       wiederholt HTTP 618 nicht) oder eine until-Schleife um den Befehl. Direkt = curl/wget in eine Datei (auch per Umleitung)
#       oder von einer festen Adresse bzw. URL-Variable, Invoke-WebRequest/-RestMethod -OutFile, BITS, .DownloadFile(,
#       gh release download. Aufrufe auf 127.0.0.1/localhost und Proben mit -w '%{http_code}' zaehlen nicht.
#   (C) Ein Job, der eine Datei mit fester Version laedt (releases/download oder x.y.z in der Adresse, auch ueber ein
#       aufgerufenes scripts/ci/- oder scripts/ci_-Skript) oder einen Paket-Manager ruft (z. B. npx, npm, pip, cargo, go install;
#       genau $PackageRx), hat vorher einen Schritt uses: actions/cache; bei Paket-Managern nennt dessen path ihren Speicher.
#       Adressen ohne Version (neuester Stand mit Absicht) nicht. Ob der Speicher genau die geladene Datei haelt, sieht der Lint nicht.
#   (P) Ein Job, der prek-Haken faehrt oder vorbereitet, hat vorher einen actions/cache-Schritt auf PREK_HOME.
#   (D) Kein prek --dry-run: es installiert alle Hook-Umgebungen.
#   (N) In ci.yml, free-gates.yml und genericity.yml heisst jeder Speicher-, Spiegel-, Download- und Vorbereitungs-Schritt so, dass
#       die Setup-Zeit ihn zaehlt (Muster in scripts/lib/gate_timing.ps1).
# Nicht erfasst: apt-get, rustup (auf den Runnern vorinstalliert bzw. Systempakete), Docker-Pulls (scripts/ci_hub_lint.ps1),
# Skripte, die erst ein aufgerufenes Skript aufruft.
# Aufruf: .\scripts\ci_download_lint.ps1 [-Root <Baum>]   (-Root nur fuer scripts/dev/ci_download_lint_test.ps1)
# Exit-Code = Anzahl Fehler. Kein Netz, kein Docker.
param([string]$Root)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$Root = (Resolve-Path $Root).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }
. (Join-Path $PSScriptRoot 'lib\ci_workflow.ps1')
. (Join-Path $PSScriptRoot 'lib\gate_timing.ps1')

$BudgetWorkflows = @('ci.yml', 'free-gates.yml', 'genericity.yml')
$Helper = 'ci_download.ps1'
# Das Helfer-Skript selbst (sein Invoke-WebRequest laeuft in der Wiederholung) und dieser Lint (die Muster als Text).
$NotScanned = @('scripts/ci_download.ps1', 'scripts/ci_download_lint.ps1')
$LocalUrlRx = 'https?://(127\.0\.0\.1|localhost|[\w-]+(\.[\w-]+)*\.localhost)(?![\w.-])'
$CacheUseRx = 'uses:\s*actions/cache(/restore)?@'
$PackageRx = '(?<![\w./-])(npx|npm\s+(ci|install|i)|pip3?\s+install|uv\s+pip|cargo\s+(build|test|clippy|install|fetch|run|check)|go\s+(install|get))(?![\w-])'
# Was im path eines Speichers stehen muss, damit er den Paket-Manager abdeckt.
$PackageCache = @{ npx = 'npm'; npm = 'npm'; cargo = '\.cargo'; pip = 'pip'; pip3 = 'pip'; uv = 'uv'; go = 'go-build|go/pkg' }
$PrekRx = '(?<![\w./-])prek\s+(run|prepare-hooks|install-hooks)\b|ci_prek_shard\.ps1(?![^\r\n]*-(List|Elsewhere|Fingerprint)\b)'
$VersionUrlRx = 'releases/download|https?://[^\s"'']*\d+\.\d+\.\d+'

# Code-Zeilen mit ihrer Zeilennummer; Fortsetzungen (\ bzw. Backtick) zu einer Zeile verbunden.
function Get-LogicalLines([string[]]$Lines) {
    $buf = ''; $at = 0
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $l = $Lines[$i]
        if ($l -match '^\s*#' -or $l -match '^\s*(-\s+)?name:') { continue }
        $l = $l -replace '\s+#\s.*$', ''   # Kommentar am Zeilenende
        if (-not $buf) { $at = $i + 1 }
        if ($l -match '(\\|`)\s*$') { $buf += ($l -replace '(\\|`)\s*$', ' '); continue }
        [pscustomobject]@{ No = $at; Text = $buf + $l }
        $buf = ''
    }
    if ($buf) { [pscustomobject]@{ No = $at; Text = $buf } }
}

# Direkte Downloads einer logischen Zeile: Name des Werkzeugs und ob die Wiederholung dabei ist.
function Get-Downloads([string]$Line) {
    $loop = $Line -match '^\s*(-\s+)?(run:\s*)?until\s'
    foreach ($seg in ($Line -split '\s(?:\|\||&&|\|)\s|;(?=\s|$)')) {
        if ($seg -match [regex]::Escape($Helper)) { [pscustomobject]@{ Tool = $Helper; Retries = $true }; continue }
        if ($seg -match '(Invoke-WebRequest|Invoke-RestMethod|(?<![\w-])(iwr|irm))(?![\w-])' -and $seg -match '-OutFile\b') {
            [pscustomobject]@{ Tool = 'Invoke-WebRequest'; Retries = $loop }
        }
        if ($seg -match 'Start-BitsTransfer|\.DownloadFile\(') { [pscustomobject]@{ Tool = 'WebClient/BITS'; Retries = $loop } }
        if ($seg -match '(?<![\w-])gh\s+release\s+download\b') { [pscustomobject]@{ Tool = 'gh release download'; Retries = $loop } }
        if ($seg -cmatch '(?<![\w./-])curl(\.exe)?\s(.*)$') {
            $arg = $Matches[2]
            # Probe: nur der HTTP-Code zaehlt, ausser es ist doch eine Release-Datei.
            if ($arg -match $LocalUrlRx -or ($arg -match '-w\s*["'']?%\{http_code\}' -and $arg -notmatch 'releases/download')) { continue }
            $toFile = $arg -cmatch '(^|\s)(-[A-Za-z]*o\s*|--output(=|\s+))(?!["'']?(/dev/null|NUL)\b)["'']?[^\s"''-]' -or
                $arg -cmatch '(^|\s)(-[A-Za-z]*O|--remote-name)(\s|$)' -or $arg -match '(^|[^0-9&<>=-])>>?\s*(?!/dev/null|NUL\b)["'']?[\w$~./\\]'
            if ($toFile -or $arg -match 'https?://|\$\{?\w*url\w*') {
                [pscustomobject]@{ Tool = 'curl'; Retries = ($loop -or ($arg -match '--retry\s+\d' -and $arg -match '--retry-all-errors')) }
            }
        }
        if ($seg -cmatch '(?<![\w./-])wget\s(.*)$') {
            $arg = $Matches[1]
            if ($arg -match $LocalUrlRx -or $arg -cmatch '-[A-Za-z]*O\s+(/dev/null|-)(\s|$)') { continue }
            if ($arg -match 'https?://|\$') { [pscustomobject]@{ Tool = 'wget'; Retries = $loop } }
        }
    }
}

$files = @()
foreach ($d in @(
        @{ Dir = '.github/workflows'; Filter = '*.yml' }, @{ Dir = '.github/actions'; Filter = '*.yml' }, @{ Dir = 'scripts/ci'; Filter = '*.sh' },
        @{ Dir = 'scripts'; Filter = 'ci_*.ps1'; Flat = $true }, @{ Dir = 'tests/install'; Filter = '*.sh' })) {
    $p = Join-Path $Root $d.Dir
    if (-not (Test-Path $p)) { continue }
    $files += @(Get-ChildItem $p -File -Filter $d.Filter -Recurse:(-not $d.Flat))
}

$scripts = @{}   # relativer Pfad eines Helfer-Skripts -> Code-Text (fuer (C): Downloads eines Aufrufs)
foreach ($f in $files) {
    $rel = $f.FullName.Substring($Root.Length).TrimStart('\', '/').Replace('\', '/')
    if ($NotScanned -contains $rel) { continue }
    $logical = @(Get-LogicalLines ([System.IO.File]::ReadAllLines($f.FullName, $u8)))
    if ($rel -like 'scripts/*') { $scripts[$rel] = ($logical | ForEach-Object { $_.Text }) -join "`n" }
    foreach ($l in $logical) {
        foreach ($dl in @(Get-Downloads $l.Text)) {
            if (-not $dl.Retries) { Fail "${rel}:$($l.No): $($dl.Tool) ohne Wiederholung ($Helper bzw. curl --retry 5 --retry-all-errors)" }
        }
        if ($l.Text -match '(?<![\w./-])prek\s[^\r\n]*--dry-run\b') { Fail "${rel}:$($l.No): prek --dry-run installiert alle Hook-Umgebungen (prek list)" }
    }
}

# Code-Text eines Schritts samt den Texten der aufgerufenen Helfer-Skripte (eine Ebene, ohne den Download-Helfer). Ohne auch
# ci_prek_shard.ps1: was es laedt, regelt (P), nicht die Versions-Regel.
function Get-StepText([string]$Step) {
    $code = (@(Get-LogicalLines ($Step -split "`n")) | ForEach-Object { $_.Text }) -join "`n"
    $all = $code
    # hashFiles('scripts/...') liest die Datei nur fuer den Schluessel, ruft sie nicht auf.
    foreach ($m in [regex]::Matches(($code -replace 'hashFiles\([^)]*\)', ''), 'scripts/(ci/[\w-]+\.sh|ci_[\w-]+\.ps1)')) {
        if ($scripts.ContainsKey($m.Value) -and $m.Value -ne 'scripts/ci_prek_shard.ps1') { $all += "`n" + $scripts[$m.Value] }
    }
    return @{ Own = $code; All = $all }
}

$wfDir = Join-Path $Root '.github/workflows'
foreach ($f in @(Get-ChildItem $wfDir -File -Filter '*.yml' -ErrorAction SilentlyContinue)) {
    foreach ($job in @(Get-WorkflowJobBlocks ([System.IO.File]::ReadAllLines($f.FullName, $u8)))) {
        $cached = $false; $prekCached = $false; $no = 0; $cacheText = ''
        foreach ($step in $job.Steps) {
            $no++
            $t = Get-StepText $step
            $name = if ($step -match '(?m)^\s*(-\s+)?name:\s*(.+?)\s*$') { $Matches[2].Trim('"', "'") } else { '' }
            $at = "$($f.Name): Job $($job.Name), Schritt $no$(if ($name) { " '$name'" })"
            $isCache = $t.Own -match $CacheUseRx
            $versioned = @(foreach ($line in ($t.All -split "`n")) { Get-Downloads $line }).Count -gt 0 -and $t.All -match $VersionUrlRx
            if (-not $cached -and $versioned) { Fail "${at}: Download mit fester Version ohne actions/cache-Schritt davor (C)" }
            if ($t.Own -match $PackageRx) {
                $tool = ($Matches[1] -split '\s+')[0]
                if ($cacheText -notmatch $PackageCache[$tool]) { Fail "${at}: Paket-Manager '$tool' ohne actions/cache-Schritt fuer seinen Speicher davor (C)" }
            }
            if (-not $prekCached -and $t.Own -match $PrekRx) { Fail "${at}: prek ohne actions/cache-Schritt auf PREK_HOME davor (P)" }
            if ($BudgetWorkflows -contains $f.Name) {
                $setup = $isCache -or $t.Own -match 'uses:\s*\./\.github/actions/hub-mirror' -or $t.Own -match '-Prepare\b' -or $t.Own -match 'scripts/ci/install_[\w-]+\.sh' -or
                    @(foreach ($line in ($t.Own -split "`n")) { Get-Downloads $line }).Count -gt 0
                if ($setup -and -not (Test-GateSetupStep $name)) { Fail "${at}: Setup-Schritt, den die Setup-Zeit nicht sieht (Name nach Muster in scripts/lib/gate_timing.ps1) (N)" }
            }
            # Der Speicher gilt erst fuer die Schritte danach.
            if ($isCache) { $cached = $true; $cacheText += "`n" + $t.Own; if ($t.Own -match 'PREK_HOME') { $prekCached = $true } }
        }
    }
}

if ($fails) { Write-Host "ci_download_lint: $fails Fehler." -ForegroundColor Red } else { Write-Host 'ci_download_lint: ok' -ForegroundColor Green }
exit ([Math]::Min($fails, 255))
