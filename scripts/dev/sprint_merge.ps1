#Requires -Version 7.6
# sprint_merge.ps1 -- spielt einen Arbeitszweig in den Sammel-Zweig integ/<sprint> ein (nur die angemeldete Sprint-Leitung, nur aus
# dem Haupt-Checkout): prueft, fuehrt zusammen, schreibt die Tagebuch-Zeile, gibt den Platz frei und rechnet den Messpunkt.
#   0. Anmeldung: Diese Session ist die Leitung des Sprints (scripts/dev/sprint_lead.ps1).
#   1. Pruefung vor dem Einspielen: scripts/dev/sprint_merge_check.ps1; rot -> Ende.
#   2. Sammel-Ordner (Arbeitsordner von integ/<sprint>, scripts/dev/sprint_integ_worktree.ps1) nicht sauber: Exit 1 mit den
#      Dateien. Was der Haken post-merge neu erzeugt (Kataloge, Site), nennt die Ausgabe nach dem Zusammenfuehren als unkommittet.
#   2b. Kopf von integ bei GitHub (nur wenn wirklich eingespielt wird): Urteil der GRUEN-SPERRE (scripts/lib/integ_head.ps1). Exit 1,
#      wenn es fuer den Kopf keinen Lauf gibt (nicht hochgeladen) oder ein Lauf rot ist; dann auch eine Tagebuch-Zeile
#      Red "integ/<sprint> <kopf12> github" mit dem zuletzt eingespielten Paket (Kandidaten nennt scripts/dev/integ_culprit.ps1). Fertig
#      gruen: Zeile Green mit demselben Bezug. Ein laufender Lauf sperrt nicht: Sonst wartete jedes Paket auf das vorige. GitHub nicht
#      abrufbar: Exit 1 mit Grund. prek nicht gefunden: Exit 1 vor dem Zusammenfuehren. Ausnahme Reparatur: Ist der Kopf von integ
#      lokal rot (offenes Red lokal, auch zusammenhaengend davor) und kommt eines dieser roten Pakete mit einem Kopf, der den rot
#      eingespielten Kopf enthaelt, entfaellt die Abfrage bei GitHub; jedes andere Paket und jeder fremde Zweig sperrt 2b weiter.
#   3. git merge --no-ff des geprueften Stands (Kopf vor und nach der Pruefung gleich, sonst Exit 1). Konflikt: Exit 1 mit den
#      Pfaden. Haken-Ablehnung (Merge gescheitert ohne Konflikt-Pfad): Exit 1, Meldung des Hakens und der Befehl git merge --abort.
#      Steckt der Kopf schon im Sammel-Zweig (auch nach von Hand aufgeloestem Konflikt), wird nur nachgetragen (dazu 3b, solange der
#      Einspiel-Commit der Kopf von integ ist). Exit 1 ohne eigene
#      Commits (Commits ohne Merges auf der ersten Eltern-Linie des Zweigs, die weder im Abzweig noch im Stand von integ vor dem
#      Einspielen stecken; erste Eltern-Linie ohne Merges wie die Messreihe, der Ausschluss von integ kommt hier dazu), wenn der Kopf auf der ersten Eltern-Linie von integ liegt (vorgespult oder nur
#      hereingeholt) und wenn er nur ueber den Einspiel-Commit eines anderen Pakets in integ steckt: kein eigener Einspiel-Commit.
#   3b. Tests des Einspielens: prek run --from-ref <erster Elter> --to-ref <Einspiel-Commit> im Sammel-Ordner, also die Commit-Haken
#      ueber die Dateien, die das Paket in integ aendert (dieselbe Dateimenge wie ein Commit dieser Dateien). Ist der Stand davor lokal
#      rot, beginnt der Bereich beim ersten Elter des aeltesten zusammenhaengend roten Einspiel-Commits: Green heisst dann, alles seit
#      dem letzten gruenen Stand ist gruen. Tagebuch Green bzw. Red "integ/<sprint> <einspiel12> lokal". Rot: Die Schritte 4 bis 6
#      laufen trotzdem (eingespielt ist es), danach Exit 3 statt des Hochlade-Aufrufs, mit dem Weg danach (Reparatur im Zweig, Zweig
#      hochladen, ci gruen, erneut einspielen); war der Stand davor schon rot, sagt die Meldung, dass die Ursache nicht sicher beim Paket liegt, und nennt die
#      roten Pakete.
#      Steht fuer den Einspiel-Commit schon Green lokal, laeuft nichts noch einmal. Haken, die nur den Commit-Index lesen
#      ($IndexOnlyHooks, $IndexOnlyManualHooks), laufen hier nicht; die Ausgabe nennt sie.
#   4. Tagebuch: Einspielen "<sprint>-<paket> <kopf12>" (scripts/lib/journal.ps1; die Messreihe liest genau diesen Bezug), im Text
#      der Hinweis, dass der neue Kopf noch nicht bei GitHub ist.
#   5. sprint_slot.ps1 -Fertig, wenn das Paket noch nicht fertig ist.
#   6. Messpunkt: sprint_end_numbers.ps1 (ohne -Record); sein Ergebnis aendert den Exit des Einspielens nicht.
#   7. Ausgabe: der Aufruf zum Hochladen von integ. Hochladen bleibt Schritt der Leitung (vorher Datenschutz-Pruefung und Stempel).
# Der Zweig kommt aus -Branch, sonst aus dem Register (sprint_slot.ps1 -Laeuft -Branch). Test: scripts/dev/sprint_merge_test.ps1.
# Usage: .\scripts\dev\sprint_merge.ps1 -Sprint s13 -Package d2 [-Branch <zweig>]
#        -MainRoot, -SessionId nur fuer den Test (an Pruefung, Platz und Messung durchgereicht); -NoFetch: die Messung liest GitHub
#        nicht (zu Laeufen dann kein Urteil; Schritt 2b liest GitHub trotzdem). -RunsFile nur fuer den Test: Laeufe als JSON-Liste
#        statt von GitHub, eine fehlende Datei gilt als "GitHub nicht abrufbar"; nur mit -MainRoot in einem anderen Repo als dieses
#        Skript, sonst Exit 2.
# Exit-Code 0 = eingespielt und eingetragen; 1 = abgelehnt, Konflikt oder Sammel-Ordner nicht sauber; 2 = Fehler; 3 = eingespielt und
# eingetragen, aber Tests des Einspielens rot (nicht hochladen).
param([string]$Sprint, [string]$Package, [string]$Branch, [string]$MainRoot, [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID,
    [switch]$NoFetch, [string]$RunsFile)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
. (Join-Path $PSScriptRoot '..\lib\integ_head.ps1')   # Urteil der GRUEN-SPERRE ueber den Kopf von integ fuer Schritt 2b
. (Join-Path $PSScriptRoot '..\lib\devenv.ps1')       # Resolve-Prek fuer Schritt 3b

# Ablehnung (Exit 1) von einem Fehler (Exit 2) trennen.
class SprintMergeRejected : System.Exception { SprintMergeRejected([string]$m) : base($m) {} }
function Stop-SprintMerge([string]$Message) { throw [SprintMergeRejected]::new($Message) }

# Nur wo die Ausgabe samt stderr gezeigt wird (git merge) oder Exit 1 eine Antwort ist; sonst Invoke-SprintGit (wirft, Exit 2).
function Invoke-MergeGit([string]$Dir, [string[]]$GitArgs) {
    $out = @(& git -C $Dir @GitArgs 2>&1 | ForEach-Object { "$_" })
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out }
}

