#Requires -Version 7.6
# Dot-gesourct von scripts/workflow_lint.ps1 (nutzt dessen Check, Resolve-WfPath, Get-AllWfFiles, New-LintTmpFile, Invoke-LintNode,
# $LintNode, $Utf8NoBom, $Verbose): Logik-Tests der Chat-Renderer, Listen (agent.tool_show_list) und Knopf-Ausgang (core.sub_mark_tapped).
# Steht core im Dienst kern (Manifest "runtime": "kern"), gibt es beide Ablaeufe nicht mehr: Ihre Logik prueft provisioning/kern/test, der
# Waechter des Knopf-Ausgangs liest hier die Quellen des Dienstes (Get-KernTapExitViolation).
. (Join-Path $PSScriptRoot 'config_reads.ps1')
$kernCore = @(Get-KernSources (Join-Path $RepoRoot 'packages\core'))
# jsCode eines Knotens; $null = Ablauf fehlt (rot, solange core in n8n laeuft). Fehlt nur der Knoten, bleibt der Text leer und die Logik-Tests werden rot.
function Get-CoreNodeJs([string]$Workflow, [string]$Node) {
    $path = Resolve-WfPath $Workflow; $there = [bool]$path -and (Test-Path $path)
    if (-not $kernCore.Count) { Check 'Workflow-Datei vorhanden' { $there } }
    if (-not $there) { return $null }
    $wf = [System.IO.File]::ReadAllText($path, $Utf8NoBom) | ConvertFrom-Json
    return "$(($wf.nodes | Where-Object { $_.name -eq $Node } | Select-Object -First 1).parameters.jsCode)"
}
# Faehrt $Fixture mit dem jsCode an der Stelle __CODE__ und liest dessen JSON-Ausgabe ($null, wenn sie keine ist).
function Invoke-NodeFixture([string]$Js, [string]$Fixture) {
    $tmp = New-LintTmpFile '.js'
    [System.IO.File]::WriteAllText($tmp.Full, $Fixture.Replace('__CODE__', ($Js | ConvertTo-Json -Compress)), $Utf8NoBom)
    $raw = ''
    try { $raw = Invoke-LintNode @($tmp.Rel) } finally { Remove-Item $tmp.Full -ErrorAction SilentlyContinue }
    try { return $raw | ConvertFrom-Json } catch { Write-Host "    node-Ausgabe: $raw" -ForegroundColor DarkGray }
}
# --- agent.tool_show_list (Listen im Chat) ---
# Logik-Test von 'Render list' (Get-UiRenderLibJs + Get-CardRenderJs, Zeilenart item) gegen erfundene Listen-Karten v1 in
# der Form von core.fn_list_card: Kopfzeile, Gruppen-Summe, Zeile mit Wert/Zusatz/Marke, Escaping, ein Kasten je Gruppe,
# genau ein Eintrag ohne Kasten, 40 lange Zeilen <= 4096 Zeichen und <= 90 Formatierungen, Klartext-Kopie. Kein Telegram, keine DB.
Write-Host ""
Write-Host "agent.tool_show_list (Listen-Renderer):"
$ljs = Get-CoreNodeJs 'agent.tool_show_list' 'Render list'
if ($null -ne $ljs -and $LintNode) {
    $listFixture = @'
const tpl = (value, params) => ({ kind: 'tpl', value, params: params || {} });
const money = (value) => ({ kind: 'money', value, currency: 'EUR' });
const ui = { lang: 'de', locale: 'de-DE', t: { 'core.list.sum': 'zusammen {sum}', 'core.list.details': 'Einzelheiten',
  'core.list.more': 'und {n} weitere', 'h': '{n} Versicherungen', 'g.a': 'Versicherungen', 'g.k': 'Kinder', 'pm': 'im Monat',
  'r.q': 'vierteljährlich', 'f.p': 'Beitrag fehlt', 'q': 'Ergänzen?', 'core.fmt.empty': '—' } };
const row = (name, extra) => Object.assign({ symbol: '🚗', name, value: money(123.9), note: tpl('r.q'), detail: ['Beispiel AG', tpl('g.k')], flag: null, kid: false }, extra || {});
const res = (groups, more, question) => ({ ok: true, v: 1, count: 3, gaps: { total: 1 }, ui,
  card: { headline: tpl('h', { n: 3 }), headline_note: tpl('pm'), groups, more: more || null, question: question || null } });
const run = (r) => (new Function('$', __CODE__))(() => ({ item: { json: { r: JSON.stringify(r) } } })).json;
const out = {};
const a = run(res([
  { key: 'a', label: tpl('g.a'), sum: money(42.3), sum_note: tpl('pm'), count: 2, rows: [ row('Kfz <Test> & Co'), row('Recht', { value: null, note: null, flag: { text: tpl('f.p'), tone: 'warn' } }) ] },
  { key: 'k', label: tpl('g.k'), sum: null, count: 1, kid: true, rows: [ row('Kind', { detail: null }) ] } ]));
const sp = (s) => String(s).replace(/[  ]/g, ' ');   // Intl setzt vor € ein geschuetztes Leerzeichen
Object.assign(out, { html: sp(a.html), gaps: a.gaps, keys: Object.keys(a).sort().join(',') });
out.single = sp(run(res([ { key: 'a', label: null, count: 1, rows: [ row('Einzeln') ] } ])).html);
const big = Array.from({ length: 40 }, (_, i) => row('N'.repeat(100) + i));
const b = run(res([ { key: 'a', label: tpl('g.a'), count: 45, rows: big } ], tpl('core.list.more', { n: 5 }), tpl('q')));
out.bigLen = b.html.length; out.bigHead = b.html.indexOf('<b>3 Versicherungen</b>') === 0;
out.bigTags = (b.html.match(/<(b|i|blockquote)[ >]/g) || []).length;
out.bigHint = /<i>und \d+ weitere<\/i>\n\nErgänzen\?$/.test(b.html);
const fx = JSON.parse(require('fs').readFileSync('tests/fixtures/list_card_v1.json', 'utf8'));   // Vertrags-Beispiel §3.13
out.fixture = run(Object.assign(fx, { ui })).html;
process.stdout.write(JSON.stringify(out));
'@
    $lo = Invoke-NodeFixture $ljs $listFixture
    if ($Verbose -and $lo) { Write-Host "    Liste:`n$($lo.html)`n    Einzeln:`n$($lo.single)" -ForegroundColor DarkGray }
    Check 'Liste: Kopfzeile fett, Note, Gruppe mit „zusammen“ direkt ueber ihren Zeilen' {
        $lo -and $lo.html.StartsWith("<b>3 Versicherungen</b>`n`nim Monat`n`n<b>Versicherungen · zusammen 42,30 € im Monat</b>`n🚗 <b>Kfz &lt;Test&gt; &amp; Co</b> · 123,90 € · vierteljährlich")
    }
    Check 'Liste: fehlender Beitrag als Marke, ohne leeren Wert' { $lo -and $lo.html.Contains("`n🚗 <b>Recht</b> · ⚠️ Beitrag fehlt") }
    Check 'Liste: ein Kasten Einzelheiten je Gruppe, Namen dort nicht fett' {
        $lo -and $lo.html.Contains("<blockquote expandable><b>Einzelheiten</b>`nKfz &lt;Test&gt; &amp; Co: Beispiel AG · Kinder`nRecht: Beispiel AG · Kinder</blockquote>")
    }
    Check 'Liste: Kinder-Gruppe ohne Summe, ohne Kasten bei leeren Einzelheiten' { $lo -and $lo.html.EndsWith("<b>Kinder</b>`n🚗 <b>Kind</b> · 123,90 € · vierteljährlich") }
    Check 'Liste: genau ein Eintrag -> Einzelheiten direkt darunter' { $lo -and $lo.single.EndsWith("🚗 <b>Einzeln</b> · 123,90 € · vierteljährlich`n`nBeispiel AG · Kinder") -and -not $lo.single.Contains('blockquote') }
    Check 'Liste: gaps durchgereicht, keine Zeilen-Kopie fuers Modell' { $lo -and $lo.gaps.total -eq 1 -and $lo.keys -eq 'count,gaps,html' }
    Check 'Liste: 40 lange Zeilen <= 4096 Zeichen, Kopf bleibt, <= 90 Formatierungen' { $lo -and $lo.bigLen -le 4096 -and $lo.bigHead -and $lo.bigTags -le 90 }
    Check 'Liste: Vertrags-Beispiel tests/fixtures/list_card_v1.json rendert (Zeilen, Marke, Kinder-Gruppe)' { $lo -and $lo.fixture.Contains('<b>Kfz Beispiel</b>') -and $lo.fixture.Contains('<b>Rechtsschutz Beispiel</b>') -and $lo.fixture.Contains('<b>Unfall Kind Beispiel</b>') }
    Check 'Liste: zu lang -> Zeilen selbst weggelassen, Hinweis und {n} weitere und die Luecken-Frage bleiben am Ende' { $lo -and $lo.bigHint }
} elseif ($null -ne $ljs) {
    Check 'Liste: node lokal oder Docker verfuegbar' { $false }
}

