#Requires -Version 7.6
# app_preview.ps1 -- baut die Mini-App-Seite (packages/core/build/app/index.html) ohne Server als eigenstaendige HTML-Seite:
# echter Renderer (ui_render.js daneben), Texte aus dem Katalog (packages/core und packages/finance, locales/de.json), fetch-Stub, der wie
# core.fn_app_screen antwortet (Navigation + Startseite, dann jeder Bildschirm einzeln; eine Aktion acem:<id>:<zeichen>
# ersetzt das Zeichen im Modell und antwortet mit Toast) -- aus dem erfundenen Datenmodell
# scripts/dev/lib/app_preview_data.json (Form der echten Handler-Antworten, alle Zustaende, nie echte Daten; Repo
# oeffentlich). Das Telegram-Skript entfaellt (window.Telegram wird gestubbt). Kein Netz, keine DB, kein Container.
# Verbraucher: per Grep nach app_preview.ps1 (Doku-Bilder, Vorher/Nachher-Vergleich, Freigabe-Bilder, Live-Vorschau im Browser
# der Claude-Desktop-App). Dot-sourcen;
# $RepoRoot muss gesetzt sein. Katalog, Datenmodell und Seite werden bei jedem Aufruf frisch gelesen.
# Die Text-Map (ui.t) entsteht wie in agent.fn_ui_texts_for: jeder {kind:'tpl'}-Key im Dokument + jeder Enum-Wert-Key
# <enum>.<wert> + die Shell-Keys des Dispatchers; ein Key, den der Katalog nicht kennt, bricht ab (Tippfehler im Modell).
#   Get-AppPreviewPage -Scheme light|dark [-Width 390] [-ExpandKids] [-NoTransitions] [-CalmHome] [-Screen <name>] [-FullHeight] [-State <lage>]  -> HTML-String
#     -Width         feste CSS-Breite des body in px (Headless-Chrome-Mindestbreite ~500 px), 0 = natuerlich
#     -ExpandKids    klappt die letzte aufklappbare Zeile der Startseite auf (Kinder-Zeile; zeigt das Aufklappen)
#     -NoTransitions keine CSS-Uebergaenge (deterministische Aufnahme)
#     -CalmHome      Startseite ohne Hinweise, nur das gruene "Alles in Ordnung" (Doku-Bild: der Sollzustand, nicht die Alarme)
#     -Screen        oeffnet diesen Reiter (Name aus screens im Datenmodell) statt der Startseite
#     -FullHeight    Tab-Leiste fliesst am Seitenende statt fixiert (Aufnahme ganzer Bildschirme)
#     -State         Lage, die das Datenmodell nicht traegt, weil sie die ganze Antwort betrifft: refusal (Ablehnungs-Satz),
#                    nothing (keine Bildschirme), single (ein Bildschirm, keine Tab-Leiste), neterror (Abruf scheitert),
#                    empty-section (erster Abschnitt der Startseite ohne Zeilen)
# Dunkel gilt unabhaengig vom Geraet: ohne Telegram-Theme haengen die Flaechen an prefers-color-scheme, auf einem hell
# eingestellten Geraet waere sonst nur der Akzent dunkel. Get-AppPreviewPage ersetzt dafuer die Regel
# '@media (prefers-color-scheme: dark)' der Seite durch '@media all', ohne Farbwerte zu kopieren.

$script:AppPreviewUtf8NoBom = [System.Text.UTF8Encoding]::new($false)
# Shell-Keys wie v_shell in core.fn_app_screen (Titel, Neu laden, Luecke, leer, Summe, Formate) + das ok-Banner (-CalmHome)
$script:AppPreviewShellKeys = @('core.app.title', 'core.app.reload', 'core.app.ask_chat', 'core.app.gap', 'core.app.nothing', 'core.app.sum',
                                'core.app.symbol_for', 'core.app.symbol_change', 'core.app.close',
                                'core.fmt.empty', 'core.fmt.default_suffix', 'core.fmt.yes', 'core.fmt.no', 'core.fmt.removed',
                                'core.app.all_good', 'core.app.error.denied', 'core.app.in_chat', 'core.app.more_one', 'core.app.more',
                                'core.open.toast_coming', 'core.open.toast_failed')

function Get-AppPreviewDataText {
    [System.IO.File]::ReadAllText((Join-Path $PSScriptRoot 'app_preview_data.json'), $script:AppPreviewUtf8NoBom)
}

