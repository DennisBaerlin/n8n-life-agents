#Requires -Version 7.6
# commit_checked.ps1 -- der gemeinsame Weg fuer einen Commit in Hintergrund-Ketten: `git commit -F <Datei>` und danach
# `git log -1` gegen den erwarteten Titel. Eine Kette (`git add ...; git commit ...; weiter`) meldet sonst Exit 0, obwohl ein
# Haken den Commit abgelehnt hat oder HEAD nicht weitergerueckt ist.
# Aufruf:  .\scripts\dev\commit_checked.ps1 -MessageFile <datei> [-Title <erwarteter Titel>] [-GitArgs '--only','pfad']
#   Titel = erster Absatz der Message-Datei, wie git ihn als Betreff speichert (git commit -F streicht keine #-Zeilen), ausser -Title ist gesetzt.
# Die Erfolgs-Zeile endet mit der Dauer samt Haken, "(71 s)": der Monatsteil von /weekly liest sie aus den Session-Protokollen.
# Exit 0 = Commit angelegt und Titel gleich; 1 = Commit abgelehnt, HEAD unveraendert oder Titel weicht ab (Meldung nennt beides).
# Kein neuer Hook: das Skript sperrt nichts, es macht den Fehlschlag in der Kette sichtbar.
param(
    [Parameter(Mandatory)][string]$MessageFile,
    [string]$Title,
    [string[]]$GitArgs = @()
)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

if (-not (Test-Path -LiteralPath $MessageFile)) { Write-Host "COMMIT NICHT VERSUCHT: Message-Datei fehlt ($MessageFile)." -ForegroundColor Red; exit 1 }
$u8 = New-Object System.Text.UTF8Encoding($false)
if (-not $Title) {
    $para = New-Object System.Collections.Generic.List[string]
    foreach ($l in ([System.IO.File]::ReadAllText($MessageFile, $u8) -split "`r?`n")) {
        if ($l.Trim().Length -eq 0) { if ($para.Count) { break } else { continue } }
        $para.Add($l.Trim())
    }
    $Title = $para -join ' '
}
if (-not $Title) { Write-Host "COMMIT NICHT VERSUCHT: kein Titel in $MessageFile." -ForegroundColor Red; exit 1 }

$before = (& git rev-parse -q --verify HEAD 2>$null)
$sw = [System.Diagnostics.Stopwatch]::StartNew()
& git commit -F $MessageFile @GitArgs
$rc = $LASTEXITCODE
$sec = [int]$sw.Elapsed.TotalSeconds
$after = (& git rev-parse -q --verify HEAD 2>$null)
if ($rc -ne 0) { Write-Host "COMMIT GESCHEITERT (git Exit $rc): HEAD steht bei $(([string]$after).Substring(0, [Math]::Min(9, ([string]$after).Length)))." -ForegroundColor Red; exit 1 }
if ($after -eq $before) { Write-Host 'COMMIT FEHLT: git meldet Erfolg, HEAD ist aber nicht weitergerueckt.' -ForegroundColor Red; exit 1 }
$got = [string](& git log -1 --format=%s)
if ($got -ne $Title) {
    Write-Host "COMMIT-TITEL ABWEICHEND: erwartet '$Title', HEAD hat '$got'." -ForegroundColor Red
    exit 1
}
Write-Host "COMMIT OK: $(([string]$after).Substring(0, 9)) $got ($sec s)"
exit 0
