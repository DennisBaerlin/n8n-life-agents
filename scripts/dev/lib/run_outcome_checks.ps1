#Requires -Version 7.6
# run_outcome_checks.ps1 -- Ausgang eines node_ran-Falls in scripts/dev/real_ingress_test.ps1 (dot-sourced, wie card_case_checks.ps1).
# Fall-Felder, nur kind node_ran ohne expected_sub (sonst Abbruch vor dem ersten Fall, Assert-RunOutcomeFields):
#   expected_status    success|error, Standard success; es gilt genau dieser Status, ein anderer Wert ist ein Testfehler.
#   expected_error     Pflicht bei error: {node, contains} = Knoten, an dem der Lauf endete, und ein fester Teil der Meldung,
#                      damit nur der gemeinte Fehler gruen ist.
#   expected_node_runs {Knoten: Zahl} = so oft lief der Knoten im Orchestrator-Lauf.
# Beim Laden prueft ein Selbst-Assert beide Richtungen (ohne Feld ist ein error-Lauf rot, bei erwartetem error ein success-Lauf).
# Dazu der Kartentext einer Gespraechs-Runde (scripts/conversation_test.ps1, Felder expect_card_texts / forbid_card_texts):
# Get-CardTextFailures, ebenfalls mit Selbst-Assert beim Laden; den Weg ueber den echten Eingang belegt Fall ct01 auf der Attrappe.
# Dazu die Form eines Laufs ohne Inhalt samt Symptom und Klasse einer Runde ohne Weiterleitung (scripts/dev/exec_shape.ps1,
# conversation_test) und die Zaehlung Get-RouterFailSummary (Selbst-Assert beim Laden; den Weg belegt Fall cr05 auf der Attrappe), dazu
# der Zustand einer Runde (Get-ExpectShapeFailures, Fall-Feld expect_shape) und Klasse D, beide mit Selbst-Assert beim Laden.
# Select-RunnableCase (mock_only mit -Real ueberspringen), mit Selbst-Assert beim Laden. Dazu das Feld blocks einer main_route-Zeile
# (Format-UsageShapeRow, nur Arten aus $script:UsageBlockKinds) und Test-C2Form (Form C2 einer Runde, gezaehlt in Get-RouterFailSummary;
# den Weg belegt Fall cr08 auf der Attrappe), beide mit Selbst-Assert beim Laden.

. (Join-Path $PSScriptRoot '..\..\lib\judge_card_text.ps1')

function Get-RunOutcomeProblems([object]$Tc, [object]$Exec) {
    $p = [System.Collections.Generic.List[string]]::new()
    $want = if ($Tc.PSObject.Properties['expected_status']) { [string]$Tc.expected_status } else { 'success' }
    if ($want -cnotin @('success', 'error')) { $p.Add("expected_status '$want' unbekannt (success|error)"); return @($p) }
    $status = ''; try { $status = [string]$Exec.status } catch { }
    if ($status -ne $want) { $p.Add("status '$status', erwartet $want") }
    if ($want -eq 'error') {
        $ee = if ($Tc.PSObject.Properties['expected_error']) { $Tc.expected_error } else { $null }
        if (-not $ee -or -not [string]$ee.node -or -not [string]$ee.contains) { $p.Add('expected_status error ohne expected_error {node, contains}') }
        else {
            $last = ''; try { $last = [string]$Exec.data.resultData.lastNodeExecuted } catch { }
            $msg = ''; try { $msg = [string]$Exec.data.resultData.error.message } catch { }
            if ($last -cne [string]$ee.node) { $p.Add("Lauf endete an '$last', erwartet '$($ee.node)'") }
            if (-not $msg.Contains([string]$ee.contains)) { $p.Add("Fehlermeldung ohne '$($ee.contains)'") }
        }
    }
    if ($Tc.PSObject.Properties['expected_node_runs'] -and $Tc.expected_node_runs) {
        foreach ($nr in $Tc.expected_node_runs.PSObject.Properties) {
            $runs = $null; try { $runs = $Exec.data.resultData.runData.($nr.Name) } catch { }
            $n = @($runs | Where-Object { $null -ne $_ }).Count
            if ($n -ne [int]$nr.Value) { $p.Add("Knoten '$($nr.Name)' lief $n-mal, erwartet $($nr.Value)") }
        }
    }
    return @($p)
}

# Die Felder wirken nur dort, wo Get-RunOutcomeProblems laeuft; anderswo blieben sie still ohne Wirkung.
function Assert-RunOutcomeFields([object[]]$Cases) {
    $bad = @($Cases | Where-Object { ($_.PSObject.Properties['expected_status'] -or $_.PSObject.Properties['expected_error'] -or $_.PSObject.Properties['expected_node_runs']) -and ($_.kind -ne 'node_ran' -or $_.expected_sub) } | ForEach-Object { $_.id })
    if ($bad.Count) { throw "expected_status/expected_error/expected_node_runs nur in node_ran-Faellen ohne expected_sub: $($bad -join ', ')." }
}

& {
    $node = "Call 'agent.sample'"
    $mk = { param($Status, $Last, $Msg, $Runs) [pscustomobject]@{ status = $Status; data = [pscustomobject]@{ resultData = [pscustomobject]@{
        lastNodeExecuted = $Last; error = $(if ($Msg) { [pscustomobject]@{ message = $Msg } }); runData = [pscustomobject]@{ $node = @(1..$Runs | ForEach-Object { @{ run = $_ } }) } } } } }
    $err = & $mk 'error' 'Agent error alert' 'Orchestrator agent failed (the user got a reply): Max iterations (6) reached' 1
    $ok = & $mk 'success' 'Send a text message' '' 1
    $want = [pscustomobject]@{ expected_status = 'error'; expected_error = [pscustomobject]@{ node = 'Agent error alert'; contains = 'Max iterations' } }
    $checks = @(
        @('ohne Feld, Lauf error -> rot', [pscustomobject]@{}, $err, $true),
        @('ohne Feld, Lauf success -> gruen', [pscustomobject]@{}, $ok, $false),
        @('error erwartet, Lauf success -> rot', $want, $ok, $true),
        @('error erwartet, passender Fehler -> gruen', $want, $err, $false),
        @('error erwartet, anderer Knoten -> rot', $want, (& $mk 'error' 'Send a text message' 'Max iterations (6) reached' 1), $true),
        @('error erwartet, andere Meldung -> rot', $want, (& $mk 'error' 'Agent error alert' 'Orchestrator agent failed: timeout' 1), $true),
        @('error ohne expected_error -> rot', [pscustomobject]@{ expected_status = 'error' }, $err, $true),
        @('unbekannter Wert -> rot', [pscustomobject]@{ expected_status = 'failed' }, $err, $true),
        @('Lauf-Zahl passt -> gruen', [pscustomobject]@{ expected_node_runs = [pscustomobject]@{ $node = 1 } }, $ok, $false),
        @('Lauf-Zahl weicht ab -> rot', [pscustomobject]@{ expected_node_runs = [pscustomobject]@{ $node = 1 } }, (& $mk 'success' 'Send a text message' '' 2), $true)
    )
    foreach ($c in $checks) {
        $red = @(Get-RunOutcomeProblems $c[1] $c[2]).Count -gt 0
        if ($red -ne $c[3]) { throw "SELBST-ASSERT Get-RunOutcomeProblems: $($c[0]) stimmt nicht." }
    }
}

