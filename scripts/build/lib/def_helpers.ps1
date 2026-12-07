#Requires -Version 7.6
# Bausteine für wiederkehrende Knoten-Gruppen der Workflow-Defs (Code-Knoten, Cron-Gate, Person-Gate, Resolve-Gate,
# Karten-Schluss). Dot-gesourct von build_helpers.ps1; nutzt dessen Build-*-Helper erst zur Aufrufzeit.

# Code-Knoten (n8n-nodes-base.code, typeVersion 2). -Mode leer = der Knoten trägt kein mode-Feld (n8n-Default
# runOnceForAllItems); gesetzt steht es hinter jsCode, mit -ModeFirst davor. Die Schlüssel-Reihenfolge ist Teil der
# gebauten Datei, deshalb sind beide Reihenfolgen wählbar. Neue Knoten: -Mode setzen, ohne -ModeFirst. Falle: runOnceForEachItem gibt { json: {...} } zurück, nie ein Array (workflow_lint).
# Retry-Felder hängt der Aufrufer selbst an ($n['retryOnFail'] = $true; ...), sie stehen dann hinter onError.
function New-CodeNode {
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][int[]]$Pos, [Parameter(Mandatory)][string]$Js,
          [ValidateSet('', 'runOnceForAllItems', 'runOnceForEachItem')][string]$Mode = '',
          [switch]$ModeFirst, [string]$OnError = '')
    if ($ModeFirst -and -not $Mode) { throw "New-CodeNode '$Name': -ModeFirst braucht -Mode." }
    $p = [ordered]@{}
    if ($ModeFirst) { $p['mode'] = $Mode }
    $p['jsCode'] = $Js
    if ($Mode -and -not $ModeFirst) { $p['mode'] = $Mode }
    $node = [ordered]@{
        parameters = $p
        type = 'n8n-nodes-base.code'
        typeVersion = 2
        position = $Pos
        id = (New-Id)
        name = $Name
    }
    if ($OnError) { $node['onError'] = $OnError }
    return $node
}

# Eingangs-Tor eines Paket-Crons (packages/CLAUDE.md *Agent-Eingang*: fail-closed): 'Cron enabled?' (Paket aktiv AND
# cron_enable.<CronKey>, fehlende Zeile = false) -> 'Cron on?' -> true: -OnEnabled | false: 'Disabled' (No-op).
# Liefert @{ Nodes; Connections }; Connections = Zeitplan-Knoten 'Schedule (cron from config)' (Build-ScheduleTrigger)
# -> Tor -> If in dieser Reihenfolge, der Aufrufer setzt sie an den Anfang seiner Kanten
# ($conns = $cg.Connections + [ordered]@{ ... }). Credential = $CRED_POSTGRES des Aufrufers.
# -AsExpression stellt der Query das '=' voran (ohne Wirkung auf den Lauf, aber Teil der gebauten Datei).
function New-CronGate {
    param(
        [Parameter(Mandatory)][string]$Package,
        [Parameter(Mandatory)][string]$CronKey,
        [Parameter(Mandatory)][string]$OnEnabled,
        [Parameter(Mandatory)][int[]]$GatePos,
        [Parameter(Mandatory)][int[]]$IfPos,
        [Parameter(Mandatory)][int[]]$OffPos,
        [switch]$AsExpression
    )
    if ($CronKey -cnotmatch '^[a-z][a-z0-9_]*$') { throw "New-CronGate: CronKey '$CronKey' muss ^[a-z][a-z0-9_]*`$ sein" }
    $query = "SELECT core.fn_package_active('$Package') AND COALESCE(core.fn_config_get('$Package','cron_enable','$CronKey') = 'true', false) AS enabled"
    if ($AsExpression) { $query = '=' + $query }
    $gate = Build-Pg 'Cron enabled?' $GatePos $query
    $if = Build-If 'Cron on?' $IfPos "={{ `$json.enabled }}" 'true' 'equals' 'boolean'
    $off = Build-NoOp 'Disabled' $OffPos
    $conns = [ordered]@{
        'Schedule (cron from config)' = @{ main = @( ,@( E 'Cron enabled?' ) ) }
        'Cron enabled?'               = @{ main = @( ,@( E 'Cron on?' ) ) }
        'Cron on?'                    = @{ main = @(
            @( E $OnEnabled ),
            @( E 'Disabled' )
        ) }
    }
    @{ Nodes = @($gate, $if, $off); Connections = $conns }
}

