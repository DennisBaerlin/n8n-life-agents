#Requires -Version 7.6
# Teil von Build-AgentOrchestrator (agent.orchestrator.ps1), dort per Dot-Sourcing im Funktions-Scope geladen: teilt dessen
# Variablen ($tCb, $tO, New-OrchPg, Resolve-Id ...) und legt die Knoten des Callback-Teils an (Absender-Pruefung, feste Arme,
# Registry-Ausgang, Lern-Knoepfe). Kein eigener Bauplan: liegt bewusst ausserhalb von build/workflows/*.ps1 (Discovery).

# === CALLBACK-HANDLER (deterministisch, kein LLM) =================================================
# Zwei-stufige Auth: (1) Transport = n8n-Telegram-secret_token (Trigger erzwingt ihn); (2) App ueber
# 'Callback owner?' + 'Callback member?'. Owner (from.id == gepairter Owner) -> 'Callback action' (die 9
# hartkodierten Admin-Arme + generischer Dispatch). Nicht-Owner, aber aufgeloestes Haushaltsmitglied ->
# direkt in den generischen 'Dispatch callback' (nie 'Callback action' -> die Owner-Admin-Arme bleiben fuer
# Mitglieder unerreichbar); core.fn_dispatch_callback enforced member_permeable fail-closed + re-resolvt den
# Sender selbst. Unbekannter/ungepairter Sender -> Ack (Spinner stoppen, kein Handler). Korrelation der
# pairing-Arme ueber die pairing_state-ZEILEN-id im callback_data (confirm:<id>), bewusst stateful.
$nResolveCbSender = New-OrchPg 'Resolve callback sender' @(-1280, 620) `
    (Get-SenderSql "((`$1::jsonb)->>'uid')::bigint" $tapperKeys -WithRunAt) `
    $CRED_PG_RO ([ordered]@{ uid = "((`$('Trigger normalize').item.json.callback_query.from || {}).id)" })
$nCbOwner = Build-If 'Callback owner?' @(-1060, 620) `
    "={{ `$('Resolve callback sender').item.json.sender.found === true && `$('Resolve callback sender').item.json.sender.role === 'owner' }}" 'true' 'equals' 'boolean'
# Member-Callback-Permeabilitaet: ein Nicht-Owner, der ein aufgeloestes Mitglied ist (found:true), wird
# prefix-agnostisch in den generischen Dispatch geroutet; die DB (member_permeable) entscheidet je Prefix.
$nCbMember = Build-If 'Callback member?' @(-1060, 780) `
    "={{ `$('Resolve callback sender').item.json.sender.found === true }}" 'true' 'equals' 'boolean'
# Unbekannter/ungepairter Sender -> generisches answerCallbackQuery (Spinner stoppen, kein Handler, kein
# Info-Leak); ohne Quittung haengt der Button ~30 s beim Fremd-Tap.
$nCbDiscard = New-TelegramAnswerCallbackNode 'Discard non-owner callback' @(-1060, 940) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" ''
$nCbAction = Build-Switch 'Callback action' @(-840, 620) @(
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[0] }}"; Type = 'string'; Op = 'equals'; Right = 'confirm'; OutputKey = 'confirm' }
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[0] }}"; Type = 'string'; Op = 'equals'; Right = 'reject';  OutputKey = 'reject' }
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[0] }}"; Type = 'string'; Op = 'equals'; Right = 'block';   OutputKey = 'block' }
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[0] }}"; Type = 'string'; Op = 'equals'; Right = 'unblock'; OutputKey = 'unblock' }
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[0] }}"; Type = 'string'; Op = 'equals'; Right = 'cron_on';  OutputKey = 'cron_on' }
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[0] }}"; Type = 'string'; Op = 'equals'; Right = 'cron_off'; OutputKey = 'cron_off' }
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[0] }}"; Type = 'string'; Op = 'equals'; Right = 'help';       OutputKey = 'help' }
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[0] }}"; Type = 'string'; Op = 'equals'; Right = 'onboarding'; OutputKey = 'onboarding' }
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[0] }}"; Type = 'string'; Op = 'equals'; Right = 'learn';      OutputKey = 'learn' }
)
# Knopf-Ausgang der festen Arme (core.sub_mark_tapped.ps1). cron_on/cron_off: die Bestaetigung <pkg>.cron.<key>.on|off_message
# (aus: + Hinweis /reminders) ist die Zeile unter der getippten Nachricht, keine zweite Nachricht mit derselben Tatsache;
# ohne Katalog-Text bleibt die Vergangenheitsform des Knopfs.
$cronLineJs = "(`$('Run cron on').isExecuted ? (((`$('Run cron on').item.json.result || {}).ok === true) ? (`$('Run cron on').item.json.on_message || '') : '') : " +
    "`$('Run cron off').isExecuted ? ((((`$('Run cron off').item.json.result || {}).ok === true) && `$('Run cron off').item.json.off_message) ? " +
    "(`$('Run cron off').item.json.off_message + ' ' + " + (Get-UiTextJs $tCb 'core.cron.off_reminders_hint') + ") : '') : '')"
