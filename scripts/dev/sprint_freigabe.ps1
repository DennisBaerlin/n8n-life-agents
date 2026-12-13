#Requires -Version 7.6
# sprint_freigabe.ps1 -- haelt das Ja des Owners zum abgelegten Plan eines Arbeitspakets fest. Eigene Datei, damit genau auf
# diesem Aufruf die Erlauben-Karte liegen kann (Frage-Regel in .claude/settings.json). Ohne die Regel haelt nichts einen Aufruf
# ohne das Ja des Owners auf; bis sie eingetragen ist, ruft nichts Verdrahtetes das Skript auf.
# -Plan nennt den Fingerabdruck der Fassung, die der Owner gesehen hat: Ist inzwischen eine andere abgelegt, wird nichts
# festgehalten. Die Freigabe gilt nur fuer genau diese Fassung; ein neu abgelegter Plan braucht ein neues Ja.
# Schreibt nur in den Haupt-Checkout (.claude/sprint/belege/<sprint>/<paket>/freigabe-<sha12>.json) und haengt danach die Zeile
# zur Freigabe an das Tagebuch (scripts/lib/tagebuch.ps1). Scheitert die Zeile, bleibt die Freigabe.
# Bibliothek: scripts/lib/sprint_evidence.ps1. Test: scripts/dev/sprint_evidence_test.ps1.
# Usage: .\scripts\dev\sprint_freigabe.ps1 -Sprint s12 -Paket d2 -Plan <Fingerabdruck, mindestens 12 Zeichen>
#        -MainRoot nur fuer den Test.
# Exit-Code 0 = festgehalten samt Tagebuch-Zeile; 1 = abgelehnt; 2 = festgehalten, Tagebuch-Zeile fehlt (Grund auf stderr).
param([string]$Sprint, [string]$Paket, [string]$Plan, [string]$MainRoot)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\tagebuch.ps1')

try {
    if (-not $Sprint -or -not $Paket -or -not $Plan) { throw '-Sprint, -Paket und -Plan angeben.' }
    $f = Save-SprintApproval $MainRoot $Sprint $Paket $Plan
    Write-Output "Ja des Owners festgehalten für $Sprint-$Paket, Plan-Fassung $($f.plan_sha256.Substring(0, 12)) ($(@($f.gruende) -join '; '))."
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
try {
    $null = Add-TagebuchEvidence -Main (Get-SprintMainRoot $MainRoot) -Obj $f
} catch {
    [Console]::Error.WriteLine("Freigabe steht, Tagebuch-Zeile fehlt: $($_.Exception.Message) Nachtragen: .\scripts\dev\tagebuch_add.ps1 -Nachtragen.")
    exit 2
}
exit 0
