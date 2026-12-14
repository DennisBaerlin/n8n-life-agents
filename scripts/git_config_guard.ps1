#Requires -Version 7.6
# git_config_guard.ps1 -- Waechter am Ende aller Haken: Die gemeinsame .git/config traegt kein fremdes core.worktree.
# Ein git init oder git config unter den Variablen eines Haken-Laufs (GIT_DIR, GIT_WORK_TREE) schreibt core.worktree in die
# gemeinsame Config; danach arbeitet jeder Ordner ohne eigenes core.worktree auf dem genannten Ordner, ein `git checkout -- .`
# ueberschreibt dort fremde Arbeit. Die Wurzel sperrt hook_path_lint (git init/config nur nach Clear-GitEnvironment), aber erst
# im selben Lauf, in dem der Test schon schreibt. Darum laeuft dieser Waechter in der letzten Gruppe, entfernt den Eintrag sofort
# und laesst den Lauf scheitern. Mechanik und Ausnahmen: Repair-SharedWorktreeConfig (scripts/lib/git_sandbox.ps1).
# Aufrufer: prek (Hook git-config-guard, hoechste priority, alle Stufen mit Test-Haken). Test: scripts/dev/git_sandbox_test.ps1.
# Usage:  .\scripts\git_config_guard.ps1
# Exit 0 = kein fremder Eintrag, 1 = Eintrag gefunden und entfernt, 2 = nicht pruefbar.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
trap { Write-Host "  [FAIL] gemeinsame git-Config nicht pruefbar: $($_.Exception.Message)" -ForegroundColor Red; exit 2 }
. (Join-Path $PSScriptRoot 'lib\git_sandbox.ps1')
$removed = Repair-SharedWorktreeConfig $PSScriptRoot
if ($null -eq $removed) { exit 0 }
Write-Host "  [FAIL] core.worktree = $removed stand in der gemeinsamen .git/config und ist jetzt entfernt." -ForegroundColor Red
Write-Host '         Bis eben arbeitete jeder Ordner ohne eigenes core.worktree auf diesem Ordner. Ein Haken dieses Laufs hat git init'
Write-Host '         oder git config ohne vorher geleerte git-Umgebung aufgerufen: hook_path_lint nennt die Datei.'
exit 1
