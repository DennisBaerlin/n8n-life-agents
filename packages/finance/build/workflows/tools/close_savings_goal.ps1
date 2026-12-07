#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_close_savings_goal (Sparziel beenden: Smart-Close wie close_savings_plan) ---
function Build-CloseSavingsGoal {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('savings_goal_name','outcome','force')

    # Derselbe Resolver mit denselben Argumenten wie in der Write-fn: Karte und Write treffen dieselbe Zeile.
    $resGoal = Build-Pg 'Resolve Savings Goal' @(220, 0) `
        "=SELECT id, hit_count, candidates FROM finance.fn_resolve_savings_goal((`$1::jsonb)->>'savings_goal_name', FALSE);" `
        ([ordered]@{ savings_goal_name = '$(''Start'').item.json.savings_goal_name' })

    $ifUnique = Build-If 'Savings Goal unique?' @(440, 0) "={{ `$json.hit_count }}" '1'

    $errAmbiguous = Build-ToolError 'Savings Goal ambiguous' @(660, 200) `
        "=Savings goal '{{ `$('Start').item.json.savings_goal_name }}' resolves to {{ `$('Resolve Savings Goal').item.json.hit_count }} matches. Candidates: {{ JSON.stringify(`$('Resolve Savings Goal').item.json.candidates) }}. Ask the user which exact goal."

    $readGoal = Build-Pg 'Read Goal' @(660, 0) `
        "=SELECT g.target_amount, g.target_date::text AS target_date, g.status::text AS goal_status, COALESCE((SELECT current_amount FROM finance.savings_goal_progress p WHERE p.id = g.id), 0) AS current_amount FROM finance.savings_goals g WHERE g.id = ((`$1::jsonb)->>'id')::int;" `
        ([ordered]@{ id = '$(''Resolve Savings Goal'').item.json.id' })

    $wg = New-FnWriteGate -Fn 'finance.fn_close_savings_goal' -DryPos @(880, 0) -WritePos @(2200, 0) `
        -WriteName 'Close goal (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, r->>'action' AS action, r->>'status' AS status, (r->>'tx_count')::int AS tx_count" `
        -Params ([ordered]@{
            savings_goal_name = '$(''Start'').item.json.savings_goal_name'
            outcome           = '$(''Start'').item.json.outcome'
            force             = '$(''Start'').item.json.force'
        })

    # Titel, Hinweis und Zahl der Bewegungen aus dem Probelauf: action deleted = Hard-DELETE (keine Historie, auch bei
    # outcome completed), sonst status completed (erfüllt) oder cancelled (abgebrochen, Zuordnungen frei);
    # reserve_left = Achtung-Hinweis bei completed mit Restreserve (nur mit force erreichbar).
    # Zielbetrag/Reservebestand (EUR-Konvention), Zieldatum ISO aus dem SELECT.
    $S = "`$('Start').item.json"
    $G = "`$('Read Goal').item.json"
    $D = "`$('Dry run').item.json.r"
    $deleted = "($D.action === 'deleted')"
    $done = "($D.status === 'completed')"
    $titleVal = New-HitlValue -Kind key -Value "($deleted ? 'finance.hitl.close_savings_goal_deleted' : ($done ? 'finance.hitl.close_savings_goal_completed' : 'finance.hitl.close_savings_goal_cancelled'))"
    $noteKey = "($deleted ? 'finance.note.close_goal_delete' : ($done ? ($D.reserve_left ? 'finance.note.close_goal_reserve_left' : 'finance.note.close_goal_done') : 'finance.note.close_goal_cancel'))"
    $summary = New-HitlSummary -KindExpr "($deleted ? 'delete' : 'end')" -Pos @(1540, 0) -Title 'finance.hitl.close_savings_goal' -LinesExpr $wg.CardLinesExpr -TitleParams @{ title = $titleVal } -Lines @(
        (New-HitlLine 'finance.label.savings_goal'    "$S.savings_goal_name")
        (New-HitlLine 'finance.label.target_amount'   "$G.target_amount" -Kind money -EurByModel)
        (New-HitlLine 'finance.label.target_date'     "$G.target_date" -Kind date)
        (New-HitlLine 'core.label.status'             "$G.goal_status" -Kind enum -Enum 'finance.enum.status')
        (New-HitlLine 'finance.label.reserve_balance' "$G.current_amount" -Kind money -EurByModel)
        (New-HitlLine 'finance.label.booked_movements' "$D.tx_count")
        (New-HitlNote -KeyExpr $noteKey)
    )

    $reqApproval = Build-CallWorkflow 'Request Approval' @(1760, 0) $gateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })

    $ifApproved = Build-If 'Approved?' @(1980, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(2200, 240) 'the close_savings_goal action'


    $ifWriteOk = Build-If 'Write ok?' @(2420, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'

    $errWrite = Build-ToolError 'Close rejected' @(2640, 240) `
        "={{ `$('Close goal (atomic)').item.json.reason }}"

    $ret = Build-Return @(2640, 0) @(
        ,@('ok','true','boolean')
        ,@('action', "={{ `$('Close goal (atomic)').item.json.action }}", 'string')
        ,@('status', "={{ `$('Close goal (atomic)').item.json.status }}", 'string')
        ,@('tx_count', "={{ `$('Close goal (atomic)').item.json.tx_count }}", 'number')
    )

    $stickyFn = Build-Sticky 'fn_close_savings_goal: outcome + Hard-DELETE vs. Soft-Close' @(2200, -300) `
        'WS-B Stufe 3: erreicht != ausgegeben' `
        'outcome=completed (ERFÜLLT): nur wenn Reserve ~0 (savings_goal_progress.current_amount) ODER force=true -> sonst {ok:false} (kein Auto-Freigeben). outcome=cancelled (Default, ABGEBROCHEN): Zuordnungen frei. Smart-Close-Guard: tx_count (Buchungen an der Raten-Kette ODER savings_goal_id-Tag ODER Journal-Zeilen echter Geldbewegungen; bei completed auch reine Zuordnungen) entscheidet Hard vs. Soft; die Karte liest action, status, tx_count und reserve_left aus dem Probelauf. tx_count=0: Hard-DELETE finance.savings_goals (Reserve-Journal CASCADE; tags/plans SET NULL) dann ggf. recurring_payments; action=deleted. tx_count>0: Soft-Close — goal.status=outcome; RP paused + valid_to=heute; bei cancelled zusätzlich transactions.savings_goal_id + savings_plans.savings_goal_id SET NULL (reassignbar, Historie bleibt; Journal append-only, vom status-Filter entkoppelt); action=closed. Bestand (depot_holdings) bleibt IMMER (RESTRICT). Nicht gefunden/mehrdeutig -> {ok:false} mit Kandidaten (fängt vorher Savings Goal unique?).' 260 520

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(880, -220) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_close_savings_goal mit denselben Werten wie der echte Write, immer zurückgerollt. Ablehnung ok:false (outcome=completed bei Restreserve ohne force, unbekanntes outcome; nicht gefunden oder mehrdeutig endet schon vorher an Savings Goal unique? als Tool-Fehler mit Kandidaten, über denselben Auflöser fn_resolve_savings_goal wie die fn) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte; Hinweis-Zeilen der fn (card_lines) hängen unten an. Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 220 440

    $nodes = @($trig, $resGoal, $ifUnique, $errAmbiguous, $readGoal) + $wg.Nodes + @($summary, $reqApproval, $ifApproved, $retCancelled,
               $ifWriteOk, $errWrite, $ret, $stickyFn,
               $stickyDry)

    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Resolve Savings Goal' ) ) }
        'Resolve Savings Goal'   = @{ main = @( ,@( E 'Savings Goal unique?' ) ) }
        'Savings Goal unique?'   = @{ main = @(
            @( E 'Read Goal' ),
            @( E 'Savings Goal ambiguous' )
        ) }
        'Read Goal'              = @{ main = @( ,@( E 'Dry run' ) ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'              = @{ main = @(
            @( E 'Close goal (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Close goal (atomic)'    = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'              = @{ main = @(
            @( E 'Return' ),
            @( E 'Close rejected' )
        ) }
    }

    return Build-Workflow 'agent.finance.tool_close_savings_goal' $nodes $conns `
        @{ Category = 'savings_goals' }
}