$nMarkFixed = New-MarkTappedFixedArmsNode $cronLineJs
$nConfirm = New-OrchPg 'Run confirm pairing' @(-620, 560) `
    (Get-PairingSql "agent.fn_confirm_pairing(`$1::jsonb)" @('core.orch.member_confirmed', 'core.orch.member_confirmed_unnamed', 'core.onboarding.ready.member_areas', 'core.onboarding.ready.btn_areas', 'core.next_step.example_neutral') -Example) `
    $CRED_POSTGRES ([ordered]@{ id = "((`$('Trigger normalize').item.json.callback_query.data || '').split(':')[1] || '')" })
$nAnswerConfirm = New-TelegramAnswerCallbackNode 'Answer confirm' @(-400, 560) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" `
    ("={{ ((`$('Run confirm pairing').item.json.result||{}).ok === true) ? " + "''" + ' : ' + (Get-UiTextJs $tCb 'core.orch.toast_confirm_failed') + ' }}')
$nMemberConfirmed = Build-If 'Member confirmed?' @(-180, 560) `
    "={{ (`$('Run confirm pairing').item.json.result||{}).ok === true && String((`$('Run confirm pairing').item.json.result||{}).member_chat_id || '') !== '' }}" 'true' 'equals' 'boolean'
# Member-Erstkontakt: kurze, orientierende Begruessung (kein Haushalts-Onboarding -> das gehoert
# dem Owner). Verweist auf /help fuer den Ueberblick.
$confRes = "(`$('Run confirm pairing').item.json.result||{})"
$tConf   = "`$('Run confirm pairing').item.json.t_person"
$nNotifyMemberOk = New-TelegramSendNode 'Notify member confirmed' -Message 'pairing_answer' @(40, 560) `
    ("={{ ($confRes.full_name ? " + (Get-UiTextJs $tConf 'core.orch.member_confirmed' @{ name = "$confRes.full_name"; example = "(`$('Run confirm pairing').item.json.example || (`$('Run confirm pairing').item.json.t_person || {})['core.next_step.example_neutral'] || '')" }) + ' : ' + (Get-UiTextJs $tConf 'core.orch.member_confirmed_unnamed' @{ example = "(`$('Run confirm pairing').item.json.example || (`$('Run confirm pairing').item.json.t_person || {})['core.next_step.example_neutral'] || '')" }) + ') }}') `
    -ChatIdExpr "={{ String($confRes.member_chat_id || '') }}"
# Ist der Haushalt schon eingerichtet und gibt es persoenliche Bereiche (fn_confirm_pairing
# members_have_areas), traegt die Bestaetigung den Knopf 'Meine Bereiche' (Muster 'Send member ready (areas)' in
# core.sub_onboarding_progress) — 'Es kann losgehen' kommt nur einmal beim ersten Haushalts-Abschluss.
$nMemberHasAreas = Build-If 'Member has areas?' @(-180, 400) `
    "={{ $confRes.members_have_areas === true }}" 'true' 'equals' 'boolean'
$nNotifyMemberAreas = New-TelegramInlineKeyboardSendNode 'Notify member confirmed (areas)' -Message 'pairing_answer' @(40, 400) `
    ("={{ ($confRes.full_name ? " + (Get-UiTextJs $tConf 'core.orch.member_confirmed' @{ name = "$confRes.full_name"; example = "(`$('Run confirm pairing').item.json.example || (`$('Run confirm pairing').item.json.t_person || {})['core.next_step.example_neutral'] || '')" }) + ' : ' + (Get-UiTextJs $tConf 'core.orch.member_confirmed_unnamed' @{ example = "(`$('Run confirm pairing').item.json.example || (`$('Run confirm pairing').item.json.t_person || {})['core.next_step.example_neutral'] || '')" }) + ") + '\n\n' + " + (Get-UiTextJs $tConf 'core.onboarding.ready.member_areas') + ' }}') `
    @( @{ Text = (Get-UiTextExpr $tConf 'core.onboarding.ready.btn_areas'); Data = 'onboarding:_area:' } ) `
    -ChatIdExpr "={{ String($confRes.member_chat_id || '') }}"
# Hat die frisch verbundene Person noch keine eigene Sprache, bekommt sie den Sprach-Picker
# fuer sich selbst; die Telegram-App-Sprache vom Einloesen (language_hint) ist nur als 👉-Vorschlag markiert —
# gespeichert wird erst ihr Tipp (lang:-Callback). Hat sie schon eine Sprache (z. B. vom Owner beim Anlegen), nichts.
$nMemberNeedsLang = Build-If 'Member needs language?' @(260, 560) `
    "={{ $confRes.has_language === false }}" 'true' 'equals' 'boolean'
$nMemberPicker = Build-CallWorkflow 'Send member language picker' @(480, 560) $idPicker 'core.sub_send_language_picker' ([ordered]@{
    person_id = "={{ String($confRes.person_id || '') }}"
    chat_id   = "={{ String($confRes.member_chat_id || '') }}"
    mode      = 'self'
    suggest   = "={{ String($confRes.language_hint || '') }}"
})
$nMemberPicker['onError'] = 'continueRegularOutput'   # der Picker ist Komfort: ein Fehler stoppt die Begruessung nicht
$nReject = New-OrchPg 'Run reject pairing' @(-620, 740) `
    (Get-PairingSql "agent.fn_reject_pairing(`$1::jsonb)" @('core.orch.member_rejected')) `
    $CRED_POSTGRES ([ordered]@{ id = "((`$('Trigger normalize').item.json.callback_query.data || '').split(':')[1] || '')" })
$nAnswerReject = New-TelegramAnswerCallbackNode 'Answer reject' @(-400, 740) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" `
    ("={{ ((`$('Run reject pairing').item.json.result||{}).ok === true) ? " + "''" + ' : ' + (Get-UiTextJs $tCb 'core.orch.toast_already_done') + ' }}')
$nMemberRejected = Build-If 'Member rejected?' @(-180, 740) `
    "={{ (`$('Run reject pairing').item.json.result||{}).ok === true && String((`$('Run reject pairing').item.json.result||{}).member_chat_id || '') !== '' }}" 'true' 'equals' 'boolean'
$nNotifyMemberNo = New-TelegramSendNode 'Notify member rejected' -Message 'pairing_answer' @(40, 740) `
    (Get-UiTextExpr "`$('Run reject pairing').item.json.t_person" 'core.orch.member_rejected') `
    -ChatIdExpr "={{ String((`$('Run reject pairing').item.json.result||{}).member_chat_id || '') }}"

