#Requires -Version 7.6
# app_window_commit_guard_test.ps1 -- scripts/app_window_commit_guard.ps1 im Wegwerf-Repo: App-Datei, App-Text und app_screens
# sperren ohne offenes Fenster, auch wenn "git add" und "git commit" in einem Befehl standen (die Luecke des PreToolUse-Backstops);
# offenes Fenster, fremde Dateien, Commit ausserhalb einer Claude-Session und unveraendert gemergte App-Dateien bleiben frei.
# Prueft ausserdem, dass Haken und Hook .claude/hooks/enforce_app_window.ps1 dieselben Muster tragen und prek den Haken bei
# jedem Commit startet. Kein Docker, kein Netz.
# Usage: .\scripts\dev\app_window_commit_guard_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')

$script:fails = 0; $script:passes = 0
function Assert([string]$Name, [bool]$Ok) {
    if ($Ok) { $script:passes++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:fails++; Write-Host "  [FAIL] $Name" -ForegroundColor Red }
}
$guard = Join-Path $PSScriptRoot '..\app_window_commit_guard.ps1'
$hook = Join-Path $PSScriptRoot '..\..\.claude\hooks\enforce_app_window.ps1'

Write-Host '(1) Gleiche Muster wie der App-Hook'
$g = [IO.File]::ReadAllText((Resolve-Path $guard).Path); $h = [IO.File]::ReadAllText((Resolve-Path $hook).Path)
foreach ($v in 'Sep', 'AppPath', 'LocaleText', 'ManifestText', 'ManifestScreenText') {
    $rx = '(?m)^\$' + $v + ' = (.+)$'
    $a = [regex]::Match($g, $rx).Groups[1].Value.Trim(); $b = [regex]::Match($h, $rx).Groups[1].Value.Trim()
    Assert "Muster $v gleich" ($a -and $a -eq $b)
}

# Mit einem files-Filter startet prek den Haken weder bei einer Loeschung noch beim alten Namen einer Umbenennung: gruen ohne Pruefung.
$cfg = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\.pre-commit-config.yaml'))
$entry = [regex]::Match($cfg, '(?ms)^ +- id: app-window-commit-guard\r?$.*?(?=^ +- id: )').Value
Assert 'Haken startet bei jedem Commit' ($entry -match '(?m)^ +always_run: true\b' -and $entry -notmatch '(?m)^ +(files|exclude|types|stages):')