# Je Karte geprueft (Ausgabe mit card = $true: Text und Knopf-Beschriftungen dieser einen Ausgabe), nie auf zusammengefuegtem Text, damit
# ein Eintrag nicht ueber die Grenze zweier Karten zustande kommt. Die Antwort des Agenten zaehlt nicht. Vorher wird jeder Leerraum
# (\s in .NET schliesst U+00A0 und U+202F ein, dazu Tab und Umbruch) zu einem Leerzeichen; sonst keine Umschreibung und keine Zahlen-Auslegung: die Schreibweise
# legt der Fall fest, so wie die Karte sie zeigt. Ohne Karte ist jeder expect-Eintrag rot, jeder forbid-Eintrag erfuellt.
function Get-CardTextFailures([object]$Turn, [object[]]$Outputs) {
    $norm = { param([string]$S) [regex]::Replace($S, '\s+', ' ') }
    $cards = @(foreach ($o in @($Outputs)) { if ($o -and $o.card) { & $norm (Get-OutputText @($o)) } })
    $hit = { param([string]$Entry) [bool]@($cards | Where-Object { $_.Contains((& $norm $Entry), [StringComparison]::Ordinal) }).Count }
    $f = [System.Collections.Generic.List[string]]::new()
    foreach ($e in @($Turn.expect_card_texts)) {
        if (-not "$e") { continue }
        if (-not $cards.Count) { $f.Add("Kartentext fehlt: '$e' (keine Karte)") }
        elseif (-not (& $hit "$e")) { $f.Add("Kartentext fehlt: '$e'") }
    }
    foreach ($e in @($Turn.forbid_card_texts)) {
        if ("$e" -and (& $hit "$e")) { $f.Add("Kartentext darf nicht vorkommen: '$e'") }
    }
    return @($f)
}

& {
    # Ausgaben ueber ConvertTo-BotOutputs aus Anfragen in der Form des Mock-Telegram-Logs, wie im Durchspiel.
    $tok = 'a' * 32
    $card = { param([string]$Text) [pscustomobject]@{ method = 'sendMessage'; body = [pscustomobject]@{ chat_id = 1; text = $Text
        reply_markup = [pscustomobject]@{ inline_keyboard = @(, @([pscustomobject]@{ text = 'Ja, eintragen'; callback_data = "hitl:${tok}:a" })) } } } }
    $reply = [pscustomobject]@{ method = 'sendMessage'; body = [pscustomobject]@{ chat_id = 1; text = 'Nicht gebucht, die 56,78 bleiben frei.' } }
    $one = @((ConvertTo-BotOutputs @((& $card "Ausgabe 12,34$([char]0x00A0)EUR$([char]0x202F)`n`tKartentest"), $reply)).outputs)
    $two = @((ConvertTo-BotOutputs @((& $card 'Ausgabe 12,34 EUR Kartentest'), (& $card 'Zweite Ausgabe 99,01 EUR'))).outputs)
    $none = @((ConvertTo-BotOutputs @($reply)).outputs)
    $t = { param($Expect, $Forbid) [pscustomobject]@{ expect_card_texts = $Expect; forbid_card_texts = $Forbid } }
    $checks = @(
        @('(a) Betrag nur in der Antwort -> expect rot', (& $t @('56,78') $null), $one, 1),
        @('(b) Betrag auf der Karte, anderer Leerraum -> expect gruen', (& $t @('12,34 EUR Kartentest') $null), $one, 0),
        @('(c) Betrag auf der Karte -> forbid rot', (& $t $null @('12,34')), $one, 1),
        @('(d) ohne Karte -> expect rot', (& $t @('56,78') $null), $none, 1),
        @('(d) ohne Karte -> forbid gruen', (& $t $null @('56,78')), $none, 0),
        @('(e) nur auf der zweiten Karte -> expect gruen', (& $t @('99,01') $null), $two, 0),
        @('(e) nur auf der zweiten Karte -> forbid rot', (& $t $null @('99,01')), $two, 1),
        @('(f) nur ueber die Grenze zweier Karten -> expect rot', (& $t @('Kartentest Zweite') $null), $two, 1),
        @('Gross-/Kleinschreibung zaehlt -> expect rot', (& $t @('eur') $null), $one, 1),
        @('leere Eintraege -> uebersprungen', (& $t @('', $null) @('')), $one, 0),
        @('ohne Felder -> gruen', [pscustomobject]@{}, $one, 0)
    )
    foreach ($c in $checks) {
        $got = @(Get-CardTextFailures $c[1] $c[2])
        if ($got.Count -ne $c[3]) { throw "SELBST-ASSERT Get-CardTextFailures: $($c[0]) stimmt nicht ($($got -join '; '))." }
    }
    if (-not ([string]@(Get-CardTextFailures (& $t @('56,78') $null) $none)[0]).EndsWith('(keine Karte)')) { throw 'SELBST-ASSERT Get-CardTextFailures: (d) ohne Zusatz (keine Karte).' }
}

# Faelle eines Laufs ohne die nur fuer die Attrappe gedachten: mock_only: true faellt mit -Real weg (z. B. Selbsttests, deren
# Erwartung auf ein Attrappen-Szenario zugeschnitten ist); bleibt keiner, bricht der Lauf ab statt leer gruen zu enden.
function Select-RunnableCase([object[]]$Cases, [switch]$Real) {
    if (-not $Real) { return @($Cases) }
    $mockOnly = @($Cases | Where-Object { $_.PSObject.Properties['mock_only'] -and [bool]$_.mock_only })
    foreach ($m in $mockOnly) { Write-Host "  [$($m.id)] nur Attrappe (mock_only), mit -Real uebersprungen." -ForegroundColor DarkGray }
    $left = @($Cases | Where-Object { $_ -notin $mockOnly })
    if (-not $left) { throw 'Alle ausgewaehlten Faelle sind mock_only.' }
    return $left
}

# Selbst-Assert Select-RunnableCase: mock_only-Faelle fallen mit -Real weg, ohne -Real nicht; bleibt mit -Real keiner, wirft es.
& {
    $a = [pscustomobject]@{ id = 'a' }
    $m = [pscustomobject]@{ id = 'm'; mock_only = $true }
    $f = [pscustomobject]@{ id = 'f'; mock_only = $false }
    $real = @(Select-RunnableCase @($a, $m, $f) -Real 6>$null)
    if (($real.id -join ',') -cne 'a,f') { throw 'SELBST-ASSERT Select-RunnableCase: mit -Real bleibt mock_only stehen.' }
    if ((@(Select-RunnableCase @($a, $m, $f)).id -join ',') -cne 'a,m,f') { throw 'SELBST-ASSERT Select-RunnableCase: ohne -Real faellt ein Fall weg.' }
    $threw = $false
    try { $null = Select-RunnableCase @($m) -Real 6>$null } catch { $threw = $_.Exception.Message -ceq 'Alle ausgewaehlten Faelle sind mock_only.' }
    if (-not $threw) { throw 'SELBST-ASSERT Select-RunnableCase: nur mock_only mit -Real bricht nicht ab.' }
}

