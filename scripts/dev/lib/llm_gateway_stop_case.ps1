#Requires -Version 7.6
# llm_gateway_stop_case.ps1 -- Fall (s) von scripts/dev/llm_gateway_test.ps1, dort nach Fall (r) per Dot-Sourcing geladen (eigene Datei:
# der Treiber steht an seiner Groessen-Decke). Nutzt dessen Einheiten und Helfer (Send-Gw, Get-UnitJournal, Pass/Fail, $routerTag,
# $routeTool, $tool1, $Canary, $UsageDir).
# (s) Form der Antwort in der usage-Zeile (provisioning/llm_gateway/server.js, Abschnitt Form der Antwort): stop (feste Liste, sonst other, fehlend
# none), tool_uses, texts (Textbloecke mit mehr als Leerraum); nur bei angebotenen Werkzeugen, nie ein Inhalt. (s7): ein Fehler beim
# Zaehlen oder eine unlesbare Antwort laesst die Antwort unveraendert und die Form-Felder weg. (s8) Feld blocks bei tool_use ohne
# Werkzeug-Block, (s9) Neuversuch fuer diese Form (Fortsetzung von (q), Send-Q), (s10) Liste der Block-Arten an beiden Orten gleich.

Write-Host '  (s) Form der Antwort -> stop, tool_uses, texts in der usage-Zeile'
function Send-S([string]$Text, $Tools = @($tool1), [switch]$Stream) {
    $b = [ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; system = $routerTag; messages = @(@{ role = 'user'; content = "s $Canary $Text" }) }
    if (@($Tools).Count) { $b['tools'] = @($Tools) }
    if ($Stream) { $b['stream'] = $true }
    $before = @(Get-UnitJournal $Units.gw)
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body $b)
    $rows = @(Get-UnitJournal $Units.gw | Select-Object -Skip $before.Count | Where-Object { $_ -match '"ev":"usage"' } | ForEach-Object { $_ | ConvertFrom-Json })
    return [pscustomobject]@{ Status = $res.Status; Body = $res.Body; Rows = $rows }
}
function Get-SShape($s) { "Status=$($s.Status) rows=$(@($s.Rows | ForEach-Object { "$($_.stop)/$($_.tool_uses)/$($_.texts)" }) -join ' ')" }
function Test-SShape($s, [string[]]$Want) {
    return $s.Status -eq '200' -and $s.Rows.Count -eq $Want.Count -and
        (@($s.Rows | ForEach-Object { "$($_.stop)/$($_.tool_uses)/$($_.texts)" }) -join ' ') -ceq ($Want -join ' ')
}

$s1 = Send-S 's1'
$s1n = Send-S 's1n' -Tools @()
if ((Test-SShape $s1 @('end_turn/0/1')) -and $s1n.Rows.Count -eq 1 -and -not ($s1n.Rows[0].PSObject.Properties.Name -contains 'stop')) {
    Pass '(s1) Text-Antwort -> end_turn/0/1; ohne angebotene Werkzeuge keine Felder' }