$tapChat = "={{ String((`$('Trigger normalize').item.json.callback_query.from || {}).id || '') }}"   # Antwort an den, der getippt hat

# === BLOCK/UNBLOCK (deterministisch): callback_data block:<uid>/unblock:<uid> -> agent.access_blocks.
# Owner-gegated (wie confirm/reject) ueber 'Callback owner?'. Die Zeile unter der Anklopf-Nachricht bestaetigt; die neue
# Nachricht nennt nur die Folge (wiederholt die Zeile nicht) und traegt den inversen Toggle-Button (Sperren<->Entsperren),
# damit das Entsperren auch button-erreichbar ist (zusaetzlich der CLI-Rueckfall `lifeagents household unblock`).
$nBlock = New-OrchPg 'Run block knocker' @(-620, 900) `
    "SELECT agent.fn_block_knocker(`$1::jsonb) AS result;" `
    $CRED_POSTGRES ([ordered]@{ telegram_user_id = "((`$('Trigger normalize').item.json.callback_query.data || '').split(':')[1] || '')" })
$nAnswerBlock = New-TelegramAnswerCallbackNode 'Answer block' @(-400, 900) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" ''
$nBlockDone = New-TelegramInlineKeyboardSendNode 'Notify block done' -Message 'reply' -ChatIdExpr $tapChat @(-180, 900) `
    (Get-UiTextExpr $tCb 'core.orch.blocked') `
    @( @{ Text = (Get-UiTextExpr $tCb 'core.orch.btn_unblock'); Data = "={{ 'unblock:' + ((`$('Trigger normalize').item.json.callback_query.data || '').split(':')[1] || '') }}" } )
$nUnblock = New-OrchPg 'Run unblock knocker' @(-620, 1040) `
    "SELECT agent.fn_unblock_knocker(`$1::jsonb) AS result;" `
    $CRED_POSTGRES ([ordered]@{ telegram_user_id = "((`$('Trigger normalize').item.json.callback_query.data || '').split(':')[1] || '')" })
$nAnswerUnblock = New-TelegramAnswerCallbackNode 'Answer unblock' @(-400, 1040) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" ''
$nUnblockDone = New-TelegramInlineKeyboardSendNode 'Notify unblock done' -Message 'reply' -ChatIdExpr $tapChat @(-180, 1040) `
    (Get-UiTextExpr $tCb 'core.orch.unblocked') `
    @( @{ Text = (Get-UiTextExpr $tCb 'core.orch.btn_block'); Data = "={{ 'block:' + ((`$('Trigger normalize').item.json.callback_query.data || '').split(':')[1] || '') }}" } )