# --- Form eines Laufs ohne Inhalt (scripts/dev/exec_shape.ps1, scripts/conversation_test.ps1) ---------------------------------
# Liest runData eines Orchestrator-Laufs und gibt je Knoten nur Laeufe, Status und je Ausgabe-Feld (data.main[0][0].json des letzten
# Laufs) den Typ mit Laenge oder Anzahl aus, Zahl und Wahrheitswert als Wert; nie einen Text. Zwei Quellen, dieselbe Ausgabe:
# die API (includeData, schon entpackt) und die Spalte execution_data.data im flatted-Format von n8n (JSON-Liste, jeder Text in
# einem Objekt oder einer Liste ist die Stelle seines Werts in der Liste). Gelesen wird nur der Pfad bis zu den Feldern, Stelle
# fuer Stelle; ein Zyklus im Rest stoert darum nicht. Fehler nur als feste Codes (Ausnahme-Text = Code): parse_error, no_rundata.
# Test: scripts/dev/exec_shape_test.ps1.
$script:ShapeFieldName = '^[A-Za-z0-9_.-]{1,64}$'
$script:ShapeNodeName = "^[A-Za-z0-9 _.,'()?!:/+&#-]{1,80}$"

function ConvertFrom-ShapeJson([string]$Text) {
    try { return , ($Text.Trim() | ConvertFrom-Json -AsHashtable -DateKind String -NoEnumerate) } catch { throw 'parse_error' }
}

# Ein Schritt: in der flatted-Liste fuehrt ein Text zu seiner Stelle, sonst bleibt der Wert.
function Get-ShapeHop($Flat, $V) {
    if ($null -eq $Flat -or $V -isnot [string]) { return , $V }
    $i = 0
    if (-not [int]::TryParse($V, [Globalization.NumberStyles]::None, [Globalization.CultureInfo]::InvariantCulture, [ref]$i) -or $i -ge $Flat.Count) { throw 'parse_error' }
    return , $Flat[$i]
}

function Get-ShapeMember($Flat, $Obj, [string]$Key) {
    if ($Obj -isnot [System.Collections.IDictionary] -or -not $Obj.Contains($Key)) { return $null }
    return , (Get-ShapeHop $Flat $Obj[$Key])
}

function Get-ShapeItem($Flat, $List, [int]$Index) {
    if ($List -isnot [System.Collections.IList] -or $List.Count -le $Index) { return $null }
    return , (Get-ShapeHop $Flat $List[$Index])
}

function ConvertTo-ShapeValue($V) {
    if ($null -eq $V) { return [pscustomobject]@{ kind = 'null'; value = $null; size = 0; text = 'null' } }
    if ($V -is [bool]) { return [pscustomobject]@{ kind = 'bool'; value = $V; size = 0; text = $(if ($V) { 'true' } else { 'false' }) } }
    if ($V -is [string]) { return [pscustomobject]@{ kind = 'str'; value = $null; size = $V.Length; text = "str:$($V.Length)" } }
    if ($V -is [System.Collections.IDictionary]) { return [pscustomobject]@{ kind = 'obj'; value = $null; size = $V.Count; text = "obj:$($V.Count)" } }
    if ($V -is [System.Collections.IList]) { return [pscustomobject]@{ kind = 'list'; value = $null; size = $V.Count; text = "list:$($V.Count)" } }
    if ($V -is [double]) { return [pscustomobject]@{ kind = 'num'; value = $V; size = 0; text = $V.ToString('R', [Globalization.CultureInfo]::InvariantCulture) } }
    if ($V -is [ValueType] -and $V -is [IFormattable]) { return [pscustomobject]@{ kind = 'num'; value = $V; size = 0; text = $V.ToString($null, [Globalization.CultureInfo]::InvariantCulture) } }
    return [pscustomobject]@{ kind = 'other'; value = $null; size = 0; text = 'other' }
}

# $Root = die Wurzel der Lauf-Daten (API: .data, flatted: Stelle 0); $Flat = die flatted-Liste oder $null (API).
# Liefert @{ nodes = [{ name; runs; status; fields = [{ name; kind; value; size; text }] }]; start_ms; end_ms }.
function Get-ExecShape($Root, $Flat = $null) {
    $rd = Get-ShapeMember $Flat (Get-ShapeMember $Flat $Root 'resultData') 'runData'
    if ($rd -isnot [System.Collections.IDictionary]) { throw 'no_rundata' }
    $start = $null; $end = $null
    $names = [string[]]@($rd.Keys); [Array]::Sort($names, [StringComparer]::Ordinal)
    $nodes = foreach ($n in $names) {
        $runs = Get-ShapeHop $Flat $rd[$n]
        if ($runs -isnot [System.Collections.IList] -or $runs.Count -eq 0) { continue }
        $last = $null
        foreach ($i in 0..($runs.Count - 1)) {
            $run = Get-ShapeItem $Flat $runs $i
            $last = $run
            $t0 = Get-ShapeMember $Flat $run 'startTime'; $dt = Get-ShapeMember $Flat $run 'executionTime'
            if ($t0 -is [ValueType] -and $t0 -isnot [bool]) {
                $s = [double]$t0; $e = $s + $(if ($dt -is [ValueType] -and $dt -isnot [bool]) { [double]$dt } else { 0 })
                if ($null -eq $start -or $s -lt $start) { $start = $s }
                if ($null -eq $end -or $e -gt $end) { $end = $e }
            }
        }
        $st = Get-ShapeMember $Flat $last 'executionStatus'
        $status = if ($null -eq $st) { 'none' } elseif ($st -is [string] -and $st -cmatch '^[a-z]{1,20}$') { $st } else { 'invalid' }
        $json = Get-ShapeMember $Flat (Get-ShapeItem $Flat (Get-ShapeItem $Flat (Get-ShapeMember $Flat (Get-ShapeMember $Flat $last 'data') 'main') 0) 0) 'json'
        $fields = @(if ($json -is [System.Collections.IDictionary]) {
                foreach ($k in @($json.Keys)) {
                    $f = ConvertTo-ShapeValue (Get-ShapeHop $Flat $json[$k])
                    $f | Add-Member -NotePropertyName name -NotePropertyValue $(if ("$k" -cmatch $script:ShapeFieldName) { "$k" } else { 'invalid' }) -PassThru
                }
            })
        [pscustomobject]@{ name = $(if ($n -cmatch $script:ShapeNodeName) { $n } else { 'invalid' }); runs = $runs.Count; status = $status; fields = $fields }
    }
    return [pscustomobject]@{ nodes = @($nodes); start_ms = $start; end_ms = $end }
}

function Get-ShapeField($Shape, [string]$Node, [string]$Field) {
    $nd = @($Shape.nodes | Where-Object { $_.name -ceq $Node })
    if (-not $nd.Count) { return $null }
    return @($nd[0].fields | Where-Object { $_.name -ceq $Field })[0]
}

# Route-Knoten, die liefen (F = keiner, obwohl der Fall Weiterleiten verlangt).
function Get-ShapeRoute($Shape) { return @($Shape.nodes | Where-Object { $_.name -cmatch "^Call 'agent\." } | ForEach-Object { $_.name }) }

