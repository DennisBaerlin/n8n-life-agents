#Requires -Version 7.6
# Test der Vorschau-Sperre (Charta 1): .claude/hooks/enforce_preview_review.ps1, scripts/preview_review_stamp.ps1 und
# scripts/lib/preview_review.ps1 samt Varianten-Marke (scripts/dev/mark_variant.ps1, nur unter Windows), als Kopie in einem Wegwerf-Repo. Die Hook-Eingabe ist erfunden (SendUserFile, AskUserQuestion,
# publish_files), die Bilder sind Platzhalter-Bytes. Kein Docker, kein Netz.
# Gegenprobe: -HookScript <andere Fassung> setzt eine andere Sperre ein (etwa die leere vor dieser Aenderung); dann muessen die
# Faelle "gesperrt" rot werden (der Test sieht die Luecke).
# Usage:  .\scripts\dev\preview_review_stamp_test.ps1 [-HookScript <pfad>] [-Keep]
# Exit-Code = Anzahl Fehler.
param([string]$HookScript, [switch]$Keep)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$u8 = New-Object System.Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
$id = [guid]::NewGuid().ToString('N').Substring(0, 12)
$sandbox = Join-Path $env:TEMP "preview_review_$id"
New-Item -ItemType Directory -Force $sandbox | Out-Null
$failed = 0

