#Requires -Version 7.6
# sprint_merge.ps1 -- bereitet die Anfrage eines Arbeitszweigs nach main vor (nur die angemeldete Sprint-Leitung, nur aus dem
# Haupt-Checkout). Fuehrt nichts zusammen: Eingespielt wird nur die Anfrage bei GitHub ueber scripts/dev/pr_merge.ps1 nach dem Ja des
# Owners, und die Einspiel-Sperre R13 (scripts/lib/rule_guards.ps1) verlangt dafuer den Beleg, den dieser Schritt schreibt.
#   0. Anmeldung: Diese Session ist die Leitung des Sprints (scripts/dev/sprint_lead.ps1).
#   1. origin/main holen (git fetch origin main), damit Punkt main gegen den Stand bei GitHub prueft; nur mit Remote origin und ohne
#      -NoFetch, sonst gilt der lokale Stand. Scheitert das Holen: Exit 1.
#   1b. Zweig ohne Commits ausserhalb von main oder mit demselben Inhalt wie main (nur main hereingeholt): Exit 1 (keine Anfrage noetig).
#   2. Pruefung mit Beleg: scripts/dev/sprint_merge_check.ps1 -Record (Punkt main: der Zweig enthaelt den Kopf von main; Beleg
#      einspielen-<kopf12>.json mit Ziel main fuer genau den geprueften Kopf, scripts/lib/merge_record.ps1). Rot: Exit 1, keine Zeile.
#      Kopf vor und nach der Pruefung gleich, sonst Exit 1.
#   3. Tagebuch: Einspielen "<sprint>-<paket> <kopf12>" (scripts/lib/journal.ps1; die Messreihe liest genau diesen Bezug, das
#      Erweitern eines fertigen Pakets ebenso).
#   4. sprint_slot.ps1 -Fertig, wenn das Paket noch nicht fertig ist.
#   5. Text der Anfrage: request-<kopf12>.md im Beleg-Ordner, je Eintrag auf der Liste eine Zeile, ohne Eintrag "Auf der Liste: 0";
#      die zweite Zeile "Abgelehnt aus Vorrunde: <Zahl>" zaehlt die offenen Funde frueherer Runden, die eine Session mit Grund
#      abgelehnt hat (eigene Zahl, nicht in "Abgelehnt"); der Ablauf zeigt beide Zeilen (Get-SprintRequestText, scripts/lib/sprint_evidence.ps1).
#   5b. Messpunkt: sprint_end_numbers.ps1 (ohne -Record); sein Ergebnis aendert den Exit nicht. Zuletzt, weil er als einziger Schritt
#      ins Netz geht.
#   6. Ausgabe der naechsten Schritte: hochladen, wenn origin/<zweig> nicht auf dem Kopf steht; Anfrage oeffnen mit --body-file <Text der
#      Anfrage>; nach dem Ja des Owners
#      .\scripts\dev\pr_merge.ps1 -Pr <n> -Head <kopf>. Hochladen und Anfrage bleiben Schritte der Leitung.
# Ausgegeben wird erst nach dem letzten Schreibschritt: So schreibt auch ein abgeschnittener Aufruf (| Select-Object -First) alles.
# Fehlt nach einem Fehler oder Abbruch ab Schritt 3 ein Schritt, nennt stderr ihn samt dem Befehl zum Nachholen; derselbe Aufruf
# schreibt nichts doppelt. Ein hart beendeter Prozess nennt nichts mehr.
# Der Zweig kommt aus -Branch, sonst aus dem Register (sprint_slot.ps1 -Laeuft -Branch). Test: scripts/dev/sprint_merge_test.ps1.
# Usage: .\scripts\dev\sprint_merge.ps1 -Sprint s13 -Package d2 [-Branch <zweig>] [-NoFetch]
#        -MainRoot, -SessionId nur fuer den Test (an Pruefung, Platz und Messung durchgereicht); -NoFetch: weder origin/main holen
#        noch in der Messung GitHub lesen.
# Exit-Code 0 = vorbereitet und eingetragen; 1 = abgelehnt; 2 = Fehler.
param([string]$Sprint, [string]$Package, [string]$Branch, [string]$MainRoot, [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID,
    [switch]$NoFetch)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
. (Join-Path $PSScriptRoot '..\lib\merge_record.ps1')

# Ablehnung (Exit 1) von einem Fehler (Exit 2) trennen.
class SprintMergeRejected : System.Exception { SprintMergeRejected([string]$m) : base($m) {} }
function Stop-SprintMerge([string]$Message) { throw [SprintMergeRejected]::new($Message) }

# Select-Object -First beendet das Skript an der naechsten Ausgabezeile still (Exit 0): darum sammeln statt sofort ausgeben.
$log = [System.Collections.Generic.List[string]]::new()
$todo = [System.Collections.Generic.List[string]]::new()
$again = ".\scripts\dev\sprint_merge.ps1 -Sprint $Sprint -Package $Package$(if ($Branch) { " -Branch $Branch" })$(if ($NoFetch) { ' -NoFetch' })"
$code = 0

try {
    if (-not $Sprint -or -not $Package) { Stop-SprintMerge '-Sprint und -Package angeben.' }
    $main = Get-SprintMainRoot $MainRoot
    if (-not $MainRoot) {
        $own = [System.IO.Path]::GetFullPath("$(Invoke-SprintGit $PSScriptRoot @('rev-parse', '--show-toplevel'))".Trim()).TrimEnd('\', '/')
        if ($own -ne [System.IO.Path]::GetFullPath($main).TrimEnd('\', '/')) { Stop-SprintMerge "Nur aus dem Haupt-Checkout ($main) starten, nicht aus einem Arbeitsordner ($own)." }
    }
    try { $lead = Get-SprintLeadFor $main $SessionId } catch { Stop-SprintMerge $_.Exception.Message }
    if ($lead.sprint -cne $Sprint) { Stop-SprintMerge "Die angemeldete Leitung führt Sprint $($lead.sprint), nicht $Sprint." }
    $entry = Get-SprintEntry (Read-SprintRegister $main $Sprint) $Package
    if (-not $entry) { Stop-SprintMerge "Paket $Package steht nicht im Register von $Sprint (scripts/dev/sprint_brief.ps1)." }
    if (-not $Branch) { $Branch = "$($entry.branch)" }
    if (-not $Branch) { Stop-SprintMerge "Zweig fehlt im Register für Paket $Package; -Branch angeben." }
    $pass = @{}; if ($MainRoot) { $pass.MainRoot = $main }

    if (-not $NoFetch) {
        $null = & git -C $main remote get-url origin 2>$null
        if ($LASTEXITCODE -eq 0) {
            $f = @(& git -C $main fetch -q origin main 2>&1 | ForEach-Object { "$_" })
            if ($LASTEXITCODE -ne 0) { Stop-SprintMerge "origin/main nicht geholt (git fetch Exit $LASTEXITCODE): $(@($f | Select-Object -First 2) -join ' | '). Netz prüfen, dann denselben Aufruf wiederholen." }
        }
    }
    $readHead = {
        $h = "$(& git -C $main rev-parse --verify --quiet "refs/heads/$Branch^{commit}" 2>$null)".Trim()
        if ($LASTEXITCODE -eq 1) { Stop-SprintMerge "Zweig $Branch gibt es nicht." }
        if ($LASTEXITCODE -ne 0 -or $h -notmatch '^[0-9a-f]{40}$') { throw "Kopf von $Branch nicht lesbar (git rev-parse Exit $LASTEXITCODE)." }
        $h
    }
    $head = & $readHead
    $mh = Get-SprintMainHead $main
    # Inhalt statt Zahl der Commits: Ein Zweig, der nur main hereingeholt hat, traegt denselben Baum wie main; eine Konfliktloesung
    # im Merge-Commit dagegen aendert ihn und zaehlt als eigene Arbeit.
    if ($mh.Head) {
        $ownCount = [int]"$(Invoke-SprintGit $main @('rev-list', '--count', $head, "^$($mh.Head)"))".Trim()
        $null = & git -C $main diff --quiet $mh.Head $head 2>$null
        $same = $LASTEXITCODE -eq 0
        if (-not $same -and $LASTEXITCODE -ne 1) { throw "git diff $($mh.Ref) $Branch fehlgeschlagen (Exit $LASTEXITCODE)." }
        if ($ownCount -lt 1 -or $same) {
            Stop-SprintMerge "Zweig $Branch bringt nichts, was nicht schon in main ($($mh.Ref)) steht; keine Anfrage nötig. Platz freigeben: .\scripts\dev\sprint_slot.ps1 -Fertig -Paket $Package"
        }
    }
    & (Join-Path $PSScriptRoot 'sprint_merge_check.ps1') -Sprint $Sprint -Paket $Package -Zweig $Branch -Record @pass | ForEach-Object { $log.Add("$_") }
    if ($LASTEXITCODE -ne 0) { Stop-SprintMerge 'Keine Anfrage vorbereitet: Die Prüfung hat abgelehnt (Meldungen in der Ausgabe).' }
    if ((& $readHead) -cne $head) { Stop-SprintMerge "Zweig $Branch hat sich während der Prüfung bewegt; der Beleg gilt dem alten Stand. Denselben Aufruf wiederholen." }
    if (-not (Test-MergeRecord $main $head 'main')) { throw "Beleg für $($head.Substring(0, 12)) fehlt nach der Prüfung." }
    $todo.AddRange([string[]]@('Tagebuch-Zeile', 'Paket fertig im Register', 'Text der Anfrage', 'Messpunkt'))
    $rec = Read-SprintJson (Get-MergeRecordPath $main $Sprint $Package $head)
    $mainShort = if ("$($rec.main)" -match '^[0-9a-f]{40}$') { "$($rec.main)".Substring(0, 12) } else { '?' }

    $line = Add-JournalLine $main 'Einspielen' "$Sprint-$Package $($head.Substring(0, 12))" "Anfrage nach main vorbereitet: $Branch, geprüft gegen main $mainShort" -NurEinmal
    $log.Add($(if ($line) { "Tagebuch: $line" } else { 'Tagebuch: Zeile stand schon da.' }))
    $null = $todo.Remove('Tagebuch-Zeile')
    if ("$($entry.state)" -ne 'fertig') {
        & (Join-Path $PSScriptRoot 'sprint_slot.ps1') -Fertig -Paket $Package -SessionId $SessionId @pass | ForEach-Object { $log.Add("$_") }
        if ($LASTEXITCODE -ne 0) { throw "sprint_slot.ps1 -Fertig für $Package fehlgeschlagen; Beleg und Tagebuch-Zeile stehen." }
    }
    $null = $todo.Remove('Paket fertig im Register')

    # Text der Anfrage: die Eintraege auf der Liste stehen von selbst darin; die Leitung schreibt ihren Text dazu.
    $pk = Get-SprintPackage $main $Sprint $Package
    $body = Join-Path $pk.Dir "request-$($head.Substring(0, 12)).md"
    Write-SprintFile $body (Get-SprintRequestText $pk "$($pk.Brief.start.commit)" $head)
    $log.Add("Text der Anfrage: $body ($(@(Get-Content -LiteralPath $body -TotalCount 2) -join ' | '))")
    $null = $todo.Remove('Text der Anfrage')

    & (Join-Path $PSScriptRoot 'sprint_end_numbers.ps1') -NoFetch:$NoFetch @pass | ForEach-Object { $log.Add("$_") }
    $log.Add("Messpunkt: sprint_end_numbers.ps1 Exit $LASTEXITCODE (ändert das Ergebnis nicht).")
    $null = $todo.Remove('Messpunkt')

    $remote = "$(& git -C $main rev-parse --verify --quiet "refs/remotes/origin/$Branch" 2>$null)".Trim()
    $log.Add("Anfrage vorbereitet: $Branch bei $head, nichts zusammengeführt. Weiter (Leitung):")
    $n = 0
    if ($remote -cne $head) { $n++; $log.Add("  $n. Hochladen (nach Datenschutz-Prüfung und Stempel): .\scripts\dev\push_branch.ps1 -Branch $Branch") }
    $n++; $log.Add("  $n. Anfrage nach main öffnen (feste Form, docs/reference/sessions.md Release-Ablauf 6): gh pr create --base main --head $Branch --body-file $body (eigenen Text dazuschreiben)")
    $n++; $log.Add("  $n. Nach grünen Läufen und dem Ja des Owners: .\scripts\dev\pr_merge.ps1 -Pr <Nummer der Anfrage> -Head $head")
} catch [SprintMergeRejected] {
    [Console]::Error.WriteLine($_.Exception.Message)
    $code = 1
} catch {
    [Console]::Error.WriteLine("FEHLER: $($_.Exception.Message)")
    $code = 2
} finally {
    # Auch bei Strg+C: finally laeuft dann ohne catch.
    if ($todo.Count) { [Console]::Error.WriteLine("Unvollständig. Es fehlt: $($todo -join ', '). Nachholen (schreibt nichts doppelt): $again") }
}
$global:LASTEXITCODE = $code
$log
exit $code
