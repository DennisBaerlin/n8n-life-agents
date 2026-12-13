#Requires -Version 7.6
# review_form_check.ps1 -- prueft die Form der sechs Pruefungen (Reinschrift §5: was sie liest, feste Pruefliste, Ergebnis in fester
# Form, Beleg der Technik) oder eine Ergebnis-Datei vor dem Beleg.
#
# Ohne -Ergebnis: Jeder Eintrag in config/process.json skills mit group review hat einen Skill (.claude/skills/<name>/, sonst der erste
# Eintrag aus today, der ein Skill-Ordner ist: privacy-review und arch-challenge behalten ihren Namen, bis ihre Aufrufer umziehen) mit je
# genau einem nicht leeren Abschnitt ## Liest, ## Prüfliste, ## Ergebnis, ## Beleg. Pruefliste mit nummeriertem Punkt; Ergebnis nennt
# Stand:, Funde:, Abgelehnt:, Meldungen:; Beleg nennt review_form_check.ps1 -Ergebnis <datei> -Pruefung <eigene Pruefung> und
# sprint_evidence.ps1 -Pruefung <eigene Pruefung> (aus way.evidence oder $SprintFormOnlyChecks) oder ein vorhandenes scripts/*_stamp.ps1.
# Eigene Pruefung = Feld check des Eintrags in process.json (Beleg-Name; er weicht vom Skill-Namen ab). Ausfuehrer in beide Richtungen: Liest hat eine Zeile "Ausführer:"
# mit Agenten in Backticks oder /code-review; jeder dort genannte Agent nennt den Pfad eines Pruef-Skills, der ihn als Ausfuehrer
# fuehrt, und hat keine eigene Pruefliste (keine nummerierte Zeile).
#
# Mit -Ergebnis <datei> -Pruefung <name>: Kopf wie sprint_evidence.ps1 ihn liest (Read-SprintCheckReport), darunter die Zeile
# "Meldungen:", dann je Meldung eine Zeile "- ..." (Leerzeilen zaehlen nicht) oder allein "Keine Meldung.", dann nur noch Schluss-
# Zeilen ($Trailers). Ueber "Meldungen:" steht nur der Kopf, ein Code-Block ist rot. Jede andere Zeile ist rot, damit keine Meldung
# ungezaehlt bleibt; ohne Meldung steht dort allein "Keine Meldung.". Endung einer Meldung: keine = offen,
# "-> begründet: <Grund>" = abgelehnt, "-> behoben" = erledigt (Folge-Lauf, nicht bei plan: jede Runde prueft die neue Fassung),
# "-> Wahl: <Empfehlung>" = offen, nur bei sicht. Es zaehlt der erste Pfeil nach einem Leerzeichen mit gueltiger Endung (ein Pfeil im
# Grund bleibt Text, wie in ui_text_review.ps1; ein Pfeil in Anfuehrungszeichen oder Backticks auch); beginnt der Text nach dem
# letzten Pfeil mit einem Zustandswort ohne gueltige Form ("-> begründet weil"), ist die Zeile rot. Schluss-Zeilen stehen je in einer Zeile. Funde =
# Meldungen ohne behoben, Abgelehnt = begruendet, Erledigt = behoben; der Kopf muss genau das sagen (die Session zaehlt nicht, Charta 5).
#
# Usage: .\scripts\dev\review_form_check.ps1 [-Root <baum>]
#        .\scripts\dev\review_form_check.ps1 -Ergebnis <datei> -Pruefung <eigene Pruefung>
#        -Root nur fuer den Test (scripts/dev/review_form_check_test.ps1).
# Nur lesen, kein git, kein Netz, kein Docker.
# Exit-Code 0 = in Ordnung; sonst Zahl der Funde (hoechstens 125); 126 = Fehlbedienung.
param([string]$Root, [string]$Ergebnis, [string]$Pruefung)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
# Ein unerwarteter Fehler (Datei gesperrt, Regex) ist Fehlbedienung, kein Fund: Exit 1 hiesse sonst "ein Fund".
trap { [Console]::Error.WriteLine("review_form_check: $($_.Exception.Message)"); exit 126 }
. (Join-Path $PSScriptRoot '..\lib\sprint_evidence.ps1')
# Die Datei-Zugriffe laufen ueber .NET, das Set-Location nicht kennt: Pfade hier gegen den PowerShell-Ort aufloesen.
if ($Ergebnis) { $Ergebnis = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Ergebnis) }
if ($Root) { $Root = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Root) }
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Parts = @('Liest', 'Prüfliste', 'Ergebnis', 'Beleg')
# Ausfuehrer ohne Repo-Zugriff: liest den Skill nicht, die Session gibt Pruefliste und Ergebnis-Form im Auftrag mit.
$NoRepoAgents = @{ 'web-research' = 'nur WebSearch und WebFetch, damit Suchanfragen nichts aus dem Repo tragen' }
$Arrow = '(?:->|→)'
# Schluss-Zeilen der Ergebnis-Formen in den Pruef-Skills (Abschnitt Ergebnis); nach der ersten steht keine Meldung mehr.
$Trailers = '^(Nicht geprüft|Geprüft|Trifft nicht zu|Nicht gelesen|Für den Weg|Nicht gefunden):'
$StateWord = '(?i)^(behoben|begr(ü|ue)ndet|wahl|erledigt|abgelehnt|offen)\s*:?\s*\.?$'
# Zitat-Spannen: '...', "...", `...` und deutsche Anfuehrung; die typografischen Zeichen ueber Codes, im Literal beendeten sie den String.
$Close = [string][char]0x201C + [char]0x201D
$QuoteSpan = "'[^']*'|" + '"[^"]*"|`[^`]*`|' + [char]0x201E + "[^$Close]*[$Close]"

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
    if (@($lines | Where-Object { $_ -match '^\s*```' }).Count) { Write-Output "Ergebnis-Datei ohne Code-Block: Die Zeilen mit ``````text im Skill zeigen nur die Form."; Exit-Count 1 }
    for ($i = 0; $i -lt $at[0]; $i++) {
        if ($lines[$i].Trim() -and $lines[$i] -cnotmatch '^(Stand|Funde|Abgelehnt|Erledigt):') { $fails.Add("Zeile $($i + 1): steht über 'Meldungen:'; dort steht nur der Kopf (Stand, Funde, Abgelehnt, Erledigt), jede Meldung darunter.") }
    }
    $open = 0; $rejected = 0; $done = 0; $none = $false; $closed = $false
    for ($i = $at[0] + 1; $i -lt $lines.Count; $i++) {
        $l = $lines[$i]; $no = $i + 1
        if (-not $l.Trim()) { continue }
        if ($l -cmatch $Trailers) { $closed = $true; continue }
        if ($closed) { $fails.Add("Zeile ${no}: steht nach dem Schluss (Zeilen wie 'Nicht geprüft:'); jede Meldung gehört über den Schluss, jede Schluss-Zeile steht in einer Zeile."); continue }
        if ($l -cmatch '^Keine Meldung\.\s*$') { $none = $true; continue }
        if ($l -notmatch '^- ') { $fails.Add("Zeile ${no}: gehört zu keiner Meldung; unter 'Meldungen:' steht je Meldung eine Zeile '- ...' (keine Gruppen-Überschrift, kein Umbruch)."); continue }
        # Zitate gleich lang unkenntlich machen: Ein Pfeil in Anfuehrungszeichen oder Backticks ist Text, die Stellen bleiben gleich.
        $masked = [regex]::Replace($l, $QuoteSpan, { param($q) '_' * $q.Value.Length })
        $m = [regex]::Match($masked, "(?<=\s)$Arrow\s*(behoben\s*$|begr(ü|ue)ndet:\s*\S.*$|Wahl:\s*\S.*$)")
        if (-not $m.Success) {
            $last = [regex]::Match($masked, "(?<=\s)$Arrow(?!.*$Arrow)\s*(.*)$")
            $tail = if ($last.Success) { $l.Substring($last.Groups[1].Index).Trim() } else { '' }
            if ($tail -match $StateWord -or $tail -match '(?i)^(behoben|begr(ü|ue)ndet)\b') {
                $fails.Add("Zeile ${no}: Endung '$tail' gibt es nicht; erlaubt sind keine (offen), '-> begründet: <Grund>', '-> behoben' (Folge-Lauf) und bei sicht '-> Wahl: <Empfehlung>'.")
            }
            $open++; continue
        }
        $end = $l.Substring($m.Groups[1].Index)
        if ($end -cmatch '^behoben') {
            if ($Check -ceq 'plan') { $fails.Add("Zeile ${no}: '-> behoben' gibt es bei plan nicht; die nächste Runde prüft die neue Fassung und meldet neu."); $open++ }
            else { $done++ }
        }
        elseif ($end -cmatch '^begr') { $rejected++ }
        elseif ($Check -ceq 'sicht') { $open++ }
        else { $fails.Add("Zeile ${no}: '-> Wahl:' gibt es nur bei sicht; sonst keine Endung (offen) oder '-> begründet: <Grund>'."); $open++ }
    }
    if ($none -and ($open + $rejected + $done)) { $fails.Add("'Keine Meldung.' steht neben Meldungen; sie steht nur allein unter 'Meldungen:'.") }
    if (-not $none -and -not ($open + $rejected + $done)) { $fails.Add("Unter 'Meldungen:' steht nichts; ohne Meldung steht dort 'Keine Meldung.'.") }
    $funde = $open + $rejected
    if ($head.Funde -ne $funde -or $head.Abgelehnt -ne $rejected -or $head.Erledigt -ne $done) {
        $fails.Add("Kopf passt nicht zu den Zeilen: richtig ist Funde: $funde, Abgelehnt: $rejected, Erledigt: $done (Kopf: $($head.Funde), $($head.Abgelehnt), $($head.Erledigt)).")
    }
    foreach ($f in $fails) { Write-Output $f }
    if (-not $fails.Count) { Write-Output "Ergebnis passt: Funde $funde, Abgelehnt $rejected, Erledigt $done." }
    Exit-Count $fails.Count
}

