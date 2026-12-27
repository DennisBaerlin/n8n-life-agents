#Requires -Version 7.6
# Teil von Build-AgentOrchestrator (agent.orchestrator.ps1), dort per Dot-Sourcing im Funktions-Scope geladen: teilt dessen
# Variablen ($tO, $tS, New-OrchPg, Get-PairingSql ...) und legt die Knoten fuer unbekannte Absender an (/start <code>:
# Mitglieder-Einladung vormerken oder Hauptperson verbinden; ohne Code nur die gedrosselte Owner-Notiz). Die Verbindungen
# stehen im Orchestrator. Kein eigener Bauplan: liegt bewusst ausserhalb von build/workflows/*.ps1 (Discovery).

$nPairRouter = Build-Switch 'Pairing router' @(-944, 200) @(
    @{ Left = "={{ /^\/start\s+\S+/.test((`$('Trigger normalize').item.json.message.text || '').trim()) }}"; Type = 'boolean'; Op = 'equals'; Right = 'true'; OutputKey = 'start' }
)
# /start <code>: erst als Member-Einladung versuchen (fn_claim stagt, bindet nicht). Staged -> Owner-
# Notify mit Bestaetigen/Ablehnen-Buttons + Member "wartet". Wartet sie schon (pending) -> nur "wartet".
# Sonst (Owner-Bootstrap-Code, ungueltig) -> der bestehende Owner-Bootstrap-Pfad (Resolve target -> fn_consume -> sofort-bindend).
# language_code = Telegram-App-Sprache des Einloesenden, ROH durchgereicht: die DB normalisiert sie und merkt sie nur als
# Vorschlag fuer den Sprach-Picker nach dem Owner-Confirm (agent.fn_normalize_language; nie still in family).
$nClaim = New-OrchPg 'Run claim pairing' @(-720, 120) `
    (Get-PairingSql "agent.fn_claim_pairing_challenge(`$1::jsonb)" @('core.orch.member_waiting')) `
    $CRED_POSTGRES ([ordered]@{
        challenge        = "((`$('Trigger normalize').item.json.message.text||'').trim().split(/\s+/)[1] || '')"
        telegram_user_id = "String(`$('Trigger normalize').item.json.message.from.id)"
        chat_id          = "String(`$('Trigger normalize').item.json.message.chat.id)"
        language_code    = "String(`$('Trigger normalize').item.json.message.from.language_code || '')"
    })
$nClaimStaged = Build-If 'Claim staged?' @(-540, 120) `
    "={{ `$('Run claim pairing').item.json.result.staged === true }}" 'true' 'equals' 'boolean'
# Zweiter Tipp auf denselben Link, waehrend der Owner noch entscheidet: wieder "wartet", keine Ablehnung und keine zweite Karte.
$nClaimPending = Build-If 'Claim pending?' @(-540, 220) `
    "={{ `$('Run claim pairing').item.json.result.pending === true }}" 'true' 'equals' 'boolean'
# Member-Challenge gestaged -> Owner-Notify mit Inline-Buttons (callback_data confirm:<id>/reject:<id>);
# der spaetere Owner-Tap committet/verwirft die Bindung (callback-Pfad oben).
# Rolle als Katalog-Wert (core.enum.role.<rolle>, Owner-Sprache); unbekannte Rolle -> Rohwert.
$claimRes = "(`$('Run claim pairing').item.json.result||{})"
$roleJs = "(($tO || {})['core.enum.role.' + ($claimRes.role || '')] || $claimRes.role || '?')"
$inviteJs = "($claimRes.full_name ? " + (Get-UiTextJs $tO 'core.orch.invite_request' @{ name = "$claimRes.full_name"; role = $roleJs }) + " : " + (Get-UiTextJs $tO 'core.orch.invite_request_unnamed' @{ role = $roleJs }) + ")"
$nOwnerInvite = New-TelegramInlineKeyboardSendNode 'Notify owner invite' -Message 'pairing_request' @(-320, 40) `
    "={{ $inviteJs }}" `
    @(
        @{ Text = (Get-UiTextExpr $tO 'core.orch.btn_confirm'); Data = "={{ 'confirm:' + `$('Run claim pairing').item.json.result.id }}" }
        @{ Text = (Get-UiTextExpr $tO 'core.orch.btn_reject');  Data = "={{ 'reject:'  + `$('Run claim pairing').item.json.result.id }}" }
    )
