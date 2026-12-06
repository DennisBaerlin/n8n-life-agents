#Requires -Version 7.6
# Dot-gesourct von build.ps1 (braucht New-TelegramSendPhotoNode, New-PhotoRejectedIf, New-TelegramInlineKeyboardSendNode, Build-If, Build-Loop, Build-WaitSeconds, New-Id, E).

# Die eine Sende-Kette einer gemalten Bild-Folge (docs/reference/ui.md *Bild-Karten*): Ankuendigung (nur bei mehreren Bildern),
# dann je Bild ein geschuetztes Foto, 1,2 s Abstand (Telegram erlaubt etwa eine Nachricht je Sekunde). Erwartet einen Code-Knoten
# $PaintName, der {announce: {text, button} | null, photos: [{png, text, buttons: [[{text, data}]] | null}]} liefert.
# Lehnt Telegram oder das Gateway ein Foto sicher ab (New-PhotoRejectedIf) oder antwortet das Gateway gar nicht, geht die Kette nach
# $FailTarget; Ankuendigung und fruehere Bilder bleiben stehen. Ein Zeitlimit oder 5xx kann zugestellt sein: die Folge geht weiter.
# Nach dem letzten Bild geht es nach $DoneTarget; dort kommen die Antworten aller Fotos an (je Item body.result.message_id).
# Knoten-Namen sind fest (Announce?, Send announce, Split photos, Loop photos, Send photo, Photo rejected?, Pace photos): Stickies und
# Tests der Nutzer nennen sie.
#   New-ListPhotoChain -PaintName <name> -ChatIdJs <js> -X <x> -Y <y> -DoneTarget <knoten> -FailTarget <knoten>
#   -> @{ Nodes; Conns; Entry = 'Announce?' }
function New-ListPhotoChain {
    param([Parameter(Mandatory)][string]$PaintName, [Parameter(Mandatory)][string]$ChatIdJs, [int]$X = 0, [int]$Y = 0,
          [Parameter(Mandatory)][string]$DoneTarget, [Parameter(Mandatory)][string]$FailTarget)
    $P = "`$('$PaintName').first().json"
    $ifAnn = Build-If 'Announce?' @($X, $Y) "={{ !!$P.announce }}" 'true' 'equals' 'boolean'
    $ann = New-TelegramInlineKeyboardSendNode 'Send announce' @(($X + 220), ($Y - 100)) `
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
    $photo = New-TelegramSendPhotoNode 'Send photo' @(($X + 880), ($Y + 100)) -ChatIdJs $ChatIdJs -PhotoJs '$json.png' -CaptionJs '$json.text' `
        -ButtonsJs '$json.buttons'
    $rejected = New-PhotoRejectedIf 'Photo rejected?' @(($X + 1100), ($Y + 100))
    $pace = Build-WaitSeconds 'Pace photos' @(($X + 1320), ($Y + 100)) 1.2
    $conns = [ordered]@{
        'Announce?'       = @{ main = @( @( E 'Send announce' ), @( E 'Split photos' ) ) }
        'Send announce'   = @{ main = @( ,@( E 'Split photos' ) ) }
        'Split photos'    = @{ main = @( ,@( E 'Loop photos' ) ) }
        'Loop photos'     = @{ main = @( @( E $DoneTarget ), @( E 'Send photo' ) ) }
        'Send photo'      = @{ main = @( @( E 'Photo rejected?' ), @( E $FailTarget ) ) }
        'Photo rejected?' = @{ main = @( @( E $FailTarget ), @( E 'Pace photos' ) ) }
        'Pace photos'     = @{ main = @( ,@( E 'Loop photos' ) ) }
    }
    @{ Nodes = @($ifAnn, $ann, $split, $loop, $photo, $rejected, $pace); Conns = $conns; Entry = 'Announce?' }
}
