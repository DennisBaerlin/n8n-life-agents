#Requires -Version 7.6
# git_sandbox_test.ps1 -- Test fuer scripts/lib/git_sandbox.ps1: Initialize-GitSandbox darf das "echte" Repo nie anfassen, auch nicht
# dessen gemeinsame .git/config. Unter prek zeigt GIT_DIR auf .git/worktrees/<name> und GIT_WORK_TREE auf den Worktree; ein
# `git init` fuer ein Wegwerf-Repo schriebe dann core.worktree in die gemeinsame Config und lenkte alle Worktrees auf einen Ordner.
# Alles laeuft in Wegwerf-Repos im Temp-Ordner (Repo mit Worktree), nie im echten Repo. Kein Docker, kein Netz, keine Kosten.
# Dazu der Waechter scripts/git_config_guard.ps1 als Kopie im Wegwerf-Repo: Er entfernt ein fremdes core.worktree und meldet rot.
# Zweiter Teil (statisch): jede Datei unter scripts/, die Initialize-GitSandbox aufruft, ruft vorher Clear-GitEnvironment, und der
# Haken git-config-guard laeuft in .pre-commit-config.yaml zuletzt, immer und in jeder Stufe mit Test-Haken.
# Usage:  .\scripts\dev\git_sandbox_test.ps1
# Exit-Code = Anzahl Fehler.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$repo = (git -C $PSScriptRoot rev-parse --show-toplevel).Trim()
$SandboxLib = Join-Path $repo 'scripts\lib\git_sandbox.ps1'
. $SandboxLib
Clear-GitEnvironment   # dieser Test laeuft selbst im Commit-Hook: erst jetzt zeigt git nicht mehr aufs echte Repo
$failed = 0
function Assert-That($name, [bool]$ok, $detail = '') {
    if ($ok) { Write-Host "  [PASS] $name" }
    else { Write-Host "  [FAIL] $name $detail" -ForegroundColor Red; $script:failed++ }
}
function Invoke-TestGit([string]$Dir, [string[]]$GitArgs) {
    & git -C $Dir -c user.name=Test -c user.email=test@example.com @GitArgs *> $null
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs -join ' ') fehlgeschlagen" }
}
function Get-Hash([string]$Path) {
    $md5 = [System.Security.Cryptography.MD5]::Create()
    -join ($md5.ComputeHash([System.IO.File]::ReadAllBytes($Path)) | ForEach-Object { $_.ToString('x2') })
}