# --- Knopf-Ausgang (core.sub_mark_tapped) ---
# (a) Logik-Test von 'Build mark' (Text samt Formatierung, Auswahl-Zeile aus dem getippten Knopf, eigene Zeile, plain,
#     Doppeltipp ohne Knoepfe, Fotos (Bild-Karten, Frage mit Bild) ueber die Bildunterschrift, zu lang). (b) Waechter: jeder Tipp-Ast erreicht den einen Ausgang
#     (docs/reference/packages.md *Knopf-Ausgang*); die Gegenprobe beschaedigt eine Kopie des Orchestrators und muss rot werden.
Write-Host ""
Write-Host "core.sub_mark_tapped (Knopf-Ausgang):"
$mjs = Get-CoreNodeJs 'core.sub_mark_tapped' 'Build mark'
if ($null -ne $mjs -and $LintNode) {
    $markFixture = @'
const run = (start, tap) => (new Function('$', __CODE__))((n) => ({ first: () => ({ json: n === 'Tap line' ? { r: (tap === undefined ? { line: 'Abgebrochen <x>' } : tap) } : start }) })).json;
const kb = { inline_keyboard: [ [ { text: 'Übernehmen', callback_data: 'x:ok:1' }, { text: 'Nein', callback_data: 'x:no:1' } ] ] };
const msg = (extra) => JSON.stringify(Object.assign({ message_id: 77, chat: { id: 42 }, text: 'Teil 3 · Topf 💰\nStand heute',
  entities: [ { type: 'bold', offset: 0, length: 16 }, { type: 'italic', offset: 17, length: 11 } ], reply_markup: kb }, extra || {}));
const out = {};
const a = run({ message_json: msg(), data: 'x:no:1', append: '', mode: 'choice' });
Object.assign(out, { a: a.html, adue: a.due, aid: a.message_id, achat: a.chat_id });
out.own = run({ message_json: msg(), data: 'x:ok:1', append: '✅ Bei Bank erledigt', mode: 'choice' }).html;
out.plain = run({ message_json: msg(), data: 'x:ok:1', append: '', mode: 'plain' }).html;
out.noTap = run({ message_json: msg(), data: 'x:ok:1', append: '', mode: 'choice' }, {}).html;
out.tapStr = run({ message_json: msg(), data: 'x:ok:1', append: '', mode: 'choice' }, JSON.stringify({ line: 'Übernommen' })).html;
out.noKb = run({ message_json: msg({ reply_markup: undefined }), data: 'x:ok:1', append: '', mode: 'choice' }).due;
const ph = run({ message_json: JSON.stringify({ message_id: 5, chat: { id: 42 }, caption: 'Bild', reply_markup: kb }), data: 'x:ok:1', append: '', mode: 'choice' });
Object.assign(out, { photo: ph.due, photoHtml: ph.html, photoKind: ph.kind });
const long = run({ message_json: msg({ text: 'Wort '.repeat(1000), entities: [] }), data: 'x:ok:1', append: '', mode: 'choice' }, { line: 'Übernommen' });
Object.assign(out, { longLen: long.html.length, longEnd: long.html.endsWith('…\n\nÜbernommen'), longDue: long.due });
out.broken = run({ message_json: 'kaputt', data: '', append: '', mode: '' }).due;
const qkb = { inline_keyboard: [ [ { text: 'Ja', callback_data: 'q:7:take' }, { text: 'Nein', callback_data: 'q:7:wrong' } ] ] };
const qmsg = (extra) => JSON.stringify(Object.assign({ message_id: 9, chat: { id: 42 }, caption: 'Bild-Frage <1>',
  caption_entities: [ { type: 'bold', offset: 0, length: 4 } ], reply_markup: qkb }, extra || {}));
const qp = run({ message_json: qmsg(), data: 'q:7:take', append: '✓ Betrag geändert', mode: 'choice' });
Object.assign(out, { qp: qp.html, qpKind: qp.kind, qpDue: qp.due, qpId: qp.message_id });
const qpl = run({ message_json: qmsg(), data: 'q:7:take', append: '', mode: 'plain' });
Object.assign(out, { qpPlain: qpl.html, qpPlainDue: qpl.due });
out.qpNoKb = run({ message_json: qmsg({ reply_markup: undefined }), data: 'q:7:take', append: 'x', mode: 'choice' }).due;
out.qpOff = run({ message_json: qmsg(), data: 'cron_off:remind_x', append: 'x', mode: 'choice' }).due;
out.textKind = run({ message_json: msg(), data: 'x:ok:1', append: '', mode: 'choice' }).kind;
const ql = run({ message_json: qmsg({ caption: 'Wort '.repeat(400), caption_entities: [] }), data: 'q:7:take', append: '', mode: 'choice' }, { line: 'Übernommen' });
Object.assign(out, { qlVis: ql.html.replace(/<[^>]+>/g, '').replace(/&(amp|lt|gt|quot);/g, 'x').length, qlEnd: ql.html.endsWith('…\n\nÜbernommen'), qlDue: ql.due });
process.stdout.write(JSON.stringify(out));
'@
    $mo = Invoke-NodeFixture $mjs $markFixture
    if ($Verbose -and $mo) { Write-Host "    Markiert:`n$($mo.a)" -ForegroundColor DarkGray }
    Check 'Markieren: Text samt Formatierung bleibt, darunter die Vergangenheitsform aus Tap line (escapt)' {
        $mo -and $mo.a -eq "<b>Teil 3 · Topf 💰</b>`n<i>Stand heute</i>`n`nAbgebrochen &lt;x&gt;" -and $mo.adue -eq $true -and $mo.aid -eq '77' -and $mo.achat -eq '42'
    }
    Check 'Markieren: eigene Zeile des Handlers geht vor, Tap line auch als JSON-Text lesbar' { $mo -and $mo.own.EndsWith("`n`n✅ Bei Bank erledigt") -and -not $mo.own.Contains('Abgebrochen') -and $mo.tapStr.EndsWith("`n`nÜbernommen") }
    Check 'Markieren: plain und fehlende Vergangenheitsform -> nur Knoepfe weg, keine Zeile' {
        $mo -and $mo.plain -eq "<b>Teil 3 · Topf 💰</b>`n<i>Stand heute</i>" -and $mo.noTap -eq $mo.plain
    }
    Check 'Markieren: ohne Knoepfe (Doppeltipp) oder kaputte Nachricht -> kein Edit' { $mo -and $mo.noKb -eq $false -and $mo.broken -eq $false }
    Check 'Markieren: Bild-Karte (Liste, Kredit) -> Bildunterschrift + Vergangenheitsform, Knoepfe weg' { $mo -and $mo.photo -eq $true -and $mo.photoKind -eq 'caption' -and $mo.photoHtml -eq "Bild`n`nAbgebrochen &lt;x&gt;" }
    Check 'Markieren: zu langer Text <= 4096, gekuerzt, Auswahl bleibt' { $mo -and $mo.longLen -le 4096 -and $mo.longEnd -and $mo.longDue -eq $true }
    Check 'Markieren: Foto einer offenen Frage (q:-Knopf) -> Bildunterschrift samt Formatierung + Zeile, escapt' {
        $mo -and $mo.qp -eq "<b>Bild</b>-Frage &lt;1&gt;`n`n✓ Betrag geändert" -and $mo.qpKind -eq 'caption' -and $mo.qpDue -eq $true -and $mo.qpId -eq '9' -and $mo.textKind -eq 'text'
    }
    Check 'Markieren: q:-Foto plain -> nur Knoepfe weg; ohne Knoepfe (Doppeltipp) -> kein Edit; Abschalten am Frage-Foto -> markiert' { $mo -and $mo.qpPlain -eq '<b>Bild</b>-Frage &lt;1&gt;' -and $mo.qpPlainDue -eq $true -and $mo.qpNoKb -eq $false -and $mo.qpOff -eq $true }
    Check 'Markieren: zu lange Bildunterschrift <= 1024 sichtbare Zeichen, gekuerzt, Auswahl bleibt' { $mo -and $mo.qlVis -le 1024 -and $mo.qlEnd -and $mo.qlDue -eq $true }
} elseif ($null -ne $mjs) {
    Check 'Markieren: node lokal oder Docker verfuegbar' { $false }
}

