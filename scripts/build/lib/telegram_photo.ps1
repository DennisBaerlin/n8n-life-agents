#Requires -Version 5.1
# Dot-gesourct von build.ps1 (wie build_helpers.ps1; braucht New-Id und $CRED_TELEGRAM_RELAY im Script-Scope).

# Geschuetztes Foto fuer Bild-Karten ueber das Telegram-Relay des lokalen Gateways (POST 127.0.0.1:8090/__telegram/sendPhoto,
# Kopf von provisioning/llm_gateway/server.js): der Gateway setzt protect_content fest (docs/reference/ui.md *Bild-Karten*).
# Falle (die eine Adresse dafuer): der n8n-Telegram-Knoten 2.49.8 verwirft protect_content bei sendPhoto still (die Option
# ist nur bei sendRichMessage sichtbar) -> workflow_lint verbietet den nativen sendPhoto. -PhotoJs = PNG als base64, -CaptionJs = Plain-Text (hier escapt, parse_mode HTML im Gateway),
# -ButtonsJs = Knopf-Reihen [[{text, data}]] (hoechstens 4 zu 2) oder null. Kein Retry (ein zweites Foto waere doppelt). Ausgang [0] = der Gateway
# hat geantwortet (fullResponse+neverError: {statusCode, body}), [1] = keine Antwort (Gateway weg; das Zeitlimit hier, 17 s, liegt ueber dem Upload-Limit des Gateways, 15 s, damit dessen 504 vorher ankommt).
# Den Ersatz-Text nur bei sicher nicht zugestelltem Foto senden: [1] oder New-PhotoRejectedIf. Ein Zeitlimit (504) oder ein 5xx von
# Telegram kann trotzdem angekommen sein -> kein Text, sonst stuende dieselbe Nachricht doppelt im Chat.
function New-TelegramSendPhotoNode {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int[]]$Pos, [Parameter(Mandatory)][string]$ChatIdJs,
          [Parameter(Mandatory)][string]$PhotoJs, [Parameter(Mandatory)][string]$CaptionJs, [string]$ButtonsJs = 'null')
    $body = "({ chat_id: $ChatIdJs, photo: $PhotoJs, caption: String($CaptionJs || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'), buttons: ($ButtonsJs) || null })"
    [ordered]@{
        parameters = [ordered]@{
            method = 'POST'
            url = 'http://127.0.0.1:8090/__telegram/sendPhoto'   # lokaler Gateway (provisioning/llm_gateway), nur 127.0.0.1
            authentication = 'genericCredentialType'; genericAuthType = 'httpHeaderAuth'
            sendBody = $true; specifyBody = 'json'; jsonBody = "={{ JSON.stringify($body) }}"
            options = [ordered]@{ timeout = 17000; response = [ordered]@{ response = [ordered]@{ fullResponse = $true; neverError = $true; responseFormat = 'json' } } }
        }
        type = 'n8n-nodes-base.httpRequest'; typeVersion = 4.2; position = $Pos
        id = (New-Id); name = $Name; onError = 'continueErrorOutput'
        credentials = @{ httpHeaderAuth = $CRED_TELEGRAM_RELAY }
    }
}

# Bildunterschrift eines Fotos ersetzen (offene Frage mit Bild: Knopf-Ausgang core.sub_mark_tapped, veraltete Knoepfe in
# core.sub_send_chat_prompt) ueber dasselbe Relay (POST 127.0.0.1:8090/__telegram/editMessageCaption). -CaptionHtmlJs = fertiges
# Telegram-HTML (der Aufrufer escapt/rendert, hoechstens 1024 sichtbare Zeichen); ohne -ButtonsJs schickt das Relay kein
# reply_markup -> die Knoepfe verschwinden. Nicht fatal (onError continue): ein gescheiterter Edit kostet nur die Anzeige.
# Nur in den zwei genannten Workflows erlaubt (workflow_lint, Pruefung editMessageCaption).
function New-TelegramEditCaptionNode {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int[]]$Pos, [Parameter(Mandatory)][string]$ChatIdJs,
          [Parameter(Mandatory)][string]$MessageIdJs, [Parameter(Mandatory)][string]$CaptionHtmlJs)
    $body = "({ chat_id: $ChatIdJs, message_id: $MessageIdJs, caption: String($CaptionHtmlJs || '') })"
    [ordered]@{
        parameters = [ordered]@{
            method = 'POST'
            url = 'http://127.0.0.1:8090/__telegram/editMessageCaption'
            authentication = 'genericCredentialType'; genericAuthType = 'httpHeaderAuth'
            sendBody = $true; specifyBody = 'json'; jsonBody = "={{ JSON.stringify($body) }}"
            options = [ordered]@{ timeout = 5000; response = [ordered]@{ response = [ordered]@{ fullResponse = $true; neverError = $true; responseFormat = 'json' } } }
        }
        type = 'n8n-nodes-base.httpRequest'; typeVersion = 4.2; position = $Pos
        id = (New-Id); name = $Name; onError = 'continueRegularOutput'
        credentials = @{ httpHeaderAuth = $CRED_TELEGRAM_RELAY }
    }
}

# Hinter Ausgang [0] von New-TelegramSendPhotoNode: true = das Foto ist sicher nicht im Chat -> Ersatz-Text; false = gesendet oder
# unklar. Abgelehnt heisst: der Gateway selbst antwortet 4xx (Pruefung vor dem Senden), oder Telegram hat mit 4xx abgelehnt. Falle:
# der Gateway reicht Telegrams Status nicht durch, sondern antwortet dann 502 mit body.code = 'upstream_<telegram-status>'
# (answer in provisioning/llm_gateway/server.js); nur upstream_4xx ist sicher abgelehnt, upstream_5xx und 504 bleiben unklar.
function New-PhotoRejectedIf {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int[]]$Pos)
    Build-If $Name $Pos '={{ (Number($json.statusCode) >= 400 && Number($json.statusCode) < 500) || /^upstream_4\d\d$/.test(String(($json.body || {}).code || "")) }}' 'true' 'equals' 'boolean'
}
