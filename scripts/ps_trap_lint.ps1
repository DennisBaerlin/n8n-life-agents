#Requires -Version 7.6
# ps_trap_lint.ps1 -- PowerShell-Fallen aus .claude/rules/powershell.md und toter Code ueber den ganzen Baum (hartes Gate,
# keine Ausnahmeliste, keine Zeilen-Marker). Syntaxbaum statt Text: Strings und Kommentare treffen nie.
#   (O) Sort-Object im Build (packages/*/build/**, scripts/build/**): sortiert kulturabhaengig, der gebaute Stand haengt dann
#       vom Rechner ab. Abhilfe: [Array]::Sort(..., [StringComparer]::Ordinal) bzw. ein Ordinal-Vergleicher.
#   (P) pwsh-Aufruf ohne -NoProfile (scripts/, tests/, packages/*/build/): ein Profil auf dem Rechner aendert dann den Lauf.
#   (E) natives Programm (git, psql, docker, curl, gh, node, npm, hugo, bash, ssh, tar, gpg, prek, shellcheck) in einem
#       Einstiegs-Skript (scripts/*.ps1, scripts/dev/*.ps1, scripts/build/*.ps1, tests/**/*.ps1) ohne
#       [Console]::OutputEncoding = UTF8: pwsh liest dessen Ausgabe sonst in der OEM-Codepage (Umlaute kaputt).
#       Bibliotheken (lib/, packages/*/build/) erben die Einstellung ihres Aufrufers und zaehlen nicht.
#   (A) Start-Process -ArgumentList ohne ConvertTo-NativeArgLine: verbindet die Argumente roh mit Leerzeichen.
#   (T) toter Code in Bibliotheken (scripts/lib/**, scripts/build/lib/**, packages/*/build/**): eine Funktion, deren Name
#       ausser in ihrer Definition nirgends vorkommt (*.ps1, *.psm1, *.psd1, *.sh, *.yml, *.yaml), und ein Parameter mit
#       Standardwert oder Schalter, den kein Aufruf benennt und kein Aufruf per Position erreicht (Splatting zaehlt als benannt).
#       Die PSScriptAnalyzer-Regeln dafuer bleiben aus (config/PSScriptAnalyzerSettings.psd1): sie sehen je Datei, nicht den Baum.
# Aufruf: .\scripts\ps_trap_lint.ps1 [-Root <Baum>]   (-Root nur fuer scripts/dev/ps_trap_lint_test.ps1)
# Exit-Code = Anzahl Funde (hoechstens 255). Kein Docker, kein Netz.
param([string]$Root)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$u8 = New-Object System.Text.UTF8Encoding($false)

