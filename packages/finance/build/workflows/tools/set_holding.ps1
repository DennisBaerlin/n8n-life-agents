#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_set_holding (set_*: Depot-Position-Metadaten aendern) ---
function Build-SetHolding {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    # Paket-interne Cross-Refs; Yahoo-Sub + Preis-Cron -Soft (2-Pass-Bootstrap).
    $ResolveYahooSymbolId = Get-RequiredWorkflowId 'agent.finance.sub_resolve_yahoo_symbol' 'Build-SetHolding' -Soft
    $MarketPricesCronId   = Get-RequiredWorkflowId 'agent.finance.cron_refresh_market_prices' 'Build-SetHolding' -Soft
    $trig = Build-Trigger @('depot_name','position','new_name','symbol','isin','currency','asset_class','provider_symbol','quote_currency',
                           'price','price_date','fx_rate','fx_rate_unit','fx_rate_date')  # Kurs und Wechselkurs von Hand

    # Position per Depot-Name + aktuellem Symbol/ISIN (finance.fn_find_holding, wie book_stock_sell) statt
    # holding_id-Lookup durch das Modell. symbol/isin im Input sind die NEUEN Werte -> Identifikation ueber 'position'.
    $readCur = Build-Pg 'Find Holding' @(220, 0) `
        "=SELECT finance.fn_find_holding(`$1::jsonb) AS r;" `
        ([ordered]@{ depot_name = '$(''Start'').item.json.depot_name'; position = '$(''Start'').item.json.position' })

    $ifFound = Build-If 'Holding found?' @(440, 200) "={{ `$json.r.ok }}" 'true' 'equals' 'boolean'

    $H = "`$('Find Holding').item.json.r"
    $errNotFound = Build-Set 'Holding not found' @(660, 400) @(
        ,@('ok', 'false', 'boolean')
        ,@('error', "={{ $H.reason }}", 'string')
        ,@('code', "={{ $H.code }}", 'string')
        ,@('candidates', "={{ $H.candidates || [] }}", 'array')
    )

    # Kauf-Zeit-Symbol-Validierung (wie book_stock_buy): laeuft immer (ISIN leer/Krypto -> Sub gibt sofort
    # roh zurueck, kein Yahoo-Call), damit der nachgelagerte fn-Node den Output sicher referenzieren kann (ein
    # IF-gegateter Sub wuerde am unausgefuehrten Zweig "node not executed" werfen). Genutzt wird der Vorschlag aber
    # nur, wenn symbol/isin/provider_symbol geaendert wird (s. Set-holding-Payload). Effektive Werte = neu || aktuell.
    # Plausi-Referenz (Plausi-Pflicht fuer jeden Treffer): letzter Kurs der Position (enges Band),
    # sonst Einstand (grobes Band) + FX-Karte fuer Fremdwaehrungs-Notierungen. Aggregiert -> immer ein Item.
    $loadRef = Build-Pg 'Load price reference' @(440, -420) `
        "=SELECT (SELECT jsonb_build_object('price', s.price, 'price_currency', s.price_currency, 'avg', s.avg_price, 'currency', s.currency) FROM finance.fn_holding_price_status(ARRAY[((`$1::jsonb)->>'holding_id')::int]) s) AS ref, finance.fn_fx_rate_map() AS fx;" `
        ([ordered]@{ holding_id = '$(''Find Holding'').item.json.r.holding_id' })
    $resolveInputs = [ordered]@{
        isin            = "={{ `$('Start').item.json.isin || $H.isin }}"
        raw_symbol      = "={{ `$('Start').item.json.symbol || $H.symbol }}"
        price_currency  = "={{ (`$('Start').item.json.quote_currency || $H.holding_currency || '').toUpperCase() }}"
        price_per_share = "={{ '' }}"
        provider_symbol = "={{ `$('Start').item.json.provider_symbol }}"
        try_symbols     = "={{ '' }}"
        chat_id         = "={{ `$('Start').item.json.chat_id }}"
    }
    $refIn = Get-FinancePriceRefInputs -RefJs "(`$('Load price reference').item.json.ref || {})" -FxJs "`$('Load price reference').item.json.fx"
    foreach ($k in $refIn.Keys) { $resolveInputs[$k] = $refIn[$k] }
    $resolveYahoo = Build-CallWorkflow 'Resolve Yahoo symbol' @(660, -220) $ResolveYahooSymbolId 'agent.finance.sub_resolve_yahoo_symbol' $resolveInputs

    # Kurs-Symbol-Zeile = Yahoo-Validierung; die Warnung "nicht verifiziert"
    # steht als Hinweis unter den Zeilen. Preis in der Yahoo-/Kurs-/Positions-Waehrung (Default EUR).
    $wg = New-FnWriteGate -Fn 'finance.fn_set_holding' -DryPos @(660, 0) -WritePos @(1760, 0) `
        -WriteName 'Set holding (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, (r->>'holding_id')::int AS holding_id" `
        -Params ([ordered]@{
            holding_id      = '$(''Find Holding'').item.json.r.holding_id'
            name            = '$(''Start'').item.json.new_name'
            symbol          = '$(''Start'').item.json.symbol'
            isin            = '$(''Start'').item.json.isin'
            currency        = '$(''Start'').item.json.currency'
            asset_class     = '$(''Start'').item.json.asset_class'
            # Ein ausdruecklich genanntes provider_symbol gilt (die Karte warnt, wenn es nicht verifiziert ist). Nach einer
            # symbol-/ISIN-Aenderung: der Yahoo-Vorschlag, wenn er adoptable ist (Plausi-Pflicht), sonst das
            # Standard-Feed-Symbol des NEUEN Tickers (fn_feed_symbol-Regel: Aktie = symbol, Krypto = symbol-EUR) — ein altes
            # Override darf nicht stehen bleiben (fn_set_holding kann nicht auf NULL setzen, '' hiesse "unveraendert").
            provider_symbol = '$(''Start'').item.json.provider_symbol ? $(''Start'').item.json.provider_symbol : (($(''Start'').item.json.symbol || $(''Start'').item.json.isin) ? ($(''Resolve Yahoo symbol'').item.json.adoptable === true ? $(''Resolve Yahoo symbol'').item.json.provider_symbol : (($(''Start'').item.json.isin || $(''Find Holding'').item.json.r.isin) ? ($(''Start'').item.json.symbol || $(''Find Holding'').item.json.r.symbol) : ($(''Start'').item.json.symbol || $(''Find Holding'').item.json.r.symbol) + "-EUR")) : "")'
            quote_currency  = '$(''Start'').item.json.quote_currency'
            price           = '$(''Start'').item.json.price'           # roh wie genannt (fn_set_manual_price)
            price_date      = '$(''Start'').item.json.price_date'
            fx_rate         = '$(''Start'').item.json.fx_rate'         # roh wie genannt (fn_set_manual_fx_rate)
            fx_rate_unit    = '$(''Start'').item.json.fx_rate_unit'
            fx_rate_date    = '$(''Start'').item.json.fx_rate_date'
        })

    $S = "`$('Start').item.json"
    $R = "`$('Find Holding').item.json.r"
    $Y = "`$('Resolve Yahoo symbol').item.json"
    $quoted = "($S.symbol || $S.isin || $S.provider_symbol)"
    $summary = New-HitlSummary -Kind change -Pos @(1100, 0) -Title 'finance.hitl.set_holding' -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'finance.label.position'        "'finance.tpl.name_symbol'" -Kind tpl -Params @{ name = "$R.name"; symbol = "$R.symbol" })
        (New-HitlLine 'finance.label.new_name'        "$S.new_name" -If "$S.new_name")
        (New-HitlLine 'finance.label.symbol'          "'finance.tpl.change'" -Kind tpl -Params @{ from = "$R.symbol"; to = "$S.symbol" } -If "$S.symbol")
        (New-HitlLine 'finance.label.isin'            "'finance.tpl.change'" -Kind tpl -Params @{ from = "$R.isin"; to = "$S.isin" } -If "$S.isin")
        (New-HitlLine 'core.label.currency'           "$S.currency" -If "$S.currency")
        (New-HitlLine 'finance.label.asset_class'     "$S.asset_class" -If "$S.asset_class")
        # Die Karte zeigt, was geschrieben wird (Payload provider_symbol oben): genanntes Symbol, sonst der Yahoo-Vorschlag
        # nur wenn adoptable, sonst das Standard-Symbol des Tickers; den Kurs nur zu einem tatsaechlich gepruefen Symbol.
        (New-HitlLine 'finance.label.quote_symbol'    "((($S.provider_symbol || $Y.adoptable) && $Y.market_price) ? 'finance.tpl.quote_symbol_price' : 'finance.tpl.quote_symbol_plain')" -Kind tpl -If $quoted -Params @{
            symbol = "($S.provider_symbol || ($Y.adoptable ? $Y.provider_symbol : ($S.symbol || $R.symbol)))"
            price  = (New-HitlValue -Kind money -Unit -Value "$Y.market_price" -Currency "($Y.currency || $S.quote_currency || $R.holding_currency)") })
        (New-HitlLine 'finance.label.quote_currency'  "$S.quote_currency" -If "$S.quote_currency")
        (New-HitlNote -Key 'finance.note.quote_symbol_unverified' -If "$quoted && !$Y.adoptable")
        (New-HitlNote -Key 'finance.note.quote_symbol_foreign' -If "$quoted && $Y.foreign_listing && $Y.plausible" -Params @{ currency = "$Y.currency" })
        # Kurs und Wechselkurs von Hand: Werte aus dem Probelauf; Plausi-Hinweise (finance.note.manual_rate_far_*) ueber card_lines
        (New-HitlNote -Key 'finance.hitl.line.price_manual' -If "`$('Dry run').item.json.r.price_manual" -Params @{
            price = (New-HitlValue -Kind money -Unit -Value "`$('Dry run').item.json.r.price_manual.price" -Currency "`$('Dry run').item.json.r.price_manual.currency")
            date  = (New-HitlValue -Kind date -Value "`$('Dry run').item.json.r.price_manual.as_of") })
        (New-HitlNote -Key 'finance.hitl.line.fx_manual' -If "`$('Dry run').item.json.r.fx_manual" -Params @{
            rate     = (New-HitlValue -Kind number -Digits -1 -Value "`$('Dry run').item.json.r.fx_manual.rate")
            currency = "`$('Dry run').item.json.r.fx_manual.currency"
            date     = (New-HitlValue -Kind date -Value "`$('Dry run').item.json.r.fx_manual.as_of") })
    )

    $gateId = $GateId
    $reqApproval = Build-CallWorkflow 'Request Approval' @(1320, 0) $gateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })

    $ifApproved = Build-If 'Approved?' @(1540, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(1760, 240) 'the set_holding action'

    # Der Write setzt nur Metadaten; shares/avg sind Trigger-gepflegt.
    $ifWriteOk = Build-If 'Write ok?' @(1980, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'

    $errWrite = Build-ToolError 'Update rejected' @(2200, 240) `
        "={{ `$('Set holding (atomic)').item.json.reason }}"

    # Sofort-Preis-Fetch nach einer Symbol-/Feed-Symbol-Aenderung — ein neuer (oder
    # umgemappter) Ticker hat sonst bis zum naechsten 07:00-Lauf keinen Kurs. Bedingung = symbol oder
    # provider_symbol gesetzt (ein reiner provider_symbol-Override aendert auch den Feed-Key). Ruft denselben
    # Markt-Preis-Cron als Sub auf wie book_stock_buy (Dual-Trigger 'Start'). Den Wechselkurs der Kurswaehrung haelt
    # cron_refresh_fx_rates fuer jede Feed-Waehrung schon vor (kein FX-Abruf hier).
    $ifSymChanged = Build-If 'Symbol/Provider changed?' @(2200, -40) `
        "={{ !!(`$('Start').item.json.symbol) || !!(`$('Start').item.json.provider_symbol) }}" `
        'true' 'equals' 'boolean'

    $callPriceRefresh = Build-CallWorkflow 'Refresh market prices' @(2420, -320) $MarketPricesCronId 'agent.finance.cron_refresh_market_prices' `
        ([ordered]@{ chat_id = "={{ `$('Start').item.json.chat_id }}" })

    # Kurs-Status nach dem Sofort-Abruf: die Antwort sagt, ob ein Kurs gefunden wurde.
    $priceStatus = New-FinancePriceStatusNode -Pos @(3080, -160) -HoldingIdExpr '$(''Set holding (atomic)'').item.json.holding_id'
    # Die Aenderung ist schon gespeichert: ein Fehler im Kurs-Abruf darf sie nie als Fehler melden.
    $callPriceRefresh['onError'] = 'continueRegularOutput'; $callPriceRefresh['alwaysOutputData'] = $true

    $ret = Build-Return @(3300, 0) @(
        ,@('ok','true','boolean')
        ,@('holding_id', "={{ `$('Set holding (atomic)').item.json.holding_id }}", 'number')
        ,@('price_status', "={{ `$('Price status').item.json.st || {} }}", 'object')
    )

    $stickyDry = Build-Sticky 'Position + Probelauf vor der Karte' @(220, 420) `
        'fn_find_holding + core.fn_dry_run (DB ist das Gesetz)' `
        'Find Holding = Position per Depot-Name + aktuellem Symbol/ISIN (Feld position); unbekannt/mehrdeutig -> Holding not found mit code + candidates (Positionen des Depots), keine Karte. Dry run = fn_set_holding mit denselben Werten, immer zurückgerollt: Identitäts-Dublette ISIN/Symbol im Depot, ungültiges asset_class-/quote_currency-Format -> Dry run rejected (KEINE Karte, card_sent:false). Echte Exception -> errorWorkflow-Alarm. Der echte Write prüft erneut (Write ok?); die Sofort-Fetches danach sind unverändert.' 220 440

    $stickyOv = Build-Sticky 'Doc set_holding' @(1760, -240) `
        'fn_set_holding: nur Metadaten' `
        'Ändert NUR name/symbol/isin/currency/asset_class/provider_symbol/quote_currency, dazu auf Wunsch einen Kurs von Hand (price, price_date -> fn_set_manual_price, Quelle user) und einen Wechselkurs von Hand (fx_rate, fx_rate_unit, fx_rate_date -> fn_set_manual_fx_rate für die Kurs-Währung der Position). shares + average_purchase_price sind Trigger-gepflegt (aus finance.transactions) -> falsche Stückzahl/avg über die Transaktionen korrigieren, nicht hier. asset_class = Allokations-Block-key (lowercase snake; korrigiert den Auto-Tag aus book_stock_buy); ungültiges Format -> {ok:false}. provider_symbol (Phase M) = Kurs-Feed-Symbol-Override (z. B. VWCE.DE); quote_currency = native Quote-Währung (via fn_ensure_currency validiert -> {ok:false}). Dubletten-ISIN/-Symbol im Depot -> {ok:false}. NACH dem Write: Symbol/provider_symbol geändert -> Sofort-Fetch cron_refresh_market_prices (eliminiert das NULL-Fenster in den Roll-up-Views bis zum nächsten Schedule). Kein Wechselkurs-Abruf: cron_refresh_fx_rates hält jede Feed-Währung täglich vor.' 220 560

    $stickyYahoo = Build-Sticky 'Kauf-Zeit-Symbol-Validierung' @(440, -420) `
        'sub_resolve_yahoo_symbol (vor dem Gate, immer-laufend/non-blocking)' `
        'Läuft IMMER (ISIN leer/Krypto -> Sub gibt sofort roh, kein Yahoo-Call) -> der fn-Node referenziert den Output sicher (ein IF-gegateter Sub würde am unausgeführten Zweig "node not executed" werfen). Load price reference liefert die Plausi-Referenz (letzter Kurs, sonst Einstand, nur in der gewünschten Währung) + FX-Karte (fn_fx_rate_map). GENUTZT wird ein Yahoo-Vorschlag nur nach symbol-/ISIN-Änderung UND wenn er verifiziert oder eine plausible Fremdwährungs-Notierung ist (Plausi-Pflicht 2026-10-27); ein ausdrücklich genanntes provider_symbol gilt immer (Karte warnt). Yahoo-Ausfall/Timeout (3s) -> {verified:false, provider_symbol:roh}, der Edit läuft trotzdem. NACH dem Sofort-Abruf liefert Price status (fn_holding_price_status) den Kurs-Status für die Antwort.' 300 560

    $nodes = @($trig, $readCur, $ifFound, $errNotFound, $loadRef, $resolveYahoo) + $wg.Nodes + @($summary, $reqApproval, $ifApproved, $retCancelled,
               $ifWriteOk, $errWrite, $ifSymChanged, $callPriceRefresh,
               $priceStatus, $ret, $stickyDry, $stickyOv, $stickyYahoo)

    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Find Holding' ) ) }
        'Find Holding'           = @{ main = @( ,@( E 'Holding found?' ) ) }
        'Holding found?'         = @{ main = @(
            @( E 'Load price reference' ),
            @( E 'Holding not found' )
        ) }
        'Load price reference'   = @{ main = @( ,@( E 'Resolve Yahoo symbol' ) ) }
        'Resolve Yahoo symbol'   = @{ main = @( ,@( E 'Dry run' ) ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'              = @{ main = @(
            @( E 'Set holding (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Set holding (atomic)'   = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'              = @{ main = @(
            @( E 'Symbol/Provider changed?' ),
            @( E 'Update rejected' )
        ) }
        'Symbol/Provider changed?' = @{ main = @(
            @( E 'Refresh market prices' ),  # true: Ticker/Feed-Symbol geaendert -> Sofort-Preis-Fetch
            @( E 'Price status' )             # false: Kurs-Status ohne Abruf
        ) }
        'Refresh market prices'  = @{ main = @( ,@( E 'Price status' ) ) }
        'Price status'           = @{ main = @( ,@( E 'Return' ) ) }
    }

    return Build-Workflow 'agent.finance.tool_set_holding' $nodes $conns `
        @{ Category = 'securities' }
}
