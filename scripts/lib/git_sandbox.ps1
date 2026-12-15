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

# Get-SharedWorktreeConfig [-Dir] -> @{ Value; ConfigPath; Skipped } zur gemeinsamen Config des Repos von -Dir. Value ist ein
# falsches core.worktree, sonst leer. Falsch ist jeder Wert ausser dem Hauptordner selbst: Dann arbeitet jeder Ordner ohne eigenes
# core.worktree auf dem genannten Ordner. Liegt die Verwaltung nicht in <Hauptordner>/.git (bare, --separate-git-dir), nennt Skipped
# den Grund: Dort kann der Eintrag gewollt sein. Nur lesen; die umlenkenden GIT_*-Variablen gelten fuer diesen einen Aufruf nicht,
# sonst laese ein Aufrufer unter einem Haken die Verwaltung des Commits statt die von -Dir.
function Get-SharedWorktreeConfig([string]$Dir = '.') {
    $redirect = 'GIT_DIR', 'GIT_WORK_TREE', 'GIT_INDEX_FILE', 'GIT_COMMON_DIR', 'GIT_OBJECT_DIRECTORY', 'GIT_ALTERNATE_OBJECT_DIRECTORIES', 'GIT_NAMESPACE'
    $saved = @{}; foreach ($n in $redirect) { $saved[$n] = [Environment]::GetEnvironmentVariable($n); Set-Item "Env:$n" $null }
    # --work-tree uebergeht den Eintrag: Nennt er einen Ordner, den es nicht mehr gibt, bricht rev-parse sonst im Hauptordner ab.
    try { $common = [string](& git -C $Dir --work-tree . rev-parse --path-format=absolute --git-common-dir 2>$null); $code = $LASTEXITCODE }
    finally { foreach ($n in $redirect) { Set-Item "Env:$n" $saved[$n] } }
    if ($code -ne 0 -or -not $common) { throw "git-Verwaltung von $Dir nicht lesbar" }
    $common = [System.IO.Path]::GetFullPath($common).TrimEnd('\', '/')
    $cfg = Join-Path $common 'config'
    $r = [pscustomobject]@{ Value = ''; ConfigPath = $cfg; Skipped = '' }
    if ((Split-Path $common -Leaf) -ne '.git') { $r.Skipped = "Verwaltung $common liegt nicht in <Hauptordner>/.git"; return $r }
    $value = [string](& git config --file $cfg --get core.worktree)
    if (-not $value) { return $r }
    $full = if ([System.IO.Path]::IsPathRooted($value)) { $value } else { Join-Path $common $value }
    if ([System.IO.Path]::GetFullPath($full).TrimEnd('\', '/') -ne (Split-Path $common -Parent)) { $r.Value = $value }
    return $r
}

# Repair-SharedWorktreeConfig [-Dir] -> entfernt den Befund von Get-SharedWorktreeConfig und gibt den Wert zurueck ($null ohne
# Befund). Nur dieser eine Schluessel; Waechter am Ende aller Haken: scripts/git_config_guard.ps1.
function Repair-SharedWorktreeConfig([string]$Dir = '.') {
    $r = Get-SharedWorktreeConfig $Dir
    if (-not $r.Value) { return $null }
    & git config --file $r.ConfigPath --unset-all core.worktree
    if ($LASTEXITCODE -ne 0) { throw "core.worktree in $($r.ConfigPath) nicht entfernbar" }
    return $r.Value
}

# Invoke-SandboxGit <args> [-Dir] -> git im Wegwerf-Repo (Standard: $sandbox des Aufrufers), wirft bei Exit-Code != 0.
function Invoke-SandboxGit([string[]]$GitArgs, [string]$Dir = $sandbox) {
    $out = @(& git -C $Dir -c user.name=Test -c user.email=test@example.com -c core.autocrlf=false @GitArgs 2>&1)
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') fehlgeschlagen (Exit $LASTEXITCODE): $((@($out | ForEach-Object { "$_" } | Where-Object { $_.Trim() } | Select-Object -First 4)) -join ' | ')" }
}

# New-ScriptCheckoutPair <ordner> <skripte> -> @{ Main; Worktree }: Wegwerf-Repo <ordner>\main mit Arbeitsordner <ordner>\wt, in beiden
# eine Kopie von scripts/lib und den genannten Skripten (Pfade relativ zum Repo, unkommittet). Fuer Faelle, die ein Skript aus einem
# Arbeitsordner oder aus dem Haupt-Ordner starten: Das echte Skript liegt am Rechner meist in einem Arbeitsordner, bei GitHub im
# Haupt-Ordner eines frischen Klons; mit der Kopie haengt der Fall nicht davon ab. Vorher Clear-GitEnvironment.
function New-ScriptCheckoutPair([string]$Root, [string[]]$Scripts) {
    $repo = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
    $main = Join-Path $Root 'main'; $wt = Join-Path $Root 'wt'
    New-Item -ItemType Directory -Force $main | Out-Null
    Initialize-GitSandbox $main
    [System.IO.File]::WriteAllText((Join-Path $main 'README.md'), "erfunden`n", (New-Object System.Text.UTF8Encoding($false)))
    Invoke-SandboxGit @('add', '-A') $main; Invoke-SandboxGit @('commit', '-q', '-m', 'start') $main
    Invoke-SandboxGit @('worktree', 'add', '-q', '-b', 'feat/wt', $wt) $main
    foreach ($d in $main, $wt) {
        New-Item -ItemType Directory -Force (Join-Path $d 'scripts') | Out-Null
        Copy-Item -Recurse -Force -LiteralPath (Join-Path $repo 'scripts\lib') -Destination (Join-Path $d 'scripts\lib')
        foreach ($s in $Scripts) {
            $to = Join-Path $d $s
            New-Item -ItemType Directory -Force (Split-Path $to) | Out-Null
            Copy-Item -LiteralPath (Join-Path $repo $s) -Destination $to
        }
    }
    return [pscustomobject]@{ Main = (Resolve-Path -LiteralPath $main).Path; Worktree = (Resolve-Path -LiteralPath $wt).Path }
}

# Write-SandboxFile <relativer Pfad> <Text> -> schreibt UTF-8 ohne BOM nach $sandbox des Aufrufers (legt Ordner an).
function Write-SandboxFile([string]$Rel, [string]$Text) {
    $path = Join-Path $sandbox $Rel
    New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null
    [System.IO.File]::WriteAllText($path, $Text, (New-Object System.Text.UTF8Encoding($false)))
}
