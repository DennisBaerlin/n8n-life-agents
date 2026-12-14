#Requires -Version 7.6
# sprint_merge.ps1 -- spielt einen Arbeitszweig in den Sammel-Zweig integ/<sprint> ein (nur die angemeldete Sprint-Leitung, nur aus
# dem Haupt-Checkout): prueft, fuehrt zusammen, schreibt die Tagebuch-Zeile, gibt den Platz frei und rechnet den Messpunkt.
#   0. Anmeldung: Diese Session ist die Leitung des Sprints (scripts/dev/sprint_lead.ps1).
#   1. Pruefung vor dem Einspielen: scripts/dev/sprint_merge_check.ps1; rot -> Ende.
#   2. Sammel-Ordner (Arbeitsordner von integ/<sprint>, scripts/dev/sprint_integ_worktree.ps1) nicht sauber: Exit 1 mit den
#      Dateien. Was der Haken post-merge neu erzeugt (Kataloge, Site), nennt die Ausgabe nach dem Zusammenfuehren als unkommittet.
#   2b. Kopf von integ bei GitHub (nur wenn wirklich eingespielt wird): Leser und Urteil der GRUEN-SPERRE (scripts/lib/rule_guards.ps1,
#      IntegIncomingWorkflows). Exit 1, wenn es fuer den Kopf keinen Lauf gibt (nicht hochgeladen) oder ein Lauf rot ist; dann auch eine
#      Tagebuch-Zeile Red mit dem zuletzt eingespielten Paket (Kandidaten nennt scripts/dev/integ_culprit.ps1). Ein laufender Lauf sperrt
#      nicht: Sonst wartete jedes Paket auf das vorige. GitHub nicht abrufbar: Exit 1 mit Grund. Volle Laeufe gehoeren auf GitHub
#      (Owner-Charta 14), darum kein Haken-Lauf am Rechner.
#   3. git merge --no-ff des geprueften Stands (Kopf vor und nach der Pruefung gleich, sonst Exit 1). Konflikt: Exit 1 mit den
#      Pfaden. Haken-Ablehnung (Merge gescheitert ohne Konflikt-Pfad): Exit 1, Meldung des Hakens und der Befehl git merge --abort.
#      Steckt der Kopf schon im Sammel-Zweig (auch nach von Hand aufgeloestem Konflikt), wird nur nachgetragen. Exit 1 ohne eigene
#      Commits (Commits ohne Merges auf der ersten Eltern-Linie des Zweigs, die weder im Abzweig noch im Stand von integ vor dem
#      Einspielen stecken; erste Eltern-Linie ohne Merges wie die Messreihe, der Ausschluss von integ kommt hier dazu), wenn der Kopf auf der ersten Eltern-Linie von integ liegt (vorgespult oder nur
#      hereingeholt) und wenn er nur ueber den Einspiel-Commit eines anderen Pakets in integ steckt: kein eigener Einspiel-Commit.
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
# Exit-Code 0 = eingespielt und eingetragen; 1 = abgelehnt, Konflikt oder Sammel-Ordner nicht sauber; 2 = Fehler.
param([string]$Sprint, [string]$Package, [string]$Branch, [string]$MainRoot, [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID,
    [switch]$NoFetch, [string]$RunsFile)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
. (Join-Path $PSScriptRoot '..\lib\rule_guards.ps1')   # Leser und Workflows der GRUEN-SPERRE fuer Schritt 2b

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

# Schritt 2b: Urteil ueber den Kopf von integ bei GitHub. Rueckgabe red | none | ok und die Namen der Workflows dazu.
function Get-IntegHeadVerdict([string]$Sha) {
    $runs = if ($RunsFile) {
        if (-not [System.IO.File]::Exists($RunsFile)) { throw "Lauf-Datei $RunsFile fehlt" }
        @([System.IO.File]::ReadAllText($RunsFile) | ConvertFrom-Json -DateKind String | ForEach-Object { $_ })
    } else { @(Get-WorkflowRuns "head_sha=$Sha&per_page=100") }
    $red = @(); $none = @()
    foreach ($wf in $script:IntegIncomingWorkflows) {
        $v = Get-CiWaitVerdict -Runs $runs -Workflow $wf -Sha $Sha -IncludeBranchRuns
        if ($v.verdict -eq 'red') { $red += $wf } elseif ($v.verdict -eq 'none') { $none += $wf }
    }
    if ($red.Count) { return [pscustomobject]@{ Verdict = 'red'; Workflows = $red } }
    if ($none.Count) { return [pscustomobject]@{ Verdict = 'none'; Workflows = $none } }
    return [pscustomobject]@{ Verdict = 'ok'; Workflows = @() }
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
    if (-not $inside) {
        $short = $integHead.Substring(0, 12)
        try { $gh = Get-IntegHeadVerdict $integHead }
        catch { Stop-SprintMerge "Nicht eingespielt: Läufe für $target ($short) bei GitHub nicht abrufbar ($($_.Exception.Message)). Netz oder App-Schlüssel prüfen, dann denselben Aufruf wiederholen." }
        if ($gh.Verdict -eq 'none') {
            Stop-SprintMerge "Nicht eingespielt: $target ($short) hat bei GitHub keinen Lauf ($($gh.Workflows -join ', ')), der Kopf ist nicht hochgeladen. Erst $upload; dann denselben Aufruf wiederholen."
        }
        if ($gh.Verdict -eq 'red') {
            $pkg = Get-IntegHeadPackage $dir $integHead
            $who = if ($pkg) { "zuletzt eingespielt: $pkg" } else { 'zuletzt eingespielt: unklar (Kopf ist kein Einspiel-Commit)' }
            $null = Add-JournalLine $main 'Red' "$target $short" "rot bei GitHub ($($gh.Workflows -join ', ')); $who" -NurEinmal
            Stop-SprintMerge "Nicht eingespielt: $target ($short) ist bei GitHub rot ($($gh.Workflows -join ', ')); $who. Kandidaten: .\scripts\dev\integ_culprit.ps1 -Branch $target"
        }
        $m = Invoke-MergeGit $dir @('merge', '--no-ff', '-m', "Merge branch '$Branch' into $target", $head)
        if ($m.Code -ne 0) {
            foreach ($l in $m.Out) { Write-Output $l }
            $abort = "Im Sammel-Ordner zurücknehmen: git -C `"$dir`" merge --abort"
            try { $conflicts = @(Invoke-SprintGit $dir @('diff', '--name-only', '--diff-filter=U')) } catch { throw "$($_.Exception.Message) Der Merge ist offen. $abort" }
            if ($conflicts.Count) {
                Stop-SprintMerge "Konflikt in $dir ($($conflicts -join ', ')): von Hand auflösen und committen, dann denselben Aufruf wiederholen."
            }
            Stop-SprintMerge "Ein Haken hat das Einspielen abgelehnt (Meldung oben). $abort"
        }
        $merge = "$(@(Invoke-SprintGit $dir @('rev-parse', 'HEAD'))[0])"
        Write-Output "Eingespielt: $Branch in $target."
    } else {
        Write-Output "Schon eingespielt: $Branch ($($head.Substring(0, 12))) steckt in $target; nur nachgetragen."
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
    Write-Output $upload
} catch [SprintMergeRejected] {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
} catch {
    [Console]::Error.WriteLine("FEHLER: $($_.Exception.Message)")
    exit 2
}
exit 0
