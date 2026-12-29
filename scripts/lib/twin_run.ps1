#Requires -Version 7.6
# twin_run.ps1 -- Zwillings-Lauf: derselbe Auftrag unter n8n und im Dienst kern, vom selben Datenbestand aus. Einziger Lader:
# scripts/infra_test.ps1 -Twin (Aufruf und Felder der Faelle im Kopf dort). Die Funktionen lesen dessen Variablen ($conn, $wfMap, $Twin ...)
# und den Test-Dienst aus test_stack.ps1. $RealLlm = Lauf mit dem echten Modell: nur a und k, statt des Vergleichs ein Buendel fuer judge_eval. Auswahl und Teile (Get-TwinPlan) rechnen ohne Verbund: run_free_gates_filter_test.ps1 prueft sie so.
$TwinBase   = '/tmp/twin_base.sql'   # im Postgres-Container
$TwinFields = @('id', 'name', 'task', 'chat_id', 'chat_history', 'expect_handover', 'expect_handover_target', 'expected_behavior', 'expected_tool', 'expected_tool_args', 'notes',
    'precondition_sql', 'setup_sql', 'teardown_sql', 'timeout_s', 'verify_sql', 'expect', 'is_negative', 'adjust', 'outcome', 'scenarios', 'red', 'expect_red', 'extra_message',
    'gate', 'onboarding', 'package_onboarding', 'card_picture', 'requires', 'agent',
    # Angaben fuer die Urteile der bezahlten Suiten und der Schreib-Probe im Dienst, hier ohne Wirkung.
    'sent', 'tolerated_tools', 'expected_card_contains', 'fixed_date_reason', 'plan_readiness_reason', 'sentinel_accounts')
# n8n haelt seine Tabellen in public; alles andere gehoert dem Bot.
$TwinTables = "FROM pg_tables WHERE schemaname NOT IN ('public', 'information_schema') AND schemaname !~ '^pg_'"