try {
    if (-not $Root) { $Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path }
    $def = Get-ProcessDef (Join-Path $Root 'config\process.json')
    $known = @(@((Get-SprintWayDef $def).evidence | ForEach-Object { "$($_.check)" }) + $SprintFormOnlyChecks)
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 126
}
$checks = @($def.skills | Where-Object { "$($_.group)" -ceq 'review' })
$ids = @($checks | ForEach-Object { "$($_.check)" } | Where-Object { $_ })

if ($Ergebnis -or $PSBoundParameters.ContainsKey('Ergebnis') -or $PSBoundParameters.ContainsKey('Pruefung')) {
    if (-not $Ergebnis) { [Console]::Error.WriteLine('-Ergebnis ist leer: Ohne Ergebnis-Datei prüft das Skript nichts.'); exit 126 }
    if ($ids -cnotcontains $Pruefung) { [Console]::Error.WriteLine("-Ergebnis braucht -Pruefung <name>, bekannt: $($ids -join ', ')."); exit 126 }
    Test-ResultFile $Ergebnis $Pruefung
}

$fails = [System.Collections.Generic.List[string]]::new()
$agentDir = Join-Path $Root '.claude\agents'
if (-not $checks.Count) { $fails.Add('config/process.json: keine Prüfung (skills mit group review).') }

