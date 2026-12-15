#Requires -Version 7.6
# sprint_evidence.ps1 -- haelt nach einer Pruefung ihren Beleg fest (letzter Schritt jeder Pruefung). Der Ergebnis-Text der Pruefung
# traegt je genau eine Zeile:
#   Stand: <Commit oder Plan-Fingerabdruck, mindestens 12 Zeichen>
#   Funde: <Zahl>
#   Abgelehnt: <Zahl>    (abgelehnte Funde, je mit Grund im Text)
# und hoechstens eine Zeile Erledigt: <Zahl> (offene Funde des Belegs davor, die dieser Lauf als behoben gesehen hat; ohne die
# Zeile bleiben sie offen).
# Code-Pruefungen (code, sicht, paritaet; bezahlt und recherche nur als Form): Stand = sauberer Kopf des Arbeitsordners, in dem der Aufruf laeuft.
# Der Beleg deckt den Bereich vom Ende der bisherigen Kette dieser Pruefung (am Anfang start.commit des Briefs) bis zum Kopf.
# Pruefung plan: Stand = eine mit scripts/dev/sprint_way.ps1 -Plan abgelegte Fassung; jede Runde ein eigener Beleg.
# Kein Beleg (Exit 1), wenn eine Zeile fehlt, der Stand nicht passt, der Arbeitsordner nicht sauber ist oder der Brief nicht mehr
# zum Fingerabdruck im Register passt. Bei code lehnt es auch ab: '-> begründet: auf der Liste', '-> behoben' an einer Meldung auf
# der Liste, Erledigt ueber den offenen Funden ohne die auf der Liste. Schreibt nur in den Haupt-Checkout
# (.claude/sprint/belege/<sprint>/<paket>/) und haengt danach die Zeile zum Beleg an das Tagebuch (scripts/lib/journal.ps1).
# Scheitert die Zeile, bleibt der Beleg.
# -Defer <stand12>/<nr> -Reason '<ein Satz>' -Entry '<Stueck eines Backlog-Eintrags>': nur die angemeldete Leitung setzt Meldung <nr>
#   (ab 1) des Belegs code mit Stand <stand12> auf die Liste: Sie liegt ausserhalb der Dateien des Briefs (jede genannte Datei, mit
#   oder ohne Zeile) und bricht das Fertig-wenn nicht. Der Eintrag mindert die offenen Funde der Kette, solange die Backlog-Zeile
#   unveraendert steht und die Meldung offen bleibt, und steht mit Ort, Grund und Datum im Text der Anfrage (sprint_merge.ps1). Der
#   Grund ist oeffentlich: Text der Anfrage, dazu privacy_lint wie fuer jeden Anfrage-Text. Lehnt ab: keine Leitung, Grund leer,
#   mehrzeilig, mit | oder ueber 300 Zeichen, Entry trifft nicht genau einen Backlog-Eintrag, Beleg nicht in der Kette, Meldung fehlt,
#   hat eine Endung oder nennt keine Datei:Zeile, spaeter mit Endung, eine Datei des Briefs, schon auf der Liste, mehr Eintraege als
#   offene Funde. Ist die Backlog-Zeile geaendert oder geloescht, laesst sich die Meldung neu setzen. Tagebuch-Zeile Deferred.
# Bibliothek: scripts/lib/sprint_evidence.ps1. Test: scripts/dev/sprint_evidence_test.ps1.
# Usage: .\scripts\dev\sprint_evidence.ps1 -Sprint s12 -Paket d2 -Pruefung code -Bericht <datei>
#        .\scripts\dev\sprint_evidence.ps1 -Sprint s12 -Paket d2 -Defer 0123456789ab/2 -Reason '<ein Satz>' -Entry '<Stueck>'
#        -MainRoot, -SessionId nur fuer den Test.
# Exit-Code 0 = Beleg (Eintrag) und Tagebuch-Zeile geschrieben; 1 = kein Beleg (Eintrag); 2 = Beleg (Eintrag) steht, Tagebuch-Zeile
# fehlt (Grund auf stderr), oder fremde -SessionId ausserhalb des Tests.
param([string]$Sprint, [string]$Paket, [string]$Pruefung, [string]$Bericht, [string]$MainRoot,
    [string]$Defer, [string]$Reason, [string]$Entry, [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
. (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
$why = if ("$SessionId" -cne "$env:CLAUDE_CODE_HOST_SESSION_ID") { Get-TestOnlySwitchReason -Switch SessionId -MainRoot $MainRoot -ScriptRoot $PSScriptRoot -Instead 'Die eigene Kennung kommt aus der Umgebung (CLAUDE_CODE_HOST_SESSION_ID).' }
if ($why) { [Console]::Error.WriteLine($why); exit 2 }

if ($Defer -or $PSBoundParameters.ContainsKey('Defer')) {
    try {
        if (-not $Sprint -or -not $Paket) { throw '-Sprint und -Paket angeben.' }
        if ($Pruefung -or $Bericht) { throw '-Defer steht ohne -Pruefung und -Bericht.' }
        $d = Save-SprintDeferral -MainRoot $MainRoot -Sprint $Sprint -Paket $Paket -Ref $Defer -Reason $Reason -Entry $Entry -SessionId $SessionId
        Write-Output "Auf der Liste: Meldung $($d.finding) des Belegs code $($d.stand.Substring(0, 12)) ($(@($d.places) -join ', ')), Backlog-Eintrag vom $($d.backlog_date)."
    } catch {
        [Console]::Error.WriteLine($_.Exception.Message)
        exit 1
    }
    try {
        $null = Add-JournalEvidence -Main (Get-SprintMainRoot $MainRoot) -Obj $d
    } catch {
        [Console]::Error.WriteLine("Eintrag steht, Tagebuch-Zeile fehlt: $($_.Exception.Message) Nicht neu setzen, sondern .\scripts\dev\journal_add.ps1 -Nachtragen.")
        exit 2
    }
    exit 0
}

try {
    if (-not $Sprint -or -not $Paket -or -not $Pruefung -or -not $Bericht) { throw '-Sprint, -Paket, -Pruefung und -Bericht angeben.' }
    $file = (Resolve-Path -LiteralPath $Bericht).Path
    $b = Write-SprintEvidence -MainRoot $MainRoot -Sprint $Sprint -Paket $Paket -Check $Pruefung -ReportFile $file -RepoDir (Get-Location).Path
    if ($Pruefung -ceq $SprintPlanCheck) {
        Write-Output "Beleg plan Runde $($b.runde): Fassung $($b.plan_sha256.Substring(0, 12)), Funde $($b.funde), abgelehnt $($b.abgelehnt), offen $($b.offen)."
    } else {
        Write-Output "Beleg ${Pruefung}: $($b.von.Substring(0, 12))..$($b.bis.Substring(0, 12)), Funde $($b.funde), abgelehnt $($b.abgelehnt), erledigt $([int]$b.erledigt) von $([int]$b.offen_vorher), offen $($b.offen)."
        if ($b.offen) { Write-Output 'Offene Funde: einarbeiten, committen, Prüfung über die Änderung noch einmal laufen lassen und neu belegen; ihr Ergebnis-Text nennt die behobenen mit Erledigt: <Zahl>.' }
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
try {
    $null = Add-JournalEvidence -Main (Get-SprintMainRoot $MainRoot) -Obj $b
} catch {
    [Console]::Error.WriteLine("Beleg steht, Tagebuch-Zeile fehlt: $($_.Exception.Message) Nicht neu belegen, sondern .\scripts\dev\journal_add.ps1 -Nachtragen.")
    exit 2
}
exit 0
