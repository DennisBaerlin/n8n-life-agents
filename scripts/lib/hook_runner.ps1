#Requires -Version 7.6
# hook_runner.ps1 -- startet einen Hook der Hook-Tests wie Claude Code (JSON auf stdin) und legt dafuer die Hook-Kopie an.
# Laden per Dot-Sourcing. Zwei Wege:
#   ueber das Tor (Standard, der echte Weg): die Waechter, die lib/guard_dispatch.ps1 in $ShellGuards nennt, laufen wie in
#     .claude/settings.json: Git-Bash -> source guard_gate.sh <shell|edit> -> Verteiler -> Waechter. Copy-HookSet legt dafuer
#     Tor und Verteiler neben die Kopie und fuer jeden anderen Hook eine stumme Attrappe: so entscheidet nur der Waechter unter
#     Test, und jeder Fall prueft Tor + Verteiler + diesen Waechter (Pflicht-Nachweis: kein Sperr-Fall faellt am Tor durch).
#   HOOK_VIA_GATE=0: direkt pwsh -File <hook>, zur Eingrenzung eines Fehlers.
# HOOK_GATE_SOURCE ersetzt das Tor (Gegenprobe in scripts/dev/guard_gate_test.ps1).
# Invoke-HookCases wertet Folgen unabhaengiger Faelle gleichzeitig aus; nur fuer Folgen, in denen kein Fall den Zustand aendert, den ein anderer liest.
$script:HookSourceDir = (Resolve-Path (Join-Path $PSScriptRoot '..\..\.claude\hooks')).Path
$script:HookGateAnnounced = $false

function Test-HookViaGate { return $env:HOOK_VIA_GATE -ne '0' }

# dev_cycle_guard (6) sperrt jeden git push ohne eigene Test-Container. Tests, die andere Push-Regeln pruefen, setzen erfundene
# Werte in ihre Prozess-Umgebung (die Hook-Kopie erbt sie); die Regel selbst pruefen sie mit -Env und leeren Werten.
$script:HookTestContainerVars = @('N8NTEST_CONTAINER', 'N8NTEST_PORT', 'DBTEST_CONTAINER', 'DBTEST_PG_PORT')
function Set-HookTestContainerEnv {
    foreach ($n in $script:HookTestContainerVars) { Set-Item "Env:$n" 'hooktest' }
}

# Git-Bash wie die App: CLAUDE_CODE_GIT_BASH_PATH, sonst bin\bash.exe im ersten Ordner ueber git.exe, der eins hat (git liegt je
# nach Installation in cmd\ oder mingw64\bin\). Nie das bash.exe aus System32, das ist WSL.
function Get-GitBash {
    $bash = $env:CLAUDE_CODE_GIT_BASH_PATH
    if (-not $bash) {
        $src = [string](Get-Command git -ErrorAction SilentlyContinue).Source
        $dir = if ($src) { Split-Path $src -Parent } else { '' }
        while ($dir -and -not (Test-Path -LiteralPath (Join-Path $dir 'bin\bash.exe'))) { $dir = Split-Path $dir -Parent }
        if ($dir) { $bash = Join-Path $dir 'bin\bash.exe' }
    }
    if (-not $bash -or -not (Test-Path -LiteralPath $bash)) { throw 'Git-Bash nicht gefunden (CLAUDE_CODE_GIT_BASH_PATH setzen)' }
    return $bash
}

# Namen der Waechter, die das Tor schuetzt, aus dem Verteiler eines Hook-Ordners.
function Get-GateGuardNames([string]$HooksDir = $script:HookSourceDir) {
    $text = [System.IO.File]::ReadAllText((Join-Path $HooksDir 'lib\guard_dispatch.ps1'))
    $m = [regex]::Match($text, '(?m)^\$ShellGuards\s*=\s*@\(([^)]*)\)')
    if (-not $m.Success) { throw 'lib/guard_dispatch.ps1: Zeile $ShellGuards = @(...) nicht gefunden' }
    return @([regex]::Matches($m.Groups[1].Value, "'([\w-]+)\.ps1'") | ForEach-Object { $_.Groups[1].Value })
}

# Kopiert die genannten Hooks (Dateiname oder Pfad, es zaehlt der Name) samt lib/ nach $Dest; im Tor-Weg dazu guard_gate.sh und
# stumme Attrappen fuer alle uebrigen Hooks.
function Copy-HookSet([string]$Dest, [string[]]$Hooks) {
    New-Item -ItemType Directory -Force $Dest | Out-Null
    foreach ($h in $Hooks) { Copy-Item (Join-Path $script:HookSourceDir (Split-Path $h -Leaf)) $Dest -Force }
    Copy-Item (Join-Path $script:HookSourceDir 'lib') $Dest -Recurse -Force
    if (-not (Test-HookViaGate)) { return }
    $gate = if ($env:HOOK_GATE_SOURCE) { $env:HOOK_GATE_SOURCE } else { Join-Path $script:HookSourceDir 'guard_gate.sh' }
    Copy-Item $gate (Join-Path $Dest 'guard_gate.sh') -Force
    foreach ($f in Get-ChildItem $script:HookSourceDir -File -Filter '*.ps1') {
        $target = Join-Path $Dest $f.Name
        if (-not (Test-Path -LiteralPath $target)) { [System.IO.File]::WriteAllText($target, "exit 0`n") }
    }
}