# Waechter: liefert die Verstoesse eines Orchestrator-Graphen gegen den Knopf-Ausgang (leer = ok).
#   1. jede Quittung (answerCallbackQuery) hinter einem festen Arm von 'Callback action' fuehrt direkt auch zu einem Mark-Knoten;
#   2. 'Dispatch callback' fuehrt ueber ein IF (true-Ausgang) zu einem Mark-Knoten;
#   3. jede Quittung liegt hinter 'Callback action'/'Dispatch callback' (ein Tipp-Weg daneben haette keinen Ausgang); ausgenommen
#      die zwei Quittungen ohne Wahl (fremder Absender, Gruppe). Die Rueckwaerts-Suche endet an 'Trigger normalize' (sonst fuehrte
#      die Wiederhol-Schleife Replay update -> Trigger normalize jeden Weg zu Dispatch callback) und an 'Dispatch callback';
#   4. jeder Ausgang von 'Learn action' hat ein Ziel (sonst dreht der Knopf).
# Mark-Knoten = executeWorkflow auf core.sub_mark_tapped mit Namen 'Mark tapped*' (New-MarkTappedCallNode).
function Get-TapExitViolation($Wf) {
    $v = @()
    $byName = @{}; foreach ($n in $Wf.nodes) { $byName[$n.name] = $n }
    $isMark = { param($nm) $n = $byName[$nm]; $n -and "$($n.type)" -eq 'n8n-nodes-base.executeWorkflow' -and "$($n.name)".StartsWith('Mark tapped') -and "$($n.parameters.workflowId.cachedResultName)" -eq 'core.sub_mark_tapped' }
    $outs = { param($nm) $c = $Wf.connections.PSObject.Properties[$nm]; if ($c) { ,@($c.Value.main) } else { ,@() } }   # Komma: Ausgaenge nicht ausrollen
    $dOk = $false
    $dm = & $outs 'Dispatch callback'
    if ($dm.Count -gt 0) {
        foreach ($t in @($dm[0])) {
            if (-not $t) { continue }
            $tt = & $outs $t.node
            if ($tt.Count -gt 0 -and (@($tt[0]) | Where-Object { $_ -and (& $isMark $_.node) })) { $dOk = $true }
        }
    }
    if (-not $dOk) { $v += "Dispatch callback ohne IF -> Mark-Knoten" }
    $lo = & $outs 'Learn action'
    for ($i = 0; $i -lt $lo.Count; $i++) { if (-not @($lo[$i] | Where-Object { $_ })) { $v += "Learn action [$i] ohne Ziel" } }
    $pred = @{}
    foreach ($p in $Wf.connections.PSObject.Properties) {
        foreach ($out in @($p.Value.main)) { foreach ($t in @($out)) { if ($t) { if (-not $pred[$t.node]) { $pred[$t.node] = @() }; $pred[$t.node] += $p.Name } } }
    }
    $noChoice = @('Discard non-owner callback', 'Answer group tap')
    foreach ($n in $Wf.nodes) {
        if ("$($n.type)" -ne 'n8n-nodes-base.telegram' -or "$($n.parameters.resource)" -ne 'callback' -or $noChoice -contains $n.name) { continue }
        $seen = @{}; $stack = [System.Collections.Stack]::new(); $stack.Push($n.name); $fixed = $false; $disp = $false
        while ($stack.Count -gt 0) {
            $cur = $stack.Pop(); if ($seen[$cur]) { continue }; $seen[$cur] = $true
            if ($cur -eq 'Callback action') { $fixed = $true; continue }
            if ($cur -eq 'Dispatch callback') { $disp = $true; continue }
            if ($cur -eq 'Trigger normalize') { continue }
            foreach ($pp in @($pred[$cur])) { if ($pp) { $stack.Push($pp) } }
        }
        $mo = & $outs $n.name
        if ($fixed -and -not ($mo.Count -gt 0 -and (@($mo[0]) | Where-Object { $_ -and (& $isMark $_.node) }))) { $v += "Quittung '$($n.name)' hinter festem Arm ohne Mark-Knoten" }
        if (-not $fixed -and -not $disp) { $v += "Quittung '$($n.name)' liegt neben dem Knopf-Ausgang" }
    }
    return ,$v
}
$orchWfPath = Resolve-WfPath 'agent.orchestrator.main_route'
if ($orchWfPath) {
    $ow = [System.IO.File]::ReadAllText($orchWfPath, $Utf8NoBom) | ConvertFrom-Json
    $ov = Get-TapExitViolation $ow
    if ($ov.Count) { $ov | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray } }
    Check 'Knopf-Ausgang: jeder Tipp-Ast des Orchestrators erreicht core.sub_mark_tapped' { $ov.Count -eq 0 }
    # Gegenprobe auf beschaedigten Kopien: Quittung eines festen Arms ohne Mark, Dispatch ohne Mark, Quittung ohne Vorgaenger,
    # Quittung direkt am Eingang (Update type) - je muss die passende Regel anschlagen.
    $copy = { $ow | ConvertTo-Json -Depth 60 | ConvertFrom-Json }
    $g1 = & $copy; $g1.connections.'Answer confirm'.main[0] = @(@($g1.connections.'Answer confirm'.main[0]) | Where-Object { -not "$($_.node)".StartsWith('Mark tapped') })
    $g2 = & $copy; foreach ($p in $g2.connections.PSObject.Properties) { foreach ($o in @($p.Value.main)) { foreach ($t in @($o)) { if ($t -and "$($t.node)" -eq 'Mark tapped (dispatched)') { $t.node = 'Note for owner' } } } }
    $stray = { param($g, $nm) $g.nodes += [pscustomobject]@{ name = $nm; type = 'n8n-nodes-base.telegram'; parameters = [pscustomobject]@{ resource = 'callback' } } }
    $g3 = & $copy; & $stray $g3 'Answer stray'
    $g4 = & $copy; & $stray $g4 'Answer beside'; $g4.connections.'Update type'.main[0] = @(@($g4.connections.'Update type'.main[0]) + [pscustomobject]@{ node = 'Answer beside'; type = 'main'; index = 0 })
    Check 'Knopf-Ausgang Gegenprobe: fester Arm ohne Mark, Dispatch ohne Mark, Quittung daneben bzw. am Eingang -> je rot' {
        ((Get-TapExitViolation $g1) -match "'Answer confirm' hinter festem Arm") -and ((Get-TapExitViolation $g2) -match 'Dispatch callback') -and
        ((Get-TapExitViolation $g3) -match 'Answer stray') -and ((Get-TapExitViolation $g4) -match 'Answer beside')
    }
}