# Ordner, in dem $Ref ausgecheckt ist; '' ohne.
function Get-MergeWorktree([string]$Main, [string]$Ref) {
    $path = ''
    foreach ($line in (Invoke-SprintGit $Main @('worktree', 'list', '--porcelain'))) {
        if ($line.StartsWith('worktree ', [StringComparison]::Ordinal)) { $path = $line.Substring(9) }
        elseif ($line -ceq "branch $Ref") { return $path }
    }
    return ''
}

# Einspiel-Commit: der aelteste Commit der ersten Eltern-Linie von $Target, der $Head enthaelt (auch ein von Hand aufgeloester).
# Voraussetzung: $Head steckt in $Target und liegt nicht selbst auf dieser Linie.
# --ancestry-path zusammen mit --first-parent findet keinen Weg ueber einen zweiten Elter: darum zwei Listen und ihre Schnittmenge.
function Get-MergeCommit([string]$Dir, [string]$Head, [string]$Target) {
    $after = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($c in @(Invoke-SprintGit $Dir @('rev-list', '--ancestry-path', "$Head..$Target"))) { $null = $after.Add($c) }
    $hit = @(@(Invoke-SprintGit $Dir @('rev-list', '--first-parent', "$Head..$Target")) | Where-Object { $after.Contains($_) })
    if (-not $hit.Count) { throw "Einspiel-Commit für $Head nicht gefunden." }
    return $hit[-1]
}

