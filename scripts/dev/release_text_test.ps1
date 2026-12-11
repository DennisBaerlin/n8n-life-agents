#Requires -Version 7.6
# release_text_test.ps1 -- Test von scripts/dev/release_text.ps1 ohne Netz und ohne App-Schluessel: -Rest ersetzt den Abruf und schreibt
# jeden Aufruf (Methode, Adresse, Token, Inhalt) in eine Datei, -TokenScript liefert ein erfundenes Token. Prueft: Release per Tag suchen,
# Text per PATCH ersetzen; mit Fund der Datenschutz-Pruefung, unbrauchbarem Tag, fehlender Datei oder ohne App-Schluessel kein Abruf
# (kein Rueckfall auf den Owner-Zugang, auch mit GH_TOKEN/GITHUB_TOKEN in der Umgebung); das Token steht in keiner Ausgabe.
# Usage: .\scripts\dev\release_text_test.ps1   Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script = Join-Path $PSScriptRoot 'release_text.ps1'
$shell = (Get-Process -Id $PID).Path
$u8 = [System.Text.UTF8Encoding]::new($false)
$failed = 0
function Check([string]$Name, [bool]$Ok, [string]$Got = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Got" -ForegroundColor Red; $script:failed++ }
}
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('reltext_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$null = New-Item -ItemType Directory -Path $tmp
$log = Join-Path $tmp 'calls.jsonl'
$fake = 'test-fake-app-token-0000'
$tokenScript = Join-Path $tmp 'token.ps1'
[System.IO.File]::WriteAllText($tokenScript, "'$fake'", $u8)
$noApp = Join-Path $tmp 'keine-app'
$null = New-Item -ItemType Directory -Path $noApp
$lintRed = Join-Path $tmp 'lint_rot.ps1'
[System.IO.File]::WriteAllText($lintRed, "Write-Host 'Fund (erfunden)'; exit 1", $u8)
$notes = Join-Path $tmp 'text.md'
[System.IO.File]::WriteAllText($notes, "Maintenance release: fixes a typo in the setup guide.`n", $u8)

# Das Skript laeuft in einem eigenen Prozess (exit); der Ersatz-Abruf kommt als Text und wird dort zum Skriptblock. GET antwortet mit id 42.
function Invoke-Run([string[]]$ScriptArgs, [string]$Fail = '', [string]$Access = "-TokenScript '$tokenScript'", [string]$Env = '') {
    Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
    $rest = "param(`$Method, `$Uri, `$Token, `$Body) Add-Content -LiteralPath '$log' -Value (@{ m = `$Method; u = `$Uri; t = `$Token; b = `$Body } | ConvertTo-Json -Compress); $Fail; if (`$Method -eq 'GET') { [pscustomobject]@{ id = 42 } }"
    $cmd = "$Env& '$script' $($ScriptArgs -join ' ') $Access -Rest ([scriptblock]::Create(@'`n$rest`n'@)) *>&1; exit `$LASTEXITCODE"
    $out = @(& $shell -NoProfile -NonInteractive -Command $cmd) -join "`n"
    $calls = if (Test-Path $log) { @([System.IO.File]::ReadAllLines($log) | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json }) } else { @() }
    return [pscustomobject]@{ Code = $LASTEXITCODE; Out = $out; Calls = $calls }
}

try {
    Write-Host 'Text ersetzen (echte Datenschutz-Pruefung, neutraler Text):'
    $r = Invoke-Run @('-Tag', 'v1.2.3', '-File', "'$notes'")
    Check 'Exit 0' ($r.Code -eq 0) "(Exit $($r.Code)) $($r.Out)"
    Check 'erst GET per Tag, dann PATCH auf die id' ($r.Calls.Count -eq 2 -and $r.Calls[0].m -eq 'GET' -and $r.Calls[0].u -like '*/releases/tags/v1.2.3' -and $r.Calls[1].m -eq 'PATCH' -and $r.Calls[1].u -like '*/releases/42') (($r.Calls | ConvertTo-Json -Compress))
    Check 'PATCH traegt den Text der Datei' ((($r.Calls[1].b | ConvertFrom-Json).body) -ceq "Maintenance release: fixes a typo in the setup guide.`n") "$($r.Calls[1].b)"
    Check 'beide Abrufe mit dem App-Token' (@($r.Calls | Where-Object { $_.t -ceq $fake }).Count -eq 2)
    Check 'Token steht nicht in der Ausgabe' (-not $r.Out.Contains($fake)) $r.Out

    Write-Host 'Kein Abruf (Exit 2):'
    foreach ($case in @(
            @('Fund der Datenschutz-Pruefung', @('-Tag', 'v1.2.3', '-File', "'$notes'", '-LintScript', "'$lintRed'")),
            @('Tag ohne v-Form', @('-Tag', 'latest', '-File', "'$notes'")),
            @('Datei fehlt', @('-Tag', 'v1.2.3', '-File', "'$(Join-Path $tmp 'fehlt.md')'")))) {
        $r = Invoke-Run $case[1]
        Check $case[0] ($r.Code -eq 2 -and -not $r.Calls.Count) "(Exit $($r.Code)) $($r.Out)"
    }
    $owner = 'test-fake-owner-token-0000'
    $r = Invoke-Run @('-Tag', 'v1.2.3', '-File', "'$notes'") '' "-AppDir '$noApp'" "`$env:GH_TOKEN = '$owner'; `$env:GITHUB_TOKEN = '$owner'; "
    Check 'ohne App-Schluessel: kein Rueckfall auf den Owner-Zugang' ($r.Code -eq 2 -and -not $r.Calls.Count -and $r.Out -match 'claude-app\.pem' -and -not $r.Out.Contains($owner)) "(Exit $($r.Code)) $($r.Out)"

    Write-Host 'GitHub lehnt ab:'
    $r = Invoke-Run @('-Tag', 'v1.2.3', '-File', "'$notes'") "if (`$Method -eq 'PATCH') { throw ('abgelehnt, Kopfzeile Bearer ' + `$Token) }"
    Check 'Exit 1, Token nicht in der Ausgabe' ($r.Code -eq 1 -and $r.Out -match 'ersetzt den Text von v1\.2\.3 nicht' -and -not $r.Out.Contains($fake)) "(Exit $($r.Code)) $($r.Out)"

    $code = @(foreach ($f in $script, (Join-Path $PSScriptRoot '..\lib\github_app_cli.ps1')) { [System.IO.File]::ReadAllLines($f) | Where-Object { $_ -notmatch '^\s*#' } })
    Check 'Skript und Baustein rufen kein gh und lesen weder GH_TOKEN noch GITHUB_TOKEN' (-not @($code | Where-Object { $_ -match '(^|[\s;(&|])gh\s|GH_TOKEN|GITHUB_TOKEN|auth token' }).Count)
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "release_text_test: $failed Fehler."
exit $failed
