#Requires -Version 7.6
# PreToolUse-Waechter (Bash|PowerShell, hinter lib/guard_dispatch.ps1): die Sperren der Owner-Charta fuer Shell-Befehle aus
# scripts/lib/rule_guards.ps1 (Invoke-RuleGuards): Abnahme vor Merge nach main, Einspielen nach main nur mit Beleg, keine umgangenen Gates, kein Push aus
# Unter-Sessions, Push der Leitung nur aus .claude/worktrees/lead-push, main/Tags nur mit Owner-Vermerk, Proxmox nur aus der
# Operator-Session. Die Regeln und ihre Meldungen stehen in der Bibliothek; hier nur Eingabe lesen und deny schreiben.
# Arbeitsordner des Befehls: cwd der Hook-Eingabe (Ordner der Session), sonst der Repo-Ordner dieses Hooks.
# Fehlt die Bibliothek, wirft der Dot-Source und der Verteiler sperrt (fail-closed). Kein Match -> kein Output.
# Test: scripts/dev/owner_rules_hook_test.ps1. ASCII-only + Compact-JSON (stdout laeuft in der OEM-Codepage).
param([string]$HookInput)   # vom Verteiler lib/guard_dispatch.ps1; direkt gestartet: stdin
$inp = if ($PSBoundParameters.ContainsKey('HookInput')) { $HookInput } else { [Console]::In.ReadToEnd() }
try { $j = $inp | ConvertFrom-Json } catch { exit 0 }
$cmd = [string]$j.tool_input.command
if (-not $cmd) { exit 0 }

$repo = Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
. (Join-Path $repo 'scripts\lib\rule_guards.ps1')
$cwd = [string]$j.cwd
if (-not $cwd -or -not (Test-Path -LiteralPath $cwd)) { $cwd = $repo }
$reason = Invoke-RuleGuards $cmd $cwd $env:CLAUDE_CODE_HOST_SESSION_ID $null
if (-not $reason) { exit 0 }

$out = @{ hookSpecificOutput = @{ hookEventName = 'PreToolUse'; permissionDecision = 'deny'; permissionDecisionReason = [string]$reason } } | ConvertTo-Json -Compress -Depth 5
[Console]::Out.Write($out)
exit 0