# === WAECHTER-CRON AN/AUS (deterministisch): callback_data
# cron_on:<key>/cron_off:<key> -> core.fn_set_cron_enable. Generisch: die Togglability-
# Sicherung ist die Mitgliedschaft in core.cron_labels —
# nur dort gelistete opt-in Crons sind schaltbar, always-on Crons (z. B. die Paket-Crons) stehen nicht drin.
# Owner-gegated (wie block/unblock) ueber 'Callback owner?'. Cron-Toggle-Modell (Owner):
# Setup = aktivieren per Knopf (cron_on am Publish-Angebot bzw. an der Onboarding-/Lern-Karte; alle Crons
# starten aus), Laufzeit = abschalten per Knopf (cron_off an der Nudge-Fusszeile bzw. Lern-Karte),
# Re-Aktivieren per /reminders (Hinweis im off-Send) -> kein cron_on am Laufzeit-Nudge.
# Lint scripts/cron_toggle_lint.ps1 erzwingt je Cron beide Knoepfe (cron_on + cron_off im gebauten Graph)
# + die cron_labels<->cron_enable-Paritaet. Toast + Notify sind key-bewusst aus dem Textkatalog: der
# Postgres-Node liest neben dem fn-Call das deklarierende Paket aus core.cron_labels (LEFT JOIN, selber `$1`-Key)
# und holt die zwei Katalog-Texte <pkg>.cron.<key>.on_message|off_message in der Sprache des
# Tippenden (lang aus 'Resolve callback sender'). Ein neuer opt-in Cron deklariert seinen Key in der Manifest-
# cron_labels-Liste + die Texte im Paket-Katalog -> kein Orchestrator-Edit. Presentation bleibt im
# Orchestrator (keine fn-Label-Rueckgabe). Struktur: LEFT JOIN auf eine Ein-Zeilen-Ableitung (p)
# -> die Query liefert garantiert genau eine Zeile (die fn laeuft immer, der Toggle passiert immer), die Text-
# Spalten sind reiner TEXT und NULL, falls der Key nicht in der Registry steht (cron_toggle_lint (f) garantiert
# die Existenz; ||''-Guard in den Sends). Der Hinweis im off-Send ist core.cron.off_reminders_hint (Wieder-Einschalten per /reminders).
$cronLabelsSql = "SELECT core.fn_set_cron_enable(`$1::jsonb) AS result, z.t->>(q.pk || '.on_message') AS on_message, z.t->>(q.pk || '.off_message') AS off_message FROM (SELECT (`$1::jsonb)->>'key' AS k) p LEFT JOIN core.cron_labels l ON l.cron_key = p.k CROSS JOIN LATERAL (SELECT l.package || '.cron.' || l.cron_key AS pk) q CROSS JOIN LATERAL (SELECT core.fn_ui_texts((`$1::jsonb)->>'lang', ARRAY[q.pk || '.on_message', q.pk || '.off_message']) AS t) z;"
$cronKeyJs = "((`$('Trigger normalize').item.json.callback_query.data || '').split(':')[1] || '')"
$cbLangJs  = "(`$('Resolve callback sender').item.json.lang || '')"
$nCronOn = New-OrchPg 'Run cron on' @(-620, 1200) `
    $cronLabelsSql `
    $CRED_POSTGRES ([ordered]@{ key = $cronKeyJs; enabled = 'true'; lang = $cbLangJs })
# Lehnt die fn ab (z. B. ein alter cron_on/cron_off-Knopf eines inzwischen persoenlichen oder
# Pflicht-Reminders), kein Erfolgs-Toast: Toast core.toast.reminder_unavailable + Hinweis auf /reminders (eigene Nachricht,
# nur dann; den Erfolg zeigt die Zeile unter der getippten Nachricht, $cronLineJs).
$cronOkOn  = "((`$('Run cron on').item.json.result || {}).ok === true)"
$cronOkOff = "((`$('Run cron off').item.json.result || {}).ok === true)"
$nAnswerCronOn = New-TelegramAnswerCallbackNode 'Answer cron on' @(-400, 1200) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" `
    ("={{ $cronOkOn ? '' : " + (Get-UiTextJs $tCb 'core.toast.reminder_unavailable') + ' }}')
$nCronOnFailed = Build-If 'Cron on failed?' @(-180, 1200) "={{ !$cronOkOn }}" 'true' 'equals' 'boolean'
$nCronOnDone = New-TelegramSendNode 'Notify cron on' -Message 'reply' -ChatIdExpr $tapChat @(40, 1200) ('={{ ' + (Get-UiTextJs $tCb 'core.reminders.card_footer') + ' }}')
$nCronOff = New-OrchPg 'Run cron off' @(-620, 1360) `
    $cronLabelsSql `
    $CRED_POSTGRES ([ordered]@{ key = $cronKeyJs; enabled = 'false'; lang = $cbLangJs })
$nAnswerCronOff = New-TelegramAnswerCallbackNode 'Answer cron off' @(-400, 1360) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" `
    ("={{ $cronOkOff ? '' : " + (Get-UiTextJs $tCb 'core.toast.reminder_unavailable') + ' }}')
$nCronOffFailed = Build-If 'Cron off failed?' @(-180, 1360) "={{ !$cronOkOff }}" 'true' 'equals' 'boolean'
$nCronOffDone = New-TelegramSendNode 'Notify cron off' -Message 'reply' -ChatIdExpr $tapChat @(40, 1360) ('={{ ' + (Get-UiTextJs $tCb 'core.reminders.card_footer') + ' }}')

