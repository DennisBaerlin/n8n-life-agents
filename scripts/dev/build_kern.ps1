#Requires -Version 7.6
# build_kern.ps1 -- erzeugt die generierten Quellen des Dienstes provisioning/kern (Laufzeit ohne n8n) aus den gebauten Abläufen:
#   src/gen/hitl_compose.gen.mjs      Karten-Renderer des Bestätigungs-Gates (Knoten 'Compose messages' in agent.tool_human_approval)
#   src/gen/agents/<agent>.gen.mjs    je Agent eines Pakets aus $KernPackages: Einstellungen,
#                                     Lese-Abfragen, Prompt-Zusammenbau, Werkzeuge (Beschreibung, Felder, Eingaben) und die
#                                     Abläufe der Werkzeuge samt ihrer Unter-Abläufe als Graph
# So nutzen n8n und Kern dieselben Texte, Abfragen und Karten; eine zweite Fassung von Hand liefe auseinander.
# n8n-Ausdrücke ={{ ... }} werden zu Funktionen ($, $fromAI, $json, $now, $workflow) => (...); die Werte stellt der Kern (src/n8n_shim.mjs).
# Nach jedem build.ps1, der einen dieser Abläufe ändert, neu laufen lassen und die Dateien mit-committen.
#   .\scripts\dev\build_kern.ps1            neu erzeugen
#   .\scripts\dev\build_kern.ps1 -Verify    nur vergleichen (auch provisioning/kern/test/gen.test.mjs prüft das)
# Voraussetzung: gebaute Abläufe unter packages/*/workflows. Exit-Code 0 = ok, 1 = Abweichung (Verify) oder Fehler.
param([switch]$Verify)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

$RepoRoot = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
$Utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$GenDir = Join-Path $RepoRoot 'provisioning/kern/src/gen'
$Outputs = [ordered]@{}   # relativer Pfad unter src/gen -> Inhalt
$FN = '($, $fromAI, $json, $now, $workflow)'

function Read-Workflow([string]$Name) {
    $hit = @(Get-ChildItem (Join-Path $RepoRoot 'packages') -Directory | ForEach-Object {
            Get-ChildItem (Join-Path $_.FullName 'workflows') -Filter "*-$Name.json" -ErrorAction Ignore })
    if ($hit.Count -ne 1) { throw "erwartet genau einen gebauten Ablauf $Name, gefunden: $($hit.Count)" }
    [System.IO.File]::ReadAllText($hit[0].FullName, $Utf8NoBom) | ConvertFrom-Json -Depth 64
}
function ConvertTo-Js($Value) { ConvertTo-Json -InputObject $Value -Compress -Depth 16 }
# Reiner Ausdruck ={{ ... }} -> sein JavaScript; sonst $null.
function Get-Expr([string]$Value) { if ($Value -match '^=\{\{([\s\S]*)\}\}$') { $Matches[1].Trim() } else { $null } }
# Wert eines Knoten-Parameters als JavaScript: Ausdruck -> Funktion, =Text -> Text ohne '=', sonst wörtlich.
function ConvertTo-JsValue($Value) {
    if ($Value -isnot [string]) { return ConvertTo-Js $Value }
    $expr = Get-Expr $Value
    if ($null -ne $expr) { return "$FN => ($expr)" }
    if ($Value.StartsWith('=')) {
        if (-not $Value.Contains('{{')) { return ConvertTo-Js $Value.Substring(1) }
        # Text mit eingebetteten Ausdrücken: n8n setzt jeden Ausdruck als Text ein.
        $pieces = [regex]::Split($Value.Substring(1), '\{\{([\s\S]*?)\}\}')
        $js = for ($i = 0; $i -lt $pieces.Count; $i++) { if ($i % 2) { "String($($pieces[$i].Trim()))" } else { ConvertTo-Js $pieces[$i] } }
        return "$FN => ($($js -join ' + '))"
    }
    ConvertTo-Js $Value
}
# Rolle der Datenbank-Sitzung aus dem Credential-Platzhalter: __CRED_POSTGRES_CAREER_RO__ -> career_ro, Haupt-Zugang -> null.
function Get-PgRole($Node) {
    $id = [string]$Node.credentials.postgres.id
    if ($id -match '^__CRED_POSTGRES_(\w+?)__$' -and $Matches[1] -ne 'WRITE') { return $Matches[1].ToLowerInvariant() }
    $null
}
function Get-PgNodeJs($Node) {
    $rep = $Node.parameters.options.queryReplacement
    '{ query: ' + (ConvertTo-JsValue $Node.parameters.query) + ', params: ' + ($rep ? (ConvertTo-JsValue $rep) : 'null') +
        ', role: ' + (ConvertTo-Js (Get-PgRole $Node)) + ', failOpen: ' + (ConvertTo-Js ($Node.onError -eq 'continueRegularOutput')) +
        ', tries: ' + ($Node.retryOnFail ? [int]$Node.maxTries : 1) + ' }'
}
# Felder, die das Modell liefert: alle $fromAI(name, beschreibung, typ[, standard]) eines Knotens; ohne Standard = Pflicht.
function Get-AiFields($Node) {
    $text = ConvertTo-Json -InputObject $Node.parameters -Depth 32
    $text = $text -replace '\\u0027', "'"
    $seen = [ordered]@{}
    foreach ($m in [regex]::Matches($text, "\`$fromAI\('([^']+)',\s*'([^']*)',\s*'([^']+)'(\s*,)?")) {
        $name = $m.Groups[1].Value
        if ($seen.Contains($name)) { continue }
        $type = switch ($m.Groups[3].Value) { 'bool' { 'boolean' } default { $_ } }
        $seen[$name] = [ordered]@{ name = $name; description = $m.Groups[2].Value; type = $type; required = -not $m.Groups[4].Success }
    }
    @($seen.Values)
}

