#Requires -Version 7.6
# Dot-gesourct von scripts/contract_lint.ps1 nach Check 32 (nutzt dessen $RepoRoot, $Utf8NoBom, $errors, $wfFiles, $workflows, $pkgDir,
# $kernFiles, Read-Manifest, Get-ShellCommandWords): Pruefungen (47) bis (49). Fuer ein Paket im Dienst kern liest (48)
# statt der Workflows die Dateien kern/tools/. (47) nicht: Dort darf ein Feld package heissen, wenn jeder Agent es fest setzt (fixed); das
# prueft provisioning/kern/test/coverage.test.ts je Agent.
# Jede stellt nur Namen und Schreibweise im Quelltext fest, nie die Bedeutung: ein anders benanntes Feld mit demselben Inhalt
# bleibt unsichtbar. Die Regel steht in der CLAUDE.md des Ordners; die Pruefung haelt sie bei GitHub an.
# ---------------------------------------------------------------
# (47) Vertrauensgrenze-Schluessel: kein `$fromAI('<key>'` mit package, p_package, slug, *_slug oder *_person_id in irgendeinem
#     Knoten eines Workflows (auch mit maskierten Anfuehrungszeichen). Das blanke person_id/chat_id im Werkzeug-Knoten prueft (4).
# (48) kein reset_*-Werkzeug: kein Werkzeug-Workflow *.tool_reset_*, kein toolWorkflow-Knoten tool_reset_*/reset_*, kein
#     provides.services-Alias reset_*, kein Aufruf einer fn_reset_* in einem Werkzeug-Workflow oder postgresTool-Knoten.
#     Ein Feld oder eine fn, die nur "reset" im Namen traegt (reset_peak, fn_monitor_reset_unsent), bleibt erlaubt.
# (49) Docker in scripts/: Fortsetzung von (32) fuer scripts/**/*.ps1|sh. Treffer: ein docker-Aufruf (Befehls-Stellung, Invoke-<x> docker,
#     Invoke-*Docker*) mit prune in derselben Zeile, oder mit --all/-a/-aq/-qa zusammen mit rm, rmi, kill, stop oder down.
#     Listen (ps -a, image ls --all) bleiben erlaubt. Der Rest der Zeile zaehlt samt Strings; ein docker-Aufruf in einem Text davor,
#     Kommentarzeilen und git ... --prune zaehlen nicht. Unsichtbar: ein Aufruf ueber mehrere Zeilen, eine Liste aus einer anderen Zeile,
#     docker stop|kill|rm mit ps -q ohne -a, ein docker-Aufruf ueber eine andere Funktion als Invoke-*, und jede Zeile in einem
#     Here-String oder Block-Kommentar (kann auch fehlalarmen). .sh-Dateien liest der Lexer von (32) (Get-ShellCommandWords), .ps1 eine Zeile.
# Selbst-Asserts je Pruefung am Ende: Treffer und Gegenbeispiele.
# ---------------------------------------------------------------
function Get-AiTrustKeyIssues([string]$Where, [string]$Text) {
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($Text, '\$fromAI\(\s*\\?[''"`]([A-Za-z0-9_]+)\\?[''"`]')) {
        $k = $m.Groups[1].Value
        if ($k -in @('package', 'p_package')) {
            $out.Add("VERTRAUENSGRENZE: $Where hat '$k' als `$fromAI (Pruefung 47).")
        } elseif ($k -match '(^|_)slug$|.+_person_id$') {
            $out.Add("VERTRAUENSGRENZE: $Where hat '$k' als `$fromAI (Pruefung 47).")
        }
    }
    return , $out
}

function Get-ResetToolIssues([string]$Where, [string]$WfName, $Nodes) {
    $out = New-Object System.Collections.Generic.List[string]
    $isTool = ($WfName -match '(^|\.)tool_')
    if ($WfName -match '(^|\.)tool_reset_') { $out.Add("RESET-WERKZEUG: $Where heisst '$WfName' (Pruefung 48).") }
    foreach ($n in $Nodes) {
        if ("$($n.type)" -like '*toolWorkflow' -and "$($n.name)" -match '^(tool_)?reset_') { $out.Add("RESET-WERKZEUG: $Where Knoten '$($n.name)' ist ein reset_*-Werkzeug (Pruefung 48).") }
        if ("$($n.type)" -match 'postgres' -and ($isTool -or "$($n.type)" -like '*postgresTool')) {
            foreach ($m in [regex]::Matches("$($n.parameters.query)", '\bfn_reset_[a-z0-9_]+')) { $out.Add("RESET-WERKZEUG: $Where Knoten '$($n.name)' ruft $($m.Value) als Werkzeug (Pruefung 48).") }
        }
    }
    return , $out
}

