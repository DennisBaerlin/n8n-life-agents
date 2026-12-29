#Requires -Version 7.6
# privacy_lint_test.ps1 -- Regressionstest fuer scripts/privacy_lint.ps1 und scripts/owner_fact_lint.ps1 in einem Wegwerf-Repo
# (mit Worktree), dazu die Schreibweisen aus lib/privacy_terms.ps1. Alle Werte sind erfunden. Kein Substrat, kein Netz, kein LLM;
# prek startet ihn, sobald eine dieser Dateien sich aendert.
# Usage:  .\scripts\dev\privacy_lint_test.ps1
# Exit-Code = Anzahl Fehler.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$u8 = New-Object System.Text.UTF8Encoding($false)
$Lint = Join-Path $PSScriptRoot '..\privacy_lint.ps1'
$failed = 0
$passed = 0
$SandboxLib = Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1'
. $SandboxLib
Clear-GitEnvironment

function Write-Utf8([string]$Path, [string]$Text) {
    New-Item -ItemType Directory -Force (Split-Path $Path) | Out-Null
    [System.IO.File]::WriteAllText($Path, $Text, $u8)
}
# git ohne PowerShell-Fehler bei stderr-Text; Exit != 0 bricht den Testlauf ab.
function Invoke-TestGit([string]$Dir, [string[]]$GitArgs) {
    & git -C $Dir -c user.name=Test -c user.email=test@example.com -c core.autocrlf=false @GitArgs *> $null
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') fehlgeschlagen" }
}
# Legt ein Wegwerf-Repo an: getrackte Datei, Lint unter scripts/, .local/.env ignoriert. Liefert den Pfad.
function New-TestRepo([string]$Tracked = 'nichts Besonderes') {
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ('plt_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
    New-Item -ItemType Directory -Force $dir | Out-Null
    Initialize-GitSandbox $dir
    Write-Utf8 (Join-Path $dir '.gitignore') ".local/`n.env`n"
    Write-Utf8 (Join-Path $dir 'doc.txt') "$Tracked`n"
    Copy-Item $Lint (New-Item -ItemType Directory -Force (Join-Path $dir 'scripts')).FullName
    # Der Lint liest seine Ausnahmen ueber den Leser aus scripts/build (scripts/lib/lint_allowlist.ps1).
    Copy-Item (Join-Path $PSScriptRoot '..\lib\lint_allowlist.ps1') (New-Item -ItemType Directory -Force (Join-Path $dir 'scripts\lib')).FullName
    Copy-Item (Join-Path $PSScriptRoot '..\build\privacy_lint_allowlist.json') (New-Item -ItemType Directory -Force (Join-Path $dir 'scripts\build')).FullName
    Invoke-TestGit $dir @('add', '-A')
    Invoke-TestGit $dir @('commit', '-q', '-m', 'test')
    $dir
}
function Add-TestWorktree([string]$Repo) {
    $wt = "$Repo-wt"
    Invoke-TestGit $Repo @('worktree', 'add', '-q', '-b', 'wt', $wt)
    $wt
}
# Startet das Lint als eigenen Prozess; liefert den Exit-Code.
function Invoke-TestLint([string]$Dir, [hashtable]$Environment = @{}, [string[]]$LintArgs = @()) {
    $saved = @{}
    # Auch die Bereichs-Variablen eines `prek run --from-ref/--to-ref`: -Outgoing laese sonst Refs des echten Repos im Wegwerf-Repo.
    foreach ($k in @('CI', 'GITHUB_ACTIONS', 'PRE_COMMIT_FROM_REF', 'PRE_COMMIT_TO_REF') + @($Environment.Keys)) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); Set-Item "Env:$k" $null }
    foreach ($k in $Environment.Keys) { Set-Item "Env:$k" $Environment[$k] }
    try { & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Dir 'scripts\privacy_lint.ps1') @LintArgs *> $null; $code = $LASTEXITCODE }
    finally {
        foreach ($k in $saved.Keys) { Set-Item "Env:$k" $saved[$k] }
    }
    $code
}
function Assert-Lint([string]$Name, [bool]$ExpectFail, [int]$Code) {
    if (($Code -ne 0) -eq $ExpectFail) { $script:passed++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:failed++; Write-Host "  [FAIL] $Name (Exit $Code)" -ForegroundColor Red }
}
function Remove-TestRepo([string]$Repo) {
    foreach ($d in @("$Repo-wt", $Repo)) { if (Test-Path $d) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue } }
}