# Derselbe Waechter fuer den Dienst kern: Verstoesse der Quellen (Get-KernSources von core; leer = ok).
#   1. jeder feste Arm (FIXED) ruft .mark(, ebenso registryTap in dispatch.ts;
#   2. auf jede Quittung (.ack( bzw. .answerCallback() in callbacks/ folgt .mark( vor dem naechsten return; ausgenommen der fremde Absender
#      (handleCallback) und die Definition von ack (makeTap);
#   3. Quittungen und Aenderungen an gesendeten Nachrichten gibt es nur in den Dateien der zwei Listen.
$kernAnswerFiles = 'ingress/callbacks/dispatch.ts', 'ingress/callbacks/fixed.ts', 'ingress/callbacks/onboarding.ts', 'tap.ts', 'ingress/ingress.ts', 'ingress/poll.ts'   # tap = Bestaetigungskarte (markiert park.ts), ingress und poll = Tipp in einer Gruppe
$kernEditFiles = 'ingress/callbacks/mark.ts', 'park.ts', 'ingress/due_prompt.ts'   # Ausgang, Ausgang der Bestaetigungskarte, veraltete Karten
function Get-KernTapExitViolation($Files) {
    $v = @(); $blocks = @{}; $arms = @()
    foreach ($f in $Files) {
        $rel = $f.Rel -replace '^provisioning/kern/src/', ''; $mask = Get-TsMask $f.Text
        if ($mask -cmatch '\.answerCallback\b|\.ack\(' -and $kernAnswerFiles -cnotcontains $rel) { $v += "$($f.Rel): Quittung liegt neben dem Knopf-Ausgang" }
        if ($mask -cmatch '\.edit(Text|Caption|Buttons)\b' -and $kernEditFiles -cnotcontains $rel) { $v += "$($f.Rel): aendert eine gesendete Nachricht neben dem Knopf-Ausgang" }
        if ($rel -cnotmatch '^ingress/callbacks/(dispatch|fixed|onboarding)\.ts$') { continue }
        foreach ($b in ($mask -split '(?m)^(?=(?:export )?(?:async function|function|const) \w)')) {
            $name = [regex]::Match($b, '^(?:export )?(?:async function|function|const) (\w+)').Groups[1].Value; $blocks[$name] = $b
            if ($name -cin 'handleCallback', 'makeTap') { continue }
            foreach ($a in [regex]::Matches($b, '\.(?:ack|answerCallback)\(')) {
                if (($b.Substring($a.Index) -split '\breturn\b', 2)[0] -cnotmatch '\.mark\(') { $v += "$rel, ${name}: Quittung ohne Markieren" }
            }
        }
        if ($rel -clike '*/fixed.ts') { $arms = @(Get-KernFixedArms $f.Text) }
    }
    if (-not $arms.Count) { $v += 'callbacks/fixed.ts: keine festen Arme gefunden' }
    foreach ($a in $arms) { if ("$($blocks[$a.Fn])" -cnotmatch '\.mark\(') { $v += "fester Arm '$($a.Prefix)' ohne Markieren" } }
    if ("$($blocks['registryTap'])" -cnotmatch '\.mark\(') { $v += 'registryTap ohne Markieren' }
    return ,$v
}
if ($kernCore.Count) {
    $kv = Get-KernTapExitViolation $kernCore
    $kv | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
    Check 'Knopf-Ausgang im Dienst: jeder Tipp-Weg markiert, Quittungen und Aenderungen nur an ihrem Ort' { $kv.Count -eq 0 }
}
# Gegenprobe an erfundenen Quellen: sauber still, sonst je genau ein Verstoss.
$kFixed = "const X = [['nein', 1]];`nasync function ok(t) {`n  await t.ack('');`n  await t.mark('choice');`n}`nconst sw = (on) => async (t) => {`n  if (!on) { await t.ack('x'); await t.mark('plain'); return; }`n  await t.mark('choice');`n};`nexport const FIXED = new Map([`n  ['zza', ok], ['zzb', sw(true)],`n]);"
$kDispatch = "export async function handleCallback(c, d) {`n  await d.tg.answerCallback(c.id);`n  return undefined;`n}`nconst ROUTES = [];`nasync function registryTap(t) {`n  await t.ack('');`n  if (t.x) await t.mark('choice');`n  return undefined;`n}"
$kRun = { param($Fix, $Dis, $Extra, $ExtraText) (Get-KernTapExitViolation @(@{ Rel = 'provisioning/kern/src/ingress/callbacks/fixed.ts'; Text = $Fix }, @{ Rel = 'provisioning/kern/src/ingress/callbacks/dispatch.ts'; Text = $Dis }, @{ Rel = $Extra; Text = $ExtraText })) -join ' | ' }
$kGot = @(
    (& $kRun $kFixed $kDispatch 'provisioning/kern/src/ingress/callbacks/mark.ts' 'd.tg.editText(1);')
    (& $kRun $kFixed.Replace("await t.mark('plain'); ", '') $kDispatch 'x.ts' '')
    (& $kRun $kFixed.Replace("['zzb', sw(true)]", "['zzb', sw(true)], ['zzc', async (t) => {}]") $kDispatch 'x.ts' '')
    (& $kRun $kFixed ($kDispatch -replace "if \(t\.x\) await t\.mark\('choice'\);", '') 'x.ts' '')
    (& $kRun $kFixed $kDispatch 'packages/core/kern/tools/x.ts' 'ctx.tg.answerCallback(id);')   # lint-ignore: erfundener Pfad
    (& $kRun $kFixed $kDispatch 'provisioning/kern/src/ingress/callbacks/handoff.ts' "await t.ack('');")
    (& $kRun $kFixed $kDispatch 'provisioning/kern/src/ingress/help.ts' 'd.tg.editCaption(1);')) -join "`n"