function Get-ResetServiceIssues([string]$Pkg, $Services) {
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($a in @($Services.PSObject.Properties.Name)) {
        if ($a -match '^reset_') { $out.Add("RESET-WERKZEUG: packages/$Pkg/manifest.json provides.services '$a' (Pruefung 48).") }
    }
    return , $out
}

# docker oder Invoke-<x> docker / Invoke-*Docker* in Befehls-Stellung (Zeilenanfang, nach ; & | ( { =, optional hinter &); Text in einem String davor zaehlt nicht.
$script:gateDockerCall = '(?:^|[;&|({=])\s*(?:&\s*)?(?:docker(?:\.exe)?(?=[\s@(])|Invoke-\w+\s+(?:-FilePath\s+)?[''"]?docker(?:\.exe)?[''"]?(?=[\s@(])|Invoke-\w*Docker\w*(?=[\s@(]))'
# Steht Zeichen $Idx der PowerShell-Zeile in einem "..."- oder '...'-Text (Backtick und doppeltes '' maskieren)?
function Test-GateInString([string]$Line, [int]$Idx) {
    $q = ''
    for ($i = 0; $i -lt $Idx; $i++) {
        $ch = $Line[$i]
        if ($q -eq '"') { if ($ch -eq '`') { $i++ } elseif ($ch -eq '"') { $q = '' } }
        elseif ($q -eq "'") { if ($ch -eq "'") { $q = '' } }
        elseif ($ch -eq '"' -or $ch -eq "'") { $q = [string]$ch }
    }
    return ($q -ne '')
}
function Get-BroadDockerWord([string]$Args1) {
    if ($Args1 -match '(?<![\w-])prune(?![\w-])') { return 'prune' }
    if ($Args1 -match '(?<![\w-])(rm|rmi|kill|stop|down)(?![\w-])') {
        $verb = $Matches[1]
        if ($Args1 -match '(?<![\w-])(--all|-a|-aq|-qa)(?![\w-])') { return "$verb $($Matches[1])" }
    }
    return $null
}
function Get-ScriptDockerBroadIssues([string]$Rel, [string]$Text) {
    $out = New-Object System.Collections.Generic.List[string]
    if ($Rel -match '\.sh$') {
        foreach ($c in (Get-ShellCommandWords $Text @('docker'))) {
            $b = Get-BroadDockerWord $c.Rest
            if ($b) { $out.Add("DOCKER-SCRIPTS: ${Rel}:$($c.Line) -- docker mit '$b' (Pruefung 49).") }
        }
        return , $out
    }
    $no = 0
    foreach ($ln in ($Text -split "`r?`n")) {
        $no++
        if ($ln -match '^\s*#') { continue }
        $c = $null
        foreach ($cand in [regex]::Matches($ln, $script:gateDockerCall)) { if (-not (Test-GateInString $ln $cand.Index)) { $c = $cand; break } }
        if ($null -eq $c) { continue }
        $b = Get-BroadDockerWord $ln.Substring($c.Index)
        if ($b) { $out.Add("DOCKER-SCRIPTS: ${Rel}:$no -- docker mit '$b' (Pruefung 49).") }
    }
    return , $out
}

# (48) im Dienst kern: eine Werkzeug-Datei zaehlt wie ein Werkzeug-Workflow, ihr Text wie dessen Abfrage.
function Get-KernResetIssues($Source) {
    if ($Source.Rel -cnotlike '*/kern/tools/*') { return }
    foreach ($i in (Get-ResetToolIssues $Source.Rel "agent.tool_$($Source.Name)" @([pscustomobject]@{ name = $Source.Name; type = 'postgres'; parameters = [pscustomobject]@{ query = $Source.Text } }))) { $i }
}
foreach ($s in $kernFiles) { foreach ($i in (Get-KernResetIssues $s)) { $errors.Add($i) } }
foreach ($f in $wfFiles) {
    foreach ($i in (Get-AiTrustKeyIssues "packages/*/workflows/$($f.Name)" ([System.IO.File]::ReadAllText($f.FullName, $Utf8NoBom)))) { $errors.Add($i) }
}
foreach ($id in $workflows.Keys) {
    foreach ($i in (Get-ResetToolIssues "packages/*/workflows/$($workflows[$id].File)" "$($workflows[$id].Name)" @($workflows[$id].Json.nodes))) { $errors.Add($i) }
}
foreach ($pdir in (Get-ChildItem $pkgDir -Directory -ErrorAction SilentlyContinue)) {
    $mf = Read-Manifest $pdir.Name
    if ($null -ne $mf -and $mf.provides -and $mf.provides.services) {
        foreach ($i in (Get-ResetServiceIssues $pdir.Name $mf.provides.services)) { $errors.Add($i) }
    }
}
foreach ($f in @(git -C $RepoRoot ls-files -- scripts | Where-Object { $_ -match '\.(ps1|sh)$' -and (Test-Path -LiteralPath (Join-Path $RepoRoot $_)) })) {
    foreach ($i in (Get-ScriptDockerBroadIssues $f ([System.IO.File]::ReadAllText((Join-Path $RepoRoot $f), $Utf8NoBom)))) { $errors.Add($i) }
}