# git-Verwaltung von $Dir ohne geerbte GIT_*-Umleitung; '' wenn nicht lesbar. --work-tree . uebergeht einen falschen
# core.worktree in der geteilten Konfiguration (scripts/lib/git_sandbox.ps1, Get-SharedWorktreeConfig).
function Get-GitCommonDir([string]$Dir) {
    $saved = @{}; foreach ($n in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'GIT_*' } | ForEach-Object { $_.Name })) { $saved[$n] = [Environment]::GetEnvironmentVariable($n); Set-Item "Env:$n" $null }
    try { $c = "$(& git -C $Dir --work-tree . rev-parse --path-format=absolute --git-common-dir 2>$null)".Trim(); $code = $LASTEXITCODE }
    finally { foreach ($n in $saved.Keys) { Set-Item "Env:$n" $saved[$n] } }
    if ($code -ne 0 -or -not $c) { return '' }
    return [System.IO.Path]::GetFullPath($c).TrimEnd('\', '/')
}

# Schritt 2b: Urteil ueber den Kopf von integ bei GitHub (scripts/lib/integ_head.ps1); im Testbetrieb die Laeufe aus -RunsFile.
function Get-MergeHeadVerdict([string]$Sha) {
    if (-not $RunsFile) { return (Get-IntegHeadVerdict -Sha $Sha) }
    if (-not [System.IO.File]::Exists($RunsFile)) { throw "Lauf-Datei $RunsFile fehlt" }
    return (Get-IntegHeadVerdict -Sha $Sha -Runs @([System.IO.File]::ReadAllText($RunsFile) | ConvertFrom-Json -DateKind String | ForEach-Object { $_ }))
}

# Paket, dessen Einspiel-Commit der Kopf von integ ist (zweiter Elter = sein Kopf, Bezug seiner Einspielen-Zeile); '' sonst.
function Get-IntegHeadPackage([string]$Dir, [string]$IntegHead) {
    $second = Invoke-MergeGit $Dir @('rev-parse', '--verify', '--quiet', "$IntegHead^2")
    if ($second.Code -ne 0 -or "$($second.Out[0])" -notmatch '^[0-9a-f]{40}$') { return '' }
    $tail = " $("$($second.Out[0])".Substring(0, 12))"
    $hit = @(Get-SprintCloseDiary $main | Where-Object { $_.Art -ceq 'Einspielen' -and $_.Bezug.StartsWith("$Sprint-", [StringComparison]::Ordinal) -and $_.Bezug.EndsWith($tail, [StringComparison]::Ordinal) } | Select-Object -Last 1)
    if ($hit.Count) { return $hit[0].Bezug.Substring(0, $hit[0].Bezug.Length - $tail.Length) }
    return ''
}

# Commit-Haken, die nur den Commit-Index lesen: Im Bereich sehen sie nichts und waeren leer gruen, darum laufen sie hier nicht
# (SKIP wie bei prek). Sie liefen beim Commit jedes Pakets; ratchet-guard prueft das Einspielen selbst als pre-merge-commit.
$IndexOnlyHooks = @('ratchet-guard', 'comment-lint', 'gitleaks', 'app-window-commit-guard', 'hook-replay-check')
# Lesen ebenfalls nur den Index, stehen aber nur in Stufe manual: laufen weder beim Commit noch hier, nur in der Vollpruefung
# (scripts/ci_prek_shard.ps1 auf GitHub, scripts/pre_push_check.ps1). Die Ausgabe nennt sie, damit keiner still fehlt.
$IndexOnlyManualHooks = @('layout-lint', 'ps-lint')