# Ein Hook aus der App erbt unter Git-Bash eine Konsole in der OEM-Codepage. Umlaut-Faelle erzwingen sie (nur Windows),
# sonst hinge ihr Urteil an der Konsole, aus der der Test laeuft.
function Invoke-InOemConsole([scriptblock]$Body) {
    if (-not $IsWindows) { return (& $Body) }
    $prev = [Console]::InputEncoding
    try { [Console]::InputEncoding = [System.Text.Encoding]::GetEncoding(850); return (& $Body) } finally { [Console]::InputEncoding = $prev }
}

function Write-HookGateNote {
    if (-not (Test-HookViaGate) -or $script:HookGateAnnounced) { return }
    Write-Host '  (Hook-Weg: guard_gate.sh -> lib/guard_dispatch.ps1)'
    $script:HookGateAnnounced = $true
}

# Wertet voneinander unabhaengige Faelle gleichzeitig aus und liefert die Ergebnisse in der Reihenfolge von $Cases. Fuer Folgen von
# Hook-Aufrufen, in denen kein Fall den Zustand aendert, den ein anderer liest (Dateien, Stempel, git); vor jedem Zustandswechsel
# des Tests ist die Folge fertig auszuwerten. $Run ist ein Skriptblock param($Case, $Context) -> Ergebnis; er laeuft in einem eigenen
# Runspace, der hook_runner.ps1 selbst laedt (Funktionen und $script:-Werte der Aufrufer-Sitzung kommen nicht mit) und nur ueber
# $Context (Hashtable, nur lesen) an Werte des Aufrufers kommt. GIT_OPTIONAL_LOCKS=0: Auch lesende git-Befehle der Hooks
# (status, diff) wuerden sonst die Index-Sperre anfassen und einen gleichzeitigen Fall stoeren. Ein Fehler in einem Fall bricht ab.
function Invoke-HookCases {
    param([object[]]$Cases, [scriptblock]$Run, [hashtable]$Context = @{}, [int]$Throttle = 3)
    Write-HookGateNote
    if ($Cases.Count -lt 2 -or $Throttle -lt 2) { return @($Cases | ForEach-Object { & $Run $_ $Context }) }
    $i = 0
    $items = @(foreach ($c in $Cases) { [pscustomobject]@{ I = $i++; C = $c } })
    $runner = Join-Path $PSScriptRoot 'hook_runner.ps1'
    $text = $Run.ToString()
    $prev = $env:GIT_OPTIONAL_LOCKS
    $env:GIT_OPTIONAL_LOCKS = '0'
    try {
        $raw = @($items | ForEach-Object -ThrottleLimit $Throttle -Parallel {
                $item = $_
                $loader = $using:runner
                . $loader
                $script:HookGateAnnounced = $true
                $sb = [scriptblock]::Create($using:text)
                try { [pscustomobject]@{ I = $item.I; R = (. $sb $item.C $using:Context) } } catch { [pscustomobject]@{ I = $item.I; Err = $_.Exception.Message } }
            })
    } finally {
        if ($null -eq $prev) { Remove-Item Env:GIT_OPTIONAL_LOCKS -ErrorAction SilentlyContinue } else { $env:GIT_OPTIONAL_LOCKS = $prev }
    }
    $bad = @($raw | Where-Object { $_.Err })
    if ($bad.Count) { throw "Invoke-HookCases: Fall $($bad[0].I) scheiterte: $($bad[0].Err)" }
    if ($raw.Count -ne $items.Count) { throw "Invoke-HookCases: $($raw.Count) Ergebnisse fuer $($items.Count) Faelle" }
    return @($raw | Sort-Object I | ForEach-Object { $_.R })
}

# Startet den Hook und liefert stdout. $Tool waehlt im Tor-Weg den Modus (Edit/Write/NotebookEdit = edit, sonst shell).
function Invoke-HookProcess {
    param([string]$Hook, [string]$Payload, [string]$Tool = '', [hashtable]$Env = @{}, [string]$WorkingDirectory = '', [switch]$RemoveGitEnv)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $hooksDir = Split-Path $Hook -Parent
    $name = [System.IO.Path]::GetFileNameWithoutExtension($Hook)
    if ((Test-HookViaGate) -and ((Get-GateGuardNames $hooksDir) -contains $name)) {
        Write-HookGateNote
        $mode = if ($Tool -in @('Edit', 'Write', 'NotebookEdit')) { 'edit' } else { 'shell' }
        $psi.FileName = Get-GitBash
        $psi.Arguments = "-c `"source '$((Join-Path $hooksDir 'guard_gate.sh').Replace('\', '/'))' $mode`""
    } else {
        $psi.FileName = (Get-Process -Id $PID).Path
        $psi.Arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$Hook`""
    }
    if ($WorkingDirectory) { $psi.WorkingDirectory = $WorkingDirectory }
    $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
    # Die App schickt UTF-8; ohne Vorgabe schriebe .NET in der Konsolen-Codepage des Tests.
    $psi.StandardInputEncoding = New-Object System.Text.UTF8Encoding($false)
    if ($RemoveGitEnv) { foreach ($k in @($psi.EnvironmentVariables.Keys | Where-Object { $_ -like 'GIT_*' })) { $psi.EnvironmentVariables.Remove($k) } }
    foreach ($k in $Env.Keys) { $psi.EnvironmentVariables[$k] = $Env[$k] }
    $p = [System.Diagnostics.Process]::Start($psi)
    $errTask = $p.StandardError.ReadToEndAsync()
    $p.StandardInput.Write($Payload); $p.StandardInput.Close()
    $out = $p.StandardOutput.ReadToEnd(); $p.WaitForExit()
    [void]$errTask.Wait(5000)
    return $out
}
