#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_share_plan (Plan teilen) -------
# Merkt fuer jedes erwachsene Mitglied vor, dass es einen neuen Haushalts-Plan gibt; sie erfahren es mit ihrer naechsten Morgen-Nachricht
# (core.fn_plan_share_note). Deterministisch, kein LLM, sendet nichts. Aufgerufen vom Orchestrator nach dem Owner-Tipp
# plan:share:<domain>:<version> (core.fn_handle_plan_cb hat Owner + aktuelle Version geprueft). Laeuft unter der Core-Cred.
#
# Eingang: domain, version, chat_id (Tapper = Owner, build-fix aus dem Callback, nie LLM). Ausgang: {ok, sent, failed, already, none, reason}.
function Build-CoreSubSharePlan {
    $start = [ordered]@{
        parameters  = [ordered]@{ workflowInputs = [ordered]@{ values = @(
            [ordered]@{ name = 'domain' }, [ordered]@{ name = 'version' }, [ordered]@{ name = 'chat_id' } ) } }
        type        = 'n8n-nodes-base.executeWorkflowTrigger'
        typeVersion = 1.1
        position    = @(-1100, 0)
        id          = (New-Id)
        name        = 'Start'
    }

    # kill_switch = das Notschalter-Literal, das contract_lint (7) je cron_enable-Key in einem Postgres-Knoten verlangt;
    # wirksam ist er ueber die Empfaenger-Regel (core.fn_reminder_allowed in core.fn_plan_adult_recipients).
    $note = Build-Pg 'Note for adults' @(-880, 0) `
        ("=SELECT core.fn_plan_share_note(`$1::jsonb) AS r, core.fn_config_get('core','cron_enable','plan_news') AS kill_switch;") `
        ([ordered]@{
            domain  = "String(`$('Start').item.json.domain || '')"
            version = "String(`$('Start').item.json.version || '')"
            chat_id = "String(`$('Start').item.json.chat_id || '')"
        })
    $R = "(`$json.r || {})"
    $result = Build-Set 'Result' @(-660, 0) @(
        ,@('ok', "={{ $R.ok === true }}", 'boolean')
        ,@('sent', "={{ Number($R.sent || 0) }}", 'number')
        ,@('failed', "={{ Number($R.failed || 0) }}", 'number')
        ,@('already', "={{ Number($R.already || 0) }}", 'number')
        ,@('none', "={{ $R.none === true }}", 'boolean')
        ,@('reason', "={{ String($R.reason || '') }}", 'string')
    )

    $sticky = Build-Sticky 'Überblick' @(-1140, -420) -Header 'Ablauf' `
        'core.sub_share_plan — Erwachsene über einen neuen Haushalts-Plan informieren (deterministisch, kein LLM)' `
        'Gerufen vom Orchestrator nach dem Owner-Tipp plan:share:<domain>:<version> (core.fn_handle_plan_cb: Owner + aktuelle Version). Note for adults = core.fn_plan_share_note: prüft Owner und Version erneut und legt für jeden Empfänger (core.fn_plan_adult_recipients: Rolle partner, mit Chat, plan_news nicht abgemeldet inkl. Notschalter) eine Notiz für die nächste Morgen-Nachricht an, einmal je Person und Plan. Hier wird nichts gesendet; das Ergebnis nennt dem Owner der Orchestrator.' 460 320

    $nodes = @($start, $note, $result, $sticky)
    $conns = [ordered]@{
        'Start'           = @{ main = @( ,@( E 'Note for adults' ) ) }
        'Note for adults' = @{ main = @( ,@( E 'Result' ) ) }
    }
    return Build-Workflow 'core.sub_share_plan' $nodes $conns
}