# Symptom eines Laufs ohne Route-Knoten, genau eines, in dieser Reihenfolge (Werte, die die Workflows selbst nutzen):
# step_limit (Agent error reply.step_limit), net (Handover check.net oder Relay compose.net_parts >= 1), self_answer, empty_notice, other.
function Get-RouterFailSymptom($Shape) {
    if ((Get-ShapeRoute $Shape).Count) { return 'routed' }
    $is = { param($N, $F, $Want) $x = Get-ShapeField $Shape $N $F; $null -ne $x -and $x.kind -in @('bool', 'num') -and $x.value -eq $Want }
    $num = { param($N, $F) $x = Get-ShapeField $Shape $N $F; if ($x -and $x.kind -eq 'num') { [double]$x.value } else { $null } }
    if (& $is 'Agent error reply' 'step_limit' $true) { return 'step_limit' }
    $netParts = & $num 'Relay compose' 'net_parts'
    if ((& $is 'Handover check' 'net' $true) -or ($null -ne $netParts -and $netParts -ge 1)) { return 'net' }
    $rc = 'Relay compose'
    if ((& $is $rc 'tool_called' $false) -and $netParts -eq 0) {
        if ((& $is $rc 'reply_ok' $true) -and (& $is $rc 'has_text' $true) -and (& $is $rc 'react_only' $false)) { return 'self_answer' }
        $body = Get-ShapeField $Shape $rc 'body'
        if ((& $is $rc 'reply_ok' $false) -and (& $is $rc 'open' $false) -and $body -and $body.kind -eq 'str' -and $body.size -gt 0) { return 'empty_notice' }
    }
    return 'other'
}

function Get-UsageRowField($Row, [string]$Name) {
    if ($Row -is [System.Collections.IDictionary]) { if ($Row.Contains($Name)) { return $Row[$Name] }; return $null }
    $p = $Row.PSObject.Properties[$Name]; if ($p) { return $p.Value }; return $null
}

# Klasse aus den main_route-Zeilen einer gescheiterten Runde (Plan-Tabelle): D Schleife bis zur Schrittgrenze (Symptom step_limit,
# mindestens 3 Zeilen, keine mit tool_miss; vor open geprueft, braucht die Form-Felder nicht; ab 3 Zeilen hat n8n selbst neu gefragt,
# C3 sind genau 2), A letzte Zeile mit Aufruf, B Text statt Aufruf, C3 zwei leere Zeilen (Neuversuch ebenso leer), C1 eine leere
# Zeile mit end_turn, C2 leer mit anderem Ende, X sonst; open, wenn einer Zeile die Felder stop/tool_uses/texts fehlen.
function Get-RouterFailClass([object[]]$Rows, [string]$Symptom = '') {
    $rows = @($Rows | Where-Object { $null -ne $_ })
    if ($Symptom -ceq 'step_limit' -and $rows.Count -ge 3 -and -not @($rows | Where-Object { $null -ne (Get-UsageRowField $_ 'tool_miss') }).Count) { return 'D' }
    if (-not $rows.Count) { return 'X' }
    foreach ($r in $rows) { foreach ($f in @('stop', 'tool_uses', 'texts')) { if ($null -eq (Get-UsageRowField $r $f)) { return 'open' } } }
    $emp = { param($r) [long](Get-UsageRowField $r 'tool_uses') -eq 0 -and [long](Get-UsageRowField $r 'texts') -eq 0 }
    $last = $rows[-1]
    if ([long](Get-UsageRowField $last 'tool_uses') -ge 1) { return 'A' }
    if ([long](Get-UsageRowField $last 'texts') -ge 1) { return 'B' }
    if ($rows.Count -eq 2 -and (& $emp $rows[0]) -and (& $emp $rows[1])) { return 'C3' }
    if ($rows.Count -eq 1 -and (Get-UsageRowField $last 'stop') -ceq 'end_turn') { return 'C1' }
    if ((Get-UsageRowField $last 'stop') -cne 'end_turn') { return 'C2' }
    return 'X'
}

# Block-Arten des Felds blocks; dieselbe Liste (ohne other) ist BLOCK_TYPES in provisioning/llm_gateway/server.js, llm_gateway_test (s10).
$script:UsageBlockKinds = @('thinking', 'redacted_thinking', 'text', 'server_tool_use', 'other')
function Format-UsageShapeRow($Row) {
    $v = { param($N) $x = Get-UsageRowField $Row $N; if ($null -eq $x) { 'missing' } elseif ($x -is [string]) { if ($x -cmatch '^[a-z_]{1,40}$') { $x } else { 'invalid' } } else { [string]$x } }
    $miss = Get-UsageRowField $Row 'tool_miss_name'
    $missText = if ($null -eq (Get-UsageRowField $Row 'tool_miss')) { 'none' } elseif ("$miss" -cmatch $script:ShapeFieldName) { "$miss" } else { 'invalid' }
    $line = "main_route stop=$(& $v 'stop') tool_uses=$(& $v 'tool_uses') texts=$(& $v 'texts') output_tokens=$(& $v 'output_tokens') tool_miss=$missText"
    $b = Get-UsageRowField $Row 'blocks'
    if ($null -eq $b) { return $line }
    # Nur Schluessel der Liste mit ganzen Zahlen; alles andere (fremder Schluessel, Text, kein Objekt) heisst invalid, nie der Wert.
    # Eigene Liste: @() rollt ein einzelnes Paar zu zwei losen Werten auf.
    $pairs = [System.Collections.Generic.List[object[]]]::new()
    if ($b -is [System.Collections.IDictionary]) { foreach ($e in $b.GetEnumerator()) { $pairs.Add([object[]]@("$($e.Key)", $e.Value)) } }
    elseif ($b -is [System.Management.Automation.PSCustomObject]) { foreach ($e in $b.PSObject.Properties) { $pairs.Add([object[]]@($e.Name, $e.Value)) } }
    $ok = $pairs.Count -gt 0
    foreach ($pr in $pairs) { if ($pr[0] -cnotin $script:UsageBlockKinds -or ($pr[1] -isnot [int] -and $pr[1] -isnot [long]) -or $pr[1] -lt 0) { $ok = $false } }
    $text = if ($ok) { @(foreach ($k in $script:UsageBlockKinds) { foreach ($pr in $pairs) { if ($pr[0] -ceq $k) { "${k}:$($pr[1])" } } }) -join ',' } else { 'invalid' }
    return "$line blocks=$text"
}

# Form C2 einer Runde: mindestens eine main_route-Zeile endet mit stop tool_use ohne Werkzeug-Block und ohne Text.
function Test-C2Form([object[]]$Rows) {
    return [bool]@($Rows | Where-Object { $null -ne $_ -and (Get-UsageRowField $_ 'stop') -ceq 'tool_use' -and "$(Get-UsageRowField $_ 'tool_uses')" -ceq '0' -and "$(Get-UsageRowField $_ 'texts')" -ceq '0' }).Count
}

function Format-ExecShape($Shape) {
    $out = foreach ($nd in $Shape.nodes) {
        "node $($nd.name) | runs=$($nd.runs) | status=$($nd.status)"
        foreach ($f in $nd.fields) { "  $($f.name)=$($f.text)" }
    }
    $route = Get-ShapeRoute $Shape
    return @($out) + @("route=$(if ($route.Count) { $route -join ',' } else { 'none' })", "symptom=$(Get-RouterFailSymptom $Shape)")
}

