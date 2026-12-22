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
# -Repro '<Satz>': Nachstellung eines Fehler-Pakets (Brief Form 3 mit cause: bug), eine Zeile ohne |, hoechstens 200 Zeichen, oeffentlich
#   im Text der Anfrage. Formen: 'über <Eingang>: <Fall>' (dann verlangt die Pruefung vor dem Einspielen rot vor gruen zu einer Testdatei)
#   oder 'nicht nachgestellt; neu lesen bei: <Auslöser>'. Ablage repro.json, der neueste zaehlt.
# -TestFile <datei>[,...] mit -Run <skript.ps1> [-RunArgs ...] oder -GitHubRun <id>: Beleg "Fall gelaufen" (testrun-<stand12>-<n>.json),
#   auch ein roter. -Run startet das Skript im sauberen Arbeitsordner am Kopf, nachdem der Hook des Owner-Fensters
#   (.claude/hooks/enforce_owner_window.ps1) den Befehl erlaubt hat, und haelt Ende, Ausgabe-Ende und Inhalt (Blob) jeder Testdatei fest.
#   -GitHubRun liest Lauf und Jobs ohne Anmeldung: Kopf im Zweig, Lauf fertig, ein roter Job macht rot, uebersprungene stehen mit Namen
#   darin; aendert der Zweig .github/workflows/, haelt es nichts fest. Ebenso nichts, wenn kein nicht uebersprungener Job jede Suite
#   der Testdatei fuhr (Suiten aus scripts/dev/run_free_gates.ps1 und ihren Treibern, tests/db: Job db); eine Datei ohne Suite in
#   free-gates (z. B. ein Selbsttest aus ci.yml) haelt nur -Run fest. Beide ohne Tagebuch-Zeile (keine Pruefung mit Ergebnis-Text).
# Bibliothek: scripts/lib/sprint_evidence.ps1. Test: scripts/dev/sprint_evidence_test.ps1.
# Usage: .\scripts\dev\sprint_evidence.ps1 -Sprint s12 -Paket d2 -Pruefung code -Bericht <datei>
#        .\scripts\dev\sprint_evidence.ps1 -Sprint s12 -Paket d2 -Defer 0123456789ab/2 -Reason '<ein Satz>' -Entry '<Stueck>'
#        .\scripts\dev\sprint_evidence.ps1 -Sprint s12 -Paket d2 -Repro 'über <Eingang>: <Fall>'
#        .\scripts\dev\sprint_evidence.ps1 -Sprint s12 -Paket d2 -TestFile scripts/dev/x_test.ps1 -Run scripts/dev/x_test.ps1
#        .\scripts\dev\sprint_evidence.ps1 -Sprint s12 -Paket d2 -TestFile tests/db/x/test_fn_y.sql -GitHubRun 123456789
#        -MainRoot, -SessionId nur fuer den Test.
# Exit-Code 0 = Beleg (Eintrag) und Tagebuch-Zeile geschrieben; 1 = kein Beleg (Eintrag); 2 = Beleg (Eintrag) steht, Tagebuch-Zeile
# fehlt (Grund auf stderr), oder fremde -SessionId ausserhalb des Tests. -Repro und -TestFile: 0 = festgehalten (auch ein roter Lauf,
# die Ausgabe nennt rot oder gruen), 1 = nichts festgehalten.
param([string]$Sprint, [string]$Paket, [string]$Pruefung, [string]$Bericht, [string]$MainRoot,
    [string]$Defer, [string]$Reason, [string]$Entry, [string]$Repro, [string[]]$TestFile, [string]$Run, [string[]]$RunArgs, [string]$GitHubRun,
    [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
. (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
$why = if ("$SessionId" -cne "$env:CLAUDE_CODE_HOST_SESSION_ID") { Get-TestOnlySwitchReason -Switch SessionId -MainRoot $MainRoot -ScriptRoot $PSScriptRoot -Instead 'Die eigene Kennung kommt aus der Umgebung (CLAUDE_CODE_HOST_SESSION_ID).' }
if ($why) { [Console]::Error.WriteLine($why); exit 2 }

$isDefer = $Defer -or $PSBoundParameters.ContainsKey('Defer')
if ($isDefer -and ($PSBoundParameters.ContainsKey('Repro') -or $PSBoundParameters.ContainsKey('TestFile') -or $Run -or $GitHubRun)) {
    [Console]::Error.WriteLine('-Repro und -TestFile stehen ohne -Pruefung, -Bericht und -Defer.'); exit 1
}
if ($isDefer) {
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

# Nachstellung und Fall gelaufen: keine Pruefung mit Ergebnis-Text, darum ohne -Pruefung/-Bericht und ohne Tagebuch-Zeile.
if ($PSBoundParameters.ContainsKey('Repro') -or $PSBoundParameters.ContainsKey('TestFile') -or $Run -or $GitHubRun) {
    try {
        if (-not $Sprint -or -not $Paket) { throw '-Sprint und -Paket angeben.' }
        if ($Pruefung -or $Bericht -or $Defer) { throw '-Repro und -TestFile stehen ohne -Pruefung, -Bericht und -Defer.' }
        if ($PSBoundParameters.ContainsKey('Repro')) {
            if ($PSBoundParameters.ContainsKey('TestFile') -or $Run -or $GitHubRun) { throw '-Repro steht allein; den Lauf eigens mit -TestFile festhalten.' }
            $rp = Save-SprintRepro -MainRoot $MainRoot -Sprint $Sprint -Paket $Paket -Text $Repro
            Write-Output "Nachstellung festgehalten ($(if ($rp.form -ceq 'via') { 'über einen Eingang: braucht rot vor grün zu einer Testdatei' } else { 'nicht nachgestellt' })): $($rp.text)"
            exit 0
        }
        if (-not $Run -and -not $GitHubRun) { throw '-TestFile braucht -Run <skript.ps1> [-RunArgs ...] oder -GitHubRun <id>: Ein Lauf, den das Skript weder startet noch abliest, hinterlässt keinen Beleg.' }
        $t = Save-SprintTestRun -MainRoot $MainRoot -Sprint $Sprint -Paket $Paket -TestFiles $TestFile -RepoDir (Get-Location).Path -Run $Run -RunArgs $RunArgs -GitHubRun $GitHubRun
    } catch {
        [Console]::Error.WriteLine($_.Exception.Message)
        exit 1
    }
    if ($t.where -ceq 'local') { foreach ($l in @($t.output_tail)) { Write-Output "  | $l" } }
    $where = if ($t.where -ceq 'github') { "Lauf $($t.run_id) bei GitHub$(if (@($t.skipped_jobs).Count) { ", übersprungen: $(@($t.skipped_jobs) -join ', ')" })$(if (@($t.red_jobs).Count) { ", rot: $(@($t.red_jobs) -join ', ')" })" } else { "lokal, Ende $($t.exit_code)" }
    Write-Output "Fall gelaufen: $(if ($t.ok) { 'grün' } else { 'rot' }), $where, Stand $($t.stand.Substring(0, 12)), Dateien $(@($t.files | ForEach-Object { $_.path }) -join ', ')."
    exit 0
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
