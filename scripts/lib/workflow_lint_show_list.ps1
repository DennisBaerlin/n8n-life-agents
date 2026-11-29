# Dot-gesourct von scripts/workflow_lint.ps1 (nutzt dessen Check, Resolve-WfPath, New-LintTmpFile, Invoke-LintNode, $LintNode,
# $Utf8NoBom, $Verbose): Logik-Test des Listen-Renderers agent.tool_show_list.
# --- agent.tool_show_list (Listen im Chat) ---
# Logik-Test von 'Render list' (Get-UiRenderLibJs + Get-CardRenderJs, Zeilenart item) gegen erfundene Listen-Karten v1 in
# der Form von core.fn_list_card: Kopfzeile, Gruppen-Summe, Zeile mit Wert/Zusatz/Marke, Escaping, ein Kasten je Gruppe,
# genau ein Eintrag ohne Kasten, 40 lange Zeilen <= 4096 Zeichen und <= 90 Formatierungen, Klartext-Kopie. Kein Telegram, keine DB.
Write-Host ""
Write-Host "agent.tool_show_list (Listen-Renderer):"
$listPath = Resolve-WfPath 'agent.tool_show_list'
Check 'Workflow-Datei vorhanden' { [bool]$listPath -and (Test-Path $listPath) }
if ($listPath -and (Test-Path $listPath) -and $LintNode) {
    $lw = [System.IO.File]::ReadAllText($listPath, $Utf8NoBom) | ConvertFrom-Json
    $ljs = "$(($lw.nodes | Where-Object { $_.name -eq 'Render list' } | Select-Object -First 1).parameters.jsCode)"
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
Object.assign(out, { html: sp(a.html), mode: a.mode, gaps: a.gaps, keys: Object.keys(a).sort().join(',') });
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
    $tmpL = New-LintTmpFile '.js'
    [System.IO.File]::WriteAllText($tmpL.Full, $listFixture.Replace('__CODE__', ($ljs | ConvertTo-Json -Compress)), $Utf8NoBom)
    $lraw = ''
    try { $lraw = Invoke-LintNode @($tmpL.Rel) } finally { Remove-Item $tmpL.Full -ErrorAction SilentlyContinue }
    $lo = $null; try { $lo = $lraw | ConvertFrom-Json } catch { Write-Host "    node-Ausgabe: $lraw" -ForegroundColor DarkGray }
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
    Check 'Liste: Text-Modus, gaps durchgereicht, keine Zeilen-Kopie fuers Modell' { $lo -and $lo.mode -eq 'text' -and $lo.gaps.total -eq 1 -and $lo.keys -eq 'count,gaps,html,mode' }
    Check 'Liste: 40 lange Zeilen <= 4096 Zeichen, Kopf bleibt, <= 90 Formatierungen' { $lo -and $lo.bigLen -le 4096 -and $lo.bigHead -and $lo.bigTags -le 90 }
    Check 'Liste: Vertrags-Beispiel tests/fixtures/list_card_v1.json rendert (Zeilen, Marke, Kinder-Gruppe)' { $lo -and $lo.fixture.Contains('<b>Kfz Beispiel</b>') -and $lo.fixture.Contains('<b>Rechtsschutz Beispiel</b>') -and $lo.fixture.Contains('<b>Unfall Kind Beispiel</b>') }
    Check 'Liste: zu lang -> Zeilen selbst weggelassen, Hinweis und {n} weitere und die Luecken-Frage bleiben am Ende' { $lo -and $lo.bigHint }
} elseif ($listPath -and -not $LintNode) {
    Check 'Liste: node lokal oder Docker verfuegbar' { $false }
}
