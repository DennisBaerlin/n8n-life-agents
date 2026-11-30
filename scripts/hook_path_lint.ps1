#Requires -Version 5.1
# hook_path_lint.ps1 -- Hook-Kommandos in .claude/settings.json und Host der Commit-Pruefungen (hartes Gate).
# Ein relativer Hook-Pfad loest sich gegen das Arbeitsverzeichnis der Session auf: aus einem Unterordner startet der Hook
# mit Exit 127 und laeuft nicht (der Fehlstart bricht nichts ab, die Sperre fehlt still). Der Lint haelt je Kommando:
#   (A) jede Skriptdatei (.ps1 .sh .cmd .bat .js .mjs .py) und jeder Pfad mit ./ ../ oder .claude/ im Kommando ist
#       verankert: `$CLAUDE_PROJECT_DIR/...` (auch `${...}` und `%...%`) oder ein absoluter Pfad;
#   (B) die genannte Datei existiert (`$CLAUDE_PROJECT_DIR` = der Repo-Wurzel dieses Laufs).
# Dazu je Datei unter .claude/hooks:
#   (C) sie ist eingetragen (settings.json; eine Bibliothek in lib/ ist in einem Hook eingebunden; ein Waechter hinter einem
#       Verteiler zaehlt, wenn eine Bibliothek ihn als '<name>.ps1' nennt);
#   (D) ein Test scripts/dev/*_test.ps1 nennt ihren Pfad ausserhalb von Kommentaren;
#   (E) ein Haken der .pre-commit-config.yaml startet einen dieser Tests, wenn sich die Datei aendert.
# Und fuer die .pre-commit-config.yaml:
#   (F) jeder `entry:` startet pwsh; Ausnahmen (Grund unten): Workflow-Bau, hook_autoload_lint und, solange settings.json die Hooks in
#       powershell startet, die Tests, die eine Datei unter .claude/hooks nennen;
#   (G) ein Skript, das ein Eintrag in powershell startet, bindet scripts/lib/ps51_env.ps1 ein.
# Und fuer Tests (scripts/dev/*_test.ps1) und Dateien unter .claude/hooks, die unter einem Commit-Haken laufen:
#   (H) ein Aufruf `git [-C x|-c x|--opt] init|config` steht erst nach Clear-GitEnvironment oder Initialize-GitSandbox
#       (scripts/lib/git_sandbox.ps1). Grund: prek setzt GIT_DIR/GIT_WORK_TREE, ein `git -C <temp> init` schreibt dann
#       core.worktree in die gemeinsame .git/config, und git arbeitet in allen Worktrees auf dem fremden Ordner.
#       Ausnahme einer Zeile: `# git-env: ok <Grund>` am Zeilenende.
# Geprueft wird jedes `command` der settings.json (hooks, statusLine). settings.local.json nur, wenn getrackt
# (sie liegt sonst in .gitignore) oder mit -IncludeLocal.
# Aufruf: .\scripts\hook_path_lint.ps1 [-Root <Baum>] [-IncludeLocal]   (-Root/-IncludeLocal nur fuer scripts/dev/hook_path_lint_test.ps1)
# Exit-Code = Anzahl Fehler. Kein LLM, kein Netz, kein Docker.
param([string]$Root, [switch]$IncludeLocal)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$Root = (Resolve-Path $Root).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

$anchorRx = [regex]'^(\$CLAUDE_PROJECT_DIR|\$\{CLAUDE_PROJECT_DIR\}|%CLAUDE_PROJECT_DIR%)[\\/]'
$absRx    = [regex]'^([A-Za-z]:[\\/]|/|\\\\)'
$scriptRx = [regex]'\.(ps1|sh|cmd|bat|js|mjs|py)$'
$relRx    = [regex]'^(\.{1,2}[\\/]|\.claude[\\/])'

# Alle `command`-Werte eines JSON-Baums.
function Get-Commands($node) {
    if ($null -eq $node) { return }
    if ($node -is [System.Collections.IEnumerable] -and $node -isnot [string]) { foreach ($n in $node) { Get-Commands $n }; return }
    if ($node -isnot [pscustomobject]) { return }
    foreach ($p in $node.PSObject.Properties) {
        if ($p.Name -eq 'command' -and $p.Value -is [string]) { $p.Value } else { Get-Commands $p.Value }
    }
}

