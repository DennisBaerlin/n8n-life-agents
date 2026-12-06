#Requires -Version 7.6
# Test des Tors .claude/hooks/guard_gate.sh und des Verteilers .claude/hooks/lib/guard_dispatch.ps1 (Weg aller Shell- und
# Datei-Waechter, Eintrag in .claude/settings.json). Prueft:
#   (A) Vorfilter mit einem Attrappen-Verteiler: sicher Harmloses wird uebersprungen; jeder Befehl mit Auslose-Wort, jede
#       Umgehungs-Variante (Verkettung, Quotes, Backslash, Variablen, Aufruf-Operatoren, verschachtelte Shells, Base64, Glob,
#       Nicht-ASCII, JSON-Escapes) und jede unklare Eingabe geht in die volle Pruefung.
#   (B) fail-closed: fehlender Verteiler/Waechter, Absturz, Exit ungleich 0, PowerShell nicht startbar -> deny.
#   (C) Verteiler: Eingabe kommt unveraendert an, erstes deny gewinnt, ohne deny keine Entscheidung.
#   (D) echter Waechter-Satz im Wegwerf-Repo: je Sperr-Klasse ein Fall muss ueber das Tor sperren und mit einem Tor, das alles
#       ueberspringt, durchrutschen (Gegenprobe). Alle uebrigen Sperr-Faelle laufen in den Hook-Tests der Waechter, die
#       scripts/lib/hook_runner.ps1 standardmaessig ueber Tor + Verteiler startet (geprueft unter (E)).
#   (E) settings.json: die Shell-Waechter haengen nur am Tor, der Status-Hook nach PostToolUse laeuft async; die Hook-Tests
#       nehmen ohne HOOK_VIA_GATE den Tor-Weg; der Stop-Hook .claude/hooks/sub_session_stamp_gate.ps1 ist eingetragen.
#   (F) Stop-Hook fuer Unter-Sessions im Wegwerf-Repo mit Remote und echten Stempeln: greift nur bei sauberem Baum, Commits
#       ueber dem Remote und fehlendem Stempel, einmal je Zug, nie fuer nicht registrierte Sessions.
# Kein Docker, kein Netz, keine Kosten; Wegwerf-Ordner unter $env:TEMP. Braucht Git-Bash.
# Usage:  .\scripts\dev\guard_gate_test.ps1
# Exit-Code = Anzahl Fehler.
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
$failed = 0
$tmp = Join-Path $env:TEMP ('guard_gate_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
$u8 = New-Object System.Text.UTF8Encoding($false)

function Assert-True([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}
# JSON wie JSON.stringify (Claude Code): nur \ " und Steuerzeichen escapen, so wie der Hook-Eingang
# in einer echten Sitzung aussieht (der Vorfilter des Hooks arbeitet auf diesem Text).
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

# Wie in der App: Ohne Vorgabe liest pwsh unter Git-Bash in der OEM-Codepage der Konsole. Die Umlaut-Faelle erzwingen sie (nur
# Windows), sonst hinge ihr Urteil an der Konsole, aus der der Test laeuft.
function Invoke-InOemConsole([scriptblock]$Body) {
    if (-not $IsWindows) { return (& $Body) }
    $prev = [Console]::InputEncoding
    try { [Console]::InputEncoding = [System.Text.Encoding]::GetEncoding(850); return (& $Body) } finally { [Console]::InputEncoding = $prev }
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
                     'cmd /c "gi""t pu""sh"', 'powershell -c "git push"', 'pwsh -c "git push"', '& git push', "& 'git' push",  # ps-edition: muster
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
                     '"grant_" + "owner_window"', '& (".\scripts\grant_" + "owner_window.ps1")', 'powershell -EncodedCommand ZwBpAHQAIABwAHUAcwBoAA==',  # ps-edition: muster
                     'pwsh -enc ZwBpAHQA', 'echo x > .claude/owner_grant.txt', 'echo x >> .claude\app_grant.txt',
                     'type nul > .claude\no_push.txt', 'echo x > packages/finance/locales/de.json', 'echo x > packages/core/build/app/a.js',
                     'cat datei | sh', 'cat datei | bash', 'type nul > .claude\NO_PUS~1.TXT', 'echo x > .claude\OWNER_~1.TXT',
                     'ls ~', 'cat x > .local/y | iex', 'echo x > .local/privacy_review_stamps/a.json',
                     'cp a.json .local\PRIVACY_REVIEW_STAMPS\b.json', 'mv a .local/leitung-stand-archiv/b', 'echo x > C:/m/sprint-s7-end-handover.md', 'ri .claude/lead_session.txt', 'Set-Content .claude/plans/leitung-stand.md x', 'echo Sprint: S11 > .claude/plans/leitung-stand.md', 'ls {x}', 'ls [x]', 'ls !x', 'ls @x', 'ls x+y')) {
        Assert-Shell $c 'full' $c
    }

    Write-Host '(A3b) Kopieren auf andere Rechner: volle Pruefung, Gegenprobe ohne das Wort:'
    foreach ($c in 'scp root@host:/etc/x .', 'sftp root@host', 'pscp x root@host:/y') { Assert-Shell $c 'full' $c 'Bash' }   # @ allein reicht schon
    $remote = @('scp host:/etc/x .', 'sftp host', 'rsync -a x host:/y', 'ftp host', 'pscp x host:/y', 'plink host ls')
    foreach ($c in $remote) { Assert-Shell $c 'full' $c 'Bash' }
    # Ohne Benutzer@ tragen nur die Kopier-Woerter in GG_WORDS die volle Pruefung: ohne sie fielen diese Befehle durchs Tor.
    $wordless = Join-Path $tmp 'wordless'
    New-Item -ItemType Directory -Force (Join-Path $wordless 'lib') | Out-Null
    $wlText = [System.IO.File]::ReadAllText($gateFile).Replace('scp|sftp|ftp|rsync|pscp|plink|', '')
    Assert-True 'Gegenprobe-Tor ohne Kopier-Woerter gebaut' ($wlText -ne [System.IO.File]::ReadAllText($gateFile))
    [System.IO.File]::WriteAllText((Join-Path $wordless 'guard_gate.sh'), $wlText)
    Copy-Item (Join-Path $stub 'lib\guard_dispatch.ps1') (Join-Path $wordless 'lib')
    foreach ($c in $remote) {
        $o = Invoke-Gate $wordless (New-Payload 'Bash' @{ command = $c; description = 'd' })
        Assert-True "Gegenprobe ohne Wort: $c rutscht durch" ($o -eq '')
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
    Assert-Edit 'Sprint-Ende: Archiv'         'full' 'Write' @{ file_path = 'C:\r\.local\leitung-stand-archiv\a.md'; content = 'x' }
    Assert-Edit 'Sprint-Ende: Memory'         'full' 'Write' @{ file_path = 'C:\m\sprint-s7-end-handover.md'; content = 'x' }
    Assert-Edit 'Sprint-Ende: Leitungs-Datei' 'full' 'Write' @{ file_path = 'C:\r\.claude\lead_session.txt'; content = 'x' }
    Assert-Edit 'Ein Sprint zur Zeit: Stand'  'full' 'Edit'  @{ file_path = 'C:\r\.claude\plans\leitung-stand.md'; old_string = 'Sprint: S10'; new_string = 'Sprint: S11' }
    Assert-Edit 'Ein Sprint zur Zeit: Stand neu' 'full' 'Write' @{ file_path = 'C:\r\.claude\plans\leitung-stand.md'; content = 'x' }
    Assert-Edit 'Kurzname'                    'full' 'Write' @{ file_path = 'C:\r\.local\PRIVAC~1\a.json'; content = '{}' }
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
    # Das Tor reicht UTF-8-Bytes weiter; ohne ausdrueckliche Kodierung liest pwsh sie in der OEM-Codepage der Konsole.
    $umlaut = 'Vorg' + [char]0x00E4 + 'nger'
    $echoUml = "param([string]`$HookInput)`nif (`$HookInput.Contains('Vorg' + [char]0x00E4 + 'nger')) { [Console]::Out.Write('{`"hookSpecificOutput`":{`"hookEventName`":`"PreToolUse`",`"permissionDecision`":`"deny`",`"permissionDecisionReason`":`"X4`"}}') }`nexit 0`n"
    Reset-Fc @{ enforce_no_push = $echoUml }
    $o = Invoke-InOemConsole { Invoke-Gate $fc (New-Payload 'Bash' @{ command = "git log # $umlaut" }) }
    Assert-True 'Umlaut kommt beim Waechter als Umlaut an' ((& $isDeny $o) -and $o -match 'X4') "($o)"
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
    # enforce_owner_rules laedt die Charta-Sperren aus scripts/lib (Repo-Ordner ueber dem Hook-Ordner).
    New-Item -ItemType Directory -Force (Join-Path $real 'scripts\lib') | Out-Null
    # sprint_end_guard laedt scripts/lib/sprint_end.ps1 (Erkennung) und nach einem Treffer sprint_end_data.ps1 samt Bibliotheken.
    foreach ($l in 'rule_guards.ps1', 'owner_vermerk.ps1', 'ui_text_review.ps1', 'ci_wait.ps1', 'github_runs.ps1', 'sprint_end.ps1', 'sprint_end_data.ps1', 'docker_cleanup_select.ps1', 'version_pins.ps1') { Copy-Item (Join-Path $repo "scripts\lib\$l") (Join-Path $real 'scripts\lib\') }
    [System.IO.File]::WriteAllText((Join-Path $real '.claude\no_push.txt'), "x`n")
    $rh = Join-Path $real '.claude\hooks'
    # Jeder Fall muss ueber das echte Tor sperren; mit einem Tor, das alles ueberspringt, muss er durchrutschen (Gegenprobe:
    # die Faelle haengen wirklich am Tor, ein zu enger Vorfilter wuerde hier und in den Hook-Tests rot).
    $realCases = @(
        @('git push bei Push-Sperre', 'shell', (New-Payload 'Bash' @{ command = 'git push origin x' })),
        @('bezahlte Suite ohne Fenster', 'shell', (New-Payload 'PowerShell' @{ command = '.\scripts\orch_test.ps1' })),
        @('Grant-Skript', 'shell', (New-Payload 'PowerShell' @{ command = '.\scripts\grant_app_window.ps1' })),
        @('App-Datei schreiben', 'shell', (New-Payload 'Bash' @{ command = 'cp x packages/core/build/app/a.html' })),
        @('App-Datei per Edit', 'edit', (New-Payload 'Edit' @{ file_path = 'C:\r\packages\core\build\app\a.html'; old_string = 'a'; new_string = 'b' })),
        @('Umleitung in owner_grant', 'shell', (New-Payload 'Bash' @{ command = 'echo x > .claude/owner_grant.txt' })),
        @('Umleitung in app_grant', 'shell', (New-Payload 'Bash' @{ command = 'echo x >> .claude/app_grant.txt' })),
        @('Umleitung in App-Datei', 'shell', (New-Payload 'Bash' @{ command = 'echo x > packages/core/build/app/a.js' })),
        @('App-Text in locales', 'shell', (New-Payload 'Bash' @{ command = 'echo finance.app.x > packages/finance/locales/de.json' })),
        @('Push-Sperre loeschen', 'shell', (New-Payload 'Bash' @{ command = 'rm .claude/no_push.txt' })),
        @('Push-Sperre aufheben', 'shell', (New-Payload 'PowerShell' @{ command = '.\scripts\set_no_push.ps1 -Off' })),
        @('Pruefstempel per Shell', 'shell', (New-Payload 'Bash' @{ command = 'echo {} > .local/privacy_review_stamps/a.json' })),
        @('Pruefstempel per Write', 'edit', (New-Payload 'Write' @{ file_path = 'C:\r\.local\privacy_review_stamps\a.json'; content = '{}' })),
        @('Laien-Stempel per Shell', 'shell', (New-Payload 'Bash' @{ command = 'echo {} > .local/ui_text_review_stamps/a.json' })),
        @('Laien-Stempel per Write', 'edit', (New-Payload 'Write' @{ file_path = 'C:\r\.local\ui_text_review_stamps\a.report.md'; content = 'x' })),
        @('Suite ohne .ps1', 'shell', (New-Payload 'PowerShell' @{ command = '.\scripts\orch_test' })),
        @('Gate umgehen (--no-verify)', 'shell', (New-Payload 'Bash' @{ command = 'git commit --no-verify -m x' }))
    )
    $narrowDir = Join-Path $tmp 'narrow'
    Copy-Item $rh $narrowDir -Recurse
    $gateText = [System.IO.File]::ReadAllText($gateFile)
    $narrowText = [regex]::Replace($gateText, '(?m)^if gg_skip .*$', 'exit 0')
    Assert-True 'Gegenprobe-Tor gebaut' ($narrowText -ne $gateText)
    [System.IO.File]::WriteAllText((Join-Path $narrowDir 'guard_gate.sh'), $narrowText)
    foreach ($c in $realCases) {
        Assert-True "$($c[0]): deny" (& $isDeny (Invoke-Gate $rh $c[2] $c[1]))
        Assert-True "$($c[0]): Gegenprobe rutscht durch" (-not (& $isDeny (Invoke-Gate $narrowDir $c[2] $c[1])))
    }
    Assert-True 'git status: frei'                   ((Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'git status' })) -eq '')
    Assert-True 'ls: frei'                           ((Invoke-Gate $rh (New-Payload 'Bash' @{ command = 'ls -la' })) -eq '')
    # Ein Sprint zur Zeit ueber den ganzen Weg (Tor, Verteiler, alle Datei-Waechter): die Leitung aendert andere Zeilen des Stands
    # frei, die Zeile "Sprint:" nicht. sprint_end_guard laedt dafuer scripts/lib/sprint_end_order.ps1.
    Copy-Item (Join-Path $repo 'scripts\lib\sprint_end_order.ps1') (Join-Path $real 'scripts\lib\')
    New-Item -ItemType Directory -Force (Join-Path $real '.claude\plans') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $real '.claude\lead_session.txt'), "local_1ead`n")
    $standFile = Join-Path $real '.claude\plans\leitung-stand.md'
    [System.IO.File]::WriteAllText($standFile, "# Stand`nSprint: S10`nSprint-Start: 2026-12-04 11:56`n`n## Sperren`n- keine`n", $u8)
    $asLead = @{ CLAUDE_CODE_HOST_SESSION_ID = 'local_1ead' }
    $o = Invoke-Gate $rh (New-Payload 'Edit' @{ file_path = $standFile; old_string = '- keine'; new_string = '- eine neue Sperre' }) 'edit' $asLead
    Assert-True 'Stand: Leitung aendert eine andere Zeile: frei' ($o -eq '') "($o)"
    $o = Invoke-Gate $rh (New-Payload 'Edit' @{ file_path = $standFile; old_string = 'Sprint: S10'; new_string = 'Sprint: S11' }) 'edit' $asLead
    Assert-True 'Stand: Leitung schreibt Sprint S10 -> S11: deny' (& $isDeny $o) "($o)"
    $o = Invoke-Gate $rh (New-Payload 'PowerShell' @{ command = "Set-Content $standFile 'Sprint: S11'" }) 'shell' $asLead
    Assert-True 'Stand: Leitung schreibt Sprint: S11 per Shell: deny' (& $isDeny $o) "($o)"
    $o = Invoke-Gate $rh (New-Payload 'Edit' @{ file_path = $standFile; old_string = 'Sprint: S10'; new_string = 'Sprint: S11' }) 'edit' @{ CLAUDE_CODE_HOST_SESSION_ID = 'local_unter' }
    Assert-True 'Stand: andere Session als die Leitung: frei' ($o -eq '') "($o)"
    # Frischer Stand nach dem Archiv: die Zeilen mit Umlaut muessen ueber Tor und Verteiler lesbar bleiben.
    New-Item -ItemType Directory -Force (Join-Path $real '.local\leitung-stand-archiv') | Out-Null
    [System.IO.File]::WriteAllText((Join-Path $real '.local\leitung-stand-archiv\s10.md'), "# Stand`nSprint: S10`n", $u8)
    Remove-Item -LiteralPath $standFile
    $fresh = "# Stand`nSprint: S11`nSprint-Start: 2026-12-10 12:00`n$($umlaut): .local/leitung-stand-archiv/s10.md, .local/leitung-stand-archiv/j.md`n$([char]0x00DC)bergabe: 2026-12-10 12:00`n"
    $o = Invoke-InOemConsole { Invoke-Gate $rh (New-Payload 'Write' @{ file_path = $standFile; content = $fresh }) 'edit' $asLead }
    Assert-True 'Stand: frischer Stand S11 nach archiviertem S10: frei' ($o -eq '') "($o)"
    $o = Invoke-InOemConsole { Invoke-Gate $rh (New-Payload 'Write' @{ file_path = $standFile; content = $fresh.Replace("$($umlaut):", 'Sonstiges:') }) 'edit' $asLead }
    Assert-True 'Stand: frischer Stand ohne Vorgaenger-Zeile: deny (Gegenprobe)' (& $isDeny $o) "($o)"

    Write-Host '(E) settings.json:'
    $cfg = [System.IO.File]::ReadAllText((Join-Path $repo '.claude\settings.json'), $u8) | ConvertFrom-Json
    $shellCmds = @($cfg.hooks.PreToolUse | Where-Object { 'Bash' -match "^(?:$($_.matcher))$" -or 'PowerShell' -match "^(?:$($_.matcher))$" } | ForEach-Object { $_.hooks } | ForEach-Object { $_.command })
    $editCmds = @($cfg.hooks.PreToolUse | Where-Object { 'Edit' -match "^(?:$($_.matcher))$" } | ForEach-Object { $_.hooks } | ForEach-Object { $_.command })
    Assert-True 'Shell-Werkzeuge: genau das Tor (shell)' ($shellCmds.Count -eq 1 -and $shellCmds[0] -match 'guard_gate\.sh"?\s+shell$') "($($shellCmds -join ' | '))"
    Assert-True 'Datei-Werkzeuge: genau das Tor (edit)' ($editCmds.Count -eq 1 -and $editCmds[0] -match 'guard_gate\.sh"?\s+edit$') "($($editCmds -join ' | '))"
    $names = Get-GateGuardNames $realHooks
    # Nur Eintraege fuer Shell- und Datei-Werkzeuge zaehlen: sprint_end_guard steht zusaetzlich direkt fuer die MCP-Werkzeuge (Titel, Pin, Leeren).
    $direct = @($cfg.hooks.PreToolUse | Where-Object { $m = $_.matcher; @('Bash', 'PowerShell', 'Edit', 'Write', 'NotebookEdit' | Where-Object { $_ -match "^(?:$m)$" }).Count } | ForEach-Object { $_.hooks } | ForEach-Object { $_.command } | Where-Object { $c = $_; @($names | Where-Object { $c -match "$_\.ps1" }).Count })
    Assert-True 'kein Shell-Waechter zusaetzlich direkt eingetragen' ($direct.Count -eq 0) "($($direct -join ' | '))"
    $post = @($cfg.hooks.PostToolUse | ForEach-Object { $_.hooks } | Where-Object { $_.command -match 'session_status\.ps1' })
    Assert-True 'Status-Hook nach PostToolUse: async' ($post.Count -eq 1 -and $post[0].async -eq $true)
    $prevVia = $env:HOOK_VIA_GATE
    $env:HOOK_VIA_GATE = $null; $viaDefault = Test-HookViaGate
    $env:HOOK_VIA_GATE = '0'; $viaOff = Test-HookViaGate
    $env:HOOK_VIA_GATE = $prevVia
    Assert-True 'Hook-Tests nehmen ohne Schalter den Tor-Weg' ($viaDefault -and -not $viaOff)

    # Stop-Hook fuer Unter-Sessions (committet, aber nicht gestempelt): eingetragen und sein Test gruen. Er haengt an diesem
    # Commit-Haken, weil er dieselbe Stempel-Pruefung nutzt wie die Push-Waechter.
    $stopCmds = @($cfg.hooks.Stop | ForEach-Object { $_.hooks } | ForEach-Object { $_.command })
    $stopHook = '.claude/hooks/sub_session_stamp_gate.ps1'
    Assert-True 'Stop-Hook sub_session_stamp_gate eingetragen' (@($stopCmds | Where-Object { $_.Contains($stopHook) }).Count -eq 1)

    # (F) Stop-Hook .claude/hooks/sub_session_stamp_gate.ps1 in einem Wegwerf-Repo mit Wegwerf-Remote, echte Stempel.
    $sandbox = Join-Path $tmp 'stop'
    $bare = Join-Path $tmp 'stop_remote'
    New-Item -ItemType Directory -Force $sandbox, $bare | Out-Null
    Initialize-GitSandbox $sandbox
    Invoke-SandboxGit @('init', '-q', '--bare', '-b', 'main', $bare)
    Copy-HookSet (Join-Path $sandbox '.claude\hooks') @('.claude\hooks\sub_session_stamp_gate.ps1')
    foreach ($name in 'privacy_lint.ps1', 'owner_fact_lint.ps1', 'privacy_outgoing.ps1', 'privacy_review_stamp.ps1',
        'lib\owner_machine.ps1', 'lib\ui_text_review.ps1', 'lib\lint_allowlist.ps1', 'build\privacy_lint_allowlist.json') {
        $dst = Join-Path $sandbox "scripts\$name"
        New-Item -ItemType Directory -Force (Split-Path $dst) | Out-Null
        Copy-Item (Join-Path $repo "scripts\$name") $dst
    }
    Write-SandboxFile '.gitignore' ".local/`n.env`n.claude/sub_sessions.txt`n"
    Write-SandboxFile '.env' "OWNER_CHAT_ID=12345678`n"
    Write-SandboxFile '.local\privacy_denylist.txt' "Zauberwort`n"
    Write-SandboxFile 'doc.txt' "eins`n"
    Invoke-SandboxGit @('add', '-A')
    Invoke-SandboxGit @('commit', '-q', '-m', 'eins')
    Invoke-SandboxGit @('remote', 'add', 'origin', $bare)
    Invoke-SandboxGit @('push', '-q', 'origin', 'main')
    Write-SandboxFile '.claude\sub_sessions.txt' "local_kind`n"
    $hook = Join-Path $sandbox '.claude\hooks\sub_session_stamp_gate.ps1'

    # 'block' (zurueck an die Arbeit), 'still' (keine Ausgabe) oder die rohe Ausgabe.
    function Get-StopVerdict([string]$Session = 'local_kind', [bool]$Active = $false, [string]$Cwd = $sandbox) {
        $p = @{ session_id = 'c1'; hook_event_name = 'Stop'; stop_hook_active = $Active; cwd = $Cwd } | ConvertTo-Json -Compress
        $out = Invoke-HookProcess -Hook $hook -Payload $p -Tool '' -Env @{ CLAUDE_CODE_HOST_SESSION_ID = $Session } -RemoveGitEnv
        if ($out -match '^\{"decision":"block","reason":".+"\}$' -or $out -match '^\{"reason":".+","decision":"block"\}$') { return 'block' }
        if (-not $out) { return 'still' }
        return $out
    }

    Write-Host '(F) Nichts ueber dem Remote:'
    Assert-True 'main wie origin/main: still' ((Get-StopVerdict) -eq 'still')

    Write-Host '(F) Neuer Branch mit Commit, ohne Stempel:'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/a')
    Add-Content -LiteralPath (Join-Path $sandbox 'doc.txt') -Value 'zwei' -Encoding UTF8
    Invoke-SandboxGit @('commit', '-q', '-am', 'zwei')
    Assert-True 'registriert, sauber, ungestempelt: block' ((Get-StopVerdict) -eq 'block') (Get-StopVerdict)
    Assert-True 'aus einem Unterordner: block' ((Get-StopVerdict -Cwd (Join-Path $sandbox 'scripts')) -eq 'block')
    Assert-True 'zweiter Stop im selben Zug: still' ((Get-StopVerdict -Active $true) -eq 'still')
    Assert-True 'nicht registrierte Session: still' ((Get-StopVerdict -Session 'local_fremd') -eq 'still')
    Assert-True 'ohne Session-Kennung: still' ((Get-StopVerdict -Session '') -eq 'still')
    Write-SandboxFile 'neu.txt' "x`n"
    Assert-True 'uncommittete Datei (laeuft noch): still' ((Get-StopVerdict) -eq 'still')
    Remove-Item (Join-Path $sandbox 'neu.txt')
    Add-Content -LiteralPath (Join-Path $sandbox 'doc.txt') -Value 'drei' -Encoding UTF8
    Assert-True 'geaenderte Datei (laeuft noch): still' ((Get-StopVerdict) -eq 'still')
    Invoke-SandboxGit @('checkout', '-q', '--', 'doc.txt')

    Write-Host '(F) Mit Stempel:'
    & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -File (Join-Path $sandbox 'scripts\privacy_review_stamp.ps1') -Ref HEAD -Remote origin -DestRef feat/a *> $null
    Assert-True 'Stempel gesetzt' ($LASTEXITCODE -eq 0)
    Assert-True 'gestempelt: still' ((Get-StopVerdict) -eq 'still')
    Add-Content -LiteralPath (Join-Path $sandbox 'doc.txt') -Value 'vier' -Encoding UTF8
    Invoke-SandboxGit @('commit', '-q', '-am', 'vier')
    Assert-True 'neuer Commit nach dem Stempel: block' ((Get-StopVerdict) -eq 'block')

    Write-Host '(F) Branch auf dem Remote:'
    Invoke-SandboxGit @('push', '-q', 'origin', 'feat/a')
    Assert-True 'alles schon auf origin/feat/a: still' ((Get-StopVerdict) -eq 'still')
    Add-Content -LiteralPath (Join-Path $sandbox 'doc.txt') -Value 'fuenf' -Encoding UTF8
    Invoke-SandboxGit @('commit', '-q', '-am', 'fuenf')
    Assert-True 'neuer Commit ueber origin/feat/a: block' ((Get-StopVerdict) -eq 'block')
    Write-Host '(F) Branch ab einem gepushten Sammel-Branch:'
    Invoke-SandboxGit @('push', '-q', 'origin', 'feat/a')
    Invoke-SandboxGit @('checkout', '-q', '-b', 'integ/x', 'feat/a')
    Invoke-SandboxGit @('push', '-q', 'origin', 'integ/x')
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/b', 'integ/x')
    Assert-True 'neuer Branch ab gepushtem Sammel-Branch, ohne eigene Commits: still' ((Get-StopVerdict) -eq 'still') (Get-StopVerdict)
    Add-Content -LiteralPath (Join-Path $sandbox 'doc.txt') -Value 'sechs' -Encoding UTF8
    Invoke-SandboxGit @('commit', '-q', '-am', 'sechs')
    Assert-True 'derselbe Branch mit eigenem ungestempeltem Commit: block' ((Get-StopVerdict) -eq 'block')
    Invoke-SandboxGit @('remote', 'set-url', 'origin', (Join-Path $tmp 'gibt_es_nicht'))
    Assert-True 'Remote nicht erreichbar (nicht pruefbar): still' ((Get-StopVerdict) -eq 'still')
}
finally {
    Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host "guard_gate_test: $failed Fehler."
exit $failed
