#Requires -Version 7.6
# hook_path_lint.ps1 -- Hook-Kommandos in .claude/settings.json und Host der Commit-Pruefungen (hartes Gate).
# Ein relativer Hook-Pfad loest sich gegen das Arbeitsverzeichnis der Session auf: aus einem Unterordner startet der Hook
# mit Exit 127 und laeuft nicht (der Fehlstart bricht nichts ab, die Sperre fehlt still). Der Lint haelt je Kommando:
#   (A) jede Skriptdatei (.ps1 .sh .cmd .bat .js .mjs .py) und jeder Pfad mit ./ ../ oder .claude/ im Kommando ist
#       verankert: `$CLAUDE_PROJECT_DIR/...` (auch `${...}` und `%...%`) oder ein absoluter Pfad;
#   (B) die genannte Datei existiert (`$CLAUDE_PROJECT_DIR` = der Repo-Wurzel dieses Laufs);
#   (F) startet es eine PowerShell, dann pwsh, nie powershell.
# Dazu je Datei unter .claude/hooks:
#   (C) sie ist eingetragen (settings.json; eine Bibliothek in lib/ ist in einem Hook eingebunden; ein Waechter hinter einem
#       Verteiler zaehlt, wenn eine Bibliothek ihn als '<name>.ps1' nennt);
#   (D) ein Test scripts/dev/*_test.ps1 nennt ihren Pfad ausserhalb von Kommentaren;
#   (E) ein Haken der .pre-commit-config.yaml startet einen dieser Tests, wenn sich die Datei aendert: beim Commit, beim Push
#       oder bei GitHub (Stufe manual). Dass jeder manual-Haken dort wirklich laeuft, prueft scripts/dev/ci_prek_shard_test.ps1.
# Und fuer die .pre-commit-config.yaml:
#   (F) jeder `entry:` startet pwsh, nie powershell;
# Und fuer Tests (scripts/dev/*_test.ps1) und Dateien unter .claude/hooks, die unter einem Commit-Haken laufen:
#   (H) ein git-Aufruf ausserhalb von Zeichenketten steht erst nach Clear-GitEnvironment oder Initialize-GitSandbox
#       (scripts/lib/git_sandbox.ps1; auch das Leeren von Hand: Zeile mit Env: und 'GIT_*'; oder der Aufruf einer Funktion
#       der Datei, die so leert; ihre Definition allein zaehlt nicht). Vorher frei sind nur lesende
#       Unterbefehle (rev-parse, ls-files, grep, log, diff, ...; config immer rot, Lesen per Marke); ein schreibender oder nicht
#       aufloesbarer (`git @args`, `git $sub`) ist rot. Grund: prek setzt GIT_DIR/GIT_WORK_TREE/GIT_INDEX_FILE, ein
#       `git -C <temp> init` schreibt dann core.worktree in die gemeinsame .git/config (danach arbeitet git in allen
#       Worktrees auf dem fremden Ordner), ein add/commit/checkout trifft Index und Arbeitsbaum des echten Repos.
#       Ausnahme einer Zeile: `# git-env: ok <Grund>` am Zeilenende.
#   (J) ein Commit-Haken startet diesen Lint selbst vor jedem Test-Haken (kleinere priority) und mit fail_fast: true; Pflicht,
#       sobald ein Haken den Lint oder seinen Test startet. Sonst laeuft ein Test mit nacktem git in derselben Gruppe schon,
#       waehrend (H) den Commit erst danach ablehnt. Sein files-Filter trifft die Haken-Liste, settings.json und jede Datei,
#       die (H) liest (Tests, Hooks); ein Commit ohne diese Dateien zahlt den Lauf nicht.
# Und fuer den Hook-Eingang:
#   (I) ein in settings.json genanntes Skript und eine Bibliothek unter .claude/hooks lesen stdin nie ueber [Console]::In
#       (Codepage der Konsole), ausser um ihn zu verwerfen ($null = ...).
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
        $tracked = [bool](git -C $Root ls-files -- '.claude/settings.local.json' 2>$null)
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
        if ($cmd -match '^\s*powershell(\.exe)?(\s|$)') { Fail "${rel}: Hook-Kommando startet powershell statt pwsh -> 'pwsh $($cmd -replace '^\s*powershell(\.exe)?\s*', '')'" }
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
        # (D) getestet: ein Test nennt den Hook-Pfad, (E) und ein Haken fuehrt ihn bei Aenderung des Hooks aus.
        # Der Pfad zaehlt, nicht der Name allein: scripts/ hat gleichnamige Skripte.
        $pathRx = 'hooks[\\/]+' + (($sub -split '/' | ForEach-Object { [regex]::Escape($_) }) -join '[\\/]+') + '(?![\w.-])'
        $naming = @($tests.Keys | Where-Object { $tests[$_] -match $pathRx } | Sort-Object)
        if ($naming.Count -eq 0) { Fail "${rel}: kein Test in scripts/dev nennt diese Datei -> Test schreiben (Muster scripts/dev/lead_guard_hook_test.ps1)"; continue }
        $triggered = $false
        foreach ($b in $blocks) {
            # Nur der Aufruf zaehlt (nicht der Name des Hakens), und nur eine Stufe, die von selbst laeuft (manual: bei GitHub, ci_prek_shard_test).
            $entry = [regex]::Match($b, '(?m)^\s*entry:[^\n]*').Value
            if (-not @($naming | Where-Object { $entry -match ('(?<![\w.-])' + [regex]::Escape($_) + '(?!\w)') }).Count) { continue }
            $stages = [regex]::Match($b, '(?m)^\s*stages:\s*\[([^\]]*)\]')
            if ($stages.Success -and $stages.Groups[1].Value -notmatch 'pre-commit|pre-push|manual') { continue }
            if ($b -match '(?m)^\s*always_run:\s*true') { $triggered = $true; break }
            $f = [regex]::Match($b, '(?m)^\s*files:[ \t]*([^\n]+?)\s*$')
            if ($f.Success -and [regex]::IsMatch($rel, $f.Groups[1].Value.Trim("'", '"'))) { $triggered = $true; break }
        }
        if (-not $triggered) { Fail "${rel}: kein Haken (Commit, Push oder manual bei GitHub) fuehrt bei einer Aenderung dieser Datei einen ihrer Tests aus ($($naming -join ', ')) -> files: in .pre-commit-config.yaml ergaenzen" }
    }
}

