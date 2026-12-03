#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_create_savings_goal ---
function Build-CreateSavingsGoal {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('goal_name','goal_type','target_amount','target_date','monthly_savings_rate','account_name','schedule_day_of_month','first_payment_date','notes','beneficiary_person','reserve_account_name','priority','already_saved','savings_plan_name','replace_transfer','real_estate_name','kind','target_months','handoff_task_id')

    # Duplicate-name guard (Backstop wie bei den anderen create_*-Tools): ein create_* darf kein
    # zweites Sparziel gleichen Namens still anlegen (name hat keine UNIQUE-Constraint). Existiert ein
    # aktives Sparziel des Namens -> sauberer Block vor dem Gate (structured return). Aendern eines
    # bestehenden Ziels (Betrag/Datum) ist tool_set_savings_goal.
    $checkDup = Build-Pg 'Check duplicate name' @(220, -200) `
        "=SELECT hit_count, candidates FROM finance.fn_resolve_savings_goal(NULLIF((`$1::jsonb)->>'goal_name', ''));" `
        ([ordered]@{ goal_name = '$(''Start'').item.json.goal_name' })

    $ifExists = Build-If 'Goal exists?' @(440, -200) `
        "={{ `$('Check duplicate name').item.json.hit_count }}" '1' 'largerEqual' 'number'

    $errExists = Build-ToolError 'Goal exists' @(660, -300) `
        "=An active savings goal named '{{ `$('Start').item.json.goal_name }}' already exists ({{ `$('Check duplicate name').item.json.hit_count }} match). I will NOT create a duplicate. To change its target or date, use tool_set_savings_goal; or choose a different name."

    # Abbuchungskonto nur fuer eine Rate: leer erlaubt, wenn already_saved das Ziel
    # deckt oder ein Sparplan es finanziert — ob eine Rate noetig ist, entscheidet die fn (Probelauf). Genannt, aber nicht
    # eindeutig -> Rueckfrage.
    $resAcct = Build-Pg 'Resolve Account' @(220, 0) `
        "=SELECT id, hit_count, candidates, label FROM finance.fn_resolve_account(NULLIF((`$1::jsonb)->>'account_name', ''), ARRAY['cash','p2p']);" `
        ([ordered]@{ account_name = '$(''Start'').item.json.account_name' })

    $ifAcct = Build-If 'Account invalid?' @(440, 0) `
        "={{ !!`$('Start').item.json.account_name && `$('Resolve Account').item.json.hit_count !== 1 }}" 'true' 'equals' 'boolean'

    $errAcct = Build-ToolError 'Account ambiguous' @(660, 200) `
        "=Account '{{ `$('Start').item.json.account_name }}' resolves to {{ `$('Resolve Account').item.json.hit_count }} matches. Candidates: {{ JSON.stringify(`$('Resolve Account').item.json.candidates) }}. Ask the user which exact account."

    # Rate oder Zieldatum rechnet allein fn_create_savings_goal: der Probelauf
    # liefert Rate, Datum, Monate und erste Rate fuer die Karte; die erste Rate geht ueber r.effective fest in den
    # echten Write (Karte = Write, auch nach Mitternacht). Die fn leitet das Datum auch aus Sparplaenen ab und
    # fuehrt einen bestehenden Dauerauftrag fort.

    # Beguenstigte Person aufloesen (Name -> Slug via core.fn_resolve_person; leer=Haushalt).
    # Beim Sparziel ist die Person der Beguenstigte (z. B. Kind), unabhaengig vom Abbuchungskonto.
    $resPerson = Build-ResolvePerson 'Resolve Person' @(880, 360) 'beneficiary_person'

    $ifPersonBad = Build-If 'Person invalid?' @(1100, 360) `
        "={{ !!`$('Start').item.json.beneficiary_person && `$('Resolve Person').item.json.hit_count !== 1 }}" 'true' 'equals' 'boolean'

    $errPerson = Build-ToolError 'Person unresolved' @(1320, 480) `
        "=The beneficiary '{{ `$('Start').item.json.beneficiary_person }}' could not be uniquely resolved ({{ `$('Resolve Person').item.json.hit_count }} match(es)). Candidates: {{ JSON.stringify(`$('Resolve Person').item.json.candidates) }}. Ask which household member, or leave empty so the goal belongs to the owner of the savings account."

    # Sparkonto (Topf = Konto des Ziel-Geldes) ist Pflicht — Gesetz in fn_create_savings_goal; hier vor
    # der Karte geprueft (leer oder nicht eindeutig -> Build-ToolError), damit nie etwas bestaetigt wird, das die fn danach
    # ablehnt (Muster close_account). Zuordenbare Typen (fn_goal_earmark_account_types): saldo-basiert oder ein Depot
    # (nur mit Startbestand/Sparplan, die fn prueft das).
    $resReserve = Build-Pg 'Resolve Reserve' @(880, 600) `
        "=SELECT id, hit_count, candidates, label FROM finance.fn_resolve_account(NULLIF((`$1::jsonb)->>'reserve_account_name', ''), finance.fn_goal_earmark_account_types()::text[]);" `
        ([ordered]@{ reserve_account_name = '$(''Start'').item.json.reserve_account_name' })

    $ifReserveBad = Build-If 'Reserve invalid?' @(1100, 600) `
        "={{ !`$('Start').item.json.reserve_account_name || `$('Resolve Reserve').item.json.hit_count !== 1 }}" 'true' 'equals' 'boolean'

    $errReserve = Build-ToolError 'Reserve unresolved' @(1320, 720) `
        "={{ !`$('Start').item.json.reserve_account_name ? 'A savings goal needs a savings account (reserve) where the money is kept - otherwise the progress cannot be measured. Ask the user which account holds or receives the money (cash/Tagesgeld, fixed deposit, P2P, or a depot with a savings plan), or offer to create one with tool_create_account first.' : ('The savings account ' + `$('Start').item.json.reserve_account_name + ' could not be uniquely resolved (' + `$('Resolve Reserve').item.json.hit_count + ' match(es)). Candidates: ' + JSON.stringify(`$('Resolve Reserve').item.json.candidates) + '. Ask which exact cash/Tagesgeld, fixed-deposit, P2P or depot account.') }}"

    $wg = New-FnWriteGate -Fn 'finance.fn_create_savings_goal' -DryPos @(1100, 0) -WritePos @(2420, 0) `
        -WriteName 'Create savings goal (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, r->'depot_risk' AS depot_risk, (r->>'goal_id')::int AS goal_id, (r->>'recurring_payment_id')::int AS recurring_payment_id, (r->>'monthly_rate')::numeric AS monthly_rate, (r->>'target_date')::date AS target_date, (r->>'current_amount')::numeric AS current_amount, (r->>'savings_plan_id')::int AS savings_plan_id, (r->>'required_monthly_rate')::numeric AS required_monthly_rate, (r->>'plan_monthly_amount')::numeric AS plan_monthly_amount, (r->>'replaced_transfer_id')::int AS replaced_transfer_id, COALESCE(r->'savings_squeeze'->>'note', '') AS savings_squeeze, (r->>'recommended_monthly')::numeric AS recommended_monthly, CASE WHEN jsonb_typeof(r->'handoff_diff') = 'array' AND jsonb_array_length(r->'handoff_diff') > 0 THEN (r->'handoff_diff')::text ELSE '' END AS handoff_diff" `
        -Params ([ordered]@{
            handoff_task_id       = '$(''Start'').item.json.handoff_task_id'   # vereinbarte Plan-Aufgabe: finance.fn_with_handoff prueft + schliesst sie im selben Write
            chat_id               = '$(''Start'').item.json.chat_id'           # Person der Plan-Aufgabe (nie LLM)
            name                  = '$(''Start'').item.json.goal_name'
            goal_type             = '$(''Start'').item.json.goal_type'
            target_amount         = '$(''Start'').item.json.target_amount'
            target_date           = '$(''Start'').item.json.target_date'
            monthly_savings_rate  = '$(''Start'').item.json.monthly_savings_rate'
            account_id            = '$(''Resolve Account'').item.json.id'
            schedule_day_of_month = '$(''Start'').item.json.schedule_day_of_month'
            first_payment_date    = '$(''Start'').item.json.first_payment_date'
            notes                 = '$(''Start'').item.json.notes'
            beneficiary_person_id = '$(''Resolve Person'').item.json.person_id'
            reserve_account_id    = '$(''Resolve Reserve'').item.json.id'
            priority              = '$(''Start'').item.json.priority'
            already_saved         = '$(''Start'').item.json.already_saved'
            savings_plan          = '$(''Start'').item.json.savings_plan_name'
            replace_transfer      = '$(''Start'').item.json.replace_transfer'
            real_estate_name      = '$(''Start'').item.json.real_estate_name'
            kind                  = '$(''Start'').item.json.kind'              # Notreserve
            target_months         = '$(''Start'').item.json.target_months'
        })

    # --- HITL approval gate (Rate, Zieldatum, erste Rate aus dem Probelauf, nicht aus dem Prompt) ---
    # Probelauf: Begünstigte(r) (genannt, sonst Inhaber des Spartopfs), Rate, Datum, Monate, erste Rate -> Karte = Write.
    $Y  = "`$('Dry run').item.json.r"
    # Zeilen aus der geteilten Felddefinition (../hitl_lines.ps1, dieselbe wie die Import-Karte).
    $summary = New-HitlSummary -Kind create -Pos @(1760, 0) -Title 'finance.hitl.create_savings_goal' -LinesExpr $wg.CardLinesExpr -ApproveKeyExpr $wg.ApproveKeyExpr -Lines (Get-FinanceHitlLines -Entity savings_goal -S (Get-WritePayloadExpr) -D @{
        Person = "$Y.beneficiary_name"; TargetDate = "$Y.target_date"; MonthlyRate = "$Y.monthly_rate"; Months = "$Y.months"; FirstPayment = "$Y.first_payment_date"
        # fortgefuehrter Dauerauftrag: Abbuchungskonto aus dem Probelauf (effective.account_label), sonst das genannte
        AccountLabel = "((`$('Dry run').item.json.r.effective || {}).account_label || `$('Resolve Account').item.json.label)"
        ReservePotLabel = "`$('Resolve Reserve').item.json.label" })

    $gateId = $GateId
    $reqApproval = Build-CallWorkflow 'Request Approval' @(1980, 0) $gateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })

    $ifApproved = Build-If 'Approved?' @(2200, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'

    $cancelBranch = New-HandoffCancelBranch -Pos @(2420, 240) -Action 'the create_savings_goal action'

    # Write (fn_create_savings_goal):
    # 1. fn_savings_rate_schedule: fehlende Groesse (Rate oder Zieldatum) deterministisch auf dem Rest ableiten
    # 2. Sparziel INSERT (finance.savings_goals, status=active, target_date=aufgeloest)
    # 3. Startbestand zuordnen (fn_book_savings_reservation, Journal manual) — falls already_saved
    # 4. recurring_payment INSERT + FK-Link (nur Rest > 0 ohne Sparplan) oder Sparplan verknuepfen

    $ifWriteOk = Build-If 'Write ok?' @(2640, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'

    $errWrite = Build-ToolError 'Goal rejected' @(2860, 240) `
        "={{ `$('Create savings goal (atomic)').item.json.reason }}"

    # Post-State: monthly_rate (eigene Rate, 0 ohne) + target_date, Stand nach dem Startbestand, Sparplan-Vergleich.
    $ret = Build-Return @(2860, 0) @(
        ,@('ok','true','boolean')
        ,@('handoff_diff', "={{ `$('Create savings goal (atomic)').item.json.handoff_diff }}", 'string')   # Abweichung vom vereinbarten Soll nach dem Write (finance.fn_with_handoff); leer = wie vereinbart oder kein Soll
        # Sparziel kurz vor dem Termin im Depot: nach "Risiko eingehen" festgehalten + Monat des letzten Checks
        ,@('depot_risk_recorded', "={{ !!`$('Create savings goal (atomic)').item.json.depot_risk }}", 'boolean')
        ,@('depot_risk_reminder_month', "={{ (`$('Create savings goal (atomic)').item.json.depot_risk || {}).reminder_month || '' }}", 'string')
        ,@('goal_id', "={{ `$('Create savings goal (atomic)').item.json.goal_id }}", 'number')
        ,@('recurring_payment_id', "={{ `$('Create savings goal (atomic)').item.json.recurring_payment_id }}", 'number')
        ,@('monthly_rate', "={{ `$('Create savings goal (atomic)').item.json.monthly_rate }}", 'number')
        ,@('target_date', "={{ `$('Create savings goal (atomic)').item.json.target_date }}", 'string')
        ,@('current_amount', "={{ `$('Create savings goal (atomic)').item.json.current_amount }}", 'number')
        ,@('savings_plan_id', "={{ `$('Create savings goal (atomic)').item.json.savings_plan_id }}", 'number')
        ,@('required_monthly_rate', "={{ `$('Create savings goal (atomic)').item.json.required_monthly_rate }}", 'number')
        ,@('plan_monthly_amount', "={{ `$('Create savings goal (atomic)').item.json.plan_monthly_amount }}", 'number')
        ,@('replaced_transfer_id', "={{ `$('Create savings goal (atomic)').item.json.replaced_transfer_id }}", 'number')
        ,@('savings_squeeze', "={{ `$('Create savings goal (atomic)').item.json.savings_squeeze }}", 'string')
        ,@('recommended_monthly', "={{ `$('Create savings goal (atomic)').item.json.recommended_monthly }}", 'number')
    )

    $stickyCompute = Build-Sticky 'Rate/Zieldatum: DB rechnet (nicht das LLM)' @(660, -240) `
        'fn_create_savings_goal -> fn_savings_rate_schedule + Root-CLAUDE.md *Das LLM rechnet NICHT*' `
        'Kein Vorab-Rechenschritt: der Probelauf (Dry run) liefert Rate, Zieldatum, Monate und erste Rate für die Karte. Der Nutzer nennt target_amount + Datum ODER Rate; mit Sparplänen darf beides fehlen (Datum aus ihrem Monatsbetrag). Gerechnet wird auf dem REST (Ziel - already_saved; Rest <= 0 -> Rate 0, Datum Pflicht). Ohne first_payment_date nimmt die fn den nächsten Termin des Abbuchungstags ab heute (WP2) und gibt ihn in r.effective zurück -> der echte Write bekommt genau dieses Datum (Karte = Write, auch nach Mitternacht). Ablehnungen (weder Datum noch Rate, Datum vor erster Rate) -> Dry run rejected.' 220 520

    $stickyFn = Build-Sticky 'fn_create_savings_goal: Schritte + Über-Spar-Fold' @(2420, -240) `
        'fn_create_savings_goal (atomar)' `
        'Schritte in EINER DB-Transaktion: (0) Sparkonto-Pflicht (Topf aktiv: Giro/Tagesgeld/Festgeld/P2P, ≠ Abbuchungskonto; Depot nur mit Startbestand/Sparplan; Startbestand höchstens der freie Saldo, sonst {ok:false}); Sparpläne auflösen (einer oder mehrere, komma-getrennt; Monatsbetrag aktiver Pläne in EUR). (1) Bestehender Dauerauftrag in den Topf (fn_goal_transfer_candidates, nur Raten-Pfad): ohne replace_transfer -> existing_transfer; true -> die Ziel-Rate führt ihn fort (sein Konto, Tag, nächster Termin, Betrag), er endet dann. (2) fn_savings_rate_schedule (Rate/Datum auf dem Rest), (3) Sparziel INSERT, (4) Startbestand zuordnen (fn_book_savings_reservation), (5) nur bei Rest > 0 ohne Sparplan: recurring_payment INSERT (name=''Sparrate <Ziel>'') als Transfer in den Topf + goal.recurring_payment_id; alter Dauerauftrag endet am ersten Ziel-Termin (fn_goal_end_transfer, offene Termine davor bleiben fällig); Quellen + Rate/Datum aus fn_savings_goal_funding (dieselbe Ableitung wie die Import-Karte); mit Sparplänen: alle an das Ziel binden, Karte zeigt Plan-Betrag vs. nötige Rate nur bei Abweichung. Fortschritt live aus finance.savings_goal_progress. Am Ende fn_savings_squeeze_fold (Sparraten übersteigen das frei Verfügbare -> Note in savings_squeeze). Bookkeeper relayed.' 230 600

    $stickyReserve2 = Build-Sticky 'Instandhaltungsrücklage (real_estate_name)' @(1760, -480) `
        'fn_create_savings_goal -> fn_savings_goal_funding -> fn_maintenance_reserve_rate' `
        'Mit real_estate_name wird das Ziel die dauerhafte Rücklage dieser Immobilie: die fn löst den Namen auf (not_found/ambiguous -> Dry run rejected mit candidates), ohne Zielbetrag/-datum (Form-CHECK), ohne Sparplan, Topf kein Depot, höchstens eine aktive je Immobilie (reserve_exists; Partial-UNIQUE als Backstop). Rate = genannt, sonst fortgeführter Dauerauftrag (existing_transfer), sonst Empfehlung nach II. BV (Fläche × Satz nach Alter ÷ 12, Sätze aus core.config). Name leer -> Instandhaltungsrücklage <Immobilie>. r.effective pinnt Name + Rate in den Write; die Karte zeigt Immobilie + Rate, die fn hängt Empfehlung und ggf. "Rate darunter" an.' 260 520

    $stickyEmerg = Build-Sticky 'Notreserve (kind emergency_reserve)' @(1760, -800) `
        'fn_create_savings_goal -> fn_emergency_reserve_status' `
        'Mit kind=emergency_reserve wird das Ziel die Notreserve des Haushalts (2026-10-30): höchstens eine aktive (reserve_exists; Partial-UNIQUE als Backstop), Ziel GENAU EINES von target_amount / target_months (Monatsausgaben = feste Zahlungen + Kreditraten + geschätzter Alltag, abgeleitet, nie gespeichert), kein Datum, kein Sparplan, keine Immobilie, Topf nur ein Geld-Konto (fn_emergency_reserve_account_types; P2P/Festgeld/Depot -> Dry run rejected). Rate nur, wenn genannt. Name leer -> Notreserve. Die Karte zeigt Art + Ziel; die fn hängt Ziel-Herleitung und bisher gedeckt an (fn_emergency_reserve_card_lines). Weitere Konten ordnet tool_book_savings_reservation zu.' 260 560

    $stickyOk = Build-Sticky 'Write ok? (korrigierbare Ablehnung)' @(2860, -240) `
        'fn-Rückgabe {ok:false, reason}' `
        'Weder Datum noch Rate / nicht-positiver Betrag / Rest ohne Abbuchungskonto / Startbestand größer als frei liefert die fn als {ok:false, reason} -> Goal rejected reicht reason an den Agenten (weiche Rückfrage, kein RAISE/Owner-Alert). Nur ok=true legt wirklich an.' 200 400

    $stickyDup = Build-Sticky 'Dubletten-Backstop (wie alle create_*)' @(220, -380) `
        'Check duplicate name -> fn_resolve_savings_goal' `
        'Deterministischer Backstop gegen Doppelanlage gleichen Namens (name hat keine UNIQUE-Constraint): aktives Sparziel des Namens vorhanden -> Goal exists blockt VOR dem Gate (structured return). Ergänzt den unscharfen Agent-Dedup (postgres_select im Prompt) -> fängt es auch, wenn der Agent den Check auslässt.' 200 420

    $stickyReserve = Build-Sticky 'Sparkonto-Pflicht vor der Karte' @(880, 800) `
        'Resolve Reserve -> Reserve invalid? (leer ODER nicht eindeutig)' `
        'Audit Paket 3: ein Sparziel ohne Topf liefe als nackte Abbuchung ins Leere (Fortschritt 0, Dauer-hinter-Plan). Gesetz ist fn_create_savings_goal ({ok:false}); dieser Check lehnt schon VOR dem Gate ab, damit der Nutzer nie etwas bestätigt, das danach abgelehnt wird. Topf = Konto des Ziel-Geldes (Giro/Tagesgeld, Festgeld, P2P oder Depot). Leer -> Agent fragt nach dem Konto oder bietet tool_create_account an. Das Abbuchungskonto (Resolve Account) ist dagegen optional: ohne Rest braucht es keine Rate.' 240 440

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(1100, -480) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_create_savings_goal mit denselben Werten wie der echte Write, immer zurückgerollt. Ablehnung ok:false (weder Zieldatum noch Rate, nicht-positiver Betrag, Sparkonto-Pflicht, Rest ohne Abbuchungskonto, Startbestand größer als frei, Sparplan schon gebunden, existing_transfer = ein Dauerauftrag fließt schon in den Topf, transfer_not_monthly) -> Dry run rejected: KEINE Karte, card_sent:false + reason/code an den Agenten. ok:true -> Karte aus r (Rate, Datum, Monate, erste Rate); Hinweis-Zeilen der fn (card_lines) hängen unten an; r.effective (erste Rate) geht fest in den Write. Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 220 480

    $nodes = @($trig, $checkDup, $ifExists, $errExists, $resAcct, $ifAcct, $errAcct,
               $resPerson, $ifPersonBad, $errPerson,
               $resReserve, $ifReserveBad, $errReserve) + $wg.Nodes + @($summary, $reqApproval, $ifApproved, $cancelBranch.Nodes[0], $cancelBranch.Nodes[1], $cancelBranch.Nodes[2], $ifWriteOk, $errWrite, $ret,
               $stickyDup, $stickyCompute, $stickyFn, $stickyOk, $stickyReserve, $stickyReserve2, $stickyEmerg,
               $stickyDry)

    $conns = [ordered]@{
        'Start'                          = @{ main = @( ,@( E 'Check duplicate name' ) ) }
        'Check duplicate name'           = @{ main = @( ,@( E 'Goal exists?' ) ) }
        'Goal exists?'                   = @{ main = @(
            @( E 'Goal exists' ),
            @( E 'Resolve Account' )
        ) }
        'Resolve Account'                = @{ main = @( ,@( E 'Account invalid?' ) ) }
        'Account invalid?'               = @{ main = @(
            @( E 'Account ambiguous' ),
            @( E 'Resolve Person' )
        ) }
        'Resolve Person'                 = @{ main = @( ,@( E 'Person invalid?' ) ) }
        'Person invalid?'                = @{ main = @(
            @( E 'Person unresolved' ),
            @( E 'Resolve Reserve' )
        ) }
        'Resolve Reserve'                = @{ main = @( ,@( E 'Reserve invalid?' ) ) }
        'Reserve invalid?'               = @{ main = @(
            @( E 'Reserve unresolved' ),
            @( E 'Dry run' )
        ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary'         = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'               = @{ main = @( ,@( E 'Approved?' ) ) }
        'Reopen handoff task' = @{ main = @( ,@( E 'Return cancelled' ) ) }
        'Approved?'                      = @{ main = @(
            @( E 'Create savings goal (atomic)' ),
            @( E 'Reopen handoff task' )
        ) }
        'Create savings goal (atomic)'   = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'                      = @{ main = @(
            @( E 'Return' ),
            @( E 'Goal rejected' )
        ) }
    }

    return Build-Workflow 'agent.finance.tool_create_savings_goal' $nodes $conns `
        @{ Category = 'savings_goals' }
}