try {
    Initialize-GitSandbox $sandbox
    foreach ($rel in '.claude\hooks\enforce_preview_review.ps1', 'scripts\preview_review_stamp.ps1', 'scripts\lib\preview_review.ps1', 'scripts\lib\ui_text_review.ps1', 'scripts\lib\owner_machine.ps1', 'scripts\dev\mark_variant.ps1') {
        $dst = Join-Path $sandbox $rel
        New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
        Copy-Item (Join-Path $repo $rel) $dst
    }
    $hook = Join-Path $sandbox '.claude\hooks\enforce_preview_review.ps1'
    if ($HookScript) { Copy-Item $HookScript $hook -Force }
    Write-SandboxFile '.gitignore' ".local/`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'eins')
    $pwsh = (Get-Process -Id $PID).Path
    $prev = Join-Path $sandbox '.local\vorschau\demo'
    $stampDir = Join-Path $sandbox ('.local\preview_' + 'review_stamps')
    New-Item -ItemType Directory -Force $prev | Out-Null

    function Write-Bytes([string]$Path, [string]$Text) { New-Item -ItemType Directory -Force (Split-Path $Path) | Out-Null; [System.IO.File]::WriteAllText($Path, $Text, $u8) }
    function Invoke-Hook([string]$Tool, $ToolInput, [string]$Cwd = $sandbox) {
        $json = @{ tool_name = $Tool; tool_input = $ToolInput; cwd = $Cwd; hook_event_name = 'PreToolUse' } | ConvertTo-Json -Compress -Depth 8
        $out = ($json | & $pwsh -NoProfile -ExecutionPolicy Bypass -File $hook) -join "`n"
        @{ code = $LASTEXITCODE; out = $out; denied = $out -match '"permissionDecision":"deny"' }
    }
    function Invoke-Stamp([string]$Dir = $prev) {
        $out = @(& $pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sandbox 'scripts\preview_review_stamp.ps1') -Dir $Dir 2>&1 | ForEach-Object { "$_" })
        @{ code = $LASTEXITCODE; out = ($out -join "`n") }
    }
    function Assert-True([string]$Name, [bool]$Ok, [string]$Detail = '') {
        if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
    }
    function Assert-Hook([string]$Name, [string]$Tool, $ToolInput, [bool]$ExpectDenied, [string]$Pattern = '', [string]$Cwd = $sandbox) {
        $r = Invoke-Hook $Tool $ToolInput $Cwd
        $ok = $r.code -eq 0 -and $r.denied -eq $ExpectDenied -and (-not $Pattern -or $r.out -match $Pattern)
        Assert-True $Name $ok "(Exit $($r.code): $($r.out))"
    }
    $png = Join-Path $prev 'variante-a.png'
    $png2 = Join-Path $prev 'variante-b.png'
    $html = Join-Path $prev 'vergleich.html'
    $bericht = Join-Path $prev 'bericht.md'
    $finding = 'Regel Erster Satz, Bild A, Zeile 1: Titel ohne Aussage. Vorschlag: Botschaft zuerst. Sicherheit: hoch'
    Write-Bytes $png 'PNG-A erfunden'
    Write-Bytes $png2 'PNG-B erfunden'
    Write-Bytes $html '<img src="variante-a.png"><img src="variante-b.png">'
    $other = Join-Path $sandbox 'notiz.png'
    Write-Bytes $other 'kein Vorschau-Ordner'

    Write-Host 'Ohne Stempel:'
    Assert-Hook 'Anderes Werkzeug: frei' 'Bash' @{ command = 'echo hallo' } $false
    Assert-Hook 'Bild ausserhalb der Vorschau-Ordner: frei' 'SendUserFile' @{ files = @($other); status = 'normal' } $false
    Assert-Hook 'Vorschau-Bild ohne Stempel: gesperrt' 'SendUserFile' @{ files = @($png); status = 'normal' } $true 'VORSCHAU OHNE LAIEN-PRUEFUNG.*preview_review_stamp\.ps1'
    Assert-Hook 'Relativer Pfad wird ueber cwd aufgeloest: gesperrt' 'SendUserFile' @{ files = @('.local\vorschau\demo\variante-a.png'); status = 'normal' } $true 'LAIEN-PRUEFUNG'
    Assert-Hook 'HTML-Vorschau ohne PNG: gesperrt' 'SendUserFile' @{ files = @($html); status = 'normal' } $true 'HTML-VORSCHAU OHNE BILDER'
    Assert-Hook 'Vorschau-Seite (publish_files) ohne Stempel: gesperrt' 'mcp__claude-artifacts__publish_files' @{ files = @(@{ as = 'index.html'; path = $html }); title = 'Vorschau' } $true 'LAIEN-PRUEFUNG'
    Assert-Hook 'Karte nennt den Vorschau-Ordner ohne Stempel: gesperrt' 'AskUserQuestion' @{ questions = @(@{ question = 'Passt die Vorschau (Bilder in .local/vorschau/demo/)?'; header = 'Vorschau'; multiSelect = $false; options = @(@{ label = 'Ja, so'; description = 'a' }, @{ label = 'Nein'; description = 'b' }) }) } $true 'LAIEN-PRUEFUNG'
    Assert-Hook 'Karte ohne Vorschau-Pfad: frei' 'AskUserQuestion' @{ questions = @(@{ question = 'Soll der Merge laufen?'; header = 'Merge'; multiSelect = $false; options = @(@{ label = 'Ja'; description = 'a' }, @{ label = 'Nein'; description = 'b' }) }) } $false

    Write-Host 'Stempel-Skript:'
    $empty = Join-Path $sandbox '.local\vorschau\leer'
    Write-Bytes (Join-Path $empty 'seite.html') '<p>nur Text</p>'
    Write-Bytes (Join-Path $empty 'bericht.md') "Keine Meldung.`nGeprüft: 0 Bilder, 1 Texte`n"
    Assert-True 'Ordner ohne PNG: kein Stempel' ((Invoke-Stamp $empty).code -eq 1)
    Assert-True 'Ohne bericht.md: kein Stempel' ((Invoke-Stamp).code -eq 1)
    Write-Bytes $bericht "Änderung`n$finding`nGeprüft: 2 Bilder, 0 Texte`n"
    Assert-True 'Meldung ohne Erledigt-Vermerk: kein Stempel' ((Invoke-Stamp).code -eq 1)
    Write-Bytes $bericht "Änderung`n$finding → Wahl:`nGeprüft: 2 Bilder, 0 Texte`n"
    Assert-True 'Wahl ohne Empfehlung: kein Stempel' ((Invoke-Stamp).code -eq 1)
    Write-Bytes $bericht "Änderung`n$finding → behoben`n"
    Assert-True 'Bericht ohne Geprueft-Zeile: kein Stempel' ((Invoke-Stamp).code -eq 1)
    Write-Bytes $bericht "Änderung`n$finding → Wahl: Variante B empfohlen`nGeprüft: 2 Bilder, 0 Texte`n"
    (Get-Item $png).LastWriteTimeUtc = (Get-Item $bericht).LastWriteTimeUtc.AddSeconds(5)
    Assert-True 'Bild neuer als der Bericht: kein Stempel' ((Invoke-Stamp).code -eq 1)
    (Get-Item $png).LastWriteTimeUtc = (Get-Item $bericht).LastWriteTimeUtc.AddSeconds(-5)
    Assert-True 'Vor dem Stempel kein Stempel-Ordner' (-not (Test-Path $stampDir))
    $r = Invoke-Stamp
    Assert-True 'Meldung als Wahl mit Empfehlung: Stempel' ($r.code -eq 0) "(Exit $($r.code): $($r.out))"

    Write-Host 'Mit Stempel:'
    Assert-Hook 'Gestempelte Bilder und Seite: frei' 'SendUserFile' @{ files = @($png, $png2, $html); status = 'normal' } $false
    Assert-Hook 'HTML zusammen mit PNG: frei' 'SendUserFile' @{ files = @($html, $png); status = 'normal' } $false
    Assert-Hook 'HTML allein bleibt gesperrt, auch gestempelt' 'SendUserFile' @{ files = @($html); status = 'normal' } $true 'HTML-VORSCHAU OHNE BILDER'
    Assert-Hook 'Vorschau-Seite gestempelt: frei' 'mcp__claude-artifacts__publish_files' @{ files = @(@{ as = 'index.html'; path = $html }, @{ as = 'a.png'; path = $png }); title = 'Vorschau' } $false
    Assert-Hook 'Karte mit gestempeltem Ordner: frei' 'AskUserQuestion' @{ questions = @(@{ question = 'Passt die Vorschau (Bilder in .local/vorschau/demo/)?'; header = 'Vorschau'; multiSelect = $false; options = @(@{ label = 'Ja, so'; description = 'a' }, @{ label = 'Nein'; description = 'b' }) }) } $false

    $reportCopy = @(Get-ChildItem $stampDir -Filter '*.report.md')[0].FullName
    $saved = [System.IO.File]::ReadAllText($reportCopy, $u8)
    [System.IO.File]::WriteAllText($reportCopy, $saved + "Regel Knopf-Text, Bild B, Knopf: offen. Sicherheit: hoch`n", $u8)
    Assert-Hook 'Bericht neben dem Stempel nachtraeglich geaendert: gesperrt' 'SendUserFile' @{ files = @($png); status = 'normal' } $true 'LAIEN-PRUEFUNG'
    [System.IO.File]::WriteAllText($reportCopy, $saved, $u8)
    Assert-Hook 'Bericht wiederhergestellt: frei' 'SendUserFile' @{ files = @($png); status = 'normal' } $false

    Write-Host 'Aenderung nach dem Stempel:'
    Write-Bytes $png2 'PNG-B neu gerendert'
    Assert-Hook 'Neu gerendertes Bild: gesperrt' 'SendUserFile' @{ files = @($png, $png2); status = 'normal' } $true 'variante-b\.png'
    Assert-Hook 'Unveraendertes Bild bleibt gedeckt' 'SendUserFile' @{ files = @($png); status = 'normal' } $false
    $copy = Join-Path $sandbox '.claude\plans\s1\variante-a.png'
    Write-Bytes $copy 'PNG-A erfunden'
    Assert-Hook 'Gleicher Inhalt an anderem Ort: gedeckt (Pruefsumme zaehlt)' 'SendUserFile' @{ files = @($copy); status = 'normal' } $false
    Assert-True 'Alter Bericht deckt das neue Bild nicht: kein Stempel' ((Invoke-Stamp).code -eq 1)

    Write-Host 'Gefaelschter Stempel:'
    $fakeDir = Join-Path $sandbox '.local\vorschau\fake'
    $fakePng = Join-Path $fakeDir 'x.png'
    Write-Bytes $fakePng 'PNG-X erfunden'
    . (Join-Path $sandbox 'scripts\lib\preview_review.ps1')
    $fh = Get-UiTextFileHash $fakePng
    [System.IO.File]::WriteAllText((Join-Path $stampDir 'fake.json'), "{`"files`":[{`"name`":`"x.png`",`"sha256`":`"$fh`"}],`"report_sha256`":`"$('0' * 64)`"}", $u8)
    Assert-Hook 'Stempel von Hand ohne passenden Bericht: gesperrt' 'SendUserFile' @{ files = @($fakePng); status = 'normal' } $true 'LAIEN-PRUEFUNG'

    Write-Host 'Varianten-Karte (Bilder markiert):'
    $wahl = Join-Path $sandbox '.local\vorschau\wahl'
    New-Item -ItemType Directory -Force $wahl | Out-Null
    # Kleinstes gueltiges PNG-Geruest (Signatur, IHDR, IEND); $n macht den Inhalt je Datei verschieden.
    function New-TinyPng([int]$n) {
        [byte[]](@(0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13) + [System.Text.Encoding]::ASCII.GetBytes('IHDR') + @(0, 0, 0, $n, 0, 0, 0, 1, 8, 2, 0, 0, 0, 1, 2, 3, 4) + @(0, 0, 0, 0) + [System.Text.Encoding]::ASCII.GetBytes('IEND') + @(0xAE, 0x42, 0x60, 0x82))
    }
    $plainA = Join-Path $wahl 'karte-a.png'
    [System.IO.File]::WriteAllBytes($plainA, (New-TinyPng 1))
    $card = { param($q, [string[]]$labels) @{ questions = @(@{ question = $q; header = 'Wahl'; multiSelect = $false; options = @($labels | ForEach-Object { @{ label = $_; description = 'x' } }) }) } }
    Assert-Hook 'Wahl A/B/C ueber Bilder ohne Pfad: gesperrt' 'AskUserQuestion' (& $card 'Welche Variante gefaellt dir?' @('A (Empfohlen)', 'B', 'C')) $true 'VARIANTEN OHNE MARKE'
    Assert-Hook 'Wahl A/B ohne Bilder (Sachfrage): frei' 'AskUserQuestion' (& $card 'Wie sollen wir den Zins korrigieren?' @('A: beide Monate (Empfohlen)', 'B: nur einer')) $false
    Assert-Hook 'Ja/Nein-Karte mit Bild-Wort: frei' 'AskUserQuestion' (& $card 'Ist das Bild so gut?' @('Ja', 'Nein')) $false
    Assert-Hook 'Wahl nennt Ordner mit unmarkiertem Bild: gesperrt' 'AskUserQuestion' (& $card 'Welche Variante (.local/vorschau/wahl/)?' @('A', 'B')) $true 'VARIANTEN OHNE MARKE'
    Remove-Item $plainA
    $markA = Join-Path $wahl 'variante-a-karte.png'; $markB = Join-Path $wahl 'variante-b-karte.png'
    [System.IO.File]::WriteAllBytes($markA, (Add-PreviewVariantChunk (New-TinyPng 2) 'A'))
    [System.IO.File]::WriteAllBytes($markB, (Add-PreviewVariantChunk (New-TinyPng 3) 'B'))
    Assert-True 'Marke wird gelesen' ((Get-PreviewVariantMark $markA) -eq 'A' -and (Get-PreviewVariantMark $fakePng) -eq '')
    Write-Bytes (Join-Path $wahl 'bericht.md') "Keine Meldung.`nGeprüft: 2 Bilder, 0 Texte`n"
    $r = Invoke-Stamp $wahl
    Assert-True 'Markierte Bilder geprueft: Stempel' ($r.code -eq 0) "(Exit $($r.code): $($r.out))"
    Assert-Hook 'Karte bietet C, kein Bild ist C: gesperrt' 'AskUserQuestion' (& $card 'Welche Variante (.local/vorschau/wahl/)?' @('A', 'B', 'C')) $true 'Variante C'
    Assert-Hook 'Karte A/B, beide markiert und gestempelt: frei' 'AskUserQuestion' (& $card 'Welche Variante (.local/vorschau/wahl/)?' @('Variante A (Empfohlen)', 'Variante B')) $false
    $wrongName = Join-Path $wahl 'karte-ohne-name.png'
    [System.IO.File]::WriteAllBytes($wrongName, (Add-PreviewVariantChunk (New-TinyPng 4) 'A'))
    Assert-Hook 'Bild markiert, Dateiname ohne Variante: gesperrt' 'AskUserQuestion' (& $card "Welche Variante? $wrongName oder $markB" @('A', 'B')) $true 'Dateiname nennt sie nicht'

    Write-Host 'Helfer mark_variant.ps1:'
    if (-not $IsWindows) {
        Write-Host '  [SKIP] braucht Windows (System.Drawing); die Sperre selbst ist oben ohne Helfer geprueft'
    } else {
        Add-Type -AssemblyName System.Drawing
        $raw = Join-Path $wahl 'roh.png'
        $bmp = New-Object System.Drawing.Bitmap 400, 120
        [System.Drawing.Graphics]::FromImage($bmp).Clear([System.Drawing.Color]::LightGray)
        $bmp.Save($raw, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
        $out = @(& $pwsh -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sandbox 'scripts\dev\mark_variant.ps1') -Path $raw -Variant C -Text 'Datum vorn' -Recommended 2>&1 | ForEach-Object { "$_" }) -join "`n"
        $marked = Join-Path $wahl 'variante-c-roh.png'
        Assert-True 'Helfer schreibt variante-c-roh.png, Original bleibt' ((Test-Path $marked) -and (Test-Path $raw)) "($out)"
        if (Test-Path $marked) {
            $img = New-Object System.Drawing.Bitmap $marked
            $top = $img.GetPixel(2, 2); $body = $img.GetPixel(2, 100); $h = $img.Height
            $img.Dispose()
            Assert-True 'Band lila oben, Bild darunter, 90 px hoeher' ($top.R -eq 0x7C -and $top.G -eq 0x3A -and $top.B -eq 0xED -and $body.R -eq 211 -and $h -eq 210) "(oben $top, unten $body, Hoehe $h)"
            Assert-True 'Helfer setzt die Marke fuer die Sperre' ((Get-PreviewVariantMark $marked) -eq 'C')
        }
    }
} finally {
    if ($Keep) { Write-Host "Sandbox: $sandbox" } else { Remove-Item $sandbox -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($failed -eq 0) { Write-Host 'preview_review_stamp_test: alle Faelle gruen' -ForegroundColor Green } else { Write-Host "preview_review_stamp_test: $failed Fehler" -ForegroundColor Red }
exit $failed