$nMemberWaiting = New-TelegramSendNode 'Reply member waiting' -Message 'reply' @(-100, 40) `
    (Get-UiTextExpr "`$('Run claim pairing').item.json.t_person" 'core.orch.member_waiting') `
    -ChatIdExpr "={{ String((`$('Run claim pairing').item.json.result||{}).member_chat_id || '') }}"
# Owner-Bootstrap-Pfad: das unverknuepfte Owner-Skelett aufloesen -> fn_consume bindet sofort. Nennt der Code selbst eine
# Hauptperson (pair-owner <person_id>), nimmt fn_consume diese und nicht die hier gefundene.
$nResolveTarget = New-OrchPg 'Resolve pairing target' @(-720, 280) `
    "SELECT (SELECT pp->>'person_id' FROM agent.core_contexts c, jsonb_array_elements(COALESCE(c.metadata->'facts'->'persons','[]'::jsonb)) pp WHERE c.name='family' AND pp->>'role'='owner' AND NOT (pp ? 'telegram_user_id' AND jsonb_typeof(pp->'telegram_user_id') <> 'null') ORDER BY pp->>'person_id' LIMIT 1) AS person_id;" `
    $CRED_PG_RO
$nConsume = New-OrchPg 'Run consume pairing' @(-496, 280) `
    "SELECT agent.fn_consume_pairing_challenge(`$1::jsonb) AS result;" `
    $CRED_POSTGRES ([ordered]@{
        chat_id          = "String(`$('Trigger normalize').item.json.message.chat.id)"
        telegram_user_id = "String(`$('Trigger normalize').item.json.message.from.id)"
        challenge        = "((`$('Trigger normalize').item.json.message.text||'').trim().split(/\s+/)[1] || '')"
        person_id        = "(`$('Resolve pairing target').item.json.person_id || '')"
    })
$nSendPairing = New-TelegramSendNode 'Send pairing result' -Message 'reply' @(-272, 280) `
    ("={{ ((`$('Run consume pairing').item.json.result && `$('Run consume pairing').item.json.result.ok === true) ? " + (Get-UiTextJs $tS 'core.orch.pairing_ok') + ' : ' + (Get-UiTextJs $tS 'core.orch.pairing_invalid') + ') }}') `
    -ChatIdExpr "={{ String(`$('Trigger normalize').item.json.message.chat.id) }}"
# Fremder ohne Code: stumm (nur gedrosselte Owner-Notiz). Pairing router[1] geht direkt auf Knock throttle.
$nKnock = New-OrchPg 'Knock throttle' @(-496, 420) `
    "SELECT agent.fn_register_knock(((`$1::jsonb)->>'uid')::bigint) AS knock;" `
    $CRED_POSTGRES ([ordered]@{ uid = "((`$('Trigger normalize').item.json.message.from || {}).id)" })
$nNotifyIf = Build-If 'Notify owner?' @(-272, 420) `
    "={{ `$('Knock throttle').item.json.knock.notify === true }}" 'true' 'equals' 'boolean'
# Knock-Notify traegt einen „Sperren"-Button (callback_data block:<uid>). Tappt der Owner ihn,
# laeuft er in den callback-Handler unten -> fn_block_knocker (keine weitere Notiz + Pairing-Sperre).
$nNotify = New-TelegramInlineKeyboardSendNode 'Notify owner unknown' -Message 'unknown_sender' @(-48, 420) `
    (Get-UiTextExpr $tO 'core.orch.unknown_user' @{ name = "(`$('Trigger normalize').item.json.message.from.first_name || '?')"; uid = "`$('Trigger normalize').item.json.message.from.id" }) `
    @( @{ Text = (Get-UiTextExpr $tO 'core.orch.btn_block'); Data = "={{ 'block:' + `$('Trigger normalize').item.json.message.from.id }}" } )
