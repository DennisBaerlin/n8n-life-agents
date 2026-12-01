#Requires -Version 7.6
# card_preview.ps1 -- Vorher/Nachher der Bild-Karten mit erfundenen Werten: links die Text-Liste aus dem jsCode des Knotens
# 'Render list' im gebauten Workflow agent.tool_show_list, rechts dieselbe Liste so, wie sie im Chat ankommt (pictureMessages aus
# list_picture.js + Bild-Maler: Ankuendigung, Bilder, die eine Zeile darunter, Knoepfe), hell und dunkel; am Ende die Hinweise
# des Knopf-Wegs. Die Listen kommen ueber den echten Weg core.fn_list_card aus der Test-DB (erfundener Haushalt
# tests/util/util_app_household.sql, Testchat = Owner, alles in einer Transaktion mit ROLLBACK); dazu erfundene Versicherungen
# und der Fall „lange Liste“ (dieselben Dauerauftraege ohne Einnahmen und Umbuchungen). Kredit („laeuft aus“, Vorlage progress) aus
# packages/core/build/cards/examples/, solange keine DB-Funktion den Auslauf liefert.
# Die Test-DB hat keinen Textkatalog: die Texte (ui) kommen aus packages/*/locales/<lang>.json, in derselben Form wie
# agent.fn_ui_texts_for sie liefert. Ergebnis: .local/ui_review/cards/vergleich.html (Bilder eingebettet; Seitenrumpf ohne
# html/head/body, Form einer privaten Artefakt-Seite fuers Handy) und die PNG daneben (fuer ui-review).
# Voraussetzungen: Docker; Test-DB laeuft (scripts/db_test.ps1 bzw. bootstrap_test_db.ps1, eigene $env:DBTEST_CONTAINER/
# $env:DBTEST_PG_PORT); psql wie db_apply.ps1; gebauter Workflow (packages/core/workflows/*-agent.tool_show_list.json).
#   .\scripts\dev\card_preview.ps1 [-Lang de]
# Exit-Code 0 = Seite geschrieben; Fehler brechen per throw ab.
param([string]$Lang = 'de')
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
. (Join-Path $RepoRoot 'scripts/build/lib/build_helpers.ps1')

