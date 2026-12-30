#Requires -Version 7.6
# size_lint.ps1 -- Obergrenzen fuer das, was ein Modell am Stueck lesen muss: Dateigroessen, Werkzeug-Last je Agent und Laenge der
# Sticky-Notes; dazu die Zahl der Werkzeug- und Regel-Dateien (hartes Gate).
# Den Code lesen KI-Modelle: eine Datei mit 2000 Zeilen kostet bei jedem Oeffnen Kontext, ein Agent mit 60 Werkzeugen bei jedem
# Aufruf. Regeln und Bestand stehen in scripts/build/size_budget.json:
#   rules   je Dateigruppe die Grenzen lines, bytes, line_chars (laengste Zeile). include/exclude sind Regex auf den Repo-Pfad
#           mit '/'; fuer eine Datei gilt die erste passende Regel. Eine neue Datei bleibt unter den Grenzen. _hint ersetzt in den
#           Meldungen (1) und (2) den Rat "teilen oder kuerzen" (mit _: ratchet_guard zaehlt den Text nicht als Grenze).
#   files   Bestand ueber einer Grenze: je Datei die Decke jeder ueberschrittenen Groesse.
#   agents  je Agent-Knoten der gebauten Workflows (packages/*/workflows, Schluessel "<workflow> / <knoten>") die Decken tools
#           (Knoten am ai_tool-Eingang), description_chars (Summe der Werkzeug-Beschreibungen) und longest_description. Zieht ein Paket
#           in den Dienst kern um, bleibt der Eintrag unter seinem Schluessel: Der Agent hat dann keinen Workflow mehr, Wert gegen
#           Decke prueft provisioning/kern/test/coverage.test.ts, hier nur, dass es ihn gibt.
#   sticky_chars  Grenze fuer den Text einer Sticky-Note; stickies = Bestand darueber ("<workflow> / <sticky>", Decke chars).
#   max_files_<bereich>  Hoechstzahl der Dateien je Bereich ($Areas); Tests zaehlen mit. Produkt-Ordner ($ProductDirs), Doku-Seite und
#           Versions-Texte sind frei. Sie sinkt nur: Fuer eine neue Datei faellt eine alte weg.
# Rot:
#   (1) Datei oder Sticky-Note ueber einer Grenze ohne Decke; Agent ohne Eintrag;
#   (2) Wert ueber seiner Decke (die Datei, der Agent oder die Sticky-Note ist gewachsen);
#   (3) Decke ohne Anlass: Wert unter der Grenze, Datei fehlt oder passt auf keine Regel, Agent oder Sticky-Note fehlt, Eintrag
#       doppelt oder leer;
#   (4) Decke mehr als headroom_pct ueber dem Wert (tools: jede Abweichung) -> Decke senken;
#   (5) Regel ohne id, include oder Grenze;
#   (6) mehr oder weniger Dateien in einem Bereich als seine Hoechstzahl, ein Bereich ohne Hoechstzahl, ein unbekannter Ordner
#       oberster Ebene.
# Die Decken sinken nur. Eine Decke anzuheben oder einen Eintrag neu anzulegen ist eine Entscheidung des Owners, kein Ausweg aus
# (1) und (2). Je Eintrag darf `_reason` die Entscheidung begruenden.
# Gemessen wird nach Umwandlung von CRLF in LF (gleiche Zahlen unter Windows und Linux); bytes = UTF-8 ohne BOM.
# Aufruf: .\scripts\size_lint.ps1 [-Update] [-Root <Baum>]
#   -Update    schreibt size_budget.json neu und senkt dabei nur: zu hohe Decken sinken auf den gemessenen Wert, Eintraege ohne Anlass
#              entfallen (die eines Agenten im Dienst kern bleiben), eine Hoechstzahl sinkt auf die Zahl der Dateien, ein fehlender
#              Agent kommt dazu (size_lint verlangt ihn). Liegt ein Wert ueber seiner Decke oder ueber einer Grenze ohne Decke,
#              bleibt der Eintrag, wie er ist, und der Lauf endet rot, auch nach dem Zusammenfuehren von Zweigen: Datei teilen
#              oder verdichten; anheben nur mit dem Ja des Owners, die Anhebung erscheint in der Anfrage bei GitHub (rule-changes).
#              Loest auch Konfliktmarken in size_budget.json selbst, solange sie nur Bestands-Eintraege betreffen: je Eintrag gilt die
#              niedrigere Decke, die Begruendungen beider Seiten bleiben. Vorher alle anderen Konflikte loesen und die Workflows bauen.
#   -Root      prueft einen anderen Baum und nimmt dort alle Dateien statt der git-getrackten (nur scripts/dev/size_lint_test.ps1).
# Exit-Code = Anzahl Fehler. Kein LLM, kein Netz, kein Docker.
param([switch]$Update, [string]$Root)
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'
$u8 = New-Object System.Text.UTF8Encoding($false)
$Ordinal = [System.StringComparison]::Ordinal
$fails = 0
function Fail($m) { Write-Host "  [FAIL] $m" -ForegroundColor Red; $script:fails++ }
# @{} vergleicht Schluessel ohne Gross-/Kleinschreibung; Pfade unterscheiden sie unter Linux.
function New-OrdinalMap { return , (New-Object 'System.Collections.Generic.Dictionary[string,object]' ([System.StringComparer]::Ordinal)) }

