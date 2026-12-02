#Requires -Version 7.6
# Die Markerzeile NEXT_STEP der Router-/Hilfe-Agent-Grammatik (core.fn_get_next_step): der Agent schreibt sie als letzte Zeile, das System
# nimmt sie vor dem Senden aus dem Text und haengt den Knopf an. Eine Quelle fuer die Erkennung: der Relay-Baustein
# (scripts/build/lib/build_helpers.ps1, New-TelegramRelayChain) setzt dieses Muster in sein JavaScript ein, der Direkt-Test
# (n8n_test) trennt die Zeile damit vom Agententext, ebenso e2e_test und lay_metrics (Measure-BotText). Per Dot-Sourcing laden;
# Selbsttest dev/next_step_marker_test.ps1.
# Das Muster gilt je Zeile und ist in .NET und JavaScript gleich lesbar.
# Gross/klein steht im Muster selbst: das System entfernt die Zeile in jeder Schreibweise, ein /i gaelte auch fuer den Nachbarn im selben Muster.
$script:NextStepMarkerPattern = '^\s*[Nn][Ee][Xx][Tt]_[Ss][Tt][Ee][Pp]\s*$'

# Die Zeile NO_REPLY: der Spezialist hat bewusst nichts zu sagen (agent.tool_show_list hat die Liste samt Frage schon gesendet).
# Relay compose, New-TelegramRelayChain und core.sub_handoff_next senden dann nichts, auch keinen Leer-Hinweis; Test real_ingress ri129.
$script:NoReplyMarkerPattern = '^\s*NO_REPLY\s*$'

