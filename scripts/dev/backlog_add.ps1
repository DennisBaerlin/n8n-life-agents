#Requires -Version 7.6
# backlog_add.ps1 -- haengt genau eine Zeile an das private Backlog (.local/BACKLOG.md im Haupt-Checkout, auch aus einem
# Worktree): der Weg, auf dem eine Arbeits-Session oder Routine einen Fund meldet. Format: scripts/lib/backlog.ps1.
# Die Zeile liest spaeter jede Session: nie Werte aus Datenschutz-Funden (nur Anzahl, Art, Ort), keine Zugangsdaten,
# keine Hostnamen. Mechanisch geprueft wird das nicht.
# -Erledigt streicht stattdessen den einen Eintrag der -Quelle, der -Text woertlich enthaelt (ein eindeutiges Stueck reicht), und
# nennt die gestrichene Zeile; bei keinem oder mehreren Treffern bleibt alles stehen.
# Voraussetzung: .local/BACKLOG.md existiert im Haupt-Checkout; angelegt wird es nie.
#
# Usage:  .\scripts\dev\backlog_add.ps1 -Quelle paket-x -Text 'Der Lauf bricht bei leerer Liste ab'
#         .\scripts\dev\backlog_add.ps1 -Quelle live-befunde -Text '...' -Eilig schaden -Bericht '<Link oder Lauf>'
#         .\scripts\dev\backlog_add.ps1 -Erledigt -Quelle paket-x -Text 'bei leerer Liste'
#         .\scripts\dev\backlog_add.ps1 -Art Story -Quelle vorplanung -Text '...' -FertigWenn '...'
# -Eilig nur bei einem Fund und nur fuer die zwei Faelle: schaden (Fehler, der im echten System Schaden macht) oder
# oeffentlich (Persoenliches ist oeffentlich). Dann kommt ein Windows-Hinweis. -Datum uebernimmt das Alter eines alten
# Eintrags. -BacklogFile und -NotifyScript nur fuer den Test.
# Exit-Code 0 = geschrieben, gestrichen oder stand schon offen; 1 = nichts geaendert.
param(
    [string]$Quelle, [string]$Text,
    [ValidateSet('Fund', 'Story')][string]$Art = 'Fund',
    [string]$FertigWenn,
    [ValidateSet('schaden', 'oeffentlich')][string]$Eilig,
    [string]$Bericht, [string]$Datum,
    [switch]$Erledigt,
    [string]$BacklogFile, [string]$NotifyScript
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..' 'lib' 'backlog.ps1')

# Steuerzeichen und Unicode-Trenner machten aus einer Zeile zwei.
function Get-Field([string]$Name, [string]$Value, [int]$Max) {
    if ($Value -match '[\p{Cc}\p{Zl}\p{Zp}]') { throw "-$Name enthält einen Zeilenumbruch oder ein Steuerzeichen" }
    $v = $Value.Trim()
    if (-not $v) { throw "-$Name fehlt" }
    if ($v.Length -gt $Max) { throw "-$Name ist $($v.Length) Zeichen lang, erlaubt sind $Max; Ausführliches gehört in eine Datei oder einen Bericht, hier steht der Verweis" }
    return $v
}

try {
    $source = Get-Field 'Quelle' $Quelle 80
    if ($source.Contains('|')) { throw '-Quelle darf kein | enthalten' }
    $file = if ($BacklogFile) { $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BacklogFile) } else { Get-BacklogFile }
    if ($Erledigt) {
        foreach ($name in 'Art', 'FertigWenn', 'Eilig', 'Bericht', 'Datum') {
            if ($PSBoundParameters.ContainsKey($name)) { throw "-Erledigt nimmt nur -Quelle und -Text, nicht -$name" }
        }
        # Obergrenze ueber der laengsten schreibbaren Zeile: Auch der ganze Eintrag darf als Text kommen.
        Write-Output "Aus dem Backlog gestrichen: $(Remove-BacklogLine $file $source (Get-Field 'Text' $Text 1000))"
        exit 0
    }
    $body = Get-Field 'Text' $Text 400
    if ($Art -eq 'Story') {
        if ($Eilig) { throw '-Eilig gibt es nur für Funde' }
        $body += ' Fertig ist es, wenn: ' + (Get-Field 'FertigWenn' $FertigWenn 200)
    } elseif ($FertigWenn) { throw '-FertigWenn gehört zu -Art Story' }
    if ($Bericht) {
        $report = Get-Field 'Bericht' $Bericht 200
        if ($report -match '[\[\]]') { throw '-Bericht darf keine eckigen Klammern enthalten' }
        $body += " [Bericht: $report]"
    }
    if ($Datum) {
        $parsed = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($Datum, 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, 'None', [ref]$parsed)) { throw "-Datum '$Datum' ist kein Tag der Form JJJJ-MM-TT" }
    } else { $Datum = (Get-Date).ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture) }

    # ValidateSet nimmt jede Schreibweise an und behaelt die getippte.
    $mark = if ($Art -eq 'Story') { 'Story' } elseif ($Eilig) { 'Fund, eilig' } else { 'Fund' }
    $line = "- [$mark] $Datum | $source | $body"
    if (-not (Add-BacklogLine $file $line)) {
        Write-Output 'Nichts geschrieben: steht schon offen im Backlog.'
        exit 0
    }
    Write-Output "Ins Backlog geschrieben: $line"
} catch {
    Write-Output "FEHLER, nichts $($Erledigt ? 'gestrichen' : 'geschrieben'): $($_.Exception.Message)"
    exit 1
}

# Ab hier steht die Zeile: ein gescheiterter Hinweis ist eine Warnung, kein Fehler.
if ($Eilig) {
    $title = "EILIG: $source"
    $short = (Get-Field 'Text' $Text 400)
    if ($short.Length -gt 200) { $short = $short.Substring(0, 200) }
    try {
        if ($NotifyScript) { & $NotifyScript -Title $title -Text $short } else { Show-BacklogNotification $title $short }
        Write-Output 'Windows-Hinweis geschickt.'
    } catch {
        Write-Output "WARNUNG: Windows-Hinweis nicht angezeigt: $($_.Exception.Message). Die Zeile steht; sag dem Owner das im Chat."
    }
}
exit 0
