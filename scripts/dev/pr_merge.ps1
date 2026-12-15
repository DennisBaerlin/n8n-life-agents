#Requires -Version 7.6
# pr_merge.ps1 -- spielt eine Anfrage nach main ueber Claudes App-Kennung ein (nur die angemeldete Sprint-Leitung) und zieht den
# Haupt-Ordner selbst nach, damit alle Sessions ab ihrem naechsten Befehl die neuen Sperren laden.
#   0. Rolle an der Kennung der laufenden Session (CLAUDE_CODE_HOST_SESSION_ID, Get-SprintLeadFor), kein Parameter dafuer. Grenze: Wer
#      die Umgebungsvariable im Befehl selbst setzt, umgeht das; Schutz vor Vergessen, nicht vor Absicht (Owner-Charta 12).
#   1. GET pulls/<n>: base main, state open, draft false und head.sha = -Head werden einzeln geprueft, nichts davon wird aus clean
#      geschlossen: pulls/22 (geschlossen, Entwurf, nicht eingespielt) meldete anonym mergeable_state clean. mergeable null bzw.
#      mergeable_state unknown (GitHub rechnet im Hintergrund): bis zu 3 weitere Abrufe im Abstand von 2 s.
#   2. mergeable_state: nur clean und mergeable true spielen ein; unstable nennt die Pruefungen am Kopf, die nicht success sind,
#      und zaehlt sie (rot/abgebrochen/laufend gegen nur uebersprungen/neutral; Abrufe nur fuer die Ausgabe), jeder andere Zustand
#      einen eigenen Satz.
#   3. Freigabe selbst gelesen (pulls/<n>/reviews, chronologisch): Der letzte Eintrag des Repo-Besitzers mit APPROVED,
#      CHANGES_REQUESTED oder DISMISSED ist APPROVED und gilt genau -Head; COMMENTED zaehlt nicht. clean schliesst sie heute ein
#      (Ruleset von main), die Einstellung kann sich aendern.
#   4. PUT pulls/<n>/merge {sha: -Head, merge_method: merge}, fest. Bewusst der synchrone Weg statt merge-async: Nur er nennt den neuen
#      Kopf von main, das Vorspulen folgt gleich. 409 (Kopf bewegt) und 405 (nicht einspielbar) = nicht eingespielt; 5xx und keine
#      Antwort = Ausgang offen (Exit 2), nicht wiederholen.
#   5. Haupt-Ordner: nur auf Zweig main ohne geaenderte versionierte Datei: git fetch origin main ohne App-Kennung (origin ist das
#      oeffentliche Repo ueber https, der Schluessel bleibt beim Einspielen), dann git merge --ff-only, wenn origin/main den neuen Kopf
#      enthaelt. Sonst sagt der erste Satz, dass eingespielt, aber nicht vorgespult wurde, samt Grund; nichts wird zurueckgesetzt
#      oder weggeraeumt.
#   6. Tagebuch: Einspielen "main <neuer kopf 12>" (scripts/lib/journal.ps1).
# -Check: nur Schritte 0 bis 3, lesend (fuer den Lauf gegen GitHub mit der App); Exit 0 = wuerde einspielen, 1 = nicht.
# Usage: .\scripts\dev\pr_merge.ps1 -Pr 24 -Head <sha40>
#        .\scripts\dev\pr_merge.ps1 -Pr 24 -Head <sha40> -Check
#        -MainRoot, -SessionId, -Rest { param($Method, $Uri, $Token, $Body) }, -TokenScript nur fuer den Test (scripts/dev/pr_merge_test.ps1),
#        und nur mit -MainRoot in einem Wegwerf-Repo im Temp-Ordner, sonst Exit 2.
# Exit-Code 0 = eingespielt und vorgespult; 3 = eingespielt, Haupt-Ordner nicht vorgespult; 1 = nicht eingespielt (Zustand bei GitHub,
#           Freigabe, Kopf, 409/405); 2 = Fehler (Rolle, Aufruf, App, Antwort unlesbar, Ausgang des Einspielens offen).
param([string]$Pr, [string]$Head, [switch]$Check, [string]$MainRoot, [string]$SessionId = $env:CLAUDE_CODE_HOST_SESSION_ID,
    [scriptblock]$Rest, [string]$TokenScript)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_start.ps1')