# Die Zeile HANDOVER: <ziel>: die Anfrage gehoert einem anderen Spezialisten (Regel global_instructions.md *Ending a message*). Relay compose laesst
# den Teil fallen, sobald ein anderer Spezialist antwortete, sonst greift das Abgabe-Netz (orchestrator/handover_net.ps1). Nie roh gesendet
# wird sie als letzte Zeile und als eindeutige Marke. Die JS-Nutzer haengen /i an (das Modell schreibt sie auch klein), deshalb kein (?i).
# Eine Abgabe ist (a) die letzte Zeile, leere und reine System-Zeilen (HandoverSkipPattern) nicht gezaehlt, (b) ueberall die eindeutige
# Marke (HandoverInlinePattern): ohne (b) ginge der Auftrag verloren, sobald das Modell noch einen Satz anhaengt. Jede andere Zeile mitten
# im Text bleibt stehen: eine Ueberschrift "Handover:" verwarf sonst die ganze Antwort. Das Ziel kommt von der letzten eindeutigen Marke,
# nur ohne eine von der letzten Zeile.
# Bei (a) wird bewusst mehr erkannt als die Regel verlangt (ohne Doppelpunkt, agent.-Praefix, Satz- und Markdown-Zeichen), sonst ginge eine
# abgewandelte Zeile roh an den Nutzer; Preis: eine letzte Zeile aus Handover und genau einem Wort zaehlt als Abgabe mit unbekanntem Ziel.
# Drei Fassungen, eine Fall-Tabelle (dev/next_step_marker_test.ps1): Split-HandoverMarker, HandoverSplitJs, Get-HandoverSplitSql.
# Gruppe 1 = Ziel (Agenten-Name ohne agent.), leer = keines. \x60 = Backtick, der im JavaScript der Knoten stoeren wuerde.
$script:HandoverMarkerPattern = '^\s*[*_\x60]*HANDOVER(?:[\s:][*_\x60\s:]*(?:agent\.)?([a-z0-9_]*?))?[*_\x60.!:]*\s*$'
# Eindeutige Marke: HANDOVER gross und bekanntes Ziel (Router-Spezialist aus den Manifesten, gross oder klein). Ohne /i bzw. mit -cmatch
# benutzen; die Schreibweise des Ziels steckt darum als Zeichenklassen im Muster ((?i:...) kennt PostgreSQL nicht).
$script:HandoverInlinePattern = & {
    . (Join-Path $PSScriptRoot '..\build\lib\agent_routing.ps1')   # im Kind-Scope: kein Leck in den ladenden Aufrufer
    $names = @((Get-AgentRouting (Get-PackageManifest (Join-Path $PSScriptRoot '..\..'))).List | ForEach-Object { [string]$_.Name })
    if (-not $names) { throw 'Keine Router-Spezialisten in packages/*/manifest.json gefunden (HandoverInlinePattern).' }
    $anyCase = { param($s) [regex]::Replace($s, '[a-z]', { param($m) '[' + $m.Value.ToUpperInvariant() + $m.Value + ']' }) }
    '^\s*[*_\x60]*HANDOVER[\s:][*_\x60\s:]*(?:' + (& $anyCase 'agent') + '\.)?(' + (& $anyCase ($names -join '|')) + ')[*_\x60.!:]*\s*$'
}
. (Join-Path $PSScriptRoot 'choices_marker.ps1')
$script:HandoverSkipPattern = "$script:NextStepMarkerPattern|$script:NoReplyMarkerPattern|$script:ChoicesMarkerPattern"
# JavaScript-Ausdruck (s) => { hand, target, text }.
$script:HandoverSplitJs = "((s) => { const ls = String(s || '').split('\n'); let e = ls.length - 1; while (e >= 0 && (!ls[e].trim() || /$($script:HandoverSkipPattern)/.test(ls[e]))) e--; const sure = ls.map((l) => l.match(/$($script:HandoverInlinePattern)/)); const end = e >= 0 ? ls[e].match(/$($script:HandoverMarkerPattern)/i) : null; const m = sure.filter(Boolean).pop() || end; return { hand: !!m, target: m ? String(m[1] || '').toLowerCase() : '', text: ls.filter((l, i) => !sure[i] && !(end && i === e)).join('\n').trim() }; })"
# SQL-Unterabfrage (hand, reply, said) ueber den Text-Ausdruck $TextSql, fuer einen LATERAL-Join; NO_REPLY-Zeilen fallen weg wie in Relay
# compose. said = ausser Abgabe- und System-Zeilen steht noch Text da.
function Get-HandoverSplitSql([string]$TextSql) {
    "(SELECT COALESCE(bool_or(x.ho), false) AS hand, string_agg(x.line, E'\n' ORDER BY x.ord) FILTER (WHERE NOT x.ho) AS reply, COALESCE(bool_or(NOT x.ho AND x.line ~ '\S' AND x.line !~ '$($script:HandoverSkipPattern)'), false) AS said FROM (SELECT s.line, s.ord, s.line ~ '$($script:HandoverInlinePattern)' OR (COALESCE(s.ord = max(s.ord) FILTER (WHERE s.line ~ '\S' AND s.line !~ '$($script:HandoverSkipPattern)') OVER (), false) AND s.line ~* '$($script:HandoverMarkerPattern)') AS ho FROM regexp_split_to_table(COALESCE($TextSql, ''), E'\n') WITH ORDINALITY s(line, ord) WHERE s.line !~ '$($script:NoReplyMarkerPattern)') x)"
}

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

# PowerShell-Fassung der Abgabe-Regel (bei HandoverMarkerPattern). target klein, '' = keines.
function Split-HandoverMarker([string]$Text) {
    $kept = @(); $found = $false; $target = ''; $sure = $false
    $lines = @("$Text" -split "`n")
    $end = $lines.Count - 1
    while ($end -ge 0 -and (-not $lines[$end].Trim() -or $lines[$end] -cmatch $script:HandoverSkipPattern)) { $end-- }
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -cmatch $script:HandoverInlinePattern) { $found = $sure = $true; $target = "$($Matches[1])".ToLowerInvariant() }
        elseif ($i -eq $end -and $lines[$i] -imatch $script:HandoverMarkerPattern) { $found = $true; if (-not $sure) { $target = "$($Matches[1])".ToLowerInvariant() } }
        else { $kept += $lines[$i] }
    }
    return @{ text = (($kept -join "`n").Trim()); marker = $found; target = $target }
}