# Letzter gruener Stand vor $From: Hat $From lokal ein offenes Red, geht es ueber die erste Eltern-Linie zurueck, solange jeder Commit
# eines hat. Sonst verschwaende ein rotes Paket, sobald das naechste gruene darauf eingespielt ist (geprueft waere nur dessen Bereich).
# Rueckgabe: From = Beginn des Bereichs, Red = die zusammenhaengend roten Einspiel-Commits (neuester zuerst), Packages = ihre Pakete,
# Heads = je roter Einspiel-Commit @{ Package; Head = zweiter Elter, '' ohne }.
function Get-MergeTestStart([string]$From) {
    $red = @(); $c = $From
    while (@(Get-JournalOpenRed $main $target $c.Substring(0, 12)) -ccontains 'lokal') {
        $red += $c
        $p = Invoke-MergeGit $dir @('rev-parse', '--verify', '--quiet', "$c^1")
        if ($p.Code -ne 0 -or "$($p.Out[0])" -notmatch '^[0-9a-f]{40}$') { throw "Erster Elter von $($c.Substring(0, 12)) nicht lesbar (Exit $($p.Code))." }
        $c = "$($p.Out[0])"
    }
    $heads = @(foreach ($r in $red) {
            $second = Invoke-MergeGit $dir @('rev-parse', '--verify', '--quiet', "$r^2")
            [pscustomobject]@{ Package = (Get-IntegHeadPackage $dir $r); Head = $(if ($second.Code -eq 0 -and "$($second.Out[0])" -match '^[0-9a-f]{40}$') { "$($second.Out[0])" } else { '' }) }
        })
    $pkgs = @($heads | ForEach-Object { $_.Package } | Where-Object { $_ } | Select-Object -Unique)
    return [pscustomobject]@{ From = $c; Red = $red; Packages = $pkgs; Heads = $heads }
}

