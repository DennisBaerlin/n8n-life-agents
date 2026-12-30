#Requires -Version 7.6
# Test der Regeln L2, L8 und L9 in scripts/layout_lint.ps1. L8 (kein Mojibake): Wegwerf-Dateien mit typischen Folgen von UTF-8, das als
# Windows-1252 gelesen und wieder gespeichert wurde, muessen rot werden; echte Umlaute, Euro, Koreanisch und Ã/Â vor normalen
# Zeichen bleiben gruen. Die Proben entstehen ueber die echte Fehlkette (UTF-8-Bytes als 1252 dekodiert), diese Datei bleibt so sauber.
# Dazu L2 und L9 fuer Pakete im Dienst kern: ein Wegwerf-Repo mit kleinen Paketen und eigener Liste doubleForm (core.a, core.b, core.c),
# verglichen werden genau diese Meldungen.
# Aufruf: .\scripts\dev\layout_lint_test.ps1     Exit-Code = Anzahl roter Faelle. Kein Docker, kein Netz.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$lint = (Resolve-Path (Join-Path $PSScriptRoot '..\layout_lint.ps1')).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$cp = [System.Text.Encoding]::GetEncoding(1252)
function ConvertTo-Mojibake([string]$s) { $cp.GetString($u8.GetBytes($s)) }
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