$fails = 0
function Fail([string]$Where, [string]$Msg) { Write-Host "  [FAIL] ${Where}: $Msg" -ForegroundColor Red; $script:fails++ }
if ($Root) {
    $Root = (Resolve-Path $Root).Path
    $files = @(Get-ChildItem $Root -Recurse -File -Force | ForEach-Object { [System.IO.Path]::GetRelativePath($Root, $_.FullName).Replace('\', '/') })
} else {
    $Root = (git -C $PSScriptRoot rev-parse --show-toplevel)
    if ($LASTEXITCODE -ne 0) { throw 'ps_trap_lint: git rev-parse fehlgeschlagen' }
    $files = @(git -C $Root ls-files)
    if ($LASTEXITCODE -ne 0) { throw 'ps_trap_lint: git ls-files fehlgeschlagen' }
}
function Read-Text([string]$Rel) { [System.IO.File]::ReadAllText((Join-Path $Root $Rel), $u8) }
$ci = [System.StringComparer]::OrdinalIgnoreCase
$native = [System.Collections.Generic.HashSet[string]]::new([string[]]@('git', 'psql', 'docker', 'curl', 'gh', 'node', 'npm', 'npx', 'hugo', 'bash', 'ssh', 'scp', 'tar', 'gpg', 'prek', 'shellcheck', 'pg_dump', 'pg_restore'), $ci)
$isBuild = { param($r) $r -match '^(packages/[^/]+/build|scripts/build)/' }
$isLib = { param($r) $r -match '^(scripts/lib|scripts/build/lib)/' -or $r -match '^packages/[^/]+/build/' }
$isEntry = { param($r) $r -match '^scripts/[^/]+\.ps1$' -or $r -match '^scripts/(dev|build)/[^/]+\.ps1$' -or $r -match '^tests/.+\.ps1$' }

$psFiles = @($files | Where-Object { $_ -match '\.ps1$' -and $_ -match '^(scripts|tests|packages/[^/]+/build)/' })
$asts = @{}
foreach ($rel in $psFiles) {
    $tk = $null; $er = $null
    $asts[$rel] = [System.Management.Automation.Language.Parser]::ParseInput((Read-Text $rel), [ref]$tk, [ref]$er)
}

# Per Dot-Sourcing eingebundene Dateien sind Bibliotheken, auch ausserhalb von lib/ (z. B. scripts/dev/test_n8n_state.ps1).
$dotted = [System.Collections.Generic.HashSet[string]]::new($ci)
foreach ($rel in $psFiles) {
    foreach ($c in $asts[$rel].FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] -and $x.InvocationOperator -eq 'Dot' }, $true)) {
        $m = [regex]::Match($c.CommandElements[0].Extent.Text, '([\w.-]+\.ps1)')
        if ($m.Success) { [void]$dotted.Add($m.Groups[1].Value) }
    }
}
# --- O, P, E, A ---
foreach ($rel in $psFiles) {
    $ast = $asts[$rel]
    $cmds = $ast.FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] }, $true)
    $usesNative = $null
    foreach ($c in $cmds) {
        $n = $c.GetCommandName(); if (-not $n) { continue }
        $at = "${rel}:$($c.Extent.StartLineNumber)"
        if (($n -eq 'Sort-Object' -or $n -eq 'sort') -and (& $isBuild $rel)) { Fail $at '(O) Sort-Object im Build sortiert kulturabhaengig -- Ordinal-Vergleicher verwenden ([StringComparer]::Ordinal).' }
        if ($n -match '^pwsh(\.exe)?$') {
            $np = @($c.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] -and $_.ParameterName -match '^(NoProfile|nop)$' })
            if (-not $np.Count) { Fail $at '(P) pwsh ohne -NoProfile -- ein Profil auf dem Rechner aendert sonst den Lauf.' }
        }
        if ($n -eq 'Start-Process') {
            $els = @($c.CommandElements)
            for ($j = 0; $j -lt $els.Count; $j++) {
                $e = $els[$j]
                if ($e -is [System.Management.Automation.Language.CommandParameterAst] -and $e.ParameterName -match '^(ArgumentList|Args)$') {
                    $v = if ($e.Argument) { $e.Argument } elseif ($j + 1 -lt $els.Count) { $els[$j + 1] } else { $null }
                    if ($v -and $v.Extent.Text -notmatch 'ConvertTo-NativeArgLine') { Fail $at '(A) Start-Process -ArgumentList verbindet roh mit Leerzeichen -- ConvertTo-NativeArgLine oder ProcessStartInfo.ArgumentList.' }
                }
            }
        }
        if (-not $usesNative -and $native.Contains($n)) { $usesNative = $c }
    }
    if ($usesNative -and (& $isEntry $rel) -and -not $dotted.Contains([System.IO.Path]::GetFileName($rel)) -and ($ast.Extent.Text -notmatch '\[Console\]::OutputEncoding\s*=')) {
        Fail "${rel}:$($usesNative.Extent.StartLineNumber)" "(E) natives Programm '$($usesNative.GetCommandName())' ohne [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 am Skript-Anfang."
    }
}

