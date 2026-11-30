# answer_guard.ps1 -- Antwort-Regeln der Leit-Session an den Owner (Owner-Charta 8): Was der Owner tun soll, bekommt er zum
# Anklicken. (1) Nennt die Antwort einen Owner-Befehl, steht er in einem eigenen einzeiligen ```powershell-Block (die App setzt
# dort den Play-Knopf). (2) Verweist sie auf eine Vorschau, hat derselbe Zug sie geoeffnet (Artifact publish/open oder
# SendUserFile); ein Link allein zeigt nichts.
# Getrennt vom Hook (scripts/dev/answer_guard.ps1), damit scripts/dev/answer_guard_test.ps1 erfundene Protokolle prueft. Dot-sourcen.

# Owner-Befehle: Repo-Skripte, die Fenster des Owners, das Aufheben der Push-Sperre, die Verwaltung der Installation.
$script:AnswerCommandRx = '(?i)(\.\\scripts\\[\w\\.-]+\.ps1|grant_\w+_window(\.ps1)?|set_no_push(\.ps1)?\s+-Off|\blifeagents\s+[a-z][\w-]*)'
$script:AnswerPreviewRx = '(?i)(claude\.ai/(code/)?artifact|vorher_nachher|vorschau\.html)'

# Ein Zug aus dem Protokoll (JSONL-Zeilen): ab dem letzten echten Nutzer-Eintrag (Text, kein Tool-Ergebnis, nicht Unter-Agent).
# Rueckgabe: @{ Answer = Text nach dem letzten Tool-Aufruf; Tools = @( @{ Name; Action } ) }.
function Get-AnswerTurn([string[]]$Lines) {
    $entries = @()
    foreach ($l in $Lines) {
        if (-not $l -or -not $l.Trim()) { continue }
        try { $j = $l | ConvertFrom-Json } catch { continue }
        if ($j.isSidechain -eq $true) { continue }
        if ($j.type -ne 'user' -and $j.type -ne 'assistant') { continue }
        $entries += $j
    }
    $start = 0
    for ($i = $entries.Count - 1; $i -ge 0; $i--) {
        $e = $entries[$i]
        if ($e.type -ne 'user') { continue }
        $c = $e.message.content
        $isResult = ($c -isnot [string]) -and @($c | Where-Object { $_.type -eq 'tool_result' }).Count -gt 0
        if (-not $isResult) { $start = $i + 1; break }
    }
    $tools = @(); $answer = @()
    for ($i = $start; $i -lt $entries.Count; $i++) {
        $e = $entries[$i]
        if ($e.type -ne 'assistant') { continue }
        foreach ($b in @($e.message.content)) {
            if ($b.type -eq 'tool_use') {
                $act = if ($b.input -and $b.input.PSObject.Properties['action']) { [string]$b.input.action } else { '' }
                $tools += @{ Name = [string]$b.name; Action = $act }
                $answer = @()
            } elseif ($b.type -eq 'text') { $answer += [string]$b.text }
        }
    }
    return @{ Answer = ($answer -join "`n"); Tools = $tools }
}

# Rueckgabe: Liste der Verstoesse (leer = in Ordnung).
function Test-AnswerRules([string]$Answer, [object[]]$Tools) {
    $out = @()
    $blocks = @([regex]::Matches($Answer, '(?ms)^```powershell[ \t]*\r?\n(.*?)\r?\n```') | ForEach-Object {
            $body = @($_.Groups[1].Value -split '\r?\n' | Where-Object { $_.Trim() })
            if ($body.Count -eq 1) { $body[0].Trim() }
        })
    $cmds = @([regex]::Matches($Answer, $script:AnswerCommandRx) | ForEach-Object { $_.Value } | Select-Object -Unique)
    foreach ($c in $cmds) {
        $hit = @($blocks | Where-Object { $_.IndexOf($c, [StringComparison]::OrdinalIgnoreCase) -ge 0 })
        if (-not $hit.Count) { $out += "Owner-Befehl '$c' ohne eigenen einzeiligen ``````powershell-Block zum Anklicken (fertiger Befehl mit Pflicht-Argumenten, je Befehl ein Block)." }
    }
    if ($Answer -match $script:AnswerPreviewRx) {
        $shown = @($Tools | Where-Object { $_.Name -eq 'SendUserFile' -or ($_.Name -eq 'Artifact' -and @('', 'publish', 'open') -contains $_.Action) })
        if (-not $shown.Count) { $out += "Vorschau '$($Matches[1])' genannt, aber in diesem Zug nicht geoeffnet: Artifact (action open) oder SendUserFile aufrufen, ein Link allein zeigt nichts." }
    }
    return $out
}
