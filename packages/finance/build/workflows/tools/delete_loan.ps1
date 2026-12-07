#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_delete_loan (Kredit-Fehlanlage loeschen: Hard-DELETE, Inverse von create_loan) ---
function Build-DeleteLoan {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('loan_name')

    # Derselbe Resolver mit denselben Argumenten wie in der Write-fn: Karte und Write treffen dieselbe Zeile.
    $resLoan = Build-Pg 'Resolve Loan' @(220, 0) `
        "=SELECT loan_id AS id, hit_count, candidates FROM finance.fn_resolve_loan((`$1::jsonb)->>'loan_name', FALSE);" `
        ([ordered]@{ loan_name = '$(''Start'').item.json.loan_name' })

    $rg = New-ResolveGate -Entity 'Loan' -ResolveName 'Resolve Loan' -Label 'Loan' -Field 'loan_name' `
        -IfPos @(440, 0) -ErrPos @(660, 200) -Hint 'Ask the user which exact loan.'

    $readLoan = Build-Pg 'Read Loan' @(660, 0) `
        "=SELECT l.lender, l.status::text AS loan_status, l.original_amount, GREATEST(-COALESCE(bal.balance,0),0) AS remaining_debt, (SELECT COUNT(*)::int FROM finance.transactions t WHERE t.loan_id = l.id AND t.category IN ('loan_payment','principal','settlement')) AS repayment_count FROM finance.loans l LEFT JOIN finance.account_balances bal ON bal.account_id = l.loan_account_id WHERE l.id = ((`$1::jsonb)->>'id')::int;" `
        ([ordered]@{ id = '$(''Resolve Loan'').item.json.id' })
    # Zwischen Resolve und Read kann die Zeile verschwinden -> Tool-Fehler statt stillem Ende (New-RequiredRowGate).
    $found = New-RequiredRowGate -Read $readLoan -KeyField 'loan_status' -IfName 'Loan found?' -ErrName 'Loan not found' `
        -IfPos @(770, -160) -ErrPos @(880, 240) `
        -NotFoundExpr '=The loan could not be read (it may have just been removed). Call the tool again.'

    $wg =New-FnWriteGate -Fn 'finance.fn_delete_loan' -DryPos @(880, 0) -WritePos @(2200, 0) `
        -WriteName 'Delete loan (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, r->>'action' AS action, (r->>'loan_id')::int AS loan_id, (r->>'loan_account_id')::int AS loan_account_id" `
        -Params ([ordered]@{ loan_name = '$(''Start'').item.json.loan_name' })

    # Beträge in EUR-Konvention. Die Karte gibt es nur nach ok:true des Probelaufs, also ohne gebuchte Raten: der Hinweis
    # ist deshalb fest der Hard-DELETE-Text.
    $S = "`$('Start').item.json"
    $L = "`$('Read Loan').item.json"
    $summary = New-HitlSummary -Kind delete -Pos @(1540, 0) -Title 'finance.hitl.delete_loan' -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'finance.label.loan'                   "$S.loan_name")
        (New-HitlLine 'finance.label.lender'                 "$L.lender")
        (New-HitlLine 'core.label.status'                    "$L.loan_status" -Kind enum -Enum 'finance.enum.status')
        (New-HitlLine 'finance.label.loan_amount_original'   "$L.original_amount" -Kind money -EurByModel)
        (New-HitlLine 'finance.label.remaining_debt_current' "$L.remaining_debt" -Kind money -EurByModel)
        (New-HitlLine 'finance.label.booked_instalments'     "$L.repayment_count")
        (New-HitlNote -Key 'finance.note.delete_loan_hard')
    )

    # Der Write prueft erneut, falls sich seit dem Probelauf etwas geaendert hat.
    $at = New-ApprovalTail -WriteName $wg.WriteName -Pos @(1760, 0) -RejectName 'Delete rejected' -RejectPos @(2640, 240)

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(2200, 240) 'the delete_loan action'

    $ret = Build-Return @(2640, 0) @(
        ,@('ok','true','boolean')
        ,@('action', "={{ `$('Delete loan (atomic)').item.json.action }}", 'string')
        ,@('loan_id', "={{ `$('Delete loan (atomic)').item.json.loan_id }}", 'number')
        ,@('loan_account_id', "={{ `$('Delete loan (atomic)').item.json.loan_account_id }}", 'number')
    )

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(880, -220) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_delete_loan mit denselben Werten, immer zurückgerollt. ok:false (Kredit hat gebuchte Raten) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. Nicht gefunden oder mehrdeutig endet schon vorher an Loan unique? als Tool-Fehler mit Kandidaten, über denselben Auflöser fn_resolve_loan(name, FALSE) wie die fn. ok:true -> Karte. Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 200 400

    $stickyFn = Build-Sticky 'fn_delete_loan: Hard-DELETE-if-no-repayments' @(2200, -300) `
        'Inverse von create_loan; nur Fehlanlagen' `
        'fn_delete_loan zählt gebuchte Raten (category loan_payment/principal/settlement). >0: {ok:false, reason} OHNE Write -> Delete rejected (settle_loan/set_loan nutzen). =0: löscht (Inverse von create_loan) alle Tx mit loan_id (Eröffnung + ggf. Auszahlung; Trigger rechnen Giro-/Loan-Saldo neu), Loan-Stammdaten, Rate-rp, balance-Zeile + das dedizierte Loan-Konto. Debit-/Disbursement-Konto bleiben. Nicht gefunden/mehrdeutig -> {ok:false} mit Kandidaten (fängt vorher Loan unique?; Resolver p_active_only=FALSE -> findet auch paused).' 260 520

    $nodes = @($trig, $resLoan, $rg.If, $rg.Err, $readLoan, $found.If, $found.Err) + $wg.Nodes + @($summary, $at.Request, $at.Approved, $retCancelled,
               $at.WriteOk, $at.Reject, $ret, $stickyDry, $stickyFn)

    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Resolve Loan' ) ) }
        'Resolve Loan'           = @{ main = @( ,@( E 'Loan unique?' ) ) }
        'Loan unique?'           = @{ main = @(
            @( E 'Read Loan' ),
            @( E 'Loan ambiguous' )
        ) }
        'Read Loan'              = @{ main = @( ,@( E 'Loan found?' ) ) }
        'Loan found?'            = @{ main = @(
            @( E 'Dry run' ),
            @( E 'Loan not found' )
        ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'              = @{ main = @(
            @( E 'Delete loan (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Delete loan (atomic)'   = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'              = @{ main = @(
            @( E 'Return' ),
            @( E 'Delete rejected' )
        ) }
    }

    return Build-Workflow 'agent.finance.tool_delete_loan' $nodes $conns `
        @{ Category = 'loans' }
}
