#Requires -Version 7.6
# Dot-gesourct von build.ps1 (wie build_helpers.ps1; braucht New-Id und $CRED_TELEGRAM_RELAY im Script-Scope).

# Geschuetztes Foto fuer Bild-Karten ueber das Telegram-Relay des lokalen Gateways (POST 127.0.0.1:8090/__telegram/sendPhoto,
# Kopf von provisioning/llm_gateway/server.js): der Gateway setzt protect_content fest (docs/reference/ui.md *Bild-Karten*).
# Falle (die eine Adresse dafuer): im nativen Telegram-Knoten ist protect_content bei sendPhoto nur ein Schalter mit Vorgabe aus
# -> workflow_lint verbietet den nativen sendPhoto. -PhotoJs = PNG als base64, -CaptionJs = Plain-Text (hier escapt, parse_mode HTML im Gateway),
# -ButtonsJs = Knopf-Reihen [[{text, data}]] (hoechstens 4 zu 2) oder null. Ausgang [0] = der Gateway hat geantwortet
# (fullResponse+neverError: {statusCode, body}), [1] = keine Antwort (Gateway weg; das Zeitlimit hier, 17 s, liegt ueber dem
# Upload-Limit des Gateways, 15 s, damit dessen 504 vorher ankommt). Workflows bauen ihn nur ueber New-TelegramPhotoSendChain.
function New-TelegramSendPhotoNode {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int[]]$Pos, [Parameter(Mandatory)][string]$ChatIdJs,
          [Parameter(Mandatory)][string]$PhotoJs, [Parameter(Mandatory)][string]$CaptionJs, [string]$ButtonsJs = 'null',
          [Parameter(Mandatory)][string]$Message, [string]$ReplyWhenJs)
    $mark = Resolve-MessageMark $Name $Message $ReplyWhenJs
    $silentJs = if ($null -eq $mark.Silent) { '' } elseif ($mark.Silent -is [bool]) { 'disable_notification: true, ' } else { "disable_notification: $($mark.Silent -replace '^=\{\{ | \}\}$', ''), " }
    $body = "({ ${silentJs}chat_id: $ChatIdJs, photo: $PhotoJs, caption: String($CaptionJs || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;'), buttons: ($ButtonsJs) || null })"
    [ordered]@{
        parameters = [ordered]@{
            method = 'POST'
            url = 'http://127.0.0.1:8090/__telegram/sendPhoto'   # lokaler Gateway (provisioning/llm_gateway), nur 127.0.0.1
            authentication = 'genericCredentialType'; genericAuthType = 'httpHeaderAuth'
            sendBody = $true; specifyBody = 'json'; jsonBody = "={{ JSON.stringify($body) }}"
            options = [ordered]@{ timeout = 17000; response = [ordered]@{ response = [ordered]@{ fullResponse = $true; neverError = $true; responseFormat = 'json' } } }
        }
        type = 'n8n-nodes-base.httpRequest'; typeVersion = 4.2; position = $Pos
        id = (New-Id); name = $Name; notes = $mark.Note; onError = 'continueErrorOutput'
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

# Nur die Tastatur einer Nachricht ersetzen (Liste mit Knoepfen je Nummer, core.sub_mark_tapped mode rows) ueber dasselbe Relay: Text samt
# Links bleibt, die Zahl der Reihen ist frei. -ButtonsJs = [[{text, data}]]. Nicht fatal.
function New-TelegramEditKeyboardNode {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int[]]$Pos, [Parameter(Mandatory)][string]$ChatIdJs,
          [Parameter(Mandatory)][string]$MessageIdJs, [Parameter(Mandatory)][string]$ButtonsJs)
    $n = New-TelegramEditCaptionNode $Name $Pos -ChatIdJs $ChatIdJs -MessageIdJs $MessageIdJs -CaptionHtmlJs "''"
    $n.parameters.url = 'http://127.0.0.1:8090/__telegram/editMessageReplyMarkup'
    $n.parameters.jsonBody = "={{ JSON.stringify({ chat_id: $ChatIdJs, message_id: $MessageIdJs, buttons: $ButtonsJs }) }}"
    $n
}

