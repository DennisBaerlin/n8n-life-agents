#Requires -Version 7.6
# workflow_run_test.ps1 -- Test von scripts/dev/workflow_run.ps1 ohne Netz und ohne App-Schluessel: -Rest ersetzt den Abruf und
# schreibt Methode, Adresse, Token und Inhalt in eine Datei, -TokenScript liefert ein erfundenes Token. Prueft Eingabe-Pruefung, Inhalt
# des Starts und des Neustarts gescheiterter Jobs, die Exit-Codes, dass das Token in keiner Ausgabe steht und dass ohne App-Schluessel nichts startet (kein Rueckfall auf
# den Owner-Zugang, auch mit GH_TOKEN/GITHUB_TOKEN in der Umgebung); dazu, dass kein Hinweis-Text 'gh workflow run' oder 'gh run rerun' empfiehlt (das liefe ueber den Owner-Zugang, docs/reference/sessions.md *Hochladen ueber die App*).
# Usage: .\scripts\dev\workflow_run_test.ps1   Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$script = Join-Path $PSScriptRoot 'workflow_run.ps1'
$shell = (Get-Process -Id $PID).Path
$failed = 0
function Check([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Got" -ForegroundColor Red; $script:failed++ }
}
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('wfrun_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $tmp
$log = Join-Path $tmp 'call.json'
$fake = 'test-fake-app-token-0000'
$tokenScript = Join-Path $tmp 'token.ps1'
[System.IO.File]::WriteAllText($tokenScript, "'$fake'", [System.Text.UTF8Encoding]::new($false))
$noApp = Join-Path $tmp 'keine-app'
$null = New-Item -ItemType Directory -Path $noApp
# Das Skript laeuft in einem eigenen Prozess (exit); der Ersatz-Abruf kommt als Text und wird dort zum Skriptblock.
function Invoke-Run([string[]]$ScriptArgs, [string]$Fail = '', [string]$Access = "-TokenScript '$tokenScript'", [string]$Env = '') {
    Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
    $rest = "param(`$Method, `$Uri, `$Token, `$Body) [System.IO.File]::WriteAllText('$log', (@{ m = `$Method; u = `$Uri; t = `$Token; b = `$Body } | ConvertTo-Json -Compress)); $Fail"
    # pwsh -Command meldet sonst nur 0/1; der echte Exit-Code geht ueber exit $LASTEXITCODE hinaus. *>&1: auch Write-Host zaehlt als Ausgabe.
    $cmd = "$Env& '$script' $($ScriptArgs -join ' ') $Access -Rest ([scriptblock]::Create(@'`n$rest`n'@)) *>&1; exit `$LASTEXITCODE"
    $out = @(& $shell -NoProfile -NonInteractive -Command $cmd) -join "`n"
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out; Call = $(if (Test-Path $log) { [System.IO.File]::ReadAllText($log) | ConvertFrom-Json } else { $null }) }
}

try {
    Write-Host 'Start:'
    $r = Invoke-Run @('-Workflow', 'version', '-Field', 'version=v9.9.9,prerelease=false')
    Check 'Exit 0' ($r.Code -eq 0) "(Exit $($r.Code)) $($r.Out)"
    Check 'POST an dispatches des Workflows' ($r.Call.m -eq 'POST' -and $r.Call.u -like '*/actions/workflows/version.yml/dispatches') "$($r.Call.u)"
    $b = $r.Call.b | ConvertFrom-Json
    Check 'Zweig main als Standard' ($b.ref -eq 'main') "$($r.Call.b)"
    Check 'Eingaben als Text' ($b.inputs.version -ceq 'v9.9.9' -and $b.inputs.prerelease -ceq 'false') "$($r.Call.b)"
    Check 'Abruf bekommt das App-Token' ($r.Call.t -ceq $fake) "$($r.Call.t)"
    Check 'Token steht nicht in der Ausgabe' (-not $r.Out.Contains($fake)) $r.Out
    $r = Invoke-Run @('-Workflow', 'free-gates.yml', '-Ref', 'integ/s1')
    $b = $r.Call.b | ConvertFrom-Json
    Check 'Dateiname mit .yml, eigener Zweig, ohne Eingaben' ($r.Code -eq 0 -and $r.Call.u -like '*/free-gates.yml/dispatches' -and $b.ref -eq 'integ/s1' -and -not $b.inputs) "$($r.Call.b)"
    Check 'Meldung nennt den Warte-Befehl' ($r.Out -match 'check_ci_status\.ps1 -Wait free-gates -Branch integ/s1') $r.Out
    $r = Invoke-Run @('-Workflow', 'free-gates', '-Ref', 'integ/s1', '-Field', 'suites=mr_a,mr_b')
    $b = $r.Call.b | ConvertFrom-Json
    Check 'Wert mit Komma (suites=a,b) bleibt ein Wert' ($r.Code -eq 0 -and $b.inputs.suites -ceq 'mr_a,mr_b') "(Exit $($r.Code)) $($r.Call.b) $($r.Out)"
    $r = Invoke-Run @('-Workflow', 'version', '-Field', "'version=v9.9.9,prerelease=true'")
    $b = $r.Call.b | ConvertFrom-Json
    Check 'gequotete Liste wird zu zwei Eingaben' ($r.Code -eq 0 -and $b.inputs.version -ceq 'v9.9.9' -and $b.inputs.prerelease -ceq 'true') "(Exit $($r.Code)) $($r.Call.b) $($r.Out)"

    Write-Host 'Neustart gescheiterter Jobs:'
    $r = Invoke-Run @('-RerunFailed', '12345')
    Check 'POST rerun-failed-jobs des Laufs, ohne Inhalt, mit App-Token' ($r.Code -eq 0 -and $r.Call.m -eq 'POST' -and $r.Call.u -like '*/actions/runs/12345/rerun-failed-jobs' -and -not $r.Call.b -and $r.Call.t -ceq $fake) "(Exit $($r.Code)) $($r.Out)"
    Check 'Meldung nennt den Lauf, nicht das Token' ($r.Out -match 'Lauf 12345 neu gestartet' -and -not $r.Out.Contains($fake)) $r.Out
    $r = Invoke-Run @('-RerunFailed', '12345') "throw ('abgelehnt, Kopfzeile Bearer ' + `$Token)"
    Check 'abgelehnt: Exit 1, Token nicht in der Ausgabe' ($r.Code -eq 1 -and -not $r.Out.Contains($fake)) "(Exit $($r.Code)) $($r.Out)"

    Write-Host 'Eingabe unbrauchbar (Exit 2, kein Abruf):'
    foreach ($case in @(
            @('Workflow mit Pfad', @('-Workflow', "'../x'")),
            @('Zweig beginnt mit -', @('-Workflow', 'ci', '-Ref', "'-x'")),
            @('Eingabe ohne =', @('-Workflow', 'ci', '-Field', 'version')),
            @('Eingabe doppelt', @('-Workflow', 'ci', '-Field', 'a=1,a=2')),
            @('weder Workflow noch Neustart', @('-Ref', 'main')),
            @('Workflow und Neustart zugleich', @('-Workflow', 'ci', '-RerunFailed', '1')),
            @('Neustart mit Zweig', @('-RerunFailed', '1', '-Ref', 'main')),
            @('Lauf-Nummer keine Zahl', @('-RerunFailed', "'1;x'")))) {
        $r = Invoke-Run $case[1]
        Check $case[0] ($r.Code -eq 2 -and -not $r.Call) "(Exit $($r.Code))"
    }

    Write-Host 'GitHub lehnt ab:'
    $r = Invoke-Run @('-Workflow', 'ci') "throw ('abgelehnt, Kopfzeile Bearer ' + `$Token)"
    Check 'Exit 1' ($r.Code -eq 1 -and $r.Out -match 'startet ci auf main nicht') "(Exit $($r.Code)) $($r.Out)"
    Check 'Fehlermeldung mit Token: Token steht nicht in der Ausgabe' (-not $r.Out.Contains($fake)) $r.Out

    Write-Host 'Ohne App-Schluessel kein Rueckfall auf den Owner-Zugang:'
    $owner = 'test-fake-owner-token-0000'
    $r = Invoke-Run @('-Workflow', 'ci') '' "-AppDir '$noApp'" "`$env:GH_TOKEN = '$owner'; `$env:GITHUB_TOKEN = '$owner'; "
    Check 'Exit 2, kein Abruf' ($r.Code -eq 2 -and -not $r.Call) "(Exit $($r.Code)) $($r.Out)"
    Check 'Meldung nennt den fehlenden App-Schluessel' ($r.Out -match 'claude-app\.pem') $r.Out
    Check 'Owner-Token steht nicht in der Ausgabe' (-not $r.Out.Contains($owner)) $r.Out
    $code = @(foreach ($f in $script, (Join-Path $PSScriptRoot '..\lib\github_app_cli.ps1')) { [System.IO.File]::ReadAllLines($f) | Where-Object { $_ -notmatch '^\s*#' } })
    Check 'Skript und Baustein rufen kein gh und lesen weder GH_TOKEN noch GITHUB_TOKEN' (-not @($code | Where-Object { $_ -match '(^|[\s;(&|])gh\s|GH_TOKEN|GITHUB_TOKEN|auth token' }).Count)

    Write-Host 'Leeres Token ist kein Zugang:'
    [System.IO.File]::WriteAllText($tokenScript, "''", [System.Text.UTF8Encoding]::new($false))
    $r = Invoke-Run @('-Workflow', 'ci')
    Check 'Exit 2, kein Abruf' ($r.Code -eq 2 -and -not $r.Call) "(Exit $($r.Code)) $($r.Out)"
    [System.IO.File]::WriteAllText($tokenScript, "'$fake'", [System.Text.UTF8Encoding]::new($false))

    Write-Host 'Kein Hinweis-Text empfiehlt gh workflow run oder gh run rerun:'
    $hits = @(& git -C $repo grep -n -I -E 'gh (workflow run|run rerun)' -- 'scripts/**.ps1' ':(exclude,glob)scripts/dev/*_test.ps1')
    Check 'scripts/ ohne gh workflow run und gh run rerun (Tests ausgenommen: sie pruefen, dass Sperren den Befehl erkennen)' ($hits.Count -eq 0) ($hits -join ' | ')
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "workflow_run_test: $failed Fehler."
exit $failed