# Tokens eines Kommandos; Anfuehrungszeichen trennen nicht.
function Get-Tokens([string]$cmd) {
    foreach ($m in [regex]::Matches($cmd, '"([^"]*)"|''([^'']*)''|(\S+)')) {
        if ($m.Groups[1].Success) { $m.Groups[1].Value } elseif ($m.Groups[2].Success) { $m.Groups[2].Value } else { $m.Groups[3].Value }
    }
}

$files = @('.claude/settings.json')
$local = Join-Path $Root '.claude/settings.local.json'
if (Test-Path $local) {
    $tracked = $false
    if (-not $IncludeLocal) {
        $prevEap = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
        $tracked = [bool](git -C $Root ls-files -- '.claude/settings.local.json' 2>$null)
        $ErrorActionPreference = $prevEap
    }
    if ($IncludeLocal -or $tracked) { $files += '.claude/settings.local.json' }
}

$checked = 0
foreach ($rel in $files) {
    $path = Join-Path $Root $rel
    if (-not (Test-Path $path)) { Fail "${rel} fehlt"; continue }
    try { $json = [System.IO.File]::ReadAllText($path, $u8) | ConvertFrom-Json } catch { Fail "${rel} ist kein gueltiges JSON: $($_.Exception.Message)"; continue }
    foreach ($cmd in @(Get-Commands $json)) {
        $checked++
        foreach ($tok in @(Get-Tokens $cmd)) {
            $anchored = $anchorRx.IsMatch($tok) -or $absRx.IsMatch($tok)
            if (-not ($scriptRx.IsMatch($tok) -or $relRx.IsMatch($tok))) { continue }
            if (-not $anchored) {
                Fail "${rel}: Hook-Pfad '$tok' ist nicht verankert (relativ zum Arbeitsverzeichnis: aus einem Unterordner startet der Hook mit Exit 127 und laeuft nicht) -> `"`$CLAUDE_PROJECT_DIR/$($tok -replace '^\.[\\/]', '')`""
                continue
            }
            $abs = $anchorRx.Replace($tok, { param($m) $Root + '/' })
            if (-not (Test-Path -LiteralPath $abs)) { Fail "${rel}: Hook-Datei '$tok' existiert nicht (Pfad aufgeloest: $abs)" }
        }
    }
}

# Zeilen ohne Kommentar: eine Nennung im Kommentar bindet nichts ein und fuehrt nichts aus. Schneidet ein '#' in einem
# String zu viel weg, wird der Lint rot statt still gruen.
function Get-Code([string]$path) {
    (([System.IO.File]::ReadAllText($path, $u8) -replace '(?s)<#.*?#>', '') -split "`r?`n" | ForEach-Object { $_ -replace '(^|\s)#.*$', '' }) -join "`n"
}