$found = @()   # je Pruefung: Name, Skill, Agenten
foreach ($c in $checks) {
    $id = "$($c.check)"
    if (-not $id) { $fails.Add("$($c.name): Feld 'check' fehlt (Beleg-Name der Prüfung in config/process.json)."); continue }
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

    $evidence = & $part 'Beleg'
    if ($evidence.Trim()) {
        if ($evidence -cnotmatch "scripts[\\/]dev[\\/]review_form_check\.ps1 -Ergebnis \S+ -Pruefung $id(?=[\s``]|$)") { $fails.Add("${tag}: Beleg nennt nicht scripts/dev/review_form_check.ps1 -Ergebnis <datei> -Pruefung $id (Kopf gegen Zeilen vor dem Beleg).") }
        # Nur der Name am Aufruf von sprint_evidence.ps1 zaehlt; -Pruefung am Form-Check ist ein anderer Aufruf.
        $names = @([regex]::Matches($evidence, 'sprint_evidence\.ps1[^`\r\n]*?-Pruefung\s+([a-z]+)') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
        $stamps = @([regex]::Matches($evidence, 'scripts[\\/]([a-z_]+_stamp\.ps1)') | Where-Object { [System.IO.File]::Exists((Join-Path $Root "scripts\$($_.Groups[1].Value)")) })
        foreach ($n in $names) {
            if ($n -cne $id) { $fails.Add("${tag}: Beleg nennt sprint_evidence.ps1 -Pruefung $n; diese Prüfung heißt $id.") }
            elseif ($known -cnotcontains $n) { $fails.Add("${tag}: Beleg-Prüfung '$n' kennt die Technik nicht (bekannt: $($known -join ', ')).") }
        }
        if (-not ($evidence -match 'scripts[\\/]dev[\\/]sprint_evidence\.ps1' -and $names.Count) -and -not $stamps.Count) {
            $fails.Add("${tag}: Beleg nennt weder scripts/dev/sprint_evidence.ps1 mit -Pruefung <name> noch ein vorhandenes scripts/*_stamp.ps1.")
        }
    }

    $exec = @(Get-ProseLines (& $part 'Liest') | Where-Object { $_ -match '^[-*\s]*Ausführer:' })
    $agents = @()
    if (-not $exec.Count) { $fails.Add("${tag}: keine Zeile 'Ausführer:' im Abschnitt Liest.") }
    else {
        $line = $exec -join ' '
        # Mit Schraegstrich ist es ein Skill-Verweis, kein Agent; als Ausfuehrer zaehlt davon nur /code-review (eigene Abfrage unten).
        foreach ($m in [regex]::Matches($line, '`([a-z0-9-]+)`')) {
            $a = $m.Groups[1].Value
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
if ($fails.Count) { Write-Output "review_form_check: $($fails.Count) Funde" } else { Write-Output "review_form_check: $($checks.Count) Prüfungen in Ordnung." }
Exit-Count $fails.Count
