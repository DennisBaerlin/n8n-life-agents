#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_close_insurance (Versicherung beenden: Smart-Close wie close_savings_plan) ---
function Build-CloseInsurance {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('insurance_name')

    # Derselbe Resolver mit denselben Argumenten wie in der Write-fn: Karte und Write treffen dieselbe Zeile.
    $resIns = Build-Pg 'Resolve Insurance' @(220, 0) `
        "=SELECT id, hit_count, candidates FROM finance.fn_resolve_insurance((`$1::jsonb)->>'insurance_name', FALSE);" `
        ([ordered]@{ insurance_name = '$(''Start'').item.json.insurance_name' })

    $rg = New-ResolveGate -Entity 'Insurance' -ResolveName 'Resolve Insurance' -Label 'Insurance' -Field 'insurance_name' `
        -IfPos @(440, 0) -ErrPos @(660, 200) -Hint 'Ask the user which exact policy.'

    # Jahreswert aus dem heute gültigen Glied der Beitrags-Kette abgeleitet (die Police trägt keine Kopie).
    $readIns = Build-Pg 'Read Insurance' @(660, 0) `
        "=SELECT i.insurance_company, ip.full_name AS policyholder, finance.fn_annual_equivalent(abs(rc.amount), rc.schedule_interval, rc.schedule_unit, COALESCE(cardinality(rc.schedule_days_of_month), 1)) AS annual_premium, i.status::text AS ins_status FROM finance.insurances i LEFT JOIN finance.recurring_payments rc ON rc.id = finance.fn_recurring_current(i.recurring_payment_id, current_date) LEFT JOIN core.fn_household_persons() ip ON ip.person_id = i.policyholder_person_id WHERE i.id = ((`$1::jsonb)->>'id')::int;" `
        ([ordered]@{ id = '$(''Resolve Insurance'').item.json.id' })
    # Zwischen Resolve und Read kann die Zeile verschwinden -> Tool-Fehler statt stillem Ende (New-RequiredRowGate).
    $found = New-RequiredRowGate -Read $readIns -KeyField 'ins_status' -IfName 'Insurance found?' -ErrName 'Insurance not found' `
        -IfPos @(770, -160) -ErrPos @(880, 240) `
        -NotFoundExpr '=The policy could not be read (it may have just been removed). Call the tool again.'

    $wg = New-FnWriteGate -Fn 'finance.fn_close_insurance' -DryPos @(880, 0) -WritePos @(2200, 0) `
        -WriteName 'Close insurance (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, r->>'action' AS action, (r->>'tx_count')::int AS tx_count" `
        -Params ([ordered]@{ insurance_name = '$(''Start'').item.json.insurance_name' })

    # Titel, Hinweis und Buchungszahl aus dem Probelauf: action closed = Soft-Close, deleted = Hard-DELETE.
    # Jahrespraemie in EUR-Konvention. Haushalts-Police: Fallback-Text kommt aus dem Katalog (SQL liefert NULL).
    $S = "`$('Start').item.json"
    $I = "`$('Read Insurance').item.json"
    $D = "`$('Dry run').item.json.r"
    $titleVal = New-HitlValue -Kind key -Value "($D.action === 'closed' ? 'finance.hitl.close_insurance_close' : 'finance.hitl.close_insurance_delete')"
    $summary = New-HitlSummary -KindExpr "($D.action === 'closed' ? 'end' : 'delete')" -Pos @(1540, 0) -Title 'finance.hitl.close_insurance' -LinesExpr $wg.CardLinesExpr -TitleParams @{ title = $titleVal } -Lines @(
        (New-HitlLine 'finance.label.insurance'      "$S.insurance_name")
        (New-HitlLine 'finance.label.company'        "$I.insurance_company" -OmitEmpty)
        (New-HitlLine 'finance.label.policyholder'   "($I.policyholder ? 'finance.tpl.plain' : 'finance.value.household')" -Kind tpl -Params @{ value = "$I.policyholder" })
        (New-HitlLine 'finance.label.annual_contribution' "$I.annual_premium" -Kind money -EurByModel -OmitEmpty)
        (New-HitlLine 'core.label.status'            "$I.ins_status" -Kind enum -Enum 'finance.enum.insurance_status')
        (New-HitlLine 'finance.label.booked_payments' "$D.tx_count")
        (New-HitlNote -KeyExpr "($D.action === 'closed' ? 'finance.note.close_insurance_soft' : 'finance.note.close_insurance_hard')")
    )

    $at = New-ApprovalTail -WriteName $wg.WriteName -Pos @(1760, 0) -RejectName 'Close rejected' -RejectPos @(2640, 240)

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(2200, 240) 'the close_insurance action'

    $ret = Build-Return @(2640, 0) @(
        ,@('ok','true','boolean')
        ,@('action', "={{ `$('Close insurance (atomic)').item.json.action }}", 'string')
        ,@('tx_count', "={{ `$('Close insurance (atomic)').item.json.tx_count }}", 'number')
    )

    $stickyFn = Build-Sticky 'fn_close_insurance: Hard-DELETE vs. Soft-Close' @(2200, -260) `
        'Smart-Close-Guard: tx_count entscheidet' `
        'fn zählt Transaktionen über die ganze Beitrags-Kette (fn_recurring_lineage; nach einer Beitragsänderung mehrere Glieder). tx_count=0: Hard-DELETE finance.insurances, dann die ganze Kette in einem Statement (FK-Reihenfolge!); action=deleted. tx_count>0: Soft-Close — insurance.status=cancelled, alle laufenden Glieder enden heute (fn_end_recurring_chain: paused + valid_to); das Vertragsende steht nur an der Kette (WP2); action=closed. Die Karte liest action und tx_count aus dem Probelauf. Nicht gefunden/mehrdeutig -> {ok:false} mit Kandidaten (fängt vorher Insurance unique?).' 240 480

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(880, -220) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_close_insurance mit denselben Werten wie der echte Write, immer zurückgerollt. Ablehnung ok:false (korrigierbare Ablehnungen der fn; nicht gefunden oder mehrdeutig endet schon vorher an Insurance unique? als Tool-Fehler mit Kandidaten, über denselben Auflöser fn_resolve_insurance wie die fn) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte; Hinweis-Zeilen der fn (card_lines) hängen unten an. Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 220 440

    $nodes = @($trig, $resIns, $rg.If, $rg.Err, $readIns, $found.If, $found.Err) + $wg.Nodes + @($summary, $at.Request, $at.Approved, $retCancelled,
               $at.WriteOk, $at.Reject, $ret, $stickyFn,
               $stickyDry)

    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Resolve Insurance' ) ) }
        'Resolve Insurance'      = @{ main = @( ,@( E 'Insurance unique?' ) ) }
        'Insurance unique?'      = @{ main = @(
            @( E 'Read Insurance' ),
            @( E 'Insurance ambiguous' )
        ) }
        'Read Insurance'         = @{ main = @( ,@( E 'Insurance found?' ) ) }
        'Insurance found?' = @{ main = @(
            @( E 'Dry run' ),
            @( E 'Insurance not found' )
        ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'              = @{ main = @(
            @( E 'Close insurance (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Close insurance (atomic)' = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'              = @{ main = @(
            @( E 'Return' ),
            @( E 'Close rejected' )
        ) }
    }

    return Build-Workflow 'agent.finance.tool_close_insurance' $nodes $conns `
        @{ Category = 'insurance' }
}