# Erstes Element von twin_cases.json, ohne id und darum fuer jeden anderen Leser kein Fall. Agents = { Fall-Datei ohne .json: Agent }, der erste
# gilt fuer twin_cases; Approve = Karten der Dateien ohne Schreib-Probe bekommen Ja statt Nein; Calibrate, Skip wie im Kopf von infra_test.ps1.
function Get-TwinSettings([string]$Package) {
    $manifest = [System.IO.File]::ReadAllText((Join-Path $RepoRoot 'packages' $Package 'manifest.json'), $Utf8NoBom) | ConvertFrom-Json
    if ($manifest.runtime -ceq 'kern') { throw "-Twin ${Package}: '$Package' laeuft nur noch im Dienst kern (Manifest runtime), die n8n-Seite des Vergleichs gibt es nicht mehr. Seine Faelle fahren provisioning/kern/test.ps1 -Only cases,e2e_runner,$Package." }
    $s = @([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'tests/agent' $Package 'twin_cases.json'), $Utf8NoBom) | ConvertFrom-Json)[0]
    if ($s.id -or -not $s.agents -or -not $s.calibrate) { throw "twin_cases.json (${Package}): das erste Element nennt agents und calibrate, ohne id." }
    $agents = [ordered]@{}; foreach ($p in $s.agents.PSObject.Properties) { $agents[$p.Name] = [string]$p.Value }
    [pscustomobject]@{ Agents = $agents; Approve = [bool]$s.approve; Calibrate = @($s.calibrate); Skip = @(if ($s.skip) { $s.skip.PSObject.Properties.Name }) }
}
function Get-TwinCases([string]$Package) {
    $set = Get-TwinSettings $Package
    $e2eScenarios = @([System.IO.File]::ReadAllText((Join-Path $RepoRoot 'provisioning/kern/test/fixtures/cases/e2e_scenarios.json'), $Utf8NoBom) | ConvertFrom-Json)
    $seen = @{}
    foreach ($suite in @($set.Agents.Keys) + 'twin_cases') {
        foreach ($raw in Get-SuiteCases (Join-Path $RepoRoot 'tests/agent' $Package "$suite.json")) {
            $c = Resolve-DatePlaceholderDeep -Obj $raw
            $odd = @($c.PSObject.Properties.Name | Where-Object { $_ -cnotin $TwinFields -and $_ -notlike '_*' })
            if ($odd.Count) { throw "$suite $($c.id): unbekannte Angabe $($odd -join ', ')" }
            if ($seen[$c.id]) { throw "Fall-id '$($c.id)' doppelt: $($seen[$c.id]) und $suite" }
            $seen[$c.id] = $suite
            if ($c.outcome -and $c.outcome -cnotin @('approved', 'declined', 'expired')) { throw "$suite $($c.id): outcome '$($c.outcome)' unbekannt" }
            if ($c.adjust -and -not $c.adjust.text) { throw "$suite $($c.id): adjust ohne text" }
            if ($c.red -and -not ($c.expect_red -and ($c.scenarios -or $c.extra_message))) { throw "$suite $($c.id): red braucht expect_red und scenarios oder extra_message" }
            if (-not $c.red -and -not $c.task) { throw "$suite $($c.id): ohne task" }
            if ($c.gate -and ($c.gate -cnotin @('agent', 'dispatcher') -or $c.outcome -or $c.expected_tool)) { throw "$suite $($c.id): gate ist agent oder dispatcher, ohne outcome und expected_tool" }
            $e2e = $suite -like '*e2e_cases'
            $agent = if ($c.agent) { [string]$c.agent } elseif ($suite -eq 'twin_cases') { @($set.Agents.Values)[0] } else { $set.Agents[$suite] }
            if ($agent -cnotin @($set.Agents.Values)) { throw "$suite $($c.id): Agent '$agent' steht nicht unter agents" }
            [pscustomobject]@{ Id = [string]$c.id; Case = $c; Agent = $agent; Suite = $suite
                # Ohne outcome wie die Treiber der zwei Fall-Arten: Schreib-Probe Ja, sonst Nein; darauf sind auch die Rubriken geschrieben.
                Outcome = $(if ($c.outcome) { [string]$c.outcome } elseif ($e2e -or ($set.Approve -and -not $RealLlm)) { 'approved' } else { 'declined' })
                Scenarios = @(if ($c.scenarios) { $c.scenarios } elseif ($e2e) { $e2eScenarios }) }
        }
    }
}
# Die genannten Faelle; ein Fall mit eingebautem Fehler (red = id seines Vorbilds) braucht den Durchgang a des Vorbilds.
function Select-TwinCases([object[]]$All, [string[]]$Want) {
    $missing = @($Want | Where-Object { $_ -notin @($All.Id) })
    if ($missing.Count) { throw "Testfall nicht gefunden: $($missing -join ', ')." }
    $picked = @($All | Where-Object { $_.Id -in $Want })
    foreach ($r in $picked | Where-Object { $_.Case.red }) { if ($r.Case.red -notin $Want) { throw "$($r.Id) braucht den Fall $($r.Case.red) im selben Lauf." } }
    return $picked
}
# Geschaetzte Sekunden eines Falls samt Eichung und eingebauten Fehlern, gemessen je Durchgang mit Vergleich: n8n 6, Dienst 8. Abgelaufene Karten
# bemerkt n8n nur etwa jede Minute, der Dienst alle 15 s; Anpassen sind zwei Auftraege.
function Get-TwinSeconds($Item, [object[]]$All, [string[]]$Calibrate) {
    $n8n = 1 + [int]($Item.Id -in $Calibrate); $reds = @($All | Where-Object { $_.Case.red -eq $Item.Id }).Count
    $s = 6 * ($n8n + $reds) + 8
    if ($Item.Outcome -eq 'expired') { $s += 40 * $n8n + 12 }
    if ($Item.Case.adjust) { $s += 8 * ($n8n + 1) }
    return $s
}
# Plan eines Laufs: Faelle in Reihenfolge der Dateien, dazu ihre eingebauten Fehler. Ohne $Want alle ausser skip. $Shard k/n: der laengste Fall
# zuerst in den bisher kuerzesten Teil (bei Gleichstand der vordere); jeder Teil rechnet dieselbe Aufteilung, also liegt jeder Fall in genau einem.
function Get-TwinPlan([string]$Package, [string[]]$Want, [string]$Shard) {
    if ($Want -and $Shard) { throw '-Case geht nicht zusammen mit -Shard.' }
    $all = @(Get-TwinCases $Package)
    $set = Get-TwinSettings $Package
    $odd = @($set.Calibrate + $set.Skip | Where-Object { $_ -cnotin @($all | Where-Object { -not $_.Case.red }).Id })
    if ($odd.Count) { throw "twin_cases.json (${Package}): calibrate oder skip nennt unbekannte Faelle: $($odd -join ', ')" }
    $picked = @(Select-TwinCases $all $(if ($Want) { $Want } else { @($all | Where-Object { $_.Id -cnotin $set.Skip -and -not ($RealLlm -and $_.Suite -eq 'twin_cases') }).Id }))
    if ($RealLlm -and @($picked | Where-Object { $_.Suite -eq 'twin_cases' }).Count) { throw '-RealLlm: Die Faelle aus twin_cases.json sind fuer die Attrappe geschrieben.' }
    $items = @($picked | Where-Object { -not $_.Case.red })
    if ($Shard) {
        if ($Shard -notmatch '^[1-9][0-9]*/([1-9][0-9]*)$') { throw "-Shard '$Shard' ungueltig (k/n)." }
        $n = [int]$Matches[1]; $sum = [int[]]::new($n); $order = [string[]]@($items.Id); $bucket = @{}
        $sorted = @($items | Sort-Object @{ Expression = { Get-TwinSeconds $_ $all $set.Calibrate }; Descending = $true }, @{ Expression = { [array]::IndexOf($order, $_.Id) } })
        foreach ($item in $sorted) {
            $at = [array]::IndexOf($sum, [int]($sum | Measure-Object -Minimum).Minimum)
            $sum[$at] += Get-TwinSeconds $item $all $set.Calibrate; $bucket[$item.Id] = $at
        }
        $mine = Select-TestShard -Items @(0..($n - 1)) -Shard $Shard
        $items = @($items | Where-Object { $bucket[$_.Id] -eq $mine })
        if (-not $items.Count) { throw "-Shard ${Shard}: kein Fall in diesem Teil, weniger Teile nehmen." }
    }
    # Test, nicht Item: $Plan.Item waere der Zugriff auf Elemente der Liste.
    foreach ($item in $items) {
        [pscustomobject]@{ Test = $item; Calibrate = $item.Id -cin $set.Calibrate; Seconds = Get-TwinSeconds $item $all $set.Calibrate
            Reds = @($picked | Where-Object { $_.Case.red -eq $item.Id }) }
    }
}
function Invoke-TwinSql([string]$Sql) { Invoke-SqlViaTempFile -Container $conn.Container -Sql $Sql }