else { Fail "(s1) Text: $(Get-SShape $s1) / ohne Werkzeuge: $(Get-SShape $s1n)" }
$s2 = Send-S '__mock_unknown_tool[Call_agent_test_]__' -Tools @($routeTool)
if ((Test-SShape $s2 @('tool_use/1/0')) -and $null -eq $s2.Rows[0].tool_miss) { Pass '(s2) Aufruf eines angebotenen Werkzeugs -> tool_use/1/0, kein tool_miss' }
else { Fail "(s2) Aufruf: $(Get-SShape $s2) miss=$($s2.Rows[0].tool_miss)" }
$s3 = Send-S '__mock_empty_always_thinking__'
if (Test-SShape $s3 @('end_turn/0/0', 'end_turn/0/0')) { Pass '(s3) nur Denken, Neuversuch ebenso -> zwei Zeilen end_turn/0/0' }
else { Fail "(s3) nur Denken: $(Get-SShape $s3)" }
$s4 = Send-S '__mock_empty_always_maxtokens__'
if (Test-SShape $s4 @('max_tokens/0/0')) { Pass '(s4) Abbruch -> max_tokens/0/0' } else { Fail "(s4) Abbruch: $(Get-SShape $s4)" }
$s5a = Send-S 's5' -Stream
$s5b = Send-S '__mock_unknown_tool[Call_agent_test_]__' -Tools @($routeTool) -Stream
if ((Test-SShape $s5a @('end_turn/0/1')) -and (Test-SShape $s5b @('tool_use/1/0')) -and $s5a.Body -match 'text_delta') { Pass '(s5) Streaming -> dieselben Felder, Antwort durchgereicht' }
else { Fail "(s5) Streaming: $(Get-SShape $s5a) / $(Get-SShape $s5b)" }
# (s6) Nur Zahlen und ein Wort der festen Liste; weder der Kanarien-Text der Anfragen noch ein Werkzeug-Name aus einer Antwort
# (ausser im tool_miss-Feld aus (r)) steht in usage.jsonl.
$allowedStop = @('end_turn', 'tool_use', 'max_tokens', 'stop_sequence', 'pause_turn', 'refusal', 'model_context_window_exceeded', 'other', 'none')
$uf = @((Invoke-InU $Units.gw @('cat', "$UsageDir/usage.jsonl")).Output | Where-Object { $_ -match '"stop"' })
$badRows = @($uf | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { $_.stop -cnotin $allowedStop -or $_.tool_uses -isnot [long] -or $_.texts -isnot [long] })
$leak = @($uf | Where-Object { $_ -match 'CANARY' -or ($_ -notmatch '"tool_miss"' -and $_ -match '"tool_a"|Call_agent_test_') })
if ($uf.Count -ge 7 -and $badRows.Count -eq 0 -and $leak.Count -eq 0) { Pass "(s6) usage.jsonl: $($uf.Count) Zeilen mit Form, nur Zahlen und Listen-Wort, kein Anfrage- oder Antwort-Inhalt" }
else { Fail "(s6) usage.jsonl: $($uf.Count) Zeilen mit stop, $($badRows.Count) mit fremdem Wert, $($leak.Count) mit Inhalt" }
# (s7) Ein Fehler beim Zaehlen aendert die Antwort nicht: die Attrappe schickt einen Textblock, an dem String() wirft
# (__mock_shape_poison__). Die Antwort ueber den Gateway ist Byte fuer Byte dieselbe wie direkt von der Attrappe (sha256), die
# usage-Zeile steht da, aber ohne Form-Felder (keine halben Zahlen), und das Journal traegt genau einmal shape_error. Eine
# JSON-Antwort, die kein JSON ist (__mock_shape_unreadable__) oder JSON ohne Objekt (__mock_shape_array__, Antwort []), bleibt
# ebenso ohne Felder, ohne shape_error (nichts warf).
foreach ($v in @(@('JSON', 'poison', $false, 1), @('Stream', 'poison', $true, 1), @('JSON unlesbar', 'unreadable', $false, 0), @('JSON kein Objekt', 'array', $false, 0))) {
    $label, $kind, $st, $wantDiag = $v
    $b = [ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; system = $routerTag; tools = @($tool1); messages = @(@{ role = 'user'; content = "s7 $Canary __mock_shape_${kind}__" }) }
    if ($st) { $b['stream'] = $true }
    $raw = ConvertTo-Body $b
    $direct = Send-Gw 8096 '/v1/messages' $raw
    $before = @(Get-UnitJournal $Units.gw)
    $via = Send-Gw 8095 '/v1/messages' $raw
    $new = @(Get-UnitJournal $Units.gw | Select-Object -Skip $before.Count)
    $rows = @($new | Where-Object { $_ -match '"ev":"usage"' } | ForEach-Object { $_ | ConvertFrom-Json })
    $diagN = @($new | Where-Object { $_ -match '"ev":"error"' -and $_ -match '"code":"shape_error"' }).Count
    $marker = switch ($kind) { 'poison' { '{"toString":1,"valueOf":1}' } 'array' { '[]' } default { 'mock: no json' } }
    $sameBody = $direct.Status -eq '200' -and $via.Status -eq '200' -and $via.Hash -and $via.Hash -ceq $direct.Hash -and $via.Body.Contains($marker)
    $cleanRow = $rows.Count -eq 1 -and $null -ne $rows[0].output_tokens -and -not (@('stop', 'tool_uses', 'texts') | Where-Object { $rows[0].PSObject.Properties.Name -contains $_ })
    if ($sameBody -and $cleanRow -and $diagN -eq $wantDiag) { Pass "(s7) $label -> Antwort byte-gleich wie direkt, usage-Zeile ohne Form-Felder, shape_error ${diagN}x" }
    else { Fail "(s7) ${label}: Antwort gleich=$sameBody ($($direct.Status)/$($via.Status)), Zeilen=$($rows.Count) $(Get-SShape ([pscustomobject]@{ Status = $via.Status; Rows = $rows })), shape_error ${diagN}x statt ${wantDiag}x" }
}

