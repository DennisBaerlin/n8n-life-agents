#Requires -Version 7.6
# build_kern.ps1 -- erzeugt die generierten Quellen des Dienstes provisioning/kern (Laufzeit ohne n8n) aus den gebauten Abläufen:
#   src/gen/hitl_compose.gen.mjs      Karten-Renderer des Bestätigungs-Gates (Knoten 'Compose messages' in agent.tool_human_approval)
#   src/gen/agents/<agent>.gen.mjs    je Agent eines Pakets mit Laufzeit-Schalter (Manifest .config.runtime): Einstellungen,
#                                     Lese-Abfragen, Prompt-Zusammenbau, Werkzeuge (Beschreibung, Felder, feste Eingaben,
#                                     Karten-Stufe, Karten-Inhalt, Abfragen des Werkzeug-Ablaufs)
# So nutzen n8n und Kern dieselben Texte, Abfragen und Karten; eine zweite Fassung von Hand liefe auseinander.
# n8n-Ausdrücke ={{ ... }} werden zu Funktionen ($, $fromAI, $json, $now) => (...); diese vier stellt der Kern (src/n8n_shim.mjs).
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
    if ($null -ne $expr) { return "(`$, `$fromAI, `$json, `$now) => ($expr)" }
    if ($Value.StartsWith('=')) {
        if (-not $Value.Contains('{{')) { return ConvertTo-Js $Value.Substring(1) }
        # Text mit eingebetteten Ausdrücken: n8n setzt jeden Ausdruck als Text ein.
        $pieces = [regex]::Split($Value.Substring(1), '\{\{([\s\S]*?)\}\}')
        $js = for ($i = 0; $i -lt $pieces.Count; $i++) { if ($i % 2) { "String($($pieces[$i].Trim()))" } else { ConvertTo-Js $pieces[$i] } }
        return "(`$, `$fromAI, `$json, `$now) => ($($js -join ' + '))"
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
        ', role: ' + (ConvertTo-Js (Get-PgRole $Node)) + ', failOpen: ' + (ConvertTo-Js ($Node.onError -eq 'continueRegularOutput')) + ' }'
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
    # Werkzeuge anderer Pakete laufen über agent.sub_dispatch_tool; ihr Karten-Inhalt gehört dem Ziel-Ablauf, nicht dem Verteiler.
    if ($wfName -ne 'agent.sub_dispatch_tool') {
        $tool = Read-Workflow $wfName
        $approval = @($tool.nodes | Where-Object { $_.name -eq 'Request Approval' })
        if ($approval.Count -eq 1) {
            $parts.Add('tier: ' + (ConvertTo-Js ([string]$approval[0].parameters.workflowInputs.value.approval_tier)))
            $summary = @($tool.nodes | Where-Object { $_.name -eq 'Build Approval Summary' })[0].parameters.assignments.assignments |
                Where-Object { $_.name -eq 'summary' }
            $parts.Add('summary: ' + (ConvertTo-JsValue $summary.value))
        }
        $pg = foreach ($n in @($tool.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.postgres' })) { (ConvertTo-Js $n.name) + ': ' + (Get-PgNodeJs $n) }
        if ($pg) { $parts.Add("nodes: {`n        " + ($pg -join ",`n        ") + ' }') }
        # Set-Knoten = Rückgaben des Werkzeugs (Erfolg, Ablehnung, Abbruch): je Feld [Name, Typ, Wert].
        $sets = foreach ($n in @($tool.nodes | Where-Object { $_.type -eq 'n8n-nodes-base.set' -and $_.name -ne 'Build Approval Summary' })) {
            $fields = foreach ($a in $n.parameters.assignments.assignments) { '[' + (ConvertTo-Js $a.name) + ', ' + (ConvertTo-Js $a.type) + ', ' + (ConvertTo-JsValue $a.value) + ']' }
            (ConvertTo-Js $n.name) + ': [' + ($fields -join ', ') + ']'
        }
        if ($sets) { $parts.Add("sets: {`n        " + ($sets -join ",`n        ") + ' }') }
    }
    '    { ' + ($parts -join ",`n      ") + ' }'
}

foreach ($manifestFile in Get-ChildItem (Join-Path $RepoRoot 'packages') -Filter manifest.json -Recurse -Depth 1) {
    $manifest = [System.IO.File]::ReadAllText($manifestFile.FullName, $Utf8NoBom) | ConvertFrom-Json -Depth 64
    if (-not $manifest.config.runtime) { continue }
    $pkg = $manifestFile.Directory.Name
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
        $Outputs["agents/$($agent.name).gen.mjs"] = (@(
                "// GENERIERT von scripts/dev/build_kern.ps1 aus dem gebauten Ablauf $wfName und den Abläufen seiner Werkzeuge."
                "// Nie von Hand ändern: Quelle sind die Build-Definitionen des Pakets $pkg (packages/$pkg/build/workflows)."
                'export default {'
                "  name: $(ConvertTo-Js $agent.name), workflow: $(ConvertTo-Js $wfName), package: $(ConvertTo-Js $pkg), start: $(ConvertTo-Js $start),"
                "  maxIterations: $([int]$agentNode.parameters.options.maxIterations),"
                "  memory: { table: $(ConvertTo-Js $memory.parameters.tableName), window: $([int]$memory.parameters.contextWindowLength) },"
                "  model: { configKey: $(ConvertTo-Js $modelKey), maxTokens: $([int]$lm.parameters.options.maxTokensToSample), effort: $(ConvertTo-Js $lm.parameters.options.effort) },"
                "  context: { args: $(ConvertTo-Js $ctxCall), pg: $(Get-PgNodeJs $loadContext[0]) },"
                "  systemPrompt: $(ConvertTo-JsValue $input.value),"
                "  coreOnboardingText: $(ConvertTo-JsValue $redirect.value),"
                '  reads: {'
                ($reads -join ",`n")
                '  },'
                '  tools: ['
                ($tools -join ",`n")
                '  ],'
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