# Der eine Sende-Baustein fuer jedes Foto: Send photo -> Photo sent? -> (nein) Retry photo? -> Pause before retry (1,5 s) ->
# Send photo again -> Photo sent again?. Zugestellt gilt nur, was der Gateway mit 200 und body.ok === true beantwortet; jede andere
# Antwort (5xx, 504, upstream_*, keine Antwort) ist gescheitert und geht nach einem zweiten Versuch an -OnFailed (Text-Fassung des
# Aufrufers), sonst bliebe die Nachricht still weg (eine Karte wartete auf einen Tipp, den niemand sehen kann). Kein zweiter Versuch,
# wenn sicher abgelehnt: der Gateway selbst mit 4xx (Pruefung vor dem Senden) oder Telegram mit 4xx (Falle: der Gateway meldet
# Telegrams Status als 502 mit body.code = 'upstream_<status>', answer in provisioning/llm_gateway/server.js). Bewusst in Kauf
# genommen: ein 504 oder 5xx kann doch zugestellt sein -> dann steht die Nachricht doppelt da, beide mit denselben Knoepfen; das ist
# harmloser als eine verlorene. -ItemJs = Ausdruck fuer das Item am Eingang von Send photo (der zweite Versuch sieht nur die
# Fehlerantwort, darum ersetzt er dort jedes $json); die Pause gibt pairedItem ausdruecklich weiter (der n8n-Wait-Knoten reicht die
# Eingangs-Items samt alter pairedItem durch, ein .item dahinter zeigte bei mehreren Items auf das falsche). Rueckgabe
# @{ Nodes; Connections }; -OnSent bekommt die Antwort des Gateways ($json.body.result.message_id).
function New-TelegramPhotoSendChain {
    param([Parameter(Mandatory)][int[]]$Pos, [Parameter(Mandatory)][string]$ChatIdJs, [Parameter(Mandatory)][string]$PhotoJs,
          [Parameter(Mandatory)][string]$CaptionJs, [string]$ButtonsJs = 'null', [Parameter(Mandatory)][string]$ItemJs,
          [Parameter(Mandatory)][string]$OnSent, [Parameter(Mandatory)][string]$OnFailed,
          [Parameter(Mandatory)][string]$Message, [string]$ReplyWhenJs)
    $again = { param($js) [regex]::Replace($js, '\$json\b', { $ItemJs }) }   # Evaluator: -replace laese $' in $ItemJs als Rueckverweis
    $x = $Pos[0]; $y = $Pos[1]
    $sentJs = '={{ Number($json.statusCode) === 200 && ($json.body || {}).ok === true }}'
    $send = New-TelegramSendPhotoNode 'Send photo' -Message $Message -ReplyWhenJs $ReplyWhenJs @($x, $y) -ChatIdJs $ChatIdJs -PhotoJs $PhotoJs -CaptionJs $CaptionJs -ButtonsJs $ButtonsJs
    $sent = Build-If 'Photo sent?' @(($x + 200), $y) $sentJs 'true' 'equals' 'boolean'
    $retry = Build-If 'Retry photo?' @(($x + 400), ($y + 160)) '={{ !((Number($json.statusCode) >= 400 && Number($json.statusCode) < 500) || /^upstream_4\d\d$/.test(String(($json.body || {}).code || ""))) }}' 'true' 'equals' 'boolean'
    $pause = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'
            jsCode = "await new Promise((r) => setTimeout(r, 1500));`nreturn `$input.all().map((it, i) => ({ json: it.json, pairedItem: { item: i } }));" }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(($x + 600), ($y + 160)); id = (New-Id); name = 'Pause before retry' }
    $send2 = New-TelegramSendPhotoNode 'Send photo again' -Message $Message -ReplyWhenJs (& $again $ReplyWhenJs) @(($x + 800), ($y + 160)) -ChatIdJs (& $again $ChatIdJs) -PhotoJs (& $again $PhotoJs) `
        -CaptionJs (& $again $CaptionJs) -ButtonsJs (& $again $ButtonsJs)
    $sent2 = Build-If 'Photo sent again?' @(($x + 1000), ($y + 160)) $sentJs 'true' 'equals' 'boolean'
    $conns = [ordered]@{
        'Send photo'         = @{ main = @( @( E 'Photo sent?' ), @( E 'Pause before retry' ) ) }
        'Photo sent?'        = @{ main = @( @( E $OnSent ), @( E 'Retry photo?' ) ) }
        'Retry photo?'       = @{ main = @( @( E 'Pause before retry' ), @( E $OnFailed ) ) }
        'Pause before retry' = @{ main = @( ,@( E 'Send photo again' ) ) }
        'Send photo again'   = @{ main = @( @( E 'Photo sent again?' ), @( E $OnFailed ) ) }
        'Photo sent again?'  = @{ main = @( @( E $OnSent ), @( E $OnFailed ) ) }
    }
    @{ Nodes = @($send, $sent, $retry, $pause, $send2, $sent2); Connections = $conns }
}

# Einteilung jeder Nachricht (docs/reference/ui.md Regel 23, Pruefung cron_toggle_lint l): Pflicht an jedem Sende-Helfer.
# 'reply' = Antwort auf eine Nachricht oder einen Tipp, im selben Chat; sonst ein Schluessel aus dem Manifest-Block messages.
# Alles ausser reply klingelt nur im Erinnerungs-Fenster. Die Stunden setzt der Installer ein (deploy_workflows.sh), nicht die DB zur
# Laufzeit: So gilt das Fenster auch fuer die Fehler-Meldung, wenn die Datenbank weg ist. $now rechnet in der Haushalts-Zeitzone.
# -ReplyWhenJs = JS-Bedingung, unter der derselbe Knoten eine Antwort sendet (gemeinsame Sende-Workflows).
$script:QuietHoursJs = '($now.hour < __CFG_GENERAL_REMINDERS_FROM__ || $now.hour >= __CFG_GENERAL_REMINDERS_UNTIL__)'
$script:MessageClasses = $null
function Get-MessageClasses {
    if ($null -eq $script:MessageClasses) {
        $map = @{}
        foreach ($f in Get-ChildItem (Join-Path $RepoRoot 'packages/*/manifest.json')) {
            $m = ([System.IO.File]::ReadAllText($f.FullName, [System.Text.UTF8Encoding]::new($false)) | ConvertFrom-Json).messages
            if ($m) { foreach ($p in $m.PSObject.Properties) { if ($p.Name -ne '_comment') { $map[$p.Name] = [string]$p.Value } } }
        }
        $script:MessageClasses = $map
    }
    $script:MessageClasses
}
function Resolve-MessageMark {
    param([string]$Node, [string]$Message, [string]$ReplyWhenJs, $Override = $null)
    if ($Message -eq 'reply') { return @{ Note = 'message:reply'; Silent = $Override } }
    # prompt_kind: die Art der gespeicherten Frage steht erst zur Laufzeit fest, eingeteilt ist jede Art im Manifest ihres Pakets
    $class = if ($Message -eq 'prompt_kind') { 'standard' } else { (Get-MessageClasses)[$Message] }
    if (-not $class) { throw "Knoten '$Node': Nachricht '$Message' ist nicht eingeteilt -> 'reply' oder ein Schluessel im Manifest-Block messages (docs/package-contract.md, messages)" }
    $silent = if ($null -ne $Override) { $Override } elseif ($class -eq 'silent') { $true }
              elseif ($ReplyWhenJs) { "={{ !($ReplyWhenJs) && $($script:QuietHoursJs) }}" } else { "={{ $($script:QuietHoursJs) }}" }
    @{ Note = "message:$Message"; Silent = $silent }
}

# Gemeinsame Huelle der Telegram-Sende-Knoten (Text, Text mit Knoepfen): Zugang, Wiederholung, Einteilung.
function New-TelegramSendShell {
    param([string]$Name, [int[]]$Pos, [string]$Note, $Params, [int]$MaxTries, [int]$WaitBetweenTries, [string]$OnError)
    $node = [ordered]@{
        parameters = $Params
        type = 'n8n-nodes-base.telegram'; typeVersion = 1.2; position = $Pos
        id = (New-Id); name = $Name; notes = $Note
        retryOnFail = $true; maxTries = $MaxTries; waitBetweenTries = $WaitBetweenTries
        credentials = @{ telegramApi = $CRED_TELEGRAM }
    }
    if ($OnError) { $node['onError'] = $OnError }
    $node
}
