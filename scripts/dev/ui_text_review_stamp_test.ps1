#Requires -Version 7.6
# Test der Laien-Pruefung von Nutzer-Texten: scripts/privacy_outgoing.ps1 -Check (Sperre vor jedem Push), scripts/ui_text_review_stamp.ps1,
# scripts/dev/build_text_review.ps1 und scripts/lib/ui_text_review.ps1, als Kopie in einem Wegwerf-Repo mit Wegwerf-Remote.
# Kein Substrat, kein Netz, alle Werte erfunden.
# Gegenprobe: -OutgoingScript <alte privacy_outgoing.ps1> setzt eine andere Sperre ein; mit dem Stand vor der Laien-Pruefung muessen
# die Faelle "gesperrt" rot werden (der Test sieht die Luecke).
# Usage:  .\scripts\dev\ui_text_review_stamp_test.ps1 [-OutgoingScript <pfad>] [-Keep]
# Exit-Code = Anzahl Fehler.
param([string]$OutgoingScript, [switch]$Keep)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$u8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$id = [guid]::NewGuid().ToString('N').Substring(0, 12)
$sandbox = Join-Path $env:TEMP "ui_text_review_$id"
$bare = Join-Path $env:TEMP "ui_text_review_remote_$id"
New-Item -ItemType Directory -Force $sandbox, $bare | Out-Null
$failed = 0