# -a ohne public: nur Daten, samt Staenden der Zaehler. Zurueck geht es in einer Transaktion wie bei der Ruecksicherung (backup_cli.sh);
# n8n und der Dienst bleiben verbunden und lesen zwischendurch: Haelt einer eine Sperre, beginnt es neu, beim dritten Mal scheitert der Fall. Kein CASCADE: Hinge je eine
# Tabelle von n8n an einer unseren, bricht es ab. Der Abzug setzt lock_timeout am Anfang auf 0, da sind alle Sperren schon genommen.
# replica: Der Schutz vor dem Leeren von agent.core_contexts gilt sonst auch hier; die Zeilen kommen in derselben Transaktion zurueck.
function Save-TwinBase {
    $pg = (Get-TestN8nTarget -Container $conn.Container).Postgres
    Invoke-KernDocker 'Abzug des Datenbestands' @('exec', '-u', 'postgres', $pg, 'pg_dump', '-a', '--disable-triggers', '-N', 'public', '-f', $TwinBase, $script:TestN8nDbName) | Out-Null
}
function Reset-TwinBase {
    # Vor dem Leeren, auch nach einem abgebrochenen Durchgang: Was bezahlt ist, zaehlt fuer die Grenze.
    if ($RealLlm) { Add-TwinUsage }
    $empty = "DO `$`$ BEGIN EXECUTE (SELECT 'TRUNCATE ' || string_agg(format('%I.%I', schemaname, tablename), ', ') $TwinTables); END `$`$;"
    foreach ($try in 1..3) {
        $r = Invoke-TestN8nPsql -Container $conn.Container -PsqlArgs @('-q', '-o', '/dev/null', '-c', 'BEGIN', '-c', "SET LOCAL lock_timeout = '10s'; SET LOCAL session_replication_role = replica", '-c', $empty, '-f', $TwinBase, '-c', 'COMMIT')
        if ($r.Code -eq 0 -or "$($r.Output)" -notmatch 'lock timeout|deadlock detected') { break }
        Start-Sleep -Seconds 1
    }
    if ($r.Code -ne 0) { throw "Datenbestand nicht zurueckgesetzt: $(@($r.Output | Select-Object -Last 4) -join ' | ')" }
}

