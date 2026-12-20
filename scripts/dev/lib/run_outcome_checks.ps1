#Requires -Version 7.6
# run_outcome_checks.ps1 -- Ausgang eines node_ran-Falls in scripts/dev/real_ingress_test.ps1 (dot-sourced, wie card_case_checks.ps1).
# Fall-Felder, nur kind node_ran ohne expected_sub (sonst Abbruch vor dem ersten Fall, Assert-RunOutcomeFields):
#   expected_status    success|error, Standard success; es gilt genau dieser Status, ein anderer Wert ist ein Testfehler.
#   expected_error     Pflicht bei error: {node, contains} = Knoten, an dem der Lauf endete, und ein fester Teil der Meldung,
#                      damit nur der gemeinte Fehler gruen ist.
#   expected_node_runs {Knoten: Zahl} = so oft lief der Knoten im Orchestrator-Lauf.
# Beim Laden prueft ein Selbst-Assert beide Richtungen (ohne Feld ist ein error-Lauf rot, bei erwartetem error ein success-Lauf).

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
