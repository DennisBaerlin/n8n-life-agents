#Requires -Version 7.6
# sprint_evidence.ps1 -- haelt nach einer Pruefung ihren Beleg fest (letzter Schritt jeder Pruefung). Der Ergebnis-Text der Pruefung
# traegt je genau eine Zeile:
#   Stand: <Commit oder Plan-Fingerabdruck, mindestens 12 Zeichen>
#   Funde: <Zahl>
#   Abgelehnt: <Zahl>    (abgelehnte Funde, je mit Grund im Text)
# und hoechstens eine Zeile Erledigt: <Zahl> (offene Funde des Belegs davor, die dieser Lauf als behoben gesehen hat; ohne die
# Zeile bleiben sie offen). Ein offener Fund einer frueheren Runde laesst sich auch mit Grund ablehnen: je Meldung
# '-> begründet aus Vorrunde <stand12>/<nr>: <Grund>' (stand12: erste 12 Zeichen des Stands des Belegs, nr: Zeile unter Meldungen: in dessen
# Ergebnis-Text; der Text der Zeile bleibt wie dort) und im Kopf eine eigene Zeile "Abgelehnt aus Vorrunde: <Zahl>", die weder in Funde noch in Abgelehnt eingeht; ohne Grund, mit
# unbekannter oder schon geschlossener Nummer oder zwei Nummern in einer Zeile gibt es keinen Beleg. Die Schranke sieht nur, dass Grund und
# Nummer dastehen, nicht ob der Grund stimmt. Die Ausgabe nennt die Zahl und, bei offenen Funden, wie viele noch ohne Entscheid sind.
# Code-Pruefungen (code, sicht, paritaet; bezahlt und recherche nur als Form): Stand = sauberer Kopf des Arbeitsordners, in dem der Aufruf laeuft.
# Der Beleg deckt den Bereich vom Ende der bisherigen Kette dieser Pruefung (am Anfang start.commit des Briefs) bis zum Kopf.
# Pruefung plan: Stand = eine mit scripts/dev/sprint_way.ps1 -Plan abgelegte Fassung; jede Runde ein eigener Beleg.
# Kein Beleg (Exit 1), wenn eine Zeile fehlt, der Stand nicht passt, der Arbeitsordner nicht sauber ist oder der Brief nicht mehr
# zum Fingerabdruck im Register passt. Bei code lehnt es auch ab: '-> begründet: auf der Liste', '-> behoben' an einer Meldung auf
# der Liste, Erledigt ueber den offenen Funden ohne die auf der Liste. Schreibt nur in den Haupt-Checkout
# (.claude/sprint/belege/<sprint>/<paket>/) und haengt danach die Zeile zum Beleg an das Tagebuch (scripts/lib/journal.ps1).
# Scheitert die Zeile, bleibt der Beleg. Ausgegeben wird erst nach der Zeile: So schreibt auch ein abgeschnittener Aufruf
# (| Select-Object -First) beides.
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
    } catch {
        [Console]::Error.WriteLine($_.Exception.Message)
        exit 1
    }
    $code = Add-SprintJournalRow $MainRoot $d 'Eintrag steht (nicht neu setzen)'
    $global:LASTEXITCODE = $code
    Write-Output "Auf der Liste: Meldung $($d.finding) des Belegs code $($d.stand.Substring(0, 12)) ($(@($d.places) -join ', ')), Backlog-Eintrag vom $($d.backlog_date)."
    exit $code
}

try {
    if (-not $Sprint -or -not $Paket -or -not $Pruefung -or -not $Bericht) { throw '-Sprint, -Paket, -Pruefung und -Bericht angeben.' }
    $file = (Resolve-Path -LiteralPath $Bericht).Path
    $b = Write-SprintEvidence -MainRoot $MainRoot -Sprint $Sprint -Paket $Paket -Check $Pruefung -ReportFile $file -RepoDir (Get-Location).Path
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
$code = Add-SprintJournalRow $MainRoot $b 'Beleg steht (nicht neu belegen)'
$global:LASTEXITCODE = $code
if ($Pruefung -ceq $SprintPlanCheck) {
    Write-Output "Beleg plan Runde $($b.runde): Fassung $($b.plan_sha256.Substring(0, 12)), Funde $($b.funde), abgelehnt $($b.abgelehnt), offen $($b.offen)."
} else {
    Write-Output "Beleg ${Pruefung}: $($b.von.Substring(0, 12))..$($b.bis.Substring(0, 12)), Funde $($b.funde), abgelehnt $($b.abgelehnt), erledigt $([int]$b.erledigt) von $([int]$b.offen_vorher), offen $($b.offen), Abgelehnt aus Vorrunde: $([int]$b.rejected_prior)."
    # Ein Fund auf der Liste ist entschieden (die Leitung fuehrt ihn im Backlog) und zaehlt nicht als ohne Entscheid.
    # Der Beleg steht schon; scheitert das Lesen der Liste, zaehlt die Ausgabe ohne sie.
    $live = @()
    if ($Pruefung -ceq $SprintDeferCheck) {
        try { $pkg = Get-SprintPackage $MainRoot $Sprint $Paket; $live = @((Get-SprintListed $pkg "$($pkg.Brief.start.commit)" $b.bis).Live) }
        catch { Write-Output "Hinweis: Die Liste liess sich nicht lesen ($($_.Exception.Message)); die Zahlen unten zaehlen sie nicht mit." }
    }
    $onList = $live.Count
    $undecided = [int]$b.offen - $onList
    if ($onList) { Write-Output "$onList Funde stehen auf der Liste (Backlog der Leitung)." }
    if ($undecided -gt 0) {
        # Ein Fund ohne Endung ist keine Entscheidung: Er bleibt offen, bis eine Runde ihn behebt oder mit Grund ablehnt (die Pruefung vor dem Einspielen lehnt solange ab).
        # Auf der Liste steht ein Fund dieser Runde nur, wenn sein Eintrag am Stand dieses Belegs haengt.
        $thisRound = [Math]::Min([Math]::Max(0, [int]$b.funde - [int]$b.abgelehnt - @($live | Where-Object { "$($_.stand)" -ceq "$($b.bis)" }).Count), $undecided)
        Write-Output "$undecided Funde ohne Entscheid (diese Runde $thisRound, aus Vorrunden $($undecided - $thisRound)): einarbeiten oder mit Grund ablehnen."
        Write-Output "  Einarbeiten: committen, die Prüfung über die Änderung noch einmal laufen lassen, neu belegen; ihr Ergebnis-Text nennt die behobenen mit Erledigt: <Zahl> und '-> behoben' je Meldung."
        Write-Output "  Ablehnen: je Meldung '-> begründet: <Grund>' (Fund dieser Runde) oder '-> begründet aus Vorrunde <stand12>/<nr>: <Grund>' (offener Fund einer früheren Runde, im Kopf Abgelehnt aus Vorrunde: <Zahl>); je Meldung ein eigener Grund, kein Sammel-Grund."
    }
}
exit $code
