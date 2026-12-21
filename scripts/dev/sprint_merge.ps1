#Requires -Version 7.6
# sprint_merge.ps1 -- spielt ein fertig geprueftes Paket ein (nur die angemeldete Sprint-Leitung, nur aus dem Haupt-Checkout). Der Weg
# steht in config/process.json work.8; welcher gilt, sagt collect.from_sprint (scripts/lib/sprint_collect.ps1):
#   vor from_sprint und mit -Ahead: Anfrage des Paket-Zweigs nach main vorbereiten (alter Weg, Schritte 0-6 unten). Fuehrt nichts
#     zusammen: Eingespielt wird nur die Anfrage bei GitHub ueber scripts/dev/pr_merge.ps1 nach dem Ja des Owners, und die
#     Einspiel-Sperre R13 (scripts/lib/rule_guards.ps1) verlangt dafuer den Beleg, den dieser Schritt schreibt.
#   ab from_sprint mit -Text <datei>: Paket in den aktuellen Sammel-Zweig einspielen (Schritte 0-2 wie unten ohne Beleg mit Ziel main,
#     dann Merge im Ordner lead-collect, Beleg collect-<kopf12>.json, Text collect-text-<kopf12>.md, Tagebuch, Platz fertig, Messpunkt).
#     Der Text braucht mindestens eine Zeile mit "→" (Satz heute → kuenftig der Leitung). Eingefroren (Anfrage des Sammel-Zweigs
#     vorbereitet): nur ein Paket, das schon einmal drin war.
#   -Rebuild [-Without <paket>]: neuer Sammel-Zweig vom Kopf von main mit allen Paketen des aktuellen ausser <paket>, je mit ihrem eingespielten
#     Kopf, ohne neue Paket-Pruefung (nach einem vorausgegangenen Paket enthaelt kein Paket-Kopf den neuen main; den Stand prueft
#     -Final). Fuer ein rotes oder verworfenes Paket und nach einem neuen main.
#   -Final: Pruefung des Sammel-Zweigs mit Beleg (sprint_merge_check.ps1 -Final -Record), Text der Anfrage request-<kopf12>.md im
#     Ordner collect.branch, Tagebuch; nennt Datenschutz, Hochladen, Anfrage und pr_merge.
# Alter Weg im Einzelnen:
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
#      abgelehnt hat (eigene Zahl, nicht in "Abgelehnt"); danach "Nachstellung: ..." und "Fälle gelaufen: <Zahl> (lokal, bei GitHub; grün, rot)".
#      Der Ablauf zeigt die ersten vier Zeilen (Get-SprintRequestText, scripts/lib/sprint_evidence.ps1).
#   5b. Messpunkt: sprint_end_numbers.ps1 (ohne -Record); sein Ergebnis aendert den Exit nicht. Zuletzt, weil er als einziger Schritt
#      ins Netz geht.
#   6. Ausgabe der naechsten Schritte: hochladen, wenn origin/<zweig> nicht auf dem Kopf steht; Anfrage oeffnen mit --body-file <Text der
#      Anfrage>; nach dem Ja des Owners
#      .\scripts\dev\pr_merge.ps1 -Pr <n> -Head <kopf>. Hochladen und Anfrage bleiben Schritte der Leitung.
# Ausgegeben wird erst nach dem letzten Schreibschritt: So schreibt auch ein abgeschnittener Aufruf (| Select-Object -First) alles.
# Fehlt nach einem Fehler oder Abbruch ab Schritt 3 ein Schritt, nennt stderr ihn samt dem Befehl zum Nachholen; derselbe Aufruf
# schreibt nichts doppelt (ein schon eingespielter Kopf wird nicht noch einmal gemerged). Ein hart beendeter Prozess nennt nichts mehr.
# Der Zweig kommt aus -Branch, sonst aus dem Register (sprint_slot.ps1 -Laeuft -Branch). Test: scripts/dev/sprint_merge_test.ps1.
# Usage: .\scripts\dev\sprint_merge.ps1 -Sprint s13 -Package d2 [-Branch <zweig>] [-NoFetch]          alter Weg
#        .\scripts\dev\sprint_merge.ps1 -Sprint s15 -Package d2 -Text <datei> [-Branch <zweig>]       in den Sammel-Zweig
#        .\scripts\dev\sprint_merge.ps1 -Sprint s15 -Package d2 -Ahead                                eigene Anfrage nach main
#        .\scripts\dev\sprint_merge.ps1 -Sprint s15 -Rebuild [-Without <paket>]                       Sammel-Zweig neu aufbauen
#        .\scripts\dev\sprint_merge.ps1 -Sprint s15 -Final                                            Anfrage des Sammel-Zweigs
#        -MainRoot, -SessionId nur fuer den Test (an Pruefung, Platz und Messung durchgereicht); -NoFetch: weder origin/main holen
#        noch in der Messung GitHub lesen.
# Exit-Code 0 = vorbereitet bzw. eingespielt und eingetragen; 1 = abgelehnt; 2 = Fehler.
param([string]$Sprint, [string]$Package, [string]$Branch, [string]$MainRoot, [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID,
    [switch]$NoFetch, [string]$Text, [switch]$Ahead, [switch]$Rebuild, [string]$Without, [switch]$Final)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
. (Join-Path $PSScriptRoot '..\lib\sprint_collect.ps1')

# Ablehnung (Exit 1) von einem Fehler (Exit 2) trennen.
class SprintMergeRejected : System.Exception { SprintMergeRejected([string]$m) : base($m) {} }
function Stop-SprintMerge([string]$Message) { throw [SprintMergeRejected]::new($Message) }

# Select-Object -First beendet das Skript an der naechsten Ausgabezeile still (Exit 0): darum sammeln statt sofort ausgeben.
$log = [System.Collections.Generic.List[string]]::new()
$todo = [System.Collections.Generic.List[string]]::new()
$mode = if ($Final) { 'final' } elseif ($Rebuild) { 'rebuild' } else { 'package' }
$again = ".\scripts\dev\sprint_merge.ps1 -Sprint $Sprint$(if ($Package) { " -Package $Package" })$(if ($Branch) { " -Branch $Branch" })$(if ($Text) { " -Text $Text" })$(if ($Ahead) { ' -Ahead' })$(if ($Rebuild) { ' -Rebuild' })$(if ($Without) { " -Without $Without" })$(if ($Final) { ' -Final' })$(if ($NoFetch) { ' -NoFetch' })"
$code = 0

try {
    if (-not $Sprint) { Stop-SprintMerge '-Sprint angeben.' }
    if (@($Final, $Rebuild, [bool]$Package | Where-Object { $_ }).Count -ne 1) { Stop-SprintMerge 'Genau eins angeben: -Package <paket>, -Rebuild oder -Final.' }
    if ($Without -and -not $Rebuild) { Stop-SprintMerge '-Without gibt es nur mit -Rebuild.' }
    if (($Text -or $Ahead) -and -not $Package) { Stop-SprintMerge '-Text und -Ahead gibt es nur mit -Package.' }
    if ($Text -and $Ahead) { Stop-SprintMerge '-Text oder -Ahead, nicht beides: -Ahead schickt das Paket als eigene Anfrage nach main.' }
    $main = Get-SprintMainRoot $MainRoot
    if (-not $MainRoot) {
        $own = [System.IO.Path]::GetFullPath("$(Invoke-SprintGit $PSScriptRoot @('rev-parse', '--show-toplevel'))".Trim()).TrimEnd('\', '/')
        if ($own -ne [System.IO.Path]::GetFullPath($main).TrimEnd('\', '/')) { Stop-SprintMerge "Nur aus dem Haupt-Checkout ($main) starten, nicht aus einem Arbeitsordner ($own)." }
    }
    try { $lead = Get-SprintLeadFor $main $SessionId } catch { Stop-SprintMerge $_.Exception.Message }
    if ($lead.sprint -cne $Sprint) { Stop-SprintMerge "Die angemeldete Leitung führt Sprint $($lead.sprint), nicht $Sprint." }
    $pass = @{}; if ($MainRoot) { $pass.MainRoot = $main }
    $base = Get-SprintCollectBase (Get-SprintMainDef $main) $Sprint
    if ($mode -ne 'package' -and -not $base) { Stop-SprintMerge "Sprint $Sprint liegt vor collect.from_sprint (config/process.json); dort gibt es keinen Sammel-Zweig." }
    $collect = $mode -eq 'package' -and $base -and -not $Ahead
    if ($Text -and -not $base) { Stop-SprintMerge "Sprint $Sprint liegt vor collect.from_sprint: Dort gibt es keinen Sammel-Zweig, -Text weglassen." }
    if ($mode -eq 'package') {
        $entry = Get-SprintEntry (Read-SprintRegister $main $Sprint) $Package
        if (-not $entry) { Stop-SprintMerge "Paket $Package steht nicht im Register von $Sprint (scripts/dev/sprint_brief.ps1)." }
        if (-not $Branch) { $Branch = "$($entry.branch)" }
        if (-not $Branch) { Stop-SprintMerge "Zweig fehlt im Register für Paket $Package; -Branch angeben." }
        if ($collect) {
            if (-not $Text) { Stop-SprintMerge "Ab collect.from_sprint geht ein Paket in den Sammel-Zweig: -Text <datei> mit dem Satz heute → künftig angeben (oder -Ahead für eine eigene Anfrage nach main)." }
            if (-not [System.IO.File]::Exists($Text)) { Stop-SprintMerge "Datei für -Text fehlt: $Text" }
            $sentence = [System.IO.File]::ReadAllText($Text, $SprintUtf8).Replace("`r`n", "`n")
            if (-not @($sentence.Split("`n") | Where-Object { $_.Contains('→') }).Count) { Stop-SprintMerge "Im Text fehlt die Zeile heute → künftig (mindestens eine Zeile mit →): $Text" }
            if ((Test-SprintCollectFrozen $main $Sprint) -and -not (Test-SprintCollectEverIn $main $Sprint $Package)) {
                Stop-SprintMerge "Der Sammel-Zweig von $Sprint ist eingefroren (Anfrage nach main vorbereitet): Es kommt kein neues Paket mehr hinein; $Package geht in den nächsten Sprint oder mit -Ahead."
            }
        }
    }

    if (-not $NoFetch) {
        $null = & git -C $main remote get-url origin 2>$null
        if ($LASTEXITCODE -eq 0) {
            $f = @(& git -C $main fetch -q origin main 2>&1 | ForEach-Object { "$_" })
            if ($LASTEXITCODE -ne 0) { Stop-SprintMerge "origin/main nicht geholt (git fetch Exit $LASTEXITCODE): $(@($f | Select-Object -First 2) -join ' | '). Netz prüfen, dann denselben Aufruf wiederholen." }
        }
    }
    $mh = Get-SprintMainHead $main

    if ($mode -eq 'rebuild') {
        if (-not $mh.Head) { throw 'weder origin/main noch main gefunden.' }
        $br = @(Get-SprintCollectBranches $main $base)
        if (-not $br.Count) { Stop-SprintMerge "Kein Sammel-Zweig $base; neu aufbauen geht erst, wenn ein Paket eingespielt ist." }
        $cur = $br[-1]
        $pkgs = @((Get-SprintCollectPackages $main $cur.Head $(if (Test-SprintAncestor $main $mh.Head $cur.Head) { $mh.Head } else { "$(Invoke-SprintGit $main @('merge-base', $cur.Head, $mh.Head))".Trim() })).Packages)
        if ($Without -and $pkgs.Paket -cnotcontains $Without) { Stop-SprintMerge "Paket $Without ist nicht im Sammel-Zweig $($cur.Name) ($(if ($pkgs.Count) { $pkgs.Paket -join ', ' } else { 'leer' }))." }
        # Ein Paket, das inzwischen selbst nach main ging (-Ahead), steckt schon im neuen Anfang und faellt aus dem Sammel-Zweig.
        $inMain = @($pkgs | Where-Object { $_.Paket -cne $Without -and (Test-SprintAncestor $main $_.Head $mh.Head) })
        $keep = @($pkgs | Where-Object { $_.Paket -cne $Without -and $inMain -notcontains $_ })
        $name = Get-SprintCollectNextName $base $br
        $wt = try { Initialize-SprintCollectWorktree $main $mh.Head } catch { Stop-SprintMerge "Kein Neu-Aufbau: $($_.Exception.Message)" }
        foreach ($p in $keep) {
            $ev = Read-SprintJson (Get-SprintCollectEvidencePath $main $Sprint $p.Paket $p.Head)
            $r = Invoke-SprintCollectMerge $wt $p.Head (Get-SprintCollectMessage $Sprint $p.Paket "$($ev.zweig)" $p.Head)
            if (-not $r.Ok) { Stop-SprintMerge "Neu-Aufbau abgebrochen bei $Sprint-$($p.Paket): $($r.Reason). Kein neuer Sammel-Zweig; $($cur.Name) bleibt." }
        }
        $tip = "$(Invoke-SprintGit $wt @('rev-parse', 'HEAD'))".Trim()
        $null = Invoke-SprintGit $main @('update-ref', "refs/heads/$name", $tip, '0000000000000000000000000000000000000000')
        $why = "neu aufgebaut$(if ($Without) { " ohne $Sprint-$Without" }) auf main $($mh.Head.Substring(0, 12)), vorher $($cur.Name)"
        $line = Add-JournalLine $main 'Einspielen' "$name $($tip.Substring(0, 12))" "$why`: $(if ($keep.Count) { ($keep | ForEach-Object { "$Sprint-$($_.Paket)" }) -join ', ' } else { 'kein Paket' })" -NurEinmal
        $log.Add("Tagebuch: $line")
        if ($inMain.Count) { $log.Add("Schon in main, nicht neu eingespielt: $(($inMain | ForEach-Object { "$Sprint-$($_.Paket)" }) -join ', ')") }
        $log.Add("Sammel-Zweig $name bei $tip ($why; $($keep.Count) Pakete). Weiter (Leitung):")
        $log.Add("  1. Datenschutz-Prüfung über $name (/privacy-review), dann hochladen: .\scripts\dev\push_branch.ps1 -Branch $name")
        if ($Without) { $log.Add("  2. Folgen für $Sprint-${Without}: fallback.small_red, fallback.big_red, fallback.no (config/process.json). Nach der Reparatur wieder einspielen (nicht bei verworfen): .\scripts\dev\sprint_merge.ps1 -Sprint $Sprint -Package $Without -Text <datei>") }
        $log.Add("  Der alte Sammel-Zweig $($cur.Name) bleibt liegen (Aufräum-Karte am Sprint-Ende).")
    } elseif ($mode -eq 'final') {
        $br = @(Get-SprintCollectBranches $main $base)
        if (-not $br.Count) { Stop-SprintMerge "Kein Sammel-Zweig $base; erst Pakete einspielen." }
        $cur = $br[-1]
        & (Join-Path $PSScriptRoot 'sprint_merge_check.ps1') -Sprint $Sprint -Final -Record @pass | ForEach-Object { $log.Add("$_") }
        if ($LASTEXITCODE -ne 0) { Stop-SprintMerge 'Keine Anfrage vorbereitet: Die Prüfung des Sammel-Zweigs hat abgelehnt (Meldungen in der Ausgabe).' }
        if (-not (Test-MergeRecord $main $cur.Head 'main')) { throw "Beleg für $($cur.Head.Substring(0, 12)) fehlt nach der Prüfung." }
        $todo.AddRange([string[]]@('Text der Anfrage', 'Tagebuch-Zeile'))
        $chk = Test-SprintCollect $main $Sprint
        if ($chk.Head -cne $cur.Head) { Stop-SprintMerge "$($cur.Name) hat sich nach der Prüfung bewegt; denselben Aufruf wiederholen." }
        $body = Join-Path (Get-SprintCollectRecordDir $main $Sprint) "request-$($cur.Head.Substring(0, 12)).md"
        Write-SprintFile $body (Get-SprintCollectText $main $Sprint $chk)
        $null = $todo.Remove('Text der Anfrage')
        $line = Add-JournalLine $main 'Einspielen' "$($cur.Name) $($cur.Head.Substring(0, 12))" "Anfrage nach main vorbereitet: $($cur.Name) mit $($chk.Packages.Count) Paketen, geprüft gegen main $($mh.Head.Substring(0, 12))" -NurEinmal
        $log.Add($(if ($line) { "Tagebuch: $line" } else { 'Tagebuch: Zeile stand schon da.' }))
        $null = $todo.Remove('Tagebuch-Zeile')
        $remote = "$(& git -C $main rev-parse --verify --quiet "refs/remotes/origin/$($cur.Name)" 2>$null)".Trim()
        $log.Add("Anfrage des Sammel-Zweigs vorbereitet: $($cur.Name) bei $($cur.Head); ab jetzt kommt kein neues Paket mehr hinein. Weiter (Leitung):")
        $n = 1; $log.Add("  $n. Datenschutz über den Text der Anfrage: .\scripts\privacy_lint.ps1 -TextFile $body, dann Prüfung Anfrage-Text (/privacy-review)")
        if ($remote -cne $cur.Head) { $n++; $log.Add("  $n. Hochladen (nach Datenschutz-Prüfung und Stempel): .\scripts\dev\push_branch.ps1 -Branch $($cur.Name)") }
        $n++; $log.Add("  $n. Anfrage nach main öffnen (feste Form, docs/reference/sessions.md Release-Ablauf 6): gh pr create --base main --head $($cur.Name) --body-file $body")
        $n++; $log.Add("  $n. Nach grünen Läufen und dem Ja des Owners: .\scripts\dev\pr_merge.ps1 -Pr <Nummer der Anfrage> -Head $($cur.Head)")
    } else {
        $readHead = {
            $h = "$(& git -C $main rev-parse --verify --quiet "refs/heads/$Branch^{commit}" 2>$null)".Trim()
            if ($LASTEXITCODE -eq 1) { Stop-SprintMerge "Zweig $Branch gibt es nicht." }
            if ($LASTEXITCODE -ne 0 -or $h -notmatch '^[0-9a-f]{40}$') { throw "Kopf von $Branch nicht lesbar (git rev-parse Exit $LASTEXITCODE)." }
            $h
        }
        $head = & $readHead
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
        $chkArgs = @{ Sprint = $Sprint; Paket = $Package; Zweig = $Branch } + $pass
        if (-not $collect) { $chkArgs.Record = $true }
        & (Join-Path $PSScriptRoot 'sprint_merge_check.ps1') @chkArgs | ForEach-Object { $log.Add("$_") }
        if ($LASTEXITCODE -ne 0) { Stop-SprintMerge "$(if ($collect) { 'Nicht eingespielt' } else { 'Keine Anfrage vorbereitet' }): Die Prüfung hat abgelehnt (Meldungen in der Ausgabe)." }
        if ((& $readHead) -cne $head) { Stop-SprintMerge "Zweig $Branch hat sich während der Prüfung bewegt; der Beleg gilt dem alten Stand. Denselben Aufruf wiederholen." }
        $mainShort = if ($mh.Head) { $mh.Head.Substring(0, 12) } else { '?' }
        if ($collect) {
            $todo.AddRange([string[]]@('Einspielen in den Sammel-Zweig', 'Beleg des Einspielens', 'Tagebuch-Zeile', 'Paket fertig im Register', 'Messpunkt'))
            $br = @(Get-SprintCollectBranches $main $base)
            $name = if ($br.Count) { $br[-1].Name } else { $base }
            $tip = if ($br.Count) { $br[-1].Head } else { $mh.Head }
            if (-not $tip) { throw 'weder origin/main noch main gefunden.' }
            if (Test-SprintAncestor $main $head $tip) {
                $hit = @((Get-SprintCollectPackages $main $tip $(if ($mh.Head -and (Test-SprintAncestor $main $mh.Head $tip)) { $mh.Head } else { "$(Invoke-SprintGit $main @('merge-base', $tip, $head))".Trim() })).All | Where-Object { $_.Paket -ceq $Package -and $_.Head -ceq $head })
                if (-not $hit.Count) { Stop-SprintMerge "Kopf $($head.Substring(0, 12)) steckt schon in $name, aber ohne eigene Zeile Collect-Package (über ein anderes Paket hereingekommen?): prüfen, welches Paket ihn mitbringt." }
                $merge = $hit[-1].Merge
                $log.Add("Sammel-Zweig: $Package mit $($head.Substring(0, 12)) steckt schon in $name; nicht noch einmal eingespielt.")
            } else {
                $wt = try { Initialize-SprintCollectWorktree $main $tip } catch { $todo.Clear(); Stop-SprintMerge "Nicht eingespielt: $($_.Exception.Message)" }
                $r = Invoke-SprintCollectMerge $wt $head (Get-SprintCollectMessage $Sprint $Package $Branch $head)
                if (-not $r.Ok) { $todo.Clear(); Stop-SprintMerge "Nicht eingespielt: $($r.Reason). $name bleibt bei $($tip.Substring(0, 12))." }
                $merge = $r.Commit
                if ($r.Added.Count) { $log.Add("Nachtrag der Haken im selben Merge: $($r.Added -join ', ')") }
                $null = Invoke-SprintGit $main @('update-ref', "refs/heads/$name", $merge, $(if ($br.Count) { $tip } else { '0000000000000000000000000000000000000000' }))
                $log.Add("Sammel-Zweig: $Package ($Branch bei $($head.Substring(0, 12))) in $name eingespielt als $($merge.Substring(0, 12)).")
            }
            $null = $todo.Remove('Einspielen in den Sammel-Zweig')
            $textPath = Get-SprintCollectEvidencePath $main $Sprint $Package $head 'collect-text'
            if (-not [System.IO.File]::Exists($textPath)) { Write-SprintFile $textPath $sentence }
            $evPath = Get-SprintCollectEvidencePath $main $Sprint $Package $head
            if (-not [System.IO.File]::Exists($evPath)) {
                Write-SprintJson $evPath ([ordered]@{ art = 'collect'; sprint = $Sprint; paket = $Package; zweig = $Branch; head = $head; merge = $merge; collect_branch =$name
                        main = $mh.Head; text_sha256 = (Get-SprintFileSha256 $textPath); geschrieben = (Get-SprintNow) })
            }
            $null = $todo.Remove('Beleg des Einspielens')
            $line = Add-JournalLine $main 'Einspielen' "$Sprint-$Package $($head.Substring(0, 12))" "in den Sammel-Zweig $name eingespielt: $Branch, geprüft gegen main $mainShort" -NurEinmal
        } else {
            if (-not (Test-MergeRecord $main $head 'main')) { throw "Beleg für $($head.Substring(0, 12)) fehlt nach der Prüfung." }
            $todo.AddRange([string[]]@('Tagebuch-Zeile', 'Paket fertig im Register', 'Text der Anfrage', 'Messpunkt'))
            $rec = Read-SprintJson (Get-MergeRecordPath $main $Sprint $Package $head)
            $mainShort = if ("$($rec.main)" -match '^[0-9a-f]{40}$') { "$($rec.main)".Substring(0, 12) } else { '?' }
            $line = Add-JournalLine $main 'Einspielen' "$Sprint-$Package $($head.Substring(0, 12))" "Anfrage nach main vorbereitet: $Branch, geprüft gegen main $mainShort" -NurEinmal
        }
        $log.Add($(if ($line) { "Tagebuch: $line" } else { 'Tagebuch: Zeile stand schon da.' }))
        $null = $todo.Remove('Tagebuch-Zeile')
        if ("$($entry.state)" -ne 'fertig') {
            & (Join-Path $PSScriptRoot 'sprint_slot.ps1') -Fertig -Paket $Package -SessionId $SessionId @pass | ForEach-Object { $log.Add("$_") }
            if ($LASTEXITCODE -ne 0) { throw "sprint_slot.ps1 -Fertig für $Package fehlgeschlagen; Beleg und Tagebuch-Zeile stehen." }
        }
        $null = $todo.Remove('Paket fertig im Register')

        if (-not $collect) {
            # Text der Anfrage: die Eintraege auf der Liste stehen von selbst darin; die Leitung schreibt ihren Text dazu.
            $pk = Get-SprintPackage $main $Sprint $Package
            $body = Join-Path $pk.Dir "request-$($head.Substring(0, 12)).md"
            Write-SprintFile $body (Get-SprintRequestText $pk "$($pk.Brief.start.commit)" $head)
            $log.Add("Text der Anfrage: $body ($(@(Get-Content -LiteralPath $body -TotalCount 4) -join ' | '))")
            $null = $todo.Remove('Text der Anfrage')
        }

        & (Join-Path $PSScriptRoot 'sprint_end_numbers.ps1') -NoFetch:$NoFetch @pass | ForEach-Object { $log.Add("$_") }
        $log.Add("Messpunkt: sprint_end_numbers.ps1 Exit $LASTEXITCODE (ändert das Ergebnis nicht).")
        $null = $todo.Remove('Messpunkt')

        if ($collect) {
            $log.Add("Eingespielt in den Sammel-Zweig $name, nichts nach main. Weiter (Leitung):")
            $log.Add("  1. Datenschutz-Prüfung über $name (/privacy-review), dann hochladen: .\scripts\dev\push_branch.ps1 -Branch $name")
            $log.Add("  2. Ist der kleine Lauf ci auf $name rot: ohne das Paket neu aufbauen: .\scripts\dev\sprint_merge.ps1 -Sprint $Sprint -Rebuild -Without $Package")
        } else {
            $remote = "$(& git -C $main rev-parse --verify --quiet "refs/remotes/origin/$Branch" 2>$null)".Trim()
            $log.Add("Anfrage vorbereitet: $Branch bei $head, nichts zusammengeführt. Weiter (Leitung):")
            $n = 0
            if ($remote -cne $head) { $n++; $log.Add("  $n. Hochladen (nach Datenschutz-Prüfung und Stempel): .\scripts\dev\push_branch.ps1 -Branch $Branch") }
            $n++; $log.Add("  $n. Anfrage nach main öffnen (feste Form, docs/reference/sessions.md Release-Ablauf 6): gh pr create --base main --head $Branch --body-file $body (eigenen Text dazuschreiben)")
            $n++; $log.Add("  $n. Nach grünen Läufen und dem Ja des Owners: .\scripts\dev\pr_merge.ps1 -Pr <Nummer der Anfrage> -Head $head")
            if ($base) { $log.Add("  Danach den Sammel-Zweig auf dem neuen main neu aufbauen: .\scripts\dev\sprint_merge.ps1 -Sprint $Sprint -Rebuild") }
        }
    }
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