# === GENERISCHER CALLBACK-DISPATCH (deterministisch): die 'extra'-Ausgabe des 'Callback action'-Switch
# (jeder Prefix, den kein hartkodierter Arm faengt) geht durch
# core.fn_dispatch_callback -> Registry-Lookup core.callback_handlers (Prefix vor dem ":") -> Paket-Handler-fn
# dynamisch (Muster fn_advisor_review_evaluate). Beispiel-Handler: career.fn_handle_job_feedback (Prefix
# 'job:', 👍/👎 an Job-Karten); jeder nicht registrierte Prefix bekommt einen Fallback-Toast.
# Der Handler liefert den
# Toast selbst (Server-Driven-UI: der Core kennt paket-spezifische Wortwahl nicht; anders als der cron-Label-
# Store). Antwort = result.toast || generischer Fallback (Spinner stoppen).
# Payload: data = das volle callback_data, z. B. 'job:up:12345' (der Dispatcher extrahiert den Prefix
# daraus und reicht das Payload an die Handler-fn weiter, die den Rest aus data parst); chat_id =
# die Tapper-Identitaet (callback_query.from.id) — person-skopierte Handler brauchen
# sie (career.fn_handle_job_feedback loest damit den Sender auf und filtert den Eigentuemer-Check
# person_id=sender; ohne chat_id wirkte das 👍/👎-Feedback nie).
# callback_id fehlt bewusst: der Answer-Node quittiert mit callback_query.id direkt vom Trigger.
# Member-Route: 'Callback member?' [true] verdrahtet diesen Dispatch auch fuer aufgeloeste
# Nicht-Owner-Mitglieder (2. Eingangskante). Die Autorisierung liegt fail-closed in core.fn_dispatch_callback
# (member_permeable je Prefix + Sender-Re-Resolve) + der Handler-fn (est=adults_only, job=Per-Item-Eigentum).
$nDispatchCb = New-OrchPg 'Dispatch callback' @(-620, 1520) `
    "SELECT core.fn_dispatch_callback(`$1::jsonb) AS result;" `
    $CRED_POSTGRES ([ordered]@{
        data      = "((`$('Trigger normalize').item.json.callback_query.data) || '')"
        chat_id   = "String((`$('Trigger normalize').item.json.callback_query.from.id) || '')"
        # Chat-Typ (private/group/...): Handler wie core.fn_handle_onboarding_cb pruefen damit, dass die
        # Agent-Identitaet (message.chat.id) der Tapper ist. message fehlt bei Inline-Nachrichten -> ''.
        chat_type = "String(((`$('Trigger normalize').item.json.callback_query.message || {}).chat || {}).type || '')"
    })
# Mitglieder-Onboarding: ist der Prefix 'onboarding' UND gibt der Registry-Handler route='onboarding' zurueck
# (beides: ein fremder Handler kann den Onboarding-Switch so nie erreichen; core.fn_handle_onboarding_cb hat
# Privatchat, Paket, Sektion und "nur persoenliche Bereiche" geprueft), geht der Tap in denselben 'Onboarding
# section?'-Switch wie beim Owner (dessen Arme quittieren selbst -> kein doppeltes answerCallbackQuery).
$nOnbRoute = Build-If 'Onboarding route?' @(-400, 1400) `
    "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').startsWith('onboarding:') && ((`$('Dispatch callback').item.json.result || {}).route) === 'onboarding' }}" 'true' 'equals' 'boolean'
# Toast nur, wenn der Handler einen liefert (Ablehnung oder ein Hinweis, den die Zeile nicht traegt); Erfolg ohne Toast -> leer.
$nAnswerDispatch = New-TelegramAnswerCallbackNode 'Answer dispatched cb' @(-400, 1520) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" `
    ("={{ ((`$('Dispatch callback').item.json.result || {}).toast) || (((`$('Dispatch callback').item.json.result || {}).ok === true) ? '' : " + (Get-UiTextJs $tCb 'core.orch.toast_action_unavailable') + ') }}')
# Persona gewaehlt: agent.fn_set_person_persona meldet sticker_event nur bei EIGENER Wahl ->
# dieselbe Sticker-Entscheidung (Event persona_chosen = Hallo im neuen Set, umgeht die Bremse) + Relay-Versand in
# den Chat des Tippenden (nur Privatchats). Zweiter Ast nach 'Dispatch callback' (laeuft nach dem Toast-Ast).
$nPersonaSticker = Build-If 'Persona sticker?' @(-400, 1700) `
    "={{ ((`$('Dispatch callback').item.json.result || {}).sticker_event) === 'persona_chosen' }}" 'true' 'equals' 'boolean'
$nClaimPersonaSticker = New-OrchPg 'Claim persona sticker' @(-180, 1700) `
    "SELECT agent.fn_claim_persona_sticker(`$1::jsonb) AS r;" `
    $CRED_POSTGRES ([ordered]@{
        chat_id = "String((`$('Trigger normalize').item.json.callback_query.from || {}).id || '')"
        event   = "'persona_chosen'" })
$nPersonaStickerDue = Build-If 'Persona sticker due?' @(40, 1700) "={{ !!((`$json.r || {}).sticker) }}" 'true' 'equals' 'boolean'
$nSendPersonaSticker = New-TelegramRelayNode 'Send persona sticker' @(260, 1700) -Method 'sendSticker' `
    -BodyExpr "{ chat_id: String((`$('Trigger normalize').item.json.callback_query.from || {}).id || ''), sticker: `$('Claim persona sticker').item.json.r.sticker }"

# Generische Registry-Felder (Core kennt kein Paket-Feld; Bedeutung im Sticky 'Doc Registry-Felder'): owner_notice (= owner_info) als
# unterster Ast (n8n arbeitet von oben nach unten: sein Fehler-Ausgang darf Quittung, Markieren und Antwort nicht abschneiden); Markieren -> Sticky.
$RD = "((`$('Dispatch callback').item.json.result || {}))"
$nOwnerNoticeIf = Build-If 'Owner notice?' @(-400, 3440) "={{ !!($RD.owner_notice) }}" 'true' 'equals' 'boolean'
# Der Owner erfaehrt es mit der naechsten Morgen-Nachricht; mehrere Aenderungen derselben Person werden eine Zeile.
$nOwnerNotice = New-OrchPg 'Note for owner' @(-180, 3440) `
    ("SELECT core.fn_morning_note(jsonb_build_object('role', 'owner', 'grp', 'member', 'key', 'member:' || COALESCE(core.fn_chat_person(x.j->>'chat_id')->>'person_id', '-'), 'emoji', '👥', " +
     "'name', core.fn_ui_tpl('core.note.member_name'), 'text', core.fn_ui_tpl('core.note.member_one', jsonb_build_object('notice', x.j->>'notice')), 'button', core.fn_ui_tpl('core.note.btn_member'), " +
     "'head', core.fn_ui_tpl('core.note.member_head'), 'detail', core.fn_ui_tpl('core.note.member_detail', jsonb_build_object('notice', x.j->>'notice')))) AS r FROM (SELECT `$1::jsonb AS j) x;") `
    $CRED_POSTGRES ([ordered]@{
        chat_id = "String((`$('Trigger normalize').item.json.callback_query.from || {}).id || '')"
        notice  = "String($RD.owner_notice || '')" })
