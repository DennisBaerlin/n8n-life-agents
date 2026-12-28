#Requires -Version 7.6
# Definition agent.advisor.cron_review -> Build-CronAdvisorReview. Dot-gesourct von build.ps1.
# Rueckblick auf jeden Plan (schedule.plan_review): je Berater und Person (core.fn_advisor_scopes) der volle Digest, ohne Ton und ohne Merker.
# Liest ueber core.fn_advisor_review_read: ein Rueckblick setzt nie Merker, sonst kaemen die Punkte nie als Hinweis der Morgen-Nachricht
# (core.fn_advisor_hint_due). Eine Domaene mit eigenem Schalter (own_review_cron) hat keinen Digest.
# Generisch: der Ablauf rendert die paket-gelieferte Struktur digest.lines in Owner-Sprache, das LLM formuliert nur um.
function Build-CronAdvisorReview {
    $trig = Build-ScheduleTrigger @(-1100, 0) -ScheduleKey 'plan_review'
    $gate = Build-Pg 'Cron enabled?' @(-880, 0) `
        "=SELECT core.fn_package_active('core') AND COALESCE(core.fn_config_get('core','cron_enable','plan_review') = 'true', false) AS enabled" `
        $null
    $ifEnabled = Build-If 'Cron on?' @(-660, 0) '={{ $json.enabled }}' 'true' 'equals' 'boolean'
    $off = Build-NoOp 'Disabled' @(-440, 200)

    # jsonb als ::text: der Pg-Knoten liefert jsonb sonst je nach Version als Objekt oder Text
    $keys = Get-UiKeysSql (@('core.advisor.footer_off_report', 'core.advisor.btn_off_report') + $script:UiRenderKeys)
    $evalSql = @"
=WITH ev AS MATERIALIZED (
  SELECT a.domain, s.person_id, s.person_name, core.fn_advisor_review_read(a.domain, s.person_id, '{}'::jsonb) AS r
  FROM core.advisors a CROSS JOIN LATERAL core.fn_advisor_scopes(a.domain) s WHERE NOT a.own_review_cron
),
agg AS (
  SELECT COALESCE(
           jsonb_agg(jsonb_build_object('domain', domain, 'person_id', person_id, 'lines', r->'digest'->'lines',
                                        'text', r->'digest'->>'text',
                                        'person_name', person_name)
                     ORDER BY domain, person_id NULLS FIRST),
           '[]'::jsonb) AS digests
  FROM ev
)
SELECT agg.digests::text AS digests,
       core.fn_ui_texts_for(jsonb_build_object('keys', to_jsonb($keys), 'doc', agg.digests))::text AS ui
FROM agg;
"@
    $evaluate = Build-Pg 'Evaluate advisors' @(-440, 0) $evalSql $null

    $buildJs = (Get-UiRenderLibJs) + @'
const digests = JSON.parse($input.first().json.digests || '[]');
const ui = JSON.parse($input.first().json.ui || '{}');
const U = uiRender(ui);
const chrome = { footer: U.t('core.advisor.footer_off_report'), btn_off: U.t('core.advisor.btn_off_report'),
  language_label: ui.language_label || 'en' };
// lines = Struktur der Paket-Review-fn (Textkatalog Phase C); text nur noch Rueckfall fuer aeltere Pakete
const parts = (Array.isArray(digests) ? digests : [])
  .map(d => { const b = (d && Array.isArray(d.lines)) ? U.lines(d.lines).trim() : (d && d.text ? String(d.text).trim() : '');
              // Roter Faden: per_user-Digests (career) tragen den Vornamen der Person als Kopfzeile.
              return (b && d && d.person_name) ? (d.person_name + ':\n' + b) : b; })
  .filter(Boolean);
if (parts.length === 0) { return [{ json: Object.assign({ det_text: '', report: false }, chrome) }]; }
return [{ json: Object.assign({ det_text: parts.join('\n\n----------\n\n'), report: true }, chrome) }];
'@
    $build = [ordered]@{
        parameters = [ordered]@{ jsCode = $buildJs }
        type = 'n8n-nodes-base.code'; typeVersion = 2; position = @(-220, 0)
        id = (New-Id); name = 'Build message'
    }
    $ifReport = Build-If 'Anything to report?' @(0, 0) '={{ $json.report }}' 'true' 'equals' 'boolean'
    $quiet = Build-NoOp 'Quiet run' @(180, 200)

    $tail = New-AdvisorPhrasingTail -ConfigPackage 'core' -ConfigKey 'advisor_review' -Effort low `
        -PromptLead 'Rewrite the following periodic advisor check-in as a short, friendly Telegram message, written in the language {language}. PLAIN TEXT only (no markdown, no asterisks). Keep EVERY number, amount and date EXACTLY as written (do not reformat them) and keep every warning or hint sentence. Maximum 16 lines. Text:\n\n'

    # Text escapt der Helper: ein ungepaartes _ oder * des Modells liesse das Senden scheitern
    $send = New-TelegramInlineKeyboardSendNode 'Send review' -Message 'plan_review' @(620, 0) `
        "={{ `$json.message + '\n\n' + `$('Build message').first().json.footer }}" `
        @( @{ Text = "={{ `$('Build message').first().json.btn_off }}"; Data = 'cron_off:plan_review' } ) -DisableNotification $true

    $sticky = Build-Sticky 'Überblick' @(-1140, -360) `
        'agent.advisor.cron_review — Rückblick auf jeden Plan (LLM nur Formulierung)' `
        'Schedule (schedule.plan_review, empfohlen einmal im Quartal) -> Cron enabled? (cron_enable.plan_review, ab Werk aus, der Knopf nach dem Veröffentlichen eines Plans schaltet ihn ein) -> Load model config (model.advisor_review bei jedem Lauf) -> Evaluate advisors (core.fn_advisor_review_read je Berater und Person, setzt nie Merker; Texte in der Sprache des Owners) -> Build message (digest.lines der Pakete; ohne Zeile: Quiet run) -> Phrase (formuliert um, jede Zahl wörtlich; Fehler: der feste Text) -> Choose text -> Send review (ohne Ton, ohne Tagesbudget, Knopf cron_off:plan_review). Was am Plan auffällt, meldet nicht dieser Ablauf, sondern die Morgen-Nachricht (core.fn_advisor_hint_due).' 340 760

    $nodes = @($trig, $gate, $ifEnabled, $off, $tail.LoadNode, $evaluate, $build, $ifReport, $quiet) + @($tail.Nodes) + @($send, $sticky)
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @( @( E 'Load model config' ), @( E 'Disabled' ) ) }
        'Load model config'           = @{ main = @( ,@( E 'Evaluate advisors' ) ) }
        'Evaluate advisors'           = @{ main = @( ,@( E 'Build message' ) ) }
        'Build message'               = @{ main = @( ,@( E 'Anything to report?' ) ) }
        'Anything to report?'         = @{ main = @( @( E 'Phrase message' ), @( E 'Quiet run' ) ) }
        'Choose text'                 = @{ main = @( ,@( E 'Send review' ) ) }
    }
    foreach ($k in $tail.Connections.Keys) { $conns[$k] = $tail.Connections[$k] }
    return Build-Workflow 'agent.advisor.cron_review' $nodes $conns
}
