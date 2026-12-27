#Requires -Version 7.6
# Die geteilte Monats-Check-Kette: Prepare statement
# (finance.fn_statement_prepare) -> Karte -> Gate -> Apply statement (finance.fn_apply_bank_statement, fingerprint aus der
# Karte) -> Return. Konsumenten: tool_reconcile_bank_statement (gedruckter Auszug per Vision) und tool_import_bank_export
# (Bank-Export-Datei per festem Leser). Die Rohwerte ($StmtParams) liefert der Konsument; alles Rechnen + die Kartenzeilen
# kommen aus der DB (eine Adresse). Konten zeigt die Kette nur mit Anzeigename (account_label); account_name ist Tool-Eingabe. Helper-Datei ohne Build-* (Builder-Discovery liefert 0 Builder); gelesen nur in
# Funktionskoerpern -> Ladereihenfolge egal.
#
# New-StatementGateChain -X <Start-x> -StmtParams <[ordered] Rohwerte fuer Build-Pg> -Title <finance.hitl.*>
#   -CancelAction <ASCII, Build-ToolCancelled> [-ReturnExtra <@(,@(name, expr, type))> ] [-NotReadyExtra <gleiche Form, Felder fuer jeden Ausgang ohne Buchung>]
#   [-RecurringParams <[ordered] chat_id, period_start, period_end, lines fuer finance.fn_import_stage_recurring> -CollectExpr <JS: Einrichtung>]
#   [-MoreToSayExpr <JS: das Ergebnis nennt etwas, das der fertige Satz nicht sagt; dann antwortet das Modell>]
#   -> @{ Nodes; Conns; Entry = 'Prepare statement' }. Der Konsument verbindet seinen letzten Knoten mit Entry.
#   Mit -RecurringParams erkennt die Kette Dauerauftraege (nichts gebucht, Vorschlags-Stapel): bei already_covered/already_imported
#   statt der Sackgasse ('Stage recurring' -> 'Return covered', Konto und Saldo-Probe aus der Prepare) und nach der Buchung, wenn
#   CollectExpr wahr ist ('Stage after check'; die Vorschlaege folgen der Monats-Check-Karte). Der Export-Konsument nutzt das nicht.
function New-StatementGateChain {
    param([int]$X, [Parameter(Mandatory)]$StmtParams, [Parameter(Mandatory)][string]$Title,
          [Parameter(Mandatory)][string]$CancelAction, [array]$ReturnExtra = @(), [array]$NotReadyExtra = @(),
          $RecurringParams = $null, [string]$CollectExpr = 'false', [string]$MoreToSayExpr = 'false')
    $prepare = Build-Pg 'Prepare statement' @($X, 0) "=SELECT finance.fn_statement_prepare(`$1::jsonb) AS r;" $StmtParams
    $ifPrep = Build-If 'Statement ok?' @(($X + 220), 0) "={{ `$json.r.ok }}" 'true' 'equals' 'boolean'
    $P = "`$('Prepare statement').item.json.r"
    $notReadyFields = @(
        ,@('ok', 'false', 'boolean')
        ,@('code', "={{ $P.code }}", 'string')
        ,@('error', "={{ $P.reason }}", 'string')
        # export_invalid: die betroffene Zeile der Datei (aus der Leser-fn), damit der Agent sie dem Nutzer nennt
        ,@('row_no', "={{ $P.row_no === undefined || $P.row_no === null ? '' : String($P.row_no) }}", 'string')
        ,@('candidates', "={{ $P.candidates || [] }}", 'array')
        # Konto-Waechter (Bank-Export-Datei): erkannte Bank der Datei + das Konto, um das es geht (aus der DB, nie geraten)
        ,@('bank', "={{ $P.bank || '' }}", 'string')
        ,@('account_label', "={{ $P.account_label || '' }}", 'string')
        ,@('account_name', "={{ $P.account_name || '' }}", 'string')
        ,@('account_number', "={{ $P.account_number || '' }}", 'string')
        ,@('difference', "={{ $P.difference === undefined || $P.difference === null ? '' : String($P.difference) }}", 'string')
        ,@('balance_verified', "={{ $P.balance_verified === true }}", 'boolean')
        ,@('closing_balance', "={{ $P.closing_balance === undefined || $P.closing_balance === null ? '' : String($P.closing_balance) }}", 'string')
        ,@('balance_date', "={{ $P.balance_date || '' }}", 'string')
        ,@('currency', "={{ $P.currency || '' }}", 'string')
        # gedruckter Kontoinhaber eines unbekannten Kontos als Inhaber-Vorschlag (aus der DB)
        ,@('owner_person', "={{ $P.owner_person || '' }}", 'string')
        ,@('owner_joint', "={{ $P.owner_joint === true }}", 'boolean')
        # Pool-Regel (transfer_choice_required): die eine unklare Zahlung, damit der Agent sie beim Nachfragen nennt
        ,@('payment_amount', "={{ $P.amount === undefined || $P.amount === null ? '' : String($P.amount) }}", 'string')
        ,@('payment_date', "={{ $P.date || '' }}", 'string')
        ,@('payment_dates', "={{ $P.payment_dates || [] }}", 'array')   # correction_unknown: mehrere Zahlungen passen
        # already_covered: bis wann bestaetigt, ab wann ein Auszug weiterhilft (sonst Sackgasse)
        ,@('covered_until', "={{ $P.covered_until || '' }}", 'string')
        ,@('useful_from', "={{ $P.useful_from || '' }}", 'string')
    ) + $NotReadyExtra
    $errPrep = Build-Set 'Statement not ready' @(($X + 550), 200) $notReadyFields
    # Unbekanntes Konto mit gedrucktem, geprueftem Endstand: Angebot an die gedruckte Nummer, damit tool_create_account den Stand
    # ohne Rueckfrage bucht (fn_create_account nimmt ihn nur bei Gleichheit). Ein Fehler hier kippt die Antwort nie.
    $offerOrigin = if ($StmtParams.Contains('source')) { $StmtParams['source'] } else { "'statement'" }
    $offer = Build-Pg 'Offer opening balance' @(($X + 330), 200) "=SELECT finance.fn_offer_statement_balance((`$1::jsonb)->'prep', (`$1::jsonb)->>'chat_id', (`$1::jsonb)->>'origin') AS r;" `
        ([ordered]@{ prep = $P; chat_id = "String(`$('Start').first().json.chat_id || '')"; origin = $offerOrigin })
    $offer['onError'] = 'continueRegularOutput'

    # adjust_key = was gebucht wuerde, aus Kennungen, Tagen und Betraegen: Ein neu gelesenes Foto schreibt Namen und Verwendungszweck anders
    # (sie stecken auch im fingerprint), die Lage bleibt dieselbe. Hier wirkt alles, was der Nutzer nach Anpassen aendern kann.
    # Je Liste eine eigene Kennung: Auch erkannte, aber nicht gebuchte Zahlungen (blocked, savings_plan_pending) lassen sich korrigieren.
    $adjustKey = "[$P.account_id, $P.cut, $P.period_end, $P.drift, $P.closing_balance].concat(['matched', 'already_booked', 'blocked', 'savings_plan_pending'].flatMap(list => ($P[list] || []).map(m => [list, m.kind, m.recurring_payment_id, m.due_date, m.line_date, m.amount, m.other_account_id].join(':'))).sort()).join('|')"
    $summary = New-HitlSummary -Kind book -Pos @(($X + 440), 0) -Title $Title `
        -AdjustKey $adjustKey `
        -TitleParams @{ account = "$P.account_label" } -LinesExpr "($P.card_lines || [])"
    $reqApproval = Build-CallWorkflow 'Request Approval' @(($X + 660), 0) $GateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').first().json.chat_id }}" })
    $ifApproved = Build-If 'Approved?' @(($X + 880), 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'
    # Anpassen: der Agent sieht die Karte nicht -> erkannte Zahlungen als Daten (Namen fuer payment_corrections). Ein Export ohne
    # gedruckten Stand verlangt ihn in jeder neuen Nachricht (closing_balance_required): gleich in derselben Frage erbitten.
    $askBalance = if ($StmtParams.Contains('source')) { ' If proposal has a closing_balance, ask in the same question also for the current balance as the bank app shows it now, because every new message must state it again.' } else { '' }
    $retCancelled = Build-ToolCancelled 'Return cancelled' @(($X + 1100), 200) $CancelAction -AdjustAskMore $askBalance -Extra (@(
        ,@('recognised_payments', "={{ (`$json.outcome === 'adjust' || `$json.unchanged === true) ? ($P.matched || []).filter(m => m.kind === 'recurring').map(m => ({ name: m.name, amount: m.amount, payment_date: m.line_date })) : [] }}", 'array')
    ) + $NotReadyExtra)

    $applyParams = [ordered]@{}
    foreach ($k in $StmtParams.Keys) { $applyParams[$k] = $StmtParams[$k] }
    $applyParams['fingerprint'] = "$P.fingerprint"
    $applyParams['chat_id'] = "String(`$('Start').first().json.chat_id || '')"
    $apply = Build-Pg 'Apply statement' @(($X + 1100), 0) "=SELECT finance.fn_apply_bank_statement(`$1::jsonb) AS r;" $applyParams
    $ifApplied = Build-If 'Booked?' @(($X + 1320), 0) "={{ `$json.r.ok }}" 'true' 'equals' 'boolean'
    $A = "`$('Apply statement').item.json.r"
    $errApply = Build-Set 'Not booked' @(($X + 1540), 200) (@(
        ,@('ok', 'false', 'boolean')
        ,@('code', "={{ $A.code || '' }}", 'string')
        ,@('error', "={{ $A.reason }}", 'string')
    ) + $NotReadyExtra)
    # Eigener Knoten nach dem Commit: scheitert der Satz, bleibt die Buchung, und das Modell antwortet aus den Feldern.
    $sayNode = Build-Pg 'Say result' @(($X + 1430), -100) "=SELECT core.fn_person_ui_text((`$1::jsonb)->>'chat_id', (`$1::jsonb)->'report', (`$1::jsonb)->>'lang') AS say, core.fn_person_ui_text((`$1::jsonb)->>'chat_id', (`$1::jsonb)->'report', 'en') AS say_en;" `
        ([ordered]@{ chat_id = "String(`$('Start').first().json.chat_id || '')"; report = "$A.report || []"; lang = "String(`$('Start').first().json.user_language || '')" }) -ContinueOnError
    $say = "`$('Say result').first().json.say"
    $retList = @(
        ,@('ok', 'true', 'boolean')
        ,@('account_label', "={{ $P.account_label }}", 'string')
        ,@('account_name', "={{ $P.account_name }}", 'string')
        ,@('period_start', "={{ $P.period_start }}", 'string')
        ,@('period_end', "={{ $P.period_end }}", 'string')
        ,@('currency', "={{ $P.currency }}", 'string')
        # Die fertige Antwort (finance.fn_statement_report, core.fn_person_ui_text). Die Einzelwerte des Rests fehlen hier bewusst: das Modell baut daraus
        # eine zweite Karte aus Text. Die uebrigen Felder tragen Rueckfragen und spaetere Fragen des Nutzers.
        # Sprache ohne Katalog-Text: der englische Satz, damit das Modell nur uebersetzt und nichts weglaesst.
        ,@('tell_user', "={{ $say || `$('Say result').first().json.say_en || '' }}", 'string')
        ,@('final_reply', (Get-FinalReplyExpr -TextJs "$say || null" -OnlyIfJs "!($MoreToSayExpr)"), 'string')   # Add-AgentReplyNodes
        # Anlaesse der einen Rueckfrage ($statementResultRules in agent.finance.ps1, gleiche Reihenfolge)
        ,@('provider_payments_unassigned', "={{ $P.pool_unassigned || 0 }}", 'number')
        ,@('question_open', "={{ [$A.unknown_mandates, $P.iban_ambiguous, ($A.drift_amount || $P.open_difference) ? $A.difference_candidates : [], $P.plan_suggestions].some(l => (l || []).length > 0) || Number($P.pool_unassigned || 0) > 0 }}", 'boolean')
        ,@('open_difference', "={{ $P.open_difference || 0 }}", 'number')
        ,@('on_the_way', "={{ $P.on_the_way || 0 }}", 'number')
        ,@('transfers', "={{ $A.transfers || [] }}", 'array')
        ,@('difference_before_period', "={{ $A.drift_amount || 0 }}", 'number')
        # Buchungen mit gleichem Betrag wie eine Abweichung: erst nachsehen, dann vorschlagen
        ,@('difference_candidates', "={{ $A.difference_candidates || [] }}", 'array')
        ,@('transfers_unclear', "={{ $A.transfers_unclear || [] }}", 'array')
        ,@('iban_ambiguous', "={{ $P.iban_ambiguous || [] }}", 'array')
        # aeltere Kredit-Zahlungen, die ein Nachtrag aus dem Auszug neu in Zins und Tilgung aufteilt
        ,@('loan_payments_resplit', "={{ $A.loan_payments_resplit || [] }}", 'array')
        # Einnahme zum ersten Mal anders als geplant: Angebot fuer den neuen Planbetrag (fn_statement_plan_change)
        ,@('plan_suggestions', "={{ $P.plan_suggestions || [] }}", 'array')
        ,@('savings_plan_estimated', "={{ $A.savings_plan_estimated || [] }}", 'array')
        ,@('unknown_direct_debits', "={{ $A.unknown_mandates || [] }}", 'array')
        ,@('balance_after', "={{ $A.balance_after }}", 'number')
        ,@('outlook', "={{ $A.outlook || {} }}", 'object')
        # faellige Auszuege nach diesem Abgleich (fn_statements_due): ersetzt eine aeltere Liste aus dem Chat-Gedaechtnis
        ,@('statements_due', "={{ $A.statements_due || [] }}", 'array')
    ) + $ReturnExtra
    $recNodes = @()
    if ($RecurringParams) {
        # Erkennung, wenn der Monat schon bestaetigt ist (sonst Sackgasse: Zeilen weg, "kann nicht lesen")
        $ifCovered = Build-If 'Covered month?' @(($X + 440), 400) "={{ ['already_covered', 'already_imported'].includes($P.code) }}" 'true' 'equals' 'boolean'
        $stageParams = [ordered]@{ mode = "'statement'"; account_id = "$P.account_id"; balance_verified = "$P.balance_verified === true" }
        foreach ($k in $RecurringParams.Keys) { $stageParams[$k] = $RecurringParams[$k] }
        $stage = Build-Pg 'Stage recurring' @(($X + 660), 400) "=SELECT finance.fn_import_stage_recurring(`$1::jsonb) AS r;" $stageParams
        $stage['onError'] = 'continueRegularOutput'   # eine gescheiterte Erkennung darf die Antwort nie kippen
        $retCovered = Build-Set 'Return covered' @(($X + 880), 400) ($notReadyFields + @(
            ,@('recurring', "={{ `$('Stage recurring').item.json.r || {} }}", 'object')
        ))
        # Einrichtung: nach der Buchung (Monats-Check-Karte zuerst), Saldo-Probe bestanden
        $ifCollect = Build-If 'Collect recurring?' @(($X + 1540), -240) "={{ $CollectExpr }}" 'true' 'equals' 'boolean'
        $stageAfter = [ordered]@{ mode = "'statement'"; account_id = "$P.account_id"; balance_verified = 'true' }
        foreach ($k in $RecurringParams.Keys) { $stageAfter[$k] = $RecurringParams[$k] }
        $stage2 = Build-Pg 'Stage after check' @(($X + 1760), -240) "=SELECT finance.fn_import_stage_recurring(`$1::jsonb) AS r;" $stageAfter
        $stage2['onError'] = 'continueRegularOutput'   # nach der Buchung: ein Fehler hier meldet nie eine gescheiterte Buchung
        $retRec = Build-Return @(($X + 1980), -240) (@($retList | Where-Object { $_[0] -ne 'final_reply' }) + @(,@('recurring', "={{ `$('Stage after check').item.json.r || {} }}", 'object'))) -Name 'Return with suggestions'
        $recNodes = @($ifCovered, $stage, $retCovered, $ifCollect, $stage2, $retRec)
    }
    $ret = Build-Return @(($X + 1540), 0) $retList

    $nodes = @($prepare, $ifPrep, $offer, $errPrep, $summary, $reqApproval, $ifApproved, $retCancelled, $apply, $ifApplied, $errApply, $sayNode, $ret) + $recNodes
    $conns = [ordered]@{
        'Prepare statement'      = @{ main = @( ,@( E 'Statement ok?' ) ) }
        'Statement ok?'          = @{ main = @( @( E 'Build Approval Summary' ), @( E 'Offer opening balance' ) ) }
        'Offer opening balance'  = @{ main = @( ,@( E 'Statement not ready' ) ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'              = @{ main = @( @( E 'Apply statement' ), @( E 'Return cancelled' ) ) }
        'Apply statement'        = @{ main = @( ,@( E 'Booked?' ) ) }
        'Booked?'                = @{ main = @( @( E 'Say result' ), @( E 'Not booked' ) ) }
        'Say result'             = @{ main = @( ,@( E 'Return' ) ) }
    }
    if ($RecurringParams) {
        $conns['Statement ok?']      = @{ main = @( @( E 'Build Approval Summary' ), @( E 'Covered month?' ) ) }
        $conns['Covered month?']     = @{ main = @( @( E 'Stage recurring' ), @( E 'Offer opening balance' ) ) }
        $conns['Stage recurring']    = @{ main = @( ,@( E 'Return covered' ) ) }
        $conns['Say result']         = @{ main = @( ,@( E 'Collect recurring?' ) ) }
        $conns['Collect recurring?'] = @{ main = @( @( E 'Stage after check' ), @( E 'Return' ) ) }
        $conns['Stage after check']  = @{ main = @( ,@( E 'Return with suggestions' ) ) }
    }
    return @{ Nodes = $nodes; Conns = $conns; Entry = 'Prepare statement' }
}

# Get-FinanceFileErrorExpr: Fehlertext der Vision-Konsumenten (tool_reconcile_bank_statement, tool_extract_finance_document),
# wenn tool_fetch_telegram_file die Datei ablehnt. Eine CSV- oder Excel-Datei (mime text/csv bzw. xlsx) ist ein
# Bank-Export -> Verweis auf tool_import_bank_export mit genau dieser file_id, statt der rohen Ablehnung (eine Adresse fuer beide Konsumenten).
function Get-FinanceFileErrorExpr {
    $F = "`$('Collect files').item.json"
    return "={{ ['text/csv', 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'].includes($F.mime) ? 'File ' + $F.failed_file_id + ' is a bank export file (CSV or Excel), not a photo or PDF - call tool_import_bank_export with this file_id (unless the file prints its balance, it also needs the balance the bank app shows right now).' + ($F.file_count > 1 ? ' Nothing was read - call this tool again without it.' : '') : $F.error }}"
}
