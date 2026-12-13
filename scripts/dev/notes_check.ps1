#Requires -Version 7.6
# notes_check.ps1 -- sagt, wo im Gedaechtnis der Sessions oder im Stand der Leitung etwas steht, das dort nicht hingehoert.
# Gedaechtnis = nur Fakten zur Umgebung: keine Regel, keine Freigabe, kein Sprint-Stand. Stand = nur der laufende Sprint in fester
# Form: Kopfzeilen "Schluessel: Wert" mit den Schluesseln aus $HeaderRx (genau eine "Sprint: S<n>"), dazu die Abschnitte
# ## Sprint-Umfang, ## Arbeitspakete ("- <Kennung> | <Zustand> | <ein Satz>") und ## Offene Fragen an den Owner.
# Nur lesend. Gemeldet werden Datei, Zeile und Art, nie der Inhalt (die Notizen sind privat).
#
# Arten: regel, freigabe, sprint, form. Erkannt werden markierte Formulierungen, nicht jeder sinngemaesse Satz: Ein Fund kann ein
# Fakt sein ("muss"), und eine Regel ohne Signalwort faellt nicht auf.
#
# Usage:  .\scripts\dev\notes_check.ps1                        Gedaechtnis und Stand an ihren Standard-Orten
#         .\scripts\dev\notes_check.ps1 -MemoryDir <ordner>    nur diesen Gedaechtnis-Ordner
#         .\scripts\dev\notes_check.ps1 -StandFile <datei>     nur diese Stand-Datei
# Standard-Orte: <Haupt-Checkout>\.claude\plans\leitung-stand.md und ~\.claude\projects\<Kennung des Haupt-Checkouts>\memory.
# Exit-Code 0 = sauber, sonst Zahl der Funde (hoechstens 125); fehlen Ordner oder Datei, mindestens 1. Test: scripts/dev/notes_check_test.ps1.
param([string]$MemoryDir, [string]$StandFile)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

. (Join-Path $PSScriptRoot '..' 'lib' 'process_words.ps1')
# "approve" fehlt bewusst: In den Notizen ist es der Knopf bei GitHub, kein Owner-Wort. Die Owner-Wendungen teilt sich die Liste mit
# der Wissens-Pruefung ($OwnerPhraseRx).
$ApprovalRx = '(?i)frei(g[aei]b|gegeben)|\bgibt\b[^.]*\bfrei\b|erlaub|\bdarf(st)?\b|\bdürfen\b|' + $OwnerPhraseRx + '|\bpermission\b(?! denied)|\ballow(s|ed)?\b'
$RuleRx = '(?i)\bnie\b|\bniemals\b|\bimmer\b|\bmuss(t)?\b|\bmüss(en|t)\b|\bnever\b|\balways\b|how to apply|\*\*why\b|nicht (mehr |erneut |wieder )*(vorschlagen|fragen)'
$SprintRx = '(?i)\bsprint[ -]?S?\d+\b'
$HeaderRx = '^(Sprint|Sprint-Start|Sprint-Ende|Sprint läuft weiter|Vorgänger|Übergabe|Leitung( S\d+)?|bleibt|Owner klärt):\s*\S'
$Sections = 'Sprint-Umfang', 'Arbeitspakete', 'Offene Fragen an den Owner'
$PackageRx = '^- [^|]+\|\s*(offen|Plan|Bau|Prüfung|fertig|zusammengeführt|vertagt)\s*\|\s*\S'

$findings = [System.Collections.Generic.List[string]]::new()
function Add-Finding([string]$File, [int]$Line, [string]$Kind, [string]$Reason) {
    $findings.Add("${File}:$Line $Kind" + $(if ($Reason) { " ($Reason)" }))
}

function Test-Markers([string]$File, [int]$Line, [string]$Text) {
    if ($Text -match $ApprovalRx) { Add-Finding $File $Line 'freigabe' }
    if ($Text -match $RuleRx) { Add-Finding $File $Line 'regel' }
}