$outDir = Join-Path $RepoRoot '.local/ui_review/cards'
if (Test-Path $outDir) { Remove-Item $outDir -Recurse -Force }
New-Item -ItemType Directory -Path $outDir | Out-Null
$gen = Join-Path ([System.IO.Path]::GetTempPath()) ('lifeagents_cardprev_' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path (Join-Path $gen 'out') | Out-Null

# --- 1) Listen ueber core.fn_list_card ---------------------------------------------------------------------------------
$manifest = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages/finance/manifest.json'), $Utf8NoBom) | ConvertFrom-Json
$lists = @($manifest.chat_lists.PSObject.Properties | Where-Object { $_.Name -notlike '_*' } | ForEach-Object { [pscustomobject]@{ Key = $_.Name; Fn = $_.Value.handler_fn } })
$household = (Join-Path $RepoRoot 'tests/util/util_app_household.sql').Replace('\', '/')
$registry = ($lists | ForEach-Object { "('$($_.Key)', 'finance', '$($_.Fn)')" }) -join ', '
$keys = ($lists | ForEach-Object { "'$($_.Key)'" }) -join ', '
$sql = @"
\set ON_ERROR_STOP 1
BEGIN;
\i $household
INSERT INTO core.package_registry (package, version, status) VALUES ('finance', '0.1.0', 'active')
  ON CONFLICT (package) DO UPDATE SET status = 'active';
INSERT INTO core.chat_lists (list_key, package, handler_fn) VALUES $registry ON CONFLICT DO NOTHING;
INSERT INTO agent.core_contexts (name, description, agent_name, load_strategy, content, metadata)
VALUES ('family', 'card preview', NULL, 'lazy', E'## fam', jsonb_build_object('managed_by', 'agent', 'facts', jsonb_build_object('persons',
  jsonb_build_array(
    jsonb_build_object('person_id', 'fxh_jonas', 'first_name', 'Jonas', 'last_name', 'Beispiel', 'role', 'owner',
                       'birth_date', '1985-01-01', 'telegram_user_id', 111, 'language', '$Lang', 'as_of', '2026-11-01'),
    jsonb_build_object('person_id', 'fxh_mira', 'first_name', 'Mira', 'last_name', 'Beispiel', 'role', 'partner', 'birth_date', '1986-01-01', 'as_of', '2026-11-01'),
    jsonb_build_object('person_id', 'fxh_lea', 'first_name', 'Lea', 'last_name', 'Beispiel', 'role', 'child', 'birth_date', '2012-01-01', 'as_of', '2026-11-01'),
    jsonb_build_object('person_id', 'fxh_tom', 'first_name', 'Tom', 'last_name', 'Beispiel', 'role', 'child', 'birth_date', '2015-01-01', 'as_of', '2026-11-01')))))
ON CONFLICT (name) DO UPDATE SET metadata = excluded.metadata, content = excluded.content;
SELECT 'LIST' || chr(9) || k || chr(9) || core.fn_list_card(jsonb_build_object('list', k, 'package', 'finance', 'chat_id', 'test_preview'))::text
  FROM unnest(ARRAY[$keys]) k WHERE k <> 'insurances';
-- Fall „lange Liste“: ohne Einnahmen und Umbuchungen bleiben 21 Dauerauftraege in 3 Gruppen (4 Bilder statt Text-Liste)
UPDATE finance.recurring_payments SET valid_to = core.fn_today()
 WHERE name IN ('Gehalt Jonas', 'Erstattung Krankenkasse', 'Haushaltsgeld', 'Übertrag Broker-Cash');
SELECT 'LIST' || chr(9) || 'recurring_long' || chr(9) || core.fn_list_card(jsonb_build_object('list', 'recurring', 'package', 'finance', 'chat_id', 'test_preview'))::text;
-- Versicherungen und Vorsorge (der Test-Haushalt hat keine): erfunden, ueber die echten Schreib-Funktionen
DO `$`$
DECLARE v_acc int := (SELECT id FROM finance.accounts WHERE name = 'Gemeinschaftskonto'); t date := core.fn_today();
BEGIN
  PERFORM finance.fn_create_insurance(jsonb_build_object('name', 'Kfz Jonas', 'insurance_company', 'Lindenversicherung', 'insurance_type', 'vehicle',
            'premium_amount', 123.90, 'schedule_interval', 3, 'schedule_unit', 'month', 'first_payment_date', (t + 10)::text, 'debit_account_id', v_acc, 'policyholder_person_id', 'fxh_jonas'));
  PERFORM finance.fn_create_insurance(jsonb_build_object('name', 'Berufsunfähigkeit Mira', 'insurance_company', 'Eichenversicherung', 'insurance_type', 'disability',
            'premium_amount', 84, 'schedule_unit', 'month', 'first_payment_date', (t + 5)::text, 'debit_account_id', v_acc, 'policyholder_person_id', 'fxh_mira'));
  PERFORM finance.fn_create_insurance(jsonb_build_object('name', 'Haftpflicht', 'insurance_company', 'Birkenversicherung', 'insurance_type', 'liability',
            'premium_amount', 64.80, 'schedule_interval', 12, 'schedule_unit', 'month', 'first_payment_date', (t + 40)::text, 'debit_account_id', v_acc));
  PERFORM finance.fn_create_insurance(jsonb_build_object('name', 'Rechtsschutz', 'insurance_company', 'Lindenversicherung', 'insurance_type', 'legal'));
  PERFORM finance.fn_create_insurance(jsonb_build_object('name', 'Unfall Lea', 'insurance_company', 'Eichenversicherung', 'insurance_type', 'accident',
            'premium_amount', 6.50, 'schedule_unit', 'month', 'first_payment_date', (t + 3)::text, 'debit_account_id', v_acc, 'policyholder_person_id', 'fxh_lea'));
  INSERT INTO finance.pension (name, pension_type, provider, owner_person_id) VALUES ('Riester-Rente Mira', 'riester', 'Testbroker', 'fxh_mira');
  INSERT INTO finance.pension (name, pension_type, owner_person_id) VALUES ('Gesetzliche Rente Jonas', 'statutory', 'fxh_jonas');
END `$`$;
SELECT 'LIST' || chr(9) || 'insurances' || chr(9) || core.fn_list_card(jsonb_build_object('list', 'insurances', 'package', 'finance', 'chat_id', 'test_preview'))::text;
ROLLBACK;
"@
$sqlFile = Join-Path $gen 'lists.sql'
[System.IO.File]::WriteAllText($sqlFile, $sql, $Utf8NoBom)
if (-not (Get-Command psql -ErrorAction SilentlyContinue)) { $env:PATH = "C:\Program Files\PostgreSQL\17\bin;$env:PATH" }
$env:PGHOST = '127.0.0.1'; $env:PGPORT = if ($env:DBTEST_PG_PORT) { $env:DBTEST_PG_PORT } else { '55432' }
$env:PGUSER = 'postgres'; $env:PGDATABASE = 'lifeagents_dbtest'
$prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
$errFile = Join-Path $gen 'psql.err'
$raw = & psql --no-psqlrc -q -At -f $sqlFile 2>$errFile
$code = $LASTEXITCODE
$ErrorActionPreference = $prev
if ($code -ne 0) {
    $err = (Get-Content $errFile | Where-Object { $_ -match 'ERROR' } | Select-Object -First 2) -join ' '
    Remove-Item $gen -Recurse -Force -ErrorAction SilentlyContinue
    throw "psql scheiterte (Exit $code, Test-DB auf Port $($env:PGPORT)): $err"
}
$listJson = [ordered]@{}
foreach ($line in $raw) { if ($line -like "LIST`t*") { $p = $line -split "`t", 3; $listJson[$p[1]] = $p[2] } }
if ($listJson.Count -ne $lists.Count + 1) { throw "nur $($listJson.Count) von $($lists.Count + 1) Listen gelesen" }
$lj = '{' + (($listJson.Keys | ForEach-Object { '"' + $_ + '":' + $listJson[$_] }) -join ',') + '}'
[System.IO.File]::WriteAllText((Join-Path $gen 'lists.json'), $lj, $Utf8NoBom)

# --- 2) Texte, Renderer-Code, Formatier-Bibliothek ---------------------------------------------------------------------
$t = [ordered]@{}
foreach ($pkg in 'core', 'finance') {
    $loc = [System.IO.File]::ReadAllText((Join-Path $RepoRoot "packages\$pkg\locales\$Lang.json"), $Utf8NoBom) | ConvertFrom-Json
    foreach ($p in $loc.PSObject.Properties) { $t[$p.Name] = $p.Value }
}
$locale = @{ de = 'de-DE'; en = 'en-GB'; ko = 'ko-KR' }[$Lang]
[System.IO.File]::WriteAllText((Join-Path $gen 'ui.json'), (ConvertTo-Json ([ordered]@{ lang = $Lang; locale = $locale; t = $t }) -Depth 4 -Compress), $Utf8NoBom)
$wf = Get-ChildItem (Join-Path $RepoRoot 'packages/core/workflows') -Filter '*-agent.tool_show_list.json' | Select-Object -First 1
$wfObj = [System.IO.File]::ReadAllText($wf.FullName, $Utf8NoBom) | ConvertFrom-Json
[System.IO.File]::WriteAllText((Join-Path $gen 'render_list.js'), ($wfObj.nodes | Where-Object { $_.name -eq 'Render list' } | Select-Object -First 1).parameters.jsCode, $Utf8NoBom)
[System.IO.File]::WriteAllText((Join-Path $gen 'ui_render.js'), (Get-UiRenderLibJs), $Utf8NoBom)

# --- 3) Malen im Wegwerf-Container (ohne Netz) -------------------------------------------------------------------------
$js = @'
import fs from 'node:fs';
import { createPainter } from '/repo/provisioning/card_renderer/painter.mjs';
const lib = fs.readFileSync('/gen/ui_render.js', 'utf8') + '\n' + fs.readFileSync('/repo/packages/core/build/cards/list_picture.js', 'utf8');
const { uiRender, listPicture, pickPictures, pictureMessages } = new Function(lib + '\nreturn { uiRender, listPicture, pickPictures, pictureMessages };')();
const renderList = fs.readFileSync('/gen/render_list.js', 'utf8');
const ui = JSON.parse(fs.readFileSync('/gen/ui.json', 'utf8'));
const lists = JSON.parse(fs.readFileSync('/gen/lists.json', 'utf8'));
const painter = await createPainter({ templatesDir: '/repo/packages/core/build/cards' });
const U = uiRender(ui);
const out = [];
for (const [key, res] of Object.entries(lists)) {
  res.ui = ui;
  const text = (new Function('$', renderList))(() => ({ item: { json: { r: JSON.stringify(res) } } })).json.html;
  const entry = { key, count: res.count, text, images: { light: [], dark: [] }, note: null };
  const pic = listPicture(res, U, { maxImages: 4 });
  if (pic.text) entry.note = 'Text-Liste (' + pic.text + ')';
  else for (const theme of ['light', 'dark']) {
    const pick = await pickPictures(pic.candidates, async (spec) => {
      try { const o = await painter.render(Object.assign({ theme, lang: ui.lang }, spec)); return { ok: true, png: o.png, h: o.height }; }
      catch (e) { return { ok: false, reason: e.reason }; }
    });
    if (!pick.images) { entry.note = 'Text-Liste (' + pick.text + ')'; break; }
    pick.images.forEach((im, i) => { const f = key + '-' + theme + '-' + (i + 1) + '.png'; fs.writeFileSync('/gen/out/' + f, im.png); entry.images[theme].push({ f, h: im.h }); });
  }
  // Texte der Chat-Nachrichten aus derselben Funktion wie im Werkzeug (Bilder ohne Inhalt, nur die Texte zaehlen hier)
  if (!entry.note) {
    const m = await pictureMessages(res, U, { maxImages: 4, budgetMs: 600000, stepMs: 600000, pkg: 'finance', list: key.replace(/_long$/, '') },
      async (spec) => { try { await painter.render(Object.assign({ theme: 'light', lang: ui.lang }, spec)); return { ok: true, png: '' }; } catch (e) { return { ok: false, reason: e.reason }; } });
    entry.announce = m.announce || null;
    entry.captions = (m.photos || []).map((ph) => ({ text: ph.text, button: ph.button ? ph.button.text : '' }));
  }
  out.push(entry);
}
for (const id of ['kredit', 'kredit-schlussrate', 'kredit-en', 'kredit-ko']) {
  const ex = JSON.parse(fs.readFileSync('/repo/packages/core/build/cards/examples/' + id + '.json', 'utf8'));
  const entry = { key: id, example: true, images: { light: [], dark: [] } };
  for (const theme of ['light', 'dark']) {
    const o = await painter.render({ template: ex.template, theme, lang: ex.lang, data: ex.data });
    const f = id + '-' + theme + '.png'; fs.writeFileSync('/gen/out/' + f, o.png); entry.images[theme].push({ f, h: o.height });
  }
  out.push(entry);
}
fs.writeFileSync('/gen/out/preview.json', JSON.stringify(out));
fs.writeFileSync('/gen/out/hints.json', JSON.stringify(['core.list.unavailable', 'core.list.gone', 'core.list.text_refused', 'core.list.text_unavailable', 'core.list.text_empty'].map((k) => ({ k, text: U.t(k) }))));
'@
[System.IO.File]::WriteAllText((Join-Path $gen 'preview.mjs'), $js, $Utf8NoBom)
$compose = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning/compose/compose.yml'), $Utf8NoBom)
$image = [regex]::Match($compose, 'node:24-alpine@sha256:[0-9a-f]{64}').Value
$env:MSYS_NO_PATHCONV = '1'
& docker run --rm --network none -v "${RepoRoot}:/repo:ro" -v "${gen}:/gen" $image node /gen/preview.mjs
if ($LASTEXITCODE -ne 0) { Remove-Item $gen -Recurse -Force -ErrorAction SilentlyContinue; throw "Malen scheiterte (Exit $LASTEXITCODE)" }
Copy-Item (Join-Path $gen 'out/*') $outDir -Force
Remove-Item $gen -Recurse -Force -ErrorAction SilentlyContinue

# --- 4) Vergleichs-Seite ---------------------------------------------------------------------------------------------
$prevData = [System.IO.File]::ReadAllText((Join-Path $outDir 'preview.json'), $Utf8NoBom) | ConvertFrom-Json
$names = @{ accounts = 'Konten'; goals = 'Sparziele'; insurances = 'Versicherungen und Vorsorge'; loans = 'Kredite'; recurring = 'Daueraufträge'
            recurring_long = 'Daueraufträge (ohne Einnahmen und Umbuchungen)'; kredit = 'Kredit läuft aus'; 'kredit-schlussrate' = 'Kredit läuft aus, Schlussrate'; 'kredit-en' = 'Kredit läuft aus (englisch)'; 'kredit-ko' = 'Kredit läuft aus (koreanisch)' }
$enc = { param($s) [System.Net.WebUtility]::HtmlEncode([string]$s) }
$rows = foreach ($e in $prevData) {
    $imgs = foreach ($th in 'light', 'dark') {
        $list = @($e.images.$th)
        if (-not $list.Count) { continue }
        # Bilder eingebettet: die Seite funktioniert auch als einzelne Datei (weitergeleitet, am Handy, statische Vorschau).
        # Je Bild wie im Chat: Bild, darunter die eine Zeile und der Knopf (nur am letzten); davor die Ankuendigung.
        $ann = if ($e.announce) { "<div class=`"bubble`">$(& $enc $e.announce.text)</div><div class=`"btn`">$(& $enc $e.announce.button.text)</div>" } else { '' }
        $i = 0
        "<div class=`"shots $th`">$ann" + (($list | ForEach-Object {
            $b64 = [Convert]::ToBase64String([System.IO.File]::ReadAllBytes((Join-Path $outDir $_.f)))
            $cap = if ($e.captions -and $i -lt @($e.captions).Count) { @($e.captions)[$i] } else { $null }
            $i++
            "<figure class=`"photo`"><img src=`"data:image/png;base64,$b64`" width=`"400`" alt=`"$(& $enc $names[$e.key]) $th`">" +
            $(if ($cap) { "<figcaption>$(& $enc $cap.text)</figcaption>" } else { '' }) + '</figure>' +
            $(if ($cap -and $cap.button) { "<div class=`"btn`">$(& $enc $cap.button)</div>" } else { '' }) }) -join '') + '</div>'
    }
    $left = if ($e.example) { '<p class="hint">Heute gibt es diese Meldung noch nicht. Das Bild entsteht aus Beispiel-Werten, weil die Datenbank-Funktion für den Kredit noch fehlt; Zeile und Knopf darunter kommen mit dem Paket „Kredit läuft aus“.</p>' }
            else { '<div class="bubble">' + ([string]$e.text -replace "`n", '<br>') + '</div>' }
    $note = if ($e.note) { "<p class=`"hint`">$(& $enc $e.note)</p>" } else { '' }
    $count = if ($e.example) { 'Beispiel' } else { "$($e.count) Einträge" }
    @"
<section>
  <h2>$(& $enc $names[$e.key]) <span>$count</span></h2>
  <div class="pair">
    <div class="col"><h3>Heute: Text-Liste</h3>$left</div>
    <div class="col"><h3>Neu: Bild-Karte</h3>$note$($imgs -join '')</div>
  </div>
</section>
"@
}
$page = @"
<title>Bild-Karten Vorher/Nachher</title>
<meta name="claude:viewport-fit-sides" content="cover">
<style>
/* Zwei Spalten je Liste: links der Chat von heute (Sprechblase), rechts das gemalte Bild; auf dem Handy untereinander. */
:root { --bg: #f3f5f7; --surface: #ffffff; --ink: #17212b; --muted: #55636e; --line: #d5dce2; --chat: #e3eedc; --quote: #6b8f5e; }
@media (prefers-color-scheme: dark) { :root:not([data-theme="light"]) { --bg: #12181d; --surface: #1b2329; --ink: #eef3f6; --muted: #a2b1bc; --line: #2f3a42; --chat: #23301f; --quote: #8fb37f; color-scheme: dark } }
:root[data-theme="dark"] { --bg: #12181d; --surface: #1b2329; --ink: #eef3f6; --muted: #a2b1bc; --line: #2f3a42; --chat: #23301f; --quote: #8fb37f; color-scheme: dark }
body { background: var(--bg); color: var(--ink); font: 15px/1.5 system-ui, sans-serif; padding-left: max(16px, env(safe-area-inset-left, 0px)); padding-right: max(16px, env(safe-area-inset-right, 0px)); padding-block: 8px 32px; }
header, section { max-width: 920px; margin: 0 auto; }
h1 { font-size: 22px; margin: 16px 0 8px; text-wrap: balance; } h2 { font-size: 18px; margin: 28px 0 10px; } h2 span { color: var(--muted); font-weight: 400; font-size: 14px; }
h3 { font-size: 12px; color: var(--muted); margin: 0 0 8px; text-transform: uppercase; letter-spacing: .05em; }
.pair { display: flex; gap: 16px; flex-wrap: wrap; } .col { flex: 1 1 340px; min-width: 0; }
.bubble { background: var(--chat); border-radius: 14px; padding: 10px 14px; max-width: 400px; overflow-wrap: anywhere; }
.bubble blockquote { border-left: 3px solid var(--quote); margin: 6px 0; padding: 2px 8px; color: var(--muted); }
.shots img { display: block; max-width: 100%; height: auto; border-radius: 12px 12px 0 0; }
.photo { margin: 0 0 6px; max-width: 400px; background: var(--chat); border-radius: 12px; overflow: hidden; }
.photo figcaption { padding: 6px 12px 8px; overflow-wrap: anywhere; }
.btn { max-width: 400px; text-align: center; background: var(--surface); border: 1px solid var(--line); border-radius: 8px; padding: 6px; margin: 0 0 14px; color: var(--quote); font-weight: 600; }
.shots .bubble { margin-bottom: 6px; }
.shots.dark { display: none; } body.dark-cards .shots.dark { display: block; } body.dark-cards .shots.light { display: none; }
.hint { color: var(--muted); font-size: 14px; max-width: 65ch; }
button { font: inherit; padding: 6px 12px; border-radius: 8px; border: 1px solid var(--line); background: var(--surface); color: var(--ink); cursor: pointer; }
button:focus-visible { outline: 2px solid var(--quote); outline-offset: 2px; }
</style>
<header>
  <h1>Bild-Karten: Vorschau mit erfundenen Werten</h1>
  <p class="hint">Links die Text-Liste, wie der Bot sie heute schickt. Rechts, wie dieselbe Liste neu im Chat ankommt: das Bild, darunter eine Zeile und der Knopf „Als Text zeigen“. Lange Listen kommen mit einer kurzen Ankündigung und je Gruppe einem Bild. Bilder lassen sich nicht weiterleiten oder speichern. Der Knopf oben schaltet zwischen heller und dunkler Karte um.</p>
  <button id="cardtheme" type="button" onclick="document.body.classList.toggle('dark-cards')">Karte hell / dunkel</button>
</header>
$($rows -join "`n")
<section>
  <h2>Hinweise nach einem Knopf-Tipp <span>nur wenn die Text-Liste nicht kommt</span></h2>
  $((([System.IO.File]::ReadAllText((Join-Path $outDir 'hints.json'), $Utf8NoBom) | ConvertFrom-Json) | ForEach-Object { "<div class=`"bubble`" style=`"margin-bottom:8px`">$(& $enc $_.text)</div>" }) -join '')
  <p class="hint">Die ersten beiden: kleine Einblendung oben (Gruppenchat; alter Knopf einer Liste, die es nicht mehr gibt). Die anderen kommen als Nachricht: die Liste darf nicht gezeigt werden, der Versand klappt gerade nicht, oder die Liste ist inzwischen leer.</p>
</section>
"@
[System.IO.File]::WriteAllText((Join-Path $outDir 'vergleich.html'), $page, $Utf8NoBom)
Write-Host "card_preview: $(Join-Path $outDir 'vergleich.html')" -ForegroundColor Green