$hookRoot = Join-Path $Root '.claude/hooks'
$hookFiles = @()
if (Test-Path $hookRoot) { $hookFiles = @(Get-ChildItem $hookRoot -File -Recurse) }
if ($hookFiles.Count -gt 0) {
    $settingsCmds = ''
    $settings = Join-Path $Root '.claude/settings.json'
    if (Test-Path $settings) {
        try { $settingsCmds = (@(Get-Commands ([System.IO.File]::ReadAllText($settings, $u8) | ConvertFrom-Json)) -join "`n").Replace('\', '/') } catch { }
    }
    $dev = Join-Path $Root 'scripts/dev'
    $tests = @{}
    if (Test-Path $dev) { foreach ($t in Get-ChildItem $dev -File -Filter '*_test.ps1') { $tests[$t.Name] = Get-Code $t.FullName } }
    # Ein Haken = die Zeilen von "- id:" bis zum naechsten "- id:".
    $cfgPath = Join-Path $Root '.pre-commit-config.yaml'
    $blocks = @()
    if (Test-Path $cfgPath) {
        $blocks = @([regex]::Split([System.IO.File]::ReadAllText($cfgPath, $u8), '(?m)^(?=\s*- id:)') | ForEach-Object {
            ($_ -split "`r?`n" | ForEach-Object { $_ -replace '(^|\s)#.*$', '' }) -join "`n"
        })
    }
    $topFiles = @($hookFiles | Where-Object { $_.Directory.Name -eq 'hooks' })
    foreach ($h in $hookFiles) {
        $sub = $h.FullName.Substring((Resolve-Path $hookRoot).Path.Length + 1).Replace('\', '/')
        $rel = ".claude/hooks/$sub"
        # (C) eingetragen: ein Hook im Kommando der settings.json, eine Bibliothek (Unterordner) im Code eines Hooks.
        if ($sub.Contains('/')) {
            $used = @($topFiles | Where-Object { (Get-Code $_.FullName).Replace('\', '/') -match ('(?<!scripts/)' + [regex]::Escape($sub) + '(?![\w.-])') }).Count -gt 0
            if (-not $used) { Fail "${rel}: kein Hook bindet die Bibliothek ein -> einbinden oder loeschen" }
        } elseif ($settingsCmds -notmatch ([regex]::Escape($rel) + '(?![\w.-])')) {
            # Ein Waechter hinter einem Verteiler (lib/guard_dispatch.ps1 ruft ihn per Dateinamen) zaehlt als eingetragen, wenn eine
            # eingebundene Bibliothek ihn als '<name>.ps1' nennt; ob die Bibliothek selbst eingebunden ist, prueft der lib-Zweig.
            $quoted = "'" + [regex]::Escape($h.Name) + "'"
            $viaLib = @($hookFiles | Where-Object { $_.Directory.Name -ne 'hooks' -and (Get-Code $_.FullName) -match $quoted }).Count -gt 0
            if (-not $viaLib) { Fail "${rel}: steht in keinem Kommando der .claude/settings.json (der Hook laeuft nie) -> eintragen oder loeschen" }
        }
        # (D) getestet: ein Test nennt den Hook-Pfad, (E) und ein Commit-Haken fuehrt ihn bei Aenderung des Hooks aus.
        # Der Pfad zaehlt, nicht der Name allein: scripts/ hat gleichnamige Skripte.
        $pathRx = 'hooks[\\/]+' + (($sub -split '/' | ForEach-Object { [regex]::Escape($_) }) -join '[\\/]+') + '(?![\w.-])'
        $naming = @($tests.Keys | Where-Object { $tests[$_] -match $pathRx } | Sort-Object)
        if ($naming.Count -eq 0) { Fail "${rel}: kein Test in scripts/dev nennt diese Datei -> Test schreiben (Muster scripts/dev/lead_guard_hook_test.ps1)"; continue }
        $triggered = $false
        foreach ($b in $blocks) {
            # Nur der Aufruf zaehlt (nicht der Name des Hakens), und nur eine Stufe, die von selbst laeuft.
            $entry = [regex]::Match($b, '(?m)^\s*entry:[^\n]*').Value
            if (-not @($naming | Where-Object { $entry -match ('(?<![\w.-])' + [regex]::Escape($_) + '(?!\w)') }).Count) { continue }
            $stages = [regex]::Match($b, '(?m)^\s*stages:\s*\[([^\]]*)\]')
            if ($stages.Success -and $stages.Groups[1].Value -notmatch 'pre-commit|pre-push') { continue }
            if ($b -match '(?m)^\s*always_run:\s*true') { $triggered = $true; break }
            $f = [regex]::Match($b, '(?m)^\s*files:[ \t]*([^\n]+?)\s*$')
            if ($f.Success -and [regex]::IsMatch($rel, $f.Groups[1].Value.Trim("'", '"'))) { $triggered = $true; break }
        }
        if (-not $triggered) { Fail "${rel}: kein Commit-Haken fuehrt bei einer Aenderung dieser Datei einen ihrer Tests aus ($($naming -join ', ')) -> files: in .pre-commit-config.yaml ergaenzen" }
    }
}

# (H) git init/config nur nach geleerter git-Umgebung.
$gitWriteRx = [regex]'(?i)(?<![\w.-])git(\.exe)?((\s+-[Cc]\s+("[^"]*"|''[^'']*''|\S+))|(\s+--?[\w-]+(=\S*)?))*\s+(init|config)\b'
$gitEnvFiles = @()
$devTests = Join-Path $Root 'scripts/dev'
if (Test-Path $devTests) { $gitEnvFiles += @(Get-ChildItem $devTests -File -Filter '*_test.ps1') }
if (Test-Path $hookRoot) { $gitEnvFiles += @(Get-ChildItem $hookRoot -File -Recurse) }
foreach ($f in $gitEnvFiles) {
    $relF = $f.FullName.Substring($Root.Length + 1).Replace('\', '/')
    $cleared = $false; $n = 0
    foreach ($line in [System.IO.File]::ReadAllLines($f.FullName, $u8)) {
        $n++
        $code = $line -replace '(^|\s)#.*$', ''
        if ($code -match '\b(Clear-GitEnvironment|Initialize-GitSandbox)\b') { $cleared = $true }
        if ($cleared -or $line -match '#\s*git-env:\s*ok\b' -or -not $gitWriteRx.IsMatch($code)) { continue }
        Fail "${relF}:${n}: git init/config ohne vorher geleerte git-Umgebung (unter einem Commit-Haken schreibt das core.worktree in die gemeinsame .git/config) -> zuerst Clear-GitEnvironment, dann Initialize-GitSandbox (scripts/lib/git_sandbox.ps1)"
    }
}

# (F) Commit-Pruefungen starten mit pwsh. In 5.1 bleiben: der Workflow-Bau (die getrackten JSONs sind in der Schreibweise von
# ConvertTo-Json 5.1 erzeugt; unter pwsh weicht jede Datei ab, Inhalt gleich) und hook_autoload_lint (sein Autoload-Gesetz prueft
# nur in 5.1). Ein Test, der eine Hook-Datei nennt, laeuft in der PowerShell, mit der settings.json die Hooks startet.
$stay51 = @('scripts/build/build.ps1', 'scripts/dev/workflow_drift_test.ps1', 'scripts/hook_autoload_lint.ps1', 'scripts/dev/hook_autoload_lint_test.ps1')
$settingsFile = Join-Path $Root '.claude/settings.json'
$hooksIn51 = (Test-Path $settingsFile) -and ([System.IO.File]::ReadAllText($settingsFile, $u8) -match '"command"\s*:\s*"powershell(\.exe)?\s')
$devDir = Join-Path $Root 'scripts/dev'
$hookTests = @()
if (Test-Path $devDir) {
    $hookTests = @(Get-ChildItem $devDir -File -Filter '*_test.ps1' | Where-Object { (Get-Code $_.FullName) -match '\.claude[\\/]+hooks[\\/]|''\.claude'' ''hooks''|hooks[\\/]+[\w-]+\.ps1' } | ForEach-Object { "scripts/dev/$($_.Name)" })
}
$precommit = Join-Path $Root '.pre-commit-config.yaml'
if (Test-Path $precommit) {
    $n = 0
    $seen51 = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($line in [System.IO.File]::ReadAllLines($precommit, $u8)) {
        $n++
        $m = [regex]::Match($line, '^\s*entry:\s*(powershell(?:\.exe)?|pwsh)(\s|$)')
        if (-not $m.Success) { continue }
        $script = [regex]::Match($line, '-File\s+(\S+)').Groups[1].Value
        # (G) in 5.1 gestartet: lib/ps51_env.ps1 einbinden (Kopf dort), sonst fehlen hinter einem git aus pwsh die Autoload-Befehle.
        $file = if ($script) { Join-Path $Root $script }
        if ($m.Groups[1].Value -ne 'pwsh' -and $file -and (Test-Path -LiteralPath $file) -and (Get-Code $file) -notmatch '(?m)^\s*\.\s[^\n]*ps51_env\.ps1') {
            if ($seen51.Add($script)) { Fail "${script}: laeuft als Commit-Haken in 5.1 ohne ps51_env.ps1 -> als Erstes '. (Join-Path `$PSScriptRoot <Pfad>\lib\ps51_env.ps1)'" }
        }
        if ($stay51 -ccontains $script) { continue }
        $want = if ($hooksIn51 -and $hookTests -ccontains $script) { 'powershell' } else { 'pwsh' }
        $have = $m.Groups[1].Value -replace '\.exe$', ''
        if ($have -ne $want) { Fail ".pre-commit-config.yaml:${n}: Commit-Pruefung '$script' startet $have -> 'entry: $want ...'" }
    }
}

if ($fails -eq 0) { Write-Host "hook_path_lint: OK ($($hookFiles.Count) Hook-Datei(en) eingetragen und getestet, $checked Hook-Kommando(s) in $($files.Count) Datei(en))" -ForegroundColor Green }
else { Write-Host "hook_path_lint: $fails Fehler" -ForegroundColor Red }
exit $fails
