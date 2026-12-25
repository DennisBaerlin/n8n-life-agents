#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- agent.tool_human_approval (cross-agent HITL gate) ----------
# Generisches Human-in-the-Loop-Gate. Jedes Write-Tool ruft es vor dem Schreiben:
# es schickt die Werte als Bestaetigungs-Karte (Bild, sonst Text; New-HitlCardWait), wartet auf den Tipp und
# liefert { approved: bool, outcome }. Allgemeine Agent-Infrastruktur
# (Scope `agent`, wie agent.tool_load_context), daher kein .finance im Namen.
# Maker-Checker / Dual-Control: das Gate ist rollen-bewusst. Inputs summary + chat_id
# (= deterministische, nicht-spoofbare Sender-uid) + approval_tier
# (owner_only|owner_approval|owner_info|self, aus dem approval_matrix-Block des Paket-Manifests je Aufrufer). Drei Zweige
# (s. Overview-Sticky). Member-Pfad nur bei positiv verifiziertem Nicht-Owner; jeder andere Ausgang sendet
# fix an den Owner oder blockiert (Sicherheits-Invariante). Resolve-DB-Fehler = harter Stop (kein onError ->
# errorWorkflow alarmiert den Owner, kein Write = fail-closed). Geschrieben wird nur mit einer in agent.hitl_cards vermerkten Wahl.
# Textkatalog: summary ist ein Struktur-Objekt (New-HitlSummary im Tool; ein String nur aus Test-Harnesses), das
# Gate rendert es je Empfaenger in dessen Sprache (Render texts + Compose messages, Sticky 'Doc Texte je Sprache').
function Build-HumanApproval {
    $trig = Build-Trigger @('summary', 'approval_tier')   # chat_id wird von Build-Trigger immer ergaenzt

    $CRED_PG_RO = $CRED_CORE_RO
    $WAIT_MIN   = 10   # Wartegrenze je Karte (Minuten), zugleich Ablauf ihrer Zeile; danach ohne Wahl -> expired, kein Write

    # --- Texte je Empfaenger (Textkatalog): 'Render texts' holt Sprache/Locale/Texte fuer Owner + ggf. Mitglied
    # (core.fn_hitl_texts, core_ro), 'Compose messages' rendert Summary + Hinweis + Knoepfe je Sprache
    # (Get-HitlComposeJs). Beide ohne onError -> ein Fehler stoppt das Gate fail-closed (kein Write), wie Resolve.
    # Sie liefern nur Texte, Knoepfe und Bilddaten; der Empfaenger bleibt unten an Resolve sender/$OWNER_CHAT_ID gebunden
    # (New-HitlCardWait bricht den Build, wenn der Empfaenger die Text-Knoten referenziert).
    $render = Build-Pg 'Render texts' @(240, -720) `
        "=SELECT core.fn_hitl_texts(`$1::jsonb) AS r;" `
        ([ordered]@{ summary = '$(''Start'').item.json.summary'; chat_id = 'String($(''Start'').item.json.chat_id || '''')' })
    $render.credentials.postgres = $CRED_PG_RO
    $compose = [ordered]@{
        parameters = [ordered]@{ mode = 'runOnceForEachItem'; jsCode = (Get-HitlComposeJs) }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(460, -720)
        id = (New-Id); name = 'Compose messages'
    }
    $T = "`$('Compose messages').first().json"

    # --- Wiederhol-Sperre: das Modell ruft nach Abbrechen dasselbe Tool mit gleichen Eingaben erneut auf (ein Satz im
    # Tool-Ergebnis haelt es nicht ab). Ganz vorn, vor Texten und Zweigen: wurde dieselbe Karte in diesem Chat schon nicht bestaetigt
    # und lebt die Zeile noch -> keine Karte, {approved:false, repeat_blocked:true}. onError continue: scheitert die Abfrage, ist
    # blocked leer und die Karte geht normal raus (eine Karte verlangt ohnehin einen Tipp, fail-open schuetzt jeden Write).
    $repeatCheck = Build-Pg 'Repeat check' @(-280, -720) `
        "=SELECT agent.fn_get_hitl_repeat_blocked(`$1::jsonb) AS blocked;" `
        ([ordered]@{ chat_id = 'String($(''Start'').first().json.chat_id || '''')'; summary = '$(''Start'').first().json.summary' })
    $repeatCheck['onError'] = 'continueRegularOutput'
    $ifRepeat = Build-If 'Repeat blocked?' @(-150, -720) '={{ $json.blocked === true }}' 'true' 'equals' 'boolean'
    $retRepeat = Build-Set 'Return repeat' @(-20, -560) @(
        ,@('approved', 'false', 'boolean')
        ,@('repeat_blocked', 'true', 'boolean')
    )
    # --- Gleiche Karte nach Anpassen, auch noch eine Nachricht spaeter (agent.fn_claim_hitl_unchanged): entweder einmal zurueck ans Modell
    # ({approved:false, unchanged:true}, nur Summary mit adjust_key) oder die Karte kommt mit Hinweis (Compose messages liest hint).
    # Eigener Knoten: ein Fehler hier reisst die Wiederhol-Sperre nicht mit; onError continue -> die Karte kommt wie immer.
    $sameCheck = Build-Pg 'Unchanged check' @(-20, -720) `
        "=SELECT agent.fn_claim_hitl_unchanged(`$1::jsonb) AS r;" `
        ([ordered]@{ chat_id = 'String($(''Start'').first().json.chat_id || '''')'; summary = '$(''Start'').first().json.summary' })
    $sameCheck['onError'] = 'continueRegularOutput'
    $ifSame = Build-If 'Unchanged?' @(110, -720) '={{ ($json.r || {}).unchanged === true }}' 'true' 'equals' 'boolean'
    $retSame = Build-Set 'Return unchanged' @(240, -560) @(
        ,@('approved', 'false', 'boolean')
        ,@('unchanged', 'true', 'boolean')
    )
    # Empfaenger = einziger Entscheider der Karte: der Owner fest, ein Mitglied als kanonische chat_id der via fn_resolve_sender
    # verifizierten Person, nicht die roh eingehende chat_id. .first() statt .item: dazwischen liegen Pg-Knoten (Item-Paarung).
    # Leer -> agent.fn_open_hitl_card bricht ab (keine Karte, kein Write).
    # Platzhalter statt $OWNER_CHAT_ID: der Bau redigiert die echte Kennung nur, wenn sie allein in einem Feld steht, nicht im Ausdruck.
    $ownerJs  = "'__OWNER_CHAT_ID__'"
    $memberJs = "String(`$('Resolve sender').first().json.sender.chat_id || '')"
    # Ergebnis einer Karte explizit per Name lesen ($json ist danach die Ausgabe von 'Close pending'). Quelle ist allein die beim Schliessen
    # gelesene Wahl aus der Datenbank; fehlt sie (Ablauf, gefaelschte Weck-Anfrage), ist der Ausgang expired.
    # Get-ApprovedJs = der eine approved-Ausdruck (auch fuer Mark result unten), Get-ApprovedExpr = derselbe als n8n-Ausdruck.
    function Get-ApprovedJs([string]$CardName) { "((`$('Read decision ($CardName)').first().json.r || {}).outcome === 'approved')" }
    function Get-ApprovedExpr([string]$CardName) { "={{ $(Get-ApprovedJs $CardName) }}" }
    # Ausgang der Karte fuer den Text ans Modell (Build-ToolCancelled): approved | adjust | declined | expired. $Prefix 'owner_' = die
    # Owner-Stufe im Vier-Augen-Weg: dort hat nicht der Fragende entschieden.
    function Get-OutcomeExprFor([string]$ReadRef, [string]$Prefix = '') {
        $v = "String(($ReadRef.first().json.r || {}).outcome || 'expired')"
        if (-not $Prefix) { return "={{ $v }}" }
        "={{ $v === 'approved' ? 'approved' : '$Prefix' + $v }}"
    }
    function Get-OutcomeExpr([string]$CardName, [string]$Prefix = '') { Get-OutcomeExprFor "`$('Read decision ($CardName)')" $Prefix }
    # --- Karte-offen-Sperre (agent.hitl_pending): je Karte 'Open pending' davor + 'Close pending' danach.
    # Zeile fuer den Ursprungs-Chat der Anfrage (Start.chat_id = message.chat.id des Orchestrators), nicht fuer den
    # Karten-Empfaenger: gesperrt wird die geparkte Unterhaltung. TTL = WAIT_MIN + 6 (Puffer fuer den bekannten
    # Telegram-Send-Haenger). Close loescht nicht, sondern gibt frei (released + Gnadenfrist $GRACE_MIN): die
    # Kette dahinter antwortet erst noch und schreibt ihr Gedaechtnis; der Orchestrator loescht die Zeile nach
    # seiner Antwort. $OwnExpr = JS-Ausdruck: liegt die Karte im Ursprungs-Chat (true) oder wartet sie auf die
    # Freigabe eines anderen (false -> anderer Hinweistext). Beide onError=continue -> fail-open (Komfort-Sperre).
    $GRACE_MIN = 2
    function New-PendingGuard([string]$SendName, [int[]]$SendPos, [string]$OwnExpr) {
        $open = Build-Pg "Open pending ($SendName)" @(($SendPos[0] - 110), ($SendPos[1] - 150)) `
            "=SELECT agent.fn_create_hitl_pending(`$1::jsonb) AS r;" `
            ([ordered]@{ chat_id = 'String($(''Start'').first().json.chat_id || '''')'; execution_id = '$execution.id'; ttl_minutes = "$($WAIT_MIN + 6)"; own_card = $OwnExpr })
        $open['onError'] = 'continueRegularOutput'
        $close = Build-Pg "Close pending ($SendName)" @(($SendPos[0] + 110), ($SendPos[1] - 150)) `
            "=SELECT agent.fn_set_hitl_pending_released(`$1::jsonb) AS r;" `
            ([ordered]@{ execution_id = '$execution.id'; grace_minutes = "$GRACE_MIN" })
        $close['onError'] = 'continueRegularOutput'
        @{ Open = $open; Close = $close; OpenName = $open.name; CloseName = $close.name }
    }

    # --- Ergebnis der Karte (je Ausgang mit Karte vor dem Return ein 'Mark result (<Return>)'), fuer alle Zeilen dieser Execution
    # (Vier-Augen: Mitglieds- und Owner-Zeile). Bestaetigt: agent.fn_set_hitl_pending_approved (Leser:
    # Orchestrator, agent.fn_claim_persona_sticker). Nicht bestaetigt (Abbrechen oder Ablauf): agent.fn_set_hitl_pending_declined
    # (Wiederhol-Sperre, Leser: 'Repeat check'). Summary ueber .first(), nie .item: auf dem Pfad langer Karten reisst die
    # Item-Paarung. Vor dem Return, damit dessen Ausgabe der Rueckgabewert des Gates bleibt. onError continue (nie ein Gate-Abbruch).
    function New-ResultMark([string]$ReturnName, [int[]]$Pos, [string]$ApprovedJs) {
        $n = Build-Pg "Mark result ($ReturnName)" $Pos `
            "=SELECT CASE WHEN (`$1::jsonb)->>'approved' = 'true' THEN agent.fn_set_hitl_pending_approved(`$1::jsonb) ELSE agent.fn_set_hitl_pending_declined(`$1::jsonb) END AS r;" `
            ([ordered]@{ execution_id = '$execution.id'; approved = $ApprovedJs; summary = '$(''Start'').first().json.summary' })
        $n['onError'] = 'continueRegularOutput'
        $n
    }

    # Notiz bei offener Karte: agent.fn_take_hitl_note liest (und leert) den Text, den der Nutzer schrieb, waehrend seine Karte offen war
    # (der Orchestrator legt ihn per agent.fn_stash_hitl_note ab); nur wenn nicht bestaetigt. Eigener Knoten direkt vor dem Return, nie in
    # derselben Abfrage wie Mark result (ein Fehler hier darf Sticker-Merker und Wiederhol-Sperre nicht mitreissen). Der Return liest
    # note aus $json, Build-ToolCancelled reicht ihn dem Agenten. onError continue: ohne Notiz bleibt alles wie vorher.
    function New-NoteTake([string]$ReturnName, [int[]]$Pos, [string]$ApprovedJs) {
        $n = Build-Pg "Take note ($ReturnName)" $Pos `
            "=SELECT CASE WHEN (`$1::jsonb)->>'approved' = 'true' THEN NULL ELSE agent.fn_take_hitl_note(`$1::jsonb)->>'note' END AS note;" `
            ([ordered]@{ execution_id = '$execution.id'; approved = $ApprovedJs })
        $n['onError'] = 'continueRegularOutput'
        $n
    }
    # --- Zweig-Weiche: numerisch? -> Resolve; sonst (Test-Sentinel) -> Owner-Pfad -----------------------
    $numeric = Build-If 'Sender numeric?' @(240, 0) "={{ `$('Start').item.json.chat_id }}" '^[0-9]+$' 'regex' 'string'

    # Resolve unter core_ro; kein onError -> DB-Fehler stoppt hart (fail-closed) + errorWorkflow-Alert.
    $resolve = Build-Pg 'Resolve sender' @(460, 120) `
        "=SELECT agent.fn_resolve_sender(((`$1::jsonb)->>'uid')::bigint) AS sender;" `
        ([ordered]@{ uid = '$(''Start'').item.json.chat_id' })
    $resolve.credentials.postgres = $CRED_PG_RO

    $isMember = Build-If 'Is member?' @(680, 120) `
        "={{ `$('Resolve sender').item.json.sender.found === true && `$('Resolve sender').item.json.sender.role !== 'owner' }}" `
        'true' 'equals' 'boolean'

    # --- Owner-Pfad (Zweig A + B-owner + found:false): ein Tap an den Owner ---------
    $cardOwner = New-HitlCardWait -Name 'Owner approval' -Pos @(680, -160) -Stage owner -RecipientJs $ownerJs -CardJs "$T.owner" -WaitMinutes $WAIT_MIN
    $retOwner  = Build-Set 'Return owner' @(900, -160) @(
        ,@('approved', (Get-ApprovedExpr 'Owner approval'), 'boolean')
        ,@('outcome', (Get-OutcomeExpr 'Owner approval'), 'string')
        ,@('note', '={{ String($json.note || '''') }}', 'string')
        ,@('card_kind', "={{ String((`$('Start').first().json.summary || {}).card_kind || '') }}", 'string')
    )

    # --- Member-Pfad (Zweig C, nur aus positiver Verifikation), nach approval_tier ------------------
    $tierSwitch = Build-Switch 'Tier switch' @(900, 120) @(
        @{ Left = "={{ `$('Start').item.json.approval_tier }}"; Type = 'string'; Op = 'equals'; Right = 'owner_only';     OutputKey = 'owner_only' }
        @{ Left = "={{ `$('Start').item.json.approval_tier }}"; Type = 'string'; Op = 'equals'; Right = 'owner_approval'; OutputKey = 'owner_approval' }
        @{ Left = "={{ `$('Start').item.json.approval_tier }}"; Type = 'string'; Op = 'equals'; Right = 'owner_info';     OutputKey = 'owner_info' }
        @{ Left = "={{ `$('Start').item.json.approval_tier }}"; Type = 'string'; Op = 'equals'; Right = 'self';           OutputKey = 'self' }
    )
    # owner_only: harter Block, kein Send (Plan-/Haushalts-/Einladungs-Tools haben zusaetzlich den DB-Backstop)
    $retBlocked = Build-Set 'Return blocked' @(1140, 0) @(
        ,@('approved', 'false', 'boolean')
        ,@('reason', 'owner_only', 'string')
    )
    # owner_approval (Vier-Augen): Stufe 1 Member bestaetigt -> Stufe 2 Owner gibt frei
    $cardMem    = New-HitlCardWait -Name 'Member approval' -Pos @(1140, 160) -Stage member -RecipientJs $memberJs -CardJs "$T.member_co" -WaitMinutes $WAIT_MIN
    $memberOk   = Build-If 'Member approved?' @(1360, 160) (Get-ApprovedExpr 'Member approval') 'true' 'equals' 'boolean'
    $cardCo     = New-HitlCardWait -Name 'Owner co-approval' -Pos @(1580, 120) -Stage co -RecipientJs $ownerJs -CardJs "$T.co" -WaitMinutes $WAIT_MIN
    $retCo      = Build-Set 'Return co-approval' @(1800, 120) @(
        ,@('approved', (Get-ApprovedExpr 'Owner co-approval'), 'boolean')
        ,@('outcome', (Get-OutcomeExpr 'Owner co-approval' 'owner_'), 'string')
        ,@('note', '={{ String($json.note || '''') }}', 'string')
        ,@('card_kind', "={{ String((`$('Start').first().json.summary || {}).card_kind || '') }}", 'string')
    )
    # owner_info: Stufe 1 Member bestaetigt -> Einweg-Info an den Owner, approved:true
    $cardInfo       = New-HitlCardWait -Name 'Member info' -Pos @(1140, 380) -Stage member_info -RecipientJs $memberJs -CardJs "$T.member" -WaitMinutes $WAIT_MIN
    $memberOkInfo   = Build-If 'Member approved (info)?' @(1360, 380) (Get-ApprovedExpr 'Member info') 'true' 'equals' 'boolean'
    $ownerInfo      = New-HitlCardWait -Name 'Owner info' -Pos @(1580, 380) -Stage info -RecipientJs $ownerJs -CardJs "$T.info" -WaitMinutes $WAIT_MIN -NoWait
    $retInfo        = Build-Set 'Return info' @(1800, 380) @(
        ,@('approved', 'true', 'boolean')
        ,@('outcome', 'approved', 'string')
    )
    # Member bestaetigt Stufe 1 nicht (beide Member-Pfade: Anpassen, Abbrechen oder Ablauf) -> cancelled, kein Owner-Bother. Zwei Karten fuehren
    # hierher, isExecuted waehlt den gelaufenen (ein Name eines nicht gelaufenen Knotens wirft sonst).
    $stage1Send = "(`$('Read decision (Member approval)').isExecuted ? `$('Read decision (Member approval)') : `$('Read decision (Member info)'))"
    $retDeclined = Build-Set 'Return declined' @(1580, 280) @(
        ,@('approved', 'false', 'boolean')
        ,@('outcome', (Get-OutcomeExprFor $stage1Send), 'string')
        ,@('note', '={{ String($json.note || '''') }}', 'string')
        ,@('card_kind', "={{ String((`$('Start').first().json.summary || {}).card_kind || '') }}", 'string')
    )
    # self: die Person bestaetigt ihre eigenen Daten, kein Owner-Send (eine Info truege private per_user-Daten zum
    # Owner). Nur fuer Workflows, die ausschliesslich agent.fn_set_own_context_facts rufen (approval_lint (e)).
    $cardSelf       = New-HitlCardWait -Name 'Member self' -Pos @(1140, 600) -Stage self -RecipientJs $memberJs -CardJs "$T.member" -WaitMinutes $WAIT_MIN
    $retSelf        = Build-Set 'Return self' @(1360, 600) @(
        ,@('approved', (Get-ApprovedExpr 'Member self'), 'boolean')
        ,@('outcome', (Get-OutcomeExpr 'Member self'), 'string')
        ,@('note', '={{ String($json.note || '''') }}', 'string')
        ,@('card_kind', "={{ String((`$('Start').first().json.summary || {}).card_kind || '') }}", 'string')
    )

    # Karte-offen-Sperre je Send (Positionen relativ zum Send; Verdrahtung unten: Vorgaenger -> Open -> Send -> Close).
    # own_card: Member-Sends gehen an den Ursprungs-Chat (true); 'Owner co-approval' liegt beim Owner, das Mitglied
    # wartet (false); 'Owner approval' ist eigen, wenn der Absender der Owner ist (unbekannter Absender / Sentinel ->
    # false bzw. ohnehin keine Zeile; Resolve sender lief im Sentinel-Zweig nicht -> try/catch).
    $ownIfOwner = '(() => { try { return $(''Resolve sender'').first().json.sender.role === ''owner''; } catch (e) { return false; } })()'
    $pgOwner = New-PendingGuard 'Owner approval'    @(680, -160) $ownIfOwner
    $pgMem   = New-PendingGuard 'Member approval'   @(1140, 160) 'true'
    $pgCo    = New-PendingGuard 'Owner co-approval' @(1580, 120) 'false'
    $pgInfo  = New-PendingGuard 'Member info'       @(1140, 380) 'true'
    $pgSelf  = New-PendingGuard 'Member self'       @(1140, 600) 'true'
    $guards  = @($pgOwner, $pgMem, $pgCo, $pgInfo, $pgSelf)
    # Ausgaenge mit Karte: approved-Ausdruck = derselbe wie im Return (Get-ApprovedJs). Return declined = Mitglied lehnt in Stufe 1 ab.
    $markOwner = New-ResultMark 'Return owner'       @(900, -300) (Get-ApprovedJs 'Owner approval')
    $markCo    = New-ResultMark 'Return co-approval' @(1800, -20) (Get-ApprovedJs 'Owner co-approval')
    $markInfo  = New-ResultMark 'Return info'        @(1800, 500) 'true'
    $markSelf  = New-ResultMark 'Return self'        @(1360, 740) (Get-ApprovedJs 'Member self')
    $markDeclined = New-ResultMark 'Return declined' @(1470, 280) 'false'
    $takeOwner    = New-NoteTake 'Return owner'       @(900, -230) (Get-ApprovedJs 'Owner approval')
    $takeCo       = New-NoteTake 'Return co-approval' @(1800, 50) (Get-ApprovedJs 'Owner co-approval')
    $takeSelf     = New-NoteTake 'Return self'        @(1360, 810) (Get-ApprovedJs 'Member self')
    $takeDeclined = New-NoteTake 'Return declined'    @(1470, 350) 'false'

    $stOverview = Build-Sticky 'Doc HITL Dual-Control' @(60, -380) -Header 'Ablauf' `
        'Maker-Checker HITL-Gate (WS-5b)' `
        'Cross-agent. Jeder Write ruft dieses Gate VOR dem Write (Inputs: summary, chat_id, approval_tier). DREI Zweige: (A) chat_id nicht-numerisch [Test-Sentinel] -> OWNER-Pfad. (B) numerisch -> Resolve sender (core_ro, fn_resolve_sender); DB-Fehler = harter Stop (KEIN onError -> errorWorkflow alarmiert den Owner, kein Write = fail-closed). found:true UND role!=owner = VERIFIZIERTES MITGLIED -> Member-Pfad; sonst (owner / found:false) -> OWNER-Pfad (ein Tap, heutiges Verhalten). MEMBER-PFAD nach approval_tier: owner_only -> sofort {approved:false} (KEIN Send; tool_publish_plan/tool_set_context_facts/tool_invite_household_member haben zusätzlich den DB-Backstop in der fn); owner_approval -> Member bestätigt, DANN Owner gibt frei (Vier-Augen); owner_info -> Member bestätigt + Owner-Info-Send; self -> Member bestätigt seine EIGENEN Daten, KEIN Owner-Send (nur agent.tool_set_own_context_facts: die fn setzt per_user fest, approval_lint (e) prüft es). SICHERHEITS-INVARIANTE: ein Send an einen NICHT-Owner passiert NUR im positiv verifizierten Member-Pfad; jeder andere Ausgang sendet fix an $OWNER_CHAT_ID ODER blockiert. Single-User heute: nur Owner gepairt -> fn_resolve_sender liefert role=owner -> immer OWNER-Pfad (No-Op). approval_tier-Quelle: approval_matrix-Block im Manifest des aufrufenden Pakets (fail-closed-Lint). KNÖPFE: callback_data hitl:<token>:<wahl>; der Tipp läuft über den Orchestrator und agent.fn_tap_hitl_card (nur der Empfänger der Karte, nur im Privatchat, nur der erste Tipp). Im Vier-Augen-Pfad hat jede Stufe ihre eigene Karten-Zeile mit eigenem Token, ein wiederholter Member-Tipp beantwortet die Owner-Stufe nicht. Welche Knöpfe es gibt, entscheidet die Art der Karte (card_kind im Summary). TEXTE: alle Nachrichten, Knöpfe und das Popup kommen aus Compose messages in der Sprache des jeweiligen Empfängers (Sticky Texte je Sprache); sie bestimmen nie den Empfänger. KARTE-OFFEN-SPERRE: jede Karte ist von Open/Close pending umrahmt (Sticky Karte-offen-Sperre). SENDEN UND WARTEN: Sticky Karte senden und warten. WIEDERHOL-SPERRE: ganz vorn Repeat check -> Repeat blocked?: dieselbe Karte wurde in diesem Chat gerade nicht bestaetigt -> Return repeat {approved:false, repeat_blocked:true}, KEIN Send (Sticky Karte-offen-Sperre). AUSGANG: jeder Return mit Karte trägt outcome = approved | adjust (Tipp auf Anpassen) | declined (Abbrechen oder Behalten) | expired (keine Wahl bis zur Wartegrenze), gelesen aus der beim Schließen gelieferten Wahl; die Owner-Stufe im Vier-Augen-Pfad owner_declined | owner_expired, weil dort nicht der Fragende entschieden hat. Return blocked und Return repeat tragen stattdessen reason bzw. repeat_blocked. Geschrieben wird weiter nur bei approved=true; Build-ToolCancelled macht aus dem Ausgang den Text ans Modell. KARTE NICHT ZUSTELLBAR: Geht weder Bild noch Text raus, endet der Lauf rot (Owner-Alarm, Freigabe der Sperre und Schließen der Karte über core.sub_error_notify); der Aufruf im Tool hat onError continue und liest den Fehler als Abbruch: kein Write, Text ans Modell über Build-ToolCancelled. Bei owner_info gilt das auch für die Info an den Owner: ohne sie kein Write.' 420 1120

    $stStage2 = Build-Sticky 'Doc Zwei-Send-Risiko' @(1540, -60) -Header 'Ablauf' `
        'Zwei Karten nacheinander (owner_approval)' `
        'Der Vier-Augen-Pfad wartet zweimal nacheinander (Member -> Owner) in EINER Execution. n8n prüft sein Weck-Token je Execution, nicht je Stufe: darum trägt jeder Wait-Knoten einen eigenen webhookSuffix (= stage der Karte), eine verspätete Weck-Anfrage aus Stufe 1 weckt Stufe 2 nicht. Wartegrenze 10 Minuten an JEDER Karte, danach ohne vermerkte Wahl outcome=expired bzw. owner_expired (fail-closed, kein Write). Kein Datenverlust (Write erst nach beiden Freigaben). Ein Tipp NACH der Wartegrenze findet keine offene Karte mehr und bekommt nur einen Hinweis. Freitext statt Knopf: vertagt.' 360 460

    $stPending = Build-Sticky 'Doc Karte-offen-Sperre' @(-420, -380) -Header 'Ablauf' `
        'Karte-offen-Sperre (agent.hitl_pending, Fix C)' `
        'Problem: solange eine Karte offen ist, parkt n8n die ganze Kette Orchestrator -> Agent -> Tool -> dieses Gate; das Chat-Gedächtnis entsteht erst am Lauf-Ende. Eine Text-/Sprachnachricht startete einen zweiten Lauf ohne die Kartenrunde ("vergessene" Werte). Lösung: vor JEDER Karte legt "Open pending (<Karte>)" eine Zeile für den URSPRUNGS-Chat der Anfrage an (agent.fn_create_hitl_pending; Start.chat_id, nicht der Karten-Empfänger: im Vier-Augen-Pfad ist der Mitglieds-Chat gesperrt, nicht der Owner; own_card=false bei der Owner-Stufe -> das Mitglied bekommt "wartet auf Freigabe" statt "tippe dort"). "Close pending (<Karte>)" löscht NICHT, sondern gibt nach Tipp/Timeout frei (fn_set_hitl_pending_released: Gnadenfrist 2 Min) - die Kette dahinter antwortet erst noch und schreibt ihr Gedächtnis; der Orchestrator löscht die Zeile nach seiner Antwort (Finish card lock). Der Orchestrator-Pre-Router (Card open check, fn_get_hitl_pending_state) antwortet bei offener Zeile mit festem Hinweis statt einen Agenten zu starten. Ablauf (expires_at = jetzt + WAIT_MIN + 6) ist die Wahrheit: gestoppte/gescheiterte Läufe räumt die TTL bzw. core.sub_error_notify (Freigabe mit Gnadenfrist 0 per execution.id). Beide Knoten onError=continue = fail-open (Effizienz-Sperre, schützt keinen Write). Test-Sentinel (nicht-numerische chat_id) -> keine Zeile. Bekannt: die Sperre greift schon, bevor die Karte sichtbar ist (Telegram-Send-Hänger), und Text in der Sekunde vor dem Insert läuft normal durch. Bewusst OHNE Sperre: sendAndWait-Karten der Finanz-Crons (remind_interest) - hinter ihnen ist keine Unterhaltung geparkt. ENDGÜLTIG BESTÄTIGT (Bot mit Gesicht): vor jedem Return mit Karte (owner/co-approval/info/self) setzt Mark result (<Return>) per agent.fn_set_hitl_pending_approved approved=true für alle Zeilen dieser Execution — nur wenn das Ergebnis approved ist; ein Mitglieds-Tipp mit späterer Owner-Ablehnung, Ablehnung oder Timeout lassen approved leer. Der Orchestrator wählt damit den Daumen-hoch-Sticker (agent.fn_claim_persona_sticker), onError continue. Nach der Karte liest jeder Nachfolger das Ergebnis per Name (Read decision (<Karte>)), weil $json dann die Close-Ausgabe ist. WIEDERHOL-SPERRE (Befund: nach Abbrechen rief das Modell dasselbe Tool sofort noch einmal auf): ist das Ergebnis NICHT bestätigt (Anpassen, Abbrechen oder Ablauf, auch Stufe 1 des Mitglieds über Mark result (Return declined)), setzt derselbe Mark-Knoten per agent.fn_set_hitl_pending_declined decline_key für alle Zeilen dieser Execution (Schlüssel: repeat_key des Summary, sonst Hash des ganzen Summary, agent.fn_hitl_repeat_key). Repeat check (agent.fn_get_hitl_repeat_blocked) liest ihn ganz vorn: gleicher Schlüssel, gleicher Ursprungs-Chat, Zeile lebt -> Return repeat ohne Karte; Build-ToolCancelled sagt dem Modell dann, dass es jetzt antworten soll. Lebensdauer = die der Zeile: Finish card lock löscht sie nach der Antwort (neue Nachricht = neue Karte), sonst verfällt sie 2 Min nach Tipp/Ablauf. Eine andere Karte im selben Lauf bleibt möglich. onError continue: scheitert die Abfrage, geht die Karte normal raus. Test-Sentinel sperrt nie (keine Zeile). NOTIZ BEI OFFENER KARTE: schreibt der Nutzer Text, während seine Karte offen ist, legt der Orchestrator ihn an die Zeile (agent.fn_stash_hitl_note); nicht bestätigt liest Take note (<Return>) ihn per agent.fn_take_hitl_note (eigener Knoten nach Mark result, ein Fehler dort stört Sticker und Sperre nicht), die Returns geben ihn als note zurück und Build-ToolCancelled reicht ihn dem Agenten weiter (niemand schreibt seinen Wunsch zweimal).' 420 700

    $stTexts = Build-Sticky 'Doc Texte je Sprache' @(180, -1180) -Header 'Ablauf' `
        'Texte in der Sprache des Empfängers (Textkatalog)' `
        'Render texts (core_ro, core.fn_hitl_texts) liefert je MÖGLICHEM Empfänger Sprache, Intl-Locale und alle Texte: Owner-Sprache über fn_owner_person_id, Mitglied nur bei numerischer chat_id, die zu einem Nicht-Owner auflöst (dieselbe Quelle wie Is member?). Compose messages (Get-HitlComposeJs) baut daraus vier fertige Karten (owner, co = Zweitfreigabe, info, member): Text-Fassung in Teilen, Knöpfe nach der Art der Karte (card_kind; ohne gültige Art bricht der Knoten ab), die eine Zeile unter dem Bild, Bilddaten (object_picture.js) und die Zeilen nach dem Tipp. Ein String-Summary (Test-Harness) geht als Text durch. Mitglied bekommt seine Sprache, der Owner (Stufe 2 / Info) seine. Beide Knoten OHNE onError (Fehler = harter Stop, kein Write). SICHERHEIT: die Texte entscheiden NIE über Empfänger oder Tipp-Berechtigung, der Empfänger der Karte hängt nur an Resolve sender bzw. $OWNER_CHAT_ID (New-HitlCardWait bricht den Bau sonst ab). Nach dem Tipp nimmt Mark tapped (<Karte>) an Bild und Text-Fassung die Knöpfe weg und zeigt den Ausgang (core.sub_mark_tapped); eine abgelaufene Karte bleibt stehen. EIGENER KNOPF-TEXT: trägt das Summary approve_key (New-HitlSummary -ApproveKeyExpr, aus card_approve_key des Probelaufs, z. B. der Knopf Risiko eingehen eines Pakets), zeigt der erste Knopf diesen Text statt des Verbs der Art.' 420 460

    $stParts = Build-Sticky 'Doc Karte senden und warten' @(-420, 180) -Header 'Ablauf' `
        'Karte senden und warten (New-HitlCardWait)' `
        'Je Karte: Open card legt eine Zeile in agent.hitl_cards an (Token, Empfänger, erlaubte Knöpfe, Texte, Bilddaten, Weck-Adresse, Ablauf) -> Send card ruft core.sub_hitl_send (Bild, sonst Text-Fassung; lange Texte in Teilen, Knöpfe nur am letzten) -> Choice fragt, ob schon getippt wurde -> Wait wartet auf das Wecken durch core.sub_hitl_tap, höchstens bis zur Wartegrenze -> Read decision schließt die Zeile (agent.fn_close_hitl_card) und liefert die Wahl genau einmal. ENTSCHIEDEN WIRD NUR NACH DIESER WAHL: Die Weck-Anfrage trägt keine Entscheidung, eine gefälschte weckt höchstens auf und endet als expired. Open card und Send card haben kein onError: Ein Fehler stoppt das Gate (kein Write); eine Rückgabe ohne bekannte Form schließt die Karte und bricht ab (Close unsent card, Card not sent). Card messages und Mark tapped nehmen nach dem Tipp die Knöpfe weg.' 400 460

    $stSame = Build-Sticky 'Doc Gleiche Karte nach Anpassen' @(-420, -1180) -Header 'Ablauf' `
        'Gleiche Karte nach „Anpassen“ (agent.fn_claim_hitl_unchanged)' `
        'Befund: das Modell übergab die genannte Änderung nicht, dieselbe Karte kam kommentarlos wieder. Die Wiederhol-Sperre hilft hier nicht, sie fällt mit der Antwort weg und die Änderung kommt erst mit der nächsten Nachricht. Unchanged check vergleicht darum mit der letzten gleichen Karte in agent.hitl_cards. Nach Anpassen kommt sie nur mit Hinweis (core.hitl.note_unchanged, Compose messages, nur für den Fragenden). Trägt das Summary adjust_key (Monats-Check), geht es vorher einmal ohne Karte zurück ans Modell (Return unchanged). onError continue: scheitert die Abfrage, kommt die Karte wie immer.' 520 380

    $cards = @($cardOwner, $cardMem, $cardCo, $cardInfo, $cardSelf)
    $nodes = @($trig, $repeatCheck, $ifRepeat, $retRepeat, $sameCheck, $ifSame, $retSame, $render, $compose, $stTexts, $numeric, $resolve, $isMember,
               $retOwner, $tierSwitch, $retBlocked, $memberOk, $retCo, $memberOkInfo, $retInfo, $retDeclined, $retSelf,
               $markOwner, $markCo, $markInfo, $markSelf, $markDeclined, $takeOwner, $takeCo, $takeSelf, $takeDeclined,
               $stOverview, $stStage2, $stPending, $stParts, $stSame) + @($guards | ForEach-Object { $_.Open; $_.Close }) + @(($cards + @($ownerInfo)) | ForEach-Object { $_.Nodes })
    $conns = [ordered]@{
        'Start'            = @{ main = @( ,@( E 'Repeat check' ) ) }
        'Repeat check'     = @{ main = @( ,@( E 'Repeat blocked?' ) ) }
        'Repeat blocked?'  = @{ main = @(
            @( E 'Return repeat' ),           # [0] gleiche Karte schon nicht bestaetigt -> keine Karte
            @( E 'Unchanged check' )          # [1] normaler Weg (auch wenn die Abfrage scheiterte)
        ) }
        'Unchanged check'  = @{ main = @( ,@( E 'Unchanged?' ) ) }
        'Unchanged?'       = @{ main = @(
            @( E 'Return unchanged' ),        # [0] gleiche Lage wie vor dem Anpassen -> zweiter Versuch des Modells
            @( E 'Render texts' )             # [1] normaler Weg (auch wenn die Abfrage scheiterte)
        ) }
        'Render texts'     = @{ main = @( ,@( E 'Compose messages' ) ) }
        'Compose messages' = @{ main = @( ,@( E 'Sender numeric?' ) ) }
        'Sender numeric?'  = @{ main = @(
            @( E 'Resolve sender' ),          # [0] numerisch -> Resolve
            @( E $pgOwner.OpenName )          # [1] nicht-numerisch (Test) -> Owner-Pfad (Open legt fuer den Sentinel keine Zeile an)
        ) }
        'Resolve sender'   = @{ main = @( ,@( E 'Is member?' ) ) }
        'Is member?'       = @{ main = @(
            @( E 'Tier switch' ),             # [0] verifiziertes Mitglied -> Member-Pfad
            @( E $pgOwner.OpenName )          # [1] owner / found:false -> Owner-Pfad
        ) }
        ($pgOwner.CloseName) = @{ main = @( ,@( E $markOwner.name ) ) }
        ($markOwner.name)    = @{ main = @( ,@( E $takeOwner.name ) ) }
        ($takeOwner.name)    = @{ main = @( ,@( E 'Return owner' ) ) }
        'Tier switch'      = @{ main = @(
            @( E 'Return blocked' ),          # [0] owner_only
            @( E $pgMem.OpenName ),           # [1] owner_approval
            @( E $pgInfo.OpenName ),          # [2] owner_info
            @( E $pgSelf.OpenName ),          # [3] self (eigene per_user-Daten, kein Owner-Send)
            @( E 'Return blocked' )           # [4] extra (unbekannter Tier) -> fail-closed Block
        ) }
        ($pgSelf.CloseName)   = @{ main = @( ,@( E $markSelf.name ) ) }
        ($markSelf.name)      = @{ main = @( ,@( E $takeSelf.name ) ) }
        ($takeSelf.name)      = @{ main = @( ,@( E 'Return self' ) ) }
        ($pgMem.CloseName)   = @{ main = @( ,@( E 'Member approved?' ) ) }
        'Member approved?' = @{ main = @(
            @( E $pgCo.OpenName ),            # [0] Member ok -> Owner-Stufe 2
            @( E $markDeclined.name )         # [1] Member lehnt ab
        ) }
        ($markDeclined.name)  = @{ main = @( ,@( E $takeDeclined.name ) ) }
        ($takeDeclined.name)  = @{ main = @( ,@( E 'Return declined' ) ) }
        ($pgCo.CloseName)     = @{ main = @( ,@( E $markCo.name ) ) }
        ($markCo.name)        = @{ main = @( ,@( E $takeCo.name ) ) }
        ($takeCo.name)        = @{ main = @( ,@( E 'Return co-approval' ) ) }
        ($pgInfo.CloseName)   = @{ main = @( ,@( E 'Member approved (info)?' ) ) }
        'Member approved (info)?' = @{ main = @(
            @( E $ownerInfo.Entry ),                   # [0] Member ok -> Info an den Owner, erst danach approved:true
            @( E $markDeclined.name )                   # [1] Member lehnt ab
        ) }
        ($markInfo.name)      = @{ main = @( ,@( E 'Return info' ) ) }
    }
    # Je Karte: Open pending -> Karte -> Close pending. Read decision hat schon den Knopf-Ausgang (Card messages) als ersten Nachfolger.
    for ($i = 0; $i -lt $cards.Count; $i++) {
        foreach ($k in $cards[$i].Conns.Keys) { $conns[$k] = $cards[$i].Conns[$k] }
        $conns[$guards[$i].OpenName] = @{ main = @( ,@( E $cards[$i].Entry ) ) }
        $conns[$cards[$i].Exit].main[0] = @(@($conns[$cards[$i].Exit].main[0]) + (E $guards[$i].CloseName))
    }
    foreach ($k in $ownerInfo.Conns.Keys) { $conns[$k] = $ownerInfo.Conns[$k] }
    $conns[$ownerInfo.Exit].main[0] = @( E $markInfo.name )
    return Build-Workflow 'agent.tool_human_approval' $nodes $conns @{ Internal = $true }   # intern (Infra/Agent): keine Nutzer-Capability -> kein Katalog-Eintrag
}

