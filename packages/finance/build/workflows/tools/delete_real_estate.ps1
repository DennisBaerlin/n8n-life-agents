#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_delete_real_estate (Immobilie loeschen: Hard-DELETE einer Fehlanlage) ---
function Build-DeleteRealEstate {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('real_estate_name')

    $readRe = Build-Pg 'Read Property' @(220, 0) `
        "=SELECT CASE WHEN r.hit_count > 0 THEN r.hit_count END AS hits, re.current_value, rep.full_name AS owner, re.status::text AS re_status FROM finance.fn_resolve_real_estate((`$1::jsonb)->>'real_estate_name', FALSE) r LEFT JOIN finance.real_estate re ON re.id = r.id LEFT JOIN core.fn_household_persons() rep ON rep.person_id = re.owner_person_id;" `
        ([ordered]@{ real_estate_name = '$(''Start'').item.json.real_estate_name' })
    # Derselbe Auflöser wie fn_delete_real_estate. Unbekannter Name -> Tool-Fehler (New-RequiredRowGate); mehrdeutig meldet der
    # Probelauf mit Kandidaten.
    $found = New-RequiredRowGate -Read $readRe -KeyField 'hits' -IfName 'Property found?' -ErrName 'Property not found' `
        -IfPos @(330, -160) -ErrPos @(440, 240) `
        -NotFoundExpr "=No property named '{{ `$('Start').item.json.real_estate_name }}' exists. List them via postgres_select on finance.real_estate_overview and ask the user which one is meant."

    # Wert in EUR-Konvention; Haushalts-Eigentuemer-Fallback kommt aus dem Katalog (SQL liefert NULL).
    $wg = New-FnWriteGate -Fn 'finance.fn_delete_real_estate' -DryPos @(440, 0) -WritePos @(1760, 0) `
        -WriteName 'Delete property (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, r->>'action' AS action, (r->>'real_estate_id')::int AS real_estate_id" `
        -Params ([ordered]@{ real_estate_name = '$(''Start'').item.json.real_estate_name' })

    $S = "`$('Start').item.json"
    $R = "`$('Read Property').item.json"
    $summary = New-HitlSummary -Kind delete -Pos @(1100, 0) -Title 'finance.hitl.delete_real_estate' -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'finance.label.real_estate'  "$S.real_estate_name")
        (New-HitlLine 'finance.label.value'        "($R.current_value || null)" -Kind money -EurByModel)
        (New-HitlLine 'finance.label.owner'        "($R.owner ? 'finance.tpl.plain' : 'finance.value.household')" -Kind tpl -Params @{ value = "$R.owner" })
        (New-HitlLine 'core.label.status'          "$R.re_status" -Kind enum -Enum 'finance.enum.status')
        (New-HitlNote -Key 'finance.note.delete_re_hard')   # Karte nur nach bestandenem Probelauf (keine Kredite, keine Rücklage): fester Hinweis, kein eigener Zähler
    )

    $gateId = $GateId
    $reqApproval = Build-CallWorkflow 'Request Approval' @(1320, 0) $gateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })

    $ifApproved = Build-If 'Approved?' @(1540, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(1760, 240) 'the delete_real_estate action'

    # Der Write prueft erneut, falls sich seit dem Probelauf etwas geaendert hat.
    $ifWriteOk = Build-If 'Write ok?' @(1980, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'

    $errWrite = Build-ToolError 'Delete rejected' @(2200, 240) `
        "={{ `$('Delete property (atomic)').item.json.reason }}"

    $ret = Build-Return @(2200, 0) @(
        ,@('ok','true','boolean')
        ,@('action', "={{ `$('Delete property (atomic)').item.json.action }}", 'string')
        ,@('real_estate_id', "={{ `$('Delete property (atomic)').item.json.real_estate_id }}", 'number')
    )

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(440, -220) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_delete_real_estate mit denselben Werten, immer zurückgerollt. ok:false (Immobilie hat noch verknüpfte Kredite oder eine Instandhaltungsrücklage; mehrdeutig mit Kandidaten) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte mit festem Hinweis (es hängt nichts daran). Nicht gefunden fängt vorher das Found?-Gate als Tool-Fehler (derselbe Auflöser wie die fn). Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 200 400

    $stickyFn = Build-Sticky 'fn_delete_real_estate: Hard-DELETE-if-empty' @(1760, -260) `
        'Löschen nur ohne Kredite und Rücklage' `
        'fn zählt verknüpfte Kredite (finance.loans.real_estate_id) und Instandhaltungsrücklagen (savings_goals.real_estate_id, jeder Status). Eins davon > 0: {ok:false, reason, loan_count bzw. reserve_count} OHNE Write -> Delete rejected. Sonst DELETE finance.real_estate; action=deleted. Nicht gefunden/mehrdeutig: {ok:false, code}. Kein Soft-Close: der Status sold entsteht nur mit der Verkaufsbuchung (tool_sell_real_estate).' 240 500

    $nodes = @($trig, $readRe, $found.If, $found.Err) + $wg.Nodes + @($summary, $reqApproval, $ifApproved, $retCancelled,
               $ifWriteOk, $errWrite, $ret, $stickyDry, $stickyFn)

    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Read Property' ) ) }
        'Read Property'          = @{ main = @( ,@( E 'Property found?' ) ) }
        'Property found?'        = @{ main = @(
            @( E 'Dry run' ),
            @( E 'Property not found' )
        ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'              = @{ main = @(
            @( E 'Delete property (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Delete property (atomic)' = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'              = @{ main = @(
            @( E 'Return' ),
            @( E 'Delete rejected' )
        ) }
    }

    return Build-Workflow 'agent.finance.tool_delete_real_estate' $nodes $conns `
        @{ Category = 'real_estate' }
}