# Alle Katalog-Keys eines geparsten Dokuments (rekursiv): tpl-Werte und Enum-Wert-Keys
function Get-AppPreviewDocKeys($Node, [System.Collections.Generic.HashSet[string]]$Keys) {
    if ($null -eq $Node) { return }
    if ($Node -is [System.Collections.IList]) { foreach ($x in $Node) { Get-AppPreviewDocKeys $x $Keys }; return }
    if ($Node -is [System.Management.Automation.PSCustomObject]) {
        $kind = $Node.PSObject.Properties['kind']
        if ($kind) {
            if ($kind.Value -eq 'tpl' -and $Node.value -is [string]) { [void]$Keys.Add($Node.value) }
            if ($kind.Value -eq 'enum' -and $Node.enum -is [string] -and $Node.value -is [string]) {
                [void]$Keys.Add($Node.enum + '.' + ([regex]::Replace($Node.value.ToLowerInvariant(), '[^a-z0-9_]+', '_')))
            }
        }
        foreach ($p in $Node.PSObject.Properties) { Get-AppPreviewDocKeys $p.Value $Keys }
    }
}

# Text-Map der Vorschau (eine Adresse: der Katalog) fuer alle Keys des Datenmodells + Shell-Keys
function Get-AppPreviewTexts {
    $cat = @{}
    foreach ($f in 'packages\core\locales\de.json', 'packages\finance\locales\de.json') {
        $j = [System.IO.File]::ReadAllText((Join-Path $RepoRoot $f), $script:AppPreviewUtf8NoBom) | ConvertFrom-Json
        foreach ($p in $j.PSObject.Properties) { $cat[$p.Name] = $p.Value }
    }
    $keys = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($k in $script:AppPreviewShellKeys) { [void]$keys.Add($k) }
    Get-AppPreviewDocKeys (Get-AppPreviewDataText | ConvertFrom-Json) $keys
    $t = [ordered]@{}
    foreach ($k in ($keys | Sort-Object)) {
        if (-not $cat.ContainsKey($k)) { throw "Text-Key fehlt im Katalog: $k (scripts/dev/lib/app_preview_data.json)" }
        $t[$k] = $cat[$k]
    }
    $t
}

# ui-Block wie der Dispatcher: Sprache, Locale, Texte, Datums-Kurzform [heute - 3 Monate, heute + 9 Monate)
function Get-AppPreviewUiJson {
    $ui = [ordered]@{ lang = 'de'; locale = 'de-DE'; t = (Get-AppPreviewTexts)
                      date_short = [ordered]@{ from = (Get-Date).AddMonths(-3).ToString('yyyy-MM-dd'); to = (Get-Date).AddMonths(9).ToString('yyyy-MM-dd') } }
    $ui | ConvertTo-Json -Depth 10 -Compress
}

