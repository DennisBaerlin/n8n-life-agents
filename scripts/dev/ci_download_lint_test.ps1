#Requires -Version 7.6
# ci_download_lint_test.ps1 -- Selbsttest von scripts/ci_download_lint.ps1: gruen am echten Baum, rot je Regel an einer Kopie mit
# einer Art von Verletzung, Aufrufe auf 127.0.0.1 und Proben mit -w '%{http_code}' bleiben unbeanstandet.
# Aufruf: .\scripts\dev\ci_download_lint_test.ps1     Exit-Code = Anzahl fehlgeschlagener Pruefungen. Kein Netz, kein Docker.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$Repo = git -C $PSScriptRoot rev-parse --show-toplevel
$Lint = Join-Path $Repo 'scripts/ci_download_lint.ps1'
$u8 = New-Object System.Text.UTF8Encoding($false)
$failed = 0
function Check([string]$Name, [bool]$Ok, [string]$Got) {
    if ($Ok) { Write-Host "  PASS $Name" } else { Write-Host "  FAIL $Name ($Got)" -ForegroundColor Red; $script:failed++ }
}
function Invoke-Lint([string]$Root) {
    $out = (& pwsh -NoProfile -File $Lint -Root $Root *>&1 | Out-String)
    return @{ Code = $LASTEXITCODE; Out = $out }
}

$real = Invoke-Lint $Repo
Check 'gruen am echten Baum' ($real.Code -eq 0) $real.Out

$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('ci_download_lint_test_' + [guid]::NewGuid().ToString('N'))
function New-Tree {
    $root = Join-Path $tmp ([guid]::NewGuid().ToString('N'))
    foreach ($d in '.github/workflows', '.github/actions/hub-mirror', 'scripts/ci', 'tests/install') { New-Item -ItemType Directory -Force (Join-Path $root $d) | Out-Null }
    Copy-Item (Join-Path $Repo '.github/workflows/*.yml') (Join-Path $root '.github/workflows')
    Copy-Item (Join-Path $Repo '.github/actions/hub-mirror/action.yml') (Join-Path $root '.github/actions/hub-mirror')
    Copy-Item (Join-Path $Repo 'scripts/ci/*.sh') (Join-Path $root 'scripts/ci')
    Copy-Item (Join-Path $Repo 'scripts/ci_*.ps1') (Join-Path $root 'scripts')
    Copy-Item (Join-Path $Repo 'tests/install/*.sh') (Join-Path $root 'tests/install')
    return $root
}
# Eine Ersetzung in einer Datei der Kopie; -Says muss in der Meldung stehen (sonst waere der Fall aus anderem Grund rot).
function Test-Violation([string]$Name, [string]$File, [string]$From, [string]$To, [string]$Says) {
    $root = New-Tree
    $p = Join-Path $root $File
    $text = [System.IO.File]::ReadAllText($p, $u8) -replace "`r`n", "`n"
    if (-not $text.Contains($From)) { Check "$Name`: Vorlage gefunden" $false $From; return }
    [System.IO.File]::WriteAllText($p, $text.Replace($From, $To), $u8)
    $r = Invoke-Lint $root
    Check "rot: $Name" ($r.Code -gt 0 -and $r.Out.Contains($Says)) $r.Out
}

