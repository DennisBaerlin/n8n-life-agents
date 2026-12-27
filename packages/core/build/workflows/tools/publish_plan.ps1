#Requires -Version 7.6
# Dot-gesourct von build.ps1 (Helper + Script-Scope-Creds im Parent-Scope).

# --- agent.tool_publish_plan (CROSS-AGENT, HITL-Write) ----------------------
# Publiziert den Draft-Plan der Domain: Vorgaenger -> superseded, Draft -> active,
# Domänen-Plan-Doc (finance -> 'financial_planning') upserted (lazy/global, Spalte
# managed_by='agent' -> Seeder fasst die Zeile nie an), alles in einer Transaktion in
# agent.fn_advisor_publish_plan. domain ist beim Aufrufer fixer Binding-Input. Den Plan-Text setzt die DB aus den Themen
# zusammen (agent.fn_advisor_compose_plan_md); das Werkzeug nimmt keinen plan_md mehr an.
# Die Approval-Summary erklaert das WAS (Versionen aus der DB gelesen, nicht vom LLM
# gerechnet; die Zeile Aenderungen bildet die fn aus dem Themen-Unterschied, card_lines) — nie nur "Plan speichern?".
function Build-PublishPlan {
    $trig = Build-Trigger @('domain', 'plan_name', 'context_description', 'check_findings', 'check_passes', 'reminders', 'declined', 'retire', 'watch_candidates', 'accepted', 'unaccept', 'user_also_asked')

    # Read-only Pre-State: Scope des Plan-Dokuments (domaenenneutral aus core.advisors.plan_context, nicht hardcoded
    # financial_planning) + Draft-/Active-Version + Sektionszahl aus der DB (LLM rechnet nicht). Person-
    # skopiert (wie der Write fn_advisor_publish_plan): per_user-Domain -> Vorschau des Sender-Plans
    # (fn_resolve_sender(chat_id), Numerik-Guard); household -> person_id NULL.
    $readState = Build-Pg 'Read plan state' @(220, 0) @'
=WITH r AS (
  SELECT COALESCE((SELECT a.plan_context FROM core.advisors a WHERE a.domain = ($1::jsonb)->>'domain'),
                  (($1::jsonb)->>'domain') || '_planning') AS ctx,
         ($1::jsonb)->>'domain' AS dom, ($1::jsonb)->>'chat_id' AS cid
), s AS (
  SELECT r.ctx, r.dom, r.cid,
         COALESCE((SELECT cs.scope FROM core.context_scopes cs WHERE cs.context_name = r.ctx),'household') AS scope
  FROM r
), p AS (
  SELECT s.ctx, s.dom, s.scope,
         CASE WHEN s.scope = 'per_user' AND s.cid ~ '^[0-9]+$'
              THEN agent.fn_resolve_sender(s.cid::bigint) ->> 'person_id' ELSE NULL END AS pid
  FROM s
)
SELECT p.scope AS scope, d.version AS draft_version,
       (SELECT count(*)::int FROM jsonb_object_keys(d.interview_state)) AS section_count, a.version AS active_version,
       md5(d.interview_state::text) AS draft_key
FROM p
LEFT JOIN agent.advisor_plans d ON d.domain = p.dom AND d.person_id IS NOT DISTINCT FROM p.pid AND d.status = 'draft'
LEFT JOIN agent.advisor_plans a ON a.domain = p.dom AND a.person_id IS NOT DISTINCT FROM p.pid AND a.status = 'active';
'@ `
        ([ordered]@{ domain = '$(''Start'').item.json.domain'; chat_id = '$(''Start'').item.json.chat_id' })
    # Heute immer eine Zeile; bliebe sie nach einer Query-Aenderung aus, faengt 'Draft exists?' das leere Item ab.
    $readState['alwaysOutputData'] = $true

    $ifDraft = Build-If 'Draft exists?' @(440, 0) '={{ $json.draft_version != null }}' 'true' 'equals' 'boolean'

    $errNoDraft = Build-ToolError 'No draft' @(660, -200) `
        "=No draft plan exists for domain '{{ `$('Start').item.json.domain }}'. Propose the topics of at least one part with tool_propose_plan_topics; the user saves them by tapping the topic card. Publish only after that."

    $params = [ordered]@{
        domain              = '$(''Start'').item.json.domain'
        plan_name           = '$(''Start'').item.json.plan_name'
        context_description = '$(''Start'').item.json.context_description'
        check_findings      = '$(''Start'').item.json.check_findings'   # Gesamtcheck (JSON-String, leer = nicht angegeben); Pflicht und Kartenzahlen entscheidet die fn
        check_passes        = '$(''Start'').item.json.check_passes'
        reminders           = '$(''Start'').item.json.reminders'          # Plan-Durchlauf (JSON-Strings, leer = nicht angegeben): core.fn_plan_sync in derselben Transaktion
        declined            = '$(''Start'').item.json.declined'
        retire              = '$(''Start'').item.json.retire'
        watch_candidates    = '$(''Start'').item.json.watch_candidates'
        accepted            = '$(''Start'').item.json.accepted'
        unaccept            = '$(''Start'').item.json.unaccept'
        chat_id             = '$(''Start'').item.json.chat_id'   # owner_only-Backstop (fn_sender_is_member)
    }

    # Kleine Aenderung am gueltigen Plan: statt dieser Karte die offene Frage plan_change; ihr Tipp veroeffentlicht. handled false -> weiter.
    $change = Build-Pg 'Propose change' @(560, -100) '=SELECT agent.fn_advisor_propose_change($1::jsonb) AS r;' $params
    $ifAsked = Build-If 'Change asked?' @(660, -400) '={{ ($json.r || {}).handled === true }}' 'true' 'equals' 'boolean'
    $retAsked = Build-Return @(880, -500) @(
        ,@('ok', 'true', 'boolean')
        ,@('published', 'false', 'boolean')
        ,@('note', 'Not published yet: a card now asks the user whether the change applies. Answer only what else the user asked, otherwise your reply is empty.', 'string')
        ,@('final_reply', (Get-FinalReplyExpr), 'string')   # Add-AgentReplyNodes
    ) -Name 'Return asked'
    $ifChangeOk = Build-If 'Change ok?' @(880, -300) '={{ ($json.r || {}).ok === true }}' 'true' 'equals' 'boolean'
    $errChange = Build-ToolError 'Change rejected' @(1100, -300) `
        "={{ 'Not shown (' + String((`$json.r || {}).code || 'error') + '): ' + String((`$json.r || {}).reason || '') }}"

    # "DB ist das Gesetz": agent.fn_advisor_publish_plan laeuft als Probelauf vor der Karte; derselbe Param-Satz geht nach dem
    # Gate in den echten Write. Sonst lehnt die fn erst nach dem Tipp ab.
    $wg = New-FnWriteGate -Fn 'agent.fn_advisor_publish_plan' -DryPos @(660, 0) -WritePos @(1760, 0) `
        -WriteName 'Publish plan (atomic)' `
        -WriteSelect "(r->>'ok')::boolean AS ok, r->>'reason' AS reason, (r->>'plan_id')::int AS plan_id, (r->>'version')::int AS version, (r->>'superseded_plan_id')::int AS superseded_plan_id, r->>'context_name' AS context_name, (r->>'section_count')::int AS section_count, r->'sync' AS sync" `
        -Params $params

    # Strukturiertes Summary (Textkatalog): Versionen aus der DB (nie vom LLM gerechnet), Satz-Vorlagen je Fall.
    $R = "`$('Read plan state').item.json"
    # -RepeatKey: gleich bleibt der Plan der Domain (nach Abbrechen keine zweite Karte im selben Lauf).
    $summary = New-HitlSummary -Kind change -ApproveKeyExpr "'core.hitl.btn_publish'" -Pos @(1100, 0) -Title 'core.hitl.publish_plan' -LinesExpr $wg.CardLinesExpr `
        -RepeatKey "String(`$('Start').item.json.domain || '')" -ContentKey "$R.draft_key" -Lines @(
        (New-HitlLine 'core.label.version' "($R.active_version != null ? 'core.tpl.plan_version_replaces' : 'core.tpl.plan_version_first')" `
            -Kind tpl -Params @{ draft = "$R.draft_version"; active = "$R.active_version" })
        (New-HitlLine 'core.label.sections' "$R.section_count")
        (New-HitlLine 'core.label.context_doc' "($R.scope === 'per_user' ? 'core.tpl.plan_doc_personal' : 'core.tpl.plan_doc_shared')" `
            -Kind tpl -Params @{ name = (Get-PlanNameValue "`$('Start').item.json.domain") })
    )

    $reqApproval = Build-CallWorkflow 'Request Approval' @(1320, 0) $GateId 'agent.tool_human_approval' `
        ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })

    $ifApproved = Build-If 'Approved?' @(1540, 0) '={{ $json.approved }}' 'true' 'equals' 'boolean'

    $retCancelled = Build-ToolCancelled 'Return cancelled' @(1760, 200) 'the publish_plan action' -AdjustAsks

    $ifOk = Build-If 'Write ok?' @(1980, 0) '={{ $json.ok }}' 'true' 'equals' 'boolean'

    $errWrite = Build-ToolError 'Publish rejected' @(2200, 200) "={{ `$('Publish plan (atomic)').item.json.reason }}"

    # Return liest die Post-State-Felder explizit aus dem Publish-Node.
    $ret = Build-Return @(3520, 0) @(
        ,@('ok','true','boolean')
        ,@('plan_id', "={{ `$('Publish plan (atomic)').item.json.plan_id }}", 'number')
        ,@('version', "={{ `$('Publish plan (atomic)').item.json.version }}", 'number')
        ,@('superseded_plan_id', "={{ `$('Publish plan (atomic)').item.json.superseded_plan_id || 0 }}", 'number')
        ,@('context_name', "={{ `$('Publish plan (atomic)').item.json.context_name }}", 'string')
        ,@('section_count', "={{ `$('Publish plan (atomic)').item.json.section_count }}", 'number')
        ,@('sync', "={{ `$('Publish plan (atomic)').item.json.sync || null }}", 'object')
    )

    $sticky = Build-Sticky 'Doc Publish Plan' @(120, -340) `
        'HITL + agent.fn_advisor_publish_plan (atomar, 3 Schritte)' `
        'KLEINE ÄNDERUNG zuerst: Propose change (agent.fn_advisor_propose_change) legt bei einer kleinen Änderung am gültigen Plan statt dieser Karte die offene Frage „Soll ich deinen Plan so ändern?“ an (Return asked, der Tipp veröffentlicht); eine Ablehnung geht als Change rejected an den Berater, sonst weiter wie folgt. Cross-agent (domain = fixer Binding-Input). Dry run = dieselbe fn VOR der Karte, immer zurückgerollt (core.fn_dry_run): ok:false -> Dry run rejected, KEINE Karte, reason an den Berater; der echte Write prüft erneut. fn_advisor_publish_plan in EINER Transaktion: (1) bisheriger active-Plan -> superseded (Versions-Audit, nie gelöscht), (2) Draft -> active + plan_md persistiert (den Text setzt die DB aus den Themen zusammen, agent.fn_advisor_compose_plan_md; das Modell schickt keinen Plan-Text, ein langer Plan sprengte sonst die Antwortgrenze des Modells), (3) Domänen-Plan-Doc upserted (Context-Name aus core.advisors.plan_context der Domäne; content = zusammengesetztes plan_md + der UNVERÄNDERTE gespeicherte "## Gelernt"-Block [system-verwaltet, core.fn_split_learned_block]; lazy, agent_name=NULL, Spalte managed_by=agent -> der Seeder fasst es nie an; löschgeschützt via core.protected_contexts). P0c PERSON-SCOPE: Plan-Schlüssel (domain, person_id); household (finance) -> person_id NULL, Doc am Basis-Namen; per_user (career) -> person_id = Sender (own_user_only) aus chat_id, Doc suffigiert <base>__<pid>. Read plan state (read-only) ist domänenneutral + person-skopiert (Vorschau = der Write). Ein aktiver Plan pro (Domain, Person) = Partial-UNIQUE NULLS NOT DISTINCT (DB-Gesetz). Multi-Person-Fächerung = P2. KARTE: zeigt den Plannamen aus dem Textkatalog (<domain>.plan.name) statt des Kontextnamens. GESAMTCHECK: check_findings ({text, outcome resolved|deferred|accepted} je Fund, [] = keine Funde) + check_passes gehen in die fn; ist core.config <paket>.advisor.final_check_required = true (finance), lehnt schon der Probelauf ohne Gesamtcheck oder mit einem Fund ohne outcome ab. Die fn speichert beides an der Version und liefert die Kartenzeilen (card_lines): zuerst Änderungen (Themen neu/geändert/entfällt gegen den aktiven Plan, agent.fn_advisor_plan_changes; dieselbe Zeile wird als Änderungs-Zusammenfassung gespeichert), dann Gesamtcheck mit den von der DB gezählten Punkten, Durchgängen, geklärt und bewusst offen, darunter jeder nicht geklärte Fund einzeln. SENDET NICHTS MEHR: Wächter-Angebot, Erwachsene informieren und Übergabe-Liste kommen aus der geführten Abfolge (core.sub_plan_rollout_next), immer nur eine Nachricht zur Zeit. PLAN-DURCHLAUF: reminders, declined, retire, watch_candidates, accepted, unaccept (Empfehlungen der täglichen Prüfung bewusst so lassen bzw. wieder melden) gehen in dieselbe fn (core.fn_plan_sync vor Schritt 1, eine Transaktion); ihre Zeilen stehen in den card_lines, eine Karte für alles; reminders ist Pflicht, wenn das Paket advisor.plan_sync_required setzt. WIEDERHOL-SPERRE: repeat_key = Domain, nach Abbrechen kommt im selben Lauf keine zweite Karte.' 320 540

    $nodes = @($trig, $readState, $ifDraft, $errNoDraft, $change, $ifAsked, $retAsked, $ifChangeOk, $errChange) + $wg.Nodes + @($summary, $reqApproval, $ifApproved, $retCancelled, $ifOk, $errWrite, $ret, $sticky)
    $conns = [ordered]@{
        'Start'                  = @{ main = @( ,@( E 'Read plan state' ) ) }
        'Read plan state'        = @{ main = @( ,@( E 'Draft exists?' ) ) }
        'Draft exists?'          = @{ main = @(
            @( E 'Propose change' ),
            @( E 'No draft' )
        ) }
        'Propose change'         = @{ main = @( ,@( E 'Change asked?' ) ) }
        'Change asked?'          = @{ main = @( @( E 'Return asked' ), @( E 'Change ok?' ) ) }
        'Change ok?'             = @{ main = @( @( E 'Dry run' ), @( E 'Change rejected' ) ) }
        'Dry run'                = @{ main = @( ,@( E 'Dry run ok?' ) ) }
        'Dry run ok?'            = @{ main = @(
            @( E 'Build Approval Summary' ),
            @( E 'Dry run rejected' )
        ) }
        'Build Approval Summary' = @{ main = @( ,@( E 'Request Approval' ) ) }
        'Request Approval'       = @{ main = @( ,@( E 'Approved?' ) ) }
        'Approved?'              = @{ main = @(
            @( E 'Publish plan (atomic)' ),
            @( E 'Return cancelled' )
        ) }
        'Publish plan (atomic)'  = @{ main = @( ,@( E 'Write ok?' ) ) }
        'Write ok?'              = @{ main = @(
            @( E 'Return' ),               # [true] ok -> Rueckgabe; die Schritte danach sendet die gefuehrte Abfolge
            @( E 'Publish rejected' )      # [false] {ok:false} -> Tool-Error
        ) }
    }
    return Build-Workflow 'agent.tool_publish_plan' $nodes $conns @{ Internal = $true }   # intern (Infra/Agent): keine Nutzer-Capability -> kein Katalog-Eintrag
}