# Schritt 3b: Commit-Haken ueber die Dateien seit dem letzten gruenen Stand im Sammel-Ordner, Tagebuch Green/Red lokal. Gibt die
# Meldung bei Rot zurueck, '' bei Gruen. Die Ausgabe von prek geht an den Host, damit sie nicht in die Rueckgabe faellt.
function Invoke-MergeTests([string]$From, [string]$To) {
    $bezug = "$target $($To.Substring(0, 12)) lokal"
    $run = Get-MergeTestStart $From
    $prior = if ($run.Red.Count) { " (rot seit $($run.Red[-1].Substring(0, 12)): $(if ($run.Packages.Count) { $run.Packages -join ', ' } else { 'Paket unklar' }))" } else { '' }
    if ($run.Red.Count) { Write-Host "Der Stand davor ($($From.Substring(0, 12))) ist lokal rot$prior; geprüft wird ab dem letzten grünen Stand $($run.From.Substring(0, 12))." }
    $rangeFrom = $run.From
    Write-Host "Tests des Einspielens: prek run --from-ref $($rangeFrom.Substring(0, 12)) --to-ref $($To.Substring(0, 12)) in $dir"
    Write-Host "Nicht im Bereich (lesen nur den Commit-Index; liefen beim Commit, hier nicht erneut): $($IndexOnlyHooks -join ', '). ratchet-guard prüft das Einspielen selbst (pre-merge-commit). Nicht beim Commit, sondern in der Vollprüfung (GitHub-ci, pre_push_check.ps1): $($IndexOnlyManualHooks -join ', ')."
    $skipBefore = $env:SKIP
    $env:SKIP = (@($skipBefore -split ',' | Where-Object { $_ }) + $IndexOnlyHooks | Select-Object -Unique) -join ','
    Push-Location -LiteralPath $dir
    try { & $prek run --from-ref $rangeFrom --to-ref $To 2>&1 | ForEach-Object { Write-Host "$_" }; $code = $LASTEXITCODE }
    finally { Pop-Location; if ($null -eq $skipBefore) { Remove-Item Env:SKIP -ErrorAction SilentlyContinue } else { $env:SKIP = $skipBefore } }
    if ($code -eq 0) {
        $since = if ($run.Red.Count) { " seit $($rangeFrom.Substring(0, 12))" } else { '' }
        $null = Add-JournalLine $main 'Green' $bezug "Tests nach dem Einspielen von $Sprint-$Package gruen$since" -NurEinmal
        Write-Host "Tests des Einspielens grün$since; Tagebuch: Green $bezug."
        return ''
    }
    $cause = if ($run.Red.Count) { "der Stand davor ($($From.Substring(0, 12))) war schon rot$prior, die Ursache liegt nicht sicher bei $Sprint-$Package" } else { "Ursache in $Sprint-$Package oder im Zusammenspiel mit integ" }
    $null = Add-JournalLine $main 'Red' $bezug "Tests nach dem Einspielen von $Sprint-$Package rot (prek Exit $code); $cause" -NurEinmal
    # Der Weg danach: Die Reparatur kommt als neuer Commit in den Zweig eines der roten Pakete. Fuer den eingehenden Kopf gilt die
    # GRUEN-SPERRE (scripts/lib/rule_guards.ps1, R13): Zweig hochladen, ci gruen; erst dann laesst 2b das erneute Einspielen auf dem
    # lokal roten Kopf von integ zu (unten), die Tests pruefen wieder ab dem letzten gruenen Stand.
    $register = Read-SprintRegister $main $Sprint
    $candidates = @(@("$Sprint-$Package") + @($run.Packages) | Select-Object -Unique | ForEach-Object { $_.Substring($Sprint.Length + 1) })
    $ways = @(foreach ($p in $candidates) {
            $b = if ($p -ceq $Package) { $Branch } else { "$((Get-SprintEntry $register $p).branch)" }
            if (-not $b) { "für ${p}: Zweig laut Register unbekannt, darum hier <Zweig> = der Zweig, mit dem $p eingespielt wurde; 1. die Reparatur als neuen Commit in <Zweig>; 2. den Zweig hochladen lassen: .\scripts\dev\push_branch.ps1 -Branch <Zweig>; 3. den ci-Lauf des Zweigs grün abwarten; 4. erneut einspielen: .\scripts\dev\sprint_merge.ps1 -Sprint $Sprint -Package $p -Branch <Zweig>"; continue }
            "für ${p}: 1. die Reparatur als neuen Commit im Zweig $b; 2. den Zweig hochladen lassen: .\scripts\dev\push_branch.ps1 -Branch $b; 3. den ci-Lauf des Zweigs grün abwarten; 4. erneut einspielen: .\scripts\dev\sprint_merge.ps1 -Sprint $Sprint -Package $p"
        })
    return "Eingespielt, aber Tests rot, $target nicht hochladen: $Branch in $target ($($To.Substring(0, 12))), prek Exit $code (Meldungen oben); $cause. Tagebuch: Red $bezug, das nächste Einspielen auf diesen Kopf prüft ab hier neu. Weiter $($ways -join ' Oder ')"
}

