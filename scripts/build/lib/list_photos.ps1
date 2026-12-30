#Requires -Version 7.6
# Dot-gesourct von build.ps1 (braucht New-TelegramPhotoSendChain, New-TelegramInlineKeyboardSendNode, Build-If, Build-Loop, Build-WaitSeconds, New-Id, E).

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
