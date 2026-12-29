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
# Relay compose, New-TelegramRelayChain und core.sub_handoff_next senden dann nichts, auch keinen Leer-Hinweis; Test ingress_cases.test.ts ri129.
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
# Uebergabe-Satz: nur der erste Satz einer Abgabe geht weiter, als Satz fuers Ziel und als Ersatz-Text an den Nutzer, und nur, wenn eine
# Abgabe-Zeile HANDOVER in Grossbuchstaben oder ein bekanntes Ziel traegt (sonst verloere eine Antwort, deren letzte Zeile nur so aussieht, ihren Text). Ende = Satz-
# zeichen vor Leerraum und keinem Kleinbuchstaben, oder ein Absatz, frueheste nach 12 Zeichen ("Gern!" ist kein Uebergabe-Satz). Kein Ende
# nach Ziffer (Datum, Ordnungszahl), Einzelbuchstabe (z. B.) oder Abkuerzung: im Zweifel bleibt mehr stehen. Ein Muster fuer .NET,
# JavaScript und PostgreSQL, darum [^\n]|\n statt Punkt und keine Wortgrenze. System-Zeilen (Knoepfe) fallen beim Kuerzen weg. \x22 statt des Zeichens: ui_literal_lint liest ein einzelnes als Textanfang.
$script:FirstSentencePattern = '^(?:[^\n]|\n){12,}?(?:[!?]+[\x22\u201C\u201D\u00BB)]*(?=\s+[^a-zäöüß\s]|\s*$)|(?<![0-9])(?<!(?:^|[^A-Za-zÄÖÜäöüß])(?:[A-Za-zÄÖÜäöüß]|[Bb]zw|[Cc]a|[Nn]r|[Nn]o|[Ii]nkl|[Ee]xkl|[Zz]zgl|[Aa]bzgl|[Ee]inschl|[Uu]sw|[Ee]tc|[Dd]r|[Pp]rof|[Hh]r|[Ff]r|[Aa]bs|[Aa]rt|[Ee]vtl|[Gg]gf|[Gg]em|[Ll]t|[Mm]ax|[Mm]in|[Mm]tl|[Mm]onatl|[Jj]ährl|[Ss]td|[Cc]o|[Ss]t|[Ss]tr|[Tt]el|[Vv]gl|[Mm]io|[Mm]rd|[Tt]sd|[Mm]wSt|[Ii]nc|[Ll]td|[Mm]rs?|[Aa]pprox|[Jj]an|[Ff]eb|[Mm]rz|[Mm]är|[Mm]ar|[Aa]pr|[Jj]un|[Jj]ul|[Aa]ug|[Ss]ept?|[Oo][kc]t|[Nn]ov|[Dd]e[zc]))\.+[\x22\u201C\u201D\u00BB)]*(?=\s+[^a-zäöüß\s]|\s*$)|(?=\n\s*\n))'
# JavaScript-Ausdruck (s) => { hand, target, text, sentence, cut, rest }; text = ungekuerzt, sentence = Uebergabe-Satz, ohne Abgabe '';
# cut = echte Abgabe (HANDOVER gross oder bekanntes Ziel). rest = ganzer Text ohne System- und Abgabe-Zeilen, sobald er mehr als ein Satz
# sein koennte (Umbruch, Frage, Satzzeichen mitten drin; auch nach einer Zahl oder Abkuerzung): ein unnoetiger Anhang ist besser als eine
# verlorene Teilantwort.
$script:MoreThanOneSentencePattern = '[.!?][\x22\u201C\u201D\u00BB)]*\s+[^a-zäöüß\s]'
$script:HandoverSplitJs = "((s) => { const ls = String(s || '').split('\n'); let e = ls.length - 1; while (e >= 0 && (!ls[e].trim() || /$($script:HandoverSkipPattern)/.test(ls[e]))) e--; const sure = ls.map((l) => l.match(/$($script:HandoverInlinePattern)/)); const end = e >= 0 ? ls[e].match(/$($script:HandoverMarkerPattern)/i) : null; const m = sure.filter(Boolean).pop() || end; const kept = ls.filter((l, i) => !sure[i] && !(end && i === e)); const text = kept.join('\n').trim(); const clean = kept.filter((x) => !/$($script:HandoverSkipPattern)/.test(x) && !/$($script:HandoverMarkerPattern)/.test(x)).join('\n').trim(); const cut = !!m && (sure.some(Boolean) || /HANDOVER/.test(ls[e]) || /$($script:HandoverInlinePattern)/i.test(ls[e])); const sentence = !m ? '' : cut ? (clean.match(/$($script:FirstSentencePattern)/) || [clean])[0].trim() : text; return { hand: !!m, target: m ? String(m[1] || '').toLowerCase() : '', text, sentence, cut, rest: cut && (/\n/.test(clean) || /[?？]\s*`$/.test(clean) || /$($script:MoreThanOneSentencePattern)/.test(clean)) ? clean : '' }; })"
# Dieselbe Funktion fuer Sende-Wege: der Uebergabe-Satz, ohne Abgabe der ganze Text.
$script:HandoverTextJs = "((s) => { const h = $($script:HandoverSplitJs)(s); return h.hand ? h.sentence : h.text; })"
# Niemand uebernimmt: fester Katalog-Text statt des Uebergabe-Satzes, der sonst eine Erledigung behauptete. (hs = Ergebnisse von
# HandoverSplitJs, T = t-Map). Ob ein mehrsaetziger Text eine Teilantwort ist, laesst sich nicht erkennen: er haengt immer an.
$script:HandoverOpenJs = "((hs, T) => { const r = hs.map((h) => h.rest).filter(Boolean); const k = r.length ? 'core.orch.handover_part' : 'core.orch.handover_open'; return [((T || {})[k] || k)].concat(r.length ? [r.join('\n\n')] : []).join('\n'); })"
# Fuer New-TelegramRelayChain: Ausdruck (s) => zu sendender Text und das Zusatzfeld der Items. $OpenTJs (t-Map) = auf diesem Weg uebernimmt
# niemand eine Abgabe: fester Text und Feld open. $Keep = nichts kuerzen, der Text kann eine Rueckfrage tragen; mit
# $OpenTJs dann nur der feste Text, wenn ausser der Abgabe-Zeile nichts dasteht (ohne ihn kaeme dort nichts).
function Get-HandoverSendJs([string]$TextJs, [string]$OpenTJs, [bool]$Keep) {
    if ($Keep -and $OpenTJs) { return "((s) => { const h = $($script:HandoverSplitJs)(s); return h.hand && !h.sentence ? $($script:HandoverOpenJs)([h], $OpenTJs) : h.text; })", '' }
    if ($OpenTJs) { return "((s) => { const h = $($script:HandoverSplitJs)(s); return !h.hand ? h.text : h.cut ? $($script:HandoverOpenJs)([h], $OpenTJs) : h.sentence; })", ", open: $($script:HandoverSplitJs)($TextJs).cut" }
    if ($Keep) { return "((s) => $($script:HandoverSplitJs)(s).text)", '' }
    return $script:HandoverTextJs, ''
}
# Feld handover_line im Judge-Buendel ($Split = Ergebnis von Split-HandoverMarker).
function Format-HandoverLine($Split) { if (-not $Split.marker) { 'nein' } elseif ($Split.target) { "ja, Ziel $($Split.target)" } else { 'ja, ohne Ziel' } }
# SQL-Unterabfrage (hand, reply, said, sentence) ueber den Text-Ausdruck $TextSql, fuer einen LATERAL-Join; NO_REPLY-Zeilen fallen weg wie in Relay
# compose. said = ausser Abgabe- und System-Zeilen steht noch Text da.
function Get-HandoverSplitSql([string]$TextSql) {
    "(SELECT y.hand, y.reply, y.said, CASE WHEN y.hand AND NOT y.cut THEN btrim(COALESCE(y.reply, ''), E' \n\r\t') WHEN y.hand THEN btrim(COALESCE(substring(y.clean FROM '$($script:FirstSentencePattern)'), y.clean), E' \n\r\t') ELSE '' END AS sentence FROM (SELECT COALESCE(bool_or(x.ho), false) AS hand, COALESCE(bool_or(x.ho AND (x.line ~ 'HANDOVER' OR x.line ~* '$($script:HandoverInlinePattern)')), false) AS cut, btrim(COALESCE(string_agg(x.line, E'\n' ORDER BY x.ord) FILTER (WHERE NOT x.ho AND x.line !~ '$($script:HandoverSkipPattern)' AND x.line !~ '$($script:HandoverMarkerPattern)'), ''), E' \n\r\t') AS clean, string_agg(x.line, E'\n' ORDER BY x.ord) FILTER (WHERE NOT x.ho) AS reply, COALESCE(bool_or(NOT x.ho AND x.line ~ '\S' AND x.line !~ '$($script:HandoverSkipPattern)'), false) AS said FROM (SELECT s.line, s.ord, s.line ~ '$($script:HandoverInlinePattern)' OR (COALESCE(s.ord = max(s.ord) FILTER (WHERE s.line ~ '\S' AND s.line !~ '$($script:HandoverSkipPattern)') OVER (), false) AND s.line ~* '$($script:HandoverMarkerPattern)') AS ho FROM regexp_split_to_table(COALESCE($TextSql, ''), E'\n') WITH ORDINALITY s(line, ord) WHERE s.line !~ '$($script:NoReplyMarkerPattern)') x) y)"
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

# PowerShell-Fassung der Abgabe-Regel (bei HandoverMarkerPattern). target klein, '' = keines; text ungekuerzt (der Direkt-Test bewertet die
# rohe Antwort), sentence = Uebergabe-Satz.
function Split-HandoverMarker([string]$Text) {
    $kept = @(); $found = $false; $target = ''; $sure = $false; $cut = $false; $endLine = ''
    $lines = @("$Text" -split "`n")
    $end = $lines.Count - 1
    while ($end -ge 0 -and (-not $lines[$end].Trim() -or $lines[$end] -cmatch $script:HandoverSkipPattern)) { $end-- }
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -cmatch $script:HandoverInlinePattern) { $found = $sure = $cut = $true; $target = "$($Matches[1])".ToLowerInvariant() }
        elseif ($i -eq $end -and $lines[$i] -imatch $script:HandoverMarkerPattern) { $found = $true; $cut = $cut -or $lines[$i].Contains('HANDOVER'); $endLine = $lines[$i]; if (-not $sure) { $target = "$($Matches[1])".ToLowerInvariant() } }
        else { $kept += $lines[$i] }
    }
    $cut = $cut -or ($endLine -imatch $script:HandoverInlinePattern)
    $clean = (@($kept | Where-Object { $_ -cnotmatch $script:HandoverSkipPattern -and $_ -cnotmatch $script:HandoverMarkerPattern }) -join "`n").Trim()
    $first = [regex]::Match($clean, $script:FirstSentencePattern)
    $sentence = if (-not $found) { '' } elseif (-not $cut) { ($kept -join "`n").Trim() } elseif ($first.Success) { $first.Value.Trim() } else { $clean }
    return @{ text = (($kept -join "`n").Trim()); marker = $found; target = $target; sentence = $sentence; cut = $cut; rest = $(if ($cut -and ($clean.Contains("`n") -or $clean -match '[?？]\s*$' -or $clean -cmatch $script:MoreThanOneSentencePattern)) { $clean } else { '' }) }
}
