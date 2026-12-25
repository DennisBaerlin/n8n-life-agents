#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- agent.estate.tool_create_special_asset (create_ + Pflicht-Dubletten-Node) --------
# Legt einen neuen Sonderfall-Stub an (erkennen + ehrlich verweisen).
# Geschlossene Typ-Liste ohne other (jeder Typ mappt auf eine Checklisten-Condition des Ereignisfalls).
# HITL owner_info. adults_only-DB-Backstop in der fn. Cred = estate_rw.
function Build-EstateCreateSpecialAsset {
    $CRED_POSTGRES = $CRED_ESTATE_RW
    $trig = Build-Trigger @('owner_person','asset_type','description','notes')

    $checkDup = Build-Pg 'Check duplicate' @(220, 180) `
        "=SELECT hit_count FROM estate.fn_resolve_special_asset((`$1::jsonb)->>'description', (`$1::jsonb)->>'asset_type',
            COALESCE(NULLIF((`$1::jsonb)->>'owner_person_id', ''), 'household'));" `
        ([ordered]@{ description = '$(''Start'').item.json.description'; asset_type = '$(''Start'').item.json.asset_type'
            owner_person_id = '$(''Resolve Person'').item.json.person_id' })
    $ifExists = Build-If 'Asset exists?' @(440, 180) `
        "={{ `$('Check duplicate').item.json.hit_count }}" '1' 'largerEqual' 'number'
    $errExists = Build-ToolError 'Asset exists' @(660, 320) `
        "=A special asset with this description already exists for {{ `$('Resolve Person').item.json.full_name || 'the household' }}. I will NOT create a duplicate. If it belongs to another member, pass that person as owner_person. Use the delete tool to remove it if it no longer applies, or a distinct description."

    $resPerson = Build-ResolvePerson 'Resolve Person' @(220, -200) 'owner_person'
    $ifPersonBad = Build-If 'Person invalid?' @(440, -200) `
        "={{ !!`$('Start').item.json.owner_person && `$('Resolve Person').item.json.hit_count !== 1 }}" 'true' 'equals' 'boolean'
    $errPerson = Build-ToolError 'Person unresolved' @(660, -300) `
        "=The person '{{ `$('Start').item.json.owner_person }}' could not be uniquely resolved. Ask which household member, or leave empty for a household asset."

    $S  = "`$('Start').item.json"
    $RP = "`$('Resolve Person').item.json"
    # estate.fn_create_special_asset laeuft als Probelauf vor der Karte; derselbe Param-Satz geht nach dem Gate in den echten Write.
    $wg = New-FnWriteGate -Fn 'estate.fn_create_special_asset' -DryPos @(660, 0) -WritePos @(1980, 0) `
        -WriteName 'Create asset (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, (r->>'special_asset_id')::bigint AS special_asset_id" `
        -Params ([ordered]@{
            chat_id         = '$(''Start'').item.json.chat_id'
            owner_person_id = '$(''Resolve Person'').item.json.person_id'
            asset_type      = '$(''Start'').item.json.asset_type'
            description     = '$(''Start'').item.json.description'
            notes           = '$(''Start'').item.json.notes'
        })
    $summary = New-HitlSummary -Kind create -Pos @(1320, 0) -Title 'estate.hitl.create_special_asset' -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'core.label.type'        "$S.asset_type" -Kind enum -Enum 'estate.enum.asset_type')
        (New-HitlLine 'core.label.description' "$S.description")
        (New-HitlLine 'core.label.person'      "$RP.full_name" -If "$RP.full_name")
        (New-HitlLine 'core.label.person'      "'estate.value.household'" -Kind key -If "!$RP.full_name")
        (New-HitlLine 'estate.label.notes'     "$S.notes" -OmitEmpty)
        (New-HitlNote -Key 'estate.note.special_asset_legal')
    )
    $reqApproval = Build-CallWorkflow 'Request Approval' @(1540, 0) $GateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })
    $ifApproved = Build-If 'Approved?' @(1760, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'
    $retCancelled = Build-ToolCancelled 'Return cancelled' @(1980, 200) 'the create_special_asset action'
    $ifWriteOk = Build-If 'Write ok?' @(2200, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'
    $errWrite = Build-ToolError 'Asset rejected' @(2420, 200) "={{ `$('Create asset (atomic)').item.json.reason }}"
    $ret = Build-Return @(2420, 0) @(
        ,@('ok','true','boolean')
        ,@('special_asset_id', "={{ `$('Create asset (atomic)').item.json.special_asset_id }}", 'number')
    )
    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(880, -320) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = estate.fn_create_special_asset mit denselben Werten, immer zurückgerollt. ok:false (z. B. Pflichtfeld fehlt, Typ nicht in der geschlossenen Liste, Person nicht erwachsen/berechtigt) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte. Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 300 400
    $stickyFn = Build-Sticky 'create_ + adults_only + geschlossene Liste' @(1980, -280) `
        'estate.fn_create_special_asset (atomar, 1 INSERT) — kein other' `
        'Pflicht-Dubletten-Node (Beschreibung+Typ derselben Person, leer = Haushalt) blockt VOR dem Gate. estate.fn_create_special_asset schreibt atomar; adults_only-DB-Backstop. Geschlossene asset_type-Liste OHNE other (jeder Typ mappt auf eine WS-3-Checklisten-Condition; ein offener Typ löste still nichts aus). updated_at pflegt der Touch-Trigger.' 250 540
    $nodes = @($trig, $checkDup, $ifExists, $errExists, $resPerson, $ifPersonBad, $errPerson) + $wg.Nodes + @(
               $summary, $reqApproval, $ifApproved, $retCancelled, $ifWriteOk, $errWrite, $ret, $stickyDry, $stickyFn)
    # clone-lint: ok nur Knotenliste und Verdrahtung der create_-Werkzeuge, keine Logik
    $conns = [ordered]@{
        'Start'                 = @{ main = @( ,@( E 'Resolve Person' ) ) }
        'Check duplicate'       = @{ main = @( ,@( E 'Asset exists?' ) ) }
        'Asset exists?'         = @{ main = @(
            @( E 'Asset exists' ),
            @( E 'Dry run' )
        ) }
        # clone-lint: ok nur die Verdrahtung der create_-Werkzeuge, keine Logik
        'Resolve Person'        = @{ main = @( ,@( E 'Person invalid?' ) ) }
        'Person invalid?'       = @{ main = @(
            @( E 'Person unresolved' ),
            @( E 'Check duplicate' )
        ) }
        'Dry run'               = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'           = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary'= @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'      = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'             = @{ main = @(
            @( E 'Create asset (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Create asset (atomic)' = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'             = @{ main = @(
            @( E 'Return' ),
            @( E 'Asset rejected' )
        ) }
    }
    return Build-Workflow 'agent.estate.tool_create_special_asset' $nodes $conns `
        @{ Category = 'register' }
}
