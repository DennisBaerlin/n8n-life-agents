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
# Select-RunnableCase (mock_only mit -Real ueberspringen), mit Selbst-Assert beim Laden.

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