if ($Root) {
    $Root = (Resolve-Path $Root).Path
    $relFiles = @(Get-ChildItem $Root -Recurse -File | ForEach-Object { $_.FullName.Substring($Root.Length).TrimStart('\', '/').Replace('\', '/') })
} else {
    $Root = (Resolve-Path (git -C $PSScriptRoot rev-parse --show-toplevel)).Path
    $relFiles = @(git -C $Root -c core.quotepath=off ls-files)
    if ($LASTEXITCODE -ne 0) { Write-Host "  [FAIL] size_lint: git ls-files nicht lesbar (Exit $LASTEXITCODE); ohne Dateiliste keine Pruefung." -ForegroundColor Red; exit 1 }
}

# Bereiche mit Hoechstzahl: Feld max_files_<name> -> Muster auf den Repo-Pfad.
$Areas = [ordered]@{ scripts = '^scripts/'; claude = '^\.claude/'; config = '^config/'; github = '^\.github/'; docs = '^docs/(?!site/|releases/)'; root = '^[^/]+$' }
$ProductDirs = @('packages', 'provisioning', 'tests', 'docs')
$present = @($relFiles | Where-Object { Test-Path -LiteralPath (Join-Path $Root $_) -PathType Leaf })   # getrackt, im Arbeitsbaum geloescht zaehlt nicht
$areaCount = @{}
foreach ($a in $Areas.Keys) { $areaCount[$a] = @($present -match $Areas[$a]).Count }

. (Join-Path $PSScriptRoot 'lib\ordinal.ps1')   # Sort-Ordinal: gleiche Reihenfolge der Meldungen und der Datei auf jedem Rechner
$FileDims  = @('lines', 'bytes', 'line_chars')
$AgentDims = @('tools', 'description_chars', 'longest_description')

function Measure-TextFile([string]$Path) {
    $text = [System.IO.File]::ReadAllText($Path, $u8).Replace("`r`n", "`n")
    $lines = 0; $longest = 0
    if ($text.Length -gt 0) {
        $parts = $text.Split([char]10)
        $lines = $parts.Length
        if ($text.EndsWith("`n", $Ordinal)) { $lines-- }
        foreach ($p in $parts) { if ($p.Length -gt $longest) { $longest = $p.Length } }
    }
    $conflicted = ($text -cmatch '(?m)^<<<<<<< ') -and ($text -cmatch '(?m)^>>>>>>> ')
    return @{ lines = $lines; bytes = $u8.GetByteCount($text); line_chars = $longest; conflicted = $conflicted }
}

# Aus den gebauten Workflows: Werkzeug-Last je Agent-Knoten (was das Modell bei jedem Aufruf dieses Agenten mitliest) und die
# Textlaenge jeder Sticky-Note.
$loads = New-OrdinalMap
$stickies = New-OrdinalMap
$kernAgents = New-Object System.Collections.Generic.List[string]   # 'agent.<name>' der Pakete im Dienst kern
function Test-KernAgent([string]$Key) { return $kernAgents.Contains(($Key -split ' / ')[0]) }
function Read-BuiltWorkflows {
    $pkgRoot = Join-Path $Root 'packages'
    # Der Verteiler hat keine Datei unter kern/agents: router.ts baut ihn aus den Manifesten.
    if (Test-Path ([System.IO.Path]::Combine($Root, 'provisioning', 'kern', 'src', 'ingress', 'router.ts'))) { $kernAgents.Add('agent.orchestrator.main_route') }
    if (-not (Test-Path $pkgRoot)) { return }
    foreach ($pkg in (Get-ChildItem $pkgRoot -Directory)) {
        $mf = Join-Path $pkg.FullName 'manifest.json'
        if ((Test-Path $mf) -and ([System.IO.File]::ReadAllText($mf, $u8) | ConvertFrom-Json).runtime -ceq 'kern') {
            foreach ($f in (Get-ChildItem (Join-Path $pkg.FullName 'kern\agents\*.ts') -File)) { $kernAgents.Add("agent.$($f.BaseName)") }
        }
        $wfDir = Join-Path $pkg.FullName 'workflows'
        if (-not (Test-Path $wfDir)) { continue }
        foreach ($f in (Get-ChildItem $wfDir -Filter '*.json' -File)) {
            $text = [System.IO.File]::ReadAllText($f.FullName, $u8)
            if ($text -cmatch '(?m)^<<<<<<< ') { Write-Host "  [FAIL] Konfliktmarken in packages/$($pkg.Name)/workflows/$($f.Name) -- Quellen loesen, dann scripts/build/build.ps1" -ForegroundColor Red; exit 1 }
            $wf = $text | ConvertFrom-Json
            $byName = New-OrdinalMap
            foreach ($n in $wf.nodes) {
                $byName[[string]$n.name] = $n
                if ($n.type -ceq 'n8n-nodes-base.stickyNote') { $stickies["$($wf.name) / $($n.name)"] = ("$($n.parameters.content)").Length }
            }
            foreach ($agent in @($wf.nodes | Where-Object { $_.type -ceq '@n8n/n8n-nodes-langchain.agent' })) {
                $tools = 0; $sum = 0; $longest = 0
                foreach ($src in $wf.connections.PSObject.Properties) {
                    $wired = $false
                    foreach ($group in @($src.Value.ai_tool)) { foreach ($c in @($group)) { if ($c -and [string]::Equals([string]$c.node, [string]$agent.name, $Ordinal)) { $wired = $true } } }
                    if (-not $wired) { continue }
                    $tools++
                    $p = $byName[$src.Name].parameters
                    $len = ("$($p.description)").Length + ("$($p.toolDescription)").Length
                    $sum += $len
                    if ($len -gt $longest) { $longest = $len }
                }
                $loads["$($wf.name) / $($agent.name)"] = @{ tools = $tools; description_chars = $sum; longest_description = $longest }
            }
        }
    }
}

$budgetPath = [System.IO.Path]::Combine($Root, 'scripts', 'build', 'size_budget.json')
if (-not (Test-Path -LiteralPath $budgetPath -PathType Leaf)) { Write-Host '  [FAIL] scripts/build/size_budget.json fehlt' -ForegroundColor Red; exit 1 }
# Konfliktmarken -> beide Seiten hintereinander (der diff3-Basisblock entfaellt) und die Kommas der Eintragszeilen neu setzen. Nur fuer
# Bestands-Eintraege: Bei Regeln oder Kopf-Feldern kann der Messwert nicht entscheiden, welche Seite gilt ($null).
function Merge-ConflictedBudget([string]$Text) {
    $lines = New-Object System.Collections.Generic.List[string]
    $side = ''
    foreach ($line in $Text.Replace("`r`n", "`n").Split([char]10)) {
        if ($line -cmatch '^<<<<<<<( |$)') { $side = 'ours'; continue }
        if ($side -and $line -cmatch '^\|\|\|\|\|\|\|( |$)') { $side = 'base'; continue }
        if ($side -and $line -ceq '=======') { $side = 'theirs'; continue }
        if ($side -and $line -cmatch '^>>>>>>>( |$)') { $side = ''; continue }
        if ($side -and $line.Trim() -and $line -cnotmatch '^\s*\{\s*"(path|agent|sticky)":.*\}\s*,?\s*$') { return $null }
        if ($side -ne 'base') { $lines.Add($line) }
    }
    $prev = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -cmatch '^\s*\]') { $prev = -1; continue }
        if ($lines[$i] -cnotmatch '^\s*\{.*\}\s*,?\s*$') { continue }
        $lines[$i] = $lines[$i].TrimEnd().TrimEnd(',')
        if ($prev -ge 0) { $lines[$prev] += ',' }
        $prev = $i
    }
    return $lines -join "`n"
}
$budgetText = [System.IO.File]::ReadAllText($budgetPath, $u8)
if ($budgetText -cmatch '(?m)^<<<<<<<( |\r?$)') {
    if (-not $Update) { Write-Host '  [FAIL] scripts/build/size_budget.json enthaelt Konfliktmarken -- nach den uebrigen Konflikten: .\scripts\size_lint.ps1 -Update' -ForegroundColor Red; exit 1 }
    $budgetText = Merge-ConflictedBudget $budgetText
    if ($null -eq $budgetText) { Write-Host '  [FAIL] scripts/build/size_budget.json: Konfliktmarken ausserhalb der Bestands-Eintraege (Regeln, Kopf) -- von Hand loesen' -ForegroundColor Red; exit 1 }
}
$budget = $budgetText | ConvertFrom-Json
$headroom = if ($budget.PSObject.Properties['headroom_pct']) { [int]$budget.headroom_pct } else { 0 }
$stickyLimit = if ($budget.PSObject.Properties['sticky_chars']) { [int]$budget.sticky_chars } else { 0 }   # 0 = Sticky-Notes ohne Grenze
function Get-MaxCap([int]$Value) { return [int][math]::Floor($Value * (100 + $headroom) / 100) }

$rules = @(foreach ($r in @($budget.rules | Where-Object { $_ })) {
    $limits = @{}
    foreach ($d in $FileDims) { if ($r.PSObject.Properties[$d]) { $limits[$d] = [int]$r.$d } }
    if (-not $r.id -or -not $r.include -or $limits.Count -eq 0) { Fail "rules: Regel '$($r.id)' braucht id, include und mindestens eine Grenze (lines|bytes|line_chars)"; continue }
    [pscustomobject]@{ Id = [string]$r.id; Include = [regex][string]$r.include; Exclude = $(if ($r.exclude) { [regex][string]$r.exclude }); Limits = $limits; Hint = [string]$r._hint }
})

$measured = New-OrdinalMap
foreach ($rel in $relFiles) {
    $rule = $null
    foreach ($r in $rules) { if ($r.Include.IsMatch($rel) -and -not ($r.Exclude -and $r.Exclude.IsMatch($rel))) { $rule = $r; break } }
    if (-not $rule) { continue }
    $full = Join-Path $Root $rel
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }   # getrackt, im Arbeitsbaum geloescht
    $m = Measure-TextFile $full
    $m.Rule = $rule
    $measured[$rel] = $m
}
Read-BuiltWorkflows
$longStickies = @(Sort-Ordinal @($stickies.Keys | Where-Object { $stickyLimit -gt 0 -and $stickies[$_] -gt $stickyLimit }))

