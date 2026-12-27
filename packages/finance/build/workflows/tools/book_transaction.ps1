#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- tool_book_transaction (externe Ausgabe/Einnahme, ein Bein) ---
# Bucht eine einzelne Transaktion auf ein Konto gegen eine externe (nicht getrackte)
# Gegenseite, kein Transfer. direction (inflow/outflow) -> Vorzeichen rechnet die DB-Function.
function Build-BookTransaction {
    # Bar-Weg liest Absender (agent.*) und Haushalts-Einstellung (core.config): Haupt-Credential wie tool_send_account_emoji_picker.
    $credMain = $CRED_POSTGRES
    # Enge Paket-Schreibrolle (finance_rw) statt Owner-Cred; Build-Pg liest $CRED_POSTGRES per Dynamic-Scope.
    $CRED_POSTGRES = $CRED_FINANCE_RW
    $trig = Build-Trigger @('account_name','direction','amount','transaction_date','description','category','paid_in_cash')

    # Bar bezahlt: die DB waehlt das Bargeld-Konto des Absenders oder liefert die Frage mit zwei Knoepfen (finance.fn_cash_route);
    # ohne paid_in_cash reicht sie account_name unveraendert durch. Laeuft immer, damit Resolve Account nur einen Namens-Pfad kennt.
    $route = Build-Pg 'Cash route' @(0, 0) "=SELECT finance.fn_cash_route(`$1::jsonb) AS r;" ([ordered]@{
        chat_id = "String(`$('Start').item.json.chat_id || '')"; paid_in_cash = "String(`$('Start').item.json.paid_in_cash || '')"
        account_name = '$(''Start'').item.json.account_name'; direction = '$(''Start'').item.json.direction'; amount ='$(''Start'').item.json.amount'; description = '$(''Start'').item.json.description'
    }) -Cred $credMain
    $R = "`$('Cash route').item.json.r"
    $ifRefused = Build-If 'Cash refused?' @(0, 200) "={{ $R.ok }}" 'false' 'equals' 'boolean'
    $errCash = Build-ToolError 'Cash refused' @(220, 400) "={{ $R.reason }}"
    $ifAsk = Build-If 'Ask about cash?' @(110, -200) "={{ $R.mode }}" 'ask' 'equals' 'string'
    $sendAsk = New-TelegramInlineKeyboardSendNode 'Send cash question' -Message 'reply' @(330, -400) "={{ $R.text }}" `
        @( @{ Text = "={{ $R.buttons[0].text }}"; Data = "={{ $R.buttons[0].data }}" }, @{ Text = "={{ $R.buttons[1].text }}"; Data = "={{ $R.buttons[1].data }}" } ) `
        -ChatIdExpr "={{ String(`$('Start').item.json.chat_id || '') }}"
    $retAsk = Build-Return @(550, -400) @(
        ,@('ok', 'true', 'boolean')
        ,@('booked', 'false', 'boolean')
        ,@('note', 'Nothing was booked: the question whether to track cash was already sent with two buttons. Reply with at most one short sentence, do not ask which account and do not offer to create one.', 'string')
    ) -Name 'Return asked'

    $resAcct = Build-Pg 'Resolve Account' @(220, 0) `
        "=SELECT id, hit_count, candidates, currency, label FROM finance.fn_resolve_account((`$1::jsonb)->>'account_name');" `
        ([ordered]@{ account_name = '$(''Cash route'').item.json.r.account_name' })

    $ifAcct = Build-If 'Account unique?' @(440, 0) "={{ `$json.hit_count }}" '1' 'equals' 'number'

    $errAcct = Build-ToolError 'Account ambiguous' @(660, 200) `
        "=Account '{{ `$('Cash route').item.json.r.account_name }}' resolves to {{ `$('Resolve Account').item.json.hit_count }} matches. Candidates: {{ JSON.stringify(`$('Resolve Account').item.json.candidates) }}. Ask the user which exact account."

    # reserve_breach -> als DB-gerenderte NOTE-Zeichenkette durchreichen (COALESCE -> nie NULL: n8n-Set-
    # Typ-Validierung null-sicher; die Note traegt Konto + Fehlbetrag, der Agent formuliert um). Strukturobjekt
    # bleibt in der fn (Tests/Advisor) — das Tool zeigt dem LLM nur die menschliche Note.
    $wg = New-FnWriteGate -Fn 'finance.fn_book_transaction' -DryPos @(660, 0) -WritePos @(1980, 0) `
        -WriteName 'Book transaction (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, (r->>'tx_id')::int AS tx_id, (r->>'amount')::numeric AS amount, (r->>'account_balance')::numeric AS account_balance, COALESCE(r->'reserve_breach'->>'note', '') AS reserve_breach" `
        -Params ([ordered]@{
            chat_id = '$(''Start'').item.json.chat_id'
            account_id       = '$(''Resolve Account'').item.json.id'
            amount           = '$(''Start'').item.json.amount'
            direction        = '$(''Start'').item.json.direction'
            category         = '$(''Start'').item.json.category'
            description      = '$(''Start'').item.json.description'
            transaction_date = '$(''Start'').item.json.transaction_date'
        })

    # --- HITL approval gate (before the atomic write) ---
    # Betrag in der Konto-Waehrung (Resolve Account liest accounts.currency mit), nie ein festes EUR.
    $S = "`$('Start').item.json"
    $W = Get-WritePayloadExpr   # Zahlen wie gelesen und gespeichert, nie der Rohtext ("200.000")
    $summary = New-HitlSummary -Kind book -Pos @(1320, 0) -Title 'finance.hitl.book_transaction' -LinesExpr $wg.CardLinesExpr -Lines @(
        (New-HitlLine 'finance.label.account'   "`$('Resolve Account').item.json.label")
        (New-HitlLine 'finance.label.direction' "$S.direction" -Kind enum -Enum 'finance.enum.direction')
        (New-HitlLine 'core.label.amount'       "$W.amount" -Kind money -Currency "`$('Resolve Account').item.json.currency")
        (New-HitlLine 'finance.label.purpose'   "$S.description")
        (New-HitlLine 'core.label.date'         "`$('Dry run').item.json.r.effective.transaction_date" -Kind date)   # DB-Default heute (Probelauf)
    )

    $reqApproval = Build-CallWorkflow 'Request Approval' @(1540, 0) $gateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })

    $ifApproved = Build-If 'Approved?' @(1760, 0) "={{ `$json.approved }}" 'true' 'equals' 'boolean'

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(1980, 200) 'the book_transaction action'

    $ifWriteOk = Build-If 'Write ok?' @(2200, 0) "={{ `$json.ok }}" 'true' 'equals' 'boolean'

    $errWrite = Build-ToolError 'Transaction rejected' @(2420, 200) `
        "={{ `$('Book transaction (atomic)').item.json.reason }}"

    $ret = Build-Return @(2420, 0) @(
        ,@('ok','true','boolean')
        ,@('tx_id', "={{ `$('Book transaction (atomic)').item.json.tx_id }}", 'number')
        ,@('amount', "={{ `$('Book transaction (atomic)').item.json.amount }}", 'number')
        ,@('account_balance', "={{ `$('Book transaction (atomic)').item.json.account_balance }}", 'number')
        ,@('reserve_breach', "={{ `$('Book transaction (atomic)').item.json.reserve_breach }}", 'string')
    )

    $stickyDry = Build-Sticky 'Probelauf vor der Karte' @(660, -200) `
        'core.fn_dry_run (DB ist das Gesetz)' `
        'Dry run = fn_book_transaction mit denselben Werten, immer zurückgerollt. ok:false (ungültige direction, amount<=0, fee auf inflow) -> Dry run rejected: KEINE Karte, card_sent:false + reason an den Agenten. ok:true -> Karte; Hinweis-Zeilen der fn (card_lines) hängen unten an. Echte Exception -> Abbruch + errorWorkflow-Alarm. Der echte Write nach dem Tipp prüft erneut (Write ok?).' 200 440

    $stickyBalance = Build-Sticky 'DB-Automatik balance + Reserve-Wächter' @(1980, -200) `
        'finance.fn_book_transaction (atomar) + trg_finance_balance_update + reserve_breach' `
        'Schreibt finance.fn_book_transaction atomar: EIN Bein auf EIN Konto (externe Ausgabe/Einnahme, kein Transfer). direction -> Vorzeichen (outflow=-, inflow=+); category Default other (fee nur outflow). Danach pflegt trg_finance_balance_update den Saldo automatisch -- der Workflow bucht den Saldo nie selbst. WS-C2 Reserve-Wächter: bei einem OUTFLOW prüft die fn nach dem Write, ob der Saldo unter den für Sparziele reservierten Betrag gefallen ist (fn_reserve_breach) und faltet eine deutsche Hinweis-Note in reserve_breach (sonst leer) -> der Agent spricht den Owner proaktiv an. Kein Block (advisory).' 240 460

    $stickyOk = Build-Sticky 'Write ok? (korrigierbare Ablehnung)' @(2420, -200) `
        'fn-Rückgabe {ok:false, reason}' `
        'Ungültige direction, amount<=0 oder fee auf inflow liefert die fn als {ok:false, reason} -> Transaction rejected reicht reason an den Agenten (weiche Rückfrage, kein RAISE/Owner-Alert). Nur ok=true bucht wirklich. Normalerweise fängt schon der Probelauf das vor der Karte ab.' 200 400

    $stickyCash = Build-Sticky 'Bar bezahlt (Bargeld optional)' @(-60, -760) `
        'Cash route: finance.fn_cash_route entscheidet, nie das Modell' `
        'Ohne paid_in_cash geht account_name unverändert weiter. Bar bezahlt: gibt es ein Bargeld-Konto (Kontoart wallet, eigenes vor gemeinsamem), wird darauf gebucht, egal welchen Namen das Modell nannte. Sonst keine Buchung: Erwachsene bekommen die Frage mit zwei Knöpfen (Send cash question, Text in ihrer Sprache aus der DB); beim ersten Mal mit Erklärung, nach einem Nein kurz. Der Tipp landet ohne KI in finance.fn_handle_cash_cb (Nein merkt sich der Haushalt in core.config, Ja fragt nach dem Bestand für tool_create_account). Kind oder unbekannter Absender -> Cash refused. Nach der Frage endet das Werkzeug mit Return asked (booked false, Hinweis ans Modell: keine Konto-Rückfrage, kein Konto anlegen). Läuft mit dem Haupt-Credential (liest agent.* und core.config), der Rest des Werkzeugs unter finance_rw.' 760 1260

    $nodes = @($trig, $route, $ifRefused, $errCash, $ifAsk, $sendAsk, $retAsk, $resAcct, $ifAcct, $errAcct) + $wg.Nodes + @(
               $summary, $reqApproval, $ifApproved, $retCancelled,
               $ifWriteOk, $errWrite, $ret, $stickyDry, $stickyBalance, $stickyOk, $stickyCash)

    $conns = [ordered]@{
        'Start'                     = @{ main = @( ,@( E 'Cash route' ) ) }
        'Cash route'                = @{ main = @( ,@( E 'Cash refused?' ) ) }
        'Cash refused?'             = @{ main = @( @( E 'Cash refused' ), @( E 'Ask about cash?' ) ) }
        'Ask about cash?'           = @{ main = @( @( E 'Send cash question' ), @( E 'Resolve Account' ) ) }
        'Send cash question'        = @{ main = @( ,@( E 'Return asked' ) ) }
        'Resolve Account'           = @{ main = @( ,@( E 'Account unique?' ) ) }
        'Account unique?'           = @{ main = @(
            @( E 'Dry run' ),
            @( E 'Account ambiguous' )
        ) }
        'Dry run'                   = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'               = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary'    = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'          = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'                 = @{ main = @(
            @( E 'Book transaction (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Book transaction (atomic)' = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'                 = @{ main = @(
            @( E 'Return' ),
            @( E 'Transaction rejected' )
        ) }
    }

    return Build-Workflow 'agent.finance.tool_book_transaction' $nodes $conns `
        @{ Category = 'bookings' }
}

