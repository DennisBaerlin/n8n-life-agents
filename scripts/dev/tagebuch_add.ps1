#Requires -Version 7.6
# tagebuch_add.ps1 -- Hand-Eintrag der Sprint-Leitung ins Tagebuch (Form: scripts/lib/tagebuch.ps1) und Nachtragen fehlender
# Zeilen zu Belegen und Freigaben. Die Arten der Technik (Einspielen, Hochladen, Beleg, Freigabe) nimmt es nicht an.
#   Gehakt      was gehakt hat.
#   Owner-Wort  sein Wort im Wortlaut; keine Freigabe.
# Mehrzeiliges wird mit " ⏎ " zu einer Zeile verbunden, nichts wird gekuerzt. -TextDatei, weil typografische Anfuehrungszeichen
# ein PowerShell-Literal brechen.
# -Nachtragen schreibt fuer jede Beleg- oder Freigabe-Datei ohne Zeile die Zeile aus ihrem Inhalt, mit dem Vorsatz
# "nachgetragen"; nur allein.
# Usage: .\scripts\dev\tagebuch_add.ps1 -Art Gehakt -Text 'Der Lauf hing zweimal' [-Bezug 'PR 12']
#        .\scripts\dev\tagebuch_add.ps1 -Art Owner-Wort -TextDatei wort.txt
#        .\scripts\dev\tagebuch_add.ps1 -Nachtragen
#        -MainRoot nur fuer den Test.
# Exit-Code 0 = geschrieben oder nichts nachzutragen; 1 = nichts oder nicht alles geschrieben (Grund auf stderr).
# Test: scripts/dev/tagebuch_test.ps1, scripts/dev/sprint_evidence_test.ps1.
param([string]$Art, [string]$Bezug = '-', [string]$Text, [string]$TextDatei, [switch]$Nachtragen, [string]$MainRoot)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\tagebuch.ps1')
$MaxText = 2000

try {
    $main = Get-SprintMainRoot $MainRoot
    if ($Nachtragen) {
        if ($Art -or $Text -or $TextDatei -or $PSBoundParameters.ContainsKey('Bezug')) { throw '-Nachtragen steht allein.' }
        $done = @(Add-TagebuchMissing $main)
        Write-Output $(if ($done.Count) { "Nachgetragen: $($done.Count) Zeilen." } else { 'Nichts nachzutragen.' })
        exit 0
    }
    $name = @($TagebuchHandArts | Where-Object { $_ -eq $Art })[0]
    if (-not $name) {
        if ($TagebuchTechArts -contains $Art) { throw "Art $Art schreibt nur die Technik; von Hand gehen $($TagebuchHandArts -join ' und ')." }
        throw "-Art angeben: $($TagebuchHandArts -join ' oder ')."
    }
    if ($Text -and $TextDatei) { throw '-Text oder -TextDatei, entweder das eine oder das andere.' }
    if (-not $Text -and -not $TextDatei) { throw '-Text oder -TextDatei angeben.' }
    $raw = if ($TextDatei) { [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $TextDatei).Path, $SprintUtf8) } else { $Text }
    $body = $raw.Replace("`r`n", "`n").Replace("`r", "`n").TrimEnd("`n").Replace("`n", " $([char]0x23CE) ")
    if ($body.Length -gt $MaxText) { throw "Der Text ist $($body.Length) Zeichen lang, erlaubt sind $MaxText; Ausführliches gehört in eine Datei, hier steht der Verweis." }
    Write-Output "Ins Tagebuch geschrieben: $(Add-TagebuchLine $main $name $Bezug $body)"
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
exit 0