# (s8) blocks: Zahl je Block-Art (feste Liste, sonst other) nur bei tool_use ohne Werkzeug-Block; die erfundene Art der Attrappe
# (_tooluse_other) zaehlt als other, ihr Name steht nie in usage.jsonl.
function Get-SBlocks($s) { @($s.Rows | ForEach-Object { $b = $_.blocks; if ($null -eq $b) { 'none' } else { (@($b.PSObject.Properties | ForEach-Object { "$($_.Name):$($_.Value)" }) -join ',') } }) -join ' ' }
$think1 = 'thinking:1,redacted_thinking:0,text:0,server_tool_use:0,other:0'
$other1 = 'thinking:1,redacted_thinking:0,text:0,server_tool_use:0,other:1'
$s8a = Send-S '__mock_empty_always_tooluse__'
$s8b = Send-S '__mock_empty_always_tooluse_other__'
$s8c = Send-S '__mock_empty_always_tooluse_other__' -Stream
if ((Test-SShape $s8a @('tool_use/0/0', 'tool_use/0/0')) -and (Get-SBlocks $s8a) -ceq "$think1 $think1" -and
    (Get-SBlocks $s8b) -ceq "$other1 $other1" -and (Get-SBlocks $s8c) -ceq "$other1 $other1") { Pass '(s8) tool_use ohne Werkzeug-Block -> blocks je Art, erfundene Art als other (JSON und Stream)' }
else { Fail "(s8) blocks: $(Get-SShape $s8a) [$(Get-SBlocks $s8a)] / [$(Get-SBlocks $s8b)] / Stream [$(Get-SBlocks $s8c)]" }
if ((Get-SBlocks $s1) -ceq 'none' -and (Get-SBlocks $s2) -ceq 'none' -and (Get-SBlocks $s3) -ceq 'none none') { Pass '(s8) Text, Aufruf und end_turn ohne Inhalt -> kein Feld blocks' }
else { Fail "(s8) blocks zu viel: [$(Get-SBlocks $s1)] / [$(Get-SBlocks $s2)] / [$(Get-SBlocks $s3)]" }
$ub = @((Invoke-InU $Units.gw @('cat', "$UsageDir/usage.jsonl")).Output | Where-Object { $_ -match '"blocks"' })
$kindsOk = @('thinking', 'redacted_thinking', 'text', 'server_tool_use', 'other')
$badB = @($ub | ForEach-Object { $_ | ConvertFrom-Json } | Where-Object { @($_.blocks.PSObject.Properties | Where-Object { $_.Name -cnotin $kindsOk -or $_.Value -isnot [long] }).Count })
if ($ub.Count -ge 6 -and $badB.Count -eq 0 -and @($ub | Where-Object { $_ -match 'CANARY|mock_future_block' }).Count -eq 0) { Pass "(s8) usage.jsonl: $($ub.Count) Zeilen mit blocks, nur Listen-Arten und Zahlen, kein Inhalt und keine fremde Art" }
else { Fail "(s8) usage.jsonl: $($ub.Count) Zeilen mit blocks, $($badB.Count) mit fremdem Schluessel oder Wert" }

