#Requires -Version 7.6
# Dot-gesourct von scripts/contract_lint.ps1 (nutzt dessen $RepoRoot, $Utf8NoBom, $errors): Pruefungen (47) bis (49).
# Jede stellt nur Namen und Schreibweise im Quelltext fest, nie die Bedeutung: ein anders benanntes Feld mit demselben Inhalt
# oder ein Docker-Aufruf ueber mehrere Zeilen bleibt unsichtbar. Sie ersetzt das "nie" in der CLAUDE.md nicht, sie haelt es bei GitHub an.
# ---------------------------------------------------------------
# (47) Vertrauensgrenze-Schluessel: kein `$fromAI('<key>'`, egal in welchem Knoten eines Workflows, mit
#     package / p_package (Purge-Schluessel, je Binding fest), slug / *_slug oder *_person_id (Person kommt als Name,
#     aufgeloest ueber core.fn_resolve_person; das blanke person_id/chat_id im Werkzeug-Knoten prueft (4), nicht doppelt).
# (48) kein reset_*-Werkzeug: kein Werkzeug-Workflow *.tool_reset_*, kein toolWorkflow-Knoten tool_reset_*/reset_*, kein
#     provides.services-Alias reset_*, und kein Aufruf einer fn_reset_* in einem Werkzeug-Workflow oder postgresTool-Knoten
#     (loescht Daten, nur Owner-Operation). Ein Feld oder eine fn, die nur "reset" im Namen traegt (reset_peak, fn_monitor_reset_unsent), bleibt erlaubt.
# (49) Docker in scripts/: Fortsetzung von (32) fuer scripts/**/*.ps1|sh: ein docker-Aufruf (Befehls-Stellung oder Invoke-*Docker*)
#     mit prune in derselben Zeile, oder mit --all/-a/-aq/-qa zusammen mit einem loeschenden Unterbefehl (rm, rmi, kill, stop, down),
#     trifft fremde Container; Listen mit --all/-a (ps -a, image ls --all) bleiben erlaubt. Kommentare, Text in Strings und git ... --prune zaehlen nicht;
#     die Woerter eines Aufrufs ueber mehrere Zeilen werden nicht zusammengesetzt; ein Loeschen ueber eine Liste aus einer anderen Zeile ($ids = docker ps -a -q, danach
#     ein spaeterer Loesch-Aufruf mit $ids) bleibt unsichtbar. Woerter in einem @(...)-Argument hinter docker zaehlen, anderer String-Text nicht.
#     .sh-Dateien liest der Lexer von (32) (Get-ShellCommandWords), .ps1 eine Zeile.
# Selbst-Asserts je Pruefung am Ende: Treffer und Gegenbeispiele.
# ---------------------------------------------------------------
function Get-AiTrustKeyIssues([string]$Where, [string]$Text) {
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($m in [regex]::Matches($Text, '\$fromAI\(\s*[''"`]([A-Za-z0-9_]+)[''"`]')) {
        $k = $m.Groups[1].Value
        if ($k -in @('package', 'p_package')) {
            $out.Add("VERTRAUENSGRENZE: $Where nimmt '$k' als `$fromAI -- die Paket-Kennung (Purge-Schluessel) steht je Binding fest im Knoten, nie vom Modell.")
        } elseif ($k -match '(^|_)slug$|.+_person_id$') {
            $out.Add("VERTRAUENSGRENZE: $Where nimmt '$k' als `$fromAI -- eine Person kommt als Name und wird in der fn ueber core.fn_resolve_person aufgeloest, nie als Slug oder ID vom Modell.")
        }
    }
    return , $out
}

