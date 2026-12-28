#Requires -Version 7.6
# Definition agent.finance.sub_search_price -> Build-SubSearchPrice. Dot-gesourct von build.ps1.
# Dienst finance:search_price: der Knopf „Neuen Kurs suchen lassen“ startet ihn im Hintergrund (core.sub_run_tapped ueber agent.sub_dispatch_tool).
#   step search: Position ohne Kurs (finance.fn_price_gaps) -> Yahoo-ISIN-Suche (agent.finance.sub_resolve_yahoo_symbol, Plausi-Pflicht) -> kein
#     sicherer Treffer: Websuche nach Boersen-Tickern (core:web_search), dieselbe Sub prueft sie -> Frage oder Hinweis.
#   step applied: der Owner hat den Fund uebernommen (finance.fn_prompt_answer_price_symbol) -> Kurse sofort abrufen, Kurs nennen.
# Was der Treffer bedeutet und was in den Chat geht, entscheidet finance.fn_price_search_result; hier laeuft nur das Netz.
function Build-SubSearchPrice {
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $ResolveYahooSymbolId = Get-RequiredWorkflowId 'agent.finance.sub_resolve_yahoo_symbol' 'Build-SubSearchPrice' -Soft
    $MarketPricesCronId   = Get-RequiredWorkflowId 'agent.finance.cron_refresh_market_prices' 'Build-SubSearchPrice' -Soft
    $webSearchName        = Resolve-CoreServiceAlias 'core:web_search' $CoreServiceMap
    $WebSearchId          = Get-RequiredWorkflowId $webSearchName 'Build-SubSearchPrice'

    $trig = Build-Trigger @('args') @(-880, 0)
    $request = [ordered]@{ parameters = [ordered]@{ jsCode = @'
let a = {};
try { a = JSON.parse(String($('Start').first().json.args || '{}')) || {}; } catch (e) { a = {}; }
return [{ json: { holding_id: String(a.holding_id || ''), step: a.step === 'applied' ? 'applied' : 'search' } }];
'@ }; type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(-660, 0); id = (New-Id); name = 'Read request' }
    $ifApplied = Build-If 'Applied?' @(-440, 0) "={{ `$json.step === 'applied' }}" 'true' 'equals' 'boolean'

    $H = "`$('Read request').first().json.holding_id"
    $G = "(`$('Load gap').first().json.gap || {})"
    $result = {
        param([string]$Name, [array]$Pos, [string]$Step, [string]$CandidateJs)
        Build-Pg $Name $Pos '=SELECT finance.fn_price_search_result($1::jsonb) AS r;' `
            ([ordered]@{ chat_id = "String(`$('Start').first().json.chat_id || '')"; holding_id = $H; step = "'$Step'"; candidate = $CandidateJs })
    }

    # Der Abruf darf scheitern: die Antwort sagt dann, dass noch kein Kurs da ist.
    $refresh = Build-CallWorkflow 'Refresh market prices' @(-220, -240) $MarketPricesCronId 'agent.finance.cron_refresh_market_prices' ([ordered]@{ chat_id = "={{ '' }}" })
    $refresh['alwaysOutputData'] = $true; $refresh['onError'] = 'continueRegularOutput'
    $resApplied = & $result 'Result applied' @(220, -240) 'applied' '({})'

    $load = Build-Pg 'Load gap' @(-220, 0) `
        "=SELECT (SELECT g FROM jsonb_array_elements(d.r->'gaps') g WHERE g->>'holding_id' = (`$1::jsonb)->>'holding_id') AS gap, d.r->'fx' AS fx FROM (SELECT finance.fn_price_gaps() AS r) d;" `
        ([ordered]@{ holding_id = $H })
    $ifGap = Build-If 'Still missing?' @(0, 0) '={{ !!$json.gap }}' 'true' 'equals' 'boolean'

    # Immer ISIN-Suche (provider_symbol leer, auch ein kaputtes Override wird neu gesucht); gewuenschte Waehrung = die der Position.
    # Plausi-Referenzen = letzter Kurs (enges Band) und Einstand (grobes Band), je in ihrer Waehrung.
    $refIn = Get-FinancePriceRefInputs -RefJs "({ price: $G.price, price_currency: $G.price_currency, avg: $G.avg_price, currency: $G.currency })" -FxJs "`$('Load gap').first().json.fx"
    $resolveInputs = {
        param([string]$Try)
        $in = [ordered]@{ isin = "={{ $G.isin || '' }}"; raw_symbol = "={{ $G.symbol || '' }}"; price_currency = "={{ $G.currency || '' }}"
                          price_per_share = "={{ '' }}"; provider_symbol = "={{ '' }}"; try_symbols = $Try }
        foreach ($k in $refIn.Keys) { $in[$k] = $refIn[$k] }
        $in
    }
    $resolve = Build-CallWorkflow 'Resolve Yahoo symbol' @(220, 0) $ResolveYahooSymbolId 'agent.finance.sub_resolve_yahoo_symbol' (& $resolveInputs "={{ '' }}")
    $resSearch = & $result 'Result search' @(440, 0) 'search' "(`$('Resolve Yahoo symbol').isExecuted ? `$('Resolve Yahoo symbol').first().json : {})"
    $ifWeb = Build-If 'Try web?' @(660, 0) '={{ ($json.r || {}).try_web === true }}' 'true' 'equals' 'boolean'

    # Websuche (bezahlte Anthropic-API ueber den Core-Dienst; nur ISIN + Name, keine Bestaende). Fehler -> weiter ohne.
    $web = Build-CallWorkflow 'Web search' @(880, 0) $WebSearchId $webSearchName ([ordered]@{
        query = "={{ 'Yahoo Finance ticker symbols with exchange suffix (for example .DE Xetra, .F Frankfurt, .L London, .AS Amsterdam, .MI Milan) for the security with ISIN ' + $G.isin + ' (' + $G.name + '). List the symbols.' }}"
    })
    $web['onError'] = 'continueRegularOutput'
    $web['alwaysOutputData'] = $true
    $parseJs = @'