if ($Update) {
    $unresolved = @(Sort-Ordinal @($measured.Keys | Where-Object { $measured[$_].conflicted }))
    if ($unresolved.Count -gt 0) { Write-Host "  [FAIL] Konfliktmarken in $($unresolved -join ', ') -- erst diese Konflikte loesen, sonst zaehlen beide Seiten" -ForegroundColor Red; exit 1 }
    # Eine gueltige Decke bleibt stehen (Wert <= Decke <= Wert + headroom_pct), eine zu hohe sinkt auf den Wert. Was nur ein Anheben
    # oder ein neuer Eintrag loesen wuerde, kommt in $over und nicht in die Datei. Geschrieben wird die ganze Datei, ein Eintrag je Zeile.
    $over = New-Object System.Collections.Generic.List[string]
    function Get-KeptCap($Entry, [string]$Dim, [int]$Value, [int]$MaxCap, [string]$Name, [switch]$MayCreate) {
        if (-not ($Entry -and $Entry.PSObject.Properties[$Dim])) {
            if ($MayCreate) { return $Value }
            $over.Add("${Name}: $Dim = $Value ueber der Grenze, keine Decke"); return $null
        }
        $cap = [int]$Entry.$Dim
        if ($Value -gt $cap) { $over.Add("${Name}: $Dim = $Value ueber der Decke $cap"); return $cap }
        if ($cap -gt $MaxCap) { return $Value }
        return $cap
    }
    # Leerzeile zwischen den Eintraegen: git meldet Aenderungen an benachbarten Zeilen zweier Zweige als Konflikt.
    # Eigener Schreiber statt ConvertTo-Json: ein Eintrag je Zeile und feste Schluesselreihenfolge (pwsh ordnet Hashtables je Prozess
    # zufaellig).
    function ConvertTo-JsonValue($Value) {
        if ($Value -is [bool]) { return "$Value".ToLowerInvariant() }
        if ($Value -isnot [string]) { return [string]$Value }
        return '"' + $Value.Replace('\', '\\').Replace('"', '\"').Replace("`r", '\r').Replace("`n", '\n').Replace("`t", '\t') + '"'
    }
    function ConvertTo-JsonRow($Row) {
        return '    { ' + (@($Row.Keys | ForEach-Object { '"' + $_ + '": ' + (ConvertTo-JsonValue $Row[$_]) }) -join ', ') + ' }'
    }
    # Steht ein Schluessel zweimal da (zwei Seiten eines Konflikts), gilt je Groesse die niedrigere Decke; eine Groesse, die nur eine
    # Seite nennt, bleibt.
    function Add-OldEntry($Map, [string]$Key, $Entry) {
        if (-not $Map.ContainsKey($Key)) { $Map[$Key] = $Entry; return }
        $merged = [ordered]@{}
        foreach ($e in @($Map[$Key], $Entry)) {
            foreach ($d in ($FileDims + $AgentDims + 'chars')) {
                if ($e.PSObject.Properties[$d] -and (-not $merged.Contains($d) -or [int]$e.$d -lt $merged[$d])) { $merged[$d] = [int]$e.$d }
            }
        }
        # Begruendungen wachsen mit ' + ': jeden Teil einmal behalten, sonst verdoppelt sich der gemeinsame Anfang je Merge.
        $parts = New-Object System.Collections.Generic.List[string]
        foreach ($p in @(("$($Map[$Key]._reason)" -split ' \+ ') + ("$($Entry._reason)" -split ' \+ '))) { if ($p -and -not $parts.Contains($p)) { $parts.Add($p) } }
        $merged['_reason'] = $parts -join ' + '
        $Map[$Key] = [pscustomobject]$merged
    }
    function Add-Reason($Row, $Entry) { if ($Entry -and $Entry._reason) { $Row['_reason'] = [string]$Entry._reason } }
    $old = @{ files = (New-OrdinalMap); agents = (New-OrdinalMap); stickies = (New-OrdinalMap) }
    foreach ($e in @($budget.files | Where-Object { $_ }))    { Add-OldEntry $old.files ([string]$e.path) $e }
    foreach ($e in @($budget.agents | Where-Object { $_ }))   { Add-OldEntry $old.agents ([string]$e.agent) $e }
    foreach ($e in @($budget.stickies | Where-Object { $_ })) { Add-OldEntry $old.stickies ([string]$e.sticky) $e }
    $ruleRows = @(foreach ($r in @($budget.rules | Where-Object { $_ })) { $row = [ordered]@{}; foreach ($p in $r.PSObject.Properties) { $row[$p.Name] = $p.Value }; ConvertTo-JsonRow $row })
    $fileRows = @(foreach ($rel in (Sort-Ordinal @($measured.Keys))) {
        $m = $measured[$rel]; $row = [ordered]@{ path = $rel }
        foreach ($d in $FileDims) {
            if (-not ($m.Rule.Limits.ContainsKey($d) -and $m[$d] -gt $m.Rule.Limits[$d])) { continue }
            $cap = Get-KeptCap $old.files[$rel] $d $m[$d] (Get-MaxCap $m[$d]) $rel
            if ($null -ne $cap) { $row[$d] = $cap }
        }
        if ($row.Count -gt 1) { Add-Reason $row $old.files[$rel]; ConvertTo-JsonRow $row }
    })
    $inKern = @($old.agents.Keys | Where-Object { -not $loads.ContainsKey($_) -and (Test-KernAgent $_) })
    $agentRows = @(foreach ($k in (Sort-Ordinal (@($loads.Keys) + $inKern))) {
        $row = [ordered]@{ agent = $k }
        if ($inKern -ccontains $k) { foreach ($d in $AgentDims) { if ($old.agents[$k].PSObject.Properties[$d]) { $row[$d] = $old.agents[$k].$d } } }
        else { foreach ($d in $AgentDims) { $v = $loads[$k][$d]; $row[$d] = Get-KeptCap $old.agents[$k] $d $v $(if ($d -eq 'tools') { $v } else { Get-MaxCap $v }) $k -MayCreate } }
        Add-Reason $row $old.agents[$k]
        ConvertTo-JsonRow $row
    })
    $stickyRows = @(foreach ($k in $longStickies) {
        $cap = Get-KeptCap $old.stickies[$k] 'chars' $stickies[$k] (Get-MaxCap $stickies[$k]) $k
        if ($null -eq $cap) { continue }
        $row = [ordered]@{ sticky = $k; chars = $cap }
        Add-Reason $row $old.stickies[$k]
        ConvertTo-JsonRow $row
    })
    $out = New-Object System.Collections.Generic.List[string]
    $out.Add('{')
    foreach ($p in $budget.PSObject.Properties) {
        if ($p.Name -in 'rules', 'files', 'agents', 'stickies') { continue }
        $value = $p.Value
        if ($p.Name -cmatch '^max_files_(\w+)$' -and $areaCount.ContainsKey($Matches[1])) {
            $count = $areaCount[$Matches[1]]
            if ($count -gt [int]$value) { $over.Add("$($Matches[1]): $count Datei(en), Hoechstzahl $value") } else { $value = $count }
        }
        $out.Add('  "' + $p.Name + '": ' + (ConvertTo-JsonValue $value) + ',')
    }
    $sections = [ordered]@{ rules = $ruleRows; files = $fileRows; agents = $agentRows; stickies = $stickyRows }
    $names = @($sections.Keys)
    for ($i = 0; $i -lt $names.Count; $i++) {
        $rows = @($sections[$names[$i]]); $tail = if ($i -lt $names.Count - 1) { ',' } else { '' }
        if ($rows.Count -eq 0) { $out.Add('  "' + $names[$i] + '": []' + $tail); continue }
        $out.Add('  "' + $names[$i] + '": [')
        # Leerzeile zwischen den Eintraegen: git meldet Aenderungen an benachbarten Zeilen zweier Zweige als Konflikt.
        $out.Add($rows -join ",`n`n")
        $out.Add('  ]' + $tail)
    }
    $out.Add('}')
    [System.IO.File]::WriteAllText($budgetPath, (($out -join "`n") + "`n"), $u8)
    Write-Host "size_lint -Update: scripts/build/size_budget.json neu geschrieben ($($fileRows.Count) Datei(en), $($agentRows.Count) Agent(en), $($stickyRows.Count) Sticky-Note(s)); Aenderungen mit git diff pruefen." -ForegroundColor Yellow
    if ($over.Count -gt 0) {
        foreach ($o in $over) { Write-Host "  [FAIL] $o" -ForegroundColor Red }
        Write-Host '  -Update hebt keine Decke an und legt keine an: Datei teilen oder verdichten; anheben nur mit dem Ja des Owners, die Anhebung erscheint in der Anfrage bei GitHub (rule-changes).' -ForegroundColor Red
        exit 1
    }
    exit 0
}

# --- Zahl der Dateien ---
# Mit -Root nur, wenn der Wegwerf-Baum Hoechstzahlen nennt; im echten Repo sind sie Pflicht.
if (-not $PSBoundParameters.ContainsKey('Root') -or @($budget.PSObject.Properties.Name -like 'max_files_*').Count) {
    foreach ($a in $Areas.Keys) {
        $field = $budget.PSObject.Properties["max_files_$a"]
        if (-not $field) { Fail "max_files_$a fehlt in size_budget.json -- heute $($areaCount[$a]) Datei(en)"; continue }
        $max = [int]$field.Value; $count = $areaCount[$a]
        if ($count -gt $max) { Fail "${a}: $count Datei(en), Hoechstzahl $max -- den Text oder Code in eine vorhandene Datei schreiben oder eine alte Datei ersetzen; anheben nur mit dem Ja des Owners bei GitHub" }
        elseif ($count -lt $max) { Fail "max_files_${a}: $max, es sind nur noch $count -- senken mit .\scripts\size_lint.ps1 -Update" }
    }
    $known = @($ProductDirs) + @('scripts', '.claude', 'config', '.github')
    foreach ($dir in (Sort-Ordinal @($present | Where-Object { $_.Contains('/') } | ForEach-Object { $_.Split('/')[0] } | Select-Object -Unique))) {
        if ($known -cnotcontains $dir) { Fail "Ordner '$dir' ist neu -- vorhandenen Ordner nehmen; ein neuer Ordner oberster Ebene ist eine Owner-Entscheidung" }
    }
}

# --- Dateien ---
$entries = New-OrdinalMap
foreach ($e in @($budget.files | Where-Object { $_ })) {
    $path = [string]$e.path
    if ($entries.ContainsKey($path)) { Fail "files: '$path' steht doppelt"; continue }
    $entries[$path] = $e
    if (-not $measured.ContainsKey($path)) { Fail "files: '$path' gibt es nicht oder passt auf keine Regel -- Eintrag streichen"; continue }
    if (@($FileDims | Where-Object { $e.PSObject.Properties[$_] }).Count -eq 0) { Fail "files: '$path' nennt keine Decke -- Eintrag streichen" }
}
foreach ($rel in (Sort-Ordinal @($measured.Keys))) {
    $m = $measured[$rel]; $e = $entries[$rel]; $id = $m.Rule.Id
    foreach ($d in $FileDims) {
        $has = [bool]($e -and $e.PSObject.Properties[$d])
        if (-not $m.Rule.Limits.ContainsKey($d)) {
            if ($has) { Fail "files: '$rel' nennt $d, die Regel '$id' begrenzt $d nicht -- Angabe streichen" }
            continue
        }
        $limit = $m.Rule.Limits[$d]; $val = $m[$d]
        if ($val -le $limit) {
            if ($has) { Fail "files: '$rel' $d = $val liegt unter der Grenze $limit (Regel '$id') -- Angabe streichen" }
            continue
        }
        $hint = $m.Rule.Hint
        if (-not $has) { Fail "${rel}: $d = $val ueber der Grenze $limit (Regel '$id') -- $(if ($hint) { $hint } else { 'Datei teilen oder kuerzen; ein neuer Eintrag in files ist eine Owner-Entscheidung' })"; continue }
        $cap = [int]$e.$d
        if ($val -gt $cap) { Fail "${rel}: $d = $val ueber der Decke $cap -- die Datei ist gewachsen; $(if ($hint) { $hint } else { 'kuerzen oder teilen' })" }
        elseif ($cap -gt (Get-MaxCap $val)) { Fail "files: '$rel' $d-Decke $cap liegt mehr als $headroom % ueber dem Wert $val -- auf hoechstens $(Get-MaxCap $val) senken" }
    }
}

# --- Agenten ---
$agentEntries = New-OrdinalMap
foreach ($e in @($budget.agents | Where-Object { $_ })) {
    $key = [string]$e.agent
    if ($agentEntries.ContainsKey($key)) { Fail "agents: '$key' steht doppelt"; continue }
    $agentEntries[$key] = $e
    if (-not $loads.ContainsKey($key) -and -not (Test-KernAgent $key)) { Fail "agents: '$key' gibt es in den gebauten Workflows nicht -- Eintrag streichen" }
}
foreach ($key in (Sort-Ordinal @($loads.Keys))) {
    $load = $loads[$key]; $e = $agentEntries[$key]
    if (-not $e) { Fail "agents: '$key' hat keinen Eintrag (tools $($load.tools), description_chars $($load.description_chars), longest_description $($load.longest_description)) -- eintragen"; continue }
    foreach ($d in $AgentDims) {
        if (-not $e.PSObject.Properties[$d]) { Fail "agents: '$key' nennt $d nicht (heute $($load[$d]))"; continue }
        $cap = [int]$e.$d; $val = $load[$d]
        $maxCap = if ($d -eq 'tools') { $val } else { Get-MaxCap $val }
        if ($val -gt $cap) { Fail "${key}: $d = $val ueber der Decke $cap -- der Agent ist gewachsen; Werkzeuge zusammenlegen oder Beschreibungen kuerzen (Decke anheben = Owner-Entscheidung)" }
        elseif ($cap -gt $maxCap) { Fail "agents: '$key' $d-Decke $cap liegt ueber dem Wert $val -- auf hoechstens $maxCap senken" }
    }
}

# --- Sticky-Notes ---
$stickyEntries = New-OrdinalMap
foreach ($e in @($budget.stickies | Where-Object { $_ })) {
    $key = [string]$e.sticky
    if ($stickyEntries.ContainsKey($key)) { Fail "stickies: '$key' steht doppelt"; continue }
    $stickyEntries[$key] = $e
    if (-not $stickies.ContainsKey($key)) { Fail "stickies: '$key' gibt es in den gebauten Workflows nicht -- Eintrag streichen"; continue }
    $val = $stickies[$key]; $cap = [int]$e.chars
    if ($val -le $stickyLimit) { Fail "stickies: '$key' hat $val Zeichen und liegt unter der Grenze $stickyLimit -- Eintrag streichen" }
    elseif ($val -gt $cap) { Fail "${key}: $val Zeichen ueber der Decke $cap -- die Sticky-Note ist gewachsen; kuerzen oder je Abschnitt eine eigene setzen" }
    elseif ($cap -gt (Get-MaxCap $val)) { Fail "stickies: '$key' Decke $cap liegt mehr als $headroom % ueber dem Wert $val -- auf hoechstens $(Get-MaxCap $val) senken" }
}
foreach ($key in $longStickies) {
    if (-not $stickyEntries.ContainsKey($key)) { Fail "${key}: $($stickies[$key]) Zeichen ueber der Grenze $stickyLimit -- Sticky-Note kuerzen oder je Abschnitt eine eigene setzen" }
}

if ($fails -eq 0) { Write-Host "size_lint: OK ($($measured.Count) Datei(en) unter Regeln, $($entries.Count) mit Decke, $($loads.Count) Agent(en), $($stickies.Count) Sticky-Note(s))" -ForegroundColor Green }
else { Write-Host "size_lint: $fails Fehler." -ForegroundColor Red }
exit ([Math]::Min($fails, 255))
