#Requires -Version 7.6
# build_card_renderer.ps1 -- erzeugt die mitgelieferten Fremd-Dateien des Bild-Malers provisioning/card_renderer/vendor/
# (satori + resvg-Glue als ein Buendel libs.mjs, resvg.wasm, Schrift Pretendard Regular/SemiBold, Twemoji-Teilmenge,
# Lizenztexte, vendor.lock.json mit Versionen und sha256 je Datei) und den Emoji-Waechter
# packages/core/db/migrations/R__fn_picture_emoji.sql aus packages/core/build/cards/emoji.txt.
# Weg: npm ci (package-lock.json mit integrity sha512) + esbuild in einem Wegwerf-Container (node:24-alpine, Digest aus
# provisioning/compose/compose.yml); Node gibt es nur dort, nicht auf dem Entwickler-PC. Nur dieser Lauf braucht Netz (npm).
# Die Dateien sind committet: nichts wird bei der Installation oder zur Laufzeit nachgeladen. Nach jeder Aenderung an
# package.json, vendor_entry.mjs oder emoji.txt neu laufen lassen und vendor/ + R__fn_picture_emoji.sql mit-committen.
#   .\scripts\dev\build_card_renderer.ps1            neu bauen (fehlt package-lock.json, entsteht es einmalig per npm install)
#   .\scripts\dev\build_card_renderer.ps1 -Verify    ohne Docker/Netz: sha256 aller vendor-Dateien == vendor.lock.json, keine
#                                                    fremde Datei, Emoji-Teilmenge und R__fn_picture_emoji.sql passen zu emoji.txt
#   -Verbose                                         je Datei eine Zeile
# Exit-Code 0 = ok, 1 = Abweichung (Verify) oder Fehler.
param([switch]$Verify, [switch]$Verbose)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
. (Join-Path $RepoRoot 'scripts/lib/ci_retry.ps1')   # Install-DockerImage
$SrcDir = Join-Path $RepoRoot 'provisioning/card_renderer'
$VendorDir = Join-Path $SrcDir 'vendor'
$EmojiTxt = Join-Path $RepoRoot 'packages/core/build/cards/emoji.txt'
$EmojiSql = Join-Path $RepoRoot 'packages/core/db/migrations/R__fn_picture_emoji.sql'
$LockFile = Join-Path $VendorDir 'vendor.lock.json'

