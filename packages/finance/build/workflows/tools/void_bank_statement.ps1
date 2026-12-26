#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_void_bank_statement (Monats-Check) ---
# Nimmt den juengsten Kontoabgleich eines Kontos zurueck (finance.fn_void_bank_statement), egal ob Kontoauszug oder
# Chat-Abgleich: beim Auszug alle seine Buchungen, die uebersprungenen Termine, die gelernten Kennungen und den
# Abgleichsstand; beim Chat-Abgleich den Stand davor, seine uebersprungenen Termine und die Korrekturbuchung. Danach
# kann ein Auszug fuer den Zeitraum (neu) geschickt werden.
function Build-VoidBankStatement {
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('account_name')

    # Juengste Abgleich-Zeile (finance.reconciliations) entscheidet; ohne Zeile (Sicherung von vor der Liste) der juengste
    # Auszug. Auszugs-Felder bleiben leer, wenn der juengste Abgleich ein Chat-Abgleich ist.
    $resolve = Build-Pg 'Read latest reconciliation' @(220, 0) `
        "=SELECT a.id AS account_id, r.label AS account_label, a.name AS account_name, a.currency, r.hit_count, (rc.id IS NOT NULL OR b.id IS NOT NULL) AS has_reconciliation, b.period_start::text AS period_start, b.period_end::text AS period_end, (SELECT count(*) FROM finance.transactions t WHERE t.bank_statement_id = b.id)::int AS bookings FROM finance.fn_resolve_account((`$1::jsonb)->>'account_name', NULL, TRUE) r LEFT JOIN finance.accounts a ON a.id = r.id LEFT JOIN LATERAL (SELECT x.id, x.bank_statement_id FROM finance.reconciliations x WHERE x.account_id = r.id ORDER BY x.id DESC LIMIT 1) rc ON true LEFT JOIN LATERAL (SELECT * FROM finance.bank_statements s WHERE s.account_id = r.id AND (rc.id IS NULL OR s.id = rc.bank_statement_id) ORDER BY s.period_end DESC LIMIT 1) b ON true;" `
        ([ordered]@{ account_name = '$(''Start'').item.json.account_name' })
    # Heute immer eine Zeile; bliebe sie nach einer Query-Aenderung aus, faengt 'Something to undo?' das leere Item ab.
    $resolve['alwaysOutputData'] = $true
    $ifFound = Build-If 'Something to undo?' @(440, 0) "={{ `$json.hit_count === 1 && `$json.has_reconciliation === true }}" 'true' 'equals' 'boolean'
    $err = Build-ToolError 'Nothing to undo' @(660, 200) `
        "={{ `$('Read latest reconciliation').item.json.hit_count !== 1 ? 'No unique active account with this name - ask which account is meant.' : 'This account has no reconciliation and no imported statement to take back.' }}"

    $R = "`$('Read latest reconciliation').item.json"
    $wg = New-FnWriteGate -Fn 'finance.fn_void_bank_statement' -DryPos @(660, 0) -WritePos @(1980, 0) `
        -WriteName 'Void reconciliation' -WriteSelect 'r' `
        -Params ([ordered]@{ account_id = "$R.account_id" })
    # Art aus dem Probelauf (dieselbe fn wie der Write): Chat-Abgleich -> eigener Titel, Zeilen aus card_lines der fn;
    # Kontoauszug -> Zeitraum und Anzahl von hier, Wirkung je Konto aus card_lines.
    $isStmt = "(`$('Dry run').item.json.r.kind === 'statement')"
    $summary = New-HitlSummary -Kind delete -Pos @(1320, 0) -Title 'finance.hitl.void_bank_statement' `
        -TitleKeyExpr "($isStmt ? 'finance.hitl.void_bank_statement' : 'finance.hitl.void_reconciliation')" `
        -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'finance.label.account' "$R.account_label")
        (New-HitlLine 'finance.label.statement_period' "'finance.tpl.statement_period'" -Kind tpl -If $isStmt -Params @{
            from = (New-HitlValue -Kind date -Value "$R.period_start"); to = (New-HitlValue -Kind date -Value "$R.period_end") })
        (New-HitlLine 'finance.label.statement_bookings_removed' "$R.bookings" -Kind number -If $isStmt)
        (New-HitlNote -Key 'finance.note.statement_void' -If $isStmt)
    )
    $reqApproval = Build-CallWorkflow 'Request Approval' @(1540, 0) $GateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })
    $ifApproved = Build-If 'Approved?' @(1760, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'
    $retCancelled = Build-ToolCancelled 'Return cancelled' @(1980, 200) 'taking back the last reconciliation (nothing changed)'

    $ifOk = Build-If 'Voided?' @(2200, 0) "={{ `$json.r.ok }}" 'true' 'equals' 'boolean'
    $errVoid = Build-ToolError 'Not voided' @(2420, 200) "={{ `$('Void reconciliation').item.json.r.reason }}"
    $V = "`$('Void reconciliation').item.json.r"
    $ret = Build-Return @(2420, 0) @(
        ,@('ok', 'true', 'boolean')
        ,@('kind', "={{ $V.kind }}", 'string')
        ,@('account_label', "={{ $R.account_label }}", 'string')
        ,@('account_name', "={{ $R.account_name }}", 'string')
        ,@('confirmed_at', "={{ $V.confirmed_at }}", 'string')
        ,@('confirmed_until_after', "={{ $V.confirmed_until_after || '' }}", 'string')
        ,@('period_start', "={{ $V.period_start || '' }}", 'string')
        ,@('period_end', "={{ $V.period_end || '' }}", 'string')
        ,@('removed_bookings', "={{ $V.voided_tx_count }}", 'number')
        ,@('reverted_loans', "={{ $V.reverted_loans }}", 'array')
    )

    $sticky = Build-Sticky 'Überblick' @(220, -300) `
        'Letzten Kontoabgleich zurücknehmen (nur der jüngste, LIFO)' `
        'Read latest reconciliation löst das Konto per Name auf und liest die jüngste Abgleich-Zeile (finance.reconciliations); gehört sie zu einem Auszug, dessen Zeitraum und Anzahl Buchungen für die Karte. Dry run = dieselbe fn als Probelauf VOR der Karte (immer zurückgerollt): Ablehnung -> Dry run rejected, KEINE Karte; seine Art (kind) wählt Titel und Zeilen, seine reconciliation_id (ohne Abgleich-Zeilen die Auszugs-id) geht über effective in den Write (kam zwischen Karte und Tipp ein Abgleich dazu, lehnt die fn ohne Schreiben ab). Kontoauszug: alle Buchungen mit bank_statement_id (je Gruppe über fn_void_transaction), gesetzte Skips, gelernte Kennungen, Abgleichsstand davor und das Aggregat. Chat-Abgleich: Stand davor, seine Skips, die Korrekturbuchung; Karte mit Saldo und dem Datum, bis zu dem danach bestätigt ist. Beide: Käufe/Verkäufe, die nur dieser Stand deckte, zählen wieder; Zahlungen eines Kredits über dieses Konto werden neu in Zins und Tilgung geteilt, weil ein übersprungener Raten-Termin wieder offen ist, und ein dadurch wieder offener Kredit läuft wieder (reverted_loans). Die Karte nennt beides und die Wirkung je Konto (card_lines der fn). Ein Skip eines Dauerauftrags zum anderen Konto bleibt, solange jenes die Fälligkeit bestätigt (geht an dessen Abgleich über). Nicht zurück: gelernte Kontonummer und Plan-Anpassungen.' 320 400

    $nodes = @($trig, $resolve, $ifFound, $err) + $wg.Nodes + @($summary, $reqApproval, $ifApproved, $retCancelled, $ifOk, $errVoid, $ret, $sticky)
    $conns = [ordered]@{
        'Start'                      = @{ main = @( ,@( E 'Read latest reconciliation' ) ) }
        'Read latest reconciliation' = @{ main = @( ,@( E 'Something to undo?' ) ) }
        'Something to undo?'         = @{ main = @( @( E 'Dry run' ), @( E 'Nothing to undo' ) ) }
        'Dry run'                    = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'                = @{ main = @( @( E 'Build Approval Summary' ), @( E 'Dry run rejected' ) ) }
        'Build Approval Summary'     = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'           = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'                  = @{ main = @( @( E 'Void reconciliation' ), @( E 'Return cancelled' ) ) }
        'Void reconciliation'        = @{ main = @( ,@( E 'Voided?' ) ) }
        'Voided?'                    = @{ main = @( @( E 'Return' ), @( E 'Not voided' ) ) }
    }
    return Build-Workflow 'agent.finance.tool_void_bank_statement' $nodes $conns @{ Category = 'import' }
}
