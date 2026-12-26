#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_set_recurring_payment (set_*: standalone wiederkehrende Zahlung aendern) ---
function Build-SetRecurringPayment {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('payment_name','new_name','amount','valid_from','status','valid_to',
                           'schedule_day_of_month','notes','until_free_money','executed_by','handoff_task_id')

    # Resolve ueber alle Status (active_only=false): findet auch pausierte (resume) und nach Split
    # mehrere gleichnamige -> Ambiguitaet zeigt Kandidaten (status/valid_from/valid_to) zum Auswaehlen.
    $resRp = Build-Pg 'Resolve Payment' @(220, 0) `
        "=SELECT id, hit_count, candidates FROM finance.fn_resolve_recurring_payment((`$1::jsonb)->>'payment_name', FALSE);" `
        ([ordered]@{ payment_name = '$(''Start'').item.json.payment_name' })

    $ifRp = Build-If 'Payment unique?' @(440, 0) "={{ `$json.hit_count }}" '1'

    $errRp = Build-ToolError 'Payment ambiguous' @(660, 200) `
        "=Recurring payment '{{ `$('Start').item.json.payment_name }}' resolves to {{ `$('Resolve Payment').item.json.hit_count }} matches. Candidates: {{ JSON.stringify(`$('Resolve Payment').item.json.candidates) }}. Ask the user which exact entry (by valid_from / status)."

    $readCur = Build-Pg 'Read Current' @(660, 0) `
        "=SELECT rp.amount, rp.valid_from, a.currency, a.name AS account_name, finance.fn_account_label(a.emoji, a.account_type, a.name) AS account_label FROM finance.recurring_payments rp JOIN finance.accounts a ON a.id = rp.account_id WHERE rp.id = ((`$1::jsonb)->>'id')::int;" `
        ([ordered]@{ id = '$(''Resolve Payment'').item.json.id' })

    # Im Write fuehrt ein neuer Betrag zum Validity-Split, alles andere aendert in place.
    $wg = New-FnWriteGate -Fn 'finance.fn_set_recurring_payment' -DryPos @(880, 0) -WritePos @(2200, 0) `
        -WriteName 'Set payment (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, (r->>'recurring_payment_id')::int AS recurring_payment_id, (r->>'split')::boolean AS split, COALESCE(r->'cashflow_coverage'->>'note', '') AS cashflow_coverage, COALESCE(r->>'first_due', '') AS first_due, CASE WHEN jsonb_typeof(r->'handoff_diff') = 'array' AND jsonb_array_length(r->'handoff_diff') > 0 THEN (r->'handoff_diff')::text ELSE '' END AS handoff_diff" `
        -Params ([ordered]@{
            handoff_task_id       = '$(''Start'').item.json.handoff_task_id'   # vereinbarte Plan-Aufgabe: finance.fn_with_handoff prueft + schliesst sie im selben Write
            chat_id = '$(''Start'').item.json.chat_id'
            recurring_payment_id  = '$(''Resolve Payment'').item.json.id'
            amount                = '$(''Start'').item.json.amount'
            valid_from            = '$(''Start'').item.json.valid_from'
            status                = '$(''Start'').item.json.status'
            valid_to              = '$(''Start'').item.json.valid_to'
            schedule_day_of_month = '$(''Start'').item.json.schedule_day_of_month'
            name                  = '$(''Start'').item.json.new_name'
            notes                 = '$(''Start'').item.json.notes'
            until_free_money      = '$(''Start'').item.json.until_free_money'
            executed_by           = '$(''Start'').item.json.executed_by'
        })

    # Nur gelieferte Felder (-If je Zeile). Betrag in der Konto-Waehrung (Read Current).
    # until_free_money: das Ende setzt die DB (Probelauf: effective.last_execution / free_after) -> eigene Zeile + Hinweis.
    $S = "`$('Start').item.json"
    $W = Get-WritePayloadExpr   # Zahlen wie gelesen und gespeichert, nie der Rohtext ("200.000")
    $R = "`$('Read Current').item.json"
    $free = "(!!" + (Get-DryEffectiveExpr 'last_execution') + ")"   # aus dem Probelauf, nie aus der LLM-Eingabe: Karte = Write
    # Ausfuehrung (bank|manual|unknown) aus dem Probelauf (fn_transfer_executed_by, EIGENES Feld r.execution, nicht unter effective:
    # das Gate mischt effective in den echten Write): waehlt den Schlusssatz; nie aus der LLM-Eingabe geraten.
    $exec = "`$('Dry run').item.json.r.execution"
    $lastDate = New-HitlValue -Kind date -Value (Get-DryEffectiveExpr 'last_execution')
    $dom = Get-FinanceDomTpl "$S.schedule_day_of_month"
    # Erster Termin mit den neuen Bedingungen aus dem Probelauf (fn_recurring_first_due, eigenes Feld wie execution): ein neuer
    # Tag schiebt ihn vor oder hinter das genannte Datum; nie aus der LLM-Eingabe
    $D = "`$('Dry run').item.json.r"
    $firstDue = "$D.first_due"
    # Status aus dem Probelauf: gilt fuer die Zahlung, nicht fuer das aufgeloeste Glied. Bloss mitgeschickt (nichts aendert sich) ->
    # keine Zeile, ausser es ist die einzige Angabe
    $other = "$S.amount || $S.new_name || $S.valid_to || $S.schedule_day_of_month || $S.notes || $S.until_free_money || $S.executed_by"
    # Wieder aufgenommen: Bis dahin gilt kein alter Betrag. Ohne genanntes Datum gilt der neue ab der naechsten Zahlung
    $domDue = "(($S.schedule_day_of_month || ($D.resumed && !$S.valid_from)) && $firstDue)"
    $summary = New-HitlSummary -Kind change -Pos @(1540, 0) -Title 'finance.hitl.set_recurring_payment' -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'finance.label.payment'    "$S.payment_name")
        (New-HitlLine 'finance.label.new_amount' "($D.resumed ? 'finance.tpl.new_amount_resumed' : ($S.valid_from ? 'finance.tpl.new_amount_from_date' : 'finance.tpl.new_amount_from_today'))" -Kind tpl -If "$S.amount" -Params @{
            amount = (New-HitlValue -Kind money -Value "$W.amount" -Currency "$R.currency")
            date   = (New-HitlValue -Kind date -Value ("($domDue ? $firstDue : " + (Get-DryEffectiveExpr 'valid_from') + ")")) })
        (New-HitlLine 'finance.label.new_name'   "$S.new_name" -If "$S.new_name")
        (New-HitlLine 'core.label.status'        "'finance.tpl.change'" -Kind tpl -If "($S.status && ($D.status_before !== $D.status_after || !($other)))" -Params @{
            from = (New-HitlValue -Kind enum -Value "$D.status_before" -Enum 'finance.enum.status')
            to   = (New-HitlValue -Kind enum -Value "$D.status_after" -Enum 'finance.enum.status') })
        (New-HitlLine 'finance.label.next_payment' $firstDue -Kind date -If "$D.resumed")
        (New-HitlLine 'finance.label.valid_to'   (Get-DryEffectiveExpr 'valid_to') -Kind date -If "$S.valid_to")
        # Nutzerangabe zum Uebertrag: ohne diese Zeile zeigte die Karte bei "nur executed_by" keine Aenderung
        (New-HitlLine 'finance.label.executed_by' "$S.executed_by" -Kind enum -Enum 'finance.enum.executed_by' -If "$S.executed_by")
        (New-HitlLine 'finance.label.last_transfer' (Get-DryEffectiveExpr 'last_execution') -Kind date -If $free)
        (New-HitlLine 'finance.label.debit_day'  $dom -Kind tpl -Params @{ day = "$S.schedule_day_of_month" } -If "$S.schedule_day_of_month")
        (New-HitlLine 'finance.label.effective_from' $firstDue -Kind date -If "$domDue && !$S.amount && !$D.resumed")
        (New-HitlLine 'core.label.note'          "$S.notes" -If "$S.notes")
        # Pause oder Ende: Ein Zeitraum besteht aus zwei Schritten, der zweite (wieder ab ...) ist hier noch nicht eingetragen
        (New-HitlNote -Key 'finance.note.no_auto_resume' -If "($S.valid_to || $S.status === 'paused')")
        (New-HitlNote -Key 'finance.note.until_free_money' -If $free -Params @{
            account = "$R.account_label"
            free    = (New-HitlValue -Kind money -Value "`$('Dry run').item.json.r.effective.free_after" -Currency "$R.currency") })   # 0 ist ein Wert: ohne || aus Get-DryEffectiveExpr
        # Schlusssatz je Ausfuehrung (genau einer): Bank-Dauerauftrag / ueberweist selbst / nicht bekannt (Geld-Konto ohne Angabe)
        (New-HitlNote -Key 'finance.note.until_free_money_bank'   -If "$free && $exec === 'bank'"   -Params @{ date = $lastDate })
        (New-HitlNote -Key 'finance.note.until_free_money_manual' -If "$free && $exec === 'manual'" -Params @{ date = $lastDate })
        (New-HitlNote -Key 'finance.note.until_free_money_unsure' -If "$free && $exec !== 'bank' && $exec !== 'manual'" -Params @{ date = $lastDate })
    )

    $reqApproval = Build-CallWorkflow 'Request Approval' @(1760, 0) $gateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })

    $ifApproved = Build-If 'Approved?' @(1980, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'

    $cancelBranch = New-HandoffCancelBranch -Pos @(2200, 240) -Action 'the set_recurring_payment action'

    $ifWriteOk = Build-If 'Write ok?' @(2420, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'

    $errWrite = Build-ToolError 'Update rejected' @(2640, 240) `
        "={{ `$('Set payment (atomic)').item.json.reason }}"

    $ret = Build-Return @(2640, 0) @(
        ,@('ok','true','boolean')
        ,@('handoff_diff', "={{ `$('Set payment (atomic)').item.json.handoff_diff }}", 'string')   # Abweichung vom vereinbarten Soll nach dem Write (finance.fn_with_handoff); leer = wie vereinbart oder kein Soll
        ,@('recurring_payment_id', "={{ `$('Set payment (atomic)').item.json.recurring_payment_id }}", 'number')
        ,@('split', "={{ `$('Set payment (atomic)').item.json.split }}", 'boolean')
        ,@('cashflow_coverage', "={{ `$('Set payment (atomic)').item.json.cashflow_coverage }}", 'string')
        ,@('first_due', "={{ `$('Set payment (atomic)').item.json.first_due }}", 'string')
    )

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(880, -220) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_set_recurring_payment mit denselben Werten, immer zurückgerollt. ok:false (entitäts-besessene Zeile, Stichtag vor der letzten gebuchten Rate u. ä.) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte; bei until_free_money wählt r.execution (fn_transfer_executed_by, bewusst nicht unter effective) den Schlusssatz der Karte: bank / manual / unknown. Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?); cashflow_coverage kommt nur aus diesem echten Write.' 200 400

    $stickyOv = Build-Sticky 'Doc set_recurring_payment' @(2200, -240) `
        'fn_set_recurring_payment: Split vs In-Place + Standalone-Guard + Cashflow-Fold' `
        'Betrags-Änderung = Validity-Split über fn_split_recurring_payment (alte Zeile valid_to=Stichtag, neue ab Stichtag; Vorzeichen, Ziel-Konto, Status, Ende, Rhythmus-Anker geerbt; Stichtag nach der letzten gebuchten Rate). Sonst In-Place (status/valid_to/name/tag/notes). status active: pausiert -> fortsetzen (Termine aus der Pause werden Auslassungen, Trigger trg_finance_recurring_paused_since merkt den Beginn), beendet -> neues Glied, je ab valid_from (Standard heute); Karte und Bank-Hinweis lesen status_before/status_after/resumed/first_due aus dem Probelauf; kein Termin mehr -> code no_payment_left. Neuer Abbuchungstag: jeder Monat behält genau eine Rate (fn_recurring_day_shift; noch nichts erledigt/fällig -> Start zieht in place mit, sonst Split ab heute bzw. nach der letzten erledigten Rate); first_due (erste Rate mit den neuen Bedingungen) aus dem Probelauf auf der Karte (Gilt ab / Datum der Betragszeile) und in der Rückgabe. executed_by (nur Überträge; bank oder manual, vom Nutzer genannt) schreibt die fn auf alle noch laufenden Glieder der Kette, mit amount auch auf die neue Split-Zeile. until_free_money (nur freistehende Überträge, nicht mit amount/valid_to): fn_transfer_free_end setzt das Ende auf den letzten Termin, bevor Ziel-Geld der Quelle angefasst wird (Rechnung = fn_account_funding mit dieser Zahlung); Ablehnung (funding_unknown, no_free_money, free_money_beyond_horizon) rollt per Savepoint zurück; die Karte zeigt die letzte Überweisung und das danach freie Geld aus dem Probelauf. valid_to-Eingabe = letzter gültiger Tag (inklusiv, so zeigt es die Karte); die fn speichert +1 Tag (halboffen). NUR standalone: entitäts-besessene Zeile (insurance/loan/savings_goal/pension) -> {ok:false} (über das set_<entity>-Tool ändern). monthly_equivalent ist GENERATED. Phase L WS-3 / Audit Paket 3: nach dem Write liest die fn monthly_free (frei nach Konsum + Kreditraten, Sparraten zählen nicht); frei<0 -> Note in cashflow_coverage (M3: zukünftig-datierter Split -> KEIN Sofort-Hinweis, der Cron fängt es; bei Stichtag heute schon). Bookkeeper relayed.' 240 470

    $nodes = @($trig, $resRp, $ifRp, $errRp, $readCur) + $wg.Nodes + @($summary, $reqApproval,
               $ifApproved, $cancelBranch.Nodes[0], $cancelBranch.Nodes[1], $cancelBranch.Nodes[2], $ifWriteOk, $errWrite, $ret, $stickyDry, $stickyOv)

    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Resolve Payment' ) ) }
        'Resolve Payment'        = @{ main = @( ,@( E 'Payment unique?' ) ) }
        'Payment unique?'        = @{ main = @(
            @( E 'Read Current' ),
            @( E 'Payment ambiguous' )
        ) }
        'Read Current'           = @{ main = @( ,@( E 'Dry run' ) ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Reopen handoff task' = @{ main = @( ,@( E 'Return cancelled' ) ) }
        'Approved?'              = @{ main = @(
            @( E 'Set payment (atomic)' ),
            @( E 'Reopen handoff task' )
        ) }
        'Set payment (atomic)'   = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'              = @{ main = @(
            @( E 'Return' ),
            @( E 'Update rejected' )
        ) }
    }

    return Build-Workflow 'agent.finance.tool_set_recurring_payment' $nodes $conns `
        @{ Category = 'recurring' }
}
