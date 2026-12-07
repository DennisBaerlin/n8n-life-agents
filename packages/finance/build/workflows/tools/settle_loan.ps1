#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_settle_loan (vorzeitige Abloesung buchen: Restschuld -> 0, paid_off, Rate beendet) ---
function Build-SettleLoan {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('loan_name','debit_account_name','settlement_date','settlement_amount')

    $resAcc = Build-Pg 'Resolve Debit Account' @(220, 0) `
        "=SELECT id, hit_count, candidates, label FROM finance.fn_resolve_account((`$1::jsonb)->>'debit_account_name', ARRAY['cash']);" `
        ([ordered]@{ debit_account_name = '$(''Start'').item.json.debit_account_name' })

    $ifAcc = Build-If 'Debit unique?' @(440, 0) "={{ `$json.hit_count }}" '1'

    $errAcc = Build-ToolError 'Debit ambiguous' @(660, 240) `
        "=Debit account '{{ `$('Start').item.json.debit_account_name }}' resolves to {{ `$('Resolve Debit Account').item.json.hit_count }} matches. Candidates: {{ JSON.stringify(`$('Resolve Debit Account').item.json.candidates) }}. Ask the user which exact account to use."

    # Derselbe Auflöser mit denselben Argumenten wie in fn_settle_loan (auch pausierte/abbezahlte Kredite, erst exakt, dann
    # ohne Groß-/Kleinschreibung): die Karte nennt genau den Kredit, den der Write trifft.
    $resLoan = Build-Pg 'Resolve Loan' @(660, 0) `
        "=SELECT r.loan_id, r.hit_count, r.candidates, l.name, l.lender FROM finance.fn_resolve_loan((`$1::jsonb)->>'loan_name', FALSE) r LEFT JOIN finance.loans l ON l.id = r.loan_id;" `
        ([ordered]@{ loan_name = '$(''Start'').item.json.loan_name' })

    $ifLoan = Build-If 'Loan unique?' @(770, -160) "={{ `$json.hit_count }}" '1'

    $errLoan = Build-ToolError 'Loan ambiguous' @(880, 240) `
        "=Loan '{{ `$('Start').item.json.loan_name }}' resolves to {{ `$('Resolve Loan').item.json.hit_count }} matches. Candidates: {{ JSON.stringify(`$('Resolve Loan').item.json.candidates) }}. With 0 matches list the loans via postgres_select on finance.loan_overview; ask the user which exact loan."

    # Der Write ist eine 2-Bein-Abloesung.
    $wg = New-FnWriteGate -Fn 'finance.fn_settle_loan' -DryPos @(880, 0) -WritePos @(2200, 0) `
        -WriteName 'Settle loan (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, (r->>'settlement_tx_id')::int AS settlement_tx_id, (r->>'principal_tx_id')::int AS principal_tx_id, (r->>'remaining_debt')::numeric AS remaining_debt, (r->>'settled_debt')::numeric AS settled_debt, (r->>'interest')::numeric AS interest" `
        -Params ([ordered]@{
            loan_name         = '$(''Start'').item.json.loan_name'
            debit_account_id  = '$(''Resolve Debit Account'').item.json.id'
            settlement_date   = '$(''Start'').item.json.settlement_date'
            settlement_amount = '$(''Start'').item.json.settlement_amount'
        })

    # Restschuld, Ablösesumme und Zins-Anteil aus dem Probelauf (settled_debt, settlement_amount, interest), der Graph
    # rechnet nicht. Kredit-Werte in EUR-Konvention.
    $L = "`$('Resolve Loan').item.json"
    $D = "`$('Dry run').item.json.r"
    $summary = New-HitlSummary -Kind book -Pos @(1540, 0) -Title 'finance.hitl.settle_loan' -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'finance.label.loan'                   "$L.name")
        (New-HitlLine 'finance.label.lender'                 "$L.lender")
        (New-HitlLine 'finance.label.remaining_debt_current' "$D.settled_debt" -Kind money -EurByModel)
        (New-HitlLine 'finance.label.settlement_sum'         "($D.interest > 0 ? 'finance.tpl.settle_with_interest' : 'finance.tpl.plain')" -Kind tpl -Params @{
            value    = (New-HitlValue -Kind money -Value "$D.settlement_amount" -EurByModel)
            interest = (New-HitlValue -Kind money -Value "$D.interest" -EurByModel) })
        (New-HitlLine 'finance.label.debit_account'          "`$('Resolve Debit Account').item.json.label")
        (New-HitlLine 'core.label.date'                      (Get-DryEffectiveExpr 'settlement_date') -Kind date)
        (New-HitlNote -Key 'finance.note.settle_loan_action')
    )

    $reqApproval = Build-CallWorkflow 'Request Approval' @(1760, 0) $gateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })

    $ifApproved = Build-If 'Approved?' @(1980, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(2200, 240) 'the settle_loan action'

    # Der Write prueft erneut, falls sich seit dem Probelauf etwas geaendert hat.
    $ifWriteOk = Build-If 'Write ok?' @(2420, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'

    $errWrite = Build-ToolError 'Settle rejected' @(2640, 240) `
        "={{ `$('Settle loan (atomic)').item.json.reason }}"

    $ret = Build-Return @(2640, 0) @(
        ,@('ok','true','boolean')
        ,@('remaining_debt', "={{ `$('Settle loan (atomic)').item.json.remaining_debt }}", 'number')
        ,@('settled_debt', "={{ `$('Settle loan (atomic)').item.json.settled_debt }}", 'number')
        ,@('interest', "={{ `$('Settle loan (atomic)').item.json.interest }}", 'number')
        ,@('settlement_tx_id', "={{ `$('Settle loan (atomic)').item.json.settlement_tx_id }}", 'number')
    )

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(880, -220) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_settle_loan mit denselben Werten, immer zurückgerollt. ok:false (keine Restschuld, Ablösesumme kleiner als die Restschuld, Belastungskonto in fremder Währung; Kredit nicht gefunden/mehrdeutig fängt schon vorher Loan unique? über denselben Auflöser fn_resolve_loan ab) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte mit Restschuld (settled_debt), Ablösesumme (settlement_amount) und Zins (interest) aus dem Probelauf. Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 200 400

    $stickyFn = Build-Sticky 'fn_settle_loan: 2-Bein-Ablösung' @(2200, -300) `
        'group_id; Restschuld -> 0; paid_off; Rate beendet' `
        'fn_settle_loan liest die Restschuld (GREATEST(-Saldo,0)) und bucht 2 Beine mit gemeinsamer group_id (category settlement): Giro -Ablösesumme, Kreditkonto +Restschuld (Saldo via Trigger -> 0). interest = Ablösesumme - Restschuld (implizit). Danach loan.status=paid_off und die Rate-rp wird beendet (status=paused + valid_to=Datum). Rückgabe: settled_debt = abgelöste Restschuld, remaining_debt = Restschuld danach (nach dem Trigger gelesen). Keine Restschuld -> {ok:false}; Ablösesumme < Restschuld -> {ok:false} (book_loan_payment für Teilzahlung); nicht gefunden/mehrdeutig -> {ok:false, code, candidates}, kein RAISE.' 260 580

    $nodes = @($trig, $resAcc, $ifAcc, $errAcc, $resLoan, $ifLoan, $errLoan) + $wg.Nodes + @($summary, $reqApproval, $ifApproved,
               $retCancelled, $ifWriteOk, $errWrite, $ret, $stickyDry, $stickyFn)

    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Resolve Debit Account' ) ) }
        'Resolve Debit Account'  = @{ main = @( ,@( E 'Debit unique?' ) ) }
        'Debit unique?'          = @{ main = @(
            @( E 'Resolve Loan' ),
            @( E 'Debit ambiguous' )
        ) }
        'Resolve Loan'           = @{ main = @( ,@( E 'Loan unique?' ) ) }
        'Loan unique?'           = @{ main = @(
            @( E 'Dry run' ),
            @( E 'Loan ambiguous' )
        ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'              = @{ main = @(
            @( E 'Settle loan (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Settle loan (atomic)'   = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'              = @{ main = @(
            @( E 'Return' ),
            @( E 'Settle rejected' )
        ) }
    }

    return Build-Workflow 'agent.finance.tool_settle_loan' $nodes $conns `
        @{ Category = 'loans' }
}
