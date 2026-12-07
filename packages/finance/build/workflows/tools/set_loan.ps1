#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_set_loan (set_*: Kredit-Konditionen/Status aendern) ---
function Build-SetLoan {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('loan_name','new_name','lender','borrower_person','interest_rate',
                           'interest_rate_fixed_until','term_end_date','monthly_annuity','schedule_day_of_month',
                           'effective_from','original_amount','disbursement_date','status','notes')

    # p_active_only FALSE = alle Status: ein pausierter oder umgeschuldeter Kredit bleibt änderbar (reaktivieren, markieren).
    $resLoan = Build-Pg 'Resolve Loan' @(220, 0) `
        "=SELECT loan_id AS id, hit_count, candidates FROM finance.fn_resolve_loan((`$1::jsonb)->>'loan_name', FALSE);" `
        ([ordered]@{ loan_name = '$(''Start'').item.json.loan_name' })

    $rg = New-ResolveGate -Entity 'Loan' -ResolveName 'Resolve Loan' -Label 'Loan' -Field 'loan_name' `
        -IfPos @(440, 0) -ErrPos @(660, 200) -Hint 'Ask the user which exact loan.'

    $readCur = Build-Pg 'Read Current' @(660, 0) `
        "=SELECT interest_rate, monthly_annuity, status::text AS status FROM finance.loan_overview WHERE id = ((`$1::jsonb)->>'id')::int;" `
        ([ordered]@{ id = '$(''Resolve Loan'').item.json.id' })

    # Optionalen Kreditnehmer-Wechsel aufloesen (Name -> Slug; leer = unveraendert).
    $pg = New-PersonGate -Field 'borrower_person' -Label 'borrower' -Pos @(880, 360) -ErrPos @(1320, 480) `
        -Hint 'Ask which household member.'

    $wg = New-FnWriteGate -Fn 'finance.fn_set_loan' -DryPos @(880, 0) -WritePos @(2200, 0) `
        -WriteName 'Set loan (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, (r->>'loan_id')::int AS loan_id, (r->>'recurring_payment_id')::int AS recurring_payment_id, r->>'effective_from' AS effective_from, (r->>'balance_at_fixed_until')::numeric AS balance_at_fixed_until, (r->>'balance_at_term_end')::numeric AS balance_at_term_end" `
        -Params ([ordered]@{
            loan_id                   = '$(''Resolve Loan'').item.json.id'
            name                      = '$(''Start'').item.json.new_name'
            lender                    = '$(''Start'').item.json.lender'
            borrower_person_id        = '$(''Resolve Person'').item.json.person_id'
            interest_rate             = '$(''Start'').item.json.interest_rate'
            interest_rate_fixed_until = '$(''Start'').item.json.interest_rate_fixed_until'
            term_end_date             = '$(''Start'').item.json.term_end_date'
            monthly_annuity           = '$(''Start'').item.json.monthly_annuity'
            schedule_day_of_month      = '$(''Start'').item.json.schedule_day_of_month'
            effective_from            = '$(''Start'').item.json.effective_from'
            original_amount           = '$(''Start'').item.json.original_amount'
            disbursement_date         = '$(''Start'').item.json.disbursement_date'
            status                    = '$(''Start'').item.json.status'
            notes                     = '$(''Start'').item.json.notes'
        })

    # Nur gelieferte Felder (-If je Zeile). Monatsrate in EUR-Konvention.
    $S = "`$('Start').item.json"
    $R = "`$('Read Current').item.json"
    $P = "`$('Resolve Person').item.json"
    $D = "`$('Dry run').item.json.r"
    $dom = Get-FinanceDomTpl "$S.schedule_day_of_month"
    $summary = New-HitlSummary -Kind change -Pos @(1540, 0) -Title 'finance.hitl.set_loan' -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'finance.label.loan'            "$S.loan_name")
        (New-HitlLine 'finance.label.new_name'        "$S.new_name" -If "$S.new_name")
        (New-HitlLine 'finance.label.borrower_person' "($P.full_name || $S.borrower_person)" -If "$S.borrower_person")
        (New-HitlLine 'finance.label.interest_rate'   "'finance.tpl.percent_change'" -Kind tpl -Params @{ from = "$R.interest_rate"; to = "$S.interest_rate" } -If "$S.interest_rate")
        (New-HitlLine 'finance.label.monthly_instalment'    "'finance.tpl.change'" -Kind tpl -If "$S.monthly_annuity" -Params @{
            from = (New-HitlValue -Kind money -Value "$R.monthly_annuity" -EurByModel)
            to   = (New-HitlValue -Kind money -Value "$S.monthly_annuity" -EurByModel) })
        (New-HitlLine 'finance.label.debit_day'       $dom -Kind tpl -Params @{ day = "$S.schedule_day_of_month" } -If "$S.schedule_day_of_month")
        # Stichtag der neuen Rate/des neuen Tags aus dem Probelauf (genannt oder naechster offener Termin)
        (New-HitlLine 'finance.label.effective_from'  "$D.effective_from" -Kind date -If "($S.monthly_annuity || $S.schedule_day_of_month)" -OmitEmpty)
        (New-HitlLine 'finance.label.loan_amount_original' "$S.original_amount" -Kind money -EurByModel -If "$S.original_amount")
        (New-HitlLine 'finance.label.disbursement_date' (Get-DryEffectiveExpr 'disbursement_date') -Kind date -If "$S.disbursement_date")
        (New-HitlLine 'finance.label.fixed_until'     (Get-DryEffectiveExpr 'interest_rate_fixed_until') -Kind date -If "$S.interest_rate_fixed_until")
        (New-HitlLine 'finance.label.term_end'        (Get-DryEffectiveExpr 'term_end_date') -Kind date -If "$S.term_end_date")
        (New-HitlLine 'finance.label.balance_projected_fixed_until' "$D.balance_at_fixed_until" -Kind money -EurByModel -OmitEmpty)
        (New-HitlLine 'finance.label.balance_projected_term_end'    "$D.balance_at_term_end" -Kind money -EurByModel -OmitEmpty)
        (New-HitlLine 'core.label.status'             "'finance.tpl.change'" -Kind tpl -If "$S.status" -Params @{
            from = (New-HitlValue -Kind enum -Value "$R.status" -Enum 'finance.enum.status')
            to   = (New-HitlValue -Kind enum -Value "$S.status" -Enum 'finance.enum.status') })
        (New-HitlLine 'core.label.note'               "$S.notes" -If "$S.notes")
    )

    $at = New-ApprovalTail -WriteName $wg.WriteName -Pos @(1760, 0) -RejectName 'Update rejected' -RejectPos @(2640, 240)

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(2200, 240) 'the set_loan action'

    $ret = Build-Return @(2640, 0) @(
        ,@('ok','true','boolean')
        ,@('loan_id', "={{ `$('Set loan (atomic)').item.json.loan_id }}", 'number')
        ,@('recurring_payment_id', "={{ `$('Set loan (atomic)').item.json.recurring_payment_id }}", 'number')
        ,@('effective_from', "={{ `$('Set loan (atomic)').item.json.effective_from }}", 'string')
        ,@('balance_at_fixed_until', "={{ `$('Set loan (atomic)').item.json.balance_at_fixed_until }}", 'number')
        ,@('balance_at_term_end', "={{ `$('Set loan (atomic)').item.json.balance_at_term_end }}", 'number')
    )

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(880, -220) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_set_loan mit denselben Werten, immer zurückgerollt; liefert Stichtag der neuen Rate und die voraussichtliche Restschuld für die Karte. ok:false (negativer Zins, Rate <= 0, aktiver Kredit ohne Rate, Rate ohne ersten Termin, Rate unter dem Monatszins, Ursprungswerte bei frischem Kredit/Datum in der Zukunft/Betrag unter der Eröffnungs-Restschuld, Laufzeitende vor Zinsbindung) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte. Echte Exception (CHECK) -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 200 420

    $stickyOv = Build-Sticky 'Doc set_loan' @(2200, -260) `
        'fn_set_loan: Konditionen + Raten-Kette + Status-Kaskade' `
        'Rate und Abbuchungstag stehen NUR an der Raten-Kette (WP2): Änderung über fn_change_owned_recurring (Korrektur direkt nach der Anlage in place, sonst neues Glied ab effective_from, alte Rate bleibt Historie); Kredit ohne Rate + Rate -> neue Kette ab effective_from. Kreditbetrag/Auszahlungsdatum nur bei zum Stichtag eröffneten Krediten (keine Buchung hängt daran). Umbenennung führt Kreditrate <Name> und das Kreditkonto mit. Status paused/paid_off/refinanced -> laufende Glieder paused. Zins/Tilgung je Rate liefert loan_overview LIVE aus der Restschuld. Umschuldungs-Mehrschritt NICHT hier.' 240 520

    $nodes = @($trig, $resLoan, $rg.If, $rg.Err, $readCur, $pg.Resolve, $pg.If, $pg.Err) + $wg.Nodes + @($summary, $at.Request,
               $at.Approved, $retCancelled, $at.WriteOk, $at.Reject, $ret, $stickyDry, $stickyOv)

    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Resolve Loan' ) ) }
        'Resolve Loan'           = @{ main = @( ,@( E 'Loan unique?' ) ) }
        'Loan unique?'           = @{ main = @(
            @( E 'Read Current' ),
            @( E 'Loan ambiguous' )
        ) }
        'Read Current'           = @{ main = @( ,@( E 'Resolve Person' ) ) }
        'Resolve Person'         = @{ main = @( ,@( E 'Person invalid?' ) ) }
        'Person invalid?'        = @{ main = @(
            @( E 'Person unresolved' ),
            @( E 'Dry run' )
        ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'              = @{ main = @(
            @( E 'Set loan (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Set loan (atomic)'      = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'              = @{ main = @(
            @( E 'Return' ),
            @( E 'Update rejected' )
        ) }
    }

    return Build-Workflow 'agent.finance.tool_set_loan' $nodes $conns `
        @{ Category = 'loans' }
}