# Auch fuer 'Note voice outage'. Kein ok: der Lauf endet mit Fehler, core.sub_error_notify meldet es sofort. Ohne Owner-Chat gibt es niemanden zu benachrichtigen.
$nOwnerNoticeLost = Build-If 'Note lost?' @(40, 3440) "={{ (`$json.r || {}).ok !== true && (`$json.r || {}).reason !== 'no_chat' }}" 'true' 'equals' 'boolean'
$nOwnerNoticeErr = Build-Err 'Note not stored' @(260, 3440) "={{ 'Hinweis an den Owner nicht gespeichert: ' + String((`$json.r || {}).reason || '') }}"
$nMarkCbIf = Build-If 'Mark dispatched?' @(-400, 2060) "={{ (($RD.ok === true && $RD.route !== 'onboarding' && $RD.route !== 'hitl') || !!($RD.edit)) && ($RD.edit || {}).mode !== 'keep' }}" 'true' 'equals' 'boolean'
$nMarkCb = New-MarkTappedCallNode 'Mark tapped (dispatched)' @(-180, 2060) "`$('Trigger normalize').item.json.callback_query" `
    -AppendExpr "(($RD.edit || {}).append || '')" `
    -RowsExpr "($RD.edit || {}).buttons" `
    -ModeExpr "['replace', 'rows'].includes(($RD.edit || {}).mode) ? $RD.edit.mode : ((($RD.ok === true) || ($RD.edit || {}).append) ? 'choice' : 'plain')"
$nEditCbSticky = Build-Sticky 'Doc Registry-Felder' @(-420, 2240) 'Registry-Handler: Owner-Hinweis, Nachricht markieren, Antwort, Routen' `
    'result.owner_notice erfährt der Owner mit seiner nächsten Morgen-Nachricht (Note for owner, core.fn_morning_note); lässt er sich nicht speichern, endet der Lauf mit Fehler (Note lost?) und core.sub_error_notify meldet es. Mark dispatched? -> Mark tapped (dispatched) = Knopf-Ausgang core.sub_mark_tapped: ok:true -> Text samt Formatierung bleibt, Knöpfe weg, darunter result.edit.append oder die Vergangenheitsform des Knopfs (edit.mode replace: append ersetzt die Bildunterschrift, „Als Text zeigen“ an einer Frage); ok:false nur mit edit (veralteter Knopf) -> nur Knöpfe weg; Ablehnung ohne edit (Karte offen, Limit, nur Owner) -> Nachricht bleibt; edit.mode rows -> nur die Reihe des Tipps verschwindet, edit.buttons = die übrigen (Listen mit Knöpfen je Nummer: Stellen, Merk-Vorschläge); edit.mode keep -> sie bleibt samt Knöpfen (Morgen-Nachricht: jede Sache einzeln, in beliebiger Reihenfolge). Die Bestaetigung des Tipps gehoert in edit.append, nie zusaetzlich in eine neue Nachricht (Waechter contract_lint 44). Neues kommt als neue Nachricht: result.reply = {text, buttons, picture?, note?} oder ein Array davon an den Tippenden (core.sub_send_messages; eine Frage oder Knoepfe), result.choice_card, Routen. Nur für llm:-Knöpfe: route llm_probe -> Run LLM probe (core.sub_llm_probe, trigger button); route replay + update -> Replay update -> zurück in Trigger normalize: die gemerkten Nachrichten laufen wie eine neue Nachricht durch den Eingang (n8n: .first() liest den letzten Durchlauf eines Knotens, .item folgt der Herkunft; nur die Eingangs-Knoten lesen das Roh-Update). Route hitl (Bestätigungs-Karte): nach der Quittung Hitl route? -> Run hitl tap (core.sub_hitl_tap, wartet nicht); Mark dispatched? lässt sie aus, das Gate markiert seine Karte selbst. Quittung, Sends und Markieren sind nicht fatal. Der Handler ist eine schnelle DB-fn, darum kommt der Toast aus ihrem Ergebnis (kein answerCallbackQuery vorab).' 300 440