# Form eines Laufs ueber die API (includeData). Fehler nur als Code: not_found, fetch_error, parse_error, no_rundata.
function Get-ExecShapeById([string]$Id, [string]$Url, [string]$ApiKey) {
    if ($Id -notmatch '^\d{1,12}$') { throw 'not_found' }
    try { $resp = Invoke-WebRequest -Uri "$Url/api/v1/executions/$Id`?includeData=true" -Headers @{ 'X-N8N-API-KEY' = $ApiKey } -Method Get }
    catch { if ($_.Exception.Response -and [int]$_.Exception.Response.StatusCode -eq 404) { throw 'not_found' }; throw 'fetch_error' }
    return (Get-ExecShape (Get-ShapeMember $null (ConvertFrom-ShapeJson ([string]$resp.Content)) 'data'))
}

# expect_shape eines Falls: {"<Knoten>": {"<Feld>": "<Text wie exec_shape>"}} gegen die Form des Laufs; je Abweichung eine Meldung
# "Zustand verfehlt: ...". Ein Knoten, der nicht lief, oder ein fehlendes Feld gilt als missing. Ohne Feld keine Meldung.
# Erwartete Werte sind Text ("null", "str:21"); JSON-null oder eine Zahl waere sonst still ein anderer Text -> eigene Meldung.
function Get-ExpectShapeFailures([object]$Expect, [object]$Shape) {
    if ($null -eq $Expect) { return @() }
    $out = @()
    foreach ($nd in $Expect.PSObject.Properties) {
        foreach ($fd in $nd.Value.PSObject.Properties) {
            if ($fd.Value -isnot [string]) { $out += "expect_shape ungueltig: $($nd.Name).$($fd.Name) ist kein Text (z. B. ""null"" statt null)"; continue }
            $x = Get-ShapeField $Shape $nd.Name $fd.Name
            $got = if ($null -eq $x) { 'missing' } else { "$($x.text)" }
            if ($got -cne "$($fd.Value)") { $out += "Zustand verfehlt: $($nd.Name).$($fd.Name)=$got (erwartet $($fd.Value))" }
        }
    }
    return $out
}

# Zaehlung des Weiterleitens ueber Runden (conversation_test, auch mit -Repeat). Eine Zeile je Fall (Id ohne #<lauf>).
# $Row: {id, wants_route, status, route (Liste), symptom, class, wrong, state_miss}. F = Runde verlangt Weiterleiten und kein Route-Knoten lief;
# eine Runde mit state_miss (expect_shape verfehlt) lief im falschen Zustand: sie zaehlt nur als "Zustand verfehlt", nie zu F oder Klasse,
# auch vor Timeout (ein unfertiger Lauf im falschen Zustand sagt nichts ueber das Weiterleiten);
# getrennt und nicht als F zaehlen ein unfertiger Lauf (Timeout: Status timeout, running, new oder waiting; Wait-ExecResolvingGates gibt
# nach der Frist den laufenden Lauf zurueck) und eine Runde, deren Form nicht lesbar war (symptom unread). $Planned = alle geplanten Ids:
# ein Lauf ohne Runde (Abbruch, Kostengrenze) steht als "ohne Ergebnis". Gueltig = fertig, gelesen, Zustand getroffen; Netz = Runde mit
# Handover check.net (Merkmal neben dem Symptom, aendert F und Klasse nicht).
# Danach eine Zeile "alle Faelle des Aufrufs" mit den Klassen je Symptom und dem Ergebnis der Entscheidungs-Tabelle:
# unter -MinValid gueltigen Runden "nicht auswertbar"; sonst je Symptom mit F >= 2 "Ursache belegt" fuer eine Klasse ausser X und open mit
# mindestens 2/3 seiner gescheiterten Runden, ohne solche "dazwischen", mit F <= 1 "nicht nachgestellt"; Timeouts stehen dahinter.
$script:UnfinishedRunStatus = @('timeout', 'running', 'new', 'waiting')
function Get-RouterFailSummary([object[]]$Row, [string[]]$Planned = @(), [int]$MinValid = 0) {
    $Row = @($Row | Where-Object { $null -ne $_ })
    $base = { param($i) ([string]$i -split '#')[0] }
    $ids = [System.Collections.Generic.List[string]]::new()
    foreach ($i in @(@($Planned) + @($Row.id))) { $b = & $base $i; if ($b -and -not $ids.Contains($b)) { $ids.Add($b) } }
    $tally = {
        param($Items)
        $n = [System.Collections.Generic.SortedDictionary[string, int]]::new([StringComparer]::Ordinal)
        foreach ($x in @($Items)) { $k = [string]$x; if (-not $k) { $k = '-' }; $n[$k] = 1 + $(if ($n.ContainsKey($k)) { $n[$k] } else { 0 }) }
        , $n
    }
    $count = { param($Items) (@((& $tally $Items).GetEnumerator() | ForEach-Object { "$($_.Key) $($_.Value)" }) -join ', ') }
    $part = {
        param($Rs)
        $miss = @($Rs | Where-Object { $_.PSObject.Properties['state_miss'] -and [bool]$_.state_miss })
        $done = @($Rs | Where-Object { $_ -notin $miss -and $_.status -notin $script:UnfinishedRunStatus })
        $read = @($done | Where-Object { $_.symptom -cne 'unread' })
        [pscustomobject]@{
            n = $Rs.Count; miss = $miss.Count; read = $read; unread = @($done | Where-Object { $_.symptom -ceq 'unread' }).Count
            timeout = @($Rs | Where-Object { $_ -notin $miss -and $_.status -in $script:UnfinishedRunStatus }).Count
            f = @($read | Where-Object { @($_.route).Count -eq 0 }); wrong = @($read | Where-Object { $_.wrong }).Count
            net = @($read | Where-Object { $_.PSObject.Properties['net'] -and [bool]$_.net }).Count
        }
    }
    $tail = { param($P, $NoResult) ", falsch geroutet $($P.wrong), Timeout $($P.timeout)$(if ($NoResult) { ", ohne Ergebnis $NoResult" })$(if ($P.unread) { ", nicht gelesen $($P.unread)" })$(if ($P.miss) { ", Zustand verfehlt $($P.miss)" })$(if ($P.net) { ", Netz $($P.net)" })" }
    foreach ($b in $ids) {
        $p = & $part @($Row | Where-Object { (& $base $_.id) -ceq $b -and $_.wants_route })
        $noResult = @($Planned | Where-Object { (& $base $_) -ceq $b -and $_ -cnotin @($Row.id) }).Count
        $sym = & $count @($p.f | ForEach-Object { $_.symptom })
        $cls = & $count @($p.f | ForEach-Object { $_.class })
        "${b}: n=$($p.n), gueltig $($p.read.Count), F=$($p.f.Count) (Symptome: $(if ($sym) { $sym } else { '-' }); Klassen: $(if ($cls) { $cls } else { '-' }))$(& $tail $p $noResult)"
    }
    $p = & $part @($Row | Where-Object { $_.wants_route })
    $noResult = @($Planned | Where-Object { $_ -cnotin @($Row.id) }).Count
    $bySym = & $tally @($p.f | ForEach-Object { $_.symptom })
    $perSym = @(foreach ($s in $bySym.Keys) { "${s}: $(& $count @($p.f | Where-Object { ([string]$_.symptom -replace '^$', '-') -ceq $s } | ForEach-Object { $_.class }))" })
    $verdict = if ($MinValid -le 0) { 'ohne Mindestzahl (-MinValid)' }
    elseif ($p.read.Count -lt $MinValid) { "nicht auswertbar (gueltig $($p.read.Count) von mindestens $MinValid)" }
    elseif (-not $bySym.Count) { 'nicht nachgestellt' }
    else {
        (@(foreach ($s in $bySym.Keys) {
                    $fs = $bySym[$s]
                    if ($fs -lt 2) { "$s nicht nachgestellt"; continue }
                    $byCls = & $tally @($p.f | Where-Object { ([string]$_.symptom -replace '^$', '-') -ceq $s } | ForEach-Object { $_.class })
                    $hit = @($byCls.Keys | Where-Object { $_ -cnotin @('X', 'open', '-') -and 3 * $byCls[$_] -ge 2 * $fs })
                    if ($hit.Count) { "$s Ursache belegt (Klasse $($hit[0]))" } else { "$s dazwischen" }
                }) -join ', ')
    }
    if ($p.timeout) { $verdict += ", dazu $($p.timeout) $(if ($p.timeout -eq 1) { 'Timeout' } else { 'Timeouts' })" }
    # Form C2 nur ueber gueltige Runden: weitergeleitet trotz der Form (Neuversuch half) oder gescheitert, je mit der Zahl der
    # main_route-Zeilen (1 = kein Neuversuch, 2 = Neuversuch lief und war wieder leer); anderes Scheitern = F ohne die Form.
    $isC2 = { param($x) $x.PSObject.Properties['c2_form'] -and [bool]$x.c2_form }
    $c2 = @($p.read | Where-Object { & $isC2 $_ })
    $c2Fail = @($c2 | Where-Object { @($_.route).Count -eq 0 })
    $c2Rows = if ($c2Fail.Count) { " (main_route-Zeilen: $(@($c2Fail | ForEach-Object { "$($_.id) $(if ($_.PSObject.Properties['main_rows']) { [int]$_.main_rows } else { '?' })" }) -join ', '))" } else { '' }
    $c2Text = ", Form C2 $($c2.Count), davon weitergeleitet $(($c2 | Where-Object { @($_.route).Count -gt 0 } | Measure-Object).Count), davon gescheitert $($c2Fail.Count)$c2Rows, anderes Scheitern $(@($p.f | Where-Object { -not (& $isC2 $_) }).Count)"
    "alle Faelle des Aufrufs: n=$($p.n), gueltig $($p.read.Count), F=$($p.f.Count) (Symptome: $(if ($bySym.Count) { & $count @($p.f | ForEach-Object { $_.symptom }) } else { '-' }); Klassen je Symptom: $(if ($perSym.Count) { $perSym -join '; ' } else { '-' }))$(& $tail $p $noResult)$c2Text | Ergebnis: $verdict"
}

