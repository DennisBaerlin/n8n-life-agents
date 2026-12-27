#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_reconcile_account ---
function Build-ReconcileAccount {
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    # user_message = Auftrag des Agenten, fest gebunden (import_tool_specs.ps1 USER_VALUE_TOOLS): der Probelauf nimmt
    # Stand und Stichtag nur aus der aktuellen Nachricht oder aus dem Angebot eines Dokuments an dieses Konto desselben
    # Chats (finance.fn_stated_or_offered, sonst keine Karte); chat_id kommt fest aus dem Start-Knoten.
    $trig = Build-Trigger @('account_name','confirmed_balance','reconciliation_date','notes','user_message')
    $um = "String(`$('Start').first().json.user_message ?? '')"
    $chat = 'String($(''Start'').item.json.chat_id || '''')'

    $resAcct = Build-Pg 'Resolve Account' @(220, 0) `
        "=SELECT id, hit_count, candidates, label FROM finance.fn_resolve_account((`$1::jsonb)->>'account_name');" `
        ([ordered]@{ account_name = '$(''Start'').item.json.account_name' })

    $ifAcct = Build-If 'Account unique?' @(440, 0) "={{ `$json.hit_count }}" '1'

    $errAcct = Build-ToolError 'Account ambiguous' @(660, 200) `
        "=Account '{{ `$('Start').item.json.account_name }}' resolves to {{ `$('Resolve Account').item.json.hit_count }} matches. Candidates: {{ JSON.stringify(`$('Resolve Account').item.json.candidates) }}. Ask the user which exact account."

    # Saldo zum Stichtag + Kontowaehrung + korrigierbare Ablehnung aus denselben fns wie die Buchung:
    # fn_get_balance_as_of (ein heutiger Saldo liesse eine spaetere Buchung als Differenz gelten),
    # fn_reconcile_blocker (Depot-/Kreditkonto, Stichtag Zukunft / vor letztem Abgleich), bestaetigter Saldo auf die
    # Waehrungseinheit gerundet, Differenz von der DB gerechnet. Stichtag wie die fn: genannt, sonst der Tag des Angebots
    # (fn_stated_or_offered), sonst heute; relative Angabe ("yesterday") rechnet core.fn_resolve_date, eine unlesbare lehnt der
    # Probelauf (fn_reconcile_account) danach mit ok:false ab. Herkunft des Kartenwerts aus derselben fn.
    $readBal = Build-Pg 'Read DB Balance' @(660, 0) `
        "=WITH s AS (SELECT a.id, a.currency, c.minor_unit, core.fn_resolve_date(NULLIF((`$1::jsonb)->>'reconciliation_date', '')) AS sd FROM finance.accounts a JOIN finance.currencies c ON c.code = a.currency WHERE a.id = ((`$1::jsonb)->>'account_id')::int), o AS (SELECT s.*, finance.fn_stated_or_offered(`$1::jsonb, finance.fn_parse_numeric_or_null(`$1::jsonb, 'confirmed_balance', true), s.sd, jsonb_build_object('account_id', s.id, 'currency', s.currency)) AS org FROM s), x AS (SELECT o.*, COALESCE((o.org->>'balance_date')::date, o.sd, core.fn_today()) AS d FROM o) SELECT finance.fn_get_balance_as_of(x.id, x.d) AS db_balance, x.currency, x.d::text AS reconciliation_date, finance.fn_reconcile_blocker(x.id, x.d) AS blocker, ROUND(finance.fn_parse_numeric_or_null(`$1::jsonb, 'confirmed_balance', true), x.minor_unit) AS confirmed, ROUND(finance.fn_parse_numeric_or_null(`$1::jsonb, 'confirmed_balance', true), x.minor_unit) - finance.fn_get_balance_as_of(x.id, x.d) AS diff, od.n AS skip_count, od.until AS skip_until, finance.fn_reconcile_open_due_names(x.id, x.d) AS skip_names, finance.fn_ui_value_origin(core.fn_ui_money(ROUND(finance.fn_parse_numeric_or_null(`$1::jsonb, 'confirmed_balance', true), x.minor_unit), x.currency), x.org->>'value_origin', x.d) AS confirmed_value FROM x CROSS JOIN LATERAL (SELECT count(*)::int AS n, to_char(max(COALESCE(o.due_date, o.interest_period_end)), 'YYYY-MM-DD') AS until FROM finance.fn_reconcile_open_due(x.id, x.d) o) od;" `
        ([ordered]@{
            account_id          = '$(''Resolve Account'').item.json.id'
            confirmed_balance   = '$(''Start'').item.json.confirmed_balance'
            reconciliation_date = '$(''Start'').item.json.reconciliation_date'
            user_message        = $um
            chat_id             = $chat
        })
    # Zwischen Resolve und Read kann die Zeile verschwinden; ein leeres Item kaeme sonst durch 'Reconcilable?'.
    $found = New-RequiredRowGate -Read $readBal -KeyField 'currency' -IfName 'Balance read?' -ErrName 'Account gone' `
        -IfPos @(660, -200) -ErrPos @(770, 400) `
        -NotFoundExpr '=The account could not be read (it may have just been removed). Call the tool again.'

    $ifOk = Build-If 'Reconcilable?' @(770, -160) "={{ !`$json.blocker }}" 'true' 'equals' 'boolean'
    $errBlocked = Build-ToolError 'Reconcile blocked' @(880, 240) "={{ `$('Read DB Balance').item.json.blocker }}"

    # Der Probelauf laeuft nach dem Read-only-Blocker-Check. Write (fn_reconcile_account):
    # 1. UPDATE finance.accounts.last_reconciled_balance + last_reconciled_at
    # 2. Korrekturbuchung (category=reconciliation) nur bei Differenz != 0; Saldo via Trigger.
    $wg = New-FnWriteGate -Fn 'finance.fn_reconcile_account' -DryPos @(880, 0) -WritePos @(2200, 0) `
        -WriteName 'Reconcile (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, (r->>'db_balance_before')::numeric AS db_balance_before, (r->>'confirmed_balance')::numeric AS confirmed_balance, (r->>'difference')::numeric AS difference, (r->>'reconciliation_tx_id') AS reconciliation_tx_id, r->>'currency' AS currency, (r->>'balance_after')::numeric AS balance_after" `
        -Params ([ordered]@{
            account_id           = '$(''Resolve Account'').item.json.id'
            confirmed_balance    = '$(''Start'').item.json.confirmed_balance'
            reconciliation_date  = '$(''Start'').item.json.reconciliation_date'
            notes                = '$(''Start'').item.json.notes'
            user_message         = $um
            chat_id              = $chat
        })

    # --- HITL approval gate --- (Betraege in der Kontowaehrung, nicht hart EUR)
    # Die Differenz-Zeile traegt den Hinweis "Korrekturbuchung" bzw. "kein Unterschied".
    $S = "`$('Start').item.json"
    $B = "`$('Read DB Balance').item.json"
    $diff = "Number($B.diff)"
    $summary = New-HitlSummary -Kind book -Pos @(1540, 0) -Title 'finance.hitl.reconcile_account' -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'finance.label.account'           "`$('Resolve Account').item.json.label")
        (New-HitlLine 'finance.label.db_balance'        "$B.db_balance" -Kind money -Currency "$B.currency")
        # Wert mit Herkunft und Stichtag aus der DB (finance.fn_ui_value_origin im Read-Knoten): "<Wert> - <Herkunft>, Stand <Tag>";
        # die Datum-Zeile nur ohne Herkunft (sonst stuende der Tag doppelt)
        ("Object.assign({ label: 'finance.label.confirmed_balance' }, $B.confirmed_value)")
        (New-HitlLine 'finance.label.difference'        "($diff !== 0 ? 'finance.tpl.diff_correction' : 'finance.tpl.diff_none')" -Kind tpl -Params @{
            value = (New-HitlValue -Kind money -Value $diff -Currency "$B.currency") })
        (New-HitlLine 'core.label.date'                 "$B.reconciliation_date" -Kind date -If "$B.confirmed_value.kind !== 'tpl'")
        (New-HitlLine 'core.label.note'                 "$S.notes")
        # Der Abgleich markiert offene Dauerauftrags-/Sparplan-/Zins-Vorkommen bis Stichtag-10 als erledigt
        # (fn_reconcile_open_due, dieselbe Menge wie der Write) -> vorher sichtbar machen; das Datum (spaeteste Faelligkeit
        # der Menge) rechnet die DB im Read-Knoten (Datum statt "10 Tage vor")
        (New-HitlNote -Key 'finance.note.reconcile_closes_due' -If "Number($B.skip_count) > 0" -Params @{
            names = "$B.skip_names"; date = (New-HitlValue -Kind date -Value "$B.skip_until") })
    )

    $reqApproval = Build-CallWorkflow 'Request Approval' @(1760, 0) $gateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })

    $ifApproved = Build-If 'Approved?' @(1980, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(2200, 200) 'the reconcile_account action'

    $ifWriteOk = Build-If 'Write ok?' @(2420, -160) "={{ `$json.ok }}" 'true' 'equals' 'boolean'
    $errWrite = Build-ToolError 'Reconcile rejected' @(2640, 200) "={{ `$('Reconcile (atomic)').item.json.reason }}"

    $R = "`$('Reconcile (atomic)').item.json"
    $ret = Build-Return @(2640, 0) @(
        ,@('ok','true','boolean')
        ,@('db_balance_before', "={{ $R.db_balance_before }}", 'number')
        ,@('confirmed_balance', "={{ $R.confirmed_balance }}", 'number')
        ,@('difference', "={{ $R.difference }}", 'number')
        ,@('reconciliation_tx_id', "={{ $R.reconciliation_tx_id }}", 'string')
        ,@('currency', "={{ $R.currency }}", 'string')
        ,@('balance_after', "={{ $R.balance_after }}", 'number')
    )

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(880, -220) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_reconcile_account mit denselben Werten, immer zurückgerollt (nach dem Read-only-Check Reconcilable?). ok:false (z. B. Konto nicht abgleichbar, Stichtag in der Zukunft/vor dem letzten Abgleich) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte. Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 200 400

    $stickyFn = Build-Sticky 'fn_reconcile_account: Abgleich zum Stichtag' @(2200, -260) `
        'trg_finance_balance_update (bei Korrekturbuchung)' `
        'Karte und Buchung lesen dieselben fns: Saldo ZUM STICHTAG (fn_get_balance_as_of; Buchungen danach zählen nicht als Differenz), Ablehnungen aus fn_reconcile_blocker (Depot-/Kreditkonto, Stichtag in der Zukunft oder vor dem letzten Abgleich) schon VOR der Karte, bestätigter Saldo auf die Währungseinheit gerundet, Stand und Tag aus der Nachricht oder dem Angebot eines Dokuments (fn_stated_or_offered, vor dem Write eingelöst). fn_reconcile_account atomar: (1) UPDATE finance.accounts.last_reconciled_balance/_at, (2) nur bei Differenz != 0: INSERT reconciliation-Transaktion am Stichtag (amount=Diff). DB-Trigger pflegt den Saldo; balance_after = heutiger Saldo danach.' 240 520

    $nodes = @($trig, $resAcct, $ifAcct, $errAcct, $readBal, $ifOk, $errBlocked) + $wg.Nodes + @($summary, $reqApproval,
               $ifApproved, $retCancelled, $ifWriteOk, $errWrite, $ret, $stickyDry, $stickyFn)

    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Resolve Account' ) ) }
        'Resolve Account'        = @{ main = @( ,@( E 'Account unique?' ) ) }
        'Account unique?'        = @{ main = @(
            @( E 'Read DB Balance' ),
            @( E 'Account ambiguous' )
        ) }
        'Read DB Balance'        = @{ main = @( ,@( E 'Balance read?' ) ) }
        'Balance read?'          = @{ main = @(
            @( E 'Reconcilable?' ),
            @( E 'Account gone' )
        ) }
        'Reconcilable?'          = @{ main = @(
            @( E 'Dry run' ),
            @( E 'Reconcile blocked' )
        ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'              = @{ main = @(
            @( E 'Reconcile (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Reconcile (atomic)'     = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'              = @{ main = @(
            @( E 'Return' ),
            @( E 'Reconcile rejected' )
        ) }
    }

    $nodes += $found.If, $found.Err
    return Build-Workflow 'agent.finance.tool_reconcile_account' $nodes $conns `
        @{ Category = 'accounts' }
}