# KI-Pause-Knoepfe (llm:*, core.fn_handle_llm_cb) und generisch result.reply. Unterhalb der Toast-Aeste (v1-Reihenfolge):
# erst quittieren, dann senden. route llm_probe -> core.sub_llm_probe (trigger button); route replay -> die gemerkten
# Nachrichten laufen als ein Update zurueck in 'Trigger normalize' und nehmen denselben Weg wie eine neue Nachricht
# ($('X').first() = letzter Durchlauf eines Knotens, .item folgt der Herkunftskette; nur die Eingangs-Knoten lesen das Roh-Update).
$nCbReplyIf = Build-If 'Registry reply?' @(-400, 2620) "={{ !!($RD.reply && ($RD.reply.text || (Array.isArray($RD.reply) && $RD.reply.length))) }}" 'true' 'equals' 'boolean'
$nCbReply = Build-CallWorkflow 'Send registry reply' @(-180, 2620) (Resolve-Id 'core.sub_send_messages') 'core.sub_send_messages' ([ordered]@{
    # reply = eine Nachricht {text, buttons} oder ein Array davon (Antwort einer Frage-Art, z. B. Einzel-Vorschlaege)
    messages = "={{ JSON.stringify((Array.isArray($RD.reply) ? $RD.reply : [$RD.reply]).filter((m) => m && m.text).map((m) => ({ chat_id: String((`$('Trigger normalize').item.json.callback_query.from || {}).id || ''), text: m.text, parts: m.parts, buttons: m.buttons || [], picture: m.picture, note: m.note }))) }}"
    chat_id  = "={{ String((`$('Trigger normalize').item.json.callback_query.from || {}).id || '') }}" })
$nCbProbeIf = Build-If 'LLM probe route?' @(-400, 2780) `
    "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').startsWith('llm:') && $RD.route === 'llm_probe' }}" 'true' 'equals' 'boolean'
$nCbProbe = Build-CallWorkflow 'Run LLM probe' @(-180, 2780) (Resolve-Id 'core.sub_llm_probe') 'core.sub_llm_probe' ([ordered]@{ trigger = 'button'; chat_id = '' })
$nCbReplayIf = Build-If 'Replay route?' @(-400, 2940) `
    "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').startsWith('llm:') && $RD.route === 'replay' && !!$RD.update }}" 'true' 'equals' 'boolean'
$nCbReplay = [ordered]@{
    parameters = [ordered]@{ mode = 'runOnceForEachItem'
        jsCode = "// Form wie Ingress claim r.update: Trigger normalize nimmt r.update statt des Roh-Updates.`nreturn { json: { r: { update: `$('Dispatch callback').item.json.result.update } } };" }
    type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(-180, 2940); id = (New-Id); name = 'Replay update'
}
# Karten des HITL-Gates (hitl:<token>:<wahl>, agent.fn_tap_hitl_card): erst quittiert Answer dispatched cb, dann weckt core.sub_hitl_tap das
# Gate oder schickt die Text-Fassung. Mark dispatched? laesst die Route aus: das Gate markiert seine Karte selbst, und "Als Text zeigen"
# darf die wartende Karte nicht entknoepfen.
$nHitlIf = Build-If 'Hitl route?' @(-180, 3100) "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').startsWith('hitl:') && $RD.route === 'hitl' }}" 'true' 'equals' 'boolean'
$nHitlRun = Build-CallWorkflow 'Run hitl tap' @(40, 3100) (Resolve-Id 'core.sub_hitl_tap') 'core.sub_hitl_tap' ([ordered]@{
    action = "={{ String($RD.action || '') }}"; resume_url = "={{ String($RD.resume_url || '') }}"; stage = "={{ String($RD.stage || '') }}"
    token = "={{ String($RD.token || '') }}"; chat_id = '' })
$nHitlRun.parameters.options = [ordered]@{ waitForSubWorkflow = $false }; $nHitlRun['onError'] = 'continueRegularOutput'
# run {service, args, tap} eines Handlers: der Dienst laeuft im Hintergrund, seine Antwort sendet core.sub_run_tapped.
$nCbRunIf = Build-If 'Registry run?' @(-180, 3260) "={{ $RD.ok === true && !!(($RD.run || {}).service) }}" 'true' 'equals' 'boolean'
$nCbRun = Build-CallWorkflow 'Run tapped service' @(40, 3260) (Resolve-Id 'core.sub_run_tapped') 'core.sub_run_tapped' ([ordered]@{
    service = "={{ String($RD.run.service) }}"; args = "={{ JSON.stringify($RD.run.args || {}) }}"; tap = "={{ String($RD.run.tap || '') }}"
    chat_id = "={{ String((`$('Trigger normalize').item.json.callback_query.from || {}).id || '') }}" })