& {
    $r = { param($Id, $Route, $Sym, $Cls, $Status = 'success', $Wrong = $false) [pscustomobject]@{ id = $Id; wants_route = $true; status = $Status; route = $Route; symptom = $Sym; class = $Cls; wrong = $Wrong } }
    $rows = @(
        (& $r 'cr01#1' @("Call 'agent.finance'") 'routed' ''),
        (& $r 'cr01#2' @() 'self_answer' 'B'),
        (& $r 'cr01#3' @() 'net' 'C1'),
        (& $r 'cr02#1' @() '' '' 'timeout'),
        (& $r 'cr02#2' @("Call 'agent.monitor'") 'routed' '' 'success' $true),
        (& $r 'cr02#3' @() 'other' 'X' 'running'),
        (& $r 'cr03#1' @() 'unread' 'C1'),
        [pscustomobject]@{ id = 'cr04#1'; wants_route = $false; status = 'success'; route = @(); symptom = 'self_answer'; class = 'B'; wrong = $false }
    )
    $got = @(Get-RouterFailSummary $rows @('cr01#1', 'cr01#2', 'cr01#3', 'cr02#1', 'cr02#2', 'cr02#3', 'cr02#4', 'cr03#1', 'cr04#1')) -join '|'
    $want = 'cr01: n=3, gueltig 3, F=2 (Symptome: net 1, self_answer 1; Klassen: B 1, C1 1), falsch geroutet 0, Timeout 0|' +
        'cr02: n=3, gueltig 1, F=0 (Symptome: -; Klassen: -), falsch geroutet 1, Timeout 2, ohne Ergebnis 1|' +
        'cr03: n=1, gueltig 0, F=0 (Symptome: -; Klassen: -), falsch geroutet 0, Timeout 0, nicht gelesen 1|' +
        'cr04: n=0, gueltig 0, F=0 (Symptome: -; Klassen: -), falsch geroutet 0, Timeout 0|' +
        'alle Faelle des Aufrufs: n=7, gueltig 4, F=2 (Symptome: net 1, self_answer 1; Klassen je Symptom: net: C1 1; self_answer: B 1), falsch geroutet 1, Timeout 2, ohne Ergebnis 1, nicht gelesen 1, Form C2 0, davon weitergeleitet 0, davon gescheitert 0, anderes Scheitern 2 | Ergebnis: ohne Mindestzahl (-MinValid), dazu 2 Timeouts'
    if ($got -cne $want) { throw "SELBST-ASSERT Get-RouterFailSummary: '$got'" }
}