# Selbst-Asserts. `$fromAI(...)`-Text wie im Workflow-JSON (einfache Anfuehrungszeichen).
$gateAi = '$fromAI'
foreach ($sa in @(
    @{ n = '769 package als fromAI';         t = "package: $gateAi('package', 'x', 'string')";             want = 1 },
    @{ n = '769 fester Paket-Wert';          t = "package: 'finance', other: $gateAi('other', 'x', 'string')"; want = 0 },
    @{ n = '769 anderer Schluessel';         t = "$gateAi('package_name', 'x', 'string')";                 want = 0 },
    @{ n = '770 p_package als fromAI';       t = "p_package: $gateAi('p_package', 'x', 'string')";         want = 1 },
    @{ n = '770 fester p_package-Wert';      t = "p_package: 'core', note: 'nie $gateAi(p_package)'";      want = 0 },
    @{ n = '771 Person-Slug als fromAI';     t = "$gateAi('owner_person_slug', 'x', 'string')";            want = 1 },
    @{ n = '771 slug';                       t = "$gateAi('slug', 'x', 'string')";                         want = 1 },
    @{ n = '771 Personen-ID';                t = "$gateAi('beneficiary_person_id', 'x', 'string')";        want = 1 },
    @{ n = '771 Vorname bleibt erlaubt';     t = "$gateAi('owner_person', 'first name', 'string', '')";    want = 0 },
    @{ n = '769 Schluessel im JSON-Text mit \"';  t = '$fromAI(\"package\", \"x\")';             want = 1 },
    @{ n = '771 person_id gehoert zu (4)';   t = "$gateAi('person_id', 'x', 'string')";                    want = 0 })) {
    $got = (Get-AiTrustKeyIssues 'x.json' $sa.t).Count
    if ($got -ne $sa.want) { $errors.Add("VERTRAUENSGRENZE SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 47 ist defekt.") }
}

foreach ($sa in @(
    @{ n = 'Werkzeug reset_*';      name = 'reset_x';  t = 'defineWriteTool({})';                              want = 1 },
    @{ n = 'fn_reset_ im Werkzeug'; name = 'set_x';    t = "write: { fn: 'core.fn_reset_user_data' }";         want = 1 },
    @{ n = 'nur reset im Namen';    name = 'preset_x'; t = "reset_peak: 1, fn: 'agent.fn_monitor_reset_unsent'"; want = 0 })) {
    $got = @(Get-KernResetIssues @{ Rel = "packages/zz/kern/tools/$($sa.name).ts"; Name = $sa.name; Text = $sa.t }).Count
    if ($got -ne $sa.want) { $errors.Add("DIENST-KERN SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 48 ist fuer kern/ defekt.") }
}