$nCbRun.parameters.options = [ordered]@{ waitForSubWorkflow = $false }; $nCbRun['onError'] = 'continueRegularOutput'
# === LERN-LOOP-CALLBACKS (deterministisch, kein LLM): learn:ok:<id> / learn:no:<id> / learn:undo:<id>
# Owner-gegated ueber 'Callback owner?'. Learn action parst data.split(":")[1] (ok|no|undo), die candidate_id
# ist data.split(":")[2]. ok -> agent.fn_approve_learn_candidate (dispatcht fact->fn_set_context_facts |
# note->core.fn_append_context_note, markiert approved nur bei erfolgreichem Write); no ->
# agent.fn_reject_learn_candidate (durable); undo -> core.fn_remove_context_note (nur approved notes).
# Per-Eintrag-Toast (answerCallbackQuery). Nach einem NOTE-approve eine Folge-Nachricht mit
# [Rueckgaengig]=learn:undo:<id> -> der einzige Weg zu undo (die Cron-Karte traegt nur ok/no). Idempotent:
# re-tap auf der Original-Karte -> {ok:false} -> "Schon erledigt"-Toast, kein Doppel-Write. Sonstiger Fehler (z. B. ein
# vom Validator abgelehnter Fakt) -> "Konnte nicht speichern" + der rohe DB-Grund in Klammern (Owner-Diagnose; der
# Lern-Loop ist owner-only, der Grund ist Freitext aus der DB und nicht katalogisierbar).
$nLearnAction = Build-Switch 'Learn action' @(-840, 2000) @(
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[1] }}"; Type = 'string'; Op = 'equals'; Right = 'ok';   OutputKey = 'ok' }
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[1] }}"; Type = 'string'; Op = 'equals'; Right = 'no';   OutputKey = 'no' }
    @{ Left = "={{ String(`$('Trigger normalize').item.json.callback_query.data || '').split(':')[1] }}"; Type = 'string'; Op = 'equals'; Right = 'undo'; OutputKey = 'undo' }
)
$nLearnOk = New-OrchPg 'Run approve learn' @(-620, 2000) `
    "SELECT agent.fn_approve_learn_candidate(`$1::jsonb) AS result;" `
    $CRED_POSTGRES ([ordered]@{ candidate_id = "((`$('Trigger normalize').item.json.callback_query.data || '').split(':')[2] || '')"; chat_id = "((`$('Trigger normalize').item.json.callback_query.from || {}).id)" })
$nAnswerLearnOk = New-TelegramAnswerCallbackNode 'Answer learn ok' @(-400, 2000) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" `
    ("={{ ((`$('Run approve learn').item.json.result||{}).ok === true) ? " + "''" + " : (/^candidate already/.test(String((`$('Run approve learn').item.json.result||{}).reason || '')) ? " + (Get-UiTextJs $tCb 'core.orch.toast_already_done') + " : (String((`$('Run approve learn').item.json.result||{}).reason || '') === 'owner_only') ? " + (Get-UiTextJs $tCb 'core.toast.owner_only') + ' : (' + (Get-UiTextJs $tCb 'core.toast.save_failed') + " + ' (' + String((`$('Run approve learn').item.json.result||{}).reason || '?') + ')').slice(0, 190)) }}")
$nApprovedNote = Build-If 'Approved note?' @(-180, 2000) `
    "={{ (`$('Run approve learn').item.json.result||{}).ok === true && (`$('Run approve learn').item.json.result||{}).target_kind === 'note' }}" 'true' 'equals' 'boolean'
$nOfferUndo = New-TelegramInlineKeyboardSendNode 'Offer undo' -Message 'reply' -ChatIdExpr $tapChat @(40, 2000) `
    (Get-UiTextExpr $tCb 'core.orch.learn_undo_offer') `
    @( @{ Text = (Get-UiTextExpr $tCb 'core.orch.btn_undo'); Data = "={{ 'learn:undo:' + ((`$('Trigger normalize').item.json.callback_query.data || '').split(':')[2] || '') }}" } )
$nLearnNo = New-OrchPg 'Run reject learn' @(-620, 2160) `
    "SELECT agent.fn_reject_learn_candidate(`$1::jsonb) AS result;" `
    $CRED_POSTGRES ([ordered]@{ candidate_id = "((`$('Trigger normalize').item.json.callback_query.data || '').split(':')[2] || '')"; chat_id = "((`$('Trigger normalize').item.json.callback_query.from || {}).id)" })
$nAnswerLearnNo = New-TelegramAnswerCallbackNode 'Answer learn no' @(-400, 2160) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" `
    ("={{ ((`$('Run reject learn').item.json.result||{}).ok === true) ? " + "''" + ' : ' + (Get-UiTextJs $tCb 'core.orch.toast_already_done') + ' }}')
$nLearnUndo = New-OrchPg 'Run undo learn' @(-620, 2320) `
    "SELECT core.fn_remove_context_note(`$1::jsonb) AS result;" `
    $CRED_POSTGRES ([ordered]@{ candidate_id = "((`$('Trigger normalize').item.json.callback_query.data || '').split(':')[2] || '')"; chat_id = "((`$('Trigger normalize').item.json.callback_query.from || {}).id)" })
$nAnswerLearnUndo = New-TelegramAnswerCallbackNode 'Answer learn undo' @(-400, 2320) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" `
    ("={{ ((`$('Run undo learn').item.json.result||{}).ok === true) ? " + "''" + ' : ' + (Get-UiTextJs $tCb 'core.orch.toast_already_done') + ' }}')
# Unbekannte learn-Aktion: ohne Quittung dreht der Knopf, bis Telegram aufgibt.
$nAnswerLearnUnknown = New-TelegramAnswerCallbackNode 'Answer learn unknown' @(-620, 2480) `
    "={{ `$('Trigger normalize').item.json.callback_query.id }}" ('={{ ' + (Get-UiTextJs $tCb 'core.orch.toast_action_unavailable') + ' }}')

