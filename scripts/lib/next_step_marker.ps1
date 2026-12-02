#Requires -Version 7.6
# Die Markerzeile NEXT_STEP der Router-/Hilfe-Agent-Grammatik (core.fn_get_next_step): der Agent schreibt sie als letzte Zeile, das System
# nimmt sie vor dem Senden aus dem Text und haengt den Knopf an. Eine Quelle fuer die Erkennung: der Relay-Baustein
# (scripts/build/lib/build_helpers.ps1, New-TelegramRelayChain) setzt dieses Muster in sein JavaScript ein, der Direkt-Test
# (n8n_test) trennt die Zeile damit vom Agententext, ebenso e2e_test und lay_metrics (Measure-BotText). Per Dot-Sourcing laden;
# Selbsttest dev/next_step_marker_test.ps1.
# Das Muster gilt je Zeile und ist in .NET und JavaScript gleich lesbar.
$script:NextStepMarkerPattern = '^\s*NEXT_STEP\s*$'

# Die Zeile NO_REPLY: der Spezialist hat bewusst nichts zu sagen (agent.tool_show_list hat die Liste samt Frage schon gesendet).
# Relay compose, New-TelegramRelayChain und core.sub_handoff_next senden dann nichts, auch keinen Leer-Hinweis; Test real_ingress ri129.
$script:NoReplyMarkerPattern = '^\s*NO_REPLY\s*$'

# Die Zeile HANDOVER: <ziel>: die Anfrage gehoert einem anderen Spezialisten (Regel global_instructions.md *Ending a message*). Relay compose laesst
# den Teil fallen, sobald ein anderer Spezialist antwortete, sonst greift das Abgabe-Netz (orchestrator/handover_net.ps1); keine Kette sendet
# die Zeile roh. Die JS-Nutzer haengen /i an (das Modell schreibt sie auch klein), deshalb kein (?i) im Muster.
# Abgabe ist nur die letzte nicht leere Zeile: eine Ueberschrift "Handover:" mitten in einer Antwort verwarf sonst die ganze Antwort.
# Dort wird bewusst mehr erkannt als die Regel verlangt (ohne Doppelpunkt, agent.-Praefix, Satz- und Markdown-Zeichen), sonst ginge eine
# abgewandelte Zeile roh an den Nutzer; Preis: eine letzte Zeile aus Handover und genau einem Wort zaehlt als Abgabe mit unbekanntem Ziel.
# Gruppe 1 = Ziel (Agenten-Name ohne agent.), leer = keines. \x60 = Backtick, der im JavaScript der Knoten stoeren wuerde.
$script:HandoverMarkerPattern = '^\s*[*_\x60]*HANDOVER(?:[\s:][*_\x60\s:]*(?:agent\.)?([a-z0-9_]*?))?[*_\x60.!:]*\s*$'
# An anderer Stelle faellt nur die eindeutige Marke weg (Grossbuchstaben, bekanntes Ziel = Router-Spezialist aus den Manifesten), ohne dass
# sie als Abgabe zaehlt. Gross/klein zaehlt hier: ohne /i bzw. mit -cmatch benutzen.
$script:HandoverInlinePattern = & {
    . (Join-Path $PSScriptRoot '..\build\lib\agent_routing.ps1')   # im Kind-Scope: kein Leck in den ladenden Aufrufer
    $names = @((Get-AgentRouting (Get-PackageManifest (Join-Path $PSScriptRoot '..\..'))).List | ForEach-Object { [string]$_.Name })
    if (-not $names) { throw 'Keine Router-Spezialisten in packages/*/manifest.json gefunden (HandoverInlinePattern).' }
    '^\s*[*_\x60]*HANDOVER[\s:][*_\x60\s:]*(?:agent\.)?(?:' + ($names -join '|') + ')[*_\x60.!:]*\s*$'
}
# JavaScript-Ausdruck (s) => { hand, target, text }, dieselbe Regel wie Split-HandoverMarker; alle Knoten setzen ihn ein.
$script:HandoverSplitJs = "((s) => { const ls = String(s || '').split('\n'); let e = ls.length - 1; while (e >= 0 && !ls[e].trim()) e--; const m = e >= 0 ? ls[e].match(/$($script:HandoverMarkerPattern)/i) : null; return { hand: !!m, target: m ? String(m[1] || '').toLowerCase() : '', text: ls.filter((l, i) => !(m && i === e) && !/$($script:HandoverInlinePattern)/.test(l)).join('\n').trim() }; })"

# Beschriftung des vom System gewaehlten naechsten Schritts (core.fn_get_next_step, Knoten-Ausgabe step.label) aus dem runData eines
# Agenten; '' wenn kein Knoten sie traegt. Der Knopf unter der Antwort zeigt genau diesen Schritt.
function Get-SystemNextStepLabel([object]$RunData) {
    foreach ($p in $RunData.PSObject.Properties) {
        foreach ($r in @($p.Value)) {
            $lbl = $null; try { $lbl = $r.data.main[0][0].json.step.label } catch { }
            if ($lbl) { return "$lbl" }
        }
    }
    return ''
}

# Entfernt jede Markerzeile aus dem Text (wie der Relay) und meldet, ob eine da war. Rueckgabe: @{ text; marker }.
function Split-NextStepMarker([string]$Text) {
    $kept = @(); $found = $false
    foreach ($l in ("$Text" -split "`n")) {
        if ($l -match $script:NextStepMarkerPattern) { $found = $true } else { $kept += $l }
    }
    return @{ text = (($kept -join "`n").Trim()); marker = $found }
}

# Abgabe in der letzten nicht leeren Zeile (Regel bei HandoverMarkerPattern, JavaScript-Fassung HandoverSplitJs). target klein, '' = keines.
function Split-HandoverMarker([string]$Text) {
    $kept = @(); $found = $false; $target = ''
    $lines = @("$Text" -split "`n")
    $end = $lines.Count - 1
    while ($end -ge 0 -and -not $lines[$end].Trim()) { $end-- }
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($i -eq $end -and $lines[$i] -imatch $script:HandoverMarkerPattern) { $found = $true; $target = "$($Matches[1])".ToLowerInvariant() }
        elseif ($lines[$i] -cnotmatch $script:HandoverInlinePattern) { $kept += $lines[$i] }
    }
    return @{ text = (($kept -join "`n").Trim()); marker = $found; target = $target }
}
