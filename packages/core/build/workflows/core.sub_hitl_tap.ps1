#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_hitl_tap (Folge eines Tipps auf eine Karte des HITL-Gates) ---------------------------------------------
# Gerufen vom Orchestrator (Hitl route?) nach der Quittung, wartet dort nicht. agent.fn_tap_hitl_card hat Person, Ablauf und ersten
# Tipp schon geprueft und die Wahl vermerkt. action decide: wartendes Gate wecken (resume_url, stage); action text: Text-Fassung der
# Karte mit denselben Entscheidungs-Knoepfen schicken (token -> core.sub_hitl_send, mode text), entscheidet nichts.
# Die Weck-Anfrage traegt keine Wahl: das Gate liest sie aus der Datenbank. Geht sie verloren, liest es sie an der Wartegrenze.
function Build-CoreSubHitlTap {
    $trig = Build-Trigger @('action', 'resume_url', 'stage', 'token') @(-880, 0)
    $S = "`$('Start').first().json"
    $isText = Build-If 'Text version?' @(-660, 0) "={{ String($S.action || '') === 'text' }}" 'true' 'equals' 'boolean'

    # --- Wecken. 409 = das Gate laeuft noch und wartet gleich (Senden und Warten sind zwei Knoten) -> kurz spaeter erneut. Jeder andere
    # Ausgang endet hier: nach Zeitlimit oder Verbindungsfehler kann die erste Anfrage schon gewirkt haben.
    $wake = [ordered]@{
        parameters = [ordered]@{
            method = 'POST'; url = "={{ $(Get-HitlWakeUrlJs "$S.resume_url" "$S.stage") }}"
            options = [ordered]@{ timeout = 5000; response = [ordered]@{ response = [ordered]@{ fullResponse = $true; neverError = $true; responseFormat = 'text' } } }
        }
        type = 'n8n-nodes-base.httpRequest'; typeVersion = 4.2; position = @(-440, 160)
        id = (New-Id); name = 'Wake gate'; onError = 'continueRegularOutput'
    }
    $again = Build-If 'Not waiting yet?' @(-220, 160) '={{ Number($json.statusCode) === 409 && $runIndex < 8 }}' 'true' 'equals' 'boolean'
    $pause = Build-WaitSeconds 'Pause before retry' @(0, 80) 1

    # --- Text-Fassung: dieselbe Sende-Stelle wie das Gate; Empfaenger, Texte und Knoepfe liest sie aus der Karten-Zeile.
    $text = Build-CallWorkflow 'Send text version' @(-440, -160) (Get-RequiredWorkflowId 'core.sub_hitl_send' -Caller 'core.sub_hitl_tap') 'core.sub_hitl_send' `
        ([ordered]@{ token = "={{ String($S.token || '') }}"; mode = 'text'; chat_id = '' })
    $sticky = Build-Sticky 'Überblick' @(-900, -760) -Header 'Ablauf' 'Folge eines Tipps auf eine Bestätigungs-Karte' `
        ('Der Orchestrator ruft diesen Baustein nach der Quittung (Hitl route?) und wartet nicht auf ihn. Die Wahl hat agent.fn_tap_hitl_card schon geprüft und vermerkt. ' +
         'WECKEN (action decide): Wake gate schickt die Weck-Anfrage an den Wait-Knoten des Gates. Die Adresse wird auf 127.0.0.1 umgeschrieben (der Server erreicht sich über seine öffentliche Adresse nicht überall) und bekommt den Suffix der Stufe. Antwort 409 = das Gate wartet noch nicht: nach einer Sekunde erneut, höchstens achtmal. Jeder andere Ausgang endet hier. Die Anfrage trägt keine Entscheidung, das Gate liest sie aus agent.hitl_cards; geht die Anfrage verloren, liest es sie an der Wartegrenze. ' +
         'TEXT (action text, Knopf Als Text zeigen): core.sub_hitl_send schickt die Text-Fassung aus der Karten-Zeile mit denselben Entscheidungs-Knöpfen. Entscheidet nichts.') 340 620

    $nodes = @($trig, $isText, $wake, $again, $pause, $text, $sticky)
    $conns = [ordered]@{
        'Start'                     = @{ main = @( ,@( E 'Text version?' ) ) }
        'Text version?'             = @{ main = @( @( E 'Send text version' ), @( E 'Wake gate' ) ) }
        'Wake gate'                 = @{ main = @( ,@( E 'Not waiting yet?' ) ) }
        'Not waiting yet?'          = @{ main = @( @( E 'Pause before retry' ), @() ) }
        'Pause before retry'        = @{ main = @( ,@( E 'Wake gate' ) ) }
    }
    return Build-Workflow 'core.sub_hitl_tap' $nodes $conns
}
