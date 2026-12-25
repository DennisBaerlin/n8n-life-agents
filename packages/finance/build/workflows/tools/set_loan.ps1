#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_set_loan (set_*: Kredit-Konditionen/Status aendern) ---
function Build-SetLoan {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('loan_name','new_name','lender','borrower_person','interest_rate',
                           'interest_rate_fixed_until','term_end_date','monthly_annuity','schedule_day_of_month',
                           'effective_from','original_amount','disbursement_date','status','notes')

    # Resolve ueber alle Status (auch paused/refinanced -> reaktivieren/markieren moeglich); inline,
    # da fn_resolve_loan nur active liefert.
    $resLoan = Build-Pg 'Resolve Loan' @(220, 0) `
        "=SELECT (CASE WHEN count(*) = 1 THEN min(id) END)::int AS id, count(*)::int AS hit_count, COALESCE(jsonb_agg(jsonb_build_object('id', id, 'name', name, 'lender', lender, 'status', status) ORDER BY id), '[]'::jsonb) AS candidates FROM finance.loans WHERE name = (`$1::jsonb)->>'loan_name';" `
        ([ordered]@{ loan_name = '$(''Start'').item.json.loan_name' })

    $ifLoan = Build-If 'Loan unique?' @(440, 0) "={{ `$json.hit_count }}" '1'

    $errLoan = Build-ToolError 'Loan ambiguous' @(660, 200) `
        "=Loan '{{ `$('Start').item.json.loan_name }}' resolves to {{ `$('Resolve Loan').item.json.hit_count }} matches. Candidates: {{ JSON.stringify(`$('Resolve Loan').item.json.candidates) }}. Ask the user which exact loan."

    $readCur = Build-Pg 'Read Current' @(660, 0) `
        "=SELECT interest_rate, monthly_annuity, status::text AS status FROM finance.loan_overview WHERE id = ((`$1::jsonb)->>'id')::int;" `
        ([ordered]@{ id = '$(''Resolve Loan'').item.json.id' })

    # Optionalen Kreditnehmer-Wechsel aufloesen (Name -> Slug; leer = unveraendert).
    $resPerson = Build-ResolvePerson 'Resolve Person' @(880, 360) 'borrower_person'

    $ifPersonBad = Build-If 'Person invalid?' @(1100, 360) `
        "={{ !!`$('Start').item.json.borrower_person && `$('Resolve Person').item.json.hit_count !== 1 }}" 'true' 'equals' 'boolean'

    $errPerson = Build-ToolError 'Person unresolved' @(1320, 480) `
        "=The borrower '{{ `$('Start').item.json.borrower_person }}' could not be uniquely resolved ({{ `$('Resolve Person').item.json.hit_count }} match(es)). Candidates: {{ JSON.stringify(`$('Resolve Person').item.json.candidates) }}. Ask which household member."

    $wg = New-FnWriteGate -Fn 'finance.fn_set_loan' -DryPos @(880, 0) -WritePos @(2200, 0) `
        -WriteName 'Set loan (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, (r->>'loan_id')::int AS loan_id, (r->>'recurring_payment_id')::int AS recurring_payment_id, r->>'effective_from' AS effective_from, r->>'later_planned' AS later_planned, r->>'interest_later' AS interest_later, (r->>'balance_at_fixed_until')::numeric AS balance_at_fixed_until, (r->>'balance_at_term_end')::numeric AS balance_at_term_end, r->>'next_due' AS next_due, (r->>'next_due_amount')::numeric AS next_due_amount" `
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
        (New-HitlLine 'finance.label.interest_rate'   "'finance.tpl.percent_change'" -Kind tpl -Params @{ from = "$R.interest_rate"; to = "$S.interest_rate" } -If "($S.interest_rate && !$D.interest_later)")   # interest_later: Zins und Zinsbindung bleiben draussen, die Zeile dazu kommt aus card_lines
        (New-HitlLine 'finance.label.monthly_instalment'    "($D.previous_planned ? 'finance.tpl.change_planned' : 'finance.tpl.change')" -Kind tpl -If "$S.monthly_annuity" -Params @{
            from = (New-HitlValue -Kind money -Value "($D.previous_amount || $R.monthly_annuity)" -EurByModel)   # kann eine geplante Rate sein
            to   = (New-HitlValue -Kind money -Value "$S.monthly_annuity" -EurByModel) })
        (New-HitlLine 'finance.label.debit_day'       $dom -Kind tpl -Params @{ day = "$S.schedule_day_of_month" } -If "$S.schedule_day_of_month")
        # Stichtag der neuen Rate/des neuen Tags aus dem Probelauf (genannt oder naechster offener Termin)
        (New-HitlLine 'finance.label.effective_from'  "$D.effective_from" -Kind date -If "($S.monthly_annuity || $S.schedule_day_of_month)" -OmitEmpty)
        (Get-FinanceNextDueLine 'finance.label.next_payment' "$D.next_due" "$D.next_due_amount" -NotOn "$D.effective_from")   # nur wenn die Rate wieder laeuft
        (New-HitlLine 'finance.label.loan_amount_original' "$S.original_amount" -Kind money -EurByModel -If "$S.original_amount")
        (New-HitlLine 'finance.label.disbursement_date' (Get-DryEffectiveExpr 'disbursement_date') -Kind date -If "$S.disbursement_date")
        (New-HitlLine 'finance.label.fixed_until'     (Get-DryEffectiveExpr 'interest_rate_fixed_until') -Kind date -If "($S.interest_rate_fixed_until && !$D.interest_later)")
        (New-HitlLine 'finance.label.term_end'        (Get-DryEffectiveExpr 'term_end_date') -Kind date -If "$S.term_end_date")
        (New-HitlLine 'finance.label.balance_projected_fixed_until' "$D.balance_at_fixed_until" -Kind money -EurByModel -OmitEmpty)
        (New-HitlLine 'finance.label.balance_projected_term_end'    "$D.balance_at_term_end" -Kind money -EurByModel -OmitEmpty)
        (New-HitlLine 'core.label.status'             "'finance.tpl.change'" -Kind tpl -If "$S.status" -Params @{
            from = (New-HitlValue -Kind enum -Value "$R.status" -Enum 'finance.enum.status')
            to   = (New-HitlValue -Kind enum -Value "$S.status" -Enum 'finance.enum.status') })
        (New-HitlLine 'core.label.note'               "$S.notes" -If "$S.notes")
    )

    $reqApproval = Build-CallWorkflow 'Request Approval' @(1760, 0) $gateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })

    $ifApproved = Build-If 'Approved?' @(1980, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(2200, 240) 'the set_loan action'

    $ifWriteOk = Build-If 'Write ok?' @(2420, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'

    $errWrite = Build-ToolError 'Update rejected' @(2640, 240) `
        "={{ `$('Set loan (atomic)').item.json.reason }}"

    $ret = Build-Return @(2640, 0) @(
        ,@('ok','true','boolean')
        ,@('loan_id', "={{ `$('Set loan (atomic)').item.json.loan_id }}", 'number')
        ,@('recurring_payment_id', "={{ `$('Set loan (atomic)').item.json.recurring_payment_id }}", 'number')
        ,@('effective_from', "={{ `$('Set loan (atomic)').item.json.effective_from }}", 'string')
        ,@('later_planned', "={{ `$('Set loan (atomic)').item.json.later_planned }}", 'string')
        # effective leert den Zins fuer den Write: dass er draussen blieb, weiss nur noch der Probelauf
        ,@('interest_later', "={{ `$('Dry run').item.json.r.interest_later || `$('Set loan (atomic)').item.json.interest_later || '' }}", 'string')
        ,@('balance_at_fixed_until', "={{ `$('Set loan (atomic)').item.json.balance_at_fixed_until }}", 'number')
        ,@('balance_at_term_end', "={{ `$('Set loan (atomic)').item.json.balance_at_term_end }}", 'number')
        ,@('next_due', "={{ `$('Set loan (atomic)').item.json.next_due }}", 'string')
        ,@('next_due_amount', "={{ `$('Set loan (atomic)').item.json.next_due_amount }}", 'number')
    )

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(880, -220) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_set_loan mit denselben Werten, immer zurückgerollt; liefert bisherige Rate, Stichtag der neuen Rate, Hinweise zu geplanten Änderungen und die voraussichtliche Restschuld für die Karte. ok:false (negativer Zins, Rate <= 0, aktiver Kredit ohne Rate, Rate ohne ersten Termin, Rate unter dem Monatszins, Ursprungswerte bei frischem Kredit/Datum in der Zukunft/Betrag unter der Eröffnungs-Restschuld, Laufzeitende vor Zinsbindung, planned_change = welche geplante Änderung ist gemeint?, interest_not_yet = eine offene Rate trägt noch den alten Zins) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte. Echte Exception (CHECK) -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 200 420

    $stickyOv = Build-Sticky 'Doc set_loan' @(2200, -260) `
        'fn_set_loan: Konditionen + Raten-Kette + Status-Kaskade' `
        'Rate und Abbuchungstag stehen NUR an der Raten-Kette (WP2): Änderung über fn_change_owned_terms (Korrektur direkt nach der Anlage oder an einer geplanten Änderung in place, sonst neues Glied ab effective_from, alte Rate bleibt Historie); Kredit ohne Rate + Rate -> neue Kette ab effective_from. Kreditbetrag/Auszahlungsdatum nur bei zum Stichtag eröffneten Krediten (keine Buchung hängt daran). Umbenennung führt Kreditrate <Name> und das Kreditkonto mit. Status paused/paid_off/refinanced -> laufende Glieder paused; wieder active -> die Kette läuft ab heute weiter, Raten der Pause werden übersprungen (Karte nennt sie und die nächste Rate). Ein Zins mit späterem Beginn wird nicht gespeichert (interest_later, effective leert Zins und Zinsbindung): Der Kredit kennt nur einen. Zins/Tilgung je Rate liefert loan_overview LIVE aus der Restschuld. Umschuldungs-Mehrschritt NICHT hier.' 240 520

    $nodes = @($trig, $resLoan, $ifLoan, $errLoan, $readCur, $resPerson, $ifPersonBad, $errPerson) + $wg.Nodes + @($summary, $reqApproval,
               $ifApproved, $retCancelled, $ifWriteOk, $errWrite, $ret, $stickyDry, $stickyOv)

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
