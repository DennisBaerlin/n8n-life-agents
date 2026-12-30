#Requires -Version 7.6
# hook_filter_lint.ps1 -- zwei Gesetze fuer die Haken der .pre-commit-config.yaml (hartes Gate).
# (1) Dateifilter: Ein Pruef-Haken (Skript *_lint.ps1, config_test, gen_fn_catalog, gen_config_catalog, gen_help_catalog, test_stack_test, build.ps1), der beim Commit nur bei
#   `files:` laeuft, muss jede Datei treffen, die er liest -- sonst faellt die Regel beim Commit still weg. "Liest" heisst: die Skripte selbst
#   samt Dot-Sourcing und jeder Repo-Pfad, den sie als Zeichenkette nennen (auch zusammengesetzt aus Join-Path; ein Ordner oder Muster meint
#   alle getrackten Dateien darunter). Reine Loeschungen und Merge-Commits, die `files:` nicht sieht, faengt der CI-Lauf mit --all-files
#   (scripts/ci_prek_shard.ps1); ein Zwilling `<id>-full` mit demselben Aufruf waere dort doppelt und ist rot. Nur ein Commit-Aufruf mit -Staged
#   prueft in der CI nichts: er braucht den Zwilling (Stufe manual, always_run, derselbe Aufruf ohne -Staged) oder `no-full` mit Grund.
#   Ausnahmen stehen als Kommentarzeile im Haken, mit Grund; eine verwaiste Ausnahme ist rot:
#     # read-ok: <pfad>[, <pfad>] -- <Grund>   genannt, aber nicht (oder nicht vollstaendig) gelesen
#     # skip-lib: <bibliothek.ps1> -- <Grund>   eingebunden, aber ihre lesenden Funktionen ruft der Haken nicht auf: ihre Pfade und ihr
#                                              ls-files zaehlen nicht (die Datei selbst muss der Filter treffen)
#     # ls-files-ok: <Grund>                   Skript listet getrackte Dateien (`ls-files`): wie der Filter das deckt
#     # no-full: <Grund>                       -Staged ohne Zwilling (z. B. ohne Gestagtes prueft das Skript alles)
#   Gelesen = das Skript, das ein Eintrag `entry: pwsh ... -File <skript>` startet, und alles, was es per Dot-Sourcing
#   (`. <pfad>.ps1`) laedt. Skripte, die ein Haken per `&` oder `-File` als Kind startet, folgt die Pruefung nicht.
# (2) Parallel-Lauf: steht bei einem Haken `priority`, braucht jeder Haken eine Zahl (sonst liefe er still allein).
# Aufruf: .\scripts\hook_filter_lint.ps1 [-Root <Baum>]   (-Root nur fuer scripts/dev/hook_filter_lint_test.ps1; ohne .git zaehlen
#   alle Dateien des Baums als getrackt). Exit-Code = Anzahl Fehler. Kein LLM, kein Netz, kein Docker.
param([string]$Root)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
if (-not $Root) { $Root = git -C $PSScriptRoot rev-parse --show-toplevel }
$Root = (Resolve-Path $Root).Path
$u8 = New-Object System.Text.UTF8Encoding($false)
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }

$cfgFile = Join-Path $Root '.pre-commit-config.yaml'
if (-not (Test-Path $cfgFile)) { Fail "fehlt: $cfgFile"; Write-Host "hook_filter_lint: $fails Fehler" -ForegroundColor Red; exit ([Math]::Min($fails, 255)) }
$cfg = [System.IO.File]::ReadAllText($cfgFile, $u8)

