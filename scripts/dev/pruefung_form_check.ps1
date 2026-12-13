#Requires -Version 7.6
# pruefung_form_check.ps1 -- prueft die Form der sechs Pruefungen (Reinschrift §5: was sie liest, feste Pruefliste, Ergebnis in fester
# Form, Beleg der Technik) oder eine Ergebnis-Datei vor dem Beleg.
#
# Ohne -Ergebnis: Jeder Eintrag in config/process.json skills mit group pruefung hat einen Skill (.claude/skills/<name>/, sonst der erste
# Eintrag aus today, der ein Skill-Ordner ist: privacy-review und arch-challenge behalten ihren Namen, bis ihre Aufrufer umziehen) mit je
# genau einem nicht leeren Abschnitt ## Liest, ## Prüfliste, ## Ergebnis, ## Beleg. Pruefliste mit nummeriertem Punkt; Ergebnis nennt
# Stand:, Funde:, Abgelehnt:, Meldungen:; Beleg nennt pruefung_form_check.ps1 -Ergebnis und sprint_beleg.ps1 -Pruefung <name> (name
# aus way.evidence oder $SprintFormOnlyChecks, je Name ein Skill) oder ein vorhandenes scripts/*_stamp.ps1. Ausfuehrer in beide
# Richtungen: Liest hat eine Zeile "Ausführer:" mit Agenten in Backticks oder /code-review; jeder dort genannte Agent nennt den Pfad
# eines Pruef-Skills, der ihn als Ausfuehrer fuehrt, und hat keine eigene Pruefliste (keine nummerierte Zeile).
#
# Mit -Ergebnis <datei>: Kopf wie sprint_beleg.ps1 ihn liest (Read-SprintCheckReport), darunter die Zeile "Meldungen:" und je
# Meldung eine Zeile "- ...". Endung einer Meldung: keine = offen, "-> begründet: <Grund>" = abgelehnt, "-> behoben" = erledigt
# (nur im Folge-Lauf), "-> Wahl: <Empfehlung>" = offen, nur mit -Pruefung sicht. Funde = Meldungen ohne behoben, Abgelehnt =
# begruendet, Erledigt = behoben; der Kopf muss genau das sagen (die Session zaehlt nicht, Charta 5). Ein Pfeil mitten im Text bleibt
# Text: Als Endung gilt nur, was nach dem letzten Pfeil mit einem Zustandswort beginnt.
#
# Usage: .\scripts\dev\pruefung_form_check.ps1 [-Root <baum>]
#        .\scripts\dev\pruefung_form_check.ps1 -Ergebnis <datei> [-Pruefung <name>]
#        -Root nur fuer den Test (scripts/dev/pruefung_form_check_test.ps1).
# Nur lesen, kein git, kein Netz, kein Docker.
# Exit-Code 0 = in Ordnung; sonst Zahl der Funde (hoechstens 125); 126 = Fehlbedienung.
param([string]$Root, [string]$Ergebnis, [string]$Pruefung)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\sprint_evidence.ps1')
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Parts = @('Liest', 'Prüfliste', 'Ergebnis', 'Beleg')
# Ausfuehrer ohne Repo-Zugriff: liest den Skill nicht, die Session gibt Pruefliste und Ergebnis-Form im Auftrag mit.
$NoRepoAgents = @{ 'web-research' = 'nur WebSearch und WebFetch, damit Suchanfragen nichts aus dem Repo tragen' }
$Arrow = '(?:->|→)'

function Exit-Count([int]$N) { exit ([Math]::Min($N, 125)) }

# Zeilen ausserhalb von Code-Bloecken (``` ... ```), damit Beispiele nicht als Abschnitt oder Punkt zaehlen.
function Get-ProseLines([string]$Text) {
    $in = $false
    return @(foreach ($l in ($Text -split '\r?\n')) {
            if ($l -match '^\s*```') { $in = -not $in; continue }
            if (-not $in) { $l }
        })
}

# Abschnitte ## <Name> -> Liste der Inhalte (Text samt Code-Bloecken bis zur naechsten ## Ueberschrift ausserhalb eines Code-Blocks).
function Get-Sections([string]$Text) {
    $res = @{}; $cur = $null; $in = $false
    foreach ($l in ($Text -split '\r?\n')) {
        if ($l -match '^\s*```') { $in = -not $in }
        if (-not $in -and $l -match '^## (.+?)\s*$') {
            $cur = $Matches[1]
            if (-not $res.ContainsKey($cur)) { $res[$cur] = [System.Collections.Generic.List[string]]::new() }
            $res[$cur].Add("`0"); continue
        }
        if ($cur) { $res[$cur].Add($l) }
    }
    $out = @{}
    foreach ($k in $res.Keys) { $out[$k] = @((($res[$k] -join "`n") -split "`0") | Select-Object -Skip 1) }
    return $out
}