function Get-ResetToolIssues([string]$Where, [string]$WfName, $Nodes) {
    $out = New-Object System.Collections.Generic.List[string]
    $isTool = ($WfName -match '(^|\.)tool_')
    if ($WfName -match '(^|\.)tool_reset_') { $out.Add("RESET-WERKZEUG: $Where heisst '$WfName' -- reset_* loescht Daten und ist nie ein Agent-Werkzeug (Owner-Operation).") }
    foreach ($n in $Nodes) {
        if ("$($n.type)" -like '*toolWorkflow' -and "$($n.name)" -match '^(tool_)?reset_') { $out.Add("RESET-WERKZEUG: $Where Knoten '$($n.name)' ist ein reset_*-Werkzeug -- loescht Daten, nie fuer den Agenten.") }
        if ("$($n.type)" -match 'postgres' -and ($isTool -or "$($n.type)" -like '*postgresTool')) {
            foreach ($m in [regex]::Matches("$($n.parameters.query)", '\bfn_reset_[a-z0-9_]+')) { $out.Add("RESET-WERKZEUG: $Where Knoten '$($n.name)' ruft $($m.Value) als Werkzeug -- reset_* loescht Daten, nur als Owner-Operation.") }
        }
    }
    return , $out
}

function Get-ResetServiceIssues([string]$Pkg, $Services) {
    $out = New-Object System.Collections.Generic.List[string]
    foreach ($a in @($Services.PSObject.Properties.Name)) {
        if ($a -match '^reset_') { $out.Add("RESET-WERKZEUG: packages/$Pkg/manifest.json provides.services '$a' -- reset_* loescht Daten und ist nie ein Agent-Werkzeug.") }
    }
    return , $out
}

# docker oder Invoke-<x> docker / Invoke-*Docker* in Befehls-Stellung (Zeilenanfang, nach ; & | ( { =, optional hinter &); Text in einem String davor zaehlt nicht.
$script:torDockerCall = '(?:^|[;&|({=])\s*(?:&\s*)?(?:docker(?:\.exe)?(?=[\s@(])|Invoke-\w+\s+[''"]?docker(?:\.exe)?[''"]?(?=[\s@(])|Invoke-\w*Docker\w*(?=[\s@(]))'
# Steht Zeichen $Idx der PowerShell-Zeile in einem "..."- oder '...'-Text (Backtick und doppeltes '' maskieren)?
function Test-TorInString([string]$Line, [int]$Idx) {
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
    if ($Args1 -match '(?<![\w-])(rm|rmi|kill|stop|down)(?![\w-])' -and $Args1 -match '(?<![\w-])(--all|-a|-aq|-qa)(?![\w-])') { return $Matches[1] }
    return $null
}
function Get-ScriptDockerBroadIssues([string]$Rel, [string]$Text) {
    $out = New-Object System.Collections.Generic.List[string]
    if ($Rel -match '\.sh$') {
        foreach ($c in (Get-ShellCommandWords $Text @('docker'))) {
            $b = Get-BroadDockerWord $c.Rest
            if ($b) { $out.Add("DOCKER-SCRIPTS: ${Rel}:$($c.Line) -- docker mit '$b' trifft fremde Container; eigene Objekte einzeln per Name (scripts/dev/docker_cleanup.ps1).") }
        }
        return , $out
    }
    $no = 0
    foreach ($ln in ($Text -split "`r?`n")) {
        $no++
        if ($ln -match '^\s*#') { continue }
        $c = [regex]::Match($ln, $script:torDockerCall)
        if (-not $c.Success -or (Test-TorInString $ln $c.Index)) { continue }
        $b = Get-BroadDockerWord $ln.Substring($c.Index)
        if ($b) { $out.Add("DOCKER-SCRIPTS: ${Rel}:$no -- docker mit '$b' trifft fremde Container; eigene Objekte einzeln per Name (scripts/dev/docker_cleanup.ps1).") }
    }
    return , $out
}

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
foreach ($f in @(git -C $RepoRoot ls-files -- scripts | Where-Object { $_ -match '\.(ps1|sh)$' })) {
    foreach ($i in (Get-ScriptDockerBroadIssues $f ([System.IO.File]::ReadAllText((Join-Path $RepoRoot $f), $Utf8NoBom)))) { $errors.Add($i) }
}

