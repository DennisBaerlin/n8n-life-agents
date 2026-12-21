#Requires -Version 7.6
# llm_gateway_stop_case.ps1 -- Fall (s) von scripts/dev/llm_gateway_test.ps1, dort nach Fall (r) per Dot-Sourcing geladen (eigene Datei:
# der Treiber steht an seiner Groessen-Decke). Nutzt dessen Einheiten und Helfer (Send-Gw, Get-UnitJournal, Pass/Fail, $routerTag,
# $routeTool, $tool1, $Canary, $UsageDir).
# (s) Form der Antwort in der usage-Zeile (provisioning/llm_gateway/server.js, Abschnitt Form der Antwort): stop (feste Liste, sonst other, fehlend
# none), tool_uses, texts (Textbloecke mit mehr als Leerraum); nur bei angebotenen Werkzeugen, nie ein Inhalt. (s7): ein Fehler beim
# Zaehlen oder eine unlesbare Antwort laesst die Antwort unveraendert und die Form-Felder weg.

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