$cases = @(
    @{ id = 'umlaut-md';    ext = 'md';   bad = $true;  text = "Hilfs-fns " + (ConvertTo-Mojibake 'dürfen') + " mit in die Datei" }
    @{ id = 'gross-sql';    ext = 'sql';  bad = $true;  text = "-- " + (ConvertTo-Mojibake 'Größe und Übertrag') }
    @{ id = 'quote-json';   ext = 'json'; bad = $true;  text = '{"t": "' + (ConvertTo-Mojibake ([string][char]0x201E + 'Hinweis' + [char]0x201C)) + '"}' }
    @{ id = 'grad-ps1';     ext = 'ps1';  bad = $true;  text = "# 21" + (ConvertTo-Mojibake '°') + "C" }
    @{ id = 'echt-md';      ext = 'md';   bad = $false; text = ('Größe, dürfen, Übertrag, 5 €, ' + [char]0x201E + 'Hinweis' + [char]0x201C + ', 21 °C, 안녕하세요') }
    @{ id = 'fremd-js';     ext = 'js';   bad = $false; text = "// São Paulo, Ãrea? nein: Ã gefolgt von O, Â-Taste" }
)
$dir = Join-Path ([System.IO.Path]::GetTempPath()) ('ll_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $dir | Out-Null
try {
    foreach ($c in $cases) {
        $f = Join-Path $dir "$($c.id).$($c.ext)"
        [System.IO.File]::WriteAllText($f, "erste Zeile`n$($c.text)`n", $u8)
        $out = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File $lint -MojibakeFile $f
        $red = ($LASTEXITCODE -ne 0)
        if ($red -ne $c.bad) { Fail "$($c.id): erwartet rot=$($c.bad), war rot=$red ($out)" }
        elseif ($c.bad -and ($out -join ' ') -notmatch [regex]::Escape("$($c.id).$($c.ext):2")) { Fail "$($c.id): Fund nennt nicht Datei:Zeile 2 ($out)" }
    }
} finally { Remove-Item -Recurse -Force $dir }

# L2/L9: Paket -> Dateien; das Manifest entsteht aus dem ersten Wert.
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$pkgs = [ordered]@{
    alt        = @('{"provides":{"tools":["a"]}}', 'build/workflows/tools/a.ps1', 'workflows/x.json')
    altleer    = @('{}', 'kern/tools/a.ts')
    neu        = @('{"runtime":"kern","provides":{"tools":["a"]}}', 'kern/tools/a.ts', 'kern/tools/lesen.ts')
    dienst     = @('{"runtime":"kern","provides":{"tools":["a"],"services":{"a":{"workflow":"agent.dienst.tool_a"}}}}', 'kern/tools/a.ts', 'build/workflows/tools/a.ps1', 'workflows/x-agent.dienst.tool_a.json')
    ohnekern   = @('{"runtime":"kern"}', 'seed/x.md')
    zweiformen = @('{"runtime":"kern","provides":{"tools":["a","weg"]}}', 'kern/tools/a.ts', 'build/workflows/tools/weg.ps1', 'workflows/x-core.a.json')
    core       = @('{"runtime":"kern"}', 'kern/tools/a.ts', 'build/workflows/core.a.ps1', 'build/workflows/core.b.ps1', 'build/workflows/tools/core.c.ps1',
                   'workflows/1-core.a.json', 'workflows/2-core.b.json', 'workflows/3-core.c.json', 'workflows/4-core.d.json', 'workflows/5-core.a.test_harness.json')
}
$want = @(
    "L2: packages/altleer/ fehlt Pflicht-Verzeichnis 'build/'."
    "L2: packages/altleer/ fehlt Pflicht-Verzeichnis 'workflows/'."
    "L2: packages/dienst/build/workflows/tools/a.ps1 -- "
    "L2: packages/dienst/workflows/x-agent.dienst.tool_a.json -- "
    "L2: packages/ohnekern/ fehlt Pflicht-Verzeichnis 'kern/'."
    "L2: packages/zweiformen/build/workflows/tools/weg.ps1 -- "
    "L2: packages/zweiformen/workflows/x-core.a.json -- "
    "L2: packages/core/build/workflows/tools/core.c.ps1 -- "
    "L2: packages/core/workflows/4-core.d.json -- "
    "L2: packages/core/workflows/5-core.a.test_harness.json -- "
    "L2: packages/core/build/workflows/ fehlt 'core.c' "
    "L9: packages/zweiformen/manifest.json nennt das Werkzeug 'weg' in provides.tools, aber kern/tools/weg.ts fehlt"
)
$box = Join-Path ([System.IO.Path]::GetTempPath()) ('ll_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $box | Out-Null
try {
    Initialize-GitSandbox $box
    $files = @{}
    $files['scripts/build/layout_lint_allowlist.json'] = '{"L8Allow":[],"L9Allow":[],"doubleForm":[{"name":"core.a"},{"name":"core.b"},{"name":"core.c"}]}'
    # Die letzten drei liest L6; ohne sie braeche der Lauf vor L9 ab.
    foreach ($rel in 'scripts/layout_lint.ps1', 'scripts/lib/lint_allowlist.ps1',
                     '.github/workflows/release.yml', 'provisioning/provision.sh', 'scripts/lib/release_images.ps1') { $files[$rel] = [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot "..\..\$rel"), $u8) }
    foreach ($p in $pkgs.Keys) {
        $files["packages/$p/manifest.json"] = $pkgs[$p][0]; $files["packages/$p/CLAUDE.md"] = "# Probe (beim Arbeiten in ``packages/$p/``)"   # lint-ignore: erfundener Pfad
        foreach ($f in $pkgs[$p][1..12]) { if ($f) { $files["packages/$p/$f"] = 'x' } }   # lint-ignore: erfundener Pfad
    }
    foreach ($rel in $files.Keys) { $to = Join-Path $box $rel; New-Item -ItemType Directory -Force (Split-Path $to) | Out-Null; [System.IO.File]::WriteAllText($to, $files[$rel], $u8) }
    git -C $box add -A 2>$null
    $out = & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $box 'scripts\layout_lint.ps1')
    $got = @($out | ForEach-Object { if ("$_" -match '\[FAIL\] (L[29]: packages/.*)$') { $Matches[1] } })
    foreach ($w in $want) { if (@($got | Where-Object { $_.StartsWith($w, [System.StringComparison]::Ordinal) }).Count -ne 1) { Fail "L2/L9: Meldung fehlt: $w" } }
    if ($got.Count -ne $want.Count) { Fail "L2/L9: erwartet $($want.Count) Meldungen, waren $($got.Count): $($got -join ' | ')" }
} finally { Remove-Item -Recurse -Force $box }

if ($fails -eq 0) { Write-Host "PASS layout_lint_test ($($cases.Count) L8-Faelle, $($pkgs.Count) Pakete fuer L2/L9)" -ForegroundColor Green }
else { Write-Host "layout_lint_test: $fails rot" -ForegroundColor Red }
exit $fails
