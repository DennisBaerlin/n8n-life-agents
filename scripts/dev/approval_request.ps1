#Requires -Version 7.6
# approval_request.ps1 -- bittet den Repo-Besitzer bei GitHub um sein Ja zu einer Anfrage nach main, aber nur wenn es nötig ist, damit
# sich GitHub genau einmal je Anfrage bei ihm meldet, und zwar wenn alles grün ist und nur noch sein Ja fehlt. Beim Push hängt es nicht dran:
# Dort sind die Checks nie grün.
# Reihenfolge, jede Stufe endet mit einem Satz; nur die letzte schreibt bei GitHub (genau eine Anforderung, kein Approve, kein Einspielen):
#   0. Rolle an der Kennung der laufenden Session (CLAUDE_CODE_HOST_SESSION_ID, Get-SprintLeadFor, wie pr_merge.ps1): nur die angemeldete
#      Sprint-Leitung fordert an; jede andere Session endet mit Exit 2 vor dem ersten Abruf. Grenze: Wer die Umgebungsvariable im Befehl
#      selbst setzt, umgeht das; Schutz vor Vergessen, nicht vor Absicht (Owner-Charta 12).
#   1. Anfrage offen, kein Entwurf, base main, Kopf = -Head (jedes einzeln geprüft, wie pr_merge.ps1).
#   2. Letzte Entscheidung des Repo-Besitzers (pulls/<n>/reviews, chronologisch) ist APPROVED und gilt genau -Head: nichts tun. Eine
#      Freigabe, die ein Push verworfen hat (GitHub zeigt sie als DISMISSED, dismiss_stale_reviews), oder eine an einem früheren Kopf zählt nicht.
#      Ist es CHANGES_REQUESTED an genau diesem Kopf, wird ebenfalls nichts angefordert (ohne neuen Stand wäre es eine leere zweite Meldung).
#   3. Der Repo-Besitzer steht schon in requested_reviewers: nichts tun, "angefordert seit <Zeit>" (Zeit aus issues/<n>/events, der letzte
#      review_requested für ihn, höchstens 1000 Ereignisse gelesen; nicht lesbar = "Zeitpunkt nicht lesbar", kein Fehler). Eine offene Anforderung hängt an keinem Kopf und
#      bleibt über einen Push stehen; sie gilt hier ohne Rücksicht auf den Kopf, weil der Owner sie schon in seiner Liste hat. Ist nach
#      der Anforderung Nachschub gekommen und der Stand nicht bereit (Stufen 4 und 5), hängt der Satz den Grund an; Exit 0 bleibt und es wird nichts geschrieben, ein Lesefehler lässt die Zugabe weg.
#   4. Der Kopf liegt nicht hinter main (compare/main...<Kopf>, behind_by 0; der Regelsatz von main verlangt einen aktuellen Zweig, und der Einmisch-Push
#      verwürfe das Ja gleich wieder): sonst nichts anfordern, "erst main einmischen".
#   5. Jeder Pflicht-Check aus config/process.json github_gate hat am Kopf einen Check-Run (der neueste dieses Namens) mit success, skipped
#      oder neutral (so zählt GitHub einen Pflicht-Check); sonst nichts anfordern, der Satz nennt je Name den Zustand. Grenze: Die Quelle des
#      Check-Runs (Actions) wird nicht geprüft, das tut GitHub beim Einspielen.
#   6. Vor dem Schreiben pulls/<n> noch einmal lesen: Kopf bewegt oder inzwischen angefordert (gleichzeitiger Aufruf) = nichts schreiben.
#   7. POST pulls/<n>/requested_reviewers {reviewers: [<Repo-Besitzer>]}; die Antwort muss ihn nennen. Der Login ist der Besitzer im Repo-Slug,
#      dieselbe Quelle wie in pr_merge.ps1 (ein Umzug des Repos in eine Organisation träfe beide Skripte gleich). Satz für den Chat mit Link.
# Das Token der App lebt nur im Speicher dieses Prozesses (nie in der Umgebung, nie in einer Datei, nie in einer Ausgabe).
# Usage: .\scripts\dev\approval_request.ps1 -Pr 24 -Head <sha40>
#        -MainRoot, -SessionId, -Rest { param($Method, $Uri, $Token, $Body) }, -TokenScript nur für den Test (scripts/dev/approval_request_test.ps1),
#        und nur mit -MainRoot in einem Wegwerf-Ordner im Temp-Ordner, sonst Exit 2.
# Exit-Code 0 = angefordert oder nichts nötig (Freigabe liegt vor, schon angefordert); 1 = nicht angefordert (Anfrage nicht offen, Entwurf oder nicht auf main gerichtet, Kopf
#           bewegt, Änderungswunsch an diesem Kopf, Kopf hinter main, Pflicht-Checks nicht grün); 2 = Fehler (Aufruf, Rolle, App, GitHub-Antwort unlesbar, Ausgang der Anforderung offen).
param([string]$Pr, [string]$Head, [string]$MainRoot, [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID, [scriptblock]$Rest, [string]$TokenScript)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_start.ps1')
. (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
. (Join-Path $PSScriptRoot '..\lib\github_app_cli.ps1')
. (Join-Path $PSScriptRoot '..\lib\gate_timing.ps1')

function Exit-With([int]$Code, [string]$First, [string[]]$More = @()) {
    Write-Host $First
    foreach ($m in $More) { Write-Host $m }
    exit $Code
}

$test = @(@(if ($MainRoot) { 'MainRoot' }; if ($Rest) { 'Rest' }; if ($TokenScript) { 'TokenScript' }; if ("$SessionId" -cne "$env:CLAUDE_CODE_HOST_SESSION_ID") { 'SessionId' }))
if ($test.Count) {
    $why = Get-TestOnlySwitchReason -Switch ($test -join '/-') -MainRoot $MainRoot -ScriptRoot $PSScriptRoot -Instead 'Kennung, Haupt-Ordner und Zugang kommen aus der Umgebung.'
    if ($why) { Exit-With 2 $why }
}
if ($Pr -notmatch '^\d+$') { Exit-With 2 "Fehler: -Pr <nummer> fehlt oder ist keine Nummer ('$Pr')." }
if ($Head -cnotmatch '^[0-9a-f]{40}$') { Exit-With 2 "Fehler: -Head muss der volle Kopf der Anfrage sein (40 Zeichen, klein), nicht '$Head'." }

try {
    $main = if ($MainRoot) { (Resolve-Path -LiteralPath $MainRoot).Path } else { Split-Path -Parent "$(git -C $PSScriptRoot rev-parse --path-format=absolute --git-common-dir)".Trim() }
    $null = Get-SprintLeadFor $main $SessionId
} catch { Exit-With 2 "Fehler: $($_.Exception.Message)" }

$gate = @()
try { $gate = @((Get-Content -LiteralPath (Join-Path $PSScriptRoot '..\..\config\process.json') -Raw | ConvertFrom-Json).github_gate | Where-Object { $_ }) }
catch { Exit-With 2 "Fehler: config/process.json nicht lesbar ($($_.Exception.Message))." }
if (-not $gate.Count) { Exit-With 2 'Fehler: github_gate in config/process.json ist leer; ohne Liste der Pflicht-Checks wird nichts angefordert.' }

$token = ''
try {
    $slug = Get-GitHubRepoSlug $PSScriptRoot
    $token = Get-CliGitHubAppToken $slug '' $TokenScript
} catch { Exit-With 2 "Fehler: kein Zugang über die App: $(Hide-GitHubAppToken $_.Exception.Message $token)" }
if (-not $Rest) { $Rest = $script:GitHubAppCliRest }
$ownerLogin = $slug.Split('/')[0]
$h12 = $Head.Substring(0, 12)
$tag = "Anfrage #$Pr"

# GET; wirft mit Pfad und Status, nie mit der GitHub-Meldung (sie kann Kopfzeilen tragen).
function Get-Api([string]$Path) {
    try { return (& $Rest 'GET' "https://api.github.com/repos/$slug/$Path" $token $null) }
    catch {
        $code = Get-CliHttpStatus $_
        throw "GitHub liefert $($Path -replace '\?.*$', '') nicht$(if ($code) { " (HTTP $code)" } else { ' (keine Antwort)' })"
    }
}
function Get-ApiPages([string]$Path, [string]$Field) {
    $all = [System.Collections.Generic.List[object]]::new()
    for ($page = 1; $page -le 10; $page++) {
        $resp = Get-Api "${Path}?per_page=100&page=$page"
        $items = if ($Field) { @($resp.$Field | ForEach-Object { $_ }) } else { @($resp | ForEach-Object { $_ }) }
        foreach ($i in $items) { $all.Add($i) }
        if ($items.Count -lt 100 -or ($Field -and $all.Count -ge [int]"$($resp.total_count)")) { break }
    }
    return , $all.ToArray()
}

# Warum der Stand nicht bereit ist (Text für die Zugabe, Full für die Absage mit Anfragenamen, beide ohne Schlusspunkt; dazu eine Zeile je Pflicht-Check), oder $null. Wirft, wenn GitHub etwas nicht liefert.
function Get-NotReady {
    $cmp = Get-Api "compare/main...${Head}?per_page=1"
    if ("$($cmp.behind_by)" -notmatch '^\d+$') { throw 'GitHub nennt den Abstand zu main nicht (compare ohne behind_by)' }
    if ([int]"$($cmp.behind_by)" -gt 0) { return @{ Text = "erst main einmischen (der Kopf liegt $($cmp.behind_by) Commit(s) hinter main)"; Full = "erst main einmischen ($tag liegt $($cmp.behind_by) Commit(s) hinter main)"; Lines = @() } }
    $runs = @((Get-ApiPages "commits/$Head/check-runs" 'check_runs'))
    $lines = @(); $green = 0
    foreach ($name in $gate) {
        $run = @($runs | Where-Object { "$($_.name)" -ceq $name } | Sort-Object { [long]$_.id } | Select-Object -Last 1)
        $state = if (-not $run.Count) { 'noch nicht gemeldet' }
                 elseif ("$($run[0].status)" -cne 'completed') { 'läuft' }
                 elseif ("$($run[0].conclusion)" -cin @('success', 'skipped', 'neutral')) { '' }
                 else { "rot ($($run[0].conclusion))" }
        if ($state) { $lines += "  - ${name}: $state" } else { $green++ }
    }
    if ($lines.Count) { return @{ Text = "nicht alle Pflicht-Checks grün ($green von $($gate.Count))"; Full = "Bei $tag sind nicht alle Pflicht-Checks grün ($green von $($gate.Count))"; Lines = $lines } }
    return $null
}

try {
    $pull = Get-Api "pulls/$Pr"
    if ("$($pull.state)" -cne 'open') { Exit-With 1 "Nicht angefordert: $tag ist nicht offen (state $($pull.state))." }
    if ($pull.draft -ne $false) { Exit-With 1 "Nicht angefordert: $tag ist ein Entwurf (draft)." }
    if ("$($pull.base.ref)" -cne 'main') { Exit-With 1 "Nicht angefordert: $tag zielt auf '$($pull.base.ref)', nicht auf main." }
    $now = "$($pull.head.sha)"
    if ($now -cne $Head) { Exit-With 1 "Nicht angefordert: Der Kopf von $tag ist jetzt $(if ($now.Length -ge 12) { $now.Substring(0, 12) } else { "'$now'" }), nicht $h12." }

    # 2. Freigabe: Der letzte Eintrag des Repo-Besitzers mit APPROVED, CHANGES_REQUESTED oder DISMISSED entscheidet; ein verworfenes APPROVED steht als DISMISSED da.
    $decisive = @((Get-ApiPages "pulls/$Pr/reviews" '') | Where-Object { "$($_.user.login)" -ieq $ownerLogin -and "$($_.state)" -cin @('APPROVED', 'CHANGES_REQUESTED', 'DISMISSED') })
    $last = if ($decisive.Count) { $decisive[-1] } else { $null }
    if ($last -and "$($last.state)" -ceq 'APPROVED' -and "$($last.commit_id)" -ceq $Head) {
        Exit-With 0 "Nichts zu tun: Dein Ja zu $tag liegt für den aktuellen Stand schon vor."
    }
    # Ein Änderungswunsch an genau diesem Kopf ist keine offene Bitte um ein Ja: Ohne neuen Stand gäbe eine Anforderung nur eine leere Meldung.
    if ($last -and "$($last.state)" -ceq 'CHANGES_REQUESTED' -and "$($last.commit_id)" -ceq $Head) {
        Exit-With 1 "Noch nicht angefordert: Du hast zu $tag für diesen Stand Änderungen verlangt; ohne neuen Stand änderte eine Anforderung daran nichts."
    }

    # 3. Schon angefordert und offen.
    if (@(@($pull.requested_reviewers | ForEach-Object { $_ }) | Where-Object { "$($_.login)" -ieq $ownerLogin }).Count) {
        $since = ''
        try {
            $ev = @((Get-ApiPages "issues/$Pr/events" '') | Where-Object { "$($_.event)" -ceq 'review_requested' -and "$($_.requested_reviewer.login)" -ieq $ownerLogin })
            if ($ev.Count) { $since = (ConvertTo-GateUtc $ev[-1].created_at).ToLocalTime().ToString('dd.MM. HH:mm', [cultureinfo]::InvariantCulture) }
        } catch { $since = '' }
        $when = if ($since) { ", seit $since" } else { ' (Zeitpunkt nicht lesbar)' }
        # Nach der Anforderung kann Nachschub gekommen sein: Der Stand kommt als Zugabe dazu und ändert Exit und Schreiben nicht; Lesefehler = ohne Zugabe.
        $note = ''; $noteLines = @()
        try { $nr = Get-NotReady; if ($nr) { $note = " Der Stand ist gerade nicht bereit: $($nr.Text)."; $noteLines = $nr.Lines } } catch { $note = '' }
        Exit-With 0 "Nichts zu tun: Dein Ja zu $tag ist schon angefordert$when; GitHub benachrichtigt dich dafür nicht noch einmal.$note" $noteLines
    }

    # 4. und 5. Zweig aktuell (der Regelsatz von main verlangt es; sonst verwirft der Einmisch-Push das Ja gleich wieder) und alle Pflicht-Checks am Kopf grün.
    $nr = Get-NotReady
    if ($nr) { Exit-With 1 "Noch nicht angefordert: $($nr.Full)." $nr.Lines }

    # Vor dem Schreiben noch einmal lesen: Ein Nachschub hat den Kopf verschoben, oder ein gleichzeitiger Aufruf hat schon angefordert.
    $again = Get-Api "pulls/$Pr"
    if ("$($again.head.sha)" -cne $Head) { Exit-With 1 "Nicht angefordert: Der Kopf von $tag hat sich während der Prüfung bewegt (jetzt $("$($again.head.sha)".Substring(0, [Math]::Min(12, "$($again.head.sha)".Length))))." }
    if (@(@($again.requested_reviewers | ForEach-Object { $_ }) | Where-Object { "$($_.login)" -ieq $ownerLogin }).Count) {
        Exit-With 0 "Nichts zu tun: Dein Ja zu $tag ist inzwischen schon angefordert; GitHub benachrichtigt dich dafür nicht noch einmal."
    }
} catch { Exit-With 2 "Fehler: $(Hide-GitHubAppToken $_.Exception.Message $token); nichts angefordert." }

# 7. Die eine Anforderung. Bei offenem Ausgang (Fehler, keine Antwort) nicht wiederholen: Eine zweite Anforderung wäre eine zweite Meldung.
try { $res = & $Rest 'POST' "https://api.github.com/repos/$slug/pulls/$Pr/requested_reviewers" $token (@{ reviewers = @($ownerLogin) } | ConvertTo-Json -Compress) }
catch {
    $code = Get-CliHttpStatus $_
    if ($code -and $code -lt 500) { Exit-With 2 "Fehler: GitHub lehnt die Anforderung für $tag ab (HTTP $code); nichts weiter versucht." }
    Exit-With 2 "Fehler: Ob die Freigabe für $tag angefordert wurde, ist offen ($(if ($code) { "HTTP $code" } else { 'keine Antwort von GitHub' })); die Anfrage bei GitHub zeigt es (eine zweite Anforderung gäbe eine zweite Meldung)."
}
if (-not @(@($res.requested_reviewers | ForEach-Object { $_ }) | Where-Object { "$($_.login)" -ieq $ownerLogin }).Count) {
    Exit-With 2 "Fehler: GitHub nennt den Repo-Besitzer in der Antwort nicht als angeforderten Prüfer von $tag; nichts weiter versucht."
}
Exit-With 0 "$tag ist fertig geprüft und alles ist grün; es fehlt nur noch dein Ja bei GitHub. GitHub benachrichtigt dich jetzt einmal: https://github.com/$slug/pull/$Pr"