function Rel([string]$p) { $p.Substring($Root.Length).TrimStart('\', '/').Replace('\', '/') }
function Get-Closure([string]$path, $seen) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return }
    $full = (Resolve-Path -LiteralPath $path).Path
    if ($seen.Contains($full)) { return }
    [void]$seen.Add($full)
    $dir = Split-Path $full -Parent
    foreach ($line in [System.IO.File]::ReadAllLines($full, $u8)) {
        $m = [regex]::Match($line, '^\s*\.\s+.*?([A-Za-z0-9_$./\\-]+\.ps1)[''")]')
        if (-not $m.Success) { continue }
        # "$PSScriptRoot\lib\x.ps1" und $RepoRoot\scripts\x.ps1: die Variable vorn weglassen, der Rest ist ein Pfad ab Skriptordner oder Wurzel.
        $name = $m.Groups[1].Value -replace '^\$[A-Za-z]+[\\/]', ''
        foreach ($cand in @((Join-Path $dir $name), (Join-Path $Root $name), (Join-Path (Join-Path $Root 'scripts') $name), (Join-Path $dir (Split-Path $name -Leaf)))) {
            if (Test-Path -LiteralPath $cand -PathType Leaf) { Get-Closure $cand $seen; break }
        }
    }
}

# Ein Haken = die Zeilen von "- id:" bis zum naechsten "- id:".
$hooks = @(foreach ($block in [regex]::Split($cfg, '(?m)^(?=\s*- id:)')) {
    $id = [regex]::Match($block, '^\s*- id:\s*(\S+)')
    if (-not $id.Success) { continue }
    $files = [regex]::Match($block, '(?m)^\s*files:[ \t]*([^\r\n]+?)\s*$')
    $stages = [regex]::Match($block, '(?m)^\s*stages:\s*\[([^\]]*)\]')
    @{
        Id     = $id.Groups[1].Value
        Script = [regex]::Match($block, '(?m)^\s*entry:\s*pwsh[^\r\n]*?-File\s+(\S+\.ps1)').Groups[1].Value
        # Aufruf ab dem Skript ohne -Staged (der Commit-Haken sieht damit nur das Gestagte, der Zwilling alles).
        Call   = ([regex]::Match($block, '(?m)^\s*entry:\s*pwsh[^\r\n]*?-File\s+([^\r\n]+?)\s*$').Groups[1].Value -replace '\s+-Staged\b', '')
        Files  = $files.Groups[1].Value.Trim("'`"")
        Stages = @($stages.Groups[1].Value -split '\s*,\s*' | Where-Object { $_ })
        Always = $block -match '(?m)^\s*always_run:\s*true'
        Block  = $block
    }
})

# --- (1) Dateifilter ---------------------------------------------------------------------------------------------
if (Test-Path (Join-Path $Root '.git')) { $tracked = @(git -C $Root -c core.quotepath=off ls-files); if ($LASTEXITCODE -ne 0) { Write-Host "  [FAIL] hook_filter_lint: git ls-files nicht lesbar (Exit $LASTEXITCODE); ohne Dateiliste keine Pruefung." -ForegroundColor Red; exit 1 } }
else { $tracked = @(Get-ChildItem $Root -Recurse -File -Force | ForEach-Object { Rel $_.FullName }) }
$TopDirs = '^(packages|provisioning|scripts|tests|docs|config|\.github|\.claude)(/|$)'
# Dateien in der Wurzel zaehlen mit; die Hook-Konfiguration selbst liest jeder Lint-Test nur als Fixture-Namen.
$rootFiles = @($tracked | Where-Object { -not $_.Contains('/') })

# Wert eines Pfad-Ausdrucks: Zeichenkette oder (verschachteltes) Join-Path. $PSScriptRoot als Basis ist der Ordner des Skripts (Marke
# "@dir"), jede andere Variable die Wurzel.
function Get-PathValue($node) {
    if ($node -is [System.Management.Automation.Language.VariableExpressionAst]) {
        if ($node.VariablePath.UserPath -eq 'PSScriptRoot') { return '@dir' }
        return ''
    }
    if ($node -is [System.Management.Automation.Language.ParenExpressionAst]) {
        $els = $node.Pipeline.PipelineElements
        if ($els.Count -eq 1) { return Get-PathValue $els[0] }
        return ''
    }
    if ($node -is [System.Management.Automation.Language.CommandExpressionAst]) { return Get-PathValue $node.Expression }
    if ($node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq 'Join-Path') {
        $parts = @($node.CommandElements | Select-Object -Skip 1 | Where-Object { $_ -isnot [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object { Get-PathValue $_ })
        return (@($parts | Where-Object { $_ }) -join '/')
    }
    if ($node -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $node -is [System.Management.Automation.Language.ExpandableStringExpressionAst]) { return $node.Value }
    return ''
}
$readCache = @{}
function Get-PathLiterals([string]$file) {
    if ($readCache.ContainsKey($file)) { return $readCache[$file] }
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file, [ref]$null, [ref]$null)
    $joins = @($ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] -and $x.GetCommandName() -eq 'Join-Path' }, $true))
    $strings = @($ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.StringConstantExpressionAst] -or $x -is [System.Management.Automation.Language.ExpandableStringExpressionAst] }, $true))
    $inside = { param($x) foreach ($j in $joins) { if ($j -ne $x -and $x.Extent.StartOffset -ge $j.Extent.StartOffset -and $x.Extent.EndOffset -le $j.Extent.EndOffset) { return $true } }; return $false }
    # Eigenschafts- und Methodennamen (`$x.config`) und nackte Hashtable-Schluessel sind im Syntaxbaum auch Zeichenketten, aber kein Pfad.
    $isName = { param($x)
        $p = $x.Parent
        if ($p -is [System.Management.Automation.Language.MemberExpressionAst]) { return [object]::ReferenceEquals($p.Member, $x) }
        if ($p -is [System.Management.Automation.Language.HashtableAst]) { return $x.StringConstantType -eq 'BareWord' }
        return $false
    }
    $values = @($joins | Where-Object { -not (& $inside $_) } | ForEach-Object { Get-PathValue $_ }) + @($strings | Where-Object { -not (& $inside $_) -and -not (& $isName $_) } | ForEach-Object { $_.Value })
    $out = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($v in $values) {
        if (-not $v -or $v -match '\s') { continue }
        $n = $v.Replace('\', '/') -replace '^\$\{?PSScriptRoot\}?/', '@dir/'
        if ($n.StartsWith('@dir/')) {
            $parts = New-Object System.Collections.Generic.List[string]
            foreach ($seg in ((Rel (Split-Path $file -Parent)) + '/' + $n.Substring(5)) -split '/') {
                if ($seg -eq '..') { if ($parts.Count) { $parts.RemoveAt($parts.Count - 1) } } elseif ($seg -and $seg -ne '.') { $parts.Add($seg) }
            }
            $n = $parts -join '/'
        } else { $n = $n -replace '^\$\{?[A-Za-z_:]+\}?/', '' -replace '^(\.{1,2}/)+', '' }
        if ($n -notmatch $TopDirs -and $rootFiles -cnotcontains $n) { continue }
        $n = ($n -replace '\$.*$', '').TrimEnd('/')
        [void]$out.Add($n)
    }
    $readCache[$file] = @($out)
    return $readCache[$file]
}
$expandCache = @{}
function Expand-Read([string]$lit) {
    if ($expandCache.ContainsKey($lit)) { return $expandCache[$lit] }
    if ($lit.Contains('*')) {
        $rx = '^' + [regex]::Escape($lit).Replace('\*\*', '.*').Replace('\*', '[^/]*') + '(/.*)?$'
        $hit = @(foreach ($t in $tracked) { if ($t -cmatch $rx) { $t } })
    } else {
        $prefix = "$lit/"
        $hit = @(foreach ($t in $tracked) { if ($t -ceq $lit -or $t.StartsWith($prefix, [StringComparison]::Ordinal)) { $t } })
    }
    $expandCache[$lit] = $hit
    return $hit
}