. (Join-Path $PSScriptRoot '..\lib\session_role.ps1')
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
. (Join-Path $PSScriptRoot '..\lib\github_app_cli.ps1')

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

$token = ''
try {
    $slug = Get-GitHubRepoSlug $PSScriptRoot
    $token = Get-CliGitHubAppToken $slug '' $TokenScript
} catch { Exit-With 2 "Fehler: kein Zugang ueber die App: $(Hide-GitHubAppToken $_.Exception.Message $token)" }
if (-not $Rest) { $Rest = $script:GitHubAppCliRest }
$ownerLogin = $slug.Split('/')[0]

# GET mit Liste als Liste (Invoke-RestMethod gibt eine JSON-Liste als ein Objekt aus; die Pipe zaehlt auf).
function Get-Api([string]$Path) {
    try { return (& $Rest 'GET' "https://api.github.com/repos/$slug/$Path" $token $null) }
    catch {
        $code = Get-CliHttpStatus $_
        Exit-With 2 "Fehler: GitHub liefert $Path nicht$(if ($code) { " (HTTP $code)" } else { ' (keine Antwort)' }); nichts eingespielt."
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

$h12 = $Head.Substring(0, 12)
$tag = "Anfrage #$Pr ($h12)"
$pull = Get-Api "pulls/$Pr"
for ($try = 0; ; $try++) {
    if ("$($pull.base.ref)" -cne 'main') { Exit-With 1 "Nicht eingespielt: $tag zielt auf '$($pull.base.ref)', nicht auf main." }
    if ("$($pull.state)" -cne 'open') { Exit-With 1 "Nicht eingespielt: $tag ist nicht offen (state $($pull.state))." }
    if ($pull.draft -ne $false) { Exit-With 1 "Nicht eingespielt: $tag ist ein Entwurf (draft)." }
    $now = "$($pull.head.sha)"
    if ($now -cne $Head) { Exit-With 1 "Nicht eingespielt: Der Kopf von Anfrage #$Pr ist jetzt $(if ($now.Length -ge 12) { $now.Substring(0, 12) } else { "'$now'" }), nicht $h12; erst den neuen Stand pruefen." }
    $state = "$($pull.mergeable_state)"
    if (($null -ne $pull.mergeable -and $state -cne 'unknown') -or $try -ge 3) { break }
    Start-Sleep -Seconds 2
    $pull = Get-Api "pulls/$Pr"
}

switch -CaseSensitive ($state) {
    'clean' { }
    'unstable' {
        # Gezaehlt vom Skript, nicht geschaetzt: N = rot, abgebrochen oder laufend (alles ausser success, skipped, neutral), M = nur
        # uebersprungen oder neutral. Ob GitHub unstable auch bei N = 0 meldet, ist nicht belegt; eine Ausnahme dafuer gibt es nicht.
        $bad = 0; $soft = 0; $lines = @()
        foreach ($c in @((Get-ApiPages "commits/$Head/check-runs" 'check_runs') | Where-Object { "$($_.conclusion)" -cne 'success' })) {
            $res = if ("$($c.status)" -ceq 'completed') { "$($c.conclusion)" } else { "$($c.status)" }
            if ($res -cin @('skipped', 'neutral')) { $soft++ } else { $bad++ }
            $lines += "  - $($c.name): $res"
        }
        $st = Get-Api "commits/$Head/status"
        foreach ($s in @(@($st.statuses | ForEach-Object { $_ }) | Where-Object { $_ -and "$($_.state)" -cne 'success' })) {
            $bad++; $lines += "  - $($s.context): $($s.state) (Status)"
        }
        if (-not $lines.Count) { $lines = @('  (keine Pruefung am Kopf ist anders als success; den Grund nennt GitHub nicht)') }
        Exit-With 1 "Nicht eingespielt: GitHub meldet $tag nicht als sauber (unstable). Pruefungen am Kopf, die nicht success sind:" (@("  davon rot, abgebrochen oder laufend: $bad; nur uebersprungen oder neutral: $soft") + $lines)
    }
    'blocked' { Exit-With 1 "Nicht eingespielt: GitHub sperrt $tag (mergeable_state blocked): Freigabe oder Pflicht-Pruefung fehlt." }
    'behind' { Exit-With 1 "Nicht eingespielt: Der Zweig von $tag liegt hinter main (mergeable_state behind); erst main hineinholen." }
    'dirty' { Exit-With 1 "Nicht eingespielt: $tag hat einen Konflikt mit main (mergeable_state dirty)." }
    'unknown' { Exit-With 1 "Nicht eingespielt: GitHub hat nach 4 Abrufen noch nicht bestimmt, ob $tag einspielbar ist (mergeable_state unknown); spaeter erneut." }
    default { Exit-With 1 "Nicht eingespielt: $tag hat mergeable_state '$state' (unbekannt oder ohne Freigabe zum Einspielen); dieser Weg spielt nur bei clean ein." }
}
if ($pull.mergeable -ne $true) { Exit-With 1 "Nicht eingespielt: GitHub meldet fuer $tag mergeable '$($pull.mergeable)' statt true (nach $($try + 1) Abrufen); spaeter erneut." }

# Reihenfolge der Antwort ist chronologisch; ein zurueckgezogenes APPROVED steht dort als DISMISSED.
$decisive = @((Get-ApiPages "pulls/$Pr/reviews" '') | Where-Object { "$($_.user.login)" -ieq $ownerLogin -and "$($_.state)" -cin @('APPROVED', 'CHANGES_REQUESTED', 'DISMISSED') })
$last = if ($decisive.Count) { $decisive[-1] } else { $null }
if (-not $last) { Exit-With 1 "Nicht eingespielt: $tag hat keine Freigabe des Repo-Besitzers." }
if ("$($last.state)" -cne 'APPROVED') { Exit-With 1 "Nicht eingespielt: Die letzte Entscheidung des Repo-Besitzers zu $tag ist $($last.state), keine Freigabe." }
if ("$($last.commit_id)" -cne $Head) { Exit-With 1 "Nicht eingespielt: Die Freigabe zu Anfrage #$Pr gilt einem anderen Kopf ($("$($last.commit_id)".Substring(0, [Math]::Min(12, "$($last.commit_id)".Length)))), nicht $h12." }

if ($Check) { Exit-With 0 "Pruefung ohne Einspielen: wuerde einspielen ($tag nach main, Zustand clean, Freigabe des Repo-Besitzers am Kopf)." }

try { $res = & $Rest 'PUT' "https://api.github.com/repos/$slug/pulls/$Pr/merge" $token (@{ sha = $Head; merge_method = 'merge' } | ConvertTo-Json -Compress) }
catch {
    $code = Get-CliHttpStatus $_
    if ($code -eq 409) { Exit-With 1 "Nicht eingespielt: Der Kopf von Anfrage #$Pr hat sich bewegt (HTTP 409); erst den neuen Stand pruefen." }
    if ($code -eq 405) { Exit-With 1 "Nicht eingespielt: GitHub meldet $tag als nicht einspielbar (HTTP 405)." }
    # 5xx: Der Fehler kann nach dem Einspielen entstanden sein; offen wie ohne Antwort.
    if ($code -and $code -lt 500) { Exit-With 1 "Nicht eingespielt: GitHub lehnt das Einspielen von $tag ab (HTTP $code)." }
    Exit-With 2 "Fehler: Ob $tag eingespielt wurde, ist offen ($(if ($code) { "HTTP $code" } else { 'keine Antwort von GitHub' })); erst Anfrage #$Pr bei GitHub ansehen, nicht wiederholen."
}
if ($res.merged -ne $true) { Exit-With 1 "Nicht eingespielt: GitHub meldet $tag nicht als eingespielt ($(Hide-GitHubAppToken "$($res.message)" $token))." }
$new = "$($res.sha)"

# Vorspulen: Grund leer = vorgespult.
$why = ''
if ($new -cnotmatch '^[0-9a-f]{40}$') { $why = 'GitHub nannte den neuen Kopf von main nicht' }
if (-not $why) {
    $br = "$(& git -C $main symbolic-ref --quiet --short HEAD 2>$null)".Trim()
    if ($br -cne 'main') { $why = "Haupt-Ordner steht auf Zweig '$(if ($br) { $br } else { 'ohne Zweig' })', nicht main" }
}
if (-not $why) {
    $dirty = @(& git -C $main status --porcelain --untracked-files=no 2>$null | ForEach-Object { "$_".Substring(3) })
    if ($LASTEXITCODE -ne 0) { $why = 'git status im Haupt-Ordner scheitert' }
    elseif ($dirty.Count) { $why = "versionierte Dateien sind geaendert: $(($dirty | Select-Object -First 5) -join ', ')$(if ($dirty.Count -gt 5) { " und $($dirty.Count - 5) weitere" })" }
}
if (-not $why) {
    $o = @(& git -C $main fetch origin main 2>&1)
    if ($LASTEXITCODE -ne 0) { $why = "git fetch origin main scheitert ($("$($o | Select-Object -Last 1)".Trim()))" }
}
if (-not $why) {
    $null = & git -C $main merge-base --is-ancestor $new 'refs/remotes/origin/main' 2>$null
    if ($LASTEXITCODE -ne 0) { $why = "GitHub liefert den neuen Kopf $($new.Substring(0, 12)) noch nicht aus" }
}
$hookNote = ''
if (-not $why) {
    $o = @(& git -C $main merge --ff-only 'refs/remotes/origin/main' 2>&1)
    $mc = $LASTEXITCODE
    $at = "$(& git -C $main rev-parse HEAD 2>$null)".Trim()
    $null = & git -C $main merge-base --is-ancestor $new $at 2>$null
    if ($LASTEXITCODE -ne 0) { $why = "git merge --ff-only scheitert ($("$($o | Select-Object -Last 1)".Trim()))" }
    elseif ($mc -ne 0) { $hookNote = "Vorgespult, aber git meldete Exit $mc ($("$($o | Select-Object -Last 1)".Trim()))." }
}
$ff = -not $why
$n12 = if ($new.Length -ge 12) { $new.Substring(0, 12) } else { $new }

$jNote = ''
try { $null = Add-JournalLine $main 'Einspielen' "main $(if ($n12) { $n12 } else { 'unbekannt' })" "Anfrage #$Pr ($h12), Haupt-Ordner vorgespult: $(if ($ff) { 'ja' } else { 'nein' })" }
catch { $jNote = "Tagebuch-Zeile nicht geschrieben: $($_.Exception.Message)" }

$load = 'Laufende Sessions laden die neuen Sperren ab ihrem naechsten Befehl (jeder Haken startet pwsh neu); settings.json laedt Claude Code laut Doku ohne Neustart.'
$more = @(@($hookNote, $jNote) | Where-Object { $_ })
if ($ff) { Exit-With 0 "Eingespielt: $tag ist in main, neuer Kopf $n12; Haupt-Ordner vorgespult: ja." (@($more) + $load) }
Exit-With 3 "eingespielt, Haupt-Ordner NICHT vorgespult: $why." (@("Eingespielt: $tag ist in main, neuer Kopf $n12; Haupt-Ordner vorgespult: nein. Nachziehen: git -C $main fetch origin main; git -C $main merge --ff-only origin/main") + $more)