$kWant = @(
    ''
    'ingress/callbacks/fixed.ts, sw: Quittung ohne Markieren'
    "fester Arm 'zzc' ohne Markieren"
    'ingress/callbacks/dispatch.ts, registryTap: Quittung ohne Markieren | registryTap ohne Markieren'
    'packages/core/kern/tools/x.ts: Quittung liegt neben dem Knopf-Ausgang'   # lint-ignore: erfundener Pfad
    'provisioning/kern/src/ingress/callbacks/handoff.ts: Quittung liegt neben dem Knopf-Ausgang'
    'provisioning/kern/src/ingress/help.ts: aendert eine gesendete Nachricht neben dem Knopf-Ausgang') -join "`n"
if ($kGot -cne $kWant) { Write-Host "    $kGot" -ForegroundColor DarkGray }
Check 'Knopf-Ausgang im Dienst Gegenprobe: fehlendes Markieren, unlesbarer Arm, Quittung und Aenderung daneben -> je rot' { $kGot -ceq $kWant }

# editMessageText ist der Ausgang selbst: ausserhalb von core.sub_mark_tapped nur das Neu-Zeichnen veralteter Karten ohne Tipp.
# Quittungen (answerCallbackQuery) gibt es nur im Orchestrator, dort bewacht oben.
$editAllow = Get-LintAllowNames 'workflow_lint' 'editAllow'
$editBad = @(); $answerBad = @()
foreach ($wfF in (Get-AllWfFiles)) {
    $w = $null; try { $w = [System.IO.File]::ReadAllText($wfF.FullName, $Utf8NoBom) | ConvertFrom-Json } catch { continue }
    foreach ($n in @($w.nodes)) {
        if ("$($n.type)" -ne 'n8n-nodes-base.telegram') { continue }
        if ("$($n.parameters.operation)" -eq 'editMessageText' -and $editAllow -notcontains "$($w.name)|$($n.name)") { $editBad += "$($w.name): $($n.name)" }
        if ("$($n.parameters.resource)" -eq 'callback' -and "$($w.name)" -ne 'agent.orchestrator.main_route') { $answerBad += "$($w.name): $($n.name)" }
    }
}
foreach ($b in $editBad + $answerBad) { Write-Host "    $b" -ForegroundColor DarkGray }
Check 'Knopf-Ausgang: editMessageText nur im Ausgang (bzw. veraltete Karten), Quittungen nur im Orchestrator' { $editBad.Count -eq 0 -and $answerBad.Count -eq 0 }