$checked = 0
foreach ($h in $hooks) {
    if (-not $h.Script -or (Split-Path $h.Script -Leaf) -notmatch '(_lint|^config_test|^gen_fn_catalog|^gen_config_catalog|^gen_help_catalog|^test_stack_test|^build)\.ps1$') { continue }
    $notes = @{}
    foreach ($m in [regex]::Matches($h.Block, '(?m)^\s*#\s*(read-ok|skip-lib|ls-files-ok|no-full):[ \t]*([^\r\n]*)')) {
        if (-not $notes.ContainsKey($m.Groups[1].Value)) { $notes[$m.Groups[1].Value] = @() }
        $notes[$m.Groups[1].Value] += $m.Groups[2].Value.Trim()
    }
    # Stufe manual zaehlt wie pre-commit: pre_push_check.ps1 -Branch faehrt sie mit dem files-Filter auf den Dateien des Branches.
    $commitStage = $h.Stages.Count -eq 0 -or $h.Stages -contains 'pre-commit'
    $filtered = $commitStage -or $h.Stages -contains 'manual'
    if (-not $filtered -or -not $h.Files) {
        foreach ($k in $notes.Keys) { Fail "Haken $($h.Id): Ausnahme '$k' ohne Wirkung (kein Datei-Filter in der Commit- oder manual-Stufe) -- Zeile entfernen" }
        continue
    }
    $checked++
    $filter = $h.Files
    if ($filter -match '^[|>]') { Fail "Haken $($h.Id): files-Filter bitte in einer Zeile schreiben, ein YAML-Block wird hier nicht gelesen"; continue }
    $closure = New-Object 'System.Collections.Generic.HashSet[string]'
    Get-Closure (Join-Path $Root $h.Script) $closure
    if ($closure.Count -eq 0) { Fail "Haken $($h.Id): Skript $($h.Script) fehlt"; continue }

    $excused = @{}
    foreach ($line in @($notes['read-ok'])) {
        if ($null -eq $line) { continue }
        $parts = $line -split '\s+--\s+', 2
        if ($parts.Count -ne 2 -or -not $parts[1].Trim()) { Fail "Haken $($h.Id): read-ok ohne Grund ('<pfad> -- <Grund>'): $line"; continue }
        foreach ($p in ($parts[0] -split '\s*,\s*')) { $excused[$p] = $false }
    }
    $skipped = @{}
    foreach ($line in @($notes['skip-lib'])) {
        if ($null -eq $line) { continue }
        $parts = $line -split '\s+--\s+', 2
        if ($parts.Count -ne 2 -or -not $parts[1].Trim()) { Fail "Haken $($h.Id): skip-lib ohne Grund ('<bibliothek> -- <Grund>'): $line"; continue }
        $skipped[$parts[0].Trim()] = $false
    }
    $reads = @{}
    $ownFiles = @()
    foreach ($f in $closure) {
        $rel = Rel $f
        if ($rel -cnotmatch $filter) { Fail "Haken $($h.Id): files-Filter trifft $rel nicht, das Skript gehoert aber zum Haken (Aufruf oder Dot-Sourcing)" }
        if ($skipped.ContainsKey($rel) -and $rel -cne $h.Script) { $skipped[$rel] = $true; continue }
        $ownFiles += $f
        foreach ($lit in (Get-PathLiterals $f)) { $reads[$lit] = $rel }
    }
    foreach ($p in $skipped.Keys) { if (-not $skipped[$p]) { Fail "Haken $($h.Id): skip-lib '$p' ist verwaist (keine eingebundene Bibliothek) -- Eintrag entfernen" } }
    foreach ($lit in ($reads.Keys | Sort-Object)) {
        $miss = @(foreach ($t in (Expand-Read $lit)) { if ($t -cnotmatch $filter) { $t } })
        if ($miss.Count -eq 0) { continue }
        if ($excused.ContainsKey($lit)) { $excused[$lit] = $true; continue }
        Fail "Haken $($h.Id): $($reads[$lit]) liest '$lit', der files-Filter trifft $($miss.Count) Datei(en) davon nicht (z. B. $($miss[0])) -- Filter erweitern oder '# read-ok: $lit -- <Grund>'"
    }
    foreach ($p in $excused.Keys) { if (-not $excused[$p]) { Fail "Haken $($h.Id): read-ok '$p' ist verwaist (nichts ungedeckt) -- Eintrag entfernen" } }

    $listsTree = $false
    foreach ($f in $ownFiles) {
        if (@([System.Management.Automation.PSParser]::Tokenize([System.IO.File]::ReadAllText($f, $u8), [ref]$null) | Where-Object { $_.Type -ne 'Comment' -and $_.Content -ceq 'ls-files' }).Count) { $listsTree = $true; break }
    }
    $lsNote = "$(@($notes['ls-files-ok']) -join '')"
    if ($listsTree -and -not $lsNote) { Fail "Haken $($h.Id): das Skript listet getrackte Dateien (ls-files), das sieht kein Pfad-Abgleich -- '# ls-files-ok: <wie der Filter die Dateien deckt>' oder always_run" }
    if (-not $listsTree -and $notes.ContainsKey('ls-files-ok')) { Fail "Haken $($h.Id): ls-files-ok ist verwaist (kein ls-files im Skript)" }

    # Den vollen Lauf macht die CI: ci_prek_shard.ps1 faehrt jeden Commit-Haken mit --all-files (sieht auch Loeschungen und Merges).
    # Nur ein Aufruf mit -Staged prueft dort nichts (nichts gestagt) und braucht den Zwilling in der Stufe manual (laeuft ebenfalls dort).
    $twin = @($hooks | Where-Object { $_.Id -ceq "$($h.Id)-full" })
    $noFull = "$(@($notes['no-full']) -join '')"
    $staged = $h.Block -match '(?m)^\s*entry:[^\r\n]*\s-Staged\b'
    if (-not $commitStage) {
        # manual laeuft in der CI immer mit --all-files: kein Zwilling, keine no-full-Ausnahme.
        if ($twin.Count) { Fail "Haken $($h.Id): Stufe manual laeuft in der CI voll, der Zwilling $($h.Id)-full doppelt sie -- Zwilling entfernen" }
        if ($notes.ContainsKey('no-full')) { Fail "Haken $($h.Id): no-full ist verwaist (Stufe manual, die CI prueft voll) -- Zeile entfernen" }
    } elseif (-not $staged) {
        if ($twin.Count) { Fail "Haken $($h.Id): der Zwilling $($h.Id)-full doppelt den CI-Lauf mit --all-files (derselbe Aufruf) -- Zwilling entfernen" }
        if ($notes.ContainsKey('no-full')) { Fail "Haken $($h.Id): no-full ist verwaist (kein -Staged, die CI prueft voll) -- Zeile entfernen" }
    } elseif ($twin.Count -eq 0) {
        if (-not $noFull) { Fail "Haken $($h.Id): -Staged prueft in der CI nichts -- Zwilling $($h.Id)-full (stages: [manual], always_run: true) oder '# no-full: <Grund>'" }
    } else {
        if ($notes.ContainsKey('no-full')) { Fail "Haken $($h.Id): no-full ist verwaist, der Zwilling existiert" }
        $t = $twin[0]
        if ($t.Call -cne $h.Call -or -not $t.Always -or $t.Files -or $t.Stages.Count -ne 1 -or $t.Stages[0] -cne 'manual') {
            Fail "Haken $($t.Id): der Zwilling braucht denselben Aufruf (Skript und Argumente, ohne -Staged), always_run: true, stages: [manual] und keinen files-Filter"
        }
    }
}

# --- (2) Parallel-Lauf -----------------------------------------------------------------------------------------------
# Traegt ein Haken `priority`, laeuft prek gruppiert parallel; ein Haken ohne bekaeme eine Nummer nach seiner Stelle und liefe
# allein, still langsam. Darum braucht dann jeder eine (Begruendung der Nummern: Kopf der .pre-commit-config.yaml).
if (@($hooks | Where-Object { $_.Block -match '(?m)^\s*priority:' }).Count) {
    foreach ($h in $hooks) { if ($h.Block -notmatch '(?m)^\s*priority:\s*\d+\s*$') { Fail "Haken $($h.Id): keine priority (Zahl) -- 10 fuer reine Leser, eigene Nummer fuer schreibende Haken (Kopf der .pre-commit-config.yaml)" } }
}

if ($fails -eq 0) { Write-Host "hook_filter_lint: OK ($checked Pruef-Haken mit Dateifilter gedeckt)" -ForegroundColor Green }
else { Write-Host "hook_filter_lint: $fails Fehler" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
