#Requires -Version 5.1
# Test des Tors .claude/hooks/guard_gate.sh und des Verteilers .claude/hooks/lib/guard_dispatch.ps1 (Weg aller Shell- und
# Datei-Waechter, Eintrag in .claude/settings.json). Prueft:
#   (A) Vorfilter mit einem Attrappen-Verteiler: sicher Harmloses wird uebersprungen; jeder Befehl mit Auslose-Wort, jede
#       Umgehungs-Variante (Verkettung, Quotes, Backslash, Variablen, Aufruf-Operatoren, verschachtelte Shells, Base64, Glob,
#       Nicht-ASCII, JSON-Escapes) und jede unklare Eingabe geht in die volle Pruefung.
#   (B) fail-closed: fehlender Verteiler/Waechter, Absturz, Exit ungleich 0, PowerShell nicht startbar -> deny.
#   (C) Verteiler: Eingabe kommt unveraendert an, erstes deny gewinnt, ohne deny keine Entscheidung.
#   (D) Pflicht-Nachweis: die Hook-Tests der Waechter aus $ShellGuards laufen mit HOOK_VIA_GATE=1 komplett ueber Tor + Verteiler
#       (scripts/lib/hook_runner.ps1); jeder durchgerutschte Sperr-Fall macht sie rot. Gegenprobe: mit einem Tor, das alles
#       ueberspringt, muss owner_window_hook_test rot werden.
#   (E) settings.json: die Shell-Waechter haengen nur am Tor, der Status-Hook nach PostToolUse laeuft async.
# Kein Docker, kein Netz, keine Kosten; Wegwerf-Ordner unter $env:TEMP. Braucht Git-Bash.
# Usage:  .\scripts\dev\guard_gate_test.ps1 [-SkipSuites]   (-SkipSuites laesst (D) aus, fuer schnelle Runden)
# Exit-Code = Anzahl Fehler.
param([switch]$SkipSuites)
. (Join-Path $PSScriptRoot '..\lib\ps51_env.ps1')
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$repo =(Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$realHooks = Join-Path $repo '.claude\hooks'
$gateFile = Join-Path $repo '.claude\hooks\guard_gate.sh'
$dispatchFile = Join-Path $repo '.claude\hooks\lib\guard_dispatch.ps1'
$bash = Get-GitBash
$psExe = (Get-Process -Id $PID).Path
$failed = 0
$tmp = Join-Path $env:TEMP ('guard_gate_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
$u8 = New-Object System.Text.UTF8Encoding($false)

function Assert-True([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}
# JSON wie JSON.stringify (Claude Code): nur \ " und Steuerzeichen escapen. ConvertTo-Json 5.1 escapt zusaetzlich ' < > &
# als \u00xx; damit landete jeder Fall in der vollen Pruefung und der Vorfilter waere ungeprueft.
function ConvertTo-JsString([string]$s) {
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $s.ToCharArray()) {
        switch ($ch) {
            '\' { [void]$sb.Append('\\') } '"' { [void]$sb.Append('\"') }
            "`n" { [void]$sb.Append('\n') } "`r" { [void]$sb.Append('\r') } "`t" { [void]$sb.Append('\t') }
            default { if ([int]$ch -lt 0x20) { [void]$sb.Append(('\u{0:x4}' -f [int]$ch)) } else { [void]$sb.Append($ch) } }
        }
    }
    return '"' + $sb.ToString() + '"'
}
function New-Payload([string]$Tool, [hashtable]$ToolInput) {
    $ti = (@($ToolInput.Keys | Sort-Object | ForEach-Object { (ConvertTo-JsString $_) + ':' + (ConvertTo-JsString ([string]$ToolInput[$_])) }) -join ',')
    return '{"session_id":"t","transcript_path":"C:\\Ux\\AppData\\Local\\x.jsonl","cwd":"C:\\Ux\\AppData\\r","permission_mode":"auto","hook_event_name":"PreToolUse","tool_name":' +
        (ConvertTo-JsString $Tool) + ',"tool_input":{' + $ti + '},"tool_use_id":"toolu_01"}'
}
# Startet das Tor eines Hook-Ordners wie die App (bash -c "source ... <modus>"), stdin als UTF-8-Bytes.
function Invoke-Gate([string]$HooksDir, [string]$Payload, [string]$Mode = 'shell', [hashtable]$Env = @{}) {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $bash
    $psi.Arguments = "-c `"source '$((Join-Path $HooksDir 'guard_gate.sh').Replace('\', '/'))' $Mode`""
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = $Env[$k] }
    $p = [System.Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $bytes = $u8.GetBytes($Payload)
    $p.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length); $p.StandardInput.Close()
    $out = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    [void]$errTask.Wait(5000)
    return $out
}

try {
    # Attrappen-Ordner: echtes Tor, Verteiler meldet nur "FULL:<modus>" (= volle Pruefung angestossen).
    $stub = Join-Path $tmp 'stub'
    New-Item -ItemType Directory -Force (Join-Path $stub 'lib') | Out-Null
    Copy-Item $gateFile $stub
    [System.IO.File]::WriteAllText((Join-Path $stub 'lib\guard_dispatch.ps1'), "param([string]`$Mode)`n[Console]::Out.Write(`"FULL:`$Mode`")`n")
    function Get-Verdict([string]$Payload, [string]$Mode = 'shell') {
        $o = Invoke-Gate $stub $Payload $Mode
        if ($o -eq "FULL:$Mode") { return 'full' } elseif ($o -eq '') { return 'skip' } else { return "anders($o)" }
    }
    function Assert-Shell([string]$Name, [string]$Expect, [string]$Command, [string]$Tool = 'Bash') {
        $v = Get-Verdict (New-Payload $Tool @{ command = $Command; description = 'd' })
        Assert-True "$Name -> $Expect" ($v -eq $Expect) "(got $v; Befehl: $Command)"
    }

    Write-Host '(A1) Sicher harmlos wird uebersprungen:'
    foreach ($c in @('ls -la', 'cat README.md', 'head -50 docs/reference/ui.md', 'wc -l a.txt b.txt', 'grep -n Sperre docs/x.md | head -5',
                     "sed -n '1,20p' CLAUDE.md", 'Get-Content C:\r\docs\x.md -TotalCount 5', 'Test-Path C:\r\docs', 'pwd',
                     'rg -n Fenster docs', 'Select-String -Path docs\x.md -Pattern Sperre', "ls`nwc -l x")) {
        Assert-Shell $c 'skip' $c 'PowerShell'
    }

    Write-Host '(A2) Auslose-Woerter: volle Pruefung (auch gross, auch im Wort):'
    foreach ($c in @('git status', 'git log --oneline -5', 'GIT PUSH', 'gh pr list', 'GH PR CREATE --title x', 'git tag v1.0.0',
                     'git commit -m x', 'curl -X POST https://example.invalid', 'Invoke-RestMethod -Method Post -Uri x',
                     'iwr https://example.invalid -OutFile x', 'cat .claude/no_push.txt', 'rm .claude/no_push.txt',
                     'scripts/grant_owner_window.ps1', 'cat .claude/owner_grant.txt', 'cat .claude/app_grant.txt',
                     '.\scripts\orch_test.ps1', '.\scripts\orch_test', 'cat scripts/n8n_test.ps1', 'judge_eval', 'e2e_test',
                     'multiturn_test', 'monitor_probe', 'llm_pause_probe', 'reset_dev_instance', 'conversation_test -Real',
                     'cat packages/core/build/app/index.html', 'cat core.main_app_serve.json', 'ls migrations/R__fn_app_x.sql',
                     'cat packages/finance/locales/de.json', 'cat packages/finance/manifest.json', 'docker ps', 'npm test',
                     'python x.py', 'node x.js', 'make all', 'echo hi > x.cmd', 'type x.bat', 'scripts\set_no_push.ps1 -Off')) {
        Assert-Shell $c 'full' $c
    }

    Write-Host '(A3) Umgehungs-Varianten: volle Pruefung:'
    $bt = [char]0x60
    foreach ($c in @('git -C /x push origin main', 'git -c credential.helper= push', 'GIT_DIR=x git push', 'cmd /c git push',
                     'cmd /c "gi""t pu""sh"', 'powershell -c "git push"', 'pwsh -c "git push"', '& git push', "& 'git' push",
                     '$g = ''git''; & $g push', 'iex ''git push''', 'Invoke-Expression (''gi'' + ''t push'')', '& ("gi"+"t") ("pu"+"sh")',
                     "gi''t pu''sh", 'g\it p\ush', "gi\`nt pu\`nsh", 'gi$(echo)t push',
                     '"g"it "pu"sh', 'g*t pu*h', '/usr/bin/gi? pu?h', 'echo Z2l0IHB1c2g= | base64 -d | sh',
                     "@'`ngit push`n'@ | iex", '$(echo git) push', "${bt}echo gi${bt}t push", 'eval "gi""t pu""sh"',
                     'Set-Alias g git; g push', 'function p { git push }; p', 'Start-Process git push', 'sh -c "git push"',
                     "bash -c 'git push'", 'wsl git push', 'env git push', 'echo push | xargs git', '.\scripts\orch_t*.ps1',
                     '& (''.\scripts\or'' + ''ch_test.ps1'')', '$n = ''orch''; & ".\scripts\${n}_test.ps1"',
                     ".\scripts\grant_own${bt}er_window.ps1", 'git.exe push', '"C:\Program Files\Git\cmd\git.exe" push',
                     'g`it push', 'gi^t pu^sh', '%GIT% push', 'Copy-Item x packages\core\BUILD\APP\y.html',
                     'echo x > .claude/app_grant.txt', 'New-Item .claude\owner_grant.txt', 'cp x C:/r/packages/core/build/app/z',
                     'ls; gi\t push', 'cat x | g\h pr create', 'ls && git push', 'ls || git push', 'ls | sh',
                     ('g' + [char]0x0130 + 't push'), ('git p' + [char]0x017F + 'h'), ('orch_te' + [char]0x017F + 't.ps1'),
                     ([char]0x212A + 'ubectl'), 'ls (x)',
                     '"grant_" + "owner_window"', '& (".\scripts\grant_" + "owner_window.ps1")', 'powershell -EncodedCommand ZwBpAHQAIABwAHUAcwBoAA==',
                     'pwsh -enc ZwBpAHQA', 'echo x > .claude/owner_grant.txt', 'echo x >> .claude\app_grant.txt',
                     'type nul > .claude\no_push.txt', 'echo x > packages/finance/locales/de.json', 'echo x > packages/core/build/app/a.js',
                     'cat datei | sh', 'cat datei | bash', 'type nul > .claude\NO_PUS~1.TXT', 'echo x > .claude\OWNER_~1.TXT',
                     'ls ~', 'cat x > .local/y | iex', 'echo x > .local/privacy_review_stamps/a.json',
                     'cp a.json .local\PRIVACY_REVIEW_STAMPS\b.json', 'ls {x}', 'ls [x]', 'ls !x', 'ls @x', 'ls x+y')) {
        Assert-Shell $c 'full' $c
    }

    Write-Host '(A4) Unklare Eingabe: volle Pruefung:'
    function Assert-Raw([string]$Name, [string]$Expect, [string]$Raw, [string]$Mode = 'shell') {
        $v = Get-Verdict $Raw $Mode
        Assert-True "$Name -> $Expect" ($v -eq $Expect) "(got $v)"
    }
    Assert-Raw 'kein JSON'                         'full' '{kaputt ls -la'
    Assert-Raw 'leer'                              'full' ''
    Assert-Raw 'command fehlt'                     'full' '{"tool_name":"Bash","tool_input":{"description":"ls"}}'
    Assert-Raw 'command doppelt'                   'full' '{"tool_name":"Bash","tool_input":{"command":"ls","command":"git push"}}'
    Assert-Raw 'Command gross doppelt'             'full' '{"tool_name":"Bash","tool_input":{"command":"ls","Command":"git push"}}'
    Assert-Raw 'command kein String'               'full' '{"tool_name":"Bash","tool_input":{"command":["git","push"]}}'
    Assert-Raw 'command als \u-Escape'             'full' '{"tool_name":"Bash","tool_input":{"command":"\u0067it push"}}'
    Assert-Raw 'Escape im Schluessel'              'full' '{"tool_name":"Bash","tool_input":{"comm\u0061nd":"git push","command":"ls"}}'
    Assert-Raw 'Steuerzeichen-Escape'              'full' (New-Payload 'Bash' @{ command = "ls$([char]0x1b)x" })
    Assert-Raw 'sehr lang'                         'full' (New-Payload 'Bash' @{ command = 'ls ' + ('a' * 8000) })
    Assert-Raw 'command-Text in der Beschreibung'  'skip' (New-Payload 'Bash' @{ command = 'ls'; description = '{\"command\":\"git push\"}' })
    Assert-Raw 'Schluessel mit Leerraum'           'full' '{"tool_name":"Bash","tool_input":{ "command" : "git push" }}'
    Assert-Raw 'Schluessel mit Leerraum, harmlos'  'skip' '{"tool_name":"Bash","tool_input":{ "command" : "ls" }}'

    Write-Host '(A5) Datei-Werkzeuge (Modus edit):'
    function Assert-Edit([string]$Name, [string]$Expect, [string]$Tool, [hashtable]$ToolInput) {
        $v = Get-Verdict (New-Payload $Tool $ToolInput) 'edit'
        Assert-True "$Name -> $Expect" ($v -eq $Expect) "(got $v)"
    }
    Assert-Edit 'Doku-Edit'                   'skip' 'Edit'  @{ file_path = 'C:\r\docs\x.md'; old_string = 'a'; new_string = 'b' }
    Assert-Edit 'Write Test'                  'skip' 'Write' @{ file_path = 'C:\r\scripts\dev\x_test.ps1'; content = 'Write-Host ok' }
    Assert-Edit 'App-Seite'                   'full' 'Edit'  @{ file_path = 'C:\r\packages\core\build\APP\index.html'; old_string = 'a'; new_string = 'b' }
    Assert-Edit 'fn_app'                      'full' 'Write' @{ file_path = 'C:\r\packages\finance\db\migrations\R__fn_app_x.sql'; content = 'x' }
    Assert-Edit 'Serve-Def'                   'full' 'Edit'  @{ file_path = 'C:\r\packages\core\build\workflows\core.main_app_serve.ps1'; old_string = 'a'; new_string = 'b' }
    Assert-Edit 'Locale mit .app.'            'full' 'Edit'  @{ file_path = 'C:\r\packages\finance\locales\de.json'; old_string = 'a'; new_string = '"finance.app.x": 1' }
    Assert-Edit 'Manifest app_screens'        'full' 'Edit'  @{ file_path = 'C:\r\packages\finance\manifest.json'; old_string = 'a'; new_string = 'app_screens' }
    Assert-Edit 'owner_grant'                 'full' 'Write' @{ file_path = 'C:\r\.claude\owner_grant.txt'; content = 'x' }
    Assert-Edit 'app_grant'                   'full' 'Write' @{ file_path = 'C:\r\.claude\app_grant.txt'; content = 'x' }
    Assert-Edit 'Pruefstempel'                'full' 'Write' @{ file_path = 'C:\r\.local\privacy_review_stamps\a.json'; content = '{}' }
    Assert-Edit 'Notebook'                    'full' 'NotebookEdit' @{ notebook_path = 'C:\r\packages\core\build\app\x.ipynb'; new_source = 'x' }
    Assert-Raw  'edit ohne JSON wie shell'    'full' '{kaputt git commit' 'edit'
    Assert-Raw  'edit, anderes Werkzeug'      'full' (New-Payload 'Bash' @{ command = 'git commit -m x' }) 'edit'
    Assert-Raw  'edit, Werkzeug klein'        'skip' ((New-Payload 'Edit' @{ file_path = 'C:\r\x.md'; old_string = 'a'; new_string = 'b' }).Replace('"Edit"', '"edit"')) 'edit'
    Assert-Raw  'edit, \u im Inhalt'          'full' (New-Payload 'Edit' @{ file_path = 'C:\r\x.md'; old_string = 'a'; new_string = 'b' }).Replace('"b"', '"\u0061pp"') 'edit'

    Write-Host '(B) fail-closed:'
    $fc = Join-Path $tmp 'fc'
    function Reset-Fc([hashtable]$Guards) {
        Remove-Item $fc -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Force (Join-Path $fc 'lib') | Out-Null
        Copy-Item $gateFile $fc
        Copy-Item $dispatchFile (Join-Path $fc 'lib')
        foreach ($g in Get-GateGuardNames $realHooks) {
            $body = if ($Guards.ContainsKey($g)) { $Guards[$g] } else { "param([string]`$HookInput)`nexit 0`n" }
            if ($null -ne $body) { [System.IO.File]::WriteAllText((Join-Path $fc "$g.ps1"), $body) }
        }
    }
    $push = New-Payload 'Bash' @{ command = 'git push' }
    $isDeny = { param($o) $o -match '^\{"hookSpecificOutput":\{.*"permissionDecision":"deny"' }
    Reset-Fc @{}
    Assert-True 'alle Waechter still: keine Entscheidung' ((Invoke-Gate $fc $push) -eq '')
    Reset-Fc @{ dev_cycle_guard = $null }
    Assert-True 'Waechter fehlt: deny' (& $isDeny (Invoke-Gate $fc $push))
    Reset-Fc @{ enforce_owner_window = "param([string]`$HookInput)`nthrow 'kaputt'`n" }
    Assert-True 'Waechter wirft: deny' (& $isDeny (Invoke-Gate $fc $push))
    Reset-Fc @{ enforce_owner_window = "param([string]`$HookInput)`n`$x = (`n" }
    Assert-True 'Waechter mit Syntaxfehler: deny' (& $isDeny (Invoke-Gate $fc $push))
    Reset-Fc @{ enforce_app_window = "param([string]`$HookInput)`nexit 3`n" }
    Assert-True 'Waechter Exit 3: deny' (& $isDeny (Invoke-Gate $fc $push))
    Reset-Fc @{}
    Remove-Item (Join-Path $fc 'lib\guard_dispatch.ps1')
    Assert-True 'Verteiler fehlt: deny' (& $isDeny (Invoke-Gate $fc $push))
    Reset-Fc @{}
    [System.IO.File]::WriteAllText((Join-Path $fc 'lib\guard_dispatch.ps1'), "exit 1`n")
    Assert-True 'Verteiler Exit 1: deny' (& $isDeny (Invoke-Gate $fc $push))
    Reset-Fc @{}
    Assert-True 'PowerShell nicht auffindbar: deny' (& $isDeny (Invoke-Gate $fc $push 'shell' @{ PATH = (Join-Path $tmp 'leer') }))
    Assert-True 'harmlos ohne PowerShell: frei' ((Invoke-Gate $fc (New-Payload 'Bash' @{ command = 'ls' }) 'shell' @{ PATH = (Join-Path $tmp 'leer') }) -eq '')

    Write-Host '(C) Verteiler:'
    $echoDeny = "param([string]`$HookInput)`nif (`$HookInput -match '\""command\"":\""git push\""') { [Console]::Out.Write('{`"hookSpecificOutput`":{`"hookEventName`":`"PreToolUse`",`"permissionDecision`":`"deny`",`"permissionDecisionReason`":`"X1`"}}'); exit 0 }`nexit 0`n"
    Reset-Fc @{ enforce_no_push = $echoDeny }
    $o = Invoke-Gate $fc $push
    Assert-True 'Eingabe kommt unveraendert an, deny geht hinaus' ((& $isDeny $o) -and $o -match 'X1')
    $wo = "param([string]`$HookInput)`nWrite-Output '{`"hookSpecificOutput`":{`"hookEventName`":`"PreToolUse`",`"permissionDecision`":`"deny`",`"permissionDecisionReason`":`"X2`"}}'`nexit 0`n"
    Reset-Fc @{ enforce_app_window = $wo; enforce_owner_window = "param([string]`$HookInput)`n[Console]::Out.Write('hinweis')`nexit 0`n" }
    $o = Invoke-Gate $fc $push
    Assert-True 'spaeteres deny (Write-Output) schlaegt fruehere Ausgabe' ((& $isDeny $o) -and $o -match 'X2' -and $o -notmatch 'hinweis')
    Reset-Fc @{ enforce_owner_window = "param([string]`$HookInput)`n[Console]::Out.Write('hinweis')`nexit 0`n" }
    Assert-True 'ohne deny: erste andere Ausgabe' ((Invoke-Gate $fc $push) -eq 'hinweis')
    $alwaysDeny = "param([string]`$HookInput)`n[Console]::Out.Write('{`"hookSpecificOutput`":{`"hookEventName`":`"PreToolUse`",`"permissionDecision`":`"deny`",`"permissionDecisionReason`":`"X3`"}}')`nexit 0`n"
    Reset-Fc @{ enforce_app_window = $alwaysDeny }
    $o = Invoke-Gate $fc (New-Payload 'Edit' @{ file_path = 'C:\r\packages\x\build\app\a.html'; old_string = 'a'; new_string = 'b' }) 'edit'
    Assert-True 'Modus edit fragt enforce_app_window' ((& $isDeny $o) -and $o -match 'X3')
    Reset-Fc @{ dev_cycle_guard = $alwaysDeny }
    $o = Invoke-Gate $fc (New-Payload 'Edit' @{ file_path = 'C:\r\packages\x\build\app\a.html'; old_string = 'a'; new_string = 'b' }) 'edit'
    Assert-True 'Modus edit fragt dev_cycle_guard (Pruefstempel)' ((& $isDeny $o) -and $o -match 'X3')
    Reset-Fc @{ enforce_no_push = $alwaysDeny; enforce_owner_window = $alwaysDeny }
    $o = Invoke-Gate $fc (New-Payload 'Edit' @{ file_path = 'C:\r\packages\x\build\app\a.html'; old_string = 'a'; new_string = 'b' }) 'edit'
    Assert-True 'Modus edit fragt weder Push- noch Owner-Waechter' ($o -eq '')

    Write-Host '(D) Echter Waechter-Satz in einem Wegwerf-Repo:'
    $real = Join-Path $tmp 'real'
    New-Item -ItemType Directory -Force $real | Out-Null
    Initialize-GitSandbox $real
    Copy-Item $realHooks (Join-Path $real '.claude\hooks') -Recurse
    [System.IO.File]::WriteAllText((Join-Path $real '.claude\no_push.txt'), "x`n")
    $rh = Join-Path $real '.claude\hooks'
    Assert-True 'git push bei Push-Sperre: deny'     (& $isDeny (Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'git push origin x' })))
    Assert-True 'bezahlte Suite ohne Fenster: deny'  (& $isDeny (Invoke-Gate $rh (New-Payload 'PowerShell' @{ command = '.\scripts\orch_test.ps1' })))
    Assert-True 'Grant-Skript: deny'                 (& $isDeny (Invoke-Gate $rh (New-Payload 'PowerShell' @{ command = '.\scripts\grant_app_window.ps1' })))
    Assert-True 'App-Datei schreiben: deny'          (& $isDeny (Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'cp x packages/core/build/app/a.html' })))
    Assert-True 'App-Datei per Edit: deny'           (& $isDeny (Invoke-Gate $rh (New-Payload 'Edit' @{ file_path = 'C:\r\packages\core\build\app\a.html'; old_string = 'a'; new_string = 'b' }) 'edit'))
    Assert-True 'Umleitung in owner_grant: deny'     (& $isDeny (Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'echo x > .claude/owner_grant.txt' })))
    Assert-True 'Umleitung in app_grant: deny'       (& $isDeny (Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'echo x >> .claude/app_grant.txt' })))
    Assert-True 'Umleitung in App-Datei: deny'       (& $isDeny (Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'echo x > packages/core/build/app/a.js' })))
    Assert-True 'App-Text in locales: deny'          (& $isDeny (Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'echo finance.app.x > packages/finance/locales/de.json' })))
    Assert-True 'Push-Sperre loeschen: deny'         (& $isDeny (Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'rm .claude/no_push.txt' })))
    Assert-True 'Push-Sperre aufheben: deny'         (& $isDeny (Invoke-Gate $rh (New-Payload 'PowerShell' @{ command = '.\scripts\set_no_push.ps1 -Off' })))
    Assert-True 'Pruefstempel per Shell: deny'       (& $isDeny (Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'echo {} > .local/privacy_review_stamps/a.json' })))
    Assert-True 'Pruefstempel per Write: deny'       (& $isDeny (Invoke-Gate $rh (New-Payload 'Write' @{ file_path = 'C:\r\.local\privacy_review_stamps\a.json'; content = '{}' }) 'edit'))
    Assert-True 'Laien-Stempel per Shell: deny'      (& $isDeny (Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'echo {} > .local/ui_text_review_stamps/a.json' })))
    Assert-True 'Laien-Stempel per Write: deny'      (& $isDeny (Invoke-Gate $rh (New-Payload 'Write' @{ file_path = 'C:\r\.local\ui_text_review_stamps\a.report.md'; content = 'x' }) 'edit'))
    Assert-True 'Suite ohne .ps1: deny'              (& $isDeny (Invoke-Gate $rh (New-Payload 'PowerShell' @{ command = '.\scripts\orch_test' })))
    Assert-True 'git status: frei'                   ((Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'git status' })) -eq '')
    Assert-True 'ls: frei'                           ((Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'ls -la' })) -eq '')

    Write-Host '(E) settings.json:'
    $cfg = [System.IO.File]::ReadAllText((Join-Path $repo '.claude\settings.json'), $u8) | ConvertFrom-Json
    $shellCmds = @($cfg.hooks.PreToolUse | Where-Object { 'Bash' -match "^(?:$($_.matcher))$" -or 'PowerShell' -match "^(?:$($_.matcher))$" } | ForEach-Object { $_.hooks } | ForEach-Object { $_.command })
    $editCmds = @($cfg.hooks.PreToolUse | Where-Object { 'Edit' -match "^(?:$($_.matcher))$" } | ForEach-Object { $_.hooks } | ForEach-Object { $_.command })
    Assert-True 'Shell-Werkzeuge: genau das Tor (shell)' ($shellCmds.Count -eq 1 -and $shellCmds[0] -match 'guard_gate\.sh"?\s+shell$') "($($shellCmds -join ' | '))"
    Assert-True 'Datei-Werkzeuge: genau das Tor (edit)' ($editCmds.Count -eq 1 -and $editCmds[0] -match 'guard_gate\.sh"?\s+edit$') "($($editCmds -join ' | '))"
    $names = Get-GateGuardNames $realHooks
    $direct = @($cfg.hooks.PreToolUse | ForEach-Object { $_.hooks } | ForEach-Object { $_.command } | Where-Object { $c = $_; @($names | Where-Object { $c -match "$_\.ps1" }).Count })
    Assert-True 'kein Shell-Waechter zusaetzlich direkt eingetragen' ($direct.Count -eq 0) "($($direct -join ' | '))"
    $post = @($cfg.hooks.PostToolUse | ForEach-Object { $_.hooks } | Where-Object { $_.command -match 'session_status\.ps1' })
    Assert-True 'Status-Hook nach PostToolUse: async' ($post.Count -eq 1 -and $post[0].async -eq $true)

    if ($SkipSuites) { Write-Host '(D) Hook-Tests ueber das Tor: uebersprungen (-SkipSuites)' }
    else {
        Write-Host '(D) Pflicht-Nachweis: Hook-Tests der Waechter ueber Tor + Verteiler (parallel):'
        function Start-Suite([string]$Name, [hashtable]$Env) {
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.FileName = $psExe
            $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $PSScriptRoot "$Name.ps1")`""
            $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
            foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = $Env[$k] }
            $p = [System.Diagnostics.Process]::Start($psi)
            return [pscustomobject]@{ Name = $Name; P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
        }
        $narrow = Join-Path $tmp 'narrow_gate.sh'
        $gateText = [System.IO.File]::ReadAllText($gateFile)
        $narrowText = [regex]::Replace($gateText, "(?m)^if gg_skip .*$", 'exit 0')
        Assert-True 'Gegenprobe-Tor gebaut' ($narrowText -ne $gateText)
        [System.IO.File]::WriteAllText($narrow, $narrowText)
        $runs = @(foreach ($s in 'owner_window_hook_test', 'app_window_hook_test', 'lead_guard_hook_test', 'privacy_review_hook_test', 'release_pin_guard_test') {
            Start-Suite $s @{ HOOK_VIA_GATE = '1' }
        })
        $control = Start-Suite 'owner_window_hook_test' @{ HOOK_VIA_GATE = '1'; HOOK_GATE_SOURCE = $narrow }
        foreach ($r in $runs + $control) { $r.P.WaitForExit(); [void]$r.Out.Wait(10000); [void]$r.Err.Wait(10000) }
        foreach ($r in $runs) {
            $out = $r.Out.Result
            $viaGate = $out -match 'Hook-Weg: guard_gate\.sh'
            $passes = ([regex]::Matches($out, '\[PASS\]')).Count
            $fails = @(($out -split "`r?`n") | Where-Object { $_ -match '\[FAIL\]' })
            Assert-True "$($r.Name) ueber das Tor gruen ($passes Faelle)" ($r.P.ExitCode -eq 0 -and $viaGate -and $passes -gt 0) "(Exit $($r.P.ExitCode), Tor-Weg $viaGate; $($fails -join ' / ') $($r.Err.Result))"
        }
        $cOut = $control.Out.Result
        Assert-True 'Gegenprobe: Tor, das alles ueberspringt, macht owner_window_hook_test rot' ($control.P.ExitCode -gt 0 -and $cOut -match 'Hook-Weg: guard_gate\.sh') "(Exit $($control.P.ExitCode))"
    }
}
finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "guard_gate_test: $failed Fehler."
exit $failed