# (s9) Neuversuch bei tool_use ohne Werkzeug-Block und ohne Text, gleich welche Block-Arten dabei sind; mit Text kein Neuversuch.
$q = Send-Q 's9a __mock_empty_always_tooluse__'
$okA = $q.Status -eq '200' -and $q.Upstream -eq 2 -and $q.Retries -eq 1 -and $q.Json.stop_reason -ceq 'tool_use' -and @($q.Json.content).Count -eq 1 -and $q.Json.content[0].type -ceq 'thinking'
if ($okA) { Pass '(s9) bleibt tool_use ohne Werkzeug-Block -> genau ein Neuversuch, zweite Antwort unveraendert' } else { Fail "(s9) always_tooluse: $(Get-QInfo $q)" }
$q = Send-Q 's9b __mock_empty_once_tooluse_other__'
if ($q.Status -eq '200' -and $q.Upstream -eq 2 -and $q.Retries -eq 1 -and $q.Json.content[0].text -eq 'done') { Pass '(s9) tool_use mit erfundener Block-Art ohne Werkzeug-Block -> ein Neuversuch' }
else { Fail "(s9) tooluse_other: $(Get-QInfo $q)" }
$q = Send-Q 's9c __mock_empty_always_tooluse_text__'
if ($q.Status -eq '200' -and $q.Upstream -eq 1 -and $q.Retries -eq 0 -and $q.Json.content[0].text -ceq 'Ich schaue nach.') { Pass '(s9) tool_use mit Text -> kein Neuversuch' }
else { Fail "(s9) tooluse_text: $(Get-QInfo $q)" }
$q = Send-Q 's9d __mock_empty_once_tooluse__' -Stream
if ($q.Status -eq '200' -and $q.Upstream -eq 2 -and $q.Retries -eq 1 -and $q.Body -match 'text_delta' -and [regex]::Matches($q.Body, 'event: message_start').Count -eq 1) { Pass '(s9) Streaming tool_use ohne Werkzeug-Block -> nur die zweite Antwort kommt an' }
else { Fail "(s9) Streaming: $(Get-QInfo $q)" }

# (s10) BLOCK_TYPES (server.js) plus other ist genau $script:UsageBlockKinds (run_outcome_checks.ps1), gleiche Reihenfolge.
$gwKinds = @(& $listOf 'BLOCK_TYPES') + @('other')
$roc = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'scripts/dev/lib/run_outcome_checks.ps1'))
$psKinds = @([regex]::Matches([regex]::Match($roc, '\$script:UsageBlockKinds = @\(([^)]*)\)').Groups[1].Value, "'([^']+)'") | ForEach-Object { $_.Groups[1].Value })
if ($gwKinds.Count -ge 2 -and ($gwKinds -join ',') -ceq ($psKinds -join ',')) { Pass "(s10) Liste der Block-Arten gleich in Gateway und Aufzeichnung ($($gwKinds -join ','))" }
else { Fail "(s10) Block-Arten: Gateway $($gwKinds -join ',') / run_outcome_checks $($psKinds -join ',')" }

