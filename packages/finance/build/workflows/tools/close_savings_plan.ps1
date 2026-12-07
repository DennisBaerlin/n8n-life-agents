#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_close_savings_plan (Sparplan schliessen: Hard-DELETE ohne Buchungen, Soft-Close mit Buchungen) ---
function Build-CloseSavingsPlan {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('savings_plan_name')

    # Derselbe Resolver mit denselben Argumenten wie in der Write-fn: Karte und Write treffen dieselbe Zeile.
    $resPlan = Build-Pg 'Resolve Savings Plan' @(220, 0) `
        "=SELECT id, hit_count, candidates FROM finance.fn_resolve_savings_plan((`$1::jsonb)->>'savings_plan_name', FALSE);" `
        ([ordered]@{ savings_plan_name = '$(''Start'').item.json.savings_plan_name' })

    $ifUnique = Build-If 'Savings Plan unique?' @(440, 0) "={{ `$json.hit_count }}" '1'

    $errAmbiguous = Build-ToolError 'Savings Plan ambiguous' @(660, 200) `
        "=Savings plan '{{ `$('Start').item.json.savings_plan_name }}' resolves to {{ `$('Resolve Savings Plan').item.json.hit_count }} matches. Candidates: {{ JSON.stringify(`$('Resolve Savings Plan').item.json.candidates) }}. Ask the user which exact plan."

    $readPlan = Build-Pg 'Read Plan' @(660, 0) `
        "=SELECT sp.symbol, sp.security_name, sp.status::text AS plan_status, ABS(rp.amount) AS plan_amount, (SELECT a.currency FROM finance.accounts a WHERE a.id = rp.account_id) AS currency FROM finance.savings_plans sp LEFT JOIN finance.recurring_payments rp ON rp.id = sp.recurring_payment_id WHERE sp.id = ((`$1::jsonb)->>'id')::int;" `
        ([ordered]@{ id = '$(''Resolve Savings Plan'').item.json.id' })

    $wg = New-FnWriteGate -Fn 'finance.fn_close_savings_plan' -DryPos @(880, 0) -WritePos @(2200, 0) `
        -WriteName 'Close plan (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, r->>'action' AS action, (r->>'tx_count')::int AS tx_count" `
        -Params ([ordered]@{ savings_plan_name = '$(''Start'').item.json.savings_plan_name' })

    # Titel, Hinweis und Buchungszahl aus dem Probelauf: action closed = Soft-Close, deleted = Hard-DELETE.
    # Sparrate in der Waehrung des Verrechnungskontos (Read Plan liest accounts.currency mit). Keine Datumsfelder.
    $S = "`$('Start').item.json"
    $P = "`$('Read Plan').item.json"
    $D = "`$('Dry run').item.json.r"
    $titleVal = New-HitlValue -Kind key -Value "($D.action === 'closed' ? 'finance.hitl.close_savings_plan_close' : 'finance.hitl.close_savings_plan_delete')"
    $summary = New-HitlSummary -KindExpr "($D.action === 'closed' ? 'end' : 'delete')" -Pos @(1540, 0) -Title 'finance.hitl.close_savings_plan' -LinesExpr $wg.CardLinesExpr -TitleParams @{ title = $titleVal } -Lines @(
        (New-HitlLine 'finance.label.plan'              "$S.savings_plan_name")
        (New-HitlLine 'finance.label.security'          "($P.security_name ? 'finance.tpl.symbol_name' : 'finance.tpl.plain')" -Kind tpl -Params @{ symbol = "$P.symbol"; name = "$P.security_name"; value = "$P.symbol" })
        (New-HitlLine 'finance.label.monthly_amount'    "$P.plan_amount" -Kind money -Currency "$P.currency")
        (New-HitlLine 'core.label.status'               "$P.plan_status" -Kind enum -Enum 'finance.enum.status')
        (New-HitlLine 'finance.label.booked_executions' "$D.tx_count")
        (New-HitlNote -KeyExpr "($D.action === 'closed' ? 'finance.note.close_plan_soft' : 'finance.note.close_plan_hard')")
    )

    $reqApproval = Build-CallWorkflow 'Request Approval' @(1760, 0) $gateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })

    $ifApproved = Build-If 'Approved?' @(1980, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(2200, 240) 'the close_savings_plan action'


    $ifWriteOk = Build-If 'Write ok?' @(2420, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'

    $errWrite = Build-ToolError 'Close rejected' @(2640, 240) `
        "={{ `$('Close plan (atomic)').item.json.reason }}"

    $ret = Build-Return @(2640, 0) @(
        ,@('ok','true','boolean')
        ,@('action', "={{ `$('Close plan (atomic)').item.json.action }}", 'string')
        ,@('tx_count', "={{ `$('Close plan (atomic)').item.json.tx_count }}", 'number')
    )

    $stickyFn = Build-Sticky 'fn_close_savings_plan: Hard-DELETE vs. Soft-Close' @(2200, -260) `
        'Smart-Close-Guard: tx_count entscheidet' `
        'fn zählt Transaktionen über die ganze Vorgänger-Kette des Plans (fn_recurring_lineage; nach einer Betragsänderung liegt die Historie auf der alten Zeile); die Karte liest action und tx_count aus dem Probelauf. tx_count=0: Hard-DELETE finance.savings_plans, dann alle Ketten-rps; action=deleted. tx_count>0: Soft-Close — alle noch laufenden Ketten-Glieder enden heute (fn_end_recurring_chain, status=paused); plan.status=paused; action=closed. Beide Wege liefern card_lines mit dem Hinweis, den Sparplan auch beim Broker zu beenden (der Bot ändert dort nichts, eine spätere Erinnerung kommt nicht). Nicht gefunden/mehrdeutig -> {ok:false} mit Kandidaten (fängt vorher Savings Plan unique?).' 240 480

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(880, -220) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_close_savings_plan mit denselben Werten wie der echte Write, immer zurückgerollt. Ablehnung ok:false (korrigierbare Ablehnungen der fn; nicht gefunden oder mehrdeutig endet schon vorher an Savings Plan unique? als Tool-Fehler mit Kandidaten, über denselben Auflöser fn_resolve_savings_plan wie die fn) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte; Hinweis-Zeilen der fn (card_lines) hängen unten an. Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 220 440

    $nodes = @($trig, $resPlan, $ifUnique, $errAmbiguous, $readPlan) + $wg.Nodes + @($summary, $reqApproval, $ifApproved, $retCancelled,
               $ifWriteOk, $errWrite, $ret, $stickyFn,
               $stickyDry)

    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Resolve Savings Plan' ) ) }
        'Resolve Savings Plan'   = @{ main = @( ,@( E 'Savings Plan unique?' ) ) }
        'Savings Plan unique?'   = @{ main = @(
            @( E 'Read Plan' ),
            @( E 'Savings Plan ambiguous' )
        ) }
        'Read Plan'              = @{ main = @( ,@( E 'Dry run' ) ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'              = @{ main = @(
            @( E 'Close plan (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Close plan (atomic)'    = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'              = @{ main = @(
            @( E 'Return' ),
            @( E 'Close rejected' )
        ) }
    }

    return Build-Workflow 'agent.finance.tool_close_savings_plan' $nodes $conns `
        @{ Category = 'securities' }
}
