#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- agent.estate.tool_delete_special_asset (delete_ = Hard-DELETE) --------------------
# Loescht einen Sonderfall-Stub (verkauft/abgegeben — Stubs haben keinen Lifecycle-Status; ein
# verkauftes Fahrzeug muss raus, sonst falsche Checklisten-Tasks im Ereignisfall). Resolve (Beschreibung +
# optional Typ) -> unique? vor dem Gate. HITL owner_approval. adults_only-DB-Backstop. estate_rw.
function Build-EstateDeleteSpecialAsset {
    $CRED_POSTGRES = $CRED_ESTATE_RW
    $trig = Build-Trigger @('description','asset_type')

    $resolve = Build-Pg 'Resolve Asset' @(220, 0) `
        "=SELECT id, hit_count, candidates FROM estate.fn_resolve_special_asset((`$1::jsonb)->>'description', NULLIF((`$1::jsonb)->>'asset_type',''));" `
        ([ordered]@{ description = '$(''Start'').item.json.description'; asset_type = '$(''Start'').item.json.asset_type' })
    $rg = New-ResolveGate -Entity 'Asset' -ResolveName 'Resolve Asset' -Label 'The special asset' -Field 'description' `
        -IfPos @(440, 0) -ErrPos @(660, 200) -Hint 'Ask which one (add the type), or check the description.'

    $S = "`$('Start').item.json"
    # estate.fn_delete_special_asset laeuft als Probelauf vor der Karte; derselbe Param-Satz geht nach dem Gate in den echten Write.
    $wg = New-FnWriteGate -Fn 'estate.fn_delete_special_asset' -DryPos @(660, 0) -WritePos @(1980, 0) `
        -WriteName 'Delete asset (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, r->>'action' AS action, (r->>'special_asset_id')::bigint AS special_asset_id" `
        -Params ([ordered]@{
            chat_id     = '$(''Start'').item.json.chat_id'
            description = '$(''Start'').item.json.description'
            asset_type  = '$(''Start'').item.json.asset_type'
        })
    $summary = New-HitlSummary -Kind delete -Pos @(1320, 0) -Title 'estate.hitl.delete_special_asset' -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'core.label.description' "$S.description")
        (New-HitlLine 'core.label.type'        "$S.asset_type" -Kind enum -Enum 'estate.enum.asset_type' -If "$S.asset_type")
        (New-HitlNote -Key 'estate.note.special_asset_deleted')
    )
    $at = New-ApprovalTail -WriteName $wg.WriteName -Pos @(1540, 0) -RejectName 'Delete rejected' -RejectPos @(2420, 200)
    $retCancelled = Build-ToolCancelled 'Return cancelled' @(1980, 200) 'the delete_special_asset action'
    $ret = Build-Return @(2420, 0) @(
        ,@('ok','true','boolean')
        ,@('action', "={{ `$('Delete asset (atomic)').item.json.action }}", 'string')
        ,@('special_asset_id', "={{ `$('Delete asset (atomic)').item.json.special_asset_id }}", 'number')
    )
    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(660, -240) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = estate.fn_delete_special_asset mit denselben Werten, immer zurückgerollt (das Löschen bleibt NICHT stehen). ok:false (z. B. Person nicht erwachsen/berechtigt) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte. Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 300 400
    $stickyFn = Build-Sticky 'delete_ Hard-DELETE + adults_only' @(1980, -240) `
        'estate.fn_delete_special_asset (Hard-DELETE)' `
        'Resolve (Beschreibung + optional Typ) -> Asset unique? VOR dem Gate (0/>1 -> Rückfrage). estate.fn_delete_special_asset löscht hart (Stubs haben keinen Lifecycle-Status -> ein verkauftes/abgegebenes Objekt MUSS raus, sonst falsche WS-3-Checklisten-Tasks); re-resolvt intern; adults_only-DB-Backstop; not-found/ambig = RAISE.' 250 540
    $nodes = @($trig, $resolve, $rg.If, $rg.Err) + $wg.Nodes + @($summary, $at.Request, $at.Approved,
               $retCancelled, $at.WriteOk, $at.Reject, $ret, $stickyDry, $stickyFn)
    $conns = [ordered]@{
        'Start'                 = @{ main = @( ,@( E 'Resolve Asset' ) ) }
        'Resolve Asset'         = @{ main = @( ,@( E 'Asset unique?' ) ) }
        'Asset unique?'         = @{ main = @(
            @( E 'Dry run' ),
            @( E 'Asset ambiguous' )
        ) }
        'Dry run'               = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'           = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary'= @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'      = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'             = @{ main = @(
            @( E 'Delete asset (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Delete asset (atomic)' = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'             = @{ main = @(
            @( E 'Return' ),
            @( E 'Delete rejected' )
        ) }
    }
    return Build-Workflow 'agent.estate.tool_delete_special_asset' $nodes $conns `
        @{ Category = 'register' }
}
