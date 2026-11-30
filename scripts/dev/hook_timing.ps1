#Requires -Version 5.1
# hook_timing.ps1 -- misst die Wartezeit, die die Hooks aus .claude/settings.json einem Werkzeug-Aufruf hinzufuegen.
# Startet je Lauf alle Hook-Kommandos, deren Matcher auf das Werkzeug passt, gleichzeitig ueber Git-Bash (wie die App auf Windows)
# mit demselben JSON auf stdin und wartet auf das letzte; "async": true zaehlt nicht zur Wartezeit (die App wartet darauf nicht).
# PreToolUse und PostToolUse werden getrennt gemessen und addiert. -Load startet so viele CPU-Schleifen (niedrige Prioritaet
# waere zu freundlich: normale Prioritaet wie eine parallele Pruef-Session) und beendet sie am Ende.
# Aufruf:
#   .\scripts\dev\hook_timing.ps1                          # 10 Laeufe je Befehl, ohne Last, settings.json dieses Checkouts
#   .\scripts\dev\hook_timing.ps1 -Runs 20 -Load 6
#   .\scripts\dev\hook_timing.ps1 -Settings C:\x\settings.json -ProjectDir C:\x   # anderer Stand (z. B. vorher/nachher)
# Voraussetzung: Git-Bash (CLAUDE_CODE_GIT_BASH_PATH oder neben git.exe).
# Ausgabe: je Befehl Median, Minimum und Maximum in ms als Tabelle. Exit 0; Exit 1 bei fehlender Git-Bash oder unlesbarer settings.json.
# Kein Docker, kein Netz; die Hooks laufen echt (der Befehlstext wird nur geprueft, nie ausgefuehrt).
param(
    [int]$Runs = 10,
    [int]$Load = 0,
    [string]$Settings,
    [string]$ProjectDir,
    [string]$Commands = 'ls -la|Get-Content CLAUDE.md -TotalCount 5|git status --short|git log --oneline -5|git commit -m test'   # durch | getrennt
)
. (Join-Path $PSScriptRoot '..\lib\ps51_env.ps1')
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$root = (git -C $PSScriptRoot rev-parse --show-toplevel)
if (-not $ProjectDir) { $ProjectDir = $root }
if (-not $Settings) { $Settings = Join-Path $ProjectDir '.claude\settings.json' }
$ProjectDir = (Resolve-Path $ProjectDir).Path

. (Join-Path $PSScriptRoot '..\lib\hook_runner.ps1')
try { $bash = Get-GitBash } catch { Write-Host "[FAIL] $($_.Exception.Message)"; exit 1 }

$cfg = [System.IO.File]::ReadAllText($Settings, (New-Object System.Text.UTF8Encoding($false))) | ConvertFrom-Json
function Get-HookCommands([string]$Event, [string]$Tool) {
    foreach ($g in @($cfg.hooks.$Event)) {
        $m = [string]$g.matcher
        if ($m -and $m -ne '*' -and $Tool -notmatch "^(?:$m)$") { continue }
        foreach ($h in @($g.hooks)) { if ($h.type -eq 'command' -and -not $h.async) { [string]$h.command } }
    }
}

# Startet alle Kommandos gleichzeitig, schreibt das JSON auf stdin, wartet auf alle; Rueckgabe = Wandzeit in ms.
function Measure-Group([string[]]$Cmds, [string]$Json) {
    if ($Cmds.Count -eq 0) { return 0 }
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $procs = foreach ($c in $Cmds) {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $bash
        $psi.Arguments = '-c "' + $c.Replace('\', '\\').Replace('"', '\"') + '"'
        $psi.WorkingDirectory = $ProjectDir
        $psi.EnvironmentVariables['CLAUDE_PROJECT_DIR'] = $ProjectDir
        $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true; $psi.UseShellExecute = $false
        $p = [System.Diagnostics.Process]::Start($psi)
        $p.StandardInput.Write($Json); $p.StandardInput.Close()
        [pscustomobject]@{ P = $p; Out = $p.StandardOutput.ReadToEndAsync(); Err = $p.StandardError.ReadToEndAsync() }
    }
    foreach ($x in $procs) { $x.P.WaitForExit(); [void]$x.Out.Wait(5000); [void]$x.Err.Wait(5000) }
    $sw.Stop()
    return [int]$sw.Elapsed.TotalMilliseconds
}

$loaders = @()
try {
    for ($i = 0; $i -lt $Load; $i++) {
        $loaders += Start-Process -FilePath (Get-Process -Id $PID).Path -ArgumentList '-NoProfile', '-Command', 'while ($true) { }' -WindowStyle Hidden -PassThru
    }
    $pre = @(Get-HookCommands 'PreToolUse' 'Bash')
    $post = @(Get-HookCommands 'PostToolUse' 'Bash')
    Write-Host ("Hooks je Shell-Aufruf: {0} PreToolUse + {1} PostToolUse (ohne async), Last: {2} CPU-Schleifen, {3} Laeufe" -f $pre.Count, $post.Count, $Load, $Runs)
    $rows = foreach ($c in $Commands.Split('|')) {
        # session_id mit Unterstrich: der Status-Hook ignoriert sie und legt keinen Zettel im echten Status-Ordner an.
        $base = @{ session_id = 'timing_probe'; cwd = $ProjectDir; tool_name = 'Bash'; tool_input = @{ command = $c; description = 'timing' } }
        $preJson = (@{ hook_event_name = 'PreToolUse' } + $base) | ConvertTo-Json -Compress -Depth 5
        $postJson = (@{ hook_event_name = 'PostToolUse'; tool_response = @{ stdout = '' } } + $base) | ConvertTo-Json -Compress -Depth 5
        [void](Measure-Group $pre $preJson)   # Aufwaermen (Datei-Cache)
        $t = @(for ($r = 0; $r -lt $Runs; $r++) { (Measure-Group $pre $preJson) + (Measure-Group $post $postJson) }) | Sort-Object
        [pscustomobject]@{ Befehl = $c; Median = $t[[int][math]::Floor($t.Count / 2)]; Min = $t[0]; Max = $t[-1] }
    }
    $rows | Format-Table -AutoSize | Out-String -Width 200 | Write-Host
}
finally {
    foreach ($l in $loaders) { Stop-Process -Id $l.Id -Force -ErrorAction SilentlyContinue }
}
exit 0