$gateNode = { param($name, $type, $query) [pscustomobject]@{ name = $name; type = $type; parameters = [pscustomobject]@{ query = $query } } }
$gateTw = '@n8n/n8n-nodes-langchain.toolWorkflow'; $gatePg = 'n8n-nodes-base.postgres'; $gatePgTool = 'n8n-nodes-base.postgresTool'
foreach ($sa in @(
    @{ n = '772 Werkzeug-Workflow reset_*';  w = 'agent.tool_reset_data'; nodes = @(); want = 1 },
    @{ n = '772 Werkzeug-Knoten reset_*';    w = 'agent.finance'; nodes = @((& $gateNode 'tool_reset_depot' $gateTw '')); want = 1 },
    @{ n = '772 fn_reset_ im Werkzeug';      w = 'agent.tool_x'; nodes = @((& $gateNode 'Run' $gatePg 'SELECT core.fn_reset_user_data($1::jsonb)')); want = 1 },
    @{ n = '772 fn_reset_ im postgresTool';  w = 'agent.finance'; nodes = @((& $gateNode 'Tool' $gatePgTool 'SELECT core.fn_reset_x($1)')); want = 1 },
    @{ n = '772 nur reset im Namen';         w = 'agent.tool_set_monitor_trigger'; nodes = @((& $gateNode 'Write' $gatePg 'SELECT agent.fn_monitor_reset_unsent($1)'), (& $gateNode 'tool_preset_x' $gateTw '')); want = 0 },
    @{ n = '772 Owner-Operation im Cron';    w = 'core.cron_x'; nodes = @((& $gateNode 'Run' $gatePg 'SELECT core.fn_reset_user_data($1::jsonb)')); want = 0 })) {
    $got = (Get-ResetToolIssues 'x' $sa.w $sa.nodes).Count
    if ($got -ne $sa.want) { $errors.Add("RESET-WERKZEUG SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 48 ist defekt.") }
}
foreach ($sa in @(
    @{ n = '772 Service-Alias reset_*';      s = '{"reset_all":{"workflow":"w"}}'; want = 1 },
    @{ n = '772 Service-Alias set_*';        s = '{"set_all":{"workflow":"w"},"preset":{"workflow":"w"}}'; want = 0 })) {
    $got = (Get-ResetServiceIssues 'zz' ($sa.s | ConvertFrom-Json)).Count
    if ($got -ne $sa.want) { $errors.Add("RESET-WERKZEUG SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 48 ist defekt.") }
}

foreach ($sa in @(
    @{ n = '778 system prune';               t = "  docker system prune -f`n";                                  want = 1 },
    @{ n = '778 Invoke-Native prune';        t = "  Invoke-Native docker @('system', 'prune', '-f') | Out-Null`n"; want = 1 },
    @{ n = '778 Invoke-Docker rmi --all';    t = "  [void](Invoke-Docker @('rmi', '--all'))`n";                   want = 1 },
    @{ n = '778 kill ueber ps -aq';          t = "  docker kill `$(docker ps -aq)`n";                              want = 1 },
    @{ n = '778 Liste mit --all bleibt';     t = "  [void](Invoke-Docker @('image', 'ls', '--all'))`n";          want = 0 },
    @{ n = '778 hinter Befehl';              t = "  `$r = & docker volume prune --force`n";                       want = 1 },
    @{ n = '778 Befehlswort in Quotes';      t = "  Invoke-Native 'docker' @('image', 'prune')`n";                   want = 1 },
    @{ n = '778 sh prune';                   r = 'x.sh'; t = "  docker system prune -f`n";            want = 1 },
    @{ n = '778 sh Kommentar und Heredoc';   r = 'x.sh'; t = "  # docker prune`ncat <<'T'`ndocker system prune`nT`n"; want = 0 },
    @{ n = '778 rm -fv bleibt';              t = "  Invoke-Native docker @('rm', '-fv', `$c) | Out-Null`n";        want = 0 },
    @{ n = '778 docker ps -a bleibt';        t = "  `$l = docker ps -a --format '{{.Names}}'`n";                   want = 0 },
    @{ n = '778 git worktree prune';         t = "  git -C `$d worktree prune`n  git fetch --prune origin`n";      want = 0 },
    @{ n = '778 Kommentar';                  t = "  # nie docker system prune`n";                                 want = 0 },
    @{ n = '778 Text im String';             t = "  `$t = `"  docker system prune -f`"`n";                         want = 0 },
    @{ n = '778 Aufruf als String-Text';    t = "  `$t = `"Invoke-Native docker @('system', 'prune')`"`n";    want = 0 },
    @{ n = '778 echter Aufruf nach String';  t = "  Write-Host `"x; docker ps`"; docker system prune`n";              want = 1 },
    @{ n = '778 Backtick im String';         t = "  Write-Host `"a ```" ; docker system prune`"`n";                  want = 0 },
    @{ n = '778 doppeltes Apostroph';        t = "  `$t = 'it''s'; docker system prune`n";                         want = 1 },
    @{ n = '778 Trenner im String';         t = "  Write-Host `"a; docker system prune`"`n";                         want = 0 },
    @{ n = '778 -FilePath docker';          t = "  Invoke-NativeStdinBytes -FilePath docker -ArgumentList @('system', 'prune')`n"; want = 1 },
    @{ n = '778 Text in Ausgabe';            t = "  Write-Host 'nie docker prune oder --all'`n";                  want = 0 })) {
    $got = (Get-ScriptDockerBroadIssues $(if ($sa.r) { $sa.r } else { 'x.ps1' }) $sa.t).Count
    if ($got -ne $sa.want) { $errors.Add("DOCKER-SCRIPTS SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 49 ist defekt.") }
}