Write-Host 'privacy_lint_test: Sandbox trifft nie das echte Repo'
# (0) Wie im Commit-Hook: GIT_DIR & Co. zeigen auf ein "echtes" Repo (hier ein Wegwerf-Repo). Ein eigener Prozess legt ein Test-Repo an.
function Get-RepoFingerprint([string]$Repo) {
    $md5 = [System.Security.Cryptography.MD5]::Create()
    (@('config', 'index', 'HEAD') | ForEach-Object { -join ($md5.ComputeHash([System.IO.File]::ReadAllBytes((Join-Path $Repo ".git\$_"))) | ForEach-Object { $_.ToString('x2') }) }) -join '/'
}
function Invoke-SandboxProbe([string]$Real, [string]$Target, [bool]$ClearEnv) {
    $clear = if ($ClearEnv) { 'Clear-GitEnvironment;' } else { '' }
    $probe = ". '$SandboxLib'; $clear Initialize-GitSandbox '$Target'; Set-Content (Join-Path '$Target' 'a.txt') x; & git -C '$Target' add -A"
    $saved = @{}
    foreach ($k in 'GIT_DIR', 'GIT_INDEX_FILE', 'GIT_WORK_TREE') { $saved[$k] = [Environment]::GetEnvironmentVariable($k) }
    Set-Item Env:GIT_DIR (Join-Path $Real '.git')
    Set-Item Env:GIT_INDEX_FILE (Join-Path $Real '.git\index')
    Set-Item Env:GIT_WORK_TREE $Real
    try { & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -Command "`$ErrorActionPreference = 'Stop'; $probe" *> $null; $code = $LASTEXITCODE }
    finally {
        foreach ($k in $saved.Keys) { Set-Item "Env:$k" $saved[$k] }
    }
    $code
}
$real = New-TestRepo 'echtes Repo'
$fingerprint = Get-RepoFingerprint $real
$target = Join-Path ([System.IO.Path]::GetTempPath()) ('plt_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
New-Item -ItemType Directory -Force $target | Out-Null
$code = Invoke-SandboxProbe $real $target $true
Assert-Lint 'Hook-Umgebung geleert: Test-Repo entsteht' $false $code
Assert-Lint 'Hook-Umgebung geleert: echtes Repo unveraendert (config, Index, HEAD)' $false $(if ((Get-RepoFingerprint $real) -eq $fingerprint) { 0 } else { 1 })
Assert-Lint 'Hook-Umgebung geleert: Repo liegt im Temp-Ordner' $false $(if (Test-Path -LiteralPath (Join-Path $target '.git\config')) { 0 } else { 1 })
Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
# Gegenprobe: Ohne Leeren trifft git das "echte" Repo; die Sicherung bricht ab, bevor etwas in dessen Index landet.
$real2 = New-TestRepo 'echtes Repo'
$indexBefore = (Get-RepoFingerprint $real2) -split '/' | Select-Object -Index 1
$target = Join-Path ([System.IO.Path]::GetTempPath()) ('plt_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
New-Item -ItemType Directory -Force $target | Out-Null
Assert-Lint 'Gegenprobe ohne Leeren: Sicherung bricht ab' $true (Invoke-SandboxProbe $real2 $target $false)
$indexAfter = (Get-RepoFingerprint $real2) -split '/' | Select-Object -Index 1
Assert-Lint 'Gegenprobe ohne Leeren: Index des echten Repos unveraendert' $false $(if ($indexBefore -eq $indexAfter) { 0 } else { 1 })
Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
Remove-TestRepo $real
Remove-TestRepo $real2

Write-Host 'privacy_lint_test: Liste und Haupt-Checkout'
$RealEnv = "OWNER_CHAT_ID=12345678`n"
$ZeroEnv = "OWNER_CHAT_ID=0`n"

# (1) Haupt-Checkout mit Liste: Treffer sperrt, ohne Treffer gruen
$r = New-TestRepo 'der Wert Zauberwort steht hier'
Write-Utf8 (Join-Path $r '.env') $RealEnv
Write-Utf8 (Join-Path $r '.local\privacy_denylist.txt') "Zauberwort`n"
Assert-Lint 'Haupt-Checkout: Treffer sperrt' $true (Invoke-TestLint $r)
# (2) Worktree ohne eigene Kopie und ohne .env: die Liste des Haupt-Checkouts gilt
$wt = Add-TestWorktree $r
Assert-Lint 'Worktree ohne Kopie: Liste des Haupt-Checkouts gilt' $true (Invoke-TestLint $wt)
Remove-TestRepo $r

$r = New-TestRepo 'nichts Besonderes'
Write-Utf8 (Join-Path $r '.env') $RealEnv
Write-Utf8 (Join-Path $r '.local\privacy_denylist.txt') "Zauberwort`n"
Assert-Lint 'Haupt-Checkout: ohne Treffer gruen' $false (Invoke-TestLint $r)
$wt = Add-TestWorktree $r
Assert-Lint 'Worktree: ohne Treffer gruen' $false (Invoke-TestLint $wt)
Remove-TestRepo $r

# (3) Alte Kopie im Worktree zaehlt nicht: neuer Wert steht nur im Haupt-Checkout
$r = New-TestRepo 'der Wert Neuwort steht hier'
Write-Utf8 (Join-Path $r '.env') $RealEnv
Write-Utf8 (Join-Path $r '.local\privacy_denylist.txt') "Neuwort`n"
$wt = Add-TestWorktree $r
Write-Utf8 (Join-Path $wt '.local\privacy_denylist.txt') "Altwort`n"
Assert-Lint 'Worktree mit alter Kopie: Haupt-Checkout zaehlt' $true (Invoke-TestLint $wt)
Remove-TestRepo $r

# (4) Liste fehlt: Mitwirkende und CI pruefen nur generisch, gesperrt wird nur mit echter Chat-ID (Owner-Maschine)
$r = New-TestRepo
Assert-Lint 'Mitwirkende: ohne Liste, ohne .env nur generisch' $false (Invoke-TestLint $r)
$wt = Add-TestWorktree $r
Assert-Lint 'Mitwirkende: Worktree ohne Liste, ohne .env nur generisch' $false (Invoke-TestLint $wt)
Assert-Lint 'ohne Liste in CI: nur generisch' $false (Invoke-TestLint $r @{ CI = 'true' })
Write-Utf8 (Join-Path $r '.env') $ZeroEnv
Assert-Lint 'ohne Liste, OWNER_CHAT_ID=0: nur generisch' $false (Invoke-TestLint $r)
Assert-Lint 'Worktree ohne Liste, Haupt-Checkout OWNER_CHAT_ID=0: nur generisch' $false (Invoke-TestLint $wt)
Write-Utf8 (Join-Path $r '.env') $RealEnv
Assert-Lint 'ohne Liste, echte Chat-ID: sperrt' $true (Invoke-TestLint $r)
# Auch ohne Liste bleiben die generischen Regeln scharf (Mitwirkende und CI)
Remove-TestRepo $r
$r = New-TestRepo ('Adresse 192.168.' + '178.99 im Text')
Assert-Lint 'Mitwirkende: generische Regel sperrt weiter' $true (Invoke-TestLint $r)
Assert-Lint 'CI: generische Regel sperrt weiter' $true (Invoke-TestLint $r @{ CI = 'true' })
Remove-TestRepo $r

Write-Host 'privacy_lint_test: erzeugte Liste und Schreibweisen'
# (5) Die erzeugte Liste zaehlt wie die handgepflegte, auch im Worktree; -ExtraTermsFile gilt nur fuer diesen Lauf
$r = New-TestRepo 'der Wert Instanzwort steht hier'
Write-Utf8 (Join-Path $r '.env') $RealEnv
Write-Utf8 (Join-Path $r '.local\privacy_denylist.txt') "Zauberwort`n"
Assert-Lint 'ohne erzeugte Liste gruen' $false (Invoke-TestLint $r)
$extra = Join-Path $r '.local\vorschau.txt'
Write-Utf8 $extra "Instanzwort`n"
Assert-Lint 'Vorschau-Begriffe sperren den Lauf' $true (Invoke-TestLint $r @{} @('-ExtraTermsFile', $extra))
Write-Utf8 (Join-Path $r '.local\privacy_denylist.generated.txt') "# Kommentar`nInstanzwort`n"
Assert-Lint 'erzeugte Liste sperrt' $true (Invoke-TestLint $r)
$wt = Add-TestWorktree $r
Assert-Lint 'erzeugte Liste sperrt im Worktree' $true (Invoke-TestLint $wt)
Remove-TestRepo $r

# (6) Schreibweisen je Art
. (Join-Path $PSScriptRoot '..\lib\privacy_terms.ps1')
function Assert-Variants([string]$Name, [string]$Kind, [string]$Value, [string[]]$Expected) {
    $got = @(Get-PrivacyTermVariants $Kind $Value | Sort-Object)
    $want = @($Expected | Sort-Object)
    if (($got -join '|') -ceq ($want -join '|')) { $script:passed++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:failed++; Write-Host "  [FAIL] $Name" -ForegroundColor Red }
}
Assert-Variants 'Betrag in allen Schreibweisen' 'amount' '1234.50' @('1234.50', '1234,50', '1.234,50')
Assert-Variants 'Betrag negativ wie positiv' 'amount' '-7654.32' @('7654.32', '7654,32', '7.654,32')
Assert-Variants 'Stueckzahl ohne nachlaufende Nullen' 'amount' '0.12345000' @('0.12345', '0,12345')
Assert-Variants 'Datum ISO und deutsch' 'date' '2001-02-03' @('2001-02-03', '03.02.2001')
Assert-Variants 'Nummer roh und ohne Trenner' 'id' 'DE00 1234 5678' @('DE00 1234 5678', 'DE0012345678')
Assert-Variants 'zu kurze Nummer faellt weg' 'id' '123' @()
Assert-Variants 'zu kurzer Name faellt weg' 'name' 'Al' @()

Write-Host 'privacy_lint_test: Beugung und Zusammensetzung'
# (7) Getrackter Baum und Text-Modus: Beugungsform und Bezeichner treffen, ein laengeres Wort mit gleichem Anfang nicht
function Assert-Word([string]$Name, [bool]$ExpectFail, [string]$Text) {
    $r = New-TestRepo $Text
    Write-Utf8 (Join-Path $r '.env') $RealEnv
    Write-Utf8 (Join-Path $r '.local\privacy_denylist.txt') "Zauberwort`n"
    Assert-Lint "Baum: $Name" $ExpectFail (Invoke-TestLint $r)
    $file = Join-Path $r '.local\text.txt'
    Write-Utf8 $file "$Text`n"
    Assert-Lint "Text: $Name" $ExpectFail (Invoke-TestLint $r @{} @('-TextFile', $file))
    Remove-TestRepo $r
}
Assert-Word 'Besitzform' $true 'das ist Zauberworts Akte'
Assert-Word 'Besitzform mit Apostroph' $true "das ist Zauberwort's Akte"
Assert-Word 'Bezeichner hinten' $true 'der Schluessel zauberwort_abschnitt'
Assert-Word 'Bezeichner vorn' $true 'der Schluessel alt_zauberwort'
Assert-Word 'Grossschreibung' $true 'ZAUBERWORT steht hier'
Assert-Word 'laengeres Wort' $false 'die Zauberwortliste und die Zauberworte'
Assert-Word 'Wort mit gleichem Ende' $false 'das Ueberzauberwort bleibt'

Write-Host 'privacy_lint_test: Benutzerpfade in jeder Schreibweise'
# (7c) Baum und Text-Modus (Probe-Berichte laufen ueber -TextFile). Pfade zusammengesetzt, damit diese Datei sich selbst nicht meldet.
function Assert-UserPath([string]$Name, [bool]$ExpectFail, [string]$Text) {
    $r = New-TestRepo $Text
    Write-Utf8 (Join-Path $r '.env') $RealEnv
    Write-Utf8 (Join-Path $r '.local\privacy_denylist.txt') "Zauberwort`n"
    Assert-Lint "Baum: $Name" $ExpectFail (Invoke-TestLint $r)
    $file = Join-Path $r '.local\text.txt'
    Write-Utf8 $file "$Text`n"
    Assert-Lint "Text: $Name" $ExpectFail (Invoke-TestLint $r @{} @('-TextFile', $file))
    Remove-TestRepo $r
}
$usersSeg = 'Us' + 'ers'
Assert-UserPath 'Laufwerk-Pfad' $true ('log in C:\' + $usersSeg + '\probe\x.txt')
Assert-UserPath 'Git-Bash-Pfad' $true ('cd /c/' + $usersSeg + '/probe/repo')
Assert-UserPath 'Git-Bash-Pfad in Anfuehrung' $true ('"/d/' + $usersSeg + '/probe"')
Assert-UserPath 'WSL-Pfad' $true ('ls /mnt/c/' + $usersSeg + '/probe')
Assert-UserPath 'Systempfad bleibt frei' $false 'ls /usr/local/bin'
Assert-UserPath 'URL mit Benutzer-Segment bleibt frei' $false ('siehe https://example.com/a/' + $usersSeg + '/b')
Assert-UserPath 'Pfad ohne Namen bleibt frei' $false ('C:\' + $usersSeg + '\<name>')

Write-Host 'privacy_lint_test: Binaerdateien und Branch-Namen'
# (9) Binaerdateien nur in den erlaubten Ablagen; PDF und Excel werden gelesen
Add-Type -AssemblyName System.IO.Compression.FileSystem
function New-TestXlsx([string]$Path, [string]$Text) {
    New-Item -ItemType Directory -Force (Split-Path $Path) | Out-Null
    $zip = [System.IO.Compression.ZipFile]::Open($Path, 'Create')
    try {
        $w = New-Object System.IO.StreamWriter($zip.CreateEntry('xl/sharedStrings.xml').Open(), $u8)
        try { $w.Write("<sst><si><t>$Text</t></si></sst>") } finally { $w.Dispose() }
    } finally { $zip.Dispose() }
}
function Assert-Binary([string]$Name, [bool]$ExpectFail, [string[]]$RelParts, [string]$Text) {
    $r = New-TestRepo
    Write-Utf8 (Join-Path $r '.env') $RealEnv
    Write-Utf8 (Join-Path $r '.local\privacy_denylist.txt') "Zauberwort`n"
    $file = Join-Path $r ($RelParts -join '\')
    if ($file -match '\.xlsx$') { New-TestXlsx $file $Text } else { Write-Utf8 $file "%PDF (Inhalt: $Text)`n" }
    Invoke-TestGit $r @('add', '-A')
    Assert-Lint $Name $ExpectFail (Invoke-TestLint $r)
    Remove-TestRepo $r
}
Assert-Binary 'Bild ausserhalb der Ablagen' $true @('docs', 'neu.png') 'x'
Assert-Binary 'Bild in erlaubter Ablage' $false @('docs', 'site', 'static', 'img', 'neu.png') 'x'
Assert-Binary 'PDF ohne Treffer' $false @('tests', 'mock_telegram', 'docs', 'a.pdf') 'nichts'
Assert-Binary 'PDF mit Treffer' $true @('tests', 'mock_telegram', 'docs', 'a.pdf') 'Zauberwort'
Assert-Binary 'Excel ohne Treffer' $false @('tests', 'mock_telegram', 'docs', 'a.xlsx') 'nichts'
Assert-Binary 'Excel mit Treffer' $true @('tests', 'mock_telegram', 'docs', 'a.xlsx') 'Zauberwort'

# (10) -Outgoing prueft den Branch-Namen
$r = New-TestRepo
Write-Utf8 (Join-Path $r '.env') $RealEnv
Write-Utf8 (Join-Path $r '.local\privacy_denylist.txt') "Zauberwort`n"
$bare = "$r-wt"
Invoke-TestGit $r @('init', '-q', '--bare', $bare)
Invoke-TestGit $r @('remote', 'add', 'origin', $bare)
Assert-Lint '-Outgoing: harmloser Branch' $false (Invoke-TestLint $r @{} @('-Outgoing'))
Assert-Lint '-Outgoing: Zielname des Pushs' $true (Invoke-TestLint $r @{ PRE_COMMIT_REMOTE_BRANCH = 'feat/zauberwort-fix' } @('-Outgoing'))
Invoke-TestGit $r @('checkout', '-q', '-b', 'feat/zauberwort-fix')
Assert-Lint '-Outgoing: aktueller Branch' $true (Invoke-TestLint $r @{} @('-Outgoing'))
Remove-TestRepo $r

Write-Host 'privacy_lint_test: Baum-Modus, gebuendeltes Regex gegen Einzel-Teilstring (gleiche Funde auf einem Korpus)'
# (7b) Der Baum-Modus sucht per git grep -P mit einem Regex statt je Begriff per -F; Schutz = dieselben Funde. Alle Begriffe erfunden.
$uml = [char]0xFC; $ae = [char]0xE4; $euro = [char]0x20AC; $dash = [char]0x2013
$corpusTerms = @('Zauberwort', "Gr${uml}nfink", 'ab-cd 12', 'x@probe.test', '12345.67', "K${ae}se$euro", 'Kleinst')
$corpusFiles = [ordered]@{
    'a.txt' = "Zauberwort steht hier`nZAUBERWORT in Gross`nein Zauberworts Akte`nZauberworte sind kein Treffer`nzauberwort_key`nnichts`n"
    'b.txt' = "Der GR$([char]0xDC)NFINK singt`ngr${uml}nfinks Nest`nGr${uml}nfinken sind erlaubt`nuegr${uml}nfink`n"
    'c.md'  = "Mail x@probe.test oder <X@PROBE.TEST>`nwert 12345.67 hier`nwert 112345.67x`nsteht ab-cd 12 da`nab-cd 123`n"
    'd.txt' = "Nach #Tag folgt Text`n${dash}K${ae}se$euro$dash`n$([char]0xE2)K${ae}se$euro`nKleinst und Kleinstes`nKleinstadt`n"
    'e.txt' = "Zauberwort${dash}Lob`n${dash}zauberwort$dash`n"
}
# Funde = Quelle:Zeile aller "Wert aus ..."-Meldungen eines Laufs (Meldungen nennen nie den Wert selbst).
function Get-CorpusFinds([string]$Repo, [hashtable]$Environment) {
    $saved = @{}
    foreach ($k in $Environment.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k); Set-Item "Env:$k" $Environment[$k] }
    try { $out = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Repo 'scripts\privacy_lint.ps1') 2>&1 | ForEach-Object { "$_" }) }
    finally { foreach ($k in $saved.Keys) { Set-Item "Env:$k" $saved[$k] } }
    @($out | Where-Object { $_ -match 'Wert aus \.local' } | ForEach-Object { ($_ -replace '^.*bzw\. \.env:?\s*', '').Trim() } | Where-Object { $_ -like 'corpus/*' } | Sort-Object -Unique)
}
$r = New-TestRepo
Write-Utf8 (Join-Path $r '.env') $RealEnv
Write-Utf8 (Join-Path $r '.local\privacy_denylist.txt') (($corpusTerms -join "`n") + "`n")
foreach ($f in $corpusFiles.Keys) { Write-Utf8 (Join-Path $r "corpus\$f") $corpusFiles[$f] }
# Latin-1-Datei (kein gueltiges UTF-8): -P darf daran nicht still blind werden, sonst greift der Rueckfall auf -F.
[System.IO.File]::WriteAllBytes((Join-Path $r 'corpus\latin1.txt'), [byte[]](0x4B, 0xE4, 0x73, 0x65, 0x0A) + [System.Text.Encoding]::ASCII.GetBytes("Zauberwort`n"))
Invoke-TestGit $r @('add', '-A')
$viaPcre = Get-CorpusFinds $r @{}
$viaPcreC = Get-CorpusFinds $r @{ LC_ALL = 'C' }
$viaFixed = Get-CorpusFinds $r @{ PRIVACY_LINT_NO_PCRE = '1' }
$expectedFinds = @('corpus/a.txt:1', 'corpus/a.txt:2', 'corpus/a.txt:3', 'corpus/a.txt:5', 'corpus/b.txt:1', 'corpus/b.txt:2', 'corpus/c.md:1', 'corpus/c.md:2', 'corpus/c.md:4',
    'corpus/d.txt:2', 'corpus/d.txt:3', 'corpus/d.txt:4', 'corpus/e.txt:1', 'corpus/e.txt:2', 'corpus/latin1.txt:2')
$same = { param($a, $b) if ((@($a | Sort-Object -Unique) -join '|') -ceq (@($b | Sort-Object -Unique) -join '|')) { 0 } else { 1 } }
Assert-Lint 'Korpus: gebuendeltes Regex findet genau die erwarteten Zeilen' $false (& $same $viaPcre $expectedFinds)
Assert-Lint 'Korpus: dieselben Funde wie der Einzel-Teilstring-Weg' $false (& $same $viaPcre $viaFixed)
Assert-Lint 'Korpus: dieselben Funde mit LC_ALL=C' $false (& $same $viaPcreC $viaPcre)
# Selbstprobe: liest PCRE einen aktiven Begriff anders als .NET (hier simuliert: das Muster kennt 'Zauberwort' nicht), faellt der Lauf auf
# den alten Weg zurueck und meldet den Fund trotzdem; die Ausgabe nennt weder Begriff noch Zeile der Probe, die Temp-Datei ist weg.
# Gezaehlt wird in einem eigenen Temp-Ordner (TEMP/TMP/TMPDIR zeigen waehrend der Probe dorthin): im gemeinsamen Temp-Ordner des Runners
# stuenden auch die plp_-Ordner eines gleichzeitig laufenden privacy_lint eines anderen Hakens, und die Probe waere zufaellig rot.
function Get-PlpCount { @(Get-ChildItem ([System.IO.Path]::GetTempPath()) -Directory -Filter 'plp_*' -ErrorAction SilentlyContinue).Count }
$sharedTmp = [System.IO.Path]::GetTempPath()
$ownTmp = Join-Path $sharedTmp ('plt_tmp_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
$foreignTmp = Join-Path $sharedTmp ('plp_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Force $ownTmp | Out-Null
$savedTmp = @{}
foreach ($k in 'TEMP', 'TMP', 'TMPDIR') { $savedTmp[$k] = [Environment]::GetEnvironmentVariable($k) }
try {
    foreach ($k in $savedTmp.Keys) { Set-Item "Env:$k" $ownTmp }
    # Der fremde Ordner liegt im gemeinsamen Temp-Ordner, solange die Probe laeuft: der Zaehler im eigenen sieht ihn nicht.
    New-Item -ItemType Directory -Force $foreignTmp | Out-Null
    $tmpBefore = Get-PlpCount
    $viaProbe = Get-CorpusFinds $r @{ PRIVACY_LINT_TEST_PCRE_DROP = 'Zauberwort' }
    Assert-Lint 'Selbstprobe: abweichend gelesener Begriff erzwingt den Rueckfall, alle Funde bleiben' $false (& $same $viaProbe $expectedFinds)
    $probeOut = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $r 'scripts\privacy_lint.ps1') 2>&1 | ForEach-Object { "$_" })
    Assert-Lint 'Selbstprobe: ohne Abweichung kein Rueckfall-Hinweis' $false $(if (@($probeOut | Where-Object { $_ -match 'Selbstprobe fehlgeschlagen' }).Count -eq 0) { 0 } else { 1 })
    $env:PRIVACY_LINT_TEST_PCRE_DROP = 'Zauberwort'
    $dropOut = @(& (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $r 'scripts\privacy_lint.ps1') 2>&1 | ForEach-Object { "$_" })
    Remove-Item Env:PRIVACY_LINT_TEST_PCRE_DROP
    Assert-Lint 'Selbstprobe: Rueckfall wird gemeldet, ohne Begriff in der Ausgabe' $false $(if (@($dropOut | Where-Object { $_ -match 'Selbstprobe fehlgeschlagen, alter Weg' }).Count -eq 1 -and @($dropOut | Where-Object { $_ -match 'Zauberwort' }).Count -eq 0) { 0 } else { 1 })
    Assert-Lint 'Selbstprobe: keine Temp-Datei mit Begriffen bleibt liegen' $false $(if ((Get-PlpCount) -le $tmpBefore) { 0 } else { 1 })
    Assert-Lint 'Selbstprobe: ein fremder plp_-Ordner im gemeinsamen Temp-Ordner stoert nicht' $false $(if ((Test-Path -LiteralPath $foreignTmp) -and $tmpBefore -eq 0 -and (Get-PlpCount) -le $tmpBefore) { 0 } else { 1 })
    # Gegenprobe: ein liegen gebliebener Ordner im eigenen Temp-Ordner macht den Zaehler rot.
    New-Item -ItemType Directory -Force (Join-Path $ownTmp ('plp_' + [guid]::NewGuid().ToString('N'))) | Out-Null
    Assert-Lint 'Selbstprobe: ein liegen gebliebener plp_-Ordner im eigenen Temp-Ordner wird gefunden' $true $(if ((Get-PlpCount) -le $tmpBefore) { 0 } else { 1 })
}
finally {
    foreach ($k in $savedTmp.Keys) { Set-Item "Env:$k" $savedTmp[$k] }
    Remove-Item Env:PRIVACY_LINT_TEST_PCRE_DROP -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $foreignTmp, $ownTmp -Recurse -Force -ErrorAction SilentlyContinue
}
Remove-TestRepo $r

Write-Host 'privacy_lint_test: owner_fact_lint'
# (8) Saetze ueber den Betreiber nur in Prompt-Dateien, Marken und Betraege ueberall; generierte und V__-Dateien bleiben aussen vor
$OwnerLint = Join-Path $PSScriptRoot '..\owner_fact_lint.ps1'
function Assert-OwnerFact([string]$Name, [bool]$ExpectFail, [string[]]$RelParts, [string]$Text) {
    $r = New-TestRepo
    Copy-Item $OwnerLint (Join-Path $r 'scripts\')
    Write-Utf8 (Join-Path $r ($RelParts -join '\')) "$Text`n"
    Invoke-TestGit $r @('add', '-A')
    & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $r 'scripts\owner_fact_lint.ps1') *> $null; $code = $LASTEXITCODE
    Assert-Lint $Name $ExpectFail $code
    Remove-TestRepo $r
}
$sentence = 'The owner' + ' dislikes meetings.'
$marker = 'Owner-' + 'Befund 2026-01-01: ein Fall'
Assert-OwnerFact 'Prompt: Satz ueber den Betreiber' $true @('packages', 'x', 'contexts', 'a.md') $sentence
Assert-OwnerFact 'Prompt des Dienstes im Paket: Satz ueber den Betreiber' $true @('packages', 'x', 'kern', 'agents', 'a.ts') $sentence
Assert-OwnerFact 'Prompt des Dienstes: Satz ueber den Betreiber' $true @('provisioning', 'kern', 'src', 'a.ts') $sentence
Assert-OwnerFact 'Doku: derselbe Satz ist kein Prompt' $false @('docs', 'a.md') $sentence
Assert-OwnerFact 'Marke in einem Testfall' $true @('tests', 'a.json') $marker
Assert-OwnerFact 'Fachbegriff bleibt erlaubt' $false @('tests', 'a.sql') ('-- ' + 'Owner-' + 'Fallback greift')
Assert-OwnerFact 'Live-Befund mit Betrag' $true @('tests', 'b.sql') ('-- Live-' + 'Befund: -1.23 geht raus')
Assert-OwnerFact 'Live-Befund ohne Betrag' $false @('tests', 'c.sql') ('-- Live-' + 'Befund, n8n 2.44.4')
Assert-OwnerFact 'Live-Befund, Betrag im Kommentar darunter' $true @('packages', 'x', 'db', 'd.sql') ("-- Live-" + "Befund: ein Fall`n-- blaehte die Summe um 123 auf")
Assert-OwnerFact 'Live-Befund, Betrag im Kommentar mit Doppelpunkt darunter' $true @('tests', 'g.sql') ("-- Live-" + "Befund`n-- Stand:12: 1,23 fehlen")
Assert-OwnerFact 'Live-Befund, Datum im Kommentar darunter' $false @('tests', 'e.sql') ("-- Live-" + "Befund`n-- erste Periode 24.10.-31.12., dann 31.12.-31.03.")
Assert-OwnerFact 'Live-Befund, Betrag darunter ist kein Kommentar' $false @('tests', 'f.sql') ("-- Live-" + "Befund`nSELECT 1,23;")
Assert-OwnerFact 'V-Migration ist ausgenommen' $false @('packages', 'x', 'db', 'migrations', 'V001__a.sql') $marker
Assert-OwnerFact 'generierte Datei ist ausgenommen' $false @('packages', 'x', 'workflows', 'a.json') $marker
Assert-OwnerFact 'Quelle unter build/workflows: Marke zaehlt' $true @('packages', 'x', 'build', 'workflows', 'a.ps1') $marker
Assert-OwnerFact 'Quelle unter build/workflows: Satz ueber den Betreiber zaehlt' $true @('packages', 'x', 'build', 'workflows', 'tools', 'b.ps1') $sentence
# (9) Testnotizen nennen die Eigenschaft, nie den Betrieb als Anlass
Assert-OwnerFact 'Testnotiz mit live' $true @('tests', 'agent', 'x', 'a_cases.json') ('    "notes": "Nachgebaut wie ' + 'live gesehen"')
Assert-OwnerFact 'Testnotiz mit Live-Wort' $true @('tests', 'agent', 'x', 'b_cases.json') ('    "notes": "Fall aus dem ' + 'Live-System"')
Assert-OwnerFact 'Testnotiz mit Ersatzwort' $true @('tests', 'agent', 'x', 'f_cases.json') ('    "notes": "zeigt erst der Vergleich ' + 'im Betrieb"')
Assert-OwnerFact 'Testnotiz mit Fachbegriff Betriebsrente' $false @('tests', 'agent', 'x', 'g_cases.json') '    "notes": "Betriebsrente im Monat"'
Assert-OwnerFact 'Testnotiz nur mit Eigenschaft' $false @('tests', 'agent', 'x', 'c_cases.json') '    "notes": "Rundungsfall: Rate deliver alive Oliver"'
Assert-OwnerFact 'live im Feld nach der Notiz zaehlt nicht' $false @('tests', 'agent', 'x', 'e_cases.json') ('  {"notes": "Rundungsfall", "task": "Ist das ' + 'live?"}')
Assert-OwnerFact 'live ausserhalb einer Notiz zaehlt nicht' $false @('tests', 'agent', 'x', 'd_cases.json') ('    "task": "Was ist ' + 'live?"')
# (10) Live-Wort mit Datum: Notiz, Kommentar und Doku gleichermassen
Assert-OwnerFact 'Notiz: Befund mit ISO-Datum' $true @('tests', 'agent', 'x', 'h_cases.json') ('    "notes": "Be' + 'fund 2026-01-02: Rate fehlte"')
Assert-OwnerFact 'Kommentar: live mit Tag.Monat.' $true @('scripts', 'a.ps1') ('# am 02.01. ' + 'live gesehen')
Assert-OwnerFact 'Doku: echtes Gespraech mit Datum' $true @('docs', 'b.md') ('Anlass war ein echtes ' + 'Gespräch am 02.01.2026.')
Assert-OwnerFact 'Doku: Live-Fund mit Datum davor' $true @('docs', 'c.md') ('Seit 2026-01-02 gilt das, ' + 'Live-Fund.')
Assert-OwnerFact 'Befund ohne Datum bleibt erlaubt' $false @('tests', 'agent', 'x', 'i_cases.json') ('    "notes": "Be' + 'fund (Eigenschaft): Rate fehlte"')
Assert-OwnerFact 'Live-Wort mit Version bleibt erlaubt' $false @('docs', 'd.md') ('Live-' + 'Kurs seit n8n 2.44.4')
Assert-OwnerFact 'Funktionsname Live mit Zeitstempel bleibt erlaubt' $false @('scripts', 'dev', 'b_test.ps1') 'Assert x ((Live @(ToolUse 2026-01-02T10:00:00Z)).Count -eq 0)'
Assert-OwnerFact 'Datum weit weg vom Live-Wort bleibt erlaubt' $false @('docs', 'e.md') ('Live-' + 'Kurse kommen aus der Kursquelle; die Tabelle haelt jeden Kurs mit seinem Stichtag 2026-01-02 fest.')

Write-Host ''
Write-Host "privacy_lint_test: $passed bestanden, $failed fehlgeschlagen."
exit $failed