try {
    $ci = '.github/workflows/ci.yml'
    Test-Violation '(R) Invoke-WebRequest statt Helfer' $ci './scripts/ci_download.ps1 -Url $url -OutFile $zip' 'Invoke-WebRequest -Uri $url -OutFile $zip' 'ohne Wiederholung'
    Test-Violation '(R) curl ohne --retry-all-errors' $ci 'curl -fsSL --retry 5 --retry-all-errors "$url"' 'curl -fsSL --retry 5 "$url"' 'ohne Wiederholung'
    Test-Violation '(R) Helfer-Skript ohne Wiederholung' 'scripts/ci/install_crane.sh' ' --retry 5 --retry-all-errors' '' 'install_crane.sh'
    Test-Violation '(R) gh release download ohne Schleife' '.github/workflows/release.yml' 'until gh release download' 'gh release download' 'gh release download ohne Wiederholung'
    Test-Violation '(R) neuer Download von fester Adresse' $ci '      - name: Wizard tests (node --test)' "      - name: Install tool`n        run: curl -fsSL https://example.com/tool.sh | sh`n`n      - name: Wizard tests (node --test)" 'ohne Wiederholung'
    $anchor = '      - name: Wizard tests (node --test)'
    foreach ($c in @(
            @{ n = 'curl mit URL-Variable in eine Pipe'; run = 'curl -fsSL "$url" | tar -xz' }
            @{ n = 'curl in eine Umleitung'; run = 'curl -fsSL "$url" > tool.bin' }
            @{ n = 'curl mit -o ohne Leerzeichen'; run = 'curl -fsSL -o"$f" "$u"' }
            @{ n = 'curl --output=Datei'; run = 'curl --output=tool.bin "$u"' }
            @{ n = 'Download hinter dem Helfer in derselben Zeile'; run = './scripts/ci_download.ps1 -Url $u -OutFile a; Invoke-WebRequest -Uri $u -OutFile b' })) {
        Test-Violation "(R) $($c.n)" $ci $anchor "      - name: Install x (pinned)`n        run: |`n          $($c.run)`n`n$anchor" 'ohne Wiederholung'
    }
    Test-Violation '(C) gitleaks ohne Speicher' $ci "uses: actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9 # v6.1.0`n        with:`n          path: ~/ci-tools" "run: true`n        env:`n          path: ~/ci-tools" 'Download mit fester Version'
    Test-Violation '(C) crane-Skript ohne Speicher im Job' '.github/workflows/mirror-images.yml' 'uses: actions/cache@' 'uses: actions/nocache@' 'Download mit fester Version'
    Test-Violation '(C) Paket-Manager ohne Speicher' '.github/workflows/desktop-build.yml' "      - name: Cargo-Crates aus dem Cache`n        uses: actions/cache@" "      - name: Cargo-Crates aus dem Cache`n        uses: actions/nocache@" "Paket-Manager"
    Test-Violation '(C) npx ohne npm-Speicher (nur der Cargo-Speicher davor)' '.github/workflows/desktop-build.yml' "            ~/.npm`n            ~/AppData/Local/npm-cache`n" '' "Paket-Manager 'npx'"
    Test-Violation '(P) prek ohne PREK_HOME-Speicher' $ci 'uses: actions/cache/restore@' 'uses: actions/nocache/restore@' 'prek ohne actions/cache-Schritt auf PREK_HOME'
    Test-Violation '(D) prek --dry-run' 'scripts/ci_prek_shard.ps1' '& prek list --hook-stage $Stage --output-format json' '& prek run --all-files --hook-stage $Stage --dry-run -v' 'prek --dry-run'
    Test-Violation '(N) Setup-Schritt mit unsichtbarem Namen' $ci '- name: Install gitleaks (pinned)' '- name: Gitleaks holen' 'Setup-Zeit nicht sieht'

    # Gegenprobe: lokale Aufrufe und HTTP-Code-Proben sind keine Downloads.
    $root = New-Tree
    $p = Join-Path $root $ci
    $text = [System.IO.File]::ReadAllText($p, $u8) -replace "`r`n", "`n"
    $probe = "      - name: Probe`n        run: |`n          curl -fsS http://127.0.0.1:5001/v2/ >/dev/null`n          curl -s -o `"`$body`" -w '%{http_code}' `"https://`$dom/x`"`n          curl -sk https://ci.localhost/x -o out.txt`n`n      - name: Wizard tests (node --test)"
    [System.IO.File]::WriteAllText($p, $text.Replace('      - name: Wizard tests (node --test)', $probe), $u8)
    $r = Invoke-Lint $root
    Check 'gruen: 127.0.0.1, *.localhost und HTTP-Code-Probe' ($r.Code -eq 0) $r.Out
} finally { Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue }

if ($failed) { Write-Host "ci_download_lint_test: $failed rot" -ForegroundColor Red } else { Write-Host 'ci_download_lint_test: alles gruen' }
exit $failed