# (I) Hook-Eingang als UTF-8. Gelesen werden die in settings.json genannten Skripte und die Bibliotheken der Hooks (der Verteiler).
$readers = @(Get-ChildItem $hookRoot -File -Recurse -Filter '*.ps1' -ErrorAction SilentlyContinue | Where-Object { $_.Directory.Name -ne 'hooks' } | ForEach-Object { $_.FullName })
$settingsFile = Join-Path $Root '.claude/settings.json'
if (Test-Path $settingsFile) {
    try {
        foreach ($cmd in @(Get-Commands ([System.IO.File]::ReadAllText($settingsFile, $u8) | ConvertFrom-Json))) {
            foreach ($tok in @(Get-Tokens $cmd)) {
                if ($tok -notmatch '\.ps1$' -or -not $anchorRx.IsMatch($tok)) { continue }
                $p = $anchorRx.Replace($tok, { param($m) $Root + '/' })
                if (Test-Path -LiteralPath $p -PathType Leaf) { $readers += (Resolve-Path -LiteralPath $p).Path }
            }
        }
    } catch { }   # kaputtes JSON meldet (A)
}
foreach ($file in @($readers | Sort-Object -Unique)) {
    $relR = $file.Substring($Root.Length + 1).Replace('\', '/')
    $n = 0
    foreach ($line in [System.IO.File]::ReadAllLines($file, $u8)) {
        $n++
        $code = $line -replace '(^|\s)#.*$', ''
        if ($code -notmatch 'Console\]::In\.' -or $code -match '^\s*\$null\s*=\s*\[Console\]::In\.ReadToEnd\(\)\s*$') { continue }
        Fail "${relR}:${n}: liest stdin in der Codepage der Konsole (unter Git-Bash 850: Umlaute kommen verstuemmelt an) -> [System.IO.StreamReader]::new([Console]::OpenStandardInput(), [System.Text.UTF8Encoding]::new(`$false)).ReadToEnd()"
    }
}

# (H) git vor geleerter git-Umgebung nur lesend.
# "Lesend" heisst hier nur: beruehrt die gemeinsame Config nicht. status kann den Index auffrischen, hash-object -w schreibt Objekte, merge-file schreibt eine Datei.
$gitCallRx = [regex]'(?i)(?<![\w.$-])git(\.exe)?((\s+-[Cc]\s+("[^"]*"|''[^'']*''|\([^()]*(\([^()]*\)[^()]*)*\)|\S+))|(\s+--?[\w-]+(=\S*)?))*\s+(?<sub>[@$]?[\w-]+)(?<rest>[^|;]*)'
$gitReadOnly = @('rev-parse', 'ls-files', 'ls-tree', 'ls-remote', 'grep', 'log', 'show', 'diff', 'status', 'cat-file', 'merge-base',
    'for-each-ref', 'describe', 'archive', 'merge-file', 'rev-list', 'name-rev', 'check-ignore', 'check-attr', 'blame', 'shortlog',
    'count-objects', 'var', 'version', 'help', 'hash-object', 'show-ref', 'cherry', 'whatchanged')
function Test-GitWrite([string]$Code) {
    # Zeichenketten ausblenden: Befehlstexte als Eingabe fuer Sperren ('git push ...') sind kein Aufruf.
    $c = $Code -replace "'[^']*'", "''" -replace '"[^"]*"', '""'
    foreach ($m in $gitCallRx.Matches($c)) {
        $sub = $m.Groups['sub'].Value.ToLowerInvariant()
        if ($gitReadOnly -notcontains $sub) { return $sub }
    }
    return $null
}
$clearRx = '\b(Clear-GitEnvironment|Initialize-GitSandbox)\b'
$gitEnvFiles = @()
$devTests = Join-Path $Root 'scripts/dev'
if (Test-Path $devTests) { $gitEnvFiles += @(Get-ChildItem $devTests -File -Filter '*_test.ps1') }
if (Test-Path $hookRoot) { $gitEnvFiles += @(Get-ChildItem $hookRoot -File -Recurse) }
foreach ($f in $gitEnvFiles) {
    $relF = $f.FullName.Substring($Root.Length + 1).Replace('\', '/')
    $cleared = $false; $n = 0
    # Leeren zaehlt nur ausserhalb einer Funktions-Definition: Eine Hilfsfunktion, die leert, hat zu ihrer Zeile noch nichts
    # geleert. Erst ihr Aufruf leert; ihr Name zaehlt dann wie Clear-GitEnvironment.
    $inFn = [System.Collections.Generic.HashSet[int]]::new()
    $clearNames = [System.Collections.Generic.List[string]]::new()
    $fAst = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$null)
    foreach ($d in $fAst.FindAll({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        foreach ($ln in $d.Extent.StartLineNumber..$d.Extent.EndLineNumber) { [void]$inFn.Add($ln) }
        $body = ($d.Body.Extent.Text -split "`r?`n" | ForEach-Object { $_ -replace '(^|\s)#.*$', '' }) -join "`n"
        if ($body -match $clearRx -or ($body -match 'Env:' -and $body -match "'GIT_\*'")) { $clearNames.Add([regex]::Escape($d.Name)) }
    }
    $callRx = if ($clearNames.Count) { '(^|[\s;{(&.|])(' + ($clearNames -join '|') + ')(\s|;|\)|}|$)' } else { $null }
    foreach ($line in [System.IO.File]::ReadAllLines($f.FullName, $u8)) {
        $n++
        $code = $line -replace '(^|\s)#.*$', ''
        if (-not $inFn.Contains($n) -and ($code -match $clearRx -or ($code -match 'Env:' -and $code -match "'GIT_\*'") -or ($callRx -and $code -match $callRx))) { $cleared = $true }
        if ($cleared -or $line -match '#\s*git-env:\s*ok\b') { continue }
        $sub = Test-GitWrite $code
        if (-not $sub) { continue }
        Fail "${relF}:${n}: git $sub ohne vorher geleerte git-Umgebung (unter einem Commit-Haken trifft das Index, Arbeitsbaum oder die gemeinsame .git/config des echten Repos; git init schreibt core.worktree) -> zuerst Clear-GitEnvironment, dann Initialize-GitSandbox (scripts/lib/git_sandbox.ps1)"
    }
}

# (J) Dieser Lint laeuft vor jedem Test-Haken und bricht den Commit dort ab.
$precommitJ = Join-Path $Root '.pre-commit-config.yaml'
if (Test-Path $precommitJ) {
    $blocks = @([regex]::Split([System.IO.File]::ReadAllText($precommitJ, $u8), '(?m)^\s*-\s+id:\s*') | Select-Object -Skip 1)
    $prio = { param($b) $m = [regex]::Match($b, '(?m)^\s*priority:\s*(\d+)'); if ($m.Success) { [int]$m.Groups[1].Value } else { 0 } }
    $entryOf = { param($b) [regex]::Match($b, '(?m)^\s*entry:\s*(.+)$').Groups[1].Value }
    # Pflicht, sobald ein Haken diesen Lint oder seinen Test startet: dann muss ein Haken den Lint selbst frueh starten.
    $lintHooks = @($blocks | Where-Object { (& $entryOf $_) -match 'hook_path_lint\.ps1' })
    if (-not $lintHooks.Count -and @($blocks | Where-Object { (& $entryOf $_) -match 'hook_path_lint_test\.ps1' }).Count) {
        Fail '.pre-commit-config.yaml: kein Haken startet scripts/hook_path_lint.ps1 selbst vor den Test-Haken (priority kleiner, fail_fast: true)'
    }
    foreach ($lh in $lintHooks) {
        $id = ($lh -split '\r?\n')[0].Trim()
        if ($lh -notmatch '(?m)^\s*fail_fast:\s*true\s*$') { Fail ".pre-commit-config.yaml: Haken $id ohne fail_fast: true (ein Test mit nacktem git liefe sonst nach dem Fund weiter)" }
        $p = & $prio $lh
        $later = @($blocks | Where-Object { $_ -ne $lh -and (& $entryOf $_) -match 'scripts/dev/[^/\s]+_test\.ps1' -and (& $prio $_) -le $p })
        foreach ($b in $later) { Fail ".pre-commit-config.yaml: Test-Haken $(($b -split '\r?\n')[0].Trim()) laeuft nicht nach $id (priority $(& $prio $b) <= $p) -> $id kleinere priority geben" }
        # Der Filter deckt jede Datei, in der (H) einen git-Aufruf finden kann, und die Haken-Liste selbst; sonst kaeme ein neuer
        # Test mit nacktem git ohne den fruehen Lauf in den Commit. Unveraenderte Tests hat der Lint bei ihrem eigenen Commit gesehen.
        $fm = [regex]::Match($lh, '(?m)^\s*files:\s*(\S+)\s*$')
        if ($fm.Success -and $lh -notmatch '(?m)^\s*always_run:\s*true\s*$') {
            $frx = [regex]($fm.Groups[1].Value.Trim("'", '"'))
            $must = @('.pre-commit-config.yaml', '.claude/settings.json') + @($gitEnvFiles | ForEach-Object { $_.FullName.Substring($Root.Length + 1).Replace('\', '/') })
            foreach ($path in $must) { if (-not $frx.IsMatch($path)) { Fail ".pre-commit-config.yaml: Haken $id laeuft nicht, wenn sich $path aendert -> files-Filter erweitern" } }
        }
    }
}

# (F) Commit-Pruefungen starten mit pwsh.
$precommit = Join-Path $Root '.pre-commit-config.yaml'
if (Test-Path $precommit) {
    $n = 0
    foreach ($line in [System.IO.File]::ReadAllLines($precommit, $u8)) {
        $n++
        $m = [regex]::Match($line, '^\s*entry:\s*(powershell(?:\.exe)?|pwsh)(\s|$)')
        if (-not $m.Success) { continue }
        $script = [regex]::Match($line, '-File\s+(\S+)').Groups[1].Value
        $have = $m.Groups[1].Value -replace '\.exe$', ''
        if ($have -ne 'pwsh') { Fail ".pre-commit-config.yaml:${n}: Commit-Pruefung '$script' startet $have -> 'entry: pwsh ...'" }
    }
}
if ($fails -eq 0) { Write-Host "hook_path_lint: OK ($($hookFiles.Count) Hook-Datei(en) eingetragen und getestet, $checked Hook-Kommando(s) in $($files.Count) Datei(en))" -ForegroundColor Green }
else { Write-Host "hook_path_lint: $fails Fehler" -ForegroundColor Red }
exit $fails