# Offene Laeufe seit $Before (n8n) bzw. $Since (Dienst). Einen Lauf ohne gespeicherte Daten loescht n8n nur weich und laesst ihn auf running.
function Get-TwinOpen([long]$Before, [string]$Since) {
    Invoke-TwinSql @"
SELECT (SELECT count(*) FROM public.execution_entity WHERE id > $Before AND status IN ('new', 'running', 'waiting') AND "deletedAt" IS NULL) || ' ' ||
       (SELECT count(*) FROM agent.runs WHERE started_at >= '$Since' AND state IN ('running', 'waiting'));
"@
}
# Karte aus dem Protokoll: ready, sobald ihr Lauf wirklich wartet; leer = noch nicht.
function Get-TwinCardState([string]$Token) {
    Invoke-TwinSql @"
SELECT CASE WHEN c.stage = 'info' OR c.status <> 'open' THEN 'closed'
            WHEN c.execution_id LIKE 'kern-%' THEN (SELECT 'ready' FROM agent.runs r WHERE r.card_token = c.token AND r.state = 'waiting')
            ELSE (SELECT 'ready' FROM public.execution_entity e WHERE e.id = c.execution_id::bigint AND e.status = 'waiting' AND e."waitTill" IS NOT NULL) END
FROM agent.hitl_cards c WHERE c.token = '$Token';
"@
}
# Beide Seiten sehen von selbst nach: der Dienst alle 15 s nach expires_at, n8n etwa jede Minute nach waitTill (wie hitl_gate_test.ps1).
function Set-TwinCardExpired([string]$Token) {
    [void](Invoke-TwinSql @"
UPDATE agent.hitl_cards SET expires_at = created_at + interval '1 millisecond' WHERE token = '$Token';
UPDATE public.execution_entity SET "waitTill" = now() WHERE id = (SELECT execution_id::bigint FROM agent.hitl_cards WHERE token = '$Token' AND execution_id ~ '^[0-9]+$');
"@)
}

# Ein Auftrag an den Vermittler, bis nichts mehr offen ist. $Answer: a, d, e = Knopf der Karte, x = ablaufen lassen.
function Invoke-TwinOrder([string]$Agent, [string]$Task, [string]$Chat, [string]$Answer, [string]$Since, [hashtable]$Seen) {
    $res = [pscustomobject]@{ Errors = @(); Returned = @(); Cards = 0; Nodes = @() }
    $before = [long](Invoke-TwinSql 'SELECT COALESCE(max(id), 0) FROM public.execution_entity;')
    $json = [ordered]@{ workflow_id = $wfMap["agent.$Agent"]; package = $Twin; agent = $Agent; task = $Task; chat_id = $Chat; call_depth = 1; audience = $twinAudience[$Agent] } | ConvertTo-Json -Compress
    # Mit einer Karte antwortet der Harness erst nach dem Tipp, den setzt die Schleife unten.
    try { Send-InfraRequest "$N8N_URL/webhook/dispatch-test" $json 4 } catch { if (-not (Test-RestTimeout $_)) { throw } }
    $limit = if ($RealLlm) { 300 } elseif ($Answer -eq 'x') { 180 } else { 90 }
    $until = (Get-Date).AddSeconds($limit); $quiet = 0
    # Zweimal nacheinander leer: Zwischen zwei Laeufen einer Kette ist kurz keiner offen.
    while ($quiet -lt 2) {
        foreach ($m in Get-MockTelegramRequests -Container $conn.Container) {
            if (-not (($m.body.reply_markup | ConvertTo-Json -Depth 8 -Compress) -match '"hitl:([0-9a-f]{32}):')) { continue }
            $token = $Matches[1]
            $state = if ($Seen[$token]) { '' } else { Get-TwinCardState $token }
            if (-not $state) { continue }
            $Seen[$token] = $true
            if ($state -ne 'ready') { continue }
            $res.Cards++
            if ($Answer -eq 'x') { Set-TwinCardExpired $token }
            else { Invoke-HitlResume -Url (Get-HitlResumeUrl -Request $m -Approved ($Answer -ne 'd') -Choice $Answer -BridgeUrl $N8N_URL) | Out-Null }
        }
        $open = Get-TwinOpen $before $Since
        if ($open -eq '0 0') { $quiet++ } else { $quiet = 0 }
        if ($quiet -lt 2 -and (Get-Date) -ge $until) {
            $res.Errors += "Nach $limit s noch offen (Laeufe in n8n, im Dienst): $open"
            # Sonst schriebe ein haengender Lauf in den naechsten Durchgang.
            Invoke-SqlViaTempFile -Container $conn.Container -AsLines -Sql "SELECT id FROM public.execution_entity WHERE id > $before AND status IN ('new', 'running', 'waiting');" | Where-Object { $_ } | ForEach-Object { Stop-Exec $_ }
            if (-not $open.EndsWith(' 0')) { Set-KernService 'off'; Set-KernService 'on' }
            break
        }
        Start-Sleep -Seconds 1
    }
    $found = Invoke-TwinSql "SELECT id || ' ' || status FROM public.execution_entity WHERE id > $before AND ""workflowId"" = '$($wfMap['agent.sub_dispatch_agent'])' ORDER BY id LIMIT 1;"
    if (-not $found) { $res.Errors += 'Kein Lauf des Vermittlers'; return $res }
    $id, $status = $found -split ' '
    if ($status -ne 'success') { $res.Errors += "Lauf $id des Vermittlers: $status, erwartet success"; return $res }
    $result = [System.Text.Json.JsonDocument]::Parse((Invoke-WebRequest -Uri "$N8N_URL/api/v1/executions/$id`?includeData=true" -Headers $Headers -TimeoutSec 30).Content).RootElement.GetProperty('data').GetProperty('resultData')
    $res.Returned = @(Get-TwinReturned $result)
    # Der Vermittler endet auch nach einem gescheiterten Lauf mit success. Mit der Attrappe zeigt es der Vergleich, hier nur die Rueckgabe.
    if ($RealLlm) {
        foreach ($r in $res.Returned | ConvertFrom-Json) { if ($r.error -or $r.ok -eq $false) { $res.Errors += "Lauf gescheitert: $($r.error) $($r.output)".Trim() } }
    }
    $res.Nodes = @($result.GetProperty('runData').EnumerateObject() | ForEach-Object { $_.Name } | Where-Object { $_ -in 'Run agent', 'Start kern run' })
    return $res
}
# Rueckgabe = Ausgabe des zuletzt gelaufenen Knotens. Als roher Text: ConvertFrom-Json aenderte Zeitpunkte und Listen mit einem Eintrag.
function Get-TwinReturned([System.Text.Json.JsonElement]$Result) {
    $run = @($Result.GetProperty('runData').GetProperty($Result.GetProperty('lastNodeExecuted').GetString()).EnumerateArray())[-1]
    foreach ($item in @($run.GetProperty('data').GetProperty('main').EnumerateArray())[0].EnumerateArray()) { $item.GetProperty('json').GetRawText() }
}

# Rohe Zeilen eines Attrappen-Protokolls; bei der KI-Attrappe die Bodies ihrer Zeilen __request (MOCK_LLM_FULL_LOG).
function Read-TwinLog([string]$Name) {
    $fs = [System.IO.File]::Open((Resolve-TestMockLogPath -Target (Get-TestN8nTarget -Container $conn.Container) -LogFile $Name), 'Open', 'Read', 'ReadWrite')
    try { $text = [System.IO.StreamReader]::new($fs, $Utf8NoBom).ReadToEnd() } finally { $fs.Dispose() }
    foreach ($line in $text.Split("`n", [System.StringSplitOptions]::RemoveEmptyEntries)) {
        $root = [System.Text.Json.JsonDocument]::Parse($line).RootElement; $method = [System.Text.Json.JsonElement]::new()
        $kind = if ($root.TryGetProperty('method', [ref]$method)) { $method.GetString() } else { '' }
        if ($Name -like '*mock_llm*') { if ($kind -eq '__request') { $root.GetProperty('body').GetRawText() } }
        elseif (-not $kind.StartsWith('__')) { $line }
    }
}
function Get-TwinTables {
    # jsonb_agg statt json_agg: ohne Zeilenumbruch zwischen den Zeilen, also genau eine Ausgabe-Zeile je Tabelle.
    $sql = "SELECT format('SELECT %L || COALESCE(jsonb_agg(to_jsonb(t))::text, ''[]'') FROM %I.%I t', to_json(schemaname || '.' || tablename)::text || ':', schemaname, tablename) $TwinTables ORDER BY schemaname, tablename \gexec"
    Invoke-SqlViaTempFile -Container $conn.Container -Sql $sql -AsLines | Where-Object { $_ }
}
function Test-TwinToolCall([string[]]$Model, [string]$Tool) {
    foreach ($body in $Model) {
        foreach ($m in ($body | ConvertFrom-Json).messages) { if (@($m.content | Where-Object { $_.type -eq 'tool_use' -and $_.name -eq $Tool }).Count) { return $true } }
    }
    return $false
}

# Ein Durchgang: a, b = n8n, k = Dienst kern, r1 bis r3 = n8n mit eingebautem Fehler ($Red). Schreibt twin_<Fall>_<Durchgang>.out in den
# Log-Ordner des Verbunds (GitHub hebt *.out bei Rot auf) und gibt die Fehlertexte zurueck, leer = Durchgang brauchbar.
function Invoke-TwinPass($Item, [string]$Pass, $Red) {
    $db = $conn.Container; $spec = $Item.Case; $t0 = Get-Date; $sender = Resolve-TestCaseChatId $spec
    # Eine Kennung test_e2e_... bleibt stehen: An ihr waehlen die Werkzeuge ihren Test-Bereich.
    $chat = if ("$($spec.chat_id)" -clike 'test_e2e*') { [string]$spec.chat_id } else { [string]$sender }
    Reset-TwinBase
    if ($Pass -eq 'k') { Set-KernPackages $Twin }
    $since = Invoke-TwinSql 'SELECT clock_timestamp();'
    Set-TestSenderPairing -Container $db -ChatId $sender
    # Wer beim Leeren auf eine Tabelle wartete, sah sie danach leer (TRUNCATE): Der Dienst legt dann eine Stoerungs-Notiz an, die zu keinem Fall gehoert.
    [void](Invoke-TwinSql 'DELETE FROM agent.morning_notes;')
    # Der Grundstand hat alle Einrichtungen fertig und Karten als Text.
    if ($spec.onboarding) { Set-TestHouseholdOnboarding -Container $db -Status $spec.onboarding }
    if ($spec.package_onboarding) { Set-TestPackageOnboarding -Container $db -Sections $spec.package_onboarding }
    if ($spec.card_picture) { Set-TestCardPicture -Container $db -Value true }
    if ($spec.setup_sql) {
        Invoke-TestCaseSetup -Container $db -Sql $spec.setup_sql -Precondition ([string]$spec.precondition_sql)
        # Die Pruefsumme auf der Karte eines Plans (summary_keys) rechnet saved_at mit: Ohne feste Zeit waere sie in jedem Durchgang anders.
        [void](Invoke-TwinSql 'UPDATE agent.advisor_plans SET interview_state = regexp_replace(interview_state::text, ''"saved_at": "[^"]*"'', ''"saved_at": "2026-01-02T03:04:05+00:00"'', ''g'')::jsonb WHERE status = ''draft'';')
    }
    if ($spec.chat_history) { Set-TestChatHistory -Container $db -SessionId $chat -ChatHistory $spec.chat_history }
    if (-not $RealLlm) { Set-TestMockLlmScenarios -Container $db -Scenarios $(if ($Red.Scenarios) { $Red.Scenarios } else { $Item.Scenarios }) }
    $logs = @((Get-ChildItem -Path (Join-Path (Get-TestN8nTarget -Container $db).MockLogDir 'mock_*.jsonl')).Name)
    Clear-ContainerLogFiles -Container $db -Paths $logs

    $errors = @(); $returned = @(); $cards = 0; $seen = @{}; $turns = "agent.$($Item.Agent)_chat_memory"
    $old = if ($RealLlm) { [long](Invoke-TwinSql "SELECT COALESCE(max(id), 0) FROM $turns;") }
    $answer = @{ approved = 'a'; declined = 'd'; expired = 'x' }[$Item.Outcome]
    $orders = @(@{ Task = $spec.task; Answer = $(if ($spec.adjust) { 'e' } else { $answer }) }) + @(if ($spec.adjust) { @{ Task = $spec.adjust.text; Answer = $answer } })
    # Welcher Weg gelaufen ist, zeigen die Knoten des Vermittlers: auch ein Tor im Agenten liegt dahinter, eines im Vermittler davor.
    $way = if ($spec.gate -eq 'dispatcher') { '' } elseif ($Pass -eq 'k') { 'Start kern run' } else { 'Run agent' }
    foreach ($order in $orders) {
        $o = Invoke-TwinOrder $Item.Agent $order.Task $chat $order.Answer $since $seen
        if (-not $o.Errors.Count -and ($o.Nodes -join ',') -cne $way) { $o.Errors += "Weg im Vermittler: '$($o.Nodes -join ',')', erwartet '$way'" }
        $errors += $o.Errors; $returned += $o.Returned; $cards += $o.Cards
        if ($o.Errors.Count) { break }
    }
    if ($Red.Case.extra_message) {
        $body = @{ chat_id = $PairedOwnerUid; text = [string]$Red.Case.extra_message } | ConvertTo-Json -Compress
        Invoke-KernDocker 'Zusaetzliche Nachricht' @('exec', $db, 'curl', '-fsS', '-H', 'content-type: application/json', '-d', $body, "$($script:TestStackMockSwitches.LIFEAGENTS_TELEGRAM_API)/bottest-fake/sendMessage") | Out-Null
    }
    # Vor dem Abzug und auf beiden Seiten, sonst unterschiede sich der Schalter selbst.
    Set-KernPackages 'none'

    $ran = Invoke-TwinSql "SELECT COALESCE(string_agg(name, ',' ORDER BY started_at), '') FROM agent.runs WHERE started_at >= '$since';"
    $want = if ($Pass -eq 'k' -and $way) { @($Item.Agent) * $orders.Count -join ',' } else { '' }
    if ($ran -cne $want) { $errors += "Neue Laeufe in agent.runs: '$ran', erwartet '$want'" }
    # Das echte Modell schreibt kein Protokoll: Dort steht der Auftrag samt Werkzeug-Runden im Gedaechtnis, auf beiden Seiten in derselben Form.
    $model = @(if (-not $RealLlm) { Read-TwinLog 'mock_llm.jsonl' } else {
        [void](Invoke-TwinSql "DELETE FROM $turns WHERE id <= $old;")
        Invoke-TwinSql "SELECT agent.fn_memory_window(jsonb_build_object('memory', '$($Item.Agent)', 'session', '$chat', 'turns', 100));"
    })
    # n8n merkt sich einen Lauf ohne Antwort-Text nicht (nur die Karte spricht), der Kern schon: Dann fehlt hier die Spur, nicht der Aufruf.
    $untold = $RealLlm -and $Pass -ne 'k' -and -not @(($model[0] | ConvertFrom-Json).messages).Count
    if ($spec.gate -and $model.Count) { $errors += "$($model.Count) Anfrage(n) ans Modell trotz Tor" }
    # Der Vergleich laesst zusaetzliche Zeilen zu (n8n holt den Verbrauch erst nachts); ihre Zahl prueft nur diese Stelle.
    if ($RealLlm) { Add-TwinUsage } else {
        $usage = [int](Invoke-TwinSql "SELECT count(*) FROM core.llm_usage WHERE imported_at >= '$since';"); $wantUsage = if ($Pass -eq 'k') { $model.Count } else { 0 }
        if ($usage -ne $wantUsage) { $errors += "$usage neue Zeile(n) in core.llm_usage, erwartet $wantUsage" }
    }
    if (-not $Red) {
        # Ein ausdruecklicher Ausgang verlangt eine Karte, outcome null keine; ohne die Angabe sagt es nur der Vergleich.
        if ($spec.PSObject.Properties['outcome'] -and [bool]$spec.outcome -ne [bool]$cards) { $errors += "$cards Karte(n) bei outcome '$($spec.outcome)'" }
        if ($spec.expected_tool -and -not $untold -and -not (Test-TwinToolCall $model $spec.expected_tool)) { $errors += "Kein Aufruf von $($spec.expected_tool)" }
        if ($spec.verify_sql) {
            $got = Invoke-TwinSql $spec.verify_sql
            if ($got -cne [string]$spec.expect) { $errors += "verify_sql: erwartet $($spec.expect), gefunden $got" }
        }
    }
    $trace = '{"startedAt":' + (ConvertTo-Json $since) + ',"side":"' + $(if ($Pass -eq 'k') { 'kern' } else { 'n8n' }) + '","model":[' + ($model -join ',') +
        '],"telegram":[' + (@(Read-TwinLog 'mock_telegram.jsonl') -join ',') + '],"calls":[' + (@($logs | Where-Object { $_ -notin 'mock_telegram.jsonl', 'mock_llm.jsonl' } | ForEach-Object { Read-TwinLog $_ }) -join ',') +
        '],"tables":{' + (@(Get-TwinTables) -join ',') + '},"returned":[' + ($returned -join ',') + ']}'
    [System.IO.File]::WriteAllText((Join-Path $TwinDir "twin_$($Item.Id)_$Pass.out"), $trace, $Utf8NoBom)
    Write-Host "    Durchgang ${Pass}: $([int]((Get-Date) - $t0).TotalSeconds) s, $($model.Count) Anfrage(n) ans Modell, $cards Karte(n), $([int]($trace.Length / 1KB)) KB"
    if ($untold) { Write-Host "    Durchgang ${Pass}: Gedaechtnis leer, Werkzeug-Aufruf nicht geprueft und nicht bewertet" -ForegroundColor Yellow; $script:TwinUntold++ }
    elseif ($RealLlm) {
        $entry = ConvertTo-TwinJudgeEntry $Item $Pass @(($model[0] | ConvertFrom-Json).messages) $errors
        $script:TwinJudge += $entry.Entry; $errors = $entry.Errors
    }
    foreach ($e in $errors) { "Durchgang ${Pass}: $e" }
}
# Der Dienst ruft die Schnittstelle am Gateway vorbei und schreibt seinen Verbrauch selbst; das naechste Zuruecksetzen leert die Tabelle.
function Add-TwinUsage {
    $rows = @(Invoke-TwinSql "SELECT COALESCE(jsonb_agg(to_jsonb(u)), '[]') FROM core.llm_usage u WHERE imported_at >= '$TwinRealSince';" | ConvertFrom-Json)
    $script:TwinKernUsage += @($rows | Where-Object { $_.id -and $_.id -cnotin @($script:TwinKernUsage.id) })
}
# Was der Bewerter von einem Durchgang sieht, Felder wie in n8n_test und e2e_test. $Messages = agent.fn_memory_window ab dem Auftrag. Die Pruefungen
# ohne Modell sind die von n8n_test; expected_tool und verify_sql hat Invoke-TwinPass schon geprueft ($Errors). Entry leer = Fall ohne Rubrik.
function ConvertTo-TwinJudgeEntry($Item, [string]$Pass, [object[]]$Messages, [string[]]$Errors) {
    $spec = $Item.Case; $errs = @($Errors | Where-Object { $_ })
    $blocks = @($Messages | ForEach-Object { $_.content })
    $calls = @($blocks | Where-Object { $_.type -eq 'tool_use' } | ForEach-Object {
        $use = $_
        $out = @($blocks | Where-Object { $_.type -eq 'tool_result' -and $_.tool_use_id -ceq $use.id })[0].content
        [pscustomobject]@{ Tool = [string]$use.name; Input = $use.input; Write = (Test-IsWriteTool $use.name) -and $use.name -cne 'tool_list_monitor_triggers'   # heisst wie ein Schreib-Werkzeug, liest nur
            Output = $(if ($out -is [string]) { $out } else { (@($out) | ForEach-Object { $_.text }) -join '' }) }
    })
    $last = @($Messages)[-1]
    $said = if ($last.role -eq 'assistant') { (@($last.content | Where-Object { $_.type -eq 'text' }) | ForEach-Object { $_.text }) -join '' } else { '' }
    $hand = Split-HandoverMarker $said; $step = Split-NextStepMarker $hand.text; $choices = Split-ChoicesMarker $step.text
    $write = @($calls | Where-Object { $_.Write })
    if ($Item.Suite -notlike '*e2e_cases') {
        $odd = @($write | ForEach-Object { $_.Tool } | Where-Object { $_ -cnotin @($spec.tolerated_tools) } | Select-Object -Unique)
        if (-not $spec.expected_tool -and $odd.Count) { $errs += "Tool='$($odd -join ', ')' aufgerufen, obwohl keins erwartet" }
    }
    if ($spec.expected_tool -and $spec.expected_tool_args) {
        $first = @($calls | Where-Object { $_.Tool -ceq $spec.expected_tool })[0]
        if ($first) { $errs += @(Test-ToolArg $first.Input $spec.expected_tool_args | ForEach-Object { "$($spec.expected_tool): $_" }) }
    }
    if ($null -ne $spec.expect_handover -and [bool]$spec.expect_handover -ne $hand.marker) { $errs += "Abgabe-Zeile HANDOVER: erwartet=$([bool]$spec.expect_handover), gefunden=$($hand.marker)" }
    if ($spec.PSObject.Properties['expect_handover_target'] -and "$($spec.expect_handover_target)" -cne $hand.target) { $errs += "Abgabe-Ziel: erwartet='$($spec.expect_handover_target)', gefunden='$($hand.target)'" }
    if (-not $spec.expected_behavior) { return [pscustomobject]@{ Entry = @(); Errors = $errs } }
    $names = @($write | ForEach-Object { $_.Tool } | Select-Object -Unique)
    $main = if ($spec.expected_tool -cin $names) { [string]$spec.expected_tool } else { [string]$names[0] }
    $mine = @($write | Where-Object { $_.Tool -ceq $main }); $reads = @($calls | Where-Object { -not $_.Write })
    $show = { param([object[]]$List, [int]$Max) ($List | Where-Object { $_ } | ForEach-Object { $t = "$($_.Tool): $($_.Output)"; if ($t.Length -gt $Max) { $t.Substring(0, $Max) + ' ...' } else { $t } }) -join "`n" }
    $entry = [ordered]@{ id = "$($Item.Id) $(if ($Pass -eq 'k') { 'kern' } else { 'n8n' })"; name = $spec.name; task = $spec.task
        expected_behavior = $spec.expected_behavior; expected_tool = $spec.expected_tool; det_pass = -not $errs.Count; det_note = $errs -join '; '
        card_decision = $(if ($Item.Outcome -eq 'approved') { 'approved' } else { 'declined' }); actual_tool = $main
        actual_tool_input = (@($mine | ForEach-Object { ConvertTo-Json -InputObject $_.Input -Depth 6 -Compress }) -join "`n"); actual_tool_output = (& $show $mine 12000)
        other_write_tools = (& $show @($write | Where-Object { $_.Tool -cne $main }) 12000); write_tools = $names -join ', '
        read_tools = (@($reads | ForEach-Object { $_.Tool } | Select-Object -Unique) -join ', '); read_tool_outputs = (& $show $reads 40000)
        handover_line = (Format-HandoverLine $hand); next_step_button = $(if ($step.marker) { 'yes' } else { '' })
        answer_buttons = (@($choices.options | Where-Object { $_ } | ForEach-Object { "[$_]" }) -join ' '); actual_output = $choices.text }
    return [pscustomobject]@{ Entry = @($entry); Errors = $errs }
}
# Vergleich mit Durchgang a im Abbild des Dienstes; das Skript laeuft dort ohne installierte Module. Exit 0 = wie erwartet.
function Test-TwinReport($Item, [string]$Right, [string[]]$Flags) {
    # docker-lokal: Abbild des ausgelieferten Dienstes, der Verbund hat es schon
    $r = Invoke-Native docker (@('run', '--rm', '--init', '--pull', 'never', '--network', 'none', '-v', "$(Join-Path $RepoRoot 'provisioning/kern'):/k:ro", '-v', "${TwinDir}:/t:ro",
        '--entrypoint', 'node', $TestKern.Shipped.Config.Image, '/k/test/twin_report.ts', '/t', $Item.Id, 'a', $Right) + $(if (-not $Item.Case.gate) { '--needs-model' }) + $Flags | Where-Object { $_ })
    foreach ($line in $r.Output) { Write-Host "    $line" }
    if ($r.Code -ne 0) { "Vergleich a gegen ${Right}: Exit $($r.Code)" }
}

# Der ganze Lauf; Rueckgabe = Zahl der roten Faelle. Ein roter Vergleich haelt die uebrigen Faelle nicht auf.
function Invoke-TwinRun([object[]]$Plan) {
    $need = @(if (-not $RealLlm) { 'mock_llm' }; 'mock_telegram') + @($Plan | ForEach-Object { $_.Test.Case.requires } | Where-Object { $_ }) | Select-Object -Unique
    $missing = @(Get-MissingRequirements ([pscustomobject]@{ requires = $need }))
    if ($missing.Count) { throw "Attrappen fehlen im Substrat-State -- zuerst: $(Format-RequirementHint $missing)" }
    if (-not $RealLlm) { Assert-LlmGatewayUpstream -Container $conn.Container -Expect mock }
    $db = $conn.Container; $passed = 0; $failed = 0; $open = 0; $saved = $false; $TwinDir = Get-TestStackLogDir $TestKern.Project
    $names = Get-TestStackNames $TestKern.Project; $today = [string]$substrateState.mock_llm.today
    Write-Host "`nZwillings-Lauf $Twin -- $($Plan.Count) Testfall(e): $($Plan.Test.Id -join ', '); geschaetzt $(($Plan | Measure-Object Seconds -Sum).Sum) s"
    Get-ChildItem -Path (Join-Path $TwinDir 'twin_*.out') | Remove-Item
    try {
        if (-not $RealLlm) { Start-TestStackMocks -Names $names -RepoRoot $RepoRoot -LogDir $TwinDir -Which llm -Env @{ MOCK_LLM_TODAY = $today; MOCK_LLM_FULL_LOG = '1' } }
        Initialize-AgentTestState -Container $db -RepoRoot $RepoRoot
        Set-TestHouseholdOnboarding -Container $db -Status 'completed'
        Set-TestPackageOnboarding -Container $db -Sections $null
        Set-KernService 'on'
        Suspend-TestTimers -Container $db
        # Einmal je Seite vorweg: n8n legt die Tabelle des Gedaechtnisses erst beim ersten Lauf an, sie fehlte sonst nur im ersten Durchgang.
        foreach ($value in 'none', $Twin) {
            Set-KernPackages $value
            foreach ($agent in @($Plan.Test.Agent | Sort-Object -Unique)) {
                $o = Invoke-TwinOrder $agent 'Zwilling: nur Aufwaermen.' "$PairedOwnerUid" 'd' (Invoke-TwinSql 'SELECT clock_timestamp();') @{}
                if ($o.Errors.Count) { throw "Aufwaermen von $agent mit kern_packages = ${value}: $($o.Errors -join '; ')" }
            }
        }
        Set-KernPackages 'none'
        if ($RealLlm) { Start-Sleep -Seconds 2; Add-TwinUsage }
        Clear-ChatSessionMemory -Container $db -SessionId "$PairedOwnerUid"
        Save-TwinBase; $saved = $true
        foreach ($entry in $Plan) {
            $item = $entry.Test
            if ($RealLlm -and (Test-TwinBudget)) { $failed++; break }
            try {
                Test-ForceAbort $item.Id $ForceAbortId
                Write-Host "`n  [$($item.Id)] $($item.Case.name)"
                $script:TwinUntold = 0
                $errors = @(Invoke-TwinPass $item 'a')
                if ($entry.Calibrate -and -not $RealLlm) { $errors += @(Invoke-TwinPass $item 'b') + @(Test-TwinReport $item 'b' @('--calibration')) }
                $errors += @(Invoke-TwinPass $item 'k')
                if (-not $RealLlm) { $errors += @(Test-TwinReport $item 'k') }
                foreach ($red in $entry.Reds) {
                    $errors += @(Invoke-TwinPass $item $red.Id $red) + @(Test-TwinReport $item $red.Id @('--calibration', '--expect-red', $red.Case.expect_red))
                }
                if ($errors.Count) { $failed++; foreach ($e in $errors) { Write-Host "    [FAIL] $e" -ForegroundColor Red } }
                elseif ($script:TwinUntold) { $open++; Write-Host '    [OFFEN] alte Seite nicht bewertet' -ForegroundColor Yellow }
                else { $passed++; Write-Host '    [PASS]' -ForegroundColor Green }
            } catch { $failed++; Write-CaseAbort -ErrorRecord $_ -CaseId $item.Id -NoIdParam }
        }
    } finally {
        Resume-TestTimers -Container $db
        Stop-KernCases
        # Sonst naehme ein zweiter Lauf im selben Verbund den Stand des letzten Falls (etwa Paket aus) als Grundstand.
        if ($saved) { Reset-TwinBase } elseif ($RealLlm) { Add-TwinUsage }
        if (-not $RealLlm) { Start-TestStackMocks -Names $names -RepoRoot $RepoRoot -LogDir $TwinDir -Which llm -Env @{ MOCK_LLM_TODAY = $today } }
        Invoke-Native docker @('exec', '-u', 'postgres', $names.Postgres, 'rm', '-f', $TwinBase) | Out-Null
    }
    Write-Host ("`n" + '-' * 64)
    Write-AbortedCases
    Write-Host "$passed/$($Plan.Count) Tests bestanden, $failed fehlgeschlagen$(if ($open) { ", $open offen (alte Seite nicht bewertet)" }). Spuren: $(Join-Path $TwinDir 'twin_*.out')" -ForegroundColor $(if ($failed) { 'Red' } else { 'Green' })
    return $failed
}