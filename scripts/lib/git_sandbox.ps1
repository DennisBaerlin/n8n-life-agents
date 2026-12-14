#Requires -Version 7.6
# git_sandbox.ps1 -- Sicherung fuer Tests, die ein Wegwerf-Repo anlegen. Im Commit-Hook setzt git GIT_DIR, GIT_INDEX_FILE & Co.:
# mit ihnen trifft jeder git-Aufruf das echte Repo, auch mit 'git -C <temp>' (ein git init schreibt so core.worktree in
# die gemeinsame .git/config, ein git add ersetzt den Index). Darum: zuerst Clear-GitEnvironment, dann Initialize-GitSandbox.
# Selbsttest: scripts/dev/git_sandbox_test.ps1 (Hook-Umgebung inkl. Worktree, gemeinsame Config, Aufrufer) und
# scripts/dev/privacy_lint_test.ps1 (Abschnitt Sandbox), gegen ein Wegwerf-"echtes" Repo.

# Variablen per Set-Item loeschen: [Environment]::SetEnvironmentVariable(name, $null) legt unter PowerShell 7.6 eine leere an
# statt zu loeschen (aus $null wird ''), git bricht dann mit "not a git repository: ''" ab.
function Clear-GitEnvironment {
    foreach ($n in @(Get-ChildItem Env: | Where-Object { $_.Name -like 'GIT_*' } | ForEach-Object { $_.Name })) {
        Set-Item "Env:$n" $null
    }
}

# Legt in $Dir ein Repo an und bricht ab, wenn git danach woanders arbeitet. Weitere Schritte schreiben erst nach dieser Pruefung.
# Gesetzte Variablen, die git auf ein anderes Repo lenken (GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE, GIT_COMMON_DIR, GIT_OBJECT_DIRECTORY,
# GIT_ALTERNATE_OBJECT_DIRECTORIES, GIT_NAMESPACE), brechen schon vor dem `git init` ab: Die Pruefung unten kaeme zu spaet, das init
# hat dann core.worktree in die gemeinsame Config des echten Repos geschrieben (unter prek: Worktree-Pfad, alle Worktrees treffen ihn).
function Initialize-GitSandbox([string]$Dir) {
    $redirect = 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_NAMESPACE'
    $set = $redirect | Where-Object { [Environment]::GetEnvironmentVariable($_) }
    if ($set) { throw "Initialize-GitSandbox: $($set -join ', ') gesetzt (Commit-Hook) -- vor dem Wegwerf-Repo Clear-GitEnvironment aufrufen." }
    & git -C $Dir init -q -b main *> $null
    $top = [string](& git -C $Dir rev-parse --show-toplevel)
    $want = [System.IO.Path]::GetFullPath((Resolve-Path -LiteralPath $Dir).Path).TrimEnd('\', '/')
    if (-not $top -or [System.IO.Path]::GetFullPath($top).TrimEnd('\', '/') -ne $want) { throw "git arbeitet nicht im Wegwerf-Repo: $top" }
    # In der Repo-Config statt nur je Aufruf: Auch direkte git-Aufrufe der Tests und Haken sollen LF schreiben. Unter Windows ist
    # autocrlf=true ueblich; ein Merge schriebe dann CRLF, und ein spaeterer Aufruf mit false haelt die Datei fuer geaendert.
    & git -C $Dir config core.autocrlf false
    if ($LASTEXITCODE -ne 0) { throw "core.autocrlf im Wegwerf-Repo nicht setzbar: $Dir" }
}

# Repair-SharedWorktreeConfig [-Dir] -> entfernt ein falsches core.worktree aus der gemeinsamen Config und gibt den Wert zurueck
# ($null, wenn nichts falsch war). Falsch ist jeder Wert ausser dem Hauptordner selbst: Dann arbeitet jeder Ordner ohne eigenes
# core.worktree auf dem genannten Ordner. Liegt die Verwaltung nicht in <Hauptordner>/.git (bare, --separate-git-dir), bleibt sie
# unberuehrt: Dort kann der Eintrag gewollt sein. Waechter am Ende aller Haken: scripts/git_config_guard.ps1.
function Repair-SharedWorktreeConfig([string]$Dir = '.') {
    $common = [string](& git -C $Dir rev-parse --path-format=absolute --git-common-dir)
    if ($LASTEXITCODE -ne 0 -or -not $common) { throw "git-Verwaltung von $Dir nicht lesbar" }
    $common = [System.IO.Path]::GetFullPath($common).TrimEnd('\', '/')
    if ((Split-Path $common -Leaf) -ne '.git') { return $null }
    $cfg = Join-Path $common 'config'
    $value = [string](& git config --file $cfg --get core.worktree)
    if (-not $value) { return $null }
    $main = Split-Path $common -Parent
    $full = if ([System.IO.Path]::IsPathRooted($value)) { $value } else { Join-Path $common $value }
    if ([System.IO.Path]::GetFullPath($full).TrimEnd('\', '/') -eq $main) { return $null }
    & git config --file $cfg --unset-all core.worktree
    if ($LASTEXITCODE -ne 0) { throw "core.worktree in $cfg nicht entfernbar" }
    return $value
}

# Invoke-SandboxGit <args> [-Dir] -> git im Wegwerf-Repo (Standard: $sandbox des Aufrufers), wirft bei Exit-Code != 0.
function Invoke-SandboxGit([string[]]$GitArgs, [string]$Dir = $sandbox) {
    $out = @(& git -C $Dir -c user.name=Test -c user.email=test@example.com -c core.autocrlf=false @GitArgs 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') fehlgeschlagen (Exit $LASTEXITCODE): $((@($out | ForEach-Object { "$_" } | Where-Object { $_.Trim() } | Select-Object -First 4)) -join ' | ')" }
}

# Write-SandboxFile <relativer Pfad> <Text> -> schreibt UTF-8 ohne BOM nach $sandbox des Aufrufers (legt Ordner an).
function Write-SandboxFile([string]$Rel, [string]$Text) {
    $path = Join-Path $sandbox $Rel
    New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null
    [System.IO.File]::WriteAllText($path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}