# Selbst-Asserts. `$fromAI(...)`-Text wie im Workflow-JSON (einfache Anfuehrungszeichen).
$torAi = '$fromAI'
foreach ($sa in @(
    @{ n = '769 package als fromAI';         t = "package: $torAi('package', 'x', 'string')";             want = 1 },
    @{ n = '769 fester Paket-Wert';          t = "package: 'finance', other: $torAi('other', 'x', 'string')"; want = 0 },
    @{ n = '769 anderer Schluessel';         t = "$torAi('package_name', 'x', 'string')";                 want = 0 },
    @{ n = '770 p_package als fromAI';       t = "p_package: $torAi('p_package', 'x', 'string')";         want = 1 },
    @{ n = '770 fester p_package-Wert';      t = "p_package: 'core', note: 'nie $torAi(p_package)'";      want = 0 },
    @{ n = '771 Person-Slug als fromAI';     t = "$torAi('owner_person_slug', 'x', 'string')";            want = 1 },
    @{ n = '771 slug';                       t = "$torAi('slug', 'x', 'string')";                         want = 1 },
    @{ n = '771 Personen-ID';                t = "$torAi('beneficiary_person_id', 'x', 'string')";        want = 1 },
    @{ n = '771 Vorname bleibt erlaubt';     t = "$torAi('owner_person', 'first name', 'string', '')";    want = 0 },
    @{ n = '771 person_id gehoert zu (4)';   t = "$torAi('person_id', 'x', 'string')";                    want = 0 })) {
    $got = (Get-AiTrustKeyIssues 'x.json' $sa.t).Count
    if ($got -ne $sa.want) { $errors.Add("VERTRAUENSGRENZE SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 47 ist defekt.") }
}

$torNode = { param($name, $type, $query) [pscustomobject]@{ name = $name; type = $type; parameters = [pscustomobject]@{ query = $query } } }
$torTw = '@n8n/n8n-nodes-langchain.toolWorkflow'; $torPg = 'n8n-nodes-base.postgres'; $torPgTool = 'n8n-nodes-base.postgresTool'
foreach ($sa in @(
    @{ n = '772 Werkzeug-Workflow reset_*';  w = 'agent.tool_reset_data'; nodes = @(); want = 1 },
    @{ n = '772 Werkzeug-Knoten reset_*';    w = 'agent.finance'; nodes = @((& $torNode 'tool_reset_depot' $torTw '')); want = 1 },
    @{ n = '772 fn_reset_ im Werkzeug';      w = 'agent.tool_x'; nodes = @((& $torNode 'Run' $torPg 'SELECT core.fn_reset_user_data($1::jsonb)')); want = 1 },
    @{ n = '772 fn_reset_ im postgresTool';  w = 'agent.finance'; nodes = @((& $torNode 'Tool' $torPgTool 'SELECT core.fn_reset_x($1)')); want = 1 },
    @{ n = '772 nur reset im Namen';         w = 'agent.tool_set_monitor_trigger'; nodes = @((& $torNode 'Write' $torPg 'SELECT agent.fn_monitor_reset_unsent($1)'), (& $torNode 'tool_preset_x' $torTw '')); want = 0 },
    @{ n = '772 Owner-Operation im Cron';    w = 'core.cron_x'; nodes = @((& $torNode 'Run' $torPg 'SELECT core.fn_reset_user_data($1::jsonb)')); want = 0 })) {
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
    @{ n = '778 Text in Ausgabe';            t = "  Write-Host 'nie docker prune oder --all'`n";                  want = 0 })) {
    $got = (Get-ScriptDockerBroadIssues $(if ($sa.r) { $sa.r } else { 'x.ps1' }) $sa.t).Count
    if ($got -ne $sa.want) { $errors.Add("DOCKER-SCRIPTS SELBST-ASSERT '$($sa.n)': erwartet $($sa.want), gefunden $got -- Check 49 ist defekt.") }
}