function Test-ResultFile([string]$File, [string]$Check) {
    if (-not [System.IO.File]::Exists($File)) { [Console]::Error.WriteLine("Ergebnis-Datei fehlt: $File"); exit 126 }
    $fails = [System.Collections.Generic.List[string]]::new()
    try { $head = Read-SprintCheckReport $File } catch { Write-Output "$($_.Exception.Message)"; Exit-Count 1 }
    $lines = @(([System.IO.File]::ReadAllText($File, $Utf8)) -split '\r?\n')
    $at = @(for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^Meldungen:\s*$') { $i } })
    if ($at.Count -ne 1) { Write-Output "Zeile 'Meldungen:' fehlt oder steht doppelt ($($at.Count)): darunter steht je Meldung eine Zeile '- ...'."; Exit-Count 1 }
    $open = 0; $rejected = 0; $done = 0
    for ($i = $at[0] + 1; $i -lt $lines.Count -and $lines[$i] -match '^- '; $i++) {
        $m = [regex]::Match($lines[$i], "$Arrow(?!.*$Arrow)\s*(.*)$")
        $tail = if ($m.Success) { $m.Groups[1].Value.Trim() } else { '' }
        if (-not $m.Success -or $tail -notmatch '^(?i)(behoben|begr(ü|ue)ndet|wahl|erledigt|abgelehnt|offen)\b') { $open++; continue }
        if ($tail -cmatch '^behoben$') { $done++ }
        elseif ($tail -cmatch '^begr(ü|ue)ndet:\s*\S') { $rejected++ }
        elseif ($tail -cmatch '^Wahl:\s*\S' -and $Check -ceq 'sicht') { $open++ }
        else { $fails.Add("Zeile $($i + 1): Endung '$tail' gibt es nicht; erlaubt sind keine (offen), '-> begründet: <Grund>', '-> behoben' (Folge-Lauf) und bei Sicht '-> Wahl: <Empfehlung>'.") }
    }
    $funde = $open + $rejected
    if ($head.Funde -ne $funde -or $head.Abgelehnt -ne $rejected -or $head.Erledigt -ne $done) {
        $fails.Add("Kopf passt nicht zu den Zeilen: richtig ist Funde: $funde, Abgelehnt: $rejected, Erledigt: $done (Kopf: $($head.Funde), $($head.Abgelehnt), $($head.Erledigt)).")
    }
    foreach ($f in $fails) { Write-Output $f }
    if (-not $fails.Count) { Write-Output "Ergebnis passt: Funde $funde, Abgelehnt $rejected, Erledigt $done." }
    Exit-Count $fails.Count
}

if ($Ergebnis) { Test-ResultFile $Ergebnis $Pruefung }

try {
    if (-not $Root) { $Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path }
    $def = Get-ProcessDef (Join-Path $Root 'config\process.json')
    $known = @(@((Get-SprintWayDef $def).evidence | ForEach-Object { "$($_.check)" }) + $SprintFormOnlyChecks)
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 126
}
$fails = [System.Collections.Generic.List[string]]::new()
$agentDir = Join-Path $Root '.claude\agents'
$checks = @($def.skills | Where-Object { "$($_.group)" -ceq 'pruefung' })
if (-not $checks.Count) { $fails.Add('config/process.json: keine Prüfung (skills mit group pruefung).') }

$found = @()   # je Pruefung: Name, Skill, Agenten
$belegBy = @{}
foreach ($c in $checks) {
    $id = "$($c.name)" -replace '^pruefung-', ''
    $skill = @(@("$($c.name)") + @($c.today | ForEach-Object { "$_" }) | Where-Object { [System.IO.File]::Exists((Join-Path $Root ".claude\skills\$_\SKILL.md")) })[0]
    if (-not $skill) { $fails.Add("${id}: kein Skill (weder .claude/skills/$($c.name)/ noch einer aus today)."); continue }
    $tag = "$id ($skill)"
    $text = [System.IO.File]::ReadAllText((Join-Path $Root ".claude\skills\$skill\SKILL.md"), $Utf8)
    $sec = Get-Sections $text
    foreach ($p in $Parts) {
        $n = if ($sec.ContainsKey($p)) { $sec[$p].Count } else { 0 }
        if ($n -eq 0) { $fails.Add("${tag}: Abschnitt '## $p' fehlt.") }
        elseif ($n -gt 1) { $fails.Add("${tag}: Abschnitt '## $p' steht $n-mal.") }
        elseif (-not $sec[$p][0].Trim()) { $fails.Add("${tag}: Abschnitt '## $p' ist leer.") }
    }
    $part = { param($P) if ($sec.ContainsKey($P) -and $sec[$P].Count -eq 1) { $sec[$P][0] } else { '' } }

    $list = & $part 'Prüfliste'
    if ($list.Trim() -and -not @(Get-ProseLines $list | Where-Object { $_ -match '^\s*\d+\.\s+\S' }).Count) { $fails.Add("${tag}: Prüfliste ohne nummerierten Punkt.") }

    $res = & $part 'Ergebnis'
    if ($res.Trim()) { foreach ($k in 'Stand:', 'Funde:', 'Abgelehnt:', 'Meldungen:') { if (-not $res.Contains($k)) { $fails.Add("${tag}: Ergebnis nennt '$k' nicht.") } } }

    $beleg = & $part 'Beleg'
    if ($beleg.Trim()) {
        if ($beleg -notmatch 'scripts[\\/]dev[\\/]pruefung_form_check\.ps1 -Ergebnis') { $fails.Add("${tag}: Beleg nennt nicht scripts/dev/pruefung_form_check.ps1 -Ergebnis (Kopf gegen Zeilen vor dem Beleg).") }
        $names = @([regex]::Matches($beleg, '-Pruefung\s+([a-z]+)') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
        $stamps = @([regex]::Matches($beleg, 'scripts[\\/]([a-z_]+_stamp\.ps1)') | Where-Object { [System.IO.File]::Exists((Join-Path $Root "scripts\$($_.Groups[1].Value)")) })
        foreach ($n in $names) {
            if ($known -cnotcontains $n) { $fails.Add("${tag}: Beleg-Prüfung '$n' kennt die Technik nicht (bekannt: $($known -join ', ')).") }
            elseif ($belegBy.ContainsKey($n)) { $fails.Add("${tag}: Beleg -Pruefung $n nennen auch $($belegBy[$n]).") }
            else { $belegBy[$n] = $tag }
        }
        if (-not ($beleg -match 'scripts[\\/]dev[\\/]sprint_beleg\.ps1' -and $names.Count) -and -not $stamps.Count) {
            $fails.Add("${tag}: Beleg nennt weder scripts/dev/sprint_beleg.ps1 mit -Pruefung <name> noch ein vorhandenes scripts/*_stamp.ps1.")
        }
    }

    $exec = @(Get-ProseLines (& $part 'Liest') | Where-Object { $_ -match '^[-*\s]*Ausführer:' })
    $agents = @()
    if (-not $exec.Count) { $fails.Add("${tag}: keine Zeile 'Ausführer:' im Abschnitt Liest.") }
    else {
        $line = $exec -join ' '
        foreach ($m in [regex]::Matches($line, '`/?([a-z0-9-]+)`')) {
            $a = $m.Groups[1].Value
            if ($m.Value -ceq '`/code-review`') { continue }
            if ([System.IO.File]::Exists((Join-Path $agentDir "$a.md"))) { $agents += $a } else { $fails.Add("${tag}: Ausführer '$a' ist kein Agent unter .claude/agents/.") }
        }
        if (-not $agents.Count -and $line -notmatch '`/code-review`') { $fails.Add("${tag}: Zeile 'Ausführer:' nennt keinen Agenten und kein /code-review.") }
    }
    $found += [pscustomobject]@{ Tag = $tag; Skill = $skill; Agents = $agents }
}

# Gegenrichtung: Agent -> Skill.
foreach ($a in @($found | ForEach-Object { $_.Agents } | Select-Object -Unique)) {
    if ($NoRepoAgents.ContainsKey($a)) { continue }
    $text = [System.IO.File]::ReadAllText((Join-Path $agentDir "$a.md"), $Utf8)
    $body = [regex]::Replace($text, '\A---\r?\n(?s).*?\r?\n---', '')
    $paths = @([regex]::Matches($body, '\.claude/skills/([a-z0-9-]+)/SKILL\.md') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
    foreach ($p in $paths) { if (-not [System.IO.File]::Exists((Join-Path $Root ".claude\skills\$p\SKILL.md"))) { $fails.Add("Agent ${a} zeigt auf .claude/skills/$p/SKILL.md, den es nicht gibt.") } }
    if (-not @($found | Where-Object { $paths -ccontains $_.Skill -and $_.Agents -ccontains $a }).Count) { $fails.Add("Agent ${a} nennt keinen Skill, der ihn als Ausführer führt (Pfad .claude/skills/<skill>/SKILL.md).") }
    if (@(Get-ProseLines $body | Where-Object { $_ -match '^\s*\d+\.\s+\S' }).Count) { $fails.Add("Agent ${a} hat eine eigene Prüfliste (nummerierte Zeile); die Prüfliste steht im Skill.") }
}

foreach ($f in $fails) { Write-Output $f }
if ($fails.Count) { Write-Output "pruefung_form_check: $($fails.Count) Funde" }
Exit-Count $fails.Count