Write-Host '(2) Wegwerf-Repo'
Clear-GitEnvironment
$sandbox = Join-Path ([System.IO.Path]::GetTempPath()) ("app_commit_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
function Invoke-Guard([switch]$NoForce) {
    $a = @('-NoProfile', '-File', $guard, '-RepoDir', $sandbox, '-MainRoot', $sandbox); if (-not $NoForce) { $a += '-Force' }
    # Ohne -Force zaehlt die Claude-Kennung; der Test laeuft selbst oft in einer Claude-Session, darum fuer den Fall entfernen.
    $saved = $env:CLAUDECODE
    if ($NoForce) { Remove-Item Env:CLAUDECODE -ErrorAction SilentlyContinue }
    try { & pwsh @a *>&1 | Out-String } finally { if ($null -ne $saved) { $env:CLAUDECODE = $saved } }
}
function Set-Window([int]$Minutes) {
    New-Item -ItemType Directory -Force (Join-Path $sandbox '.claude') | Out-Null
    [IO.File]::WriteAllText((Join-Path $sandbox '.claude\app_grant.txt'), [datetime]::UtcNow.AddMinutes($Minutes).ToString('o') + "`n")
}
function Reset-Index { Invoke-SandboxGit @('reset', '-q', '--hard', 'HEAD'); Invoke-SandboxGit @('clean', '-qfd', '-e', '.claude') }
try {
    New-Item -ItemType Directory -Force -Path $sandbox | Out-Null
    Initialize-GitSandbox $sandbox
    Invoke-SandboxGit @('config', 'user.email', 'test@example.test'); Invoke-SandboxGit @('config', 'user.name', 'Test')
    Write-SandboxFile '.gitignore' ".claude/`n"
    Write-SandboxFile 'packages/demo/locales/de.json' "{`n  `"demo.app.title`": `"Alt`",`n  `"demo.chat.hello`": `"Hallo`"`n}`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile 'packages/demo/manifest.json' "{`n  `"app_screens`": [`"a`"],`n  `"name`": `"demo`"`n}`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    $screens = "{`n  `"app_screens`": {`n    `"a`": { `"handler_fn`": `"demo.fn_app_screen_a`", `"ord`": ORD }`n  },`n  `"name`": `"NAME`"`n}`n"
    Write-SandboxFile 'packages/demo2/manifest.json' $screens.Replace('ORD', '10').Replace('NAME', 'demo2')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Write-SandboxFile 'provisioning/kern/src/app.ts' "eins`nzwei`ndrei`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '.'); Invoke-SandboxGit @('commit', '-q', '-m', 'base')

    Write-SandboxFile 'packages/core/workflows/X-core.main_app_serve.json' "{`"v`":1}`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A')
    $out = Invoke-Guard
    Assert 'App-Datei nach add+commit ohne Fenster: gesperrt' ($LASTEXITCODE -eq 1 -and $out -match 'main_app_serve')
    $out = Invoke-Guard -NoForce
    Assert 'Commit ausserhalb einer Claude-Session: frei' ($LASTEXITCODE -eq 0)
    Set-Window 30
    $out = Invoke-Guard
    Assert 'offenes Fenster: frei' ($LASTEXITCODE -eq 0)
    Set-Window -5
    $out = Invoke-Guard
    Assert 'abgelaufenes Fenster: gesperrt' ($LASTEXITCODE -eq 1)
    Reset-Index

    Write-SandboxFile 'packages/demo/build/app/index.html' "<p>x</p>`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A')
    Assert 'Mini-App-Seite: gesperrt' (((Invoke-Guard) -match 'build/app') -and $LASTEXITCODE -eq 1)
    Reset-Index
    Write-SandboxFile 'packages/demo/db/migrations/R__fn_app_screen_x.sql' "select 1;`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A')
    $null = Invoke-Guard
    Assert 'App-Funktion: gesperrt' ($LASTEXITCODE -eq 1)
    Reset-Index
    Write-SandboxFile 'provisioning/kern/src/app.ts' "x`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A')
    Assert 'Auslieferung im Dienst: gesperrt' (((Invoke-Guard) -match 'kern/src/app\.ts') -and $LASTEXITCODE -eq 1)
    Reset-Index
    Write-SandboxFile 'provisioning/kern/src/tapped.ts' "x`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A')
    $null = Invoke-Guard
    Assert 'andere Dienst-Datei: frei' ($LASTEXITCODE -eq 0)
    Reset-Index
    # diff.renames steht in git auf an: Ohne --no-renames nennt die Namensliste nur das neue Ziel.
    Invoke-SandboxGit @('mv', 'provisioning/kern/src/app.ts', 'provisioning/kern/src/web.ts')  # lint-ignore: erfundene Pfade im Wegwerf-Repo
    Assert 'Auslieferung umbenannt: gesperrt' (((Invoke-Guard) -match 'kern/src/app\.ts') -and $LASTEXITCODE -eq 1)
    Reset-Index
    Invoke-SandboxGit @('rm', '-q', 'provisioning/kern/src/app.ts')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Assert 'Auslieferung geloescht: gesperrt' (((Invoke-Guard) -match 'kern/src/app\.ts') -and $LASTEXITCODE -eq 1)
    Reset-Index
    Invoke-SandboxGit @('mv', 'packages/demo/locales/de.json', 'packages/demo/locales/xx.json')  # lint-ignore: erfundene Pfade im Wegwerf-Repo
    $null = Invoke-Guard
    Assert 'Katalog mit App-Texten umbenannt: gesperrt' ($LASTEXITCODE -eq 1)
    Reset-Index
    Write-SandboxFile 'packages/demo/locales/de.json' "{`n  `"demo.app.title`": `"Neu`",`n  `"demo.chat.hello`": `"Hallo`"`n}`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A')
    $null = Invoke-Guard
    Assert 'App-Text im Katalog: gesperrt' ($LASTEXITCODE -eq 1)
    Reset-Index
    Write-SandboxFile 'packages/demo/locales/de.json' "{`n  `"demo.app.title`": `"Alt`",`n  `"demo.chat.hello`": `"Hallo du`"`n}`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A')
    $null = Invoke-Guard
    Assert 'anderer Text im Katalog: frei' ($LASTEXITCODE -eq 0)
    Reset-Index
    Write-SandboxFile 'packages/demo/manifest.json' "{`n  `"app_screens`": [`"a`", `"b`"],`n  `"name`": `"demo`"`n}`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A')
    $null = Invoke-Guard
    Assert 'app_screens im Manifest: gesperrt' ($LASTEXITCODE -eq 1)
    Reset-Index
    # Der Diff (-U0) zeigt nur die Bildschirm-Zeile, die Kopfzeile app_screens steht nicht darin.
    Write-SandboxFile 'packages/demo2/manifest.json' $screens.Replace('ORD', '20').Replace('NAME', 'demo2')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A')
    $null = Invoke-Guard
    Assert 'Bildschirm-Zeile unter app_screens: gesperrt' ($LASTEXITCODE -eq 1)
    Reset-Index
    Write-SandboxFile 'packages/demo2/manifest.json' $screens.Replace('ORD', '10').Replace('NAME', 'demo3')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A')
    $null = Invoke-Guard
    Assert 'andere Zeile im Manifest: frei' ($LASTEXITCODE -eq 0)
    Reset-Index
    Write-SandboxFile 'scripts/x.ps1' "1`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A')
    $null = Invoke-Guard
    Assert 'fremde Datei: frei' ($LASTEXITCODE -eq 0)
    Reset-Index

    Write-Host '(3) Merge'
    Invoke-SandboxGit @('checkout', '-q', '-b', 'feat/app')
    Write-SandboxFile 'packages/demo/build/app/page.js' "x`n"  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'app')
    Invoke-SandboxGit @('checkout', '-q', '-'); Write-SandboxFile 'doc.txt' "d`n"; Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'doc')
    Invoke-SandboxGit @('merge', '-q', '--no-ff', '--no-commit', 'feat/app')
    $null = Invoke-Guard
    Assert 'unveraendert mitgebrachte App-Datei im Merge: frei' ($LASTEXITCODE -eq 0)
    Write-SandboxFile 'packages/demo/build/app/page.js' "eigene Aufloesung`n"; Invoke-SandboxGit @('add', '-A')  # lint-ignore: erfundener Pfad im Wegwerf-Repo
    $null = Invoke-Guard
    Assert 'im Merge veraenderte App-Datei: gesperrt' ($LASTEXITCODE -eq 1)

    Write-Host '(4) git nicht lesbar'
    $noRepo = Join-Path $sandbox 'kein-repo-inhalt'
    New-Item -ItemType Directory -Force -Path $noRepo | Out-Null
    # Ein Ordner mit kaputter .git-Datei: jeder git-Aufruf dort scheitert, auch wenn darueber ein Repo liegt.
    [IO.File]::WriteAllText((Join-Path $noRepo '.git'), "gitdir: /gibt/es/nicht`n")
    $out = & pwsh -NoProfile -File $guard -RepoDir $noRepo -MainRoot $sandbox -Force *>&1 | Out-String
    Assert 'git scheitert: gesperrt statt gruen' ($LASTEXITCODE -eq 1 -and $out -match 'git')
} finally {
    if (Test-Path $sandbox) { Remove-Item -Recurse -Force $sandbox -ErrorAction SilentlyContinue }
}

Write-Host ''
Write-Host "app_window_commit_guard_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