# Selbst-Assert Netz-Merkmal und Ergebnis der Entscheidungs-Tabelle: Klasse je Symptom,
# 2/3 seiner gescheiterten Runden ohne X und open, F >= 2 je Symptom, Mindestzahl gueltiger Runden ueber alle Faelle des Aufrufs.
& {
    $r = { param($Id, $Sym, $Cls, $Net = $false, $Status = 'success') [pscustomobject]@{ id = $Id; wants_route = $true; status = $Status; route = $(if ($Sym -ceq 'routed') { @("Call 'agent.finance'") } else { @() }); symptom = $Sym; class = $Cls; wrong = $false; net = $Net } }
    $all = { param($Rows, $Min) @(Get-RouterFailSummary $Rows -MinValid $Min)[-1] }
    $cases = @(
        @('Netz an der Schrittgrenze', @((& $r 'cr03#1' 'step_limit' 'D' $true), (& $r 'cr03#2' 'routed' '')), 2,
            'alle Faelle des Aufrufs: n=2, gueltig 2, F=1 (Symptome: step_limit 1; Klassen je Symptom: step_limit: D 1), falsch geroutet 0, Timeout 0, Netz 1, Form C2 0, davon weitergeleitet 0, davon gescheitert 0, anderes Scheitern 1 | Ergebnis: step_limit nicht nachgestellt'),
        @('gemischte Symptome', @((& $r 'cr01#1' 'step_limit' 'D'), (& $r 'cr01#2' 'step_limit' 'D'), (& $r 'cr01#3' 'step_limit' 'D'), (& $r 'cr01#4' 'step_limit' 'X'),
                (& $r 'cr02#1' 'self_answer' 'B'), (& $r 'cr02#2' 'routed' ''), (& $r 'cr02#3' 'routed' ''), (& $r 'cr02#4' 'routed' '')), 8,
            'alle Faelle des Aufrufs: n=8, gueltig 8, F=5 (Symptome: self_answer 1, step_limit 4; Klassen je Symptom: self_answer: B 1; step_limit: D 3, X 1), falsch geroutet 0, Timeout 0, Form C2 0, davon weitergeleitet 0, davon gescheitert 0, anderes Scheitern 5 | Ergebnis: self_answer nicht nachgestellt, step_limit Ursache belegt (Klasse D)'),
        @('keine Klasse mit 2/3', @((& $r 'cr01#1' 'self_answer' 'B'), (& $r 'cr01#2' 'self_answer' 'C1'), (& $r 'cr01#3' 'self_answer' 'X')), 3,
            'alle Faelle des Aufrufs: n=3, gueltig 3, F=3 (Symptome: self_answer 3; Klassen je Symptom: self_answer: B 1, C1 1, X 1), falsch geroutet 0, Timeout 0, Form C2 0, davon weitergeleitet 0, davon gescheitert 0, anderes Scheitern 3 | Ergebnis: self_answer dazwischen'),
        @('X zaehlt nicht als Ursache', @((& $r 'cr01#1' 'other' 'X'), (& $r 'cr01#2' 'other' 'X'), (& $r 'cr01#3' 'other' 'open')), 3,
            'alle Faelle des Aufrufs: n=3, gueltig 3, F=3 (Symptome: other 3; Klassen je Symptom: other: X 2, open 1), falsch geroutet 0, Timeout 0, Form C2 0, davon weitergeleitet 0, davon gescheitert 0, anderes Scheitern 3 | Ergebnis: other dazwischen'),
        @('zu wenig gueltige Runden', @((& $r 'cr03#1' 'routed' ''), (& $r 'cr03#2' '' '' $false 'timeout')), 2,
            'alle Faelle des Aufrufs: n=2, gueltig 1, F=0 (Symptome: -; Klassen je Symptom: -), falsch geroutet 0, Timeout 1, Form C2 0, davon weitergeleitet 0, davon gescheitert 0, anderes Scheitern 0 | Ergebnis: nicht auswertbar (gueltig 1 von mindestens 2), dazu 1 Timeout'),
        @('ohne Fehler, mit Timeouts', @((& $r 'cr03#1' 'routed' ''), (& $r 'cr03#2' '' '' $false 'timeout'), (& $r 'cr03#3' '' '' $false 'running')), 1,
            'alle Faelle des Aufrufs: n=3, gueltig 1, F=0 (Symptome: -; Klassen je Symptom: -), falsch geroutet 0, Timeout 2, Form C2 0, davon weitergeleitet 0, davon gescheitert 0, anderes Scheitern 0 | Ergebnis: nicht nachgestellt, dazu 2 Timeouts')
    )
    foreach ($c in $cases) {
        $got = & $all $c[1] $c[2]
        if ($got -cne $c[3]) { throw "SELBST-ASSERT Get-RouterFailSummary ($($c[0])): '$got'" }
    }
    $one = @(Get-RouterFailSummary @((& $r 'cr03#1' 'step_limit' 'D' $true), (& $r 'cr03#2' 'routed' '')))[0]
    if ($one -cne 'cr03: n=2, gueltig 2, F=1 (Symptome: step_limit 1; Klassen: D 1), falsch geroutet 0, Timeout 0, Netz 1') { throw "SELBST-ASSERT Get-RouterFailSummary (Netz je Fall): '$one'" }
}

# Selbst-Assert Klasse D und Zustand: synthetische main_route-Zeilen (Plan-Nachtrag, Klasse D) und expect_shape gegen eine Lauf-Form.
& {
    $row = { param($Stop, $Uses, $Texts, $Miss = $null) $o = [ordered]@{ wf = 'agent.orchestrator.main_route'; output_tokens = 180 }
        if ($null -ne $Stop) { $o.stop = $Stop; $o.tool_uses = $Uses; $o.texts = $Texts }
        if ($Miss) { $o.tool_miss = $Miss }; [pscustomobject]$o }
    $six = @(1..6 | ForEach-Object { & $row 'end_turn' 0 1 })
    $sixMiss = @(1..6 | ForEach-Object { & $row 'tool_use' 1 0 'unknown_tool' })
    $sixOld = @(1..6 | ForEach-Object { & $row $null 0 0 })
    $two = @((& $row 'end_turn' 0 0), (& $row 'end_turn' 0 0))
    $three = @(1..3 | ForEach-Object { & $row 'end_turn' 0 1 })
    $sixUse = @(1..6 | ForEach-Object { & $row 'tool_use' 1 0 })
    $checks = @(
        @('6 Zeilen mit tool_uses 1 ohne tool_miss an der Schrittgrenze -> D (Aufruf wiederholt)', $sixUse, 'step_limit', 'D'),
        @('6 Zeilen ohne tool_miss an der Schrittgrenze -> D', $six, 'step_limit', 'D'),
        @('6 Zeilen mit tool_miss an der Schrittgrenze -> A', $sixMiss, 'step_limit', 'A'),
        @('2 leere Zeilen an der Schrittgrenze -> C3', $two, 'step_limit', 'C3'),
        @('3 Zeilen ohne tool_miss an der Schrittgrenze -> D', $three, 'step_limit', 'D'),
        @('6 Zeilen ohne Form-Felder an der Schrittgrenze -> D (vor open)', $sixOld, 'step_limit', 'D'),
        @('6 Zeilen ohne tool_miss, anderes Symptom -> B', $six, 'self_answer', 'B'),
        @('6 Zeilen ohne tool_miss, ohne Symptom -> B', $six, '', 'B')
    )
    foreach ($c in $checks) {
        $got = Get-RouterFailClass $c[1] -Symptom $c[2]
        if ($got -cne $c[3]) { throw "SELBST-ASSERT Get-RouterFailClass: $($c[0]) ergab '$got'." }
    }
    $f = { param($N, $Fields) [pscustomobject]@{ name = $N; runs = 1; status = 'success'; fields = @($Fields.GetEnumerator() | ForEach-Object { [pscustomobject]@{ name = $_.Key; text = $_.Value } }) } }
    $shape = [pscustomobject]@{ nodes = @((& $f 'Interview pin' ([ordered]@{ interview_advisor = 'null'; open_prompt_agent = 'str:21' })), (& $f 'Followup pin' ([ordered]@{ followup_agent = 'null' }))) }
    $exp = { param($Json) $Json | ConvertFrom-Json }
    $shapeChecks = @(
        @('alle Werte gleich -> gruen', (& $exp '{"Interview pin":{"interview_advisor":"null","open_prompt_agent":"str:21"},"Followup pin":{"followup_agent":"null"}}'), 0),
        @('ein Wert anders -> rot', (& $exp '{"Interview pin":{"open_prompt_agent":"null"}}'), 1),
        @('Laenge anders -> rot', (& $exp '{"Interview pin":{"open_prompt_agent":"str:13"}}'), 1),
        @('Feld fehlt -> rot', (& $exp '{"Interview pin":{"paused_advisor":"str:21"}}'), 1),
        @('Knoten lief nicht -> rot', (& $exp '{"Onboarding pin":{"onboarding_in_progress":"false"}}'), 1),
        @('ohne Feld -> gruen', $null, 0),
        @('JSON-null statt Text -> rot', (& $exp '{"Followup pin":{"followup_agent":null}}'), 1)
    )
    foreach ($c in $shapeChecks) {
        $got = @(Get-ExpectShapeFailures $c[1] $shape)
        if ($got.Count -ne $c[2]) { throw "SELBST-ASSERT Get-ExpectShapeFailures: $($c[0]) ($($got -join '; '))." }
    }
    if (-not ([string]@(Get-ExpectShapeFailures (& $exp '{"Interview pin":{"paused_advisor":"str:21"}}') $shape)[0]).StartsWith('Zustand verfehlt: ')) { throw 'SELBST-ASSERT Get-ExpectShapeFailures: Meldung ohne Zustand verfehlt.' }
    $sr = { param($Id, $Sym, $Cls, $Miss) [pscustomobject]@{ id = $Id; wants_route = $true; status = 'success'; route = @(); symptom = $Sym; class = $Cls; wrong = $false; state_miss = $Miss } }
    $got = @(Get-RouterFailSummary @((& $sr 'cr06#1' 'self_answer' 'B' $false), (& $sr 'cr06#2' 'self_answer' 'B' $true), (& $sr 'cr06#3' 'step_limit' 'D' $true))) -join '|'
    if ($got -cne ('cr06: n=3, gueltig 1, F=1 (Symptome: self_answer 1; Klassen: B 1), falsch geroutet 0, Timeout 0, Zustand verfehlt 2|' +
            'alle Faelle des Aufrufs: n=3, gueltig 1, F=1 (Symptome: self_answer 1; Klassen je Symptom: self_answer: B 1), falsch geroutet 0, Timeout 0, Zustand verfehlt 2, Form C2 0, davon weitergeleitet 0, davon gescheitert 0, anderes Scheitern 1 | Ergebnis: ohne Mindestzahl (-MinValid)')) { throw "SELBST-ASSERT Get-RouterFailSummary (Zustand verfehlt): '$got'" }
}