# Warte-Karten (sendAndWait und Wait mit Weck-Adresse): jede erreicht nach dem Tipp ihren Knopf-Ausgang 'Mark tapped (<Karte>)'
# (New-MarkWaitCardNode, New-HitlCardWait).
function Get-WaitCardViolation($Wf) {
    $v = @(); $byName = @{}; foreach ($n in $Wf.nodes) { $byName[$n.name] = $n }
    foreach ($n in $Wf.nodes) {
        $isWait = $n.type -eq 'n8n-nodes-base.wait' -and "$($n.parameters.resume)" -in @('webhook', 'form')
        if ("$($n.parameters.operation)" -ne 'sendAndWait' -and -not $isWait) { continue }
        $want = "Mark tapped ($($isWait ? ($n.name -replace '^Wait \((.+)\)$', '$1') : $n.name))"; $seen = @{}; $q = [System.Collections.Queue]::new(); $q.Enqueue($n.name); $hit = $false
        while ($q.Count -and -not $hit) {
            $cur = $q.Dequeue(); if ($seen[$cur]) { continue }; $seen[$cur] = $true
            $c = $Wf.connections.PSObject.Properties[$cur]; if (-not $c) { continue }
            foreach ($o in @($c.Value.main)) { foreach ($t in @($o)) { if (-not $t) { continue }
                if ($t.node -eq $want -and "$($byName[$want].parameters.workflowId.cachedResultName)" -eq 'core.sub_mark_tapped') { $hit = $true } else { $q.Enqueue($t.node) } } }
        }
        if (-not $hit) { $v += "$($Wf.name): Warte-Karte '$($n.name)' ohne '$want'" }
    }
    return ,$v
}
$waitBad = @(); $gateWf = $null
foreach ($wfF in (Get-AllWfFiles)) {
    $w = $null; try { $w = [System.IO.File]::ReadAllText($wfF.FullName, $Utf8NoBom) | ConvertFrom-Json } catch { continue }
    $waitBad += Get-WaitCardViolation $w
    if ("$($w.name)" -eq 'agent.tool_human_approval') { $gateWf = $w }
}
foreach ($b in $waitBad) { Write-Host "    $b" -ForegroundColor DarkGray }
Check 'Knopf-Ausgang: jede Warte-Karte (sendAndWait) erreicht nach dem Tipp core.sub_mark_tapped' { $waitBad.Count -eq 0 }
if ($gateWf) {
    $g5 = $gateWf | ConvertTo-Json -Depth 60 | ConvertFrom-Json
    foreach ($p in $g5.connections.PSObject.Properties) { foreach ($o in @($p.Value.main)) { foreach ($t in @($o)) { if ($t -and "$($t.node)" -eq 'Mark tapped (Owner approval)') { $t.node = 'Return owner' } } } }
    Check 'Knopf-Ausgang Gegenprobe: Bestaetigungskarte ohne Ausgang -> rot' { (Get-WaitCardViolation $g5) -match "'Wait \(Owner approval\)' ohne" }
}
