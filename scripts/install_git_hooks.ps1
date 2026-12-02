#Requires -Version 7.6
# Installiert die Git-Hooks via prek (Rust-Binary, kein Python). Einmal nach dem Clone:
#   winget install --id j178.Prek      # Runner einmalig installieren
#   .\scripts\install_git_hooks.ps1     # Hooks in .git/hooks verdrahten
#
# prek liest .pre-commit-config.yaml (die Single-Source der Durchsetzung). Stages:
#   pre-commit  = deterministische Domaenen-Linter (doc/config/workflow/contract/catalog/fn) + Hygiene
#   pre-merge-commit = nur ratchet_guard: ein sauberer Merge loest pre-commit nicht aus
#   pre-push    = LAN/live + langsam (db_test/infra_test) + LLM-Suiten-Empfehlung
#   post-merge/post-commit = generierte Dateien nach Merge neu bauen (post-commit nur fuer einen von Hand aufgeloesten Konflikt-Merge)
#   commit-msg  = Conventional Commits
# Rot heisst: Ursache beheben und neu versuchen (Owner-Charta 4); die Haken zu umgehen sperrt scripts/lib/rule_guards.ps1 (R6).
# Exit 0 = Hooks verdrahtet; prek fehlt oder `prek install` scheitert -> throw.

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$RepoRoot = git -C $PSScriptRoot rev-parse --show-toplevel
. "$PSScriptRoot\lib\devenv.ps1"

# prek finden (geteilte 3-stufige Aufloesung: PATH -> winget-Links-Shim -> Packages-Scan).
$prek = Resolve-Prek
if (-not $prek) {
    throw "prek nicht gefunden. Erst installieren:  winget install --id j178.Prek  (dann Shell neu starten) -- oder scripts/setup_dev_env.ps1."
}

Push-Location $RepoRoot
try {
    # --overwrite entfernt Alt-/Legacy-Hooks (sonst laeuft prek den alten pre-push zusaetzlich mit).
    & $prek install --overwrite --hook-type pre-commit --hook-type pre-merge-commit --hook-type pre-push --hook-type commit-msg --hook-type post-merge --hook-type post-commit
    if ($LASTEXITCODE -ne 0) { throw "prek install fehlgeschlagen (Exit $LASTEXITCODE)." }
} finally {
    Pop-Location
}

Write-Host "Installiert: pre-commit + pre-merge-commit + pre-push + commit-msg + post-merge + post-commit Hooks via prek." -ForegroundColor Green
Write-Host "Voll-Lauf jederzeit: prek run --all-files . Rot: Ursache beheben und neu versuchen, die Haken nie umgehen." -ForegroundColor Cyan