$box = Join-Path ([System.IO.Path]::GetTempPath()) ('gst_' + [guid]::NewGuid().ToString('N').Substring(0, 12))
$real = Join-Path $box 'real'; $wt = Join-Path $box 'wt'; $target = Join-Path $box 'target'
try {
    New-Item -ItemType Directory -Force $real, $target | Out-Null
    Initialize-GitSandbox $real
    Invoke-TestGit $real @('commit', '-q', '--allow-empty', '-m', 'init')
    Invoke-TestGit $real @('worktree', 'add', '-q', '-b', 'wt', $wt)
    $common = Join-Path $real '.git'
    $admin = Join-Path $common 'worktrees\wt'
    $envs = [ordered]@{
        'prek (GIT_DIR=Worktree-Verwaltung, GIT_WORK_TREE, GIT_INDEX_FILE)' = @{ GIT_DIR = $admin; GIT_WORK_TREE = $wt; GIT_INDEX_FILE = (Join-Path $admin 'index') }
        'nur GIT_DIR'        = @{ GIT_DIR = $admin }
        'nur GIT_WORK_TREE'  = @{ GIT_WORK_TREE = $wt }
        'nur GIT_INDEX_FILE' = @{ GIT_INDEX_FILE = (Join-Path $admin 'index') }
        'nur GIT_COMMON_DIR' = @{ GIT_COMMON_DIR = $common }
        'nur GIT_OBJECT_DIRECTORY' = @{ GIT_OBJECT_DIRECTORY = (Join-Path $common 'objects') }
        'nur GIT_NAMESPACE'  = @{ GIT_NAMESPACE = 'fremd' }
    }
    $envNames = @($envs.Values | ForEach-Object { $_.Keys } | Sort-Object -Unique)
    Write-Host 'Initialize-GitSandbox mit gesetzter Hook-Umgebung bricht ab, bevor etwas geschrieben wird:'
    foreach ($case in $envs.Keys) {
        $cfgBefore = Get-Hash (Join-Path $common 'config'); $headBefore = Get-Hash (Join-Path $admin 'HEAD')
        $log = Join-Path $box 'probe.log'
        $saved = @{}; foreach ($k in $envNames) { $saved[$k] = [Environment]::GetEnvironmentVariable($k) }
        foreach ($k in $envs[$case].Keys) { Set-Item "Env:$k" $envs[$case][$k] }
        try {
            Set-Location $wt
            & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -Command "`$ErrorActionPreference = 'Stop'; . '$SandboxLib'; Initialize-GitSandbox '$target'" *> $log
            $code = $LASTEXITCODE
        } finally {
            Set-Location $repo
            foreach ($k in $saved.Keys) { Set-Item "Env:$k" $saved[$k] }
        }
        $msg = if (Test-Path $log) { [System.IO.File]::ReadAllText($log) } else { '' }
        $cw = & git config --file (Join-Path $common 'config') --get core.worktree
        Assert-That "${case}: Abbruch (Exit != 0)" ($code -ne 0) "(Exit $code)"
        Assert-That "${case}: Meldung nennt Clear-GitEnvironment" ($msg -match 'Clear-GitEnvironment')
        Assert-That "${case}: gemeinsame Config unveraendert, kein core.worktree" ((Get-Hash (Join-Path $common 'config')) -eq $cfgBefore -and -not $cw)
        Assert-That "${case}: HEAD des Worktrees unveraendert" ((Get-Hash (Join-Path $admin 'HEAD')) -eq $headBefore)
        Assert-That "${case}: kein Repo im Zielordner angelegt" (-not (Test-Path (Join-Path $target '.git')))
    }

    Write-Host 'Ohne GIT_*-Variablen (nach Clear-GitEnvironment) entsteht das Wegwerf-Repo, das echte bleibt unberuehrt:'
    $cfgBefore = Get-Hash (Join-Path $common 'config')
    & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -Command "`$ErrorActionPreference = 'Stop'; . '$SandboxLib'; Clear-GitEnvironment; Initialize-GitSandbox '$target'" *> $null; $code = $LASTEXITCODE
    Assert-That 'Initialize-GitSandbox nach Clear-GitEnvironment: Exit 0, Repo im Zielordner' ($code -eq 0 -and (Test-Path (Join-Path $target '.git\config')))
    Assert-That 'echte gemeinsame Config unveraendert' ((Get-Hash (Join-Path $common 'config')) -eq $cfgBefore)

    # Direkte git-Aufrufe und Haken im Wegwerf-Repo sehen die Einstellung des Rechners: mit autocrlf=true schreibt ein Merge CRLF, und ein
    # spaeterer Aufruf mit false haelt die Datei fuer geaendert (checkout bricht ab, je nach Zeitstempel).
    Write-Host 'Zeilenenden haengen nicht an der globalen git-Einstellung, git-Fehler stehen in der Ausnahme:'
    $globalCfg = Join-Path $box 'global.cfg'
    [System.IO.File]::WriteAllText($globalCfg, "[core]`n`tautocrlf = true`n", [System.Text.UTF8Encoding]::new($false))
    $oldGlobal = $env:GIT_CONFIG_GLOBAL; $env:GIT_CONFIG_GLOBAL = $globalCfg
    try {
        $eol = Join-Path $box 'eol'; New-Item -ItemType Directory -Force $eol | Out-Null
        Initialize-GitSandbox $eol
        [System.IO.File]::WriteAllText((Join-Path $eol 'a.md'), "eins`nzwei`n")
        Invoke-SandboxGit @('add', '.') $eol; Invoke-SandboxGit @('commit', '-q', '-m', 'a') $eol
        Invoke-SandboxGit @('switch', '-q', '-c', 'b') $eol
        [System.IO.File]::WriteAllText((Join-Path $eol 'a.md'), "eins`n"); Invoke-SandboxGit @('commit', '-q', '-am', 'b') $eol
        Invoke-SandboxGit @('switch', '-q', '-c', 'm', 'main') $eol; Invoke-SandboxGit @('commit', '-q', '--allow-empty', '-m', 'm') $eol
        & git -C $eol -c user.name=t -c user.email=t@example.com merge -q --no-ff -m m b *> $null   # direkt, ohne -c core.autocrlf
        Assert-That 'direkter Merge schreibt LF trotz autocrlf=true' ($LASTEXITCODE -eq 0 -and [System.IO.File]::ReadAllText((Join-Path $eol 'a.md')) -notmatch "`r")
        Invoke-SandboxGit @('checkout', '-q', '--detach', 'main') $eol
        Assert-That 'danach wechselt git ohne Abbruch den Stand' $true
        $why = ''; try { Invoke-SandboxGit @('checkout', '-q', 'gibt-es-nicht') $eol } catch { $why = "$_" }
        Assert-That 'die Ausnahme nennt die Meldung von git' ($why -match 'fehlgeschlagen' -and $why -match 'pathspec|gibt-es-nicht. did not match|did not match')
    } finally { if ($oldGlobal) { $env:GIT_CONFIG_GLOBAL = $oldGlobal } else { Remove-Item Env:GIT_CONFIG_GLOBAL -ErrorAction SilentlyContinue } }

    # Der Waechter laeuft als Kopie im Wegwerf-Repo ($PSScriptRoot zeigt dorthin) und unter den Variablen eines prek-Laufs im Worktree.
    Write-Host 'Waechter am Ende aller Haken: kein fremdes core.worktree in der gemeinsamen Config:'
    New-Item -ItemType Directory -Force (Join-Path $real 'scripts\lib') | Out-Null
    Copy-Item (Join-Path $repo 'scripts\git_config_guard.ps1') (Join-Path $real 'scripts\')
    Copy-Item $SandboxLib (Join-Path $real 'scripts\lib\')
    $cfgFile = Join-Path $common 'config'
    $hookEnv = @{ GIT_DIR = $admin; GIT_WORK_TREE = $wt; GIT_INDEX_FILE = (Join-Path $admin 'index') }
    function Invoke-Guard([string]$Before = '') {
        $log = Join-Path $box 'guard.log'
        foreach ($k in $hookEnv.Keys) { Set-Item "Env:$k" $hookEnv[$k] }
        try {
            Set-Location $wt
            $run = "& '$(Join-Path $real 'scripts\git_config_guard.ps1')'"
            & (Get-Process -Id $PID).Path -NoProfile -ExecutionPolicy Bypass -Command $(if ($Before) { "$Before; $run" } else { $run }) *> $log
            $code = $LASTEXITCODE
        } finally { Set-Location $repo; Clear-GitEnvironment }
        [pscustomobject]@{ Code = $code; Out = [System.IO.File]::ReadAllText($log); Entry = [string](& git config --file $cfgFile --get core.worktree) }
    }
    $r = Invoke-Guard
    Assert-That 'ohne Eintrag: Exit 0' ($r.Code -eq 0 -and -not $r.Entry) "(Exit $($r.Code))"
    # Der Vorfall selbst: ein Test ruft git init fuer sein Wegwerf-Repo, ohne die Umgebung des Haken-Laufs zu leeren.
    $raw = Join-Path $box 'raw'
    $r = Invoke-Guard "& git init -q '$raw' *> `$null"
    Assert-That 'git init unter Haken-Variablen: Exit 1, Eintrag entfernt' ($r.Code -eq 1 -and -not $r.Entry) "(Exit $($r.Code), Eintrag '$($r.Entry)')"
    Assert-That 'die Meldung nennt den entfernten Ordner und hook_path_lint' ($r.Out.Replace('\', '/').Contains($wt.Replace('\', '/')) -and $r.Out -match 'hook_path_lint')
    Invoke-TestGit $real @('config', 'core.worktree', $real)
    $r = Invoke-Guard
    Assert-That 'Eintrag auf den Hauptordner selbst bleibt: Exit 0' ($r.Code -eq 0 -and $r.Entry -eq $real) "(Exit $($r.Code), Eintrag '$($r.Entry)')"
    Invoke-TestGit $real @('config', '--unset', 'core.worktree')

    # Lese-Fassung fuer Aufrufer, die nur melden oder ablehnen: derselbe Befund, nichts entfernt.
    Write-Host 'Lese-Fassung: derselbe Befund, ohne zu entfernen, auch unter einem fremden GIT_DIR:'
    # Gesetzt wird direkt in die Datei: Mit einem kaputten Eintrag bricht schon `git -C <Hauptordner> config` ab.
    function Set-SharedWorktree([string]$Value) { if ($Value) { & git config --file $cfgFile core.worktree $Value } else { & git config --file $cfgFile --unset core.worktree } }
    Set-SharedWorktree $wt
    $r = Get-SharedWorktreeConfig $wt
    Assert-That 'fremder Eintrag: Befund, Eintrag bleibt stehen' ($r.Value -eq $wt -and [string](& git config --file $cfgFile --get core.worktree) -eq $wt) "(Befund '$($r.Value)')"
    $foreign = Join-Path $box 'foreign'; New-Item -ItemType Directory -Force $foreign | Out-Null; Initialize-GitSandbox $foreign
    $env:GIT_DIR = Join-Path $foreign '.git'
    try { $r = Get-SharedWorktreeConfig $real } finally { $gitDirAfter = $env:GIT_DIR; Clear-GitEnvironment }
    Assert-That 'unter fremdem GIT_DIR: liest die Config von -Dir, GIT_DIR danach wie vorher' ($r.Value -eq $wt -and $r.ConfigPath -like "$common*" -and $gitDirAfter -eq (Join-Path $foreign '.git')) "(Config $($r.ConfigPath))"
    # git liest einen relativen Wert ab der Verwaltung (<Hauptordner>/.git), nicht ab dem Hauptordner.
    Set-SharedWorktree '../../wt'
    Assert-That 'relativer Wert auf einen anderen Ordner: Befund' ((Get-SharedWorktreeConfig $real).Value -eq '../../wt')
    Set-SharedWorktree '..'
    Assert-That 'relativer Wert auf den Hauptordner: kein Befund' (-not (Get-SharedWorktreeConfig $real).Value)
    Set-SharedWorktree $real
    Assert-That 'Hauptordner selbst: kein Befund' (-not (Get-SharedWorktreeConfig $wt).Value)
    # Ein Wegwerf-Ordner ist nach dem Test geloescht; der Eintrag bleibt und laesst git im Hauptordner abbrechen.
    $gone = Join-Path $box 'geloescht'
    Set-SharedWorktree $gone
    Assert-That 'Eintrag auf einen geloeschten Ordner: Befund, auch aus dem Hauptordner' ((Get-SharedWorktreeConfig $real).Value -eq $gone)
    Assert-That 'Repair entfernt ihn aus dem Hauptordner heraus' ((Repair-SharedWorktreeConfig $real) -eq $gone -and -not [string](& git config --file $cfgFile --get core.worktree))
    Assert-That 'ohne Eintrag: kein Befund, nichts uebersprungen' (-not ($r = Get-SharedWorktreeConfig $wt).Value -and -not $r.Skipped)
    $noRepo = Join-Path $box 'kein-repo'; New-Item -ItemType Directory -Force $noRepo | Out-Null
    $why = ''; try { Get-SharedWorktreeConfig $noRepo | Out-Null } catch { $why = "$_" }
    Assert-That 'Ordner ohne Repo: Ausnahme statt leerem Befund' ($why -match 'nicht lesbar')
    # Mit --separate-git-dir liegt die Verwaltung ausserhalb des Ordners: Dort kann core.worktree gewollt sein.
    $sep = Join-Path $box 'sep'; $sepGit = Join-Path $box 'sep-admin'
    & git init -q -b main --separate-git-dir $sepGit $sep *> $null
    Invoke-TestGit $sep @('config', 'core.worktree', $sep)
    Assert-That 'Verwaltung ausserhalb des Ordners: Eintrag bleibt' ($null -eq (Repair-SharedWorktreeConfig $sep) -and [string](& git config --file (Join-Path $sepGit 'config') --get core.worktree))
    Assert-That 'Verwaltung ausserhalb des Ordners: die Lese-Fassung nennt den Grund' ([bool](Get-SharedWorktreeConfig $sep).Skipped)
} finally {
    Set-Location $repo
    Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'Aufrufer: Clear-GitEnvironment steht vor dem ersten Initialize-GitSandbox:'
$callers = @(Get-ChildItem (Join-Path $repo 'scripts') -Recurse -Filter *.ps1 |
    Where-Object { $_.FullName -ne $SandboxLib -and $_.Name -ne 'git_sandbox_test.ps1' } |
    ForEach-Object {
        # Ganzzeilen-Kommentare zaehlen nicht: ein Kopf, der die Namen nur erwaehnt, ruft nichts auf.
        $code = ([System.IO.File]::ReadAllLines($_.FullName) | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
        [pscustomobject]@{ File = $_; Text = $code }
    } |
    Where-Object { $_.Text -match 'Initialize-GitSandbox' })
Assert-That 'Aufrufer gefunden (der Test sieht die Dateien)' ($callers.Count -ge 1) "(gefunden: $($callers.Count))"
foreach ($c in $callers) {
    $clear = $c.Text.IndexOf('Clear-GitEnvironment', [StringComparison]::Ordinal)
    $init = $c.Text.IndexOf('Initialize-GitSandbox', [StringComparison]::Ordinal)
    Assert-That "$($c.File.Name): Clear-GitEnvironment vor Initialize-GitSandbox" ($clear -ge 0 -and $clear -lt $init)
}

# prek startet eine hoehere priority erst nach allen niedrigeren, auch wenn dort ein Haken scheitert: Nur so sieht der Waechter
# jeden Schreiber des Laufs.
Write-Host 'Haken-Kette: der Waechter laeuft zuletzt, immer und in jeder Stufe mit Test-Haken:'
$cfgLines = [System.IO.File]::ReadAllLines((Join-Path $repo '.pre-commit-config.yaml'))
$defaultStages = @(($cfgLines | Where-Object { $_ -match '^default_stages:\s*\[(.*)\]' } | ForEach-Object { $Matches[1] -split ',\s*' }) | Where-Object { $_ })
$hooks = [System.Collections.Generic.List[object]]::new()
foreach ($l in $cfgLines) {
    if ($l -match '^\s+- id:\s*(\S+)') { $hooks.Add([pscustomobject]@{ Id = $Matches[1]; Priority = $null; Stages = $defaultStages; Always = $false; Entry = '' }); continue }
    if (-not $hooks.Count) { continue }
    $h = $hooks[$hooks.Count - 1]
    if ($l -match '^\s+priority:\s*(\d+)') { $h.Priority = [int]$Matches[1] }
    elseif ($l -match '^\s+stages:\s*\[(.*)\]') { $h.Stages = @($Matches[1] -split ',\s*' | Where-Object { $_ }) }
    elseif ($l -match '^\s+always_run:\s*true') { $h.Always = $true }
    elseif ($l -match '^\s+entry:\s*(.+)$') { $h.Entry = $Matches[1] }
}
$guard = @($hooks | Where-Object Id -eq 'git-config-guard')
$others = @($hooks | Where-Object Id -ne 'git-config-guard')
Assert-That 'Haken git-config-guard steht genau einmal in .pre-commit-config.yaml' ($guard.Count -eq 1) "(gefunden: $($guard.Count))"
if ($guard.Count -eq 1) {
    $g = $guard[0]
    Assert-That 'er startet scripts/git_config_guard.ps1 und laeuft immer' ($g.Entry -match 'scripts/git_config_guard\.ps1' -and $g.Always)
    $top = ($others | Where-Object { $null -ne $_.Priority } | Measure-Object Priority -Maximum).Maximum
    Assert-That 'seine priority liegt ueber jeder anderen' ($null -ne $g.Priority -and $g.Priority -gt $top) "(Waechter $($g.Priority), hoechste andere $top)"
    $missing = @(($others | Where-Object { $_.Entry -match '_test\.ps1' }).Stages | Sort-Object -Unique | Where-Object { $_ -cnotin $g.Stages })
    Assert-That 'er laeuft in jeder Stufe, in der ein Test-Haken laeuft' (-not $missing.Count) "(fehlt: $($missing -join ', '))"
}

Write-Host "git_sandbox_test: $failed Fehler."
exit $failed
