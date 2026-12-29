#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_onboarding_progress -------
# Die EINE Stelle, die nach einem Onboarding-Schritt die naechste Karte schickt — deterministisch statt LLM-Text.
# Aufrufer: agent.guide.tool_set_onboarding_section (fire-and-forget, New-OnboardingProgressCallNode) und
# agent.sub_dispatch_agent nach einem Lauf im Dienst kern (je gemeldetem Ereignis, vor der Antwort). Beide nur, wenn der
# Schritt einen Bereich gerade geschlossen hat (area_completed_now aus core.fn_set_onboarding_section). Laeuft unter der Core-Cred.
#
# Eingang: chat_id (vom Aufrufer, nie LLM), package, area_completed_now, area_all_skipped.
# Ablauf:
#   Area done? (nein -> Ende) -> Progress event (core.fn_onboarding_progress_event: Einmal-Latches all_done /
#   household_ready + Lern-Angebots-Entscheid; Texte des Angebots in der Sprache des Tippenden)
#   -> Send progress card (core.sub_send_onboarding_menu: Uebersicht mit Kopfzeile "<Bereich> eingerichtet" /
#      "uebersprungen" / "alles eingerichtet" + der bestehende Weiter-Knopf auf den naechsten offenen Abschnitt)
#   -> Learn offer? -> Offer learning (cron_on:learn_context, nur Owner, nur beim allerersten "alles eingerichtet",
#      nur wenn das Lernen aus ist)
#   Wurde der Haushalt mit diesem Schritt fertig, hat Progress event es jedem Mitglied schon fuer seine Morgen-Nachricht vorgemerkt.
function Build-CoreSubOnboardingProgress {
    $start = [ordered]@{
        parameters  = [ordered]@{ workflowInputs = [ordered]@{ values = @(
            [ordered]@{ name = 'chat_id' }, [ordered]@{ name = 'package' },
            [ordered]@{ name = 'area_completed_now' }, [ordered]@{ name = 'area_all_skipped' } ) } }
        type        = 'n8n-nodes-base.executeWorkflowTrigger'
        typeVersion = 1.1
        position    = @(-1100, 0)
        id          = (New-Id)
        name        = 'Start'
    }

    $ifDone = Build-If 'Area done?' @(-880, 0) "={{ String(`$json.area_completed_now) === 'true' }}" 'true' 'equals' 'boolean'
    $nothing = Build-NoOp 'Nothing to do' @(-660, 200)

    # Einmal-Ereignisse (DB-Latches) + die Angebots-Texte des Tippenden in EINER Anweisung.
    $offerKeys = Get-UiKeysSql @('core.offer.learning', 'core.offer.btn_learning')
    $event = Build-Pg 'Progress event' @(-660, 0) `
        ("=SELECT core.fn_onboarding_progress_event(`$1::jsonb)::text AS ev, " +
         "core.fn_ui_texts_for(jsonb_build_object('chat_id', (`$1::jsonb)->>'chat_id', 'keys', to_jsonb($offerKeys)))->'t' AS t;") `
        ([ordered]@{
            chat_id            = "String(`$('Start').item.json.chat_id || '')"
            package            = "String(`$('Start').item.json.package || '')"
            area_completed_now = 'true'
            order              = (Get-NextStepOrder $RepoRoot).OrderJs
        })
    $event['onError'] = 'continueRegularOutput'

    # Karte: das bestehende Onboarding-Menue (Uebersicht) mit Kopfzeile je Ereignis. Fehler -> weiter (die Agent-
    # Antwort und das Menue per /onboarding bleiben der Rueckweg).
    $idMenu = Get-RequiredWorkflowId 'core.sub_send_onboarding_menu' -Caller 'Build-CoreSubOnboardingProgress'
    $card = Build-CallWorkflow 'Send progress card' @(-440, 0) $idMenu 'core.sub_send_onboarding_menu' ([ordered]@{
        chat_id   = "={{ `$('Start').item.json.chat_id }}"
        area      = ''
        done_area = "={{ `$('Start').item.json.package }}"
        done_mode = "={{ (JSON.parse(`$('Progress event').item.json.ev || '{}').send_all_done === true) ? 'all' : ((String(`$('Start').item.json.area_all_skipped) === 'true') ? 'skipped' : 'done') }}"
    })
    $card['onError'] = 'continueRegularOutput'

    $ifLearn = Build-If 'Learn offer?' @(-220, 0) `
        "={{ JSON.parse(`$('Progress event').item.json.ev || '{}').send_learn_offer === true }}" 'true' 'equals' 'boolean'
    $offer = New-TelegramInlineKeyboardSendNode 'Offer learning' -Message 'reply' @(0, -160) `
        (Get-UiTextExpr "`$('Progress event').item.json.t" 'core.offer.learning') `
        @( @{ Text = (Get-UiTextExpr "`$('Progress event').item.json.t" 'core.offer.btn_learning'); Data = 'cron_on:learn_context' } ) `
        -ChatIdExpr "={{ String(`$('Start').item.json.chat_id) }}"
    $offer['onError'] = 'continueRegularOutput'
    # Endet der Lauf an einem If ohne Folge, bekaeme ein wartender Aufrufer "no item to return".
    $noOffer = Build-NoOp 'No offer' @(0, 160)

    $sticky = Build-Sticky 'Überblick' @(-1140, -400) -Header 'Ablauf' `
        'core.sub_onboarding_progress — nächste Karte nach einem Onboarding-Schritt (deterministisch, kein LLM)' `
        'Gerufen von agent.guide.tool_set_onboarding_section (fire-and-forget) und von agent.sub_dispatch_agent, wenn ein Lauf im Dienst kern einen Bereich geschlossen hat. Area done? = core.fn_set_onboarding_section meldete area_completed_now (der Schritt hat einen Bereich geschlossen; unter Advisory-Lock genau einmal je Übergang). Progress event = core.fn_onboarding_progress_event (DEFINER): Latches all_done:<pid> (re-armt, sobald wieder etwas offen ist) und household_ready (genau einmal überhaupt) in core.notification_state, Lern-Angebot nur Owner + Lernen aus. Send progress card = das Onboarding-Menü mit Kopfzeile (done_mode done/skipped/all) und dem Weiter-Knopf auf den nächsten offenen Abschnitt. Offer learning = cron_on:learn_context (zog aus agent.guide.tool_set_onboarding_section hierher: das Angebot kommt jetzt am Ende ALLER Bereiche und nur einmal). Mitglieder erfahren mit ihrer nächsten Morgen-Nachricht, dass alles eingerichtet ist (schon in Progress event vorgemerkt, core.fn_morning_note). Jeder Send onError=continue: ein Telegram-Fehler darf den Onboarding-Schritt nie stören (der Agent und /onboarding bleiben der Rückweg).' 400 820

    $nodes = @($start, $ifDone, $nothing, $event, $card, $ifLearn, $offer, $noOffer, $sticky)
    $conns = [ordered]@{
        'Start'              = @{ main = @( ,@( E 'Area done?' ) ) }
        'Area done?'         = @{ main = @( @( E 'Progress event' ), @( E 'Nothing to do' ) ) }
        'Progress event'     = @{ main = @( ,@( E 'Send progress card' ) ) }
        'Send progress card' = @{ main = @( ,@( E 'Learn offer?' ) ) }
        'Learn offer?'       = @{ main = @( @( E 'Offer learning' ), @( E 'No offer' ) ) }
    }
    return Build-Workflow 'core.sub_onboarding_progress' $nodes $conns
}