# --- Karten-Renderer ---------------------------------------------------------------------------------------------------
$gate = Read-Workflow 'agent.tool_human_approval'
$compose = @($gate.nodes | Where-Object { $_.name -eq 'Compose messages' })
if ($compose.Count -ne 1 -or -not $compose[0].parameters.jsCode) { throw "Knoten 'Compose messages' mit jsCode fehlt in agent.tool_human_approval" }
$Outputs['hitl_compose.gen.mjs'] = (@(
        '// GENERIERT von scripts/dev/build_kern.ps1 aus dem Knoten Compose messages des Ablaufs agent.tool_human_approval.'
        '// Nie von Hand ändern: Quelle ist Get-HitlComposeJs (scripts/build/lib/hitl.ps1).'
        '// $ ist der Knoten-Zugriff von n8n; der Kern reicht einen Ersatz herein (src/hitl.mjs).'
        'export function composeMessages($) {'
    ) -join "`n") + "`n" + ($compose[0].parameters.jsCode -replace "`r`n", "`n") + "`n}`n"

# --- Agenten -----------------------------------------------------------------------------------------------------------
$loadContext = @((Read-Workflow 'agent.tool_load_context').nodes | Where-Object { $_.type -eq 'n8n-nodes-base.postgres' })
if ($loadContext.Count -ne 1) { throw 'agent.tool_load_context: erwartet genau einen Postgres-Knoten' }