function Test-MemoryNote([System.IO.FileInfo]$Note) {
    $lines = [System.IO.File]::ReadAllLines($Note.FullName)
    if ($Note.Name -like 'sprint-*') { Add-Finding $Note.Name 1 'sprint' }
    $inHead = $lines.Count -gt 0 -and $lines[0] -eq '---'
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($inHead -and $i -gt 0 -and $lines[$i] -eq '---') { $inHead = $false }
        if ($inHead -and $lines[$i] -match '^\s*type:\s*feedback\s*$') { Add-Finding $Note.Name ($i + 1) 'regel' }
        Test-Markers $Note.Name ($i + 1) $lines[$i]
        if ($Note.Name -notlike 'sprint-*' -and $lines[$i] -match $SprintRx) { Add-Finding $Note.Name ($i + 1) 'sprint' }
    }
}

function Test-StateFile([System.IO.FileInfo]$File) {
    $lines = [System.IO.File]::ReadAllLines($File.FullName)
    $name = $File.Name
    $section = $null
    $seen = @{}
    $sprintLines = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $nr = $i + 1
        if (-not $line.Trim()) { continue }
        if ($line -match '^##\s+(.*?)\s*$') {
            $section = $Matches[1] -replace '\s*\([^()]*\)$'
            if ($section -cnotin $Sections) { Add-Finding $name $nr 'form' 'Abschnitt unbekannt' }
            elseif ($seen[$section]) { Add-Finding $name $nr 'form' 'Abschnitt doppelt' }
            $seen[$section] = $true
            continue
        }
        if ($null -eq $section) {
            if ($line -cmatch '^Sprint:\s*S\d+') { $sprintLines++ }
            if (-not ($line.StartsWith('# ') -or $line -cmatch $HeaderRx)) { Add-Finding $name $nr 'form' 'Kopfzeile unbekannt' }
        } elseif ($section -ceq 'Arbeitspakete' -and $line -cnotmatch $PackageRx) {
            Add-Finding $name $nr 'form' 'Paketzeile ohne Zustand'
        }
        # Eine Frage an den Owner ist weder Regel noch Freigabe, auch wenn sie "darf" oder "immer" sagt: Dort zaehlt nur, was nach dem
        # letzten "?" steht. Nicht an Satzzeichen davor trennen, sonst zerfaellt "bis 10.12." in zwei Saetze.
        if ($section -ceq 'Offene Fragen an den Owner') { $line = $line.Substring($line.LastIndexOf('?') + 1) }
        Test-Markers $name $nr $line
    }
    if ($sprintLines -ne 1) { Add-Finding $name 1 'form' 'Zeile Sprint: S<n> fehlt oder doppelt' }
    foreach ($s in $Sections) { if (-not $seen[$s]) { Add-Finding $name 1 'form' "Abschnitt fehlt: $s" } }
}

if (-not $MemoryDir -and -not $StandFile) {
    # Derselbe Ort wie in der Sprint-Ende-Pruefung; die Bibliothek bringt Get-OwnerMainRoot mit.
    . (Join-Path $PSScriptRoot '..' 'lib' 'sprint_end_data.ps1')
    $main = Get-OwnerMainRoot $PSScriptRoot
    if (-not $main) { Write-Host '[FAIL] notes_check: kein Repo gefunden' -ForegroundColor Red; exit 1 }
    $StandFile = Join-Path $main '.claude' 'plans' 'leitung-stand.md'
    $MemoryDir = Get-SprintEndMemoryDir $main
}

# Fehlt eine Quelle, wird die andere trotzdem geprueft und gemeldet.
$missing = [System.Collections.Generic.List[string]]::new()
if ($MemoryDir) {
    $notes = @(if (Test-Path -LiteralPath $MemoryDir -PathType Container) { Get-ChildItem -LiteralPath $MemoryDir -Filter '*.md' -File | Sort-Object Name })
    if (-not $notes.Count) { $missing.Add("Ordner fehlt oder hat keine Notiz: $MemoryDir") }
    foreach ($n in $notes) { Test-MemoryNote $n }
}
if ($StandFile) {
    if (Test-Path -LiteralPath $StandFile -PathType Leaf) { Test-StateFile (Get-Item -LiteralPath $StandFile) }
    else { $missing.Add("Datei nicht gefunden: $StandFile") }
}

$findings | ForEach-Object { Write-Host $_ }
$missing | ForEach-Object { Write-Host "[FAIL] notes_check: $_" -ForegroundColor Red }
if (-not $findings.Count -and -not $missing.Count) { Write-Host 'notes_check: sauber' -ForegroundColor Green; exit 0 }
Write-Host "notes_check: $($findings.Count) Funde" -ForegroundColor Yellow
exit [Math]::Max([Math]::Min($findings.Count, 125), 1)
