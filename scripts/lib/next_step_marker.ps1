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
# Erkannt wird bewusst mehr als die Regel verlangt (ohne Doppelpunkt, agent.-Praefix, Satz- und Markdown-Zeichen), sonst ginge eine
# abgewandelte Zeile roh an den Nutzer; Preis: eine Zeile aus Handover und genau einem Wort zaehlt als Abgabe mit unbekanntem Ziel.
# Gruppe 1 = Ziel (Agenten-Name ohne agent.), leer = keines. \x60 = Backtick, der im JavaScript der Knoten stoeren wuerde.
$script:HandoverMarkerPattern = '^\s*[*_\x60]*HANDOVER(?:[\s:][*_\x60\s:]*(?:agent\.)?([a-z0-9_]*?))?[*_\x60.!:]*\s*$'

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

# Wie Split-NextStepMarker fuer die Zeile HANDOVER, gross/klein egal wie im Relay (jede Zeile zaehlt, nicht nur die letzte).
# target = Ziel der letzten Abgabe-Zeile, klein, '' = keines.
function Split-HandoverMarker([string]$Text) {
    $kept = @(); $found = $false; $target = ''
    foreach ($l in ("$Text" -split "`n")) {
        if ($l -imatch $script:HandoverMarkerPattern) { $found = $true; $target = "$($Matches[1])".ToLowerInvariant() } else { $kept += $l }
    }
    return @{ text = (($kept -join "`n").Trim()); marker = $found; target = $target }
}