try {
    Initialize-GitSandbox $sandbox
    Invoke-SandboxGit @('init', '-q', '--bare', '-b', 'main', $bare)
    foreach ($name in 'privacy_outgoing.ps1', 'ui_text_review_stamp.ps1', 'lib\owner_machine.ps1', 'lib\ui_text_review.ps1', 'dev\build_text_review.ps1') {
        $dst = Join-Path $sandbox "scripts\$name"
        New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
        Copy-Item (Join-Path $repo "scripts\$name") $dst
    }
    if ($OutgoingScript) { Copy-Item $OutgoingScript (Join-Path $sandbox 'scripts\privacy_outgoing.ps1') -Force }
    $locale = 'packages\core\locales\de.json'
    Write-SandboxFile '.gitignore' ".local/`n.env`n"
    Write-SandboxFile '.env' "OWNER_CHAT_ID=12345678`n"
    Write-SandboxFile $locale "{`n  `"core.demo.price_up`": `"🏋 Fitnessstudio Beispielfit`"`n}`n"
    Write-SandboxFile 'doc.txt' "eins`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'eins')
    Invoke-SandboxGit @('remote', 'add', 'origin', $bare)
    Invoke-SandboxGit @('push', '-q', 'origin', 'main')

    $outgoing = Join-Path $sandbox 'scripts\privacy_outgoing.ps1'
    $privacyDir = Join-Path $sandbox '.local\privacy_review_stamps'
    $uiDir = Join-Path $sandbox '.local\ui_text_review_stamps'
    $review = Join-Path $sandbox '.local\ui_review\demo\nachher'

    function Invoke-Script([string]$Path, [string[]]$ScriptArgs = @(), [string]$Exe = (Get-Process -Id $PID).Path) {
        $out = @(& $Exe -NoProfile -ExecutionPolicy Bypass -File $Path @ScriptArgs 2>&1 | ForEach-Object { "$_" }); $code = $LASTEXITCODE
        @{ code = $code; out = ($out -join "`n") }
    }
    # Datenschutz-Stempel direkt aus -Manifest (dessen eigene Pruefungen testet privacy_review_hook_test.ps1): hier geht es nur um
    # die Laien-Pruefung, also muss der Datenschutz-Teil frei sein.
    function Add-PrivacyStamp([string]$Branch) {
        $r = Invoke-Script $outgoing @('-Ref', $Branch, '-Remote', 'origin', '-DestRef', $Branch, '-Manifest')
        $line = @($r.out -split "`n" | Where-Object { $_ -match '^\{' } | Select-Object -Last 1)[0]
        if (-not $line) { return }
        $m = $line | ConvertFrom-Json
        New-Item -ItemType Directory -Force $privacyDir | Out-Null
        [System.IO.File]::WriteAllText((Join-Path $privacyDir "$($m.hash).json"), (@{ hash = $m.hash; commits = @($m.commits); header = @($m.header) } | ConvertTo-Json -Compress), $u8)
    }
    function Invoke-Check([string]$Branch) {
        Add-PrivacyStamp $Branch
        Invoke-Script $outgoing @('-Check', '-Ref', $Branch, '-Remote', 'origin', '-DestRef', $Branch)
    }
    function Assert-True([string]$Name, [bool]$Ok, [string]$Detail = '') {
        if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
    }
    function Assert-Check([string]$Name, [string]$Branch, [bool]$ExpectBlocked) {
        $r = Invoke-Check $Branch
        $blocked = $r.code -ne 0 -and $r.out -match 'Laien-Pruefstempel'
        Assert-True $Name ($blocked -eq $ExpectBlocked -and ($ExpectBlocked -or $r.code -eq 0)) "(Exit $($r.code): $(@($r.out -split "`n" | Where-Object { $_ -match 'FAIL' }) -join '; '))"
    }
    function Invoke-Stamp { Invoke-Script (Join-Path $sandbox 'scripts\ui_text_review_stamp.ps1') @('-Dir', $review) }
    function Build-Review([switch]$KeepDir) {
        if (-not $KeepDir -and (Test-Path (Split-Path $review))) { Remove-Item (Split-Path $review) -Recurse -Force }
        Invoke-Script (Join-Path $sandbox 'scripts\dev\build_text_review.ps1') @('-Name', 'demo') (Get-Process -Id $PID).Path
    }
    function Complete-Review([string]$Report, [switch]$NoReader) {
        $p = Join-Path $review 'texte.md'
        $t = [System.IO.File]::ReadAllText($p, $u8) -replace '<ausfuellen: Ausloeser[^>]*>', 'einen Monat vor der Preiserhoehung, ungefragt' -replace '<ausfuellen: Rolle>', 'Owner'
        [System.IO.File]::WriteAllText($p, $t, $u8)
        # Fertige Nachricht: alle geaenderten Schluessel in einer, dazu die Zeile des Lesers ohne Projektwissen.
        $m = Join-Path $review 'nachrichten.md'
        if ((Test-Path $m) -and -not $NoReader) {
            $keys = @([regex]::Matches($t, '(?m)^## (core\.\S+)') | ForEach-Object { $_.Groups[1].Value }) -join ', '
            Write-Messages "## Nachricht 1`n<!-- texte: $keys -->`nVorher: Du hast nichts geschrieben.`n`n    Dein Fitnessstudio wird teurer.`n    [Passt]`n"
            $Report += "Nachricht 1: Mein Studio wird teurer, ich muss nichts tun.`n"
        }
        [System.IO.File]::WriteAllText((Join-Path $review 'bericht.md'), $Report, $u8)
    }
    # Ersetzt alles nach der Kopfzeile, die den Fingerabdruck traegt.
    function Write-Messages([string]$Body) {
        $m = Join-Path $review 'nachrichten.md'
        $headLine = ([System.IO.File]::ReadAllText($m, $u8) -split "`n")[0]
        [System.IO.File]::WriteAllText($m, "$headLine`n$Body", $u8)
    }
    function Assert-MessageStamp([string]$Name, [string]$Body, [string]$Reader, [bool]$Ok, [string]$Why = '') {
        if ($Body) { Write-Messages $Body }
        [System.IO.File]::WriteAllText((Join-Path $review 'bericht.md'), "Keine Meldung.`nGeprüft: 0 Bilder, 1 Texte`n$Reader", $u8)
        $r = Invoke-Stamp
        Assert-True $Name (($r.code -eq 0) -eq $Ok -and ($Ok -or $r.out -match $Why)) "(Exit $($r.code): $($r.out))"
    }
    $finding = 'Regel Erster Satz, Chat, Zeile 1: Nur der Name des Studios. Vorschlag: Kernbotschaft vorn. Sicherheit: hoch'

    Write-Host 'Text-Aenderung auf einem Branch:'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/t')
    Write-SandboxFile $locale "{`n  `"core.demo.price_up`": `"Dein Fitnessstudio wird ab Maerz teurer.`",`n  `"core.demo.price_more`": `"Du zahlst dann {amount} im Monat mehr.`"`n}`n"
    Invoke-SandboxGit @('commit', '-q', '-am', 'text')
    Assert-Check 'Ohne Laien-Stempel: gesperrt' 'feat/t' $true
    # Gegenprobe Faelschung: ein von Hand angelegter Stempel, einmal nur mit commit/base, einmal sogar mit richtigem Fingerabdruck,
    # aber ohne Bericht. Beide decken nichts.
    . (Join-Path $sandbox 'scripts\lib\ui_text_review.ps1')
    $headT = [string](& git -C $sandbox rev-parse HEAD); $baseT = [string](& git -C $sandbox rev-parse main)
    New-Item -ItemType Directory -Force $uiDir | Out-Null
    $fake = Join-Path $uiDir "$headT.json"
    [System.IO.File]::WriteAllText($fake, "{`"commit`":`"$headT`",`"base`":`"$baseT`"}", $u8)
    Assert-Check 'Stempel von Hand (nur commit/base): gesperrt' 'feat/t' $true
    $fp = Get-UiTextChangesHash (Get-UiTextChanges $sandbox $baseT $headT)
    [System.IO.File]::WriteAllText($fake, "{`"commit`":`"$headT`",`"base`":`"$baseT`",`"changes_sha256`":`"$fp`",`"report_sha256`":`"$('0' * 64)`"}", $u8)
    Assert-Check 'Stempel von Hand mit echtem Fingerabdruck, ohne Bericht: gesperrt' 'feat/t' $true
    [System.IO.File]::WriteAllText($fake, "{`"commit`":`"$headT`",`"base`":`"$baseT`",`"net_unchanged`":true}", $u8)
    Assert-Check 'Stempel von Hand als "netto gleich" bei echter Aenderung: gesperrt' 'feat/t' $true
    Remove-Item $fake

    Assert-True 'Ohne Vorschau: kein Stempel' ((Invoke-Stamp).code -eq 1)
    Build-Review | Out-Null
    $texte = [System.IO.File]::ReadAllText((Join-Path $review 'texte.md'), $u8)
    Assert-True 'Vorschau nennt beide Schluessel mit Vorher/Nachher' ($texte -match '## core\.demo\.price_up' -and $texte -match '## core\.demo\.price_more' -and $texte.Contains('Fitnessstudio Beispielfit') -and $texte.Contains('ab Maerz teurer'))
    [System.IO.File]::WriteAllText((Join-Path $review 'bericht.md'), "Keine Meldung.`nGeprüft: 0 Bilder, 1 Texte`n", $u8)
    Assert-True 'Offene Felder Wann/Wer: kein Stempel' ((Invoke-Stamp).code -eq 1)
    Complete-Review "Änderung`n$finding`nGeprüft: 0 Bilder, 1 Texte`n"
    Assert-True 'Meldung ohne Erledigt-Vermerk: kein Stempel' ((Invoke-Stamp).code -eq 1)
    # Der Agent beginnt Meldungen nicht immer mit "Regel"; erkannt wird am festen Ende "Sicherheit: ...".
    $otherPrefix = 'Sprache, Chat, Zeile 2: Fachwort. Vorschlag: Alltagswort. Sicherheit: mittel'
    Complete-Review "Änderung`n$finding → behoben`n$otherPrefix`nGeprüft: 0 Bilder, 1 Texte`n"
    Assert-True 'Meldung ohne Regel-Vorsatz und ohne Vermerk: kein Stempel' ((Invoke-Stamp).code -eq 1)
    Complete-Review "Änderung`n$finding → begründet:`nGeprüft: 0 Bilder, 1 Texte`n"
    Assert-True 'Begruendet ohne Grund: kein Stempel' ((Invoke-Stamp).code -eq 1)
    Complete-Review "Änderung`n$finding`n"
    Assert-True 'Bericht ohne Geprueft-Zeile: kein Stempel' ((Invoke-Stamp).code -eq 1)
    Complete-Review "Änderung`n$finding → behoben`n$otherPrefix → begründet: eingeführtes Wort`nGeprüft: 0 Bilder, 1 Texte`n"
    Write-SandboxFile 'doc.txt' "eins`nungespeichert`n"
    Assert-True 'Arbeitsbaum nicht sauber: kein Stempel' ((Invoke-Stamp).code -eq 1)
    Invoke-SandboxGit @('checkout', '-q', '--', 'doc.txt')
    $r = Invoke-Stamp
    Assert-True 'Alles erledigt: Stempel' ($r.code -eq 0) "(Exit $($r.code): $($r.out))"
    $stampFile = @(Get-ChildItem $uiDir -Filter '*.json' -ErrorAction SilentlyContinue)[0]
    $s = if ($stampFile) { [System.IO.File]::ReadAllText($stampFile.FullName, $u8) | ConvertFrom-Json }
    Assert-True 'Stempel traegt nur Hashes und Zahlen, keinen Text' ($s -and (@($s.PSObject.Properties.Name | Sort-Object) -join ',') -eq 'base,changes_sha256,commit,files,findings,keys,report_sha256,reviewed_at' -and $s.keys -eq 2 -and $s.findings -eq 2)
    Assert-Check 'Mit Laien-Stempel: frei' 'feat/t' $false
    $reportCopy = Join-Path $uiDir "$headT.report.md"
    $savedReport = [System.IO.File]::ReadAllText($reportCopy, $u8)
    [System.IO.File]::WriteAllText($reportCopy, $savedReport + "Regel Erster Satz, Chat, Zeile 2: offen. Sicherheit: hoch`n", $u8)
    Assert-Check 'Bericht neben dem Stempel nachtraeglich geaendert: gesperrt' 'feat/t' $true
    [System.IO.File]::WriteAllText($reportCopy, $savedReport, $u8)
    Assert-Check 'Bericht wiederhergestellt: frei' 'feat/t' $false

    Write-Host 'Weiterer Commit nach dem Stempel:'
    Write-SandboxFile 'doc.txt' "eins`nzwei`n"
    Invoke-SandboxGit @('commit', '-q', '-am', 'doku')
    Assert-Check 'Commit ohne Nutzer-Text: frei' 'feat/t' $false
    Write-SandboxFile $locale "{`n  `"core.demo.price_up`": `"Dein Fitnessstudio wird ab Maerz teurer.`",`n  `"core.demo.price_more`": `"Du zahlst dann {amount} im Monat mehr.`",`n  `"core.demo.extra`": `"Neu dazu.`"`n}`n"
    Invoke-SandboxGit @('commit', '-q', '-am', 'text-zwei')
    Assert-Check 'Text-Commit nach dem Bericht: gesperrt' 'feat/t' $true
    Assert-True 'Alter Bericht deckt den neuen Text nicht: kein Stempel' ((Invoke-Stamp).code -eq 1)
    Build-Review | Out-Null
    Complete-Review "Keine Meldung.`nGeprüft: 0 Bilder, 1 Texte`n"
    Start-Sleep -Milliseconds 50
    $p = Join-Path $review 'texte.md'
    [System.IO.File]::WriteAllText($p, [System.IO.File]::ReadAllText($p, $u8) + "`n", $u8)
    Assert-True 'Bericht aelter als die Vorschau: kein Stempel' ((Invoke-Stamp).code -eq 1)
    $oldReport = [System.IO.File]::ReadAllText((Join-Path $review 'bericht.md'), $u8)
    $r = Build-Review -KeepDir
    $kept = @(Get-ChildItem (Join-Path (Split-Path $review) 'frueher') -Filter 'bericht-*.md' -ErrorAction SilentlyContinue)
    Assert-True 'Neubau verwirft den alten Bericht nicht still: verschoben nach frueher\ und gemeldet' ($kept.Count -eq 1 -and [System.IO.File]::ReadAllText($kept[0].FullName, $u8) -ceq $oldReport -and $r.out -match 'Alter Bericht') "(Exit $($r.code): $($r.out))"
    $p = Join-Path $review 'texte.md'
    [System.IO.File]::WriteAllText($p, ([System.IO.File]::ReadAllText($p, $u8) -replace '<ausfuellen[^>]*>', 'ausgefuellt'), $u8)
    Assert-True 'Vorschau neu gebaut, Pruef-Agent nicht erneut: kein Stempel' (-not (Test-Path (Join-Path $review 'bericht.md')) -and (Invoke-Stamp).code -eq 1)
    Build-Review -KeepDir | Out-Null
    Assert-True 'Neubau ohne Bericht: nichts verschoben' (@(Get-ChildItem (Join-Path (Split-Path $review) 'frueher') -Filter 'bericht-*.md' -ErrorAction SilentlyContinue).Count -eq 1)
    $texte = [System.IO.File]::ReadAllText((Join-Path $review 'texte.md'), $u8)
    Assert-True 'Neue Vorschau ab letztem Stempel: nur der neue Schluessel' ($texte -match '## core\.demo\.extra' -and $texte -notmatch '## core\.demo\.price_up')
    Complete-Review "Keine Meldung.`nGeprüft: 0 Bilder, 1 Texte`n"
    Assert-True 'Neuer Bericht: Stempel' ((Invoke-Stamp).code -eq 0)
    Assert-Check 'Beide Stempel decken den Branch' 'feat/t' $false

    Write-Host 'Sammel-Branch:'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'integ', 'main')
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '-m', 'merge feat/t', 'feat/t')
    Assert-Check 'Merge eines gestempelten Branches: frei' 'integ' $false
    Write-SandboxFile $locale "{`n  `"core.demo.price_up`": `"Dein Fitnessstudio wird ab Maerz teurer.`"`n}`n"
    Invoke-SandboxGit @('commit', '-q', '-am', 'text-direkt')
    Assert-Check 'Text-Commit direkt auf dem Sammel-Branch: gesperrt' 'integ' $true
    Invoke-SandboxGit @('checkout', '-q', '-b', 'integ2', 'main')
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '--no-commit', 'feat/t')
    Write-SandboxFile $locale "{`n  `"core.demo.price_up`": `"Eigene Fassung beim Zusammenfuehren.`"`n}`n"
    Invoke-SandboxGit @('commit', '-q', '-am', 'merge mit eigener Fassung')
    Assert-Check 'Text in der Konflikt-Aufloesung eines Merges: gesperrt' 'integ2' $true

    Write-Host 'Aenderung und Ruecknahme:'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/r', 'main')
    $orig = [System.IO.File]::ReadAllText((Join-Path $sandbox $locale), $u8)
    Write-SandboxFile $locale "{`n  `"core.demo.price_up`": `"Zwischenstand`"`n}`n"
    Invoke-SandboxGit @('commit', '-q', '-am', 'aendern')
    Write-SandboxFile $locale $orig
    Invoke-SandboxGit @('commit', '-q', '-am', 'zuruecknehmen')
    Assert-Check 'Netto gleich, ohne Stempel: gesperrt' 'feat/r' $true
    $r = Invoke-Stamp
    Assert-True 'Netto gleich: Stempel ohne Bericht' ($r.code -eq 0 -and (Test-Path (Join-Path $uiDir "$([string](& git -C $sandbox rev-parse HEAD)).json"))) "(Exit $($r.code): $($r.out))"
    Assert-Check 'Netto gleich, mit Stempel: frei' 'feat/r' $false

    Write-Host 'Branch ohne Nutzer-Texte:'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/n', 'main')
    Write-SandboxFile 'doc.txt' "eins`nanders`n"
    Invoke-SandboxGit @('commit', '-q', '-am', 'nur-doku')
    Assert-Check 'Ohne Text-Aenderung kein Laien-Stempel noetig' 'feat/n' $false
    Write-SandboxFile 'packages\core\build\cards\list.mjs' "export const x = 1;`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'karte')
    Assert-Check 'Karten-Vorlage geaendert: gesperrt' 'feat/n' $true
    Assert-True 'Ausgang kein Vorfahre: kein Stempel' ((Invoke-Script (Join-Path $sandbox 'scripts\ui_text_review_stamp.ps1') @('-Dir', $review, '-Base', 'feat/t')).code -eq 1)
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/f', 'main')
    Write-SandboxFile 'packages\core\build\cards\tokens.mjs' "export const ink = '#000';`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'farben')
    Assert-Check 'Erzeugte Farben der Karten (tokens.mjs): kein Laien-Stempel noetig' 'feat/f' $false

    Write-Host 'Oberflaechen-Texte (Mini-App, Wizard, Desktop):'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/w', 'main')
    Write-SandboxFile 'provisioning\wizard\ui\start.html' "<p>Willkommen.</p>`n<p>Neuer Satz WIZ_TEXT</p>`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'wizard-text')
    Assert-Check 'Wizard-Text ohne Laien-Stempel: gesperrt' 'feat/w' $true
    Build-Review
    $texte = [System.IO.File]::ReadAllText((Join-Path $review 'texte.md'), $u8)
    Assert-True 'Vorschau zeigt den Wizard-Text als Diff' ($texte.Contains('## Datei: provisioning/wizard/ui/start.html') -and $texte.Contains('+<p>Neuer Satz WIZ_TEXT</p>') -and $texte -notmatch 'diff --git')
    Complete-Review "Keine Meldung.`nGeprüft: 0 Bilder, 1 Texte`n"
    $r = Invoke-Stamp
    Assert-True 'Wizard-Text geprueft: Stempel' ($r.code -eq 0) "(Exit $($r.code): $($r.out))"
    Assert-Check 'Wizard-Text mit Laien-Stempel: frei' 'feat/w' $false
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/a', 'main')
    Write-SandboxFile 'packages\core\build\app\style.css' "body { color: red; }`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'app-stil')
    Assert-Check 'Mini-App-Stil (css): kein Laien-Stempel noetig' 'feat/a' $false
    Write-SandboxFile 'packages\core\build\app\screen.js' "export const t = 'Dein Konto';`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'app-text')
    Assert-Check 'Mini-App-Text (js): gesperrt' 'feat/a' $true
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/d', 'main')
    Write-SandboxFile 'provisioning\desktop\ui\index.html' "<h1>Start</h1>`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'desktop-text')
    Assert-Check 'Desktop-Text: gesperrt' 'feat/d' $true
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/sh', 'main')
    Write-SandboxFile 'provisioning\lib\backup_snapshot.sh' "_BKP_MSG='Die Sicherung ist fehlgeschlagen.'`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'terminal-meldung')
    Assert-Check 'Terminal-Meldung in provisioning/lib/*.sh: gesperrt' 'feat/sh' $true
    Build-Review | Out-Null
    $texte = [System.IO.File]::ReadAllText((Join-Path $review 'texte.md'), $u8)
    Assert-True 'Vorschau zeigt die Terminal-Meldung als Diff' ($texte.Contains('## Datei: provisioning/lib/backup_snapshot.sh') -and $texte.Contains("+_BKP_MSG='Die Sicherung ist fehlgeschlagen.'"))
    Complete-Review "Keine Meldung.`nGeprüft: 0 Bilder, 1 Texte`n"
    $r = Invoke-Stamp
    Assert-True 'Terminal-Meldung geprueft: Stempel' ($r.code -eq 0) "(Exit $($r.code): $($r.out))"
    Assert-Check 'Terminal-Meldung mit Laien-Stempel: frei' 'feat/sh' $false
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/sh2', 'main')
    Write-SandboxFile 'scripts\helper.sh' "echo 'nur Entwickler'`n"
    Write-SandboxFile 'provisioning\lib\notes.txt' "kein Skript`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'andere-sh')
    Assert-Check 'Skript ausserhalb von provisioning/lib und Nicht-Skript dort: kein Laien-Stempel noetig' 'feat/sh2' $false

    # Sort-Object ordnet "a-b"/"ab" und "en-GB"/"en" kulturabhaengig (Windows, Linux-Runner und Spracheinstellung weichen ab); Vorschau und
    # Stempel muessen trotzdem gleich rechnen.
    Write-Host 'Dateinamen, die kulturabhaengig anders als ordinal sortieren:'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/s', 'main')
    foreach ($f in 'a-b.mjs', 'ab.mjs', 'a_c.mjs') { Write-SandboxFile "packages\core\build\cards\$f" "export const x = 1;`n" }
    foreach ($f in 'en.json', 'en-GB.json') { Write-SandboxFile "packages\core\locales\$f" "{`n  `"core.demo.price_up`": `"Gym`"`n}`n" }
    Write-SandboxFile $locale "{`n  `"core.demo.a-b`": `"eins`",`n  `"core.demo.ab`": `"zwei`",`n  `"core.demo.price_up`": `"🏋 Fitnessstudio Beispielfit`"`n}`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'sortierung')
    Build-Review | Out-Null
    Complete-Review "Keine Meldung.`nGeprüft: 0 Bilder, 1 Texte`n"
    $r = Invoke-Stamp
    Assert-True 'Schluessel mit Bindestrich, Unterstrich und Emoji: Vorschau und Stempel haben denselben Fingerabdruck' ($r.code -eq 0) "(Exit $($r.code): $($r.out))"

    Write-Host 'Fertige Nachrichten und Leser ohne Projektwissen:'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/m', 'main')
    Write-SandboxFile $locale "{`n  `"core.demo.price_up`": `"Dein Studio wird ab {month} teurer.`",`n  `"core.demo.log`": `"Nur im Protokoll.`"`n}`n"
    Invoke-SandboxGit @('commit', '-q', '-am', 'zwei-texte')
    Build-Review | Out-Null
    $msg = [System.IO.File]::ReadAllText((Join-Path $review 'nachrichten.md'), $u8)
    Assert-True 'Vorschau legt nachrichten.md mit beiden Schluesseln an' ($msg.Contains('core.demo.price_up') -and $msg.Contains('core.demo.log') -and $msg.Contains('<ausfuellen'))
    Assert-True 'Vorschau ordnet keinen Schluessel vorab einer Nachricht zu' (-not [regex]::Match($msg, '(?m)^<!-- texte: .*core\.demo').Success)
    Complete-Review "Keine Meldung.`n" -NoReader
    $one = "## Nachricht 1`n<!-- texte: core.demo.price_up -->`nVorher: Du hast nichts geschrieben.`n`n    Dein Studio wird ab März teurer.`n"
    $none = "`n## Ohne Nachricht`n- core.demo.log: steht nur im Protokoll`n"
    $read = "Nachricht 1: Mein Studio wird teurer.`n"
    Assert-MessageStamp 'Vorlage nicht ausgefuellt: kein Stempel' '' $read $false 'ausfuellen|offen'
    Assert-MessageStamp 'Geaenderter Text in keiner Nachricht und ohne Grund: kein Stempel' $one $read $false 'core\.demo\.log'
    Assert-MessageStamp 'Text ohne Nachricht, Grund leer: kein Stempel' ($one + "`n## Ohne Nachricht`n- core.demo.log:`n") $read $false 'core\.demo\.log'
    Assert-MessageStamp 'Platzhalter statt Beispielwert: kein Stempel' ($one.Replace('März', '{month}') + $none) $read $false 'Platzhalter'
    Assert-MessageStamp 'Nachricht ohne Zeile, was davor geschah: kein Stempel' ($one.Replace("Vorher: Du hast nichts geschrieben.`n", '') + $none) $read $false 'Vorher'
    Assert-MessageStamp 'Leser hat die Nachricht nicht nacherzaehlt: kein Stempel' ($one + $none) '' $false 'Nachricht 1'
    Assert-MessageStamp 'Nachricht ohne Text: kein Stempel' ($one.Replace("    Dein Studio wird ab März teurer.`n", '') + $none) $read $false 'ohne Text'
    Assert-MessageStamp 'Alles da: Stempel' ($one + $none) $read $true
    Remove-Item (Join-Path $review 'nachrichten.md')
    Assert-MessageStamp 'nachrichten.md fehlt: kein Stempel' '' $read $false 'nachrichten\.md fehlt'

    Write-Host 'git nicht lesbar: Fehler statt "nichts offen":'
    . (Join-Path $repo 'scripts\lib\ui_text_review.ps1')
    $threw = $false; try { $null = @(Get-UiTextCommits $sandbox @('gibt-es-nicht..HEAD')) } catch { $threw = $true }
    Assert-True 'Commit-Liste nicht lesbar: wirft' $threw ''
    $threw = $false; try { $null = Get-UiTextChanges $sandbox ('0' * 40) 'HEAD' } catch { $threw = $true }
    Assert-True 'Text-Aenderungen nicht lesbar: wirft' $threw ''
    $threw = $false; try { $null = @(Get-UiTextUncovered $sandbox $sandbox @('gibt-es-nicht..HEAD') 'HEAD') } catch { $threw = $true }
    Assert-True 'Deckung nicht pruefbar: wirft, meldet nicht "frei"' $threw ''
} finally {
    if ($Keep) { Write-Host "Sandbox: $sandbox" } else { Remove-Item $sandbox, $bare -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($failed -eq 0) { Write-Host 'ui_text_review_stamp_test: alle Faelle gruen' -ForegroundColor Green } else { Write-Host "ui_text_review_stamp_test: $failed Fehler" -ForegroundColor Red }
exit $failed
