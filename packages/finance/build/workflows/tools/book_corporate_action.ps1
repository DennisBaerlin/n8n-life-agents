#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# Werkzeug-Knoten fuer agent.finance. Steht hier statt in agent.finance.ps1: die Datei liegt an ihrer Groessen-Decke.
function New-CorporateActionToolNode([int[]]$Pos) {
    New-ToolWorkflowNode 'tool_book_corporate_action' `
        'Record what a company did to a depot position without a purchase or sale: stock split or reverse split (kind split), new ISIN or exchange into another security (isin_change), spin-off (spin_off: the depot received units of a new company), removed as worthless (write_off). Use it whenever the user reports one; never void or rebook purchases for it. The database computes units and cost per unit: never compute or guess, ask for what is missing (day, ratio, new units). ok:false = nothing saved, relay the reason; code already_booked: do not retry. Shows ONE approval card. Quote shares_after and avg_after. price_status pending = no new price yet (Kurs folgt): say so, never estimate a value. No tax advice. Undo: tool_void_transaction.' `
        @(
            ,@('depot_name', 'Depot holding the position', 'string')
            ,@('position', 'Its symbol or ISIN as stored', 'string')
            ,@('kind', 'split, isin_change, spin_off or write_off', 'string')
            ,@('action_date', ('Day it took effect (' + (Get-DateParamHint) + ')'), 'string')
            ,@('ratio_new', 'Units after, e.g. 10 when 1 share becomes 10; spin_off: new units per ratio_old old ones', 'string', '')
            ,@('ratio_old', 'Units before, e.g. 1', 'string', '')
            ,@('new_isin', 'New ISIN (spin_off: of the new company)', 'string', '')
            ,@('new_name', 'New name (spin_off: of the new company)', 'string', '')
            ,@('new_symbol', 'New ticker, only if the user names it', 'string', '')
            ,@('new_shares', 'spin_off: units received, instead of the ratio', 'string', '')
            ,@('cash_amount', 'Amount the bank credited for a leftover fraction of a unit', 'string', '')
        ) $Pos
}