function Get-AppPreviewPage {
    param([ValidateSet('light', 'dark')][string]$Scheme = 'light', [int]$Width = 0, [switch]$ExpandKids, [switch]$NoTransitions, [switch]$CalmHome,
          [string]$Screen = '', [switch]$FullHeight,
          [ValidateSet('', 'refusal', 'nothing', 'single', 'neterror', 'empty-section')][string]$State = '')
    $ui = Get-AppPreviewUiJson
    $data = Get-AppPreviewDataText
    # Seite wie im Dienst (provisioning/kern/src/app.ts, loadPage) + fetch-Stub statt Server, ohne Telegram-Skript. Hell/Dunkel fest ueber
    # Telegrams colorScheme (data-scheme) statt ueber die Betriebssystem-Einstellung.
    $html = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages\core\build\app\index.html'), $script:AppPreviewUtf8NoBom)
    $renderer = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages\core\build\app\ui_render.js'), $script:AppPreviewUtf8NoBom) -replace '\n\z', ''
    $html = $html.Replace('/*__UI_RENDER_LIB__*/', $renderer)
    $html = [regex]::Replace($html, '<script src="https://telegram\.org/[^"]*"></script>', '')
    if ($Scheme -eq 'dark') {
        if (-not $html.Contains('@media (prefers-color-scheme: dark)')) { throw 'Vorschau: Dunkel-Regel in der Seite nicht gefunden (Get-AppPreviewPage anpassen).' }
        $html = $html.Replace('@media (prefers-color-scheme: dark)', '@media all')
    }
    $css = ''
    # feste Breite: auch die fixierte Tab-Leiste (#tabs: left 0 / right 0 = Fensterbreite) auf die Seitenbreite begrenzen
    if ($Width -gt 0) { $css += "body { width: ${Width}px; } #tabs { right: auto; width: ${Width}px; box-sizing: border-box; } " }
    if ($NoTransitions) { $css += '* { transition: none !important; } ' }
    if ($FullHeight) { $css += '#tabs { position: static; } body.has-tabs { padding-bottom: 12px; } ' }
    $screenIndex = -1
    if ($Screen) {
        $names = @(($data | ConvertFrom-Json).screens | ForEach-Object { $_.screen })
        $screenIndex = [array]::IndexOf($names, $Screen)
        if ($screenIndex -lt 0) { throw "Vorschau: unbekannter Reiter '$Screen' (vorhanden: $($names -join ', '))" }
    }
    $stub = ''
    if ($css) { $stub += "<style>$css</style>" }
    # Antwort-Formen wie core.fn_app_screen: ohne screen {ok, ui, screens, first:{screen, view+banners}}; mit screen
    # {ok, ui, view}; die Startseite traegt die Hinweise, jede andere Seite []; unbekannter Bildschirm -> {ok:false}.
    $stub += "<script>window.Telegram = { WebApp: { colorScheme: '$Scheme', initData: '', openTelegramLink: function () {}, close: function () {}, isVersionAtLeast: function () { return true; } } };" +
             "window.__APP_PREVIEW__ = $data;" +
             "window.__APP_PREVIEW__.ui = $ui;" +
             $(if ($CalmHome) { "window.__APP_PREVIEW__.banners = [{ state: 'ok', icon: 'check', target: null, text: { kind: 'tpl', value: 'core.app.all_good', params: {} } }];" } else { '' }) +
             "(function (D, st) {" +
             "  if (st === 'nothing') D.screens = [];" +
             "  if (st === 'single') D.screens = D.screens.slice(0, 1);" +
             "  if (st === 'empty-section') { var s0 = D.views[D.screens[0].screen].sections[0]; s0.items = []; delete s0.value; }" +
             "})(window.__APP_PREVIEW__, '$State');" +
             "window.fetch = function (url, opts) {" +
             "  var D = window.__APP_PREVIEW__, body = {}, resp;" +
             "  if ('$State' === 'neterror') return Promise.reject(new Error('net'));" +
             "  if ('$State' === 'refusal') return Promise.resolve({ ok: true, json: function () { return Promise.resolve({ ok: false, ui: D.ui, text: { kind: 'tpl', value: 'core.app.error.denied', params: {} } }); } });" +
             "  if (!D.screens.length) return Promise.resolve({ ok: true, json: function () { return Promise.resolve({ ok: true, ui: D.ui, screens: [], bot: D.bot }); } });" +
             "  try { body = JSON.parse((opts && opts.body) || '{}'); } catch (e) { body = {}; }" +
             "  var home = D.screens[0].screen;" +
             "  var withBanners = function (s) { return Object.assign({}, D.views[s], { banners: s === home ? D.banners : [] }); };" +
             "  if (typeof body.action === 'string') { if (body.action.indexOf('open:') === 0) return Promise.resolve({ ok: true, json: function () { return Promise.resolve({ ok: true, close: true, toast: (D.ui.t || {})['core.open.toast_coming'] || '' }); } });" +
             "    var m = body.action.match(/^(acem:[0-9]+):(.+)$/), nm = '';" +
             "    if (m) JSON.stringify(D.views, function (k, v) { if (v && v.kind === 'account' && v.tap === m[1]) { v.symbol = m[2]; nm = v.name; } return v; });" +
             "    resp = m ? { ok: true, toast: m[2] + ' ' + nm } : { ok: false, code: 'malformed' };" +
             "    return Promise.resolve({ ok: true, json: function () { return Promise.resolve(resp); } }); }" +
             "  if (!body.screen) { resp = { ok: true, ui: D.ui, screens: D.screens, bot: D.bot, first: { screen: home, view: withBanners(home) } }; }" +
             "  else if (D.views[body.screen]) { resp = { ok: true, ui: D.ui, view: withBanners(body.screen) }; }" +
             "  else { resp = { ok: false, code: 'unknown_screen' }; }" +
             "  return Promise.resolve({ ok: true, json: function () { return Promise.resolve(resp); } });" +
             "};"
    # Kinder-Zeile = letzter Toggle der Startseite (der Abschnitt Vermoegen der Kinder steht zuletzt)
    if ($ExpandKids) { $stub += "window.addEventListener('load', function () { setTimeout(function () { var t = document.querySelectorAll('.toggle'); if (t.length) t[t.length - 1].click(); }, 200); });" }
    if ($screenIndex -ge 0) { $stub += "window.addEventListener('load', function () { setTimeout(function () { var t = document.querySelectorAll('.tab'); if (t[$screenIndex]) t[$screenIndex].click(); }, 200); });" }
    $stub += '</script>'
    $html.Replace('<main id="app"', "$stub`n<main id=""app""")
}