# Ablauf als Graph für src/flow.mjs: je Knoten Art und Inhalt, je Knoten die Folge-Knoten je Ausgang. Übersetzt werden
# Start, Postgres, Set, If und Switch (je Regel eine Bedingung), Code, Unter-Ablauf, HTTP, Telegram (Senden, Datei holen), LLM-Kette und NoOp;
# jede andere Knoten-Art wird 'custom' und braucht im Kern einen Schritt von Hand (src/tools/index.mjs, Test "Vollständigkeit").
function Get-GraphJs($Workflow) {
    $common = { param($n) ', failOpen: ' + (ConvertTo-Js ($n.onError -eq 'continueRegularOutput')) + ', tries: ' + ($n.retryOnFail ? [int]$n.maxTries : 1) }
    $nodes = foreach ($n in @($Workflow.nodes | Where-Object { $_.type -notmatch '\.(stickyNote|lmChatAnthropic|modelSelector)$' })) {
        $p = $n.parameters
        $body = switch -Regex ($n.type) {
            '\.executeWorkflowTrigger$' { "{ type: 'start' }"; break }
            '^n8n-nodes-base\.noOp$' { "{ type: 'noop' }"; break }
            '^n8n-nodes-base\.postgres$' { (Get-PgNodeJs $n) -replace '^\{ ', "{ type: 'pg', "; break }
            '^n8n-nodes-base\.set$' {
                $fields = foreach ($a in $p.assignments.assignments) { '[' + (ConvertTo-Js $a.name) + ', ' + (ConvertTo-Js $a.type) + ', ' + (ConvertTo-JsValue $a.value) + ']' }
                "{ type: 'set', fields: [" + ($fields -join ', ') + '] }'; break
            }
            '^n8n-nodes-base\.if$' {
                $c = @($p.conditions.conditions)
                if ($c.Count -ne 1) { "{ type: 'custom', kind: 'if' }" }
                else { "{ type: 'if', left: " + (ConvertTo-JsValue $c[0].leftValue) + ', op: ' + (ConvertTo-Js $c[0].operator.operation) + ', right: ' + (ConvertTo-JsValue $c[0].rightValue) + ' }' }
                break
            }
            '^n8n-nodes-base\.switch$' {
                $rules = @($p.rules.values)
                # Ohne Übersetzung: Regel mit mehreren Bedingungen, Rückfall auf einen nummerierten Ausgang, mehrere Treffer zugleich.
                if (@($rules | Where-Object { @($_.conditions.conditions).Count -ne 1 }).Count -or $p.options.allMatchingOutputs -or
                    ($p.options.fallbackOutput -and $p.options.fallbackOutput -notin @('extra', 'none'))) { "{ type: 'custom', kind: 'switch' }"; break }
                $js = foreach ($r in $rules) { $c = $r.conditions.conditions[0]; '{ left: ' + (ConvertTo-JsValue $c.leftValue) + ', op: ' + (ConvertTo-Js $c.operator.operation) + ', right: ' + (ConvertTo-JsValue $c.rightValue) + ' }' }
                "{ type: 'switch', rules: [" + ($js -join ', ') + '], fallback: ' + (ConvertTo-Js ($p.options.fallbackOutput -eq 'extra')) + ' }'; break
            }
            '^n8n-nodes-base\.code$' {
                $mode = $p.mode -eq 'runOnceForEachItem' ? 'each' : 'all'
                "{ type: 'code', mode: '$mode', run: async function (`$, `$json, `$input, items, `$now) {`n" + ($p.jsCode -replace "`r`n", "`n") + "`n} }"; break
            }
            '^n8n-nodes-base\.executeWorkflow$' {
                $inputs = foreach ($prop in $p.workflowInputs.value.PSObject.Properties) { (ConvertTo-Js $prop.Name) + ': ' + (ConvertTo-JsValue $prop.Value) }
                # Ziel als Ausdruck (Werkzeug-Verteiler): der Kern löst die n8n-ID über workflowIds der Agent-Definition auf.
                $target = $p.workflowId.cachedResultName ? (ConvertTo-Js ([string]$p.workflowId.cachedResultName)) : (ConvertTo-JsValue $p.workflowId.value)
                "{ type: 'call', workflow: " + $target + ', inputs: { ' + ($inputs -join ', ') + ' }, wait: ' +
                    (ConvertTo-Js ($p.options.waitForSubWorkflow -ne $false)) + (& $common $n) + ' }'; break
            }
            '^n8n-nodes-base\.httpRequest$' {
                $headers = foreach ($h in @($p.headerParameters.parameters | Where-Object { $null -ne $_ })) { '[' + (ConvertTo-Js $h.name) + ', ' + (ConvertTo-JsValue $h.value) + ']' }
                $query = foreach ($q in @($p.queryParameters.parameters | Where-Object { $null -ne $_ })) { '[' + (ConvertTo-Js $q.name) + ', ' + (ConvertTo-JsValue $q.value) + ']' }
                $resp = $p.options.response.response
                # credentialId = Platzhalter der n8n-Credential; den Kopf dazu stellt der Kern (credentials im Dienst-Start).
                $credId = $p.genericAuthType ? [string]$n.credentials.($p.genericAuthType).id : $null
                "{ type: 'http', method: " + (ConvertTo-Js ([string]($p.method ?? 'GET'))) + ', url: ' + (ConvertTo-JsValue $p.url) + ', headers: [' + ($headers -join ', ') + '], query: [' + ($query -join ', ') +
                    '], full: ' + (ConvertTo-Js ($resp.fullResponse -eq $true)) + ', neverError: ' + (ConvertTo-Js ($resp.neverError -eq $true)) + ', format: ' + (ConvertTo-Js $resp.responseFormat) +
                    ', credentialId: ' + (ConvertTo-Js $credId) + ', body: ' +
                    ($p.jsonBody ? (ConvertTo-JsValue $p.jsonBody) : 'null') + ', credential: ' + (ConvertTo-Js $p.nodeCredentialType) + ', timeout: ' + (ConvertTo-Js $p.options.timeout) + (& $common $n) + ' }'; break
            }
            '^n8n-nodes-base\.telegram$' {
                if ($p.resource -eq 'file') { "{ type: 'tgFile', fileId: " + (ConvertTo-JsValue $p.fileId) + (& $common $n) + ' }'; break }
                if (($p.operation -and $p.operation -ne 'sendMessage') -or ($p.resource -and $p.resource -ne 'message')) { "{ type: 'custom', kind: 'telegram' }"; break }
                $rows = foreach ($r in @($p.inlineKeyboard.rows | Where-Object { $null -ne $_ })) {
                    '[' + ((@($r.row.buttons) | ForEach-Object { '{ text: ' + (ConvertTo-JsValue $_.text) + ', data: ' + (ConvertTo-JsValue $_.additionalFields.callback_data) + ' }' }) -join ', ') + ']'
                }
                # markdown: n8n sendet ohne eigene Angabe als Markdown, die Texte sind dafür maskiert; der Kern sendet dieselbe Form.
                "{ type: 'tgSend', chatId: " + (ConvertTo-JsValue $p.chatId) + ', text: ' + (ConvertTo-JsValue $p.text) + ', buttons: [' + ($rows -join ', ') + '], parseMode: ' +
                    (ConvertTo-Js ($p.additionalFields.parse_mode ?? 'Markdown')) + (& $common $n) + ' }'; break
            }
            '\.chainLlm$' {
                $selector = @($Workflow.nodes | Where-Object { $sel = $_; $_.type -match '\.modelSelector$' -and
                        @($Workflow.connections.($sel.name).ai_languageModel | ForEach-Object { $_ } | Where-Object { $_.node -eq $n.name }).Count })[0]
                $lm = @($Workflow.nodes | Where-Object { $l = $_; $_.type -match '\.lmChatAnthropic$' -and
                        @($Workflow.connections.($l.name).ai_languageModel | ForEach-Object { $_ } | Where-Object { $_.node -eq $selector.name }).Count })[0]
                if (-not $selector -or -not $lm) { "{ type: 'custom', kind: 'chainLlm' }"; break }
                "{ type: 'llm', text: " + (ConvertTo-JsValue $p.text) + ', modelKey: ' + (ConvertTo-JsValue $selector.parameters.rules.rule[0].conditions.conditions[0].leftValue) +
                    ', maxTokens: ' + [int]$lm.parameters.options.maxTokensToSample + ', effort: ' + (ConvertTo-Js $lm.parameters.options.effort) + (& $common $n) + ' }'; break
            }
            default { "{ type: 'custom', kind: " + (ConvertTo-Js ($n.type -replace '^.*\.', '')) + ' }' }
        }
        '        ' + (ConvertTo-Js $n.name) + ': ' + $body
    }
    $next = foreach ($prop in $Workflow.connections.PSObject.Properties) {
        if (-not $prop.Value.main) { continue }
        $outs = foreach ($branch in $prop.Value.main) { ConvertTo-Js @($branch | ForEach-Object { $_.node }) }
        '        ' + (ConvertTo-Js $prop.Name) + ': [' + ($outs -join ', ') + ']'
    }
    "{`n      nodes: {`n" + ($nodes -join ",`n") + " },`n      next: {`n" + ($next -join ",`n") + ' } }'
}
# Alle Abläufe, die von $Names aus per Unter-Ablauf erreichbar sind. Das Bestätigungs-Gate ist im Kern ein eigener Baustein
# (src/hitl.mjs) und wird nicht übersetzt.
$Native = @('agent.tool_human_approval')
# Dienste anderer Pakete ("<paket>:<dienst>" -> Ablauf-Name) aus den Manifesten: der Werkzeug-Verteiler nennt sein Ziel erst zur
# Laufzeit per ID, darum kommen die Abläufe der genutzten Dienste über diese Tabelle in den Graphen.
$ServiceWorkflows = @{}
foreach ($mf in Get-ChildItem (Join-Path $RepoRoot 'packages') -Filter manifest.json -Recurse -Depth 1) {
    $m = [System.IO.File]::ReadAllText($mf.FullName, $Utf8NoBom) | ConvertFrom-Json -Depth 64
    if ($m.provides.services -is [System.Management.Automation.PSCustomObject]) {
        foreach ($svc in $m.provides.services.PSObject.Properties) { if ($svc.Value.workflow) { $ServiceWorkflows["$($mf.Directory.Name):$($svc.Name)"] = [string]$svc.Value.workflow } }
    }
}
function Get-WorkflowsJs([string[]]$Names) {
    $done = [ordered]@{}; $queue = [System.Collections.Generic.Queue[string]]::new()
    foreach ($n in $Names) { $queue.Enqueue($n) }
    while ($queue.Count) {
        $name = $queue.Dequeue()
        if ($done.Contains($name) -or $name -in $Native) { continue }
        $wf = Read-Workflow $name
        $done[$name] = '    ' + (ConvertTo-Js $name) + ': ' + (Get-GraphJs $wf)
        foreach ($c in @($wf.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.executeWorkflow' -and $_.parameters.workflowId.cachedResultName })) { $queue.Enqueue([string]$c.parameters.workflowId.cachedResultName) }
    }
    $done.Values -join ",`n"
}

function Get-ToolJs($Node) {
    $p = $Node.parameters
    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add('name: ' + (ConvertTo-Js $Node.name))
    $parts.Add('fields: ' + (ConvertTo-Js @(Get-AiFields $Node)))
    if ($Node.type -eq 'n8n-nodes-base.postgresTool') {
        $parts.Add('description: ' + (ConvertTo-Js $p.toolDescription))
        $parts.Add('pg: ' + (Get-PgNodeJs $Node))
        return '    { ' + ($parts -join ",`n      ") + ' }'
    }
    $wfName = [string]$p.workflowId.cachedResultName
    $parts.Add('description: ' + (ConvertTo-Js $p.description))
    $parts.Add('workflow: ' + (ConvertTo-Js $wfName))
    $inputs = foreach ($prop in $p.workflowInputs.value.PSObject.Properties) { (ConvertTo-Js $prop.Name) + ': ' + (ConvertTo-JsValue $prop.Value) }
    $parts.Add('inputs: { ' + ($inputs -join ', ') + ' }')
    '    { ' + ($parts -join ",`n      ") + ' }'
}

# Pakete, deren Agenten der Kern ausführen kann. Nur sie dürfen in core.config runtime.kern_packages stehen.
$KernPackages = @('career')
foreach ($manifestFile in Get-ChildItem (Join-Path $RepoRoot 'packages') -Filter manifest.json -Recurse -Depth 1) {
    $manifest = [System.IO.File]::ReadAllText($manifestFile.FullName, $Utf8NoBom) | ConvertFrom-Json -Depth 64
    $pkg = $manifestFile.Directory.Name
    if ($pkg -notin $KernPackages) { continue }
    foreach ($agent in $manifest.provides.agents) {
        $wfName = "agent.$($agent.name)"
        $wf = Read-Workflow $wfName
        $byType = { param($suffix) @($wf.nodes | Where-Object { $_.type.EndsWith($suffix) }) }
        $agentNode = (& $byType '.agent')[0]
        $memory = (& $byType '.memoryPostgresChat')[0]
        $lm = (& $byType '.lmChatAnthropic')[0]
        $selector = (& $byType '.modelSelector')[0]
        $modelRule = [string]$selector.parameters.rules.rule[0].conditions.conditions[0].leftValue
        if ($modelRule -notmatch "\.json\.model\.(\w+)") { throw "${wfName}: Modell-Schlüssel am Model Selector nicht lesbar" }
        $modelKey = $Matches[1]
        $start = (& $byType '.executeWorkflowTrigger')[0].name
        $ctxCall = @($wf.nodes | Where-Object { $_.name -eq 'Load Agent Context' })[0].parameters.workflowInputs.value
        $input = @($wf.nodes | Where-Object { $_.name -eq 'Build Agent Input' })[0].parameters.assignments.assignments | Where-Object { $_.name -eq 'system_prompt' }
        $redirect = @($wf.nodes | Where-Object { $_.name -eq 'Core onboarding required' })[0].parameters.assignments.assignments | Where-Object { $_.name -eq 'output' }
        $reads = foreach ($n in (& $byType 'n8n-nodes-base.postgres')) { '    ' + (ConvertTo-Js $n.name) + ': ' + (Get-PgNodeJs $n) }
        $tools = foreach ($n in @($wf.nodes | Where-Object { $_.type -match '\.(toolWorkflow|postgresTool)$' })) { Get-ToolJs $n }
        $toolFlows = @($wf.nodes | Where-Object { $_.type -match '\.toolWorkflow$' })
        $serviceIds = [ordered]@{}; $serviceFlows = @()
        foreach ($t in $toolFlows) {
            $svc = [string]$t.parameters.workflowInputs.value.service
            if (-not $svc) { continue }
            if (-not $ServiceWorkflows.ContainsKey($svc)) { throw "${wfName}: Dienst $svc steht in keinem Manifest (provides.services)" }
            $serviceFlows += $ServiceWorkflows[$svc]; $serviceIds[[string](Read-Workflow $ServiceWorkflows[$svc]).id] = $ServiceWorkflows[$svc]
        }
        $Outputs["agents/$($agent.name).gen.mjs"] = (@(
                "// GENERIERT von scripts/dev/build_kern.ps1 aus dem gebauten Ablauf $wfName und den Abläufen seiner Werkzeuge."
                "// Nie von Hand ändern: Quelle sind die Build-Definitionen des Pakets $pkg (packages/$pkg/build/workflows)."
                'export default {'
                "  name: $(ConvertTo-Js $agent.name), id: $(ConvertTo-Js ([string]$wf.id)), workflow: $(ConvertTo-Js $wfName), package: $(ConvertTo-Js $pkg), start: $(ConvertTo-Js $start),"
                "  maxIterations: $([int]$agentNode.parameters.options.maxIterations),"
                "  memory: { table: $(ConvertTo-Js $memory.parameters.tableName), window: $([int]$memory.parameters.contextWindowLength) },"
                "  model: { configKey: $(ConvertTo-Js $modelKey), maxTokens: $([int]$lm.parameters.options.maxTokensToSample), effort: $(ConvertTo-Js $lm.parameters.options.effort) },"
                "  context: { args: $(ConvertTo-Js $ctxCall), pg: $(Get-PgNodeJs $loadContext[0]) },"
                "  workflowIds: $(ConvertTo-Js $serviceIds),"
                "  systemPrompt: $(ConvertTo-JsValue $input.value),"
                "  coreOnboardingText: $(ConvertTo-JsValue $redirect.value),"
                '  reads: {'
                ($reads -join ",`n")
                '  },'
                '  tools: ['
                ($tools -join ",`n")
                '  ],'
                '  workflows: {'
                (Get-WorkflowsJs (@($toolFlows | ForEach-Object { [string]$_.parameters.workflowId.cachedResultName }) + $serviceFlows))
                '  },'
                '};'
            ) -join "`n") -replace "`r`n", "`n"
        $Outputs["agents/$($agent.name).gen.mjs"] += "`n"
    }
}

# --- Schreiben oder vergleichen ----------------------------------------------------------------------------------------
$bad = 0
foreach ($rel in $Outputs.Keys) {
    $target = Join-Path $GenDir $rel
    if ($Verify) {
        $have = if (Test-Path $target) { [System.IO.File]::ReadAllText($target, $Utf8NoBom) } else { '' }
        if ($have -cne $Outputs[$rel]) { Write-Host "[FAIL] $target weicht von den gebauten Abläufen ab. Neu erzeugen: .\scripts\dev\build_kern.ps1" -ForegroundColor Red; $bad++ }
        continue
    }
    [System.IO.Directory]::CreateDirectory((Split-Path $target)) | Out-Null
    [System.IO.File]::WriteAllText($target, $Outputs[$rel], $Utf8NoBom)
    Write-Host "geschrieben: $target ($($Outputs[$rel].Length) Zeichen)"
}
if ($Verify) {
    $stale = @(Get-ChildItem $GenDir -Recurse -File -Filter '*.gen.mjs' | Where-Object {
            -not $Outputs.Contains([System.IO.Path]::GetRelativePath($GenDir, $_.FullName).Replace('\', '/')) })
    foreach ($s in $stale) { Write-Host "[FAIL] $($s.FullName) hat keine Quelle mehr." -ForegroundColor Red; $bad++ }
    if ($bad) { exit 1 }
    Write-Host "build_kern: OK ($($Outputs.Count) Dateien)" -ForegroundColor Green
}
exit 0