# (s11) Strenge Werkzeug-Aufrufe (applyStrictTools): nur der Router, nur Werkzeuge mit reinen Text-Feldern, hoechstens 20; lehnt Anthropic
# das Schema ab, geht die Anfrage einmal ohne strict raus, Haltepunkte und tool_choice bleiben.
function New-FlatTool([string]$Name) { [ordered]@{ name = $Name; description = 'F'; input_schema = [ordered]@{ type = 'object'; properties = [ordered]@{ input = [ordered]@{ type = 'string' } }; additionalProperties = $false } } }
function Send-Strict($Tools, [string]$System = $routerTag, [string]$Text = 's11') {
    $before = @(Get-UnitJournal $Units.gw)
    Clear-MockLog
    $res = Send-Gw 8095 '/v1/messages' (ConvertTo-Body ([ordered]@{ model = 'claude-haiku-5-5'; max_tokens = 10; system = $System; tools = @($Tools); messages = @(@{ role = 'user'; content = "$Text $Canary" }) }))
    $new = @(Get-UnitJournal $Units.gw | Select-Object -Skip $before.Count)
    return [pscustomobject]@{ Status = $res.Status; Mock = (Get-LastMockEntry); Strict = (@((Get-LastMockEntry).strict_tools) -join ' ')
        Usage = ($new | Where-Object { $_ -match '"ev":"usage"' } | Select-Object -Last 1 | ConvertFrom-Json); Rejected = @($new | Where-Object { $_ -match 'upstream_400_strict' }).Count }
}
$own = New-FlatTool 'own_'; $own['strict'] = $false
$num = [ordered]@{ name = 'num_'; description = 'N'; input_schema = [ordered]@{ type = 'object'; properties = [ordered]@{ n = [ordered]@{ type = 'number' } } } }
$a = Send-Strict @((New-FlatTool 'one_'), $own, $num, $tool1, (New-FlatTool 'two_'))
if ($a.Status -eq '200' -and $a.Strict -ceq 'one_:input:true two_:input:true' -and $a.Mock.markers.tool -eq '1h' -and $a.Mock.tool_choice.disable_parallel_tool_use -eq $true) { Pass '(s11) Router: Text-Werkzeuge streng mit Pflichtfeld; eigener Wert, Zahl-Feld und leeres Schema unveraendert; Haltepunkte und tool_choice wie bisher' }
else { Fail "(s11) Router: Status=$($a.Status) strict=[$($a.Strict)] markers=$($a.Mock.markers | ConvertTo-Json -Compress)" }
$b = Send-Strict @(New-FlatTool 'one_') -System 'SYS'
if ($b.Status -eq '200' -and $b.Strict -eq '') { Pass '(s11) andere Workflows -> kein strict' } else { Fail "(s11) andere Workflows: Status=$($b.Status) strict=[$($b.Strict)]" }
$c = Send-Strict @(1..22 | ForEach-Object { New-FlatTool "t${_}_" })
if ($c.Status -eq '200' -and @($c.Mock.strict_tools).Count -eq 20) { Pass '(s11) 22 Werkzeuge -> 20 streng (Grenze der Anbieter-Doku)' } else { Fail "(s11) Grenze: Status=$($c.Status) streng=$(@($c.Mock.strict_tools).Count)" }
$d = Send-Strict @(New-FlatTool 'one_') -Text '__mock_400_strict__'
if ($d.Status -eq '200' -and $d.Strict -eq '' -and $d.Rejected -eq 1 -and $d.Usage.fallback -eq $true -and $d.Usage.cached -eq $true -and
    $d.Mock.markers.tool -eq '1h' -and $d.Mock.tool_choice.disable_parallel_tool_use -eq $true) { Pass '(s11) Schema abgelehnt (400) -> einmal ohne strict wiederholt, Haltepunkte und tool_choice bleiben, Journal upstream_400_strict' }
else { Fail "(s11) Ablehnung: Status=$($d.Status) strict=[$($d.Strict)] rejected=$($d.Rejected) fallback=$($d.Usage.fallback) cached=$($d.Usage.cached) tool=$($d.Mock.markers.tool)" }