# Twemoji-Dateiname: Code-Punkte in hex, ohne VS16 (U+FE0F), mit '-' verbunden (Konvention des Pakets @twemoji/svg).
function Get-EmojiList {
    $lines = [System.IO.File]::ReadAllText($EmojiTxt, $Utf8NoBom) -split "`n" | ForEach-Object { $_.Trim() } | Where-Object { $_ }
    foreach ($e in $lines) {
        $cps = @()
        for ($i = 0; $i -lt $e.Length; $i++) {
            $cp = [char]::ConvertToUtf32($e, $i)
            if ([char]::IsHighSurrogate($e[$i])) { $i++ }
            if ($cp -ne 0xFE0F) { $cps += ('{0:x}' -f $cp) }
        }
        [pscustomobject]@{ Emoji = $e; File = (($cps -join '-') + '.svg') }
    }
}
function Get-EmojiSql([object[]]$List) {
    $arr = ($List | ForEach-Object { "'" + $_.Emoji + "'" }) -join ','
    @"
-- ============================================================
-- core.fn_picture_emoji() (READ, IMMUTABLE) — Zeichen, fuer die der Bild-Maler ein Bild mitliefert
--   GENERIERT von scripts/dev/build_card_renderer.ps1 aus packages/core/build/cards/emoji.txt, nie hand-editieren.
--   Waechter: jedes Zeichen jeder <pkg>.fn_*_emoji_choices()/fn_*_symbol_choices() steht hier (sonst fehlte es im Bild).
--   RUECKGABE: text[] (Schreibweise wie emoji.txt, mit VS16 wo die Datei es traegt)
--   Tests: tests/db/core/test_fn_picture_emoji.sql
-- ============================================================
CREATE OR REPLACE FUNCTION core.fn_picture_emoji()
RETURNS text[] LANGUAGE sql IMMUTABLE AS `$`$
    SELECT ARRAY[$arr]::text[];
`$`$;

"@
}
function Get-Sha256([string]$Path) {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try { -join ($sha.ComputeHash([System.IO.File]::ReadAllBytes($Path)) | ForEach-Object { $_.ToString('x2') }) } finally { $sha.Dispose() }
}
function Get-VendorFiles {
    Get-ChildItem $VendorDir -Recurse -File | Where-Object { $_.FullName -ne $LockFile } |
        ForEach-Object { $_.FullName.Substring($VendorDir.Length + 1).Replace('\', '/') } | Sort-Object
}

if ($Verify) {
    $bad = 0
    function Bad([string]$m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:bad++ }
    if (-not (Test-Path $LockFile)) { Bad 'vendor/vendor.lock.json fehlt'; exit 1 }
    $lock = [System.IO.File]::ReadAllText($LockFile, $Utf8NoBom) | ConvertFrom-Json
    $want = @{}; foreach ($p in $lock.files.PSObject.Properties) { $want[$p.Name] = $p.Value }
    $have = @(Get-VendorFiles)
    foreach ($f in $have) {
        if (-not $want.ContainsKey($f)) { Bad "fremde Datei ohne Sperr-Eintrag: vendor/$f"; continue }
        $h = Get-Sha256 (Join-Path $VendorDir $f)
        if ($h -ne $want[$f]) { Bad "Pruefsumme weicht ab: vendor/$f" } elseif ($Verbose) { Write-Host "  ok vendor/$f" -ForegroundColor DarkGray }
    }
    foreach ($f in $want.Keys) { if ($have -notcontains $f) { Bad "fehlt: vendor/$f" } }
    $list = @(Get-EmojiList)
    $emojiHave = @($have | Where-Object { $_ -like 'emoji/*' } | ForEach-Object { $_.Substring(6) } | Sort-Object)
    $emojiWant = @($list | ForEach-Object { $_.File } | Sort-Object -Unique)
    if (($emojiHave -join ',') -ne ($emojiWant -join ',')) { Bad "Emoji-Teilmenge passt nicht zu emoji.txt (neu bauen)" }
    $sql = if (Test-Path $EmojiSql) { [System.IO.File]::ReadAllText($EmojiSql, $Utf8NoBom) } else { '' }
    if ($sql -ne (Get-EmojiSql $list)) { Bad 'R__fn_picture_emoji.sql passt nicht zu emoji.txt (neu bauen)' }
    # Gleiche Regel wie die CRLF-Pruefung des master-Images (grep -rlI): eine Text-Datei (ohne NUL-Byte) unter provisioning/
    # traegt kein CR, sonst scheitert der Bau des Images. vendor/ ist -text (Pruefsummen), also schuetzt kein eol=lf.
    foreach ($f in @($have) + @('vendor.lock.json')) {
        $b = [System.IO.File]::ReadAllBytes((Join-Path $VendorDir $f))
        if (([Array]::IndexOf($b, [byte]0) -lt 0) -and ([Array]::IndexOf($b, [byte]13) -ge 0)) { Bad "Zeilenende CR in Text-Datei: vendor/$f (neu bauen)" }
    }
    if ($bad) { Write-Host "build_card_renderer -Verify: $bad Abweichung(en)" -ForegroundColor Red; exit 1 }
    Write-Host "build_card_renderer -Verify: $($have.Count) Dateien, $($list.Count) Emoji passen" -ForegroundColor Green
    exit 0
}

$compose = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning/compose/compose.yml'), $Utf8NoBom)
$m = [regex]::Match($compose, 'node:24-alpine@sha256:[0-9a-f]{64}')
if (-not $m.Success) { throw 'node:24-alpine-Digest in provisioning/compose/compose.yml nicht gefunden' }
$image = $m.Value

$work = Join-Path ([System.IO.Path]::GetTempPath()) ('lifeagents_cards_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    foreach ($f in 'package.json', 'package-lock.json', 'vendor_entry.mjs') {
        $p = Join-Path $SrcDir $f
        if (Test-Path $p) { Copy-Item $p (Join-Path $work $f) }
    }
    $list = @(Get-EmojiList)
    [System.IO.File]::WriteAllText((Join-Path $work 'emoji.json'), (ConvertTo-Json @($list | ForEach-Object { $_.File }) -Compress), $Utf8NoBom)
    # Im Container: Abhaengigkeiten genau nach Sperrdatei, Buendel, Kopien; Lizenztexte aus den Paketen selbst.
    $script = @'
set -eu
cd /work
if [ -f package-lock.json ]; then npm ci --ignore-scripts --no-audit --no-fund >/dev/null; else npm install --ignore-scripts --no-audit --no-fund >/dev/null; fi
mkdir -p out/fonts out/emoji
./node_modules/.bin/esbuild vendor_entry.mjs --bundle --format=esm --platform=node --target=node24 --legal-comments=none --log-level=warning --outfile=out/libs.mjs
cp node_modules/@resvg/resvg-wasm/index_bg.wasm out/resvg.wasm
cp node_modules/pretendard/dist/public/static/Pretendard-Regular.otf node_modules/pretendard/dist/public/static/Pretendard-SemiBold.otf out/fonts/
node -e '
const fs = require("fs");
for (const f of JSON.parse(fs.readFileSync("emoji.json", "utf8"))) fs.copyFileSync("node_modules/@twemoji/svg/" + f, "out/emoji/" + f);
const pk = (n) => JSON.parse(fs.readFileSync("node_modules/" + n + "/package.json", "utf8"));
const findLic = (d, depth) => {
  for (const x of fs.readdirSync(d, { withFileTypes: true })) if (x.isFile() && /^(licen[cs]e|ofl)/i.test(x.name)) return d + "/" + x.name;
  if (depth > 0) for (const x of fs.readdirSync(d, { withFileTypes: true })) if (x.isDirectory() && x.name !== "node_modules") { const f = findLic(d + "/" + x.name, depth - 1); if (f) return f; }
  return null;
};
const lock = JSON.parse(fs.readFileSync("package-lock.json", "utf8"));
const runtime = Object.entries(lock.packages).filter(([k, x]) => k && !x.dev).map(([k]) => k.replace(/^.*node_modules\//, "")).sort();
const v = Object.fromEntries(runtime.concat(["esbuild"]).map((n) => [n, pk(n).version]));
fs.writeFileSync("out/versions.json", JSON.stringify(v, null, 2) + "\n");
let t = "Third-party files of the card renderer (unmodified sources; satori and its dependencies bundled by esbuild into libs.mjs). Built by scripts/dev/build_card_renderer.ps1.\n";
const txt = Object.fromEntries(runtime.map((n) => { const f = findLic("node_modules/" + n, 2); return [n, f ? fs.readFileSync(f, "utf8").replace(/\r\n?/g, "\n").trim() : ""]; }));
const lic = (n) => pk(n).license || "see package";
const full = {}; for (const n of runtime) if (txt[n] && !full[lic(n)]) full[lic(n)] = n;
for (const n of runtime) {
  t += "\n==== " + n + " " + pk(n).version + " (" + lic(n) + ")\n\n";
  t += txt[n] ? txt[n] + "\n" : "The npm package ships no license file; license field: " + lic(n) + (full[lic(n)] ? " (full text in this file under " + full[lic(n)] + ")" : "") + ".\n";
}
t += "\n==== Twemoji graphics (emoji/*.svg)\n\nCopyright Twitter, Inc and other contributors (jdecked/twemoji). Graphics licensed under CC-BY 4.0: https://creativecommons.org/licenses/by/4.0/\n";
fs.writeFileSync("out/THIRD_PARTY_LICENSES", t);
'
'@
    [System.IO.File]::WriteAllText((Join-Path $work 'build.sh'), $script.Replace("`r`n", "`n"), $Utf8NoBom)
    $env:MSYS_NO_PATHCONV = '1'
    Install-DockerImage $image   # Laden mit Wiederholung bei Netzfehlern, dann erst `docker run`
    & docker run --rm -v "${work}:/work" $image sh /work/build.sh
    if ($LASTEXITCODE -ne 0) { throw "Bau im Container fehlgeschlagen (Exit $LASTEXITCODE)" }

    $out = Join-Path $work 'out'
    $versions = [System.IO.File]::ReadAllText((Join-Path $out 'versions.json'), $Utf8NoBom) | ConvertFrom-Json
    Remove-Item (Join-Path $out 'versions.json')
    if (-not (Test-Path (Join-Path $SrcDir 'package-lock.json'))) { Copy-Item (Join-Path $work 'package-lock.json') (Join-Path $SrcDir 'package-lock.json') }
    if (Test-Path $VendorDir) { Remove-Item $VendorDir -Recurse -Force }
    Copy-Item $out $VendorDir -Recurse
    $readme = "# Bild-Maler: mitgelieferte Fremd-Dateien`n`nGENERIERT von ``scripts/dev/build_card_renderer.ps1``, nie hand-editieren. " +
        "Pruefsummen in ``vendor.lock.json``, Lizenzen in ``THIRD_PARTY_LICENSES``.`n`n| Paket | Version |`n|---|---|`n" +
        (($versions.PSObject.Properties | ForEach-Object { "| ``$($_.Name)`` | $($_.Value) |" }) -join "`n") + "`n"
    [System.IO.File]::WriteAllText((Join-Path $VendorDir 'README.md'), $readme, $Utf8NoBom)
    $files = [ordered]@{}
    foreach ($f in @(Get-VendorFiles)) {
        $files[$f] = Get-Sha256 (Join-Path $VendorDir $f)
        if ($Verbose) { Write-Host "  vendor/$f" -ForegroundColor DarkGray }
    }
    $lockObj = [ordered]@{ '_comment' = 'GENERIERT von scripts/dev/build_card_renderer.ps1 (sha256 je Datei); -Verify prueft.'; versions = $versions; files = $files }
    # ConvertTo-Json schreibt unter Windows CRLF; vendor/ ist -text, die Datei landet so im Image (CRLF-Pruefung, -Verify oben)
    [System.IO.File]::WriteAllText($LockFile, ((ConvertTo-Json $lockObj -Depth 4).Replace("`r`n", "`n") + "`n"), $Utf8NoBom)
    [System.IO.File]::WriteAllText($EmojiSql, (Get-EmojiSql $list), $Utf8NoBom)
    Write-Host "build_card_renderer: $($files.Count) Dateien in provisioning/card_renderer/vendor/, $($list.Count) Emoji" -ForegroundColor Green
} finally {
    Remove-Item $work -Recurse -Force -ErrorAction SilentlyContinue
}