# Optionales Personen-Feld eines Write-Tools: 'Resolve Person' (Build-ResolvePerson) + 'Person invalid?' (Feld gesetzt
# und nicht genau ein Treffer; 220 rechts vom Resolve) + 'Person unresolved' (Tool-Fehler mit Trefferzahl und Kandidaten).
# -Label = Rolle im Fehlertext ('owner person', 'borrower'), -Hint = Schluss-Satz an das Modell. Leeres Feld läuft durch
# (Haushalt/unverändert). Verdrahtung beim Aufrufer: Resolve -> If; If [0] -> Err, [1] -> weiter. Liefert @{ Resolve; If; Err }.
function New-PersonGate {
    param([Parameter(Mandatory)][string]$Field, [Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)][string]$Hint,
          [Parameter(Mandatory)][int[]]$Pos, [Parameter(Mandatory)][int[]]$ErrPos)
    @{
        Resolve = Build-ResolvePerson 'Resolve Person' $Pos $Field
        If      = Build-If 'Person invalid?' @(($Pos[0] + 220), $Pos[1]) `
            "={{ !!`$('Start').item.json.$Field && `$('Resolve Person').item.json.hit_count !== 1 }}" 'true' 'equals' 'boolean'
        Err     = Build-ToolError 'Person unresolved' $ErrPos `
            "=The $Label '{{ `$('Start').item.json.$Field }}' could not be uniquely resolved ({{ `$('Resolve Person').item.json.hit_count }} match(es)). Candidates: {{ JSON.stringify(`$('Resolve Person').item.json.candidates) }}. $Hint"
    }
}

# Eindeutigkeits-Prüfung hinter einem Resolve-Knoten (fn_resolve_* -> hit_count, candidates): '<Entity> unique?'
# (hit_count = 1) + '<Entity> ambiguous' (Tool-Fehler mit Trefferzahl und Kandidaten). Den Resolve-Knoten baut der
# Aufrufer (die Queries unterscheiden sich je fn); -ResolveName ist sein Name, -Field das Start-Feld mit dem gesuchten
# Namen, -Label der Satzanfang ('Depot', 'The contact'), -Hint der Schluss-Satz. Falle: das If liest $json, muss also
# direkt hinter dem Resolve hängen. Verdrahtung beim Aufrufer: Resolve -> If; If [0] -> weiter, [1] -> Err.
# Liefert @{ If; Err }.
function New-ResolveGate {
    param([Parameter(Mandatory)][string]$Entity, [Parameter(Mandatory)][string]$ResolveName,
          [Parameter(Mandatory)][string]$Label, [Parameter(Mandatory)][string]$Field, [Parameter(Mandatory)][string]$Hint,
          [Parameter(Mandatory)][int[]]$IfPos, [Parameter(Mandatory)][int[]]$ErrPos)
    @{
        If  = Build-If "$Entity unique?" $IfPos "={{ `$json.hit_count }}" '1'
        Err = Build-ToolError "$Entity ambiguous" $ErrPos `
            "=$Label '{{ `$('Start').item.json.$Field }}' resolves to {{ `$('$ResolveName').item.json.hit_count }} matches. Candidates: {{ JSON.stringify(`$('$ResolveName').item.json.candidates) }}. $Hint"
    }
}

# Karten-Schluss eines Write-Tools um den echten Write herum: 'Request Approval' (Karte aus 'Build Approval Summary' an
# agent.tool_human_approval) + 'Approved?' (220 rechts) + 'Write ok?' (660 rechts, liest $json des Write-Knotens) +
# <RejectName> (Tool-Fehler mit reason des Writes; korrigierbare Ablehnung). Nicht enthalten, weil je Tool verschieden:
# Karte (New-HitlSummary), Write-Knoten (New-FnWriteGate), Abbruch-Zweig (Build-ToolCancelled / New-HandoffCancelBranch),
# Return. Verdrahtung beim Aufrufer: Summary -> Request -> Approved?; Approved? [0] -> Write, [1] -> Abbruch;
# Write -> WriteOk; WriteOk [0] -> Return, [1] -> Reject. Liefert @{ Request; Approved; WriteOk; Reject }.
# Setzt $gateId des Aufrufers (Script-Scope) und einen Start-Knoten namens 'Start' voraus.
function New-ApprovalTail {
    param([Parameter(Mandatory)][string]$WriteName, [Parameter(Mandatory)][int[]]$Pos,
          [Parameter(Mandatory)][string]$RejectName, [Parameter(Mandatory)][int[]]$RejectPos)
    @{
        Request  = Build-CallWorkflow 'Request Approval' $Pos $gateId 'agent.tool_human_approval' `
            ([ordered]@{ summary = "={{ `$('Build Approval Summary').item.json.summary }}"; chat_id = "={{ `$('Start').item.json.chat_id }}" })
        Approved = Build-If 'Approved?' @(($Pos[0] + 220), $Pos[1]) "={{ `$json.approved }}" 'true' 'equals' 'boolean'
        WriteOk  = Build-If 'Write ok?' @(($Pos[0] + 660), $Pos[1]) "={{ `$json.ok }}" 'true' 'equals' 'boolean'
        Reject   = Build-ToolError $RejectName $RejectPos "={{ `$('$WriteName').item.json.reason }}"
    }
}