# Selbst-Assert Feld blocks in der Aufzeichnung, Form C2 einer Runde und ihre Zaehlung ueber die gueltigen Runden.
& {
    $base = 'main_route stop=tool_use tool_uses=0 texts=0 output_tokens=75 tool_miss=none'
    $row = { param($Blocks) $o = [ordered]@{ wf = 'agent.orchestrator.main_route'; stop = 'tool_use'; tool_uses = 0; texts = 0; output_tokens = 75 }; if ($null -ne $Blocks) { $o.blocks = $Blocks }; $o }
    $fmt = @(
        @('ohne blocks', (& $row $null), $base),
        @('blocks vollstaendig', (& $row ([ordered]@{ thinking = 1; redacted_thinking = 0; text = 0; server_tool_use = 0; other = 1 })), "$base blocks=thinking:1,redacted_thinking:0,text:0,server_tool_use:0,other:1"),
        @('blocks aus JSON', ('{"wf":"agent.orchestrator.main_route","stop":"tool_use","tool_uses":0,"texts":0,"output_tokens":75,"blocks":{"other":2,"thinking":1}}' | ConvertFrom-Json), "$base blocks=thinking:1,other:2"),
        @('eine Art', (& $row ([ordered]@{ thinking = 1 })), "$base blocks=thinking:1"),
        @('eine Art aus JSON', ('{"stop":"tool_use","tool_uses":0,"texts":0,"output_tokens":75,"blocks":{"other":3}}' | ConvertFrom-Json), "$base blocks=other:3"),
        @('fremder Schluessel', (& $row ([ordered]@{ thinking = 1; leaked_word = 1 })), "$base blocks=invalid"),
        @('nur fremder Schluessel', (& $row ([ordered]@{ leaked_word = 1 })), "$base blocks=invalid"),
        @('Text statt Zahl', (& $row ([ordered]@{ thinking = 'x' })), "$base blocks=invalid"),
        @('kein Objekt', (& $row 'thinking'), "$base blocks=invalid"),
        @('leeres Objekt', (& $row ([ordered]@{})), "$base blocks=invalid")
    )
    foreach ($c in $fmt) { $got = Format-UsageShapeRow $c[1]; if ($got -cne $c[2]) { throw "SELBST-ASSERT Format-UsageShapeRow ($($c[0])): '$got'" } }
    $u = { param($Stop, $Uses, $Texts) [ordered]@{ stop = $Stop; tool_uses = $Uses; texts = $Texts } }
    $c2Checks = @(
        @('leere tool_use-Zeile, dann Text', @((& $u 'tool_use' 0 0), (& $u 'end_turn' 0 1)), $true),
        @('tool_use mit Aufruf', @((& $u 'tool_use' 1 0)), $false),
        @('tool_use mit Text', @((& $u 'tool_use' 0 1)), $false),
        @('end_turn leer', @((& $u 'end_turn' 0 0)), $false),
        @('ohne Form-Felder', @([ordered]@{ output_tokens = 5 }), $false),
        @('keine Zeile', @(), $false)
    )
    foreach ($c in $c2Checks) { if ((Test-C2Form $c[1]) -ne $c[2]) { throw "SELBST-ASSERT Test-C2Form: $($c[0])" } }
    $r = { param($Id, $C2, $Routed, $Sym, $Cls, $Rows, $Status = 'success', $Miss = $false)
        [pscustomobject]@{ id = $Id; wants_route = $true; status = $Status; route = $(if ($Routed) { @("Call 'agent.finance'") } else { @() }); symptom = $Sym; class = $Cls; wrong = $false; state_miss = $Miss; net = $false; c2_form = $C2; main_rows = $Rows } }
    $rows = @(
        (& $r 'cr01#1' $true $true 'routed' '' 2),
        (& $r 'cr01#2' $true $false 'empty_notice' 'C2' 1),
        (& $r 'cr03#1' $true $false 'net' 'C3' 2),
        (& $r 'cr01#3' $false $false 'self_answer' 'B' 1),
        (& $r 'cr01#4' $true $false 'empty_notice' 'C2' 1 'success' $true),
        (& $r 'cr03#2' $true $false '' '' 1 'timeout')
    )
    $got = @(Get-RouterFailSummary $rows)[-1]
    $want = 'alle Faelle des Aufrufs: n=6, gueltig 4, F=3 (Symptome: empty_notice 1, net 1, self_answer 1; Klassen je Symptom: empty_notice: C2 1; net: C3 1; self_answer: B 1), falsch geroutet 0, Timeout 1, Zustand verfehlt 1, Form C2 3, davon weitergeleitet 1, davon gescheitert 2 (main_route-Zeilen: cr01#2 1, cr03#1 2), anderes Scheitern 1 | Ergebnis: ohne Mindestzahl (-MinValid), dazu 1 Timeout'
    if ($got -cne $want) { throw "SELBST-ASSERT Get-RouterFailSummary (Form C2): '$got'" }
    # Grenze von -Repeat in conversation_test: 60 Runden je Fall braucht ein Arm in einem Aufruf (Summe vom Werkzeug); gegen hohe
    # Kosten schuetzt -MaxCostUsd. Gelesen aus der Datei (Parser), ohne sie zu starten.
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $PSScriptRoot '..\..\conversation_test.ps1'), [ref]$null, [ref]$null)
    $rp = @($ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -ceq 'Repeat' })
    $vr = @($rp | ForEach-Object { $_.Attributes } | Where-Object { $_.TypeName.Name -ceq 'ValidateRange' })
    if ($vr.Count -ne 1 -or (@($vr[0].PositionalArguments | ForEach-Object { "$($_.Value)" }) -join ',') -cne '1,60') { throw 'SELBST-ASSERT conversation_test: -Repeat traegt nicht ValidateRange(1, 60).' }
}