# --- T: toter Code ---
# Wort-Zaehlung ueber den Aufruf-Korpus (Funktionsnamen) und Schalter-Zaehlung (-Name) ausserhalb von *.ps1 (pwsh -c '...' in yml/sh).
$words = [System.Collections.Generic.Dictionary[string, int]]::new($ci)
$dashText = [System.Collections.Generic.HashSet[string]]::new($ci)
foreach ($rel in ($files | Where-Object { $_ -match '\.(ps1|psm1|psd1|sh|ya?ml)$' })) {
    $t = Read-Text $rel
    foreach ($m in [regex]::Matches($t, '(?<![\w-])[A-Za-z][\w]*(?:-[A-Za-z][\w]*)*')) { $k = $m.Value; $c0 = 0; [void]$words.TryGetValue($k, [ref]$c0); $words[$k] = $c0 + 1 }
    if ($rel -notmatch '\.ps1$') { foreach ($m in [regex]::Matches($t, '(?<![\w-])-([A-Za-z]\w*)')) { [void]$dashText.Add($m.Groups[1].Value) } }
}
$defs = @{}
foreach ($rel in ($psFiles | Where-Object { & $isLib $_ })) {
    foreach ($fd in $asts[$rel].FindAll({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) {
        # Top-Level-Build-*-Funktionen der Build-Defs ruft build.ps1 ueber scripts/build/lib/builder_discovery.ps1 (Syntaxbaum).
        $entry = $rel -match '^packages/[^/]+/build/workflows/' -and $fd.Name -like 'Build-*' -and $fd.Parent.Parent -is [System.Management.Automation.Language.ScriptBlockAst] -and -not $fd.Parent.Parent.Parent
        if ($entry -and -not $defs.ContainsKey($fd.Name)) { $defs[$fd.Name] = [System.Collections.Generic.List[object]]::new(); $defs[$fd.Name].Add(@{ Rel = $rel; Ast = $fd; Entry = $true }); continue }
        if (-not $defs.ContainsKey($fd.Name)) { $defs[$fd.Name] = [System.Collections.Generic.List[object]]::new() }
        $defs[$fd.Name].Add(@{ Rel = $rel; Ast = $fd })
    }
}
$defCount = @{}
foreach ($rel in $psFiles) { foreach ($fd in $asts[$rel].FindAll({ param($x) $x -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)) { $defCount[$fd.Name] = 1 + [int]$defCount[$fd.Name] } }
# Aufrufe: benannte Parameter und hoechste Zahl an Positionsargumenten je Funktion; Splatting = alle benannt.
$named = @{}; $maxPos = @{}; $splat = @{}
foreach ($rel in $psFiles) {
    foreach ($c in $asts[$rel].FindAll({ param($x) $x -is [System.Management.Automation.Language.CommandAst] }, $true)) {
        $n = $c.GetCommandName(); if (-not $n -or -not $defs.ContainsKey($n)) { continue }
        if (-not $named.ContainsKey($n)) { $named[$n] = [System.Collections.Generic.HashSet[string]]::new($ci); $maxPos[$n] = 0 }
        $els = @($c.CommandElements | Select-Object -Skip 1); $pos = 0
        for ($j = 0; $j -lt $els.Count; $j++) {
            $e = $els[$j]
            if ($e -is [System.Management.Automation.Language.CommandParameterAst]) {
                [void]$named[$n].Add($e.ParameterName)
                if (-not $e.Argument -and $j + 1 -lt $els.Count -and $els[$j + 1] -isnot [System.Management.Automation.Language.CommandParameterAst]) {
                    # Schalter ohne Wert nehmen keinen; ein Parameter mit Wert verbraucht das naechste Element. Ohne Typwissen:
                    # das naechste Element zaehlt als Wert, das unterschaetzt Positionen (nie ein falscher Fund).
                    $j++
                }
                continue
            }
            if ($e -is [System.Management.Automation.Language.VariableExpressionAst] -and $e.Splatted) { $splat[$n] = $true; continue }
            $pos++
        }
        if ($pos -gt $maxPos[$n]) { $maxPos[$n] = $pos }
    }
}
foreach ($name in ($defs.Keys | Sort-Object)) {
    $d = $defs[$name][0]
    $uses = [int]$words[$name] - [int]$defCount[$name]
    if ($uses -le 0 -and -not $d.Entry) { Fail "$($d.Rel):$($d.Ast.Extent.StartLineNumber)" "(T) Funktion '$name' wird nirgends aufgerufen -- entfernen."; continue }
    if ($splat[$name]) { continue }
    $ps = if ($d.Ast.Body.ParamBlock) { @($d.Ast.Body.ParamBlock.Parameters) } elseif ($d.Ast.Parameters) { @($d.Ast.Parameters) } else { @() }
    for ($k = 0; $k -lt $ps.Count; $k++) {
        $p = $ps[$k]; $pn = $p.Name.VariablePath.UserPath
        $isSwitch = @($p.Attributes | Where-Object { $_.TypeName.Name -eq 'switch' }).Count -gt 0
        if (-not $isSwitch -and -not $p.DefaultValue) { continue }
        $hasN = $named.ContainsKey($name) -and $named[$name].Contains($pn)
        $byPos = (-not $isSwitch) -and $maxPos.ContainsKey($name) -and $maxPos[$name] -gt $k
        if ($hasN -or $byPos -or $dashText.Contains($pn)) { continue }
        Fail "$($d.Rel):$($p.Extent.StartLineNumber)" "(T) Parameter -$pn von '$name' setzt kein Aufruf -- entfernen oder fest einsetzen."
    }
}

if ($fails -eq 0) { Write-Host 'ps_trap_lint: OK' -ForegroundColor Green }
else { Write-Host "ps_trap_lint: $fails Fund(e)" -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