const w = $input.first().json || {};
const g = $('Load gap').first().json.gap;
const cur = String(g.feed_symbol || '').toUpperCase();
// Nur der Antwort-Teil, ohne Quellenliste und ohne URLs/Domains: sonst zaehlten boerse-frankfurt.de, onvista.de & Co.
// als ".DE"-Ticker und verbrauchten das 3er-Budget (Code-Review 2026-10-27).
const answer = String(w.ok === false ? '' : (w.results || '')).split('=== SOURCES ===')[0];
const txt = answer.replace(/https?:\/\/\S+/gi, ' ').replace(/\bwww\.\S+/gi, ' ').replace(/\b[\w-]+\.(?:com|net|org|io|eu|info)\b/gi, ' ');
// Yahoo-Format mit Boersen-Suffix; erfundene Ticker scheitern danach am Chart-Abruf bzw. an der Plausi-Pruefung.
const RX = /\b([A-Z0-9]{1,12}\.(?:DE|F|SG|MU|BE|DU|HM|HA|L|AS|PA|MI|SW|VI|BR|MC|LS|IR|CO|ST|OL|HE|TO|AX|HK|T))\b/g;
const out = [];
let mm;
while ((mm = RX.exec(txt)) !== null && out.length < 3) {
  const s = mm[1];
  if (s !== cur && !out.includes(s)) out.push(s);
}
return [{ json: { tickers: out.join(','), ticker_count: out.length } }];
'@
    $parse = [ordered]@{ parameters = [ordered]@{ jsCode = $parseJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
        position = @(1100, 0); id = (New-Id); name = 'Parse tickers' }
    $ifTickers = Build-If 'Any ticker?' @(1320, 0) "={{ `$json.ticker_count }}" '0' 'larger' 'number'
    $resolveWeb = Build-CallWorkflow 'Resolve web tickers' @(1540, -100) $ResolveYahooSymbolId 'agent.finance.sub_resolve_yahoo_symbol' `
        (& $resolveInputs "={{ `$('Parse tickers').first().json.tickers }}")
    # ohne Ticker zaehlt der unsichere Boersen-Treffer von vorhin: er wird genannt, nicht vorgeschlagen
    $resWeb = & $result 'Result web' @(1760, 0) 'web' "(`$('Resolve web tickers').isExecuted ? `$('Resolve web tickers').first().json : `$('Resolve Yahoo symbol').first().json)"

    $return = [ordered]@{ parameters = [ordered]@{ jsCode = 'return [{ json: $input.first().json.r || { ok: false } }];' }
                          type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(1980, 0); id = (New-Id); name = 'Return' }

    $sticky = Build-Sticky 'Überblick' @(-900, -640) `
        'Kurs suchen, auf Knopfdruck (kein LLM außer der Websuche)' `
        'Dienst finance:search_price, gestartet von „Neuen Kurs suchen lassen“ in der Morgen-Nachricht (core.sub_run_tapped, der Chat wartet nicht). SEARCH: Load gap (finance.fn_price_gaps; inzwischen behoben -> gleich die Antwort) -> Resolve Yahoo symbol (ISIN-Suche; Plausi gegen letzten Kurs, Band 0,8-1,25, oder Einstand, Band 0,2-5) -> Result search (finance.fn_price_search_result: Frage mit [Diesen Kurs nutzen]/[In 7 Tagen erinnern], Hinweis oder try_web) -> Web search (core:web_search, bezahlt; nur ISIN und Name, keine Bestände) -> Parse tickers -> Resolve web tickers (dieselbe Prüfung) -> Result web. APPLIED: nach dem Übernehmen Refresh market prices -> Result applied nennt den Kurs. Return gibt {ok, prompt_id | lines} zurück; senden tut core.sub_run_tapped.' 340 760

    $nodes = @($trig, $request, $ifApplied, $refresh, $resApplied, $load, $ifGap, $resolve, $resSearch, $ifWeb, $web, $parse, $ifTickers, $resolveWeb, $resWeb, $return, $sticky)
    $conns = [ordered]@{
        'Start'                 = @{ main = @( ,@( E 'Read request' ) ) }
        'Read request'          = @{ main = @( ,@( E 'Applied?' ) ) }
        'Applied?'              = @{ main = @( @( E 'Refresh market prices' ), @( E 'Load gap' ) ) }
        'Refresh market prices' = @{ main = @( ,@( E 'Result applied' ) ) }
        'Result applied'        = @{ main = @( ,@( E 'Return' ) ) }
        'Load gap'              = @{ main = @( ,@( E 'Still missing?' ) ) }
        'Still missing?'        = @{ main = @( @( E 'Resolve Yahoo symbol' ), @( E 'Result search' ) ) }
        'Resolve Yahoo symbol'  = @{ main = @( ,@( E 'Result search' ) ) }
        'Result search'         = @{ main = @( ,@( E 'Try web?' ) ) }
        'Try web?'              = @{ main = @( @( E 'Web search' ), @( E 'Return' ) ) }
        'Web search'            = @{ main = @( ,@( E 'Parse tickers' ) ) }
        'Parse tickers'         = @{ main = @( ,@( E 'Any ticker?' ) ) }
        'Any ticker?'           = @{ main = @( @( E 'Resolve web tickers' ), @( E 'Result web' ) ) }
        'Resolve web tickers'   = @{ main = @( ,@( E 'Result web' ) ) }
        'Result web'            = @{ main = @( ,@( E 'Return' ) ) }
    }
    return Build-Workflow 'agent.finance.sub_search_price' $nodes $conns
}
