#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).
#
# --- core.sub_hitl_tap (Folge eines Tipps auf eine Karte des HITL-Gates) ---------------------------------------------
# Gerufen vom Orchestrator (Hitl route?) nach der Quittung, wartet dort nicht. agent.fn_tap_hitl_card hat Person, Ablauf und ersten
# Tipp schon geprueft und die Wahl vermerkt. action decide: wartendes Gate wecken (resume_url, stage); action text: Text-Fassung der
# Karte mit denselben Entscheidungs-Knoepfen schicken (token, card_chat_id, card_parts, buttons als JSON-Text), entscheidet nichts.
# Die Weck-Anfrage traegt keine Wahl: das Gate liest sie aus der Datenbank. Geht sie verloren, liest es sie an der Wartegrenze.
function Build-CoreSubHitlTap {
    $trig = Build-Trigger @('action', 'resume_url', 'stage', 'token', 'card_chat_id', 'card_parts', 'buttons') @(-880, 0)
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

    # --- Text-Fassung: alle Teile in Reihenfolge, Knoepfe nur am letzten. Tastaturen sind in n8n statisch -> je Form ein Knoten; der
    # Switch gibt die Teile ohne Knoepfe am ersten Ausgang aus, sie gehen deshalb vor dem letzten raus.
    $splitJs = @'
const S = $('Start').first().json;
const list = (s) => { try { const a = JSON.parse(String(s || '[]')); return Array.isArray(a) ? a : []; } catch (e) { return []; } };
const parts = list(S.card_parts).map(String).filter((p) => p.trim());
const flat = list(S.buttons).flat().filter((b) => b && b.text && ['a', 'e', 'd'].includes(b.choice));
const btn = flat.map((b) => ({ text: String(b.text), data: 'hitl:' + String(S.token) + ':' + b.choice }));
return parts.map((text, i) => ({ json: { text, buttons: btn, shape: i < parts.length - 1 || btn.length < 2 ? 'plain' : (btn.length === 3 ? 'three' : 'two') } }));
'@
    $split = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $splitJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(-440, -240); id = (New-Id); name = 'Split card text' }
    $shape = Build-Switch 'Buttons' @(-220, -240) @(
        @{ Left = '={{ $json.shape }}'; Type = 'string'; Op = 'equals'; Right = 'plain'; OutputKey = 'plain' }
        @{ Left = '={{ $json.shape }}'; Type = 'string'; Op = 'equals'; Right = 'two'; OutputKey = 'two' }
        @{ Left = '={{ $json.shape }}'; Type = 'string'; Op = 'equals'; Right = 'three'; OutputKey = 'three' }
    )
    $chat = "={{ String($S.card_chat_id || '') }}"
    $btn = { param($i) @{ Text = "={{ `$json.buttons[$i].text }}"; Data = "={{ `$json.buttons[$i].data }}" } }
    $plain = New-TelegramSendNode 'Send text part' @(0, -400) '={{ $json.text }}' -ChatIdExpr $chat
    $two = New-TelegramInlineKeyboardSendNode 'Send text (two buttons)' @(0, -240) '={{ $json.text }}' -Buttons @((& $btn 0), (& $btn 1)) -ChatIdExpr $chat
    $three = New-TelegramInlineKeyboardSendNode 'Send text (three buttons)' @(0, -80) '={{ $json.text }}' -Rows @(@((& $btn 0), (& $btn 1)), @(, (& $btn 2))) -ChatIdExpr $chat
    $keep = Build-Pg 'Remember message' @(220, -160) '=SELECT agent.fn_set_hitl_card_message($1::jsonb) AS r;' `
        ([ordered]@{ token = "String($S.token || '')"; messages = '[{ id: Number((($json.result || {}).message_id) || 0), kind: "text", text: String((($json.result || {}).text) || "") }].filter((m) => m.id > 0)' }) -ContinueOnError

    $sticky = Build-Sticky 'Überblick' @(-900, -760) -Header 'Ablauf' 'Folge eines Tipps auf eine Bestätigungs-Karte' `
        ('Der Orchestrator ruft diesen Baustein nach der Quittung (Hitl route?) und wartet nicht auf ihn. Die Wahl hat agent.fn_tap_hitl_card schon geprüft und vermerkt. ' +
         'WECKEN (action decide): Wake gate schickt die Weck-Anfrage an den Wait-Knoten des Gates. Die Adresse wird auf 127.0.0.1 umgeschrieben (der Server erreicht sich über seine öffentliche Adresse nicht überall) und bekommt den Suffix der Stufe. Antwort 409 = das Gate wartet noch nicht: nach einer Sekunde erneut, höchstens achtmal. Jeder andere Ausgang endet hier. Die Anfrage trägt keine Entscheidung, das Gate liest sie aus agent.hitl_cards; geht die Anfrage verloren, liest es sie an der Wartegrenze. ' +
         'TEXT (action text, Knopf Als Text zeigen): alle Teile der Text-Fassung, am letzten dieselben Entscheidungs-Knöpfe. Remember message merkt die Nachricht an der Karte, damit nach dem Tipp auch dort die Knöpfe verschwinden. Entscheidet nichts.') 340 620

    $nodes = @($trig, $isText, $wake, $again, $pause, $split, $shape, $plain, $two, $three, $keep, $sticky)
    $conns = [ordered]@{
        'Start'                     = @{ main = @( ,@( E 'Text version?' ) ) }
        'Text version?'             = @{ main = @( @( E 'Split card text' ), @( E 'Wake gate' ) ) }
        'Wake gate'                 = @{ main = @( ,@( E 'Not waiting yet?' ) ) }
        'Not waiting yet?'          = @{ main = @( @( E 'Pause before retry' ), @() ) }
        'Pause before retry'        = @{ main = @( ,@( E 'Wake gate' ) ) }
        'Split card text'           = @{ main = @( ,@( E 'Buttons' ) ) }
        'Buttons'                   = @{ main = @( @( E 'Send text part' ), @( E 'Send text (two buttons)' ), @( E 'Send text (three buttons)' ), @() ) }
        'Send text (two buttons)'   = @{ main = @( ,@( E 'Remember message' ) ) }
        'Send text (three buttons)' = @{ main = @( ,@( E 'Remember message' ) ) }
    }
    return Build-Workflow 'core.sub_hitl_tap' $nodes $conns
}