# --- tool_book_corporate_action (book_*: Aktiensplit, neue Kennung, Abspaltung, wertlos ausgebucht) ---
# Position suchen -> Probelauf der DB -> eine Karte -> ein atomarer Write (fn_book_corporate_action) -> Kurs neu holen.
function Build-BookCorporateAction {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $MarketPricesCronId = Get-RequiredWorkflowId 'agent.finance.cron_refresh_market_prices' 'Build-BookCorporateAction' -Soft
    $trig = Build-Trigger @('depot_name','position','kind','action_date','ratio_new','ratio_old','new_isin','new_name','new_symbol','new_shares','cash_amount')

    $find = Build-Pg 'Find Holding' @(220, 0) `
        "=SELECT finance.fn_find_holding(`$1::jsonb) AS r;" `
        ([ordered]@{ depot_name = '$(''Start'').item.json.depot_name'; position = '$(''Start'').item.json.position' })
    $ifFound = Build-If 'Holding found?' @(440, 0) "={{ `$json.r.ok }}" 'true' 'equals' 'boolean'
    $R = "`$('Find Holding').item.json.r"
    $errNotFound = Build-Set 'Holding not found' @(660, 400) @(
        ,@('ok', 'false', 'boolean')
        ,@('error', "={{ $R.reason }}", 'string')
        ,@('code', "={{ $R.code }}", 'string')
        ,@('candidates', "={{ $R.candidates || [] }}", 'array')
    )

    $params = [ordered]@{ holding_id = '$(''Find Holding'').item.json.r.holding_id' }
    foreach ($k in 'kind','action_date','ratio_new','ratio_old','new_isin','new_name','new_symbol','new_shares','cash_amount') { $params[$k] = "`$('Start').item.json.$k" }
    $wg = New-FnWriteGate -Fn 'finance.fn_book_corporate_action' -DryPos @(660, 0) -WritePos @(1760, 0) `
        -WriteName 'Book corporate action (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, (r->>'transaction_id')::int AS transaction_id, (r->>'holding_id')::int AS holding_id, (r->>'shares_before')::numeric AS shares_before, (r->>'shares_after')::numeric AS shares_after, (r->>'avg_before')::numeric AS avg_before, (r->>'avg_after')::numeric AS avg_after, (r->>'settlement_balance')::numeric AS settlement_balance, (r->>'settlement_change')::numeric AS settlement_change" `
        -Params $params

    $summary = New-HitlSummary -Kind change -Pos @(1100, 0) -Title 'finance.hitl.book_corporate_action' -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'finance.label.position' "'finance.tpl.name_symbol'" -Kind tpl -Params @{ name = "$R.name"; symbol = "$R.symbol" })
    )
    $reqApproval = Build-CallWorkflow 'Request Approval' @(1320, 0) $GateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })
    $ifApproved = Build-If 'Approved?' @(1540, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'
    $retCancelled = Build-ToolCancelled 'Return cancelled' @(1760, 240) 'the book_corporate_action action'

    # Bestand kann sich zwischen Karte und Tipp aendern -> eine Ablehnung des echten Writes ist kein Erfolg.
    $W = "`$('Book corporate action (atomic)').item.json"
    $ifWriteOk = Build-If 'Write ok?' @(1980, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'
    $errWrite = Build-ToolError 'Booking rejected' @(2200, 240) "={{ $W.reason }}"

    # Gebucht ist gebucht: ein Fehler im Kurs-Abruf darf sie nie als Fehler melden.
    $callPrices = Build-CallWorkflow 'Refresh market prices' @(2200, 0) $MarketPricesCronId 'agent.finance.cron_refresh_market_prices' `
        ([ordered]@{ chat_id = "={{ `$('Start').item.json.chat_id }}" })
    $callPrices['onError'] = 'continueRegularOutput'; $callPrices['alwaysOutputData'] = $true
    $priceStatus = New-FinancePriceStatusNode -Pos @(2420, 0) -HoldingIdExpr '$(''Book corporate action (atomic)'').item.json.holding_id'

    $ret = Build-Return @(2640, 0) @(
        ,@('ok','true','boolean')
        ,@('transaction_id', "={{ $W.transaction_id }}", 'number')
        ,@('holding_id', "={{ $W.holding_id }}", 'number')
        ,@('shares_before', "={{ $W.shares_before }}", 'number')
        ,@('shares_after', "={{ $W.shares_after }}", 'number')
        ,@('avg_before', "={{ $W.avg_before }}", 'number')
        ,@('avg_after', "={{ $W.avg_after }}", 'number')
        ,@('settlement_balance', "={{ $W.settlement_balance }}", 'number')
        ,@('settlement_change', "={{ $W.settlement_change }}", 'number')
        ,@('price_status', "={{ `$('Price status').item.json.st || {} }}", 'object')
    )

    $stickyOv = Build-Sticky 'Überblick' @(220, -340) `
        'Aktiensplit, neue Kennung, Abspaltung, wertlos ausgebucht' `
        'Die Bank ändert die Stückzahl, ohne dass gekauft oder verkauft wurde. Find Holding sucht die Position (unbekannt oder mehrdeutig -> candidates, keine Karte). Dry run = fn_book_corporate_action, immer zurückgerollt: Er rechnet Stück und Einstand und liefert die Kartenzeilen; eine Ablehnung kommt mit Grund an den Agenten, ohne Karte.' 280 520
    $stickyFn = Build-Sticky 'Eine Buchung, ein Storno' @(1760, -340) `
        'fn_book_corporate_action (DB ist das Gesetz)' `
        'Bucht die Stück-Änderung ohne Geld, ein Barausgleich ist ein Verkauf in derselben Gruppe. Das bezahlte Geld bleibt, der Einstand je Stück folgt daraus. Zurück mit tool_void_transaction. Danach holt der Kurs-Cron sofort neue Kurse; bis ein Kurs nach dem Split da ist, steht price_status auf pending (Kurs folgt).' 280 520

    $nodes = @($trig, $find, $ifFound, $errNotFound) + $wg.Nodes + @($summary, $reqApproval, $ifApproved, $retCancelled,
               $ifWriteOk, $errWrite, $callPrices, $priceStatus, $ret, $stickyOv, $stickyFn)

    $conns = New-HoldingWriteConnections -WriteName 'Book corporate action (atomic)' -DoneName 'Refresh market prices' -RejectName 'Booking rejected'
    $conns['Refresh market prices'] = @{ main = @( ,@( E 'Price status' ) ) }
    $conns['Price status'] = @{ main = @( ,@( E 'Return' ) ) }

    return Build-Workflow 'agent.finance.tool_book_corporate_action' $nodes $conns `
        @{ Category = 'securities' }
}
