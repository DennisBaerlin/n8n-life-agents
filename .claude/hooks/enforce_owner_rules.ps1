#Requires -Version 7.6
# PreToolUse-Waechter (Bash|PowerShell, hinter lib/guard_dispatch.ps1): die Sperren der Owner-Charta fuer Shell-Befehle aus
# scripts/lib/rule_guards.ps1 (Invoke-RuleGuards): Abnahme vor Merge nach main, Einspielen nach main nur mit Beleg, keine umgangenen Gates, kein Push aus
# Unter-Sessions, Push der Leitung nur aus .claude/worktrees/lead-push, main/Tags nur mit Owner-Vermerk, Proxmox nur aus der
# Operator-Session. Die Regeln und ihre Meldungen stehen in der Bibliothek; hier nur Wort-Tor, Eingabe lesen und deny schreiben.
# Wort-Tor: Jede Regel sperrt nur Befehle, deren roher Text ein Wort ihrer Zeile in Get-RuleGuardWords enthaelt (reine
# Teilstring-Suche ohne Gross/Klein; "gh" trifft auch "github", gewollt). Ohne ein solches Wort (Tor frei) endet der Hook, ohne
# die Bibliothek zu laden. Wirft das Tor oder ist die Tabelle leer, gilt Tor trifft und alles wird wie ohne Tor geprueft.
# Fehlt die Bibliothek, wirft bei Tor trifft der Dot-Source und der Verteiler sperrt (fail-closed); eine Ausnahme im Regel-Lauf
# sperrt damit nur noch Befehle mit Tor-Wort.
# Grenze: Der Waechter in scripts/dev/rule_guards_test.ps1 (Abschnitt 9) prueft die Tabelle nur gegen getestete Sperr-Faelle und
# die Aufrufe in Invoke-RuleGuards. Wer eine Regel um eine neue Erkennung erweitert, prueft die Tabelle und legt einen Sperr-Fall an.
# Arbeitsordner des Befehls: cwd der Hook-Eingabe (Ordner der Session), sonst der Repo-Ordner dieses Hooks.
# Test: scripts/dev/owner_rules_hook_test.ps1. ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage).
param([string]$HookInput)   # vom Verteiler lib/guard_dispatch.ps1; direkt gestartet: stdin

# Regel-Funktion -> Woerter, von denen eines im Befehl stehen muss, damit die Regel sperren kann. Ein Wort ist ein Teil dessen,
# was die Regel sucht (Skriptname ohne ".ps1", Programmname ohne Pfad und ".exe"), nie laenger.
function Get-RuleGuardWords {
    [ordered]@{
        'Test-NoVerifyRule'        = @('git')
        'Test-SubSessionPushRule'  = @('git', 'push_branch')
        'Test-PushLocationRule'    = @('git')
        'Test-ProtectedPushRule'   = @('git')
        'Test-SprintMergeRoleRule' = @('sprint_merge', 'pwsh', 'powershell')   # ps-edition: muster
        'Test-MergeAbnahmeRule'    = @('git', 'gh', 'pr_merge', 'pwsh', 'powershell')   # ps-edition: muster
        'Test-MainMergeRule'       = @('gh', 'pr_merge', 'pwsh', 'powershell')   # ps-edition: muster
        'Test-ProxmoxRule'         = @('ssh', 'scp', 'sftp', 'rsync', 'plink', 'pscp')
    }
}

# Beide Vergleiche der Regeln (IndexOf OrdinalIgnoreCase, -match ohne Gross/Klein): trifft eher mehr als weniger.
function Test-RuleGuardWord([string]$Command, [string]$Word) {
    return $Command.IndexOf($Word, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or $Command -match [regex]::Escape($Word)
}

function Test-RuleGuardGate([string]$Command) {
    $any = $false
    foreach ($row in (Get-RuleGuardWords).Values) {
        foreach ($w in $row) { $any = $true; if (Test-RuleGuardWord $Command $w) { return $true } }
    }
    return -not $any
}

$inp = if ($PSBoundParameters.ContainsKey('HookInput')) { $HookInput } else { [Console]::In.ReadToEnd() }
try { $j = $inp | ConvertFrom-Json } catch { exit 0 }
$cmd = [string]$j.tool_input.command
if (-not $cmd) { exit 0 }
$hit = $true
try { $hit = [bool](Test-RuleGuardGate $cmd) } catch { $hit = $true }
if (-not $hit) { exit 0 }

$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $repo 'scripts\lib\rule_guards.ps1')
$cwd = [string]$j.cwd
if (-not $cwd -or -not (Test-Path -LiteralPath $cwd)) { $cwd = $repo }
$reason = Invoke-RuleGuards $cmd $cwd $env:CLAUDE_CODE_HOST_SESSION_ID $null
if (-not $reason) { exit 0 }

$out = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = [string]$reason } } | ConvertTo-Json -Compress -Depth 5
[Console]::Out.Write($out)
exit 0
