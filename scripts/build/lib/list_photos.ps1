#Requires -Version 7.6
# Dot-gesourct von build.ps1 (braucht New-TelegramPhotoSendChain, New-TelegramInlineKeyboardSendNode, Build-If, Build-Loop, Build-WaitSeconds, New-Id, E).

# Die eine Sende-Kette einer gemalten Bild-Folge (docs/reference/ui.md *Bild-Karten*): Ankuendigung (nur bei mehreren Bildern),
# dann je Bild ein geschuetztes Foto, 1,2 s Abstand (Telegram erlaubt etwa eine Nachricht je Sekunde). Erwartet einen Code-Knoten
# $PaintName, der {announce: {text, button} | null, photos: [{png, text, buttons: [[{text, data}]] | null}]} liefert.
# Ein Foto gilt nur mit ok:true des Relays als gesendet; sonst nach einem zweiten Versuch (New-TelegramPhotoSendChain) weiter nach
# $FailTarget; Ankuendigung und fruehere Bilder bleiben stehen.
# Nach dem letzten Bild geht es nach $DoneTarget; dort kommen die Antworten aller Fotos an (je Item body.result.message_id).
# Knoten-Namen sind fest (Announce?, Send announce, Split photos, Loop photos, die Knoten von New-TelegramPhotoSendChain, Pace photos): Stickies und
# Tests der Nutzer nennen sie.
#   New-ListPhotoChain -PaintName <name> -ChatIdJs <js> -X <x> -Y <y> -DoneTarget <knoten> -FailTarget <knoten>
#   -> @{ Nodes; Conns; Entry = 'Announce?' }
function New-ListPhotoChain {
    param([Parameter(Mandatory)][string]$PaintName, [Parameter(Mandatory)][string]$ChatIdJs, [int]$X = 0, [int]$Y = 0,
          [Parameter(Mandatory)][string]$DoneTarget, [Parameter(Mandatory)][string]$FailTarget, [Parameter(Mandatory)][string]$Message)
    $P = "`$('$PaintName').first().json"
    $ifAnn = Build-If 'Announce?' @($X, $Y) "={{ !!$P.announce }}" 'true' 'equals' 'boolean'
    $ann = New-TelegramInlineKeyboardSendNode 'Send announce' -Message $Message @(($X + 220), ($Y - 100)) `
        "={{ String($P.announce.text || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;') }}" `
        -Buttons @(@{ Text = "={{ $P.announce.button.text }}"; Data = "={{ $P.announce.button.data }}" }) `
        -ChatIdExpr "={{ $ChatIdJs }}" -NoEscape -ParseMode 'HTML' -MaxTries 1 -OnError 'continueRegularOutput'
    $splitJs = @"
const p = $P;
const photos = Array.isArray(p.photos) ? p.photos : [];
return photos.map((ph, k) => ({ json: { k, n: photos.length, png: ph.png, text: ph.text, buttons: ph.buttons || null } }));
"@
    $split = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForAllItems'; jsCode = $splitJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(($X + 440), $Y); id = (New-Id); name = 'Split photos' }
    $loop = Build-Loop 'Loop photos' @(($X + 660), $Y)
    $photo = New-TelegramPhotoSendChain -Message $Message @(($X + 880), ($Y + 100)) -ChatIdJs $ChatIdJs -PhotoJs '$json.png' -CaptionJs '$json.text' `
        -ButtonsJs '$json.buttons' -ItemJs "`$('Loop photos').first(1).json" -OnSent 'Pace photos' -OnFailed $FailTarget
    $pace = Build-WaitSeconds 'Pace photos' @(($X + 1540), ($Y + 20)) 1.2
    $conns = [ordered]@{
        'Announce?'       = @{ main = @( @( E 'Send announce' ), @( E 'Split photos' ) ) }
        'Send announce'   = @{ main = @( ,@( E 'Split photos' ) ) }
        'Split photos'    = @{ main = @( ,@( E 'Loop photos' ) ) }
        'Loop photos'     = @{ main = @( @( E $DoneTarget ), @( E 'Send photo' ) ) }
        'Pace photos'     = @{ main = @( ,@( E 'Loop photos' ) ) }
    }
    foreach ($k in $photo.Connections.Keys) { $conns[$k] = $photo.Connections[$k] }
    @{ Nodes = @($ifAnn, $ann, $split, $loop) + $photo.Nodes + @($pace); Conns = $conns; Entry = 'Announce?' }
}