try {
    # Eine Lauf-Datei mit erfundenem Gruen schaltete Schritt 2b ab; darum nur im Testbetrieb: -MainRoot in einem anderen Repo
    # (anderes git-common-dir) als dieses Skript, auch kein Arbeitsordner desselben Repos (Exit 2).
    if ($RunsFile) {
        $own = Get-GitCommonDir $PSScriptRoot
        $other = if ($MainRoot) { Get-GitCommonDir $MainRoot }
        if (-not $own -or -not $other -or [string]::Equals($own, $other, [StringComparison]::OrdinalIgnoreCase)) {
            throw '-RunsFile gilt nur im Testbetrieb; ein echtes Einspielen liest die Läufe bei GitHub.'
        }
    }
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
    $target = "integ/$Sprint"
    $pass = @{}; if ($MainRoot) { $pass.MainRoot = $main }
    $readHead = {
        $r = Invoke-MergeGit $main @('rev-parse', '--verify', '--quiet', "refs/heads/$Branch")
        if ($r.Code -eq 1) { Stop-SprintMerge "Zweig $Branch gibt es nicht." }
        if ($r.Code -ne 0 -or "$($r.Out[0])" -notmatch '^[0-9a-f]{40}$') { throw "Kopf von $Branch nicht lesbar (git rev-parse Exit $($r.Code)): $(@($r.Out | Select-Object -First 2) -join ' | ')" }
        "$($r.Out[0])"
    }
    # Den Stand vor und nach der Pruefung festhalten: Committet die Session dazwischen, spielte ein Merge per Name Ungeprueftes ein.
    $head = & $readHead

    & (Join-Path $PSScriptRoot 'sprint_merge_check.ps1') -Sprint $Sprint -Paket $Package -Zweig $Branch @pass
    if ($LASTEXITCODE -ne 0) { Stop-SprintMerge 'Nicht eingespielt: Die Prüfung vor dem Einspielen hat abgelehnt.' }
    if ((& $readHead) -cne $head) { Stop-SprintMerge "Zweig $Branch hat sich während der Prüfung bewegt; nichts eingespielt. Denselben Aufruf wiederholen." }
    $start = "$($entry.start.commit)"
    if ($start -notmatch '^[0-9a-f]{40}$') { Stop-SprintMerge "Paket $Package hat keinen Abzweig im Register (nie belegt)." }

    $dir = Get-MergeWorktree $main "refs/heads/$target"
    if (-not $dir) { Stop-SprintMerge "Kein Arbeitsordner für ${target}: erst .\scripts\dev\sprint_integ_worktree.ps1 -Sprint $Sprint." }
    $dirty = @(Invoke-SprintGit $dir @('status', '--porcelain'))
    if ($dirty.Count) { Stop-SprintMerge "Sammel-Ordner $dir nicht sauber, erst committen oder klären:`n$($dirty -join "`n")" }
    $any = @(Invoke-SprintGit $dir @('rev-list', '--count', "$start..$head"))
    if ([int]"$($any[0])" -lt 1) { Stop-SprintMerge "Zweig $Branch hat keine eigenen Commits seit dem Abzweig $($start.Substring(0, 12)); nichts einzuspielen." }
    $integHead = "$(@(Invoke-SprintGit $dir @('rev-parse', 'HEAD'))[0])"
    # Nur bis zum Abzweig: $head ist echter Nachfahre von $start und laege dann in diesem Bereich.
    if (@(Invoke-SprintGit $dir @('rev-list', '--first-parent', "$start..$integHead")) -ccontains $head) {
        Stop-SprintMerge "Kopf von $Branch ($($head.Substring(0, 12))) liegt auf der ersten Eltern-Linie von ${target} (vorgespult oder nur hereingeholt): kein Einspiel-Commit; nichts eingetragen. Platz freigeben: .\scripts\dev\sprint_slot.ps1 -Fertig -Paket $Package"
    }
    $inside = Test-SprintAncestor $dir $head $integHead
    $merge = ''
    if ($inside) {
        # Einspiel-Commit dieses Pakets: zweiter Elter genau der Kopf (so fuehrt das Skript zusammen, auch ein von Hand aufgeloester
        # Konflikt). Kam der Kopf ueber ein anderes Paket herein, gehoert ihm kein eigener Einspiel-Commit.
        $merge = Get-MergeCommit $dir $head $integHead
        $second = Invoke-MergeGit $dir @('rev-parse', '--verify', '--quiet', "$merge^2")
        if ($second.Code -notin 0, 1) { throw "git rev-parse $merge^2 fehlgeschlagen (Exit $($second.Code))." }
        if ("$($second.Out[0])" -cne $head) {
            Stop-SprintMerge "Kopf von $Branch steckt in $target, aber nur über $($merge.Substring(0, 12)), nicht über einen eigenen Einspiel-Commit; nichts eingetragen. Platz freigeben: .\scripts\dev\sprint_slot.ps1 -Fertig -Paket $Package"
        }
    }
    # Eigene Commits wie die Messreihe (Get-SprintCloseOwnFiles: erste Eltern-Linie, ohne Merges), dazu ohne den Stand von integ vor
    # dem Einspielen: Was die Session aus integ oder main hereingeholt hat, ist nicht ihre Arbeit.
    $before = if ($inside) { "$merge^1" } else { $integHead }
    $own = @(Invoke-SprintGit $dir @('rev-list', '--count', '--first-parent', '--no-merges', $head, "^$start", "^$before"))
    if ([int]"$($own[0])" -lt 1) { Stop-SprintMerge "Zweig $Branch hat keine eigenen Commits gegenüber dem Abzweig $($start.Substring(0, 12)) und ${target} (gezählt wie die Messreihe: erste Eltern-Linie des Zweigs, ohne Merges); nichts einzuspielen." }
    $upload = "Hochladen (Leitung, nach Datenschutz-Prüfung und Stempel): .\scripts\dev\push_branch.ps1 -Branch $target"
    $prek = Resolve-Prek
    if (-not $prek) { Stop-SprintMerge 'Nicht eingespielt: prek nicht gefunden, ohne prek laufen die Tests des Einspielens nicht. Installieren: winget install --id j178.Prek' }
    $testsRed = ''
    # Reparatur auf lokal rotem Kopf: Nach Exit 3 bleibt integ unhochgeladen (oder bei GitHub ebenso rot), 2b liesse also kein
    # Einspielen mehr zu. Nur fuer ein Paket der zusammenhaengend roten Einspiel-Commits entfaellt darum die Abfrage bei GitHub; die
    # Tests danach pruefen ab dem letzten gruenen Stand, Green erst, wenn alles seitdem gruen ist. Jedes andere Paket sperrt 2b weiter.
    $repair = $false
    if (-not $inside) {
        $short = $integHead.Substring(0, 12)
        $redRun = Get-MergeTestStart $integHead
        # Reparatur nur mit Abstammung: Der eingehende Kopf enthaelt den Kopf, mit dem dieses Paket rot eingespielt wurde. Der Name
        # allein reicht nicht, -Branch ist frei waehlbar.
        $repair = @($redRun.Heads | Where-Object { $_.Package -ceq "$Sprint-$Package" -and $_.Head -and (Test-SprintAncestor $dir $_.Head $head) }).Count -gt 0
        if ($repair) {
            Write-Output "Kopf von $target ($short) ist lokal rot (Einspielen von $($redRun.Packages -join ', ')); $Package kommt mit neuem Kopf als Reparatur: keine Abfrage bei GitHub, die Tests prüfen ab dem letzten grünen Stand $($redRun.From.Substring(0, 12))."
        } else {
            try { $gh = Get-MergeHeadVerdict $integHead }
            catch { Stop-SprintMerge "Nicht eingespielt: Läufe für $target ($short) bei GitHub nicht abrufbar ($($_.Exception.Message)). Netz oder App-Schlüssel prüfen, dann denselben Aufruf wiederholen." }
            if ($gh.Verdict -eq 'none') {
                Stop-SprintMerge "Nicht eingespielt: $target ($short) hat bei GitHub keinen Lauf ($($gh.Workflows -join ', ')), der Kopf ist nicht hochgeladen. Erst $upload; dann denselben Aufruf wiederholen."
            }
            if ($gh.Verdict -eq 'red') {
                $pkg = Get-IntegHeadPackage $dir $integHead
                $who = if ($pkg) { "zuletzt eingespielt: $pkg" } else { 'zuletzt eingespielt: unklar (Kopf ist kein Einspiel-Commit)' }
                $null = Add-JournalLine $main 'Red' "$target $short github" "rot bei GitHub ($($gh.Workflows -join ', ')); $who" -NurEinmal
                # Ein ci-Rot auf integ hat keinen einzelnen Schuldigen (jeder Kopf war vor dem Einspielen ci-gruen): erst wiederholen,
                # bleibt es rot, Reparatur direkt im Sammel-Zweig (R13 trifft nur merge und cherry-pick, scripts/lib/rule_guards.ps1).
                $rerun = if (@($gh.RedRuns).Count) { (@($gh.RedRuns) | ForEach-Object { ".\scripts\dev\workflow_run.ps1 -RerunFailed $_" }) -join '; ' } else { '.\scripts\dev\workflow_run.ps1 -RerunFailed <Lauf-Nummer> (Nummer bei GitHub nachsehen)' }
                Stop-SprintMerge "Nicht eingespielt: $target ($short) ist bei GitHub rot ($($gh.Workflows -join ', ')); $who. Weiter: 1. die roten Jobs einmal wiederholen: $rerun; 2. bleibt es rot: die Reparatur als direkten Commit im Sammel-Ordner $dir, ohne Paket und ohne Code-Beleg, darum nur für Zusammenspiel; dann $upload; 3. Kandidaten: .\scripts\dev\integ_culprit.ps1 -Branch $target"
            }
            if (-not @($gh.Pending).Count) { $null = Add-JournalLine $main 'Green' "$target $short github" 'grün bei GitHub' -NurEinmal }
        }
        $m = Invoke-MergeGit $dir @('merge', '--no-ff', '-m', "Merge branch '$Branch' into $target", $head)
        if ($m.Code -ne 0) {
            foreach ($l in $m.Out) { Write-Output $l }
            $abort = "Im Sammel-Ordner zurücknehmen: git -C `"$dir`" merge --abort"
            try { $conflicts = @(Invoke-SprintGit $dir @('diff', '--name-only', '--diff-filter=U')) } catch { throw "$($_.Exception.Message) Der Merge ist offen. $abort" }
            if ($conflicts.Count) {
                $again = ".\scripts\dev\sprint_merge.ps1 -Sprint $Sprint -Package $Package -Branch $Branch"
                Stop-SprintMerge "Konflikt in $dir ($($conflicts -join ', ')): von Hand auflösen und committen, dann denselben Aufruf wiederholen: $again (prüft die Dateien des Einspielens mit den Commit-Haken und trägt ins Tagebuch ein)."
            }
            Stop-SprintMerge "Ein Haken hat das Einspielen abgelehnt (Meldung oben). $abort"
        }
        $merge = "$(@(Invoke-SprintGit $dir @('rev-parse', 'HEAD'))[0])"
        Write-Output "Eingespielt: $Branch in $target."
        $testsRed = Invoke-MergeTests $integHead $merge
    } else {
        Write-Output "Schon eingespielt: $Branch ($($head.Substring(0, 12))) steckt in $target; nur nachgetragen."
        # Nachholen nach einem von Hand aufgeloesten Konflikt: nur solange der Einspiel-Commit der Kopf ist, sonst prueften die Haken
        # den Arbeitsbaum eines spaeteren Stands.
        $done = @(Get-SprintCloseDiary $main 3>$null | Where-Object { $_.Art -ceq 'Green' -and $_.Bezug -ceq "$target $($merge.Substring(0, 12)) lokal" }).Count
        if ($done) { Write-Output "Tests des Einspielens: schon grün (Tagebuch)." }
        elseif ($merge -ceq $integHead) { $testsRed = Invoke-MergeTests "$(@(Invoke-SprintGit $dir @('rev-parse', "$merge^1"))[0])" $merge }
        else { Write-Output "Tests des Einspielens: nicht nachgeholt, $target ist über $($merge.Substring(0, 12)) hinaus; den späteren Stand prüft GitHub nach dem Hochladen." }
    }
    $line = Add-JournalLine $main 'Einspielen' "$Sprint-$Package $($head.Substring(0, 12))" "$Branch in $target ($($merge.Substring(0, 12))); Kopf noch nicht bei GitHub" -NurEinmal
    Write-Output $(if ($line) { "Tagebuch: $line" } else { 'Tagebuch: Zeile stand schon da.' })
    # Nur ein Hinweis: Eingespielt und eingetragen ist schon, ein Fehler hier haelt Platz und Messung nicht auf.
    $after = @(& git -C $dir -c core.quotepath=false status --porcelain 2>$null)
    if ($LASTEXITCODE -ne 0) { Write-Output "Hinweis: git status im Sammel-Ordner fehlgeschlagen (Exit $LASTEXITCODE); neu erzeugte Dateien selbst prüfen." }
    elseif ($after.Count) { Write-Output "Neu erzeugt und unkommittet im Sammel-Ordner, erst committen:`n$($after -join "`n")" }

    if ("$($entry.state)" -ne 'fertig') {
        & (Join-Path $PSScriptRoot 'sprint_slot.ps1') -Fertig -Paket $Package -SessionId $SessionId @pass
        if ($LASTEXITCODE -ne 0) { throw "sprint_slot.ps1 -Fertig für $Package fehlgeschlagen; eingespielt und eingetragen ist es." }
    }
    & (Join-Path $PSScriptRoot 'sprint_end_numbers.ps1') -NoFetch:$NoFetch @pass
    Write-Output "Messpunkt: sprint_end_numbers.ps1 Exit $LASTEXITCODE (ändert das Ergebnis des Einspielens nicht)."
    if ($testsRed) { [Console]::Error.WriteLine($testsRed); exit 3 }
    Write-Output $upload
} catch [SprintMergeRejected] {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
} catch {
    [Console]::Error.WriteLine("FEHLER: $($_.Exception.Message)")
    exit 2
}
exit 0