# Ein Bild statt Text, Text als Ersatz: Picture? -> Read cards config (fehlt ein Wert, scheitert nur dieser Knoten) -> Paint picture
# (Bild-Maler, Budget cards.paint_budget_ms) -> Painted? -> New-TelegramPhotoSendChain; kein Bild, Gateway ohne Antwort oder sicher abgelehnt
# -> $TextTarget, nie beides. $PicJs = Ausdruck je Item: {template, lang, data (fertig gerendert), caption, rows} oder leer.
#   -> @{ Nodes; Conns; Entry = 'Picture?' }. Nutzer: core.sub_send_chat_prompt, core.sub_send_messages.
function New-PictureOrTextChain {
    param([Parameter(Mandatory)][string]$PicJs, [Parameter(Mandatory)][string]$ChatIdJs, [Parameter(Mandatory)][int[]]$Pos,
          [Parameter(Mandatory)][string]$SentTarget, [Parameter(Mandatory)][string]$TextTarget,
          [Parameter(Mandatory)][string]$Message, [string]$ReplyWhenJs = '')
    $x = $Pos[0]; $y = $Pos[1]
    $ifPic = Build-If 'Picture?' @($x, $y) "={{ !!$PicJs }}" 'true' 'equals' 'boolean'
    $cfg = Build-Pg 'Read cards config' @(($x + 160), ($y - 120)) `
        ("=SELECT core.fn_config_require('core', 'cards', 'theme') AS theme, " +
         "core.fn_config_require('core', 'cards', 'paint_budget_ms') AS budget_ms;") ([ordered]@{}) -ContinueOnError
    $sequenceJs = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages\core\build\cards\picture_sequence.js'), [System.Text.UTF8Encoding]::new($false))
    $paintJs = $sequenceJs + @'
const R = $json;
const P = __PIC__ || {};
let png = null;
if (!R.error && R.theme && Number(R.budget_ms) > 0) {
  try {
    const res = await this.helpers.httpRequest({ method: 'POST', url: 'http://127.0.0.1:8085/render', timeout: Math.max(1, Math.round(Number(R.budget_ms))),
      headers: { 'content-type': 'application/json' }, json: false, encoding: 'arraybuffer', returnFullResponse: true, ignoreHttpStatusErrors: true,
      body: JSON.stringify({ template: P.template, theme: R.theme === 'dark' ? 'dark' : 'light', lang: P.lang || 'en', data: P.data }) });
    if (res.statusCode === 200) png = Buffer.from(res.body).toString('base64');
  } catch (e) { png = null; }
}
// ein Bild je Nachricht: keine Marke „Bild i von n“ (sonst Text-Fassung)
if (png && checkPictureSequence([P], [String(P.caption || '')])) png = null;
return { json: { png } };
'@.Replace('__PIC__', $PicJs)
    $paint = [ordered]@{ parameters = [ordered]@{ mode = 'runOnceForEachItem'; jsCode = $paintJs }; type = 'n8n-nodes-base.code'; typeVersion = 2
                         position = @(($x + 340), ($y - 120)); id = (New-Id); name = 'Paint picture' }
    $ifPainted = Build-If 'Painted?' @(($x + 520), ($y - 120)) '={{ !!$json.png }}' 'true' 'equals' 'boolean'
    $photo = New-TelegramPhotoSendChain -Message $Message -ReplyWhenJs $ReplyWhenJs @(($x + 700), ($y - 200)) -ItemJs "`$('Paint picture').item.json" `
        -OnSent $SentTarget -OnFailed $TextTarget -ChatIdJs $ChatIdJs -PhotoJs '$json.png' -CaptionJs "$PicJs.caption" -ButtonsJs "$PicJs.rows"
    $conns = [ordered]@{
        'Picture?'          = @{ main = @( @( E 'Read cards config' ), @( E $TextTarget ) ) }
        'Read cards config' = @{ main = @( ,@( E 'Paint picture' ) ) }
        'Paint picture'     = @{ main = @( ,@( E 'Painted?' ) ) }
        'Painted?'          = @{ main = @( @( E 'Send photo' ), @( E $TextTarget ) ) }
    }
    foreach ($k in $photo.Connections.Keys) { $conns[$k] = $photo.Connections[$k] }
    @{ Nodes = @($ifPic, $cfg, $paint, $ifPainted) + $photo.Nodes; Conns = $conns; Entry = 'Picture?' }
}
