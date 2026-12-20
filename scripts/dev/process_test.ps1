#Requires -Version 7.6
# process_test.ps1 -- prueft die Ablauf-Datei config/process.json und ihren Leser scripts/lib/process.ps1: Form, eindeutige Kennungen,
# Verweise (Rollen, Skills, Pakete), die geschuetzte Zone gegen den getrackten Baum, gegen die Hook-Eintraege in
# .claude/settings.json und gegen den Dateifilter des Hakens process-test. Gegenfaelle laufen an verdorbenen Kopien.
# Was ein Skript der Zone nachlaedt, gehoert zur Zone, ohne Ausnahmeliste. Gezaehlt wird, was geladen oder ausgefuehrt wird,
# nicht was nur gelesen oder genannt wird.
# Namen an den bewachten Stellen sind englisch: nur a-z, 0-9, - und _, kein gesperrter deutscher Wortstamm ausser dem Bestand in
# names.legacy (er darf nur kuerzer werden). Grenze: Ein neues deutsches Wort ohne gesperrten Stamm faellt nur der Pruefung Code auf.
# Usage: .\scripts\dev\process_test.ps1 [-NamesOnly]   Exit-Code = Anzahl roter Faelle. Kein Netz, kein Docker.
#        -NamesOnly laesst nur die Namens-Faelle laufen (Haken names-test).
param([switch]$NamesOnly)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$u8 = [System.Text.UTF8Encoding]::new($false)
. (Join-Path $Root 'scripts/lib/process.ps1')
. (Join-Path $Root 'scripts/lib/ci_workflow.ps1')
. (Join-Path $Root 'scripts/lib/sprint_end_measure.ps1')
$script:failed = 0

function Check([string]$Name, [bool]$Ok, $Detail) {
    if ($Ok) { Write-Host "[PASS] $Name" }
    else { Write-Host "[FAIL] $Name" -ForegroundColor Red; if ($Detail) { Write-Host ($Detail | Out-String) }; $script:failed++ }
}

# Sollwerte: Schritte je Phase und die Pakete, auf die until, open und removed_by zeigen duerfen.
$PhaseCounts = [ordered]@{ sprint_start = 5; work = 11; release = 6; sprint_end = 7; special = 9; fallback = 8 }
$Packages = 'A1', 'A2', 'A3', 'B1', 'C1', 'C2', 'D1', 'D2', 'D3', 'D4', 'E1', 'E2', 'E3', 'E4', 'F1', 'G1', 'H1', 'I1'
$Groups = 'sprint', 'build', 'review', 'routine', 'special'
$Announced = 'config/standing-approvals.md'

. (Join-Path $PSScriptRoot '..\lib\script_loads.ps1')
$script:loads = @{}
function Get-FileLoads([string]$File, [string[]]$Scripts) {
    if (-not $script:loads.ContainsKey($File)) { $script:loads[$File] = @(Get-LoadedScripts $File ([System.IO.File]::ReadAllText((Join-Path $Root $File), $u8)) $Scripts) }
    return $script:loads[$File]
}

# Dateifilter des Hakens process-test; leer (= laeuft nicht), auch wenn ein exclude, ein Dateityp, eine andere Stufe als
# pre-commit oder manual (manual faehrt GitHub, ci_prek_shard_test sichert es) oder ein Filter ueber alle Haken ihn einengt.
function Get-HookFilter([string]$PreCommit, [string]$Id = 'process-test') {
    $block = @([regex]::Split($PreCommit, '(?m)^(?=\s*- (?:id|repo):)') | Where-Object { $_ -match "^\s*- id:\s*$([regex]::Escape($Id))\s" })
    if ($block.Count -ne 1 -or $PreCommit -match '(?m)^(exclude|files):' -or $block[0] -match '(?m)^\s*(exclude|exclude_types|types|types_or):') { return '' }
    if ($block[0] -match '(?m)^\s*stages:(?!.*(pre-commit|manual))') { return '' }
    return [regex]::Match($block[0], '(?m)^\s*files:[ \t]*([^\r\n]+?)\s*$').Groups[1].Value
}

# Alle Verstoesse als Texte; leer = die Datei ist in Ordnung.
function Get-ProcessProblems($Def, [string[]]$Tracked, [string]$Settings, [string]$HookFilter) {
    $roles = @($Def.roles.PSObject.Properties.Name)
    foreach ($r in $Def.roles.PSObject.Properties) {
        if ([bool]$r.Value.model -ne [bool]$r.Value.effort) { "Rolle $($r.Name): model und effort nur zusammen" }
        if ($r.Value.model -and $r.Value.model -cnotin 'fable', 'opus', 'sonnet', 'haiku') { "Rolle $($r.Name): unbekanntes Modell $($r.Value.model)" }
        if ($r.Value.effort -and $r.Value.effort -cnotin 'low', 'medium', 'high', 'xhigh', 'max') { "Rolle $($r.Name): unbekannte Denkstufe $($r.Value.effort)" }
    }
    if (-not ($Def.limits.max_sessions -is [long] -and $Def.limits.max_sessions -ge 1)) { 'limits.max_sessions: Zahl ab 1 erwartet' }

    $ids = @{}
    $phaseIds = @($Def.phases.id)
    foreach ($p in $PhaseCounts.Keys) { if ($p -cnotin $phaseIds) { "Phase $p fehlt" } }
    foreach ($phase in $Def.phases) {
        if (-not $PhaseCounts.Contains($phase.id)) { "unbekannte Phase $($phase.id)"; continue }
        if (@($phase.steps).Count -ne $PhaseCounts[$phase.id]) { "Phase $($phase.id): $(@($phase.steps).Count) Schritte statt $($PhaseCounts[$phase.id])" }
        foreach ($s in $phase.steps) {
            if ($ids.ContainsKey($s.id)) { "Schritt $($s.id): doppelte Kennung" }
            $ids[$s.id] = $true
            if (-not "$($s.text)".Trim()) { "Schritt $($s.id): ohne Text" }
            if (-not @($s.stage | Where-Object { $_ }).Count) { "Schritt $($s.id): ohne Stufe" }
            foreach ($st in $s.stage) { if ($st -cnotin $Def.stages) { "Schritt $($s.id): unbekannte Stufe $st" } }
            if (-not @($s.role | Where-Object { $_ }).Count) { "Schritt $($s.id): ohne Rolle" }
            foreach ($ro in $s.role) { if ($ro -cnotin $roles) { "Schritt $($s.id): unbekannte Rolle $ro" } }
            $owner = 'owner' -cin @($s.stage)
            if ($owner -and -not @($s.owner_via | Where-Object { $_ }).Count) { "Schritt $($s.id): Stufe owner ohne owner_via" }
            if (-not $owner -and $s.PSObject.Properties['owner_via']) { "Schritt $($s.id): owner_via ohne Stufe owner" }
            foreach ($v in $s.owner_via) { if ($v -cnotin $Def.owner_via) { "Schritt $($s.id): unbekannter Weg $v" } }
            if ($s.PSObject.Properties['open'] -and $s.open -cnotin $Packages) { "Schritt $($s.id): open nennt kein Paket: $($s.open)" }
        }
    }

    $inTree = { param($n) ".claude/skills/$n/SKILL.md" -cin $Tracked -or ".claude/agents/$n.md" -cin $Tracked }
    $names = @{}
    foreach ($k in $Def.skills) {
        if ($k.name -cnotmatch '^[a-z0-9]+(-[a-z0-9]+)*$') { "Skill $($k.name): nur a-z, 0-9 und Bindestrich" }
        if ($names.ContainsKey($k.name)) { "Skill $($k.name): doppelter Name" }
        $names[$k.name] = $true
        if ($k.group -cnotin $Groups) { "Skill $($k.name): unbekannte Gruppe $($k.group)" }
        elseif ($k.group -cne 'special' -and -not $k.name.StartsWith("$($k.group)-", [StringComparison]::Ordinal)) { "Skill $($k.name): ohne Gruppen-Praefix $($k.group)-" }
        if ($k.on_demand -isnot [bool]) { "Skill $($k.name): on_demand fehlt" }
        foreach ($t in $k.today) { if (-not (& $inTree $t)) { "Skill $($k.name): today $t gibt es nicht im Baum" } }
    }
    foreach ($k in $Def.retired) {
        if ($k.removed_by -cnotin $Packages) { "retired $($k.today): removed_by nennt kein Paket" }
        if (-not $k.calendar_only -and -not (& $inTree $k.today)) { "retired $($k.today): gibt es nicht im Baum" }
    }

    $zone = $Def.protected_zone
    # -cmatch auf der ganzen Liste: je Datei durch die Pipeline waere der Test um ein Vielfaches langsamer.
    $anyFile = { param($glob) @($Tracked -cmatch (ConvertTo-CiGlobRegex $glob)).Count -gt 0 }
    foreach ($e in $zone.include) {
        if ($e.announced) {
            if ($e.path -cne $Announced) { "Zone $($e.path): announced ist nur fuer $Announced" }
            elseif (& $anyFile $e.path) { "Zone $($e.path): Datei ist da, announced entfernen" }
        } elseif (-not (& $anyFile $e.path)) { "Zone $($e.path): keine Datei im Baum" }
        if ($e.PSObject.Properties['until'] -and $e.until -cnotin $Packages) { "Zone $($e.path): until nennt kein Paket: $($e.until)" }
    }
    foreach ($g in $zone.exclude) { if (-not (& $anyFile $g)) { "Zone exclude $g`: keine Datei im Baum" } }
    if (-not @($Def.knowledge | Where-Object { $_ }).Count) { 'knowledge: Liste fehlt oder ist leer' }
    foreach ($g in $Def.knowledge) { if (-not (& $anyFile $g)) { "knowledge $g`: keine Datei im Baum" } }

    # Tor bei GitHub und Rechte der App: nur die Form; den Vergleich mit GitHub baut D3.
    $gate = @($Def.github_gate | Where-Object { $_ })
    if (-not $gate.Count) { 'github_gate: Liste der Pflicht-Checks fehlt oder ist leer' }
    if (@($gate | Sort-Object -Unique).Count -ne $gate.Count) { 'github_gate: doppelter Check' }
    $app = $Def.app_permissions
    if (-not $app -or -not "$($app.app)" -or -not $app.allowed -or -not @($app.never | Where-Object { $_ }).Count) { 'app_permissions: app, allowed und never noetig' }
    else {
        foreach ($n in $app.never) {
            $k, $lvl = @("$n" -split ':\s*', 2)
            $have = $app.allowed.PSObject.Properties[$k]
            if ($have -and (-not $lvl -or "$($have.Value)" -eq $lvl)) { "app_permissions: $k = $($have.Value) steht in allowed und in never" }
        }
        foreach ($p in $app.allowed.PSObject.Properties) { if ("$($p.Value)" -cnotin 'read', 'write') { "app_permissions: $($p.Name) = $($p.Value), erlaubt sind read und write" } }
    }
    # Sonderrechte und Umgebungen bei GitHub: nur die Form (genau zwei Ausnahmen); den Vergleich mit GitHub baut D3.
    $ex = $Def.github_exceptions
    if (-not $ex -or $ex.deploy_keys -isnot [long] -or $ex.deploy_keys -lt 1) { 'github_exceptions: deploy_keys (Zahl ab 1) noetig' }
    $bypass = @($ex.bypass | Where-Object { $_ })
    if ($bypass.Count -ne 2) { "github_exceptions: $($bypass.Count) Sonderrechte statt genau 2" }
    foreach ($b in $bypass) {
        if (-not "$($b.ruleset)".Trim()) { 'github_exceptions: Sonderrecht ohne Regel' }
        if ("$($b.actor)" -cne 'DeployKey') { "github_exceptions: Sonderrecht fuer $($b.actor), erlaubt ist nur DeployKey" }
    }
    if (@($bypass.ruleset | Sort-Object -Unique).Count -ne $bypass.Count) { 'github_exceptions: Regel doppelt' }
    # Actions-Policies sind ohne Anmeldung nicht lesbar (sprint_end_compare fuehrt sie als Luecke): hier nur die Form.
    $policies = @($ex.actions_policies | Where-Object { $_ })
    foreach ($a in $policies) {
        if ("$($a.name)" -cnotmatch '^[a-z0-9-]+$') { "github_exceptions: Actions-Policy '$($a.name)', erlaubt sind a-z, 0-9 und -" }
        if ("$($a.target)" -cnotmatch '^\.github/workflows/[a-z0-9_-]+\.ya?ml\z' -or $Tracked -cnotcontains "$($a.target)") { "github_exceptions: Actions-Policy $($a.name): Ziel '$($a.target)' ist kein Ablauf im Repo" }
        if ("$($a.event)" -cnotmatch '^[a-z_]+\z') { "github_exceptions: Actions-Policy $($a.name): Ereignis '$($a.event)'" }
        if (-not "$($a.check)".Trim()) { "github_exceptions: Actions-Policy $($a.name): ohne Pruefweg (check)" }
    }
    if (@($policies.name | Sort-Object -Unique).Count -ne $policies.Count) { 'github_exceptions: Actions-Policy doppelt' }
    $envs = @($Def.github_environments | Where-Object { $_ })
    if (-not $envs.Count) { 'github_environments: Liste fehlt oder ist leer' }
    if (@($envs.name | Sort-Object -Unique).Count -ne $envs.Count) { 'github_environments: Umgebung doppelt' }
    foreach ($e in $envs) {
        if ("$($e.name)" -cnotmatch '^[a-z0-9-]+$') { "github_environments: Name $($e.name)" }
        if (-not @($e.refs | Where-Object { $_ }).Count) { "github_environments $($e.name): refs fehlen (jede Umgebung nur fuer genannte Zweige oder Marken)" }
        if ($null -eq $e.reviewer) { "github_environments $($e.name): reviewer fehlt (leer = ohne Freigabe)" }
        foreach ($k in $e.secrets) { if ("$k" -cnotmatch '^[A-Z][A-Z0-9_]*$') { "github_environments $($e.name): Schluessel-Name $k" } }
    }
    $pkgs = @($Def.github_packages | Where-Object { $_ })
    if (-not $pkgs.Count) { 'github_packages: Liste fehlt oder ist leer' }
    foreach ($p in $pkgs) {
        if (-not "$($p.name)".Trim() -or -not "$($p.registry)".Trim()) { 'github_packages: Paket ohne Name oder Register' }
        if ("$($p.actions_access)" -cnotin 'read', 'write') { "github_packages $($p.name): actions_access = $($p.actions_access), erlaubt sind read und write" }
    }
    foreach ($g in $Def.limit_files) { if (-not (& $anyFile $g)) { "limit_files $g`: keine Datei im Baum" } }
    Get-SprintCloseMeasureProblems $Def.sprint_end_measure

    # Oberflaechen und Weg (Leser scripts/lib/sprint_way.ps1): Muster in paths treffen den Baum, added meint erst entstehende Dateien.
    $surfaces = @($Def.surfaces | Where-Object { $_ })
    if (-not $surfaces.Count) { 'surfaces: Liste fehlt oder ist leer' }
    $seen = @{}
    foreach ($s in $surfaces) {
        if ("$($s.name)" -cnotmatch '^[a-z0-9]+(-[a-z0-9]+)*$') { "surfaces $($s.name): nur a-z, 0-9 und Bindestrich" }
        if ($seen.ContainsKey("$($s.name)")) { "surfaces $($s.name): doppelter Name" }
        $seen["$($s.name)"] = $true
        if (-not @($s.paths | Where-Object { $_ }).Count) { "surfaces $($s.name): paths fehlen" }
        foreach ($g in $s.paths) { if (-not (& $anyFile $g)) { "surfaces $($s.name) $g`: keine Datei im Baum" } }
        if ($s.PSObject.Properties['state_table'] -and $s.state_table -isnot [bool]) { "surfaces $($s.name): state_table ist kein Wahrheitswert" }
    }
    $kinds = @($Def.way.kinds | Where-Object { $_ })
    if (-not $kinds.Count) { 'way.kinds: Liste fehlt oder ist leer' }
    $kindNames = @{}
    foreach ($k in $kinds) {
        if ("$($k.name)" -cnotmatch '^[a-z0-9]+(-[a-z0-9]+)*$') { "way $($k.name): nur a-z, 0-9 und Bindestrich" }
        if ($kindNames.ContainsKey("$($k.name)")) { "way $($k.name): doppelter Name" }
        $kindNames["$($k.name)"] = $true
        $src = @('paths', 'added', 'from' | Where-Object { $k.PSObject.Properties[$_] })
        if ($src.Count -ne 1) { "way $($k.name): genau eines von paths, added, from (hat $($src -join ', '))" }
        if ($k.PSObject.Properties['paths']) {
            if (-not @($k.paths | Where-Object { $_ }).Count) { "way $($k.name): paths leer" }
            foreach ($g in $k.paths) { if (-not (& $anyFile $g)) { "way $($k.name) $g`: keine Datei im Baum" } }
        }
        if ($k.PSObject.Properties['added'] -and -not @($k.added | Where-Object { $_ }).Count) { "way $($k.name): added leer" }
        if ($k.PSObject.Properties['from']) {
            if ($k.from -cnotin 'surfaces', 'protected_zone') { "way $($k.name): from $($k.from), erlaubt sind surfaces und protected_zone" }
            elseif (-not $Def.PSObject.Properties[$k.from]) { "way $($k.name): Quelle $($k.from) fehlt in der Ablauf-Datei" }
        }
        if ($k.PSObject.Properties['risky'] -and $k.risky -isnot [bool]) { "way $($k.name): risky ist kein Wahrheitswert" }
    }
    $whenOk = @('always', 'risky', 'state_table') + @($kindNames.Keys)
    $checks = @{}
    foreach ($e in @($Def.way.evidence | Where-Object { $_ })) {
        if (-not "$($e.check)".Trim()) { 'way.evidence: Pruefung ohne Namen' }
        if ($checks.ContainsKey("$($e.check)")) { "way.evidence $($e.check): doppelt" }
        $checks["$($e.check)"] = $true
        if (-not @($e.when | Where-Object { $_ }).Count) { "way.evidence $($e.check): when fehlt" }
        foreach ($w in $e.when) { if ($w -cnotin $whenOk) { "way.evidence $($e.check): when $w ist weder always, risky, state_table noch eine Art" } }
        if ($e.PSObject.Properties['full_when']) {
            if ("$($e.check)" -cne 'plan') { "way.evidence $($e.check): full_when gibt es nur bei der Pruefung plan" }
            foreach ($w in $e.full_when) { if ($w -cnotin $whenOk) { "way.evidence $($e.check): full_when $w ist weder always, risky, state_table noch eine Art" } }
        }
    }
    $planEvidence = @($Def.way.evidence | Where-Object { "$($_.check)" -ceq 'plan' })[0]
    if (-not $planEvidence -or @($planEvidence.when) -cnotcontains 'always') { 'way.evidence plan: when always fehlt (jedes Paket legt einen Plan ab, work.1)' }
    if (-not $planEvidence -or -not @($planEvidence.full_when | Where-Object { $_ }).Count) { 'way.evidence plan: full_when fehlt (wann die Pruefung Plan voll laeuft)' }
    $planLines = @($Def.way.plan_lines | Where-Object { "$_".Trim() })
    if (-not $planLines.Count) { 'way.plan_lines: Liste fehlt oder ist leer (Pflicht-Zeilen jedes Plans)' }
    foreach ($n in $planLines) { if ("$n" -match ':' -or "$n" -cin @($Def.way.plan_card.lines)) { "way.plan_lines ${n}: ohne Doppelpunkt und nicht zugleich in plan_card.lines" } }
    $rp = $Def.review_point
    foreach ($f in 'work_hours', 'quota_points') {
        if (-not $rp -or "$($rp.$f)" -cnotmatch '^[1-9][0-9]{0,3}\z') { "review_point.${f}: fehlt oder ist keine positive ganze Zahl (Nachschau-Punkt, work.11)" }
    }
    if (-not $checks.Count) { 'way.evidence: Liste fehlt oder ist leer' }
    $card = $Def.way.plan_card
    if (-not $card) { 'way.plan_card fehlt' }
    else {
        if (-not @($card.when | Where-Object { $_ }).Count) { 'way.plan_card: when fehlt' }
        foreach ($w in $card.when) { if ($w -cnotin $whenOk) { "way.plan_card: when $w ist weder always, risky, state_table noch eine Art" } }
        if (-not @($card.lines | Where-Object { $_ }).Count) { 'way.plan_card: lines fehlen' }
    }

    # Jedes Skript, das ein Hook-Eintrag nennt, gehoert zur Zone: sonst liesse sich eine Sperre ausserhalb davon aendern.
    $hookScripts = @(foreach ($event in ($Settings | ConvertFrom-Json).hooks.PSObject.Properties) {
            foreach ($command in $event.Value.hooks.command) {
                foreach ($m in [regex]::Matches($command, '[^\s"'']+\.(?:ps1|sh|js|py|cmd)\b')) { $m.Value -replace '^\$\{?CLAUDE_PROJECT_DIR\}?/', '' }
            }
        }) | Sort-Object -Unique
    if (-not $hookScripts.Count) { 'settings.json: kein Hook-Skript erkannt' }
    foreach ($h in $hookScripts) { if (-not (Test-ProtectedPath $h $Def)) { "settings.json ruft $h auf, das nicht in der Zone liegt" } }

    # Was ein Skript der Zone laedt oder ausfuehrt, gehoert zur Zone. Ueber Ecken ergibt sich das von selbst: Das Geladene ist
    # dann selbst ein Skript der Zone und wird hier mitgeprueft.
    $z = Get-ProtectedRegex $Def
    $zoneFiles = @(@($Tracked -match $z.Include) -notmatch $z.Exclude)
    $scripts = @($Tracked -match '\.(ps1|sh)$')
    foreach ($f in @($zoneFiles -match '\.(ps1|sh)$')) {
        foreach ($l in (Get-FileLoads $f $scripts)) { if ($l -cnotin $zoneFiles) { "$f laedt $l, das nicht in der Zone liegt" } }
    }

    # Der Haken muss bei jeder Datei der Zone anlaufen, sonst wirkt die Pruefung beim Commit nicht.
    $mustTrigger = @('config/process.json', 'scripts/lib/process.ps1', 'scripts/dev/process_test.ps1', '.claude/settings.json', $Announced)
    $mustTrigger += $zoneFiles
    $mustTrigger += @($Tracked -cmatch (@($Def.limit_files | ForEach-Object { ConvertTo-CiGlobRegex $_ }) -join '|'))
    $missed = @($mustTrigger | Sort-Object -Unique | Where-Object { -not $HookFilter -or $_ -cnotmatch $HookFilter })
    if ($missed.Count) { "Haken process-test laeuft nicht bei: $(($missed | Select-Object -First 5) -join ', ')" }
}

$tracked = @(git -C $Root -c core.quotepath=off ls-files)
if ($LASTEXITCODE -ne 0) { Write-Host '[FAIL] git ls-files nicht lesbar' -ForegroundColor Red; exit 1 }
$settings = [System.IO.File]::ReadAllText((Join-Path $Root '.claude/settings.json'), $u8)
$precommit = [System.IO.File]::ReadAllText((Join-Path $Root '.pre-commit-config.yaml'), $u8)
$filter = Get-HookFilter $precommit
$file = Join-Path $Root 'config/process.json'

# --- Namen an den bewachten Stellen -------------------------------------------------------------------------------
$NameExceptions = 'CLAUDE', 'Explore'   # von Claude Code vorgegeben
# Sollwert: names.legacy darf nur kuerzer werden. Die Eintraege ab 'regeln' (Beleg-Namen, Weg-Arten, Flaechen) kommen an den bewachten
# Stellen nicht vor; sie stehen als deutscher Bestand in der Liste, damit sie niemand als unbenutzt streicht.
$LegacyNames = 'lage', 'lage_test', 'auslastung', 'auslastung_test', 'owner_vermerk', 'klick', 'freigabe',
    'regeln', 'sicht', 'paritaet', 'datenschutz', 'recherche', 'bezahlt', 'rechnen', 'datenbank', 'anmeldung', 'ablaeufe',
    'werkzeug', 'paket', 'sichtbares', 'textkatalog', 'karten', 'gestaltung', 'installer-meldungen', 'bot-profil', 'doku-seite'

# Je Name ein Eintrag: Skill-Ordner, Agenten, Ordner und Dateien unter scripts/, Workflow-Datei-, Ablauf-, Job- und Check-Namen,
# name und group der Skills und die Pflicht-Checks in github_gate.
function Get-WatchedNames($Def, [string[]]$Tracked, [hashtable]$Workflows) {
    foreach ($f in $Tracked) {
        if ($f -cmatch '^\.claude/skills/([^/]+)/') { @{ n = $Matches[1]; at = '.claude/skills' } }
        elseif ($f -cmatch '^\.claude/agents/(.+)\.md$') { @{ n = $Matches[1]; at = '.claude/agents' } }
        elseif ($f -cmatch '^scripts/') { foreach ($s in ($f -replace '\.[^./]+$') -split '/' | Select-Object -Skip 1) { @{ n = $s; at = $f } } }
    }
    foreach ($w in $Workflows.GetEnumerator()) {
        @{ n = $w.Key -replace '\.ya?ml$'; at = '.github/workflows' }
        $lines = $w.Value -split "`r?`n"
        $values = @($lines -cmatch '^name:' -replace '^name:')
        foreach ($job in Get-WorkflowJobBlocks $lines) {
            @{ n = $job.Name; at = "$($w.Key) Job" }
            $child = [regex]::Match(($job.Block | Select-Object -Skip 1 | Where-Object { $_ -notmatch '^\s*(#.*)?$' } | Select-Object -First 1), '^ *').Value
            $values += @($job.Block -cmatch "^${child}name:" -replace '^\s*name:')
        }
        foreach ($v in $values) {
            # Ein YAML-Kommentar am Zeilenende gehoert nicht zum Namen; in Anfuehrungszeichen ist # ein Zeichen des Namens.
            $v = $v.Trim()
            $v = if ($v -match '^(?:''(?:[^'']|'''')*''|"(?:[^"\\]|\\.)*")') { $Matches[0] } else { $v -replace '(^|\s+)#.*$' }
            # Ein Ausdruck traegt die Namen als Zeichenketten; der Text daneben ist selbst ein Name. {0} ist ein Platzhalter.
            $names = @([regex]::Matches($v, '\$\{\{.*?\}\}') | ForEach-Object { [regex]::Matches($_.Value, "'([^']*)'") } | ForEach-Object { $_.Groups[1].Value -replace '\{\d+\}' })
            $names += ($v -replace '\$\{\{.*?\}\}').Trim().Trim('"', "'")
            foreach ($n in $names | Where-Object { $_ }) { @{ n = $n; at = "$($w.Key) name" } }
        }
    }
    foreach ($k in $Def.skills) { @{ n = "$($k.name)"; at = 'process.json skills' }; @{ n = "$($k.group)"; at = 'process.json skills group' } }
    foreach ($g in $Def.github_gate) { @{ n = "$g"; at = 'process.json github_gate' } }
}

# Alle Verstoesse als Texte; leer = die Namen sind in Ordnung.
function Get-NameProblems($Def, [string[]]$Tracked, [hashtable]$Workflows) {
    $legacy = @($Def.names.legacy | Where-Object { $_ })
    $stems = @($Def.names.blocked_stems | Where-Object { $_ })
    if (-not $legacy.Count -or -not $stems.Count) { 'names: legacy und blocked_stems noetig'; return }
    foreach ($e in $legacy) { if ($e -cnotin $LegacyNames) { "names.legacy: $e ist neu; die Liste darf nur kuerzer werden" } }
    # Stamm am Anfang eines durch - oder _ getrennten Teils.
    $stemRx = [regex]::new("(?<=^|[-_])(?:$(($stems | ForEach-Object { [regex]::Escape($_) }) -join '|'))")
    foreach ($w in Get-WatchedNames $Def $Tracked $Workflows) {
        if ($w.n -cin $NameExceptions) { continue }
        if ($w.n -cnotmatch '^[a-z0-9_-]+$') { "Name $($w.n) ($($w.at)): nur a-z, 0-9, - und _"; continue }
        if ($w.n -cin $legacy) { continue }
        $hit = $stemRx.Match($w.n)
        if ($hit.Success) { "Name $($w.n) ($($w.at)): deutscher Wortstamm '$($hit.Value)', neue Namen sind englisch" }
    }
}

$workflows = @{}
foreach ($f in @($tracked -cmatch '^\.github/workflows/[^/]+\.ya?ml$')) { $workflows[(Split-Path $f -Leaf)] = [System.IO.File]::ReadAllText((Join-Path $Root $f), $u8) }
$nameProblems = @(Get-NameProblems (Get-ProcessDef) $tracked $workflows | Select-Object -Unique)
Check 'namen_ohne_verstoss' (-not $nameProblems.Count) $nameProblems

function Test-NameRed([string]$Name, [string]$Expect, [scriptblock]$Break, [string[]]$Files = @(), [hashtable]$Flows = @{}) {
    $copy = Get-ProcessDef
    if ($Break) { & $Break $copy }
    $found = @(Get-NameProblems $copy ($tracked + $Files) ($workflows + $Flows))
    Check "rot $Name" ([bool]($found -cmatch $Expect)) $found
}
# (a) Zeichen
Test-NameRed 'name_grossbuchstabe' 'Name Neu_lint .*nur a-z' -Files 'scripts/dev/Neu_lint.ps1'   # lint-ignore: erfundener Pfad
Test-NameRed 'name_umlaut' 'Name prüfen .*nur a-z' -Files '.claude/skills/prüfen/SKILL.md'
Test-NameRed 'name_gate_mit_leerzeichen' 'Name alle checks .*nur a-z' { param($d) $d.github_gate += 'alle checks' }
# (b) deutscher Wortstamm, je Art von Stelle
Test-NameRed 'stamm_skript' "Name neue_pruefung .*Wortstamm 'pruefung'" -Files 'scripts/dev/neue_pruefung.ps1'
Test-NameRed 'stamm_skill' "Name kosten-neu .*Wortstamm 'kosten'" -Files '.claude/skills/kosten-neu/SKILL.md'
Test-NameRed 'stamm_job' "Name sperre-freigabe \(neu\.yml Job\).*Wortstamm 'freigabe'" -Flows @{ 'neu.yml' = "jobs:`n  sperre-freigabe:`n    runs-on: x`n" }
Test-NameRed 'stamm_check_name' "Name paket-teil .*Wortstamm 'paket'" -Flows @{ 'neu.yml' = "jobs:`n  a:`n    name: `${{ inputs.x && 'paket-teil' || 'a' }}`n" }
Test-NameRed 'stamm_workflow_datei' "Name doku \(\.github/workflows\).*Wortstamm 'doku'" -Flows @{ 'doku.yml' = "jobs:`n" }
Test-NameRed 'stamm_job_name_nach_kommentar' "Name paket-x .*Wortstamm 'paket'" -Flows @{ 'neu.yml' = "jobs:`n  a:`n      # tiefer eingerueckt`n    name: paket-x`n" }
$commented = @(Get-NameProblems (Get-ProcessDef) $tracked ($workflows + @{ 'neu.yml' = "name: ci # noetig`njobs:`n" }))
Check 'name_mit_kommentar_gruen' (-not $commented.Count) $commented
Test-NameRed 'name_mit_quote_im_namen' "Name a''s paket .*nur a-z" -Flows @{ 'neu.yml' = "name: 'a''s paket'`njobs:`n" }
$bare = @(Get-NameProblems (Get-ProcessDef) $tracked ($workflows + @{ 'neu.yml' = "name: # folgt`njobs:`n" }))
Check 'name_nur_kommentar_gruen' (-not $bare.Count) $bare
Test-NameRed 'bestand_nur_ueber_die_liste' "Name lage \(.*Wortstamm 'lage'" { param($d) $d.names.legacy = @($d.names.legacy | Where-Object { $_ -cne 'lage' }) }
Test-NameRed 'bestand_gewachsen' 'neue_pruefung ist neu; die Liste darf nur kuerzer' { param($d) $d.names.legacy += 'neue_pruefung' }
Test-NameRed 'names_fehlt' 'blocked_stems noetig' { param($d) $d.PSObject.Properties.Remove('names') }
if ($NamesOnly) {
    if ($script:failed) { Write-Host "process_test (Namen): $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'process_test (Namen): gruen' -ForegroundColor Green }
    exit ([Math]::Min($script:failed, 255))
}

# --- die echte Datei ----------------------------------------------------------------------------------------------
$def = Get-ProcessDef
$problems = @(Get-ProcessProblems $def $tracked $settings $filter)
Check 'datei_ohne_verstoss' (-not $problems.Count) $problems

# --- Lesen: Weg eines Arbeitspakets, Rollen, Hoechstzahl ---------------------------------------------------------
$way = @(($def.phases | Where-Object id -EQ 'work').steps)
Check 'weg_lesbar' ($way.Count -eq 11 -and $way[0].id -eq 'work.1' -and $way[10].id -eq 'work.11') $way.id
Check 'rolle_mit_modell' ((Get-ProcessRole 'sprint_lead').model -eq 'opus' -and (Get-ProcessRole 'sprint_lead').effort -eq 'high') (Get-ProcessRole 'sprint_lead')
$unknown = $false; try { Get-ProcessRole 'gibt_es_nicht' | Out-Null } catch { $unknown = $true }
Check 'unbekannte_rolle_wirft' $unknown
Check 'hoechstzahl' ($def.limits.max_sessions -eq 5) $def.limits
Check 'grenz_dateien' ('scripts/build/size_budget.json' -in (Get-LimitFiles)) (Get-LimitFiles)
Check 'zone_mit_uebergang' (@((Get-ProtectedZone).include | Where-Object { $_.until -or $_.backlog }).Count -gt 0) (Get-ProtectedZone).include

# --- Test-ProtectedPath -------------------------------------------------------------------------------------------
foreach ($p in 'CLAUDE.md', '.github/workflows/ci.yml', 'scripts/dev/answer_guard.ps1', 'scripts/CLAUDE.md', 'tests/CLAUDE.md', 'scripts\CLAUDE.md', './claude.md', '.claude/./settings.json', 'scripts//lib/process.ps1') {
    Check "geschuetzt $p" (Test-ProtectedPath $p)
}
# Ein Test, der nicht einzeln in der Zone steht, bleibt frei; aus dem Bestand gewaehlt, weil ein genannter Pfad hier als geladen zaehlt.
$freeTest = @($tracked -cmatch '^scripts/dev/[^/]*_test\.ps1$' | Where-Object { $_ -cnotin @($def.protected_zone.include.path) })[0]
foreach ($p in $freeTest, 'docs/reference/scripts.md', 'tests/mock_llm/server.js', 'README.md') {
    Check "frei $p" (-not (Test-ProtectedPath $p))
}
# Satz aus _doc: eine einzeln genannte Datei ist geschuetzt, ein nicht genannter Test daneben nicht (Pfad zusammengesetzt, s. o.).
Check 'einzeln_genannt scripts/dev/process_test.ps1' (Test-ProtectedPath 'scripts/dev/process_test.ps1') $null
Check 'nicht_genannt x_test' (-not (Test-ProtectedPath ('scripts/dev/' + 'x_test.ps1'))) $null
# Eine einzeln genannte Datei gilt gegen exclude, ein Muster nicht; die anderen Dateien unter dem exclude bleiben frei.
# Beispiele ohne Skript-Endung: process_test liegt selbst in der Zone, ein genannter Skript-Pfad zaehlte hier als geladen.
$copy = Get-ProcessDef
$copy.protected_zone.include += [pscustomobject]@{ path = 'tests/mock_llm/server.js' }
Check 'einzeln_genannt_gegen_exclude' (Test-ProtectedPath 'tests/mock_llm/server.js' $copy) $null
Check 'einzeln_genannt_andere_bleiben_frei' (-not (Test-ProtectedPath 'tests/mock_llm/scenarios.json' $copy)) $null
$z = Get-ProtectedRegex $copy
Check 'einzeln_genannt_im_listen_muster' ((@(@('tests/mock_llm/server.js', 'tests/mock_llm/scenarios.json') -match $z.Include) -notmatch $z.Exclude) -join ',' -ceq 'tests/mock_llm/server.js') $null
$copy = Get-ProcessDef
$copy.protected_zone.include += [pscustomobject]@{ path = 'tests/mock_llm/**' }
Check 'muster_gilt_nicht_gegen_exclude' (-not (Test-ProtectedPath 'tests/mock_llm/server.js' $copy)) $null
foreach ($p in (Join-Path $Root 'CLAUDE.md'), 'docs/../CLAUDE.md', 'CLAUDE.md.', 'CLAUDE.md ', 'CLAUDE.md::$DATA', '') {
    $threw = $false; try { Test-ProtectedPath $p | Out-Null } catch { $threw = $true }
    Check "kein_repo_pfad_wirft '$p'" $threw
}
foreach ($case in @{ n = 'leere_zone'; b = { param($d) $d.protected_zone.include = @() } },
    @{ n = 'zone_ohne_include'; b = { param($d) $d.protected_zone.PSObject.Properties.Remove('include') } },
    @{ n = 'keine_zone'; b = { param($d) $d.PSObject.Properties.Remove('protected_zone') } }) {
    $copy = Get-ProcessDef; & $case.b $copy
    $threw = $false; try { Test-ProtectedPath 'CLAUDE.md' $copy | Out-Null } catch { $threw = $true }
    Check "wirft $($case.n)" $threw
}
$copy = Get-ProcessDef; $copy.PSObject.Properties.Remove('limit_files')
$threw = $false; try { Get-LimitFiles $copy | Out-Null } catch { $threw = $true }
Check 'wirft ohne_limit_files' $threw

# --- Erkennung des Nachladens -------------------------------------------------------------------------------------
# Erfundene Skript-Texte an einem Platz unter scripts/, die Ziele sind echte Dateien.
$scripts = @($tracked -match '\.(ps1|sh)$')
$target = 'scripts/lib/dotenv.ps1'
foreach ($case in @(
        @{ n = 'dot_source'; t = '. (Join-Path $PSScriptRoot ''lib\dotenv.ps1'')' }
        @{ n = 'dot_source_variable'; t = '$lib = Join-Path $repo ''scripts/lib/dotenv.ps1''; if (Test-Path $lib) { . $lib }' }
        @{ n = 'aufruf'; t = '& "$PSScriptRoot\lib\dotenv.ps1" -x' }
        @{ n = 'pwsh_file'; t = '$s = Join-Path $PSScriptRoot ''lib/dotenv.ps1''; $o = pwsh -NoProfile -File $s' }
        @{ n = 'argument_liste'; t = '$a = @(''-NoProfile'', ''-File'', (Join-Path $PSScriptRoot ''lib/dotenv.ps1'')); & $exe @a' }
        @{ n = 'schleife'; t = 'foreach ($f in ''lib/dotenv.ps1'') { . (Join-Path $PSScriptRoot $f) }' }
        @{ n = 'parameter_vorgabe'; t = 'param([string]$Lib = (Join-Path $PSScriptRoot ''lib/dotenv.ps1'')) & $Lib' }
        @{ n = 'bereichs_variable'; t = '$script:lib = Join-Path $PSScriptRoot ''lib/dotenv.ps1''; . $lib' }
        @{ n = 'klammer_variable'; t = '. "$($PSScriptRoot)/lib/dotenv.ps1"' }
        @{ n = 'bereich_im_pfad'; t = '. "$script:Root/scripts/lib/dotenv.ps1"' }
        @{ n = 'nackter_name'; t = '$d = Join-Path $r ''scripts/lib''; . (Join-Path $d ''dotenv.ps1'')' }
        @{ n = 'skript_als_befehl'; t = '.\lib\dotenv.ps1 -x' }
        @{ n = 'command_text'; t = 'pwsh -NoProfile -Command ". ./lib/dotenv.ps1"' }
        @{ n = 'start_job'; t = 'Start-Job -FilePath (Join-Path $PSScriptRoot ''lib/dotenv.ps1'')' }
        @{ n = 'funktions_argument'; t = 'function Invoke-X($p) { pwsh -NoProfile -File $p }; Invoke-X (Join-Path $PSScriptRoot ''lib/dotenv.ps1'')' }
        @{ n = 'command_variable'; t = '$cmd = ". ''./lib/dotenv.ps1''; 1"; pwsh -Command $cmd' }
        @{ n = 'ordner_in_variable'; t = '. "$PSScriptRoot/$sub/dotenv.ps1"' }
        @{ n = 'geschachtelte_klammer'; t = '. "$(Split-Path (Split-Path $PSScriptRoot))/scripts/lib/dotenv.ps1"' }
        @{ n = 'andere_schreibweise'; t = '. (Join-Path $PSScriptRoot ''Lib\DotEnv.ps1'')' })) {
    $got = @(Get-LoadedScripts 'scripts/beispiel*.ps1' $case.t $scripts)
    Check "laden $($case.n)" ($got.Count -eq 1 -and $got[0] -ceq $target) $got
}
# Ein nackter Name, den es zweimal gibt, meint beide, auch wenn eine davon neben dem Aufrufer liegt (der Aufrufer selbst zaehlt nicht).
$got = @(Get-LoadedScripts 'scripts/dev/release_ready.ps1' '. (Join-Path $lib ''release_ready.ps1'')' $scripts)
Check 'laden gleicher_name_anderer_ordner' ($got.Count -eq 1 -and $got[0] -ceq 'scripts/lib/release_ready.ps1') $got
$got = @(Get-LoadedScripts 'scripts/lib/rule_guards.ps1' '. (Join-Path $PSScriptRoot ''owner_vermerk.ps1''); . "$PSScriptRoot/owner_vermerk.ps1"' $scripts)
Check 'laden nachbar_ist_eindeutig' ($got.Count -eq 1 -and $got[0] -ceq 'scripts/lib/owner_vermerk.ps1') $got
foreach ($case in @(
        @{ n = 'shell'; t = "# bash lib/glob.ps1`npwsh -NoProfile -File `"`$DIR/lib/dotenv.ps1`"" }
        @{ n = 'shell_hinter_printf'; t = 'printf ''%s'' "$IN" | pwsh -File "$DIR/lib/dotenv.ps1"' }
        @{ n = 'shell_direkt'; t = '"$DIR/lib/dotenv.ps1" --x' }
        @{ n = 'shell_nach_und'; t = '[ -f x ] && . lib/dotenv.ps1' }
        @{ n = 'shell_bedingung'; t = 'if ! "$DIR/lib/dotenv.ps1"; then exit 1; fi' })) {
    $got = @(Get-LoadedScripts 'scripts/beispiel*.sh' $case.t $scripts)
    Check "laden $($case.n)" ($got.Count -eq 1 -and $got[0] -ceq $target) $got
}
foreach ($message in 'echo "bitte provisioning/setup.sh starten"', 'echo "bitte mit bash lib/dotenv.ps1 starten"') {
    $got = @(Get-LoadedScripts 'scripts/beispiel*.sh' $message $scripts)
    Check "kein_laden shell_meldung '$message'" (-not $got.Count) $got
}
foreach ($case in @(
        @{ n = 'meldungstext'; t = 'Write-Host "Bitte scripts\lib\dotenv.ps1 starten"' }
        @{ n = 'nur_gelesen'; t = '$text = Get-Content (Join-Path $PSScriptRoot ''lib/dotenv.ps1'')' }
        @{ n = 'nur_genannt'; t = '$names = @(''lib/dotenv.ps1'')' }
        @{ n = 'kommentar'; t = '# . lib/dotenv.ps1' }
        @{ n = 'skriptblock_meldung'; t = '$p = ''lib/dotenv.ps1''; $deny = { Write-Host $p }; & $deny' }
        @{ n = 'argument_hinter_file'; t = '& pwsh -File (Join-Path $PSScriptRoot ''beispiel.txt'') -Target ''lib/dotenv.ps1''' })) {
    $got = @(Get-LoadedScripts 'scripts/beispiel*.ps1' $case.t $scripts)
    Check "kein_laden $($case.n)" (-not $got.Count) $got
}

# --- Haken-Filter decken die Ladekette ----------------------------------------------------------------------------
# Ein Test-Haken laeuft nur, wenn sein files-Filter eine Datei des Commits trifft: Er muss jede Datei treffen, die sein Test laedt
# oder startet (Get-LoadedScripts, ueber Ecken), und die Repo-Dateien, deren Inhalt oder Dasein Test und Kette lesen (Muster je
# Haken; jedes trifft mindestens eine getrackte Datei). Gelesen: process.json (Get-ProcessDef ohne Pfad), .gitignore (git
# check-ignore), Skill-Ordner (Get-SprintSkillShow ueber New-SprintBrief), der echte Baum in Fall form_02 von review_form_check_test
# (Skills, Agenten, Stempel-Skripte), Dateilisten der Faelle 15, 26c und 26f von sprint_way_test.
# Die Liste ist nicht vollstaendig: Sie nennt nur die Haken des Sprint-Ablaufs, alle uebrigen Test-Haken kommen erst mit C3x dazu.
$ChainHooks = [ordered]@{
    'sprint-way-test'            = 'config/process.json', 'scripts/dev/*_test.ps1', 'packages/core/build/workflows/tools/*.ps1', 'scripts/dev/docker_*.ps1'
    'sprint-evidence-test'       = 'config/process.json', '.claude/skills/*/SKILL.md'
    'sprint-start-test'          = 'config/process.json', '.gitignore', '.claude/skills/*/SKILL.md'
    'sprint-merge-test'          = 'config/process.json', '.claude/skills/*/SKILL.md'
    'journal-test'               = @('config/process.json')
    'review-form-check-test'     = 'config/process.json', '.claude/skills/*/SKILL.md', '.claude/agents/*.md', 'scripts/*_stamp.ps1'
    'sprint-end-archive-test'    = @('config/process.json')
    'sprint-end-cleanup-test'    = @('config/process.json')
    'sprint-end-compare-test'    = @('config/process.json')
    'sprint-end-numbers-test'    = @('config/process.json')
}
function Get-TestChain([string]$Test) {
    $seen = [ordered]@{}; $todo = [System.Collections.Generic.Queue[string]]::new(); $todo.Enqueue($Test)
    while ($todo.Count) {
        $f = $todo.Dequeue()
        if ($seen.Contains($f)) { continue }
        $seen[$f] = $true
        foreach ($l in (Get-FileLoads $f $scripts)) { $todo.Enqueue($l) }
    }
    return @($seen.Keys)
}
# Luecken als Texte; leer = jeder Haken der Liste laeuft bei jeder Datei seiner Kette und seiner Daten, und process-test laeuft bei
# jeder Datei einer Kette (sonst kaeme ein neues Laden ohne diese Pruefung in den Commit).
function Get-ChainGaps([string]$PreCommit, $Hooks, [string]$OwnFilter) {
    foreach ($h in $Hooks.GetEnumerator()) {
        $block = @([regex]::Split($PreCommit, '(?m)^(?=\s*- (?:id|repo):)') | Where-Object { $_ -match "^\s*- id:\s*$([regex]::Escape($h.Key))\s" })
        if ($block.Count -ne 1) { "Haken $($h.Key): $($block.Count) Bloecke statt 1"; continue }
        $test = [regex]::Match($block[0], '(?m)^\s*entry:.*?(scripts/dev/[\w-]+_test\.ps1)').Groups[1].Value
        if (-not $test) { "Haken $($h.Key): startet keinen scripts/dev/*_test.ps1"; continue }
        $chain = Get-TestChain $test
        foreach ($c in $chain) { if (-not $OwnFilter -or $c -cnotmatch $OwnFilter) { "Haken process-test laeuft nicht bei $c (Kette von $($h.Key))" } }
        if ($block[0] -match '(?m)^\s*always_run:\s*true\s*$' -and $PreCommit -notmatch '(?m)^(exclude|files):') { continue }
        $rx = Get-HookFilter $PreCommit $h.Key
        $need = [System.Collections.Generic.List[string]]::new([string[]]$chain)
        foreach ($g in $h.Value) {
            $hit = @($tracked -cmatch (ConvertTo-CiGlobRegex $g))
            if (-not $hit.Count) { "Haken $($h.Key): Daten-Muster $g trifft keine getrackte Datei" }
            $need.AddRange([string[]]$hit)
        }
        $miss = @($need | Where-Object { -not $rx -or $_ -cnotmatch $rx })
        if ($miss.Count) { "Haken $($h.Key) laeuft nicht bei: $(($miss | Select-Object -First 5) -join ', ')$(if ($miss.Count -gt 5) { " (+$($miss.Count - 5))" })" }
    }
}
$gaps = @(Get-ChainGaps $precommit $ChainHooks $filter)
Check "haken_filter_decken_ladekette ($($ChainHooks.Count) Haken)" (-not $gaps.Count) ($gaps -join "`n")
$one = [ordered]@{ 'sprint-way-test' = $ChainHooks['sprint-way-test'] }
$wayFilter = Get-HookFilter $precommit 'sprint-way-test'
$cut = { param($new) $precommit.Replace("files: $wayFilter", "files: $new") }
foreach ($case in @(
        @{ n = 'ohne_bibliothek'; t = (& $cut '^scripts/dev/sprint_way_test\.ps1$'); e = 'scripts/lib/sprint_way.ps1' }
        @{ n = 'ohne_daten'; t = (& $cut '^scripts/.*$'); e = 'config/process.json' }
        @{ n = 'haken_fehlt'; t = ($precommit -replace '(?m)^(\s*- id:\s*)sprint-way-test\s*$', '$1sprint-way-x'); e = '0 Bloecke' }
        @{ n = 'exclude_fuer_alle'; t = "exclude: ^config/`n$precommit"; e = 'laeuft nicht bei' })) {
    $got = @(Get-ChainGaps $case.t $one $filter)
    Check "haken_filter_luecke $($case.n)" (@($got | Where-Object { $_ -like "*$($case.e)*" }).Count -gt 0) ($got -join "`n")
}
$got = @(Get-ChainGaps $precommit ([ordered]@{ 'sprint-way-test' = @('gibt/es/nicht/*.ps1') }) $filter)
Check 'haken_filter_luecke daten_muster_ohne_datei' (@($got | Where-Object { $_ -like '*trifft keine getrackte Datei*' }).Count -eq 1) ($got -join "`n")
$got = @(Get-ChainGaps $precommit $one '^scripts/dev/')
Check 'haken_filter_luecke process_test_laeuft_nicht' (@($got | Where-Object { $_ -like 'Haken process-test laeuft nicht bei scripts/lib/*' }).Count -gt 0) ($got -join "`n")
$got = @(Get-ChainGaps (& $cut "^x`n        always_run: true") $one $filter)
Check 'haken_filter always_run_deckt_alles' (-not $got.Count) ($got -join "`n")

# --- Abgleich mit der heutigen Sperre -----------------------------------------------------------------------------
# Solange ratchet_guard eigene Listen fuehrt: Die Zone in config/process.json darf nicht enger sein, die Grenz-Dateien muessen gleich sein. Ausgenommen die Uebergangs-Dateien
# (sessions.md, CLAUDE.md in Unterordnern): die nimmt ihr Paket hier heraus, bevor die Sperre nachzieht.
. (Join-Path $Root 'scripts/lib/ratchet.ps1')
$loose = @($tracked | Where-Object { (Test-RatchetRuleFile $_) -and $_ -cnotmatch '/CLAUDE\.md$|^docs/reference/sessions\.md$' -and -not (Test-ProtectedPath $_ $def) })
Check 'zone_deckt_regel_dateien_der_sperre' (-not $loose.Count) $loose
$guard = [regex]::Match([System.IO.File]::ReadAllText((Join-Path $Root 'scripts/ratchet_guard.ps1'), $u8), '(?m)^\$pattern = ''([^'']+)''').Groups[1].Value
$theirs = @(if ($guard) { $tracked -cmatch $guard })
$ours = @($tracked | Where-Object { Test-CiGlob $_ (Get-LimitFiles) })
Check 'grenz_dateien_wie_die_sperre' ($theirs.Count -and ($theirs -join "`n") -ceq ($ours -join "`n")) (Compare-Object $theirs $ours)
# Grenzen und Regel-Zeilen halten am Rechner nichts an (das Ja faellt bei GitHub, rule-changes): kein Haken und kein Hook ruft
# ratchet_guard ausser mit -Report, und der einzige Owner-Vermerk ist push (R12b).
$ratchetCalls = @(foreach ($f in @('.pre-commit-config.yaml') + @($tracked -cmatch '^\.claude/hooks/.*\.ps1$')) {
        foreach ($l in [System.IO.File]::ReadAllLines((Join-Path $Root $f), $u8)) {
            if ($l -match 'ratchet_guard\.ps1' -and $l -notmatch '-Report' -and ($f -ne '.pre-commit-config.yaml' -or $l -match '^\s*entry:')) { "${f}: $($l.Trim())" }
        }
    })
Check 'kein_haken_ruft_ratchet_guard_ohne_report' (-not $ratchetCalls.Count) $ratchetCalls
. (Join-Path $Root 'scripts/lib/owner_vermerk.ps1')
Check 'vermerk_arten_nur_push' ((@($script:OwnerVermerkArten) -join ',') -ceq 'push') $script:OwnerVermerkArten

# --- Gegenfaelle an verdorbenen Kopien ---------------------------------------------------------------------------
function Test-Red([string]$Name, [string]$Expect, [scriptblock]$Break, [string]$Settings = $settings, [string]$HookFilter = $filter, [string[]]$Files = $tracked) {
    $copy = Get-ProcessDef
    & $Break $copy
    $found = @(Get-ProcessProblems $copy $Files $Settings $HookFilter)
    Check "rot $Name" ([bool]($found -match $Expect)) $found
}
function Step($d, [string]$Id) { $d.phases.steps | Where-Object id -EQ $Id }
function Skill($d, [string]$Name) { $d.skills | Where-Object name -EQ $Name }
Test-Red 'doppelte_schritt_id' 'doppelte Kennung' { param($d) (Step $d 'work.2').id = 'work.1' }
Test-Red 'unbekannte_stufe' 'unbekannte Stufe' { param($d) (Step $d 'work.1').stage = @('sperre') }
Test-Red 'owner_ohne_weg' 'ohne owner_via' { param($d) (Step $d 'work.10').PSObject.Properties.Remove('owner_via') }
Test-Red 'unbekannter_weg' 'unbekannter Weg' { param($d) (Step $d 'work.10').owner_via = @('zuruf') }
Test-Red 'unbekannte_rolle' 'unbekannte Rolle' { param($d) (Step $d 'work.1').role = @('niemand') }
Test-Red 'ohne_stufe' 'ohne Stufe' { param($d) (Step $d 'work.1').PSObject.Properties.Remove('stage') }
Test-Red 'ohne_rolle' 'ohne Rolle' { param($d) (Step $d 'work.1').PSObject.Properties.Remove('role') }
Test-Red 'schritt_fehlt' '10 Schritte statt 11' { param($d) $w = $d.phases | Where-Object id -EQ 'work'; $w.steps = @($w.steps | Select-Object -Skip 1) }
Test-Red 'phase_fehlt' 'Phase fallback fehlt' { param($d) $d.phases = @($d.phases | Where-Object id -NE 'fallback') }
Test-Red 'modell_ohne_denkstufe' 'nur zusammen' { param($d) $d.roles.check.PSObject.Properties.Remove('effort') }
Test-Red 'open_ohne_paket' 'open nennt kein Paket' { param($d) (Step $d 'release.3') | Add-Member open 'Z9' -Force }
Test-Red 'skill_ohne_praefix' 'ohne Gruppen-Praefix' { param($d) (Skill $d 'build-feature').name = 'feature' }
Test-Red 'skill_mit_umlaut' 'nur a-z' { param($d) (Skill $d 'build-feature').name = 'build-feäture' }
Test-Red 'skill_doppelt' 'doppelter Name' { param($d) (Skill $d 'build-app').name = 'build-feature' }
Test-Red 'today_fehlt' 'gibt es nicht im Baum' { param($d) (Skill $d 'build-feature').today = @('gibt-es-nicht') }
Test-Red 'retired_ohne_paket' 'removed_by nennt kein Paket' { param($d) $d.retired[0].removed_by = 'Z9' }
Test-Red 'zone_ohne_datei' 'keine Datei im Baum' { param($d) $d.protected_zone.include[0].path = 'GIBTESNICHT.md' }
Test-Red 'until_ohne_paket' 'until nennt kein Paket' { param($d) $d.protected_zone.include[0] | Add-Member until 'Z9' -Force }
Test-Red 'announced_woanders' 'announced ist nur' { param($d) $d.protected_zone.include[0] | Add-Member announced $true }
Test-Red 'grenz_datei_fehlt' 'limit_files' { param($d) $d.limit_files += 'scripts/build/gibt*nicht.json' }
Test-Red 'hook_ausserhalb_der_zone' 'nicht in der Zone' { param($d) $d.protected_zone.include = @($d.protected_zone.include | Where-Object path -NE 'scripts/dev/answer_guard.ps1') }
Test-Red 'neuer_hook' 'ruft .*unbekannt\.ps1' { } -Settings ($settings -replace 'answer_guard\.ps1', 'unbekannt.ps1')
Test-Red 'nachgeladenes_ausserhalb' 'laedt scripts/lib/answer_guard\.ps1' { param($d) $d.protected_zone.include = @($d.protected_zone.include | Where-Object path -NE 'scripts/lib/answer_guard.ps1') }
Test-Red 'ueber_ecken_ausserhalb' 'live_read\.ps1 laedt scripts/lib/dotenv\.ps1' { param($d) $d.protected_zone.include = @($d.protected_zone.include | Where-Object path -NE 'scripts/lib/dotenv.ps1') }
Test-Red 'haken_filter_zu_eng' 'laeuft nicht bei' { } -HookFilter '^config/process\.json$'
Test-Red 'haken_fehlt' 'laeuft nicht bei' { } -HookFilter ''
Test-Red 'haken_mit_exclude' 'laeuft nicht bei' { } -HookFilter (Get-HookFilter ($precommit -replace '(?m)^(\s*)- id: process-test', "`$0`n        exclude: ^\.claude/"))
foreach ($line in 'stages: [post-merge]', 'stages: [pre-push]', 'types: [python]', 'exclude_types: [text]') {
    Test-Red "haken_mit '$line'" 'laeuft nicht bei' { } -HookFilter (Get-HookFilter ($precommit -replace '(?m)^(\s*)- id: process-test', "`$0`n        $line"))
}
# Stufe manual zaehlt: ci_prek_shard_test sichert, dass GitHub jeden manual-Haken faehrt.
Check 'haken_stufe_manual_zaehlt' ((Get-HookFilter "repos:`n  - repo: local`n    hooks:`n      - id: process-test`n        stages: [manual]`n        files: ^x`n") -ceq '^x') 'stages: [manual] muss den Filter liefern'
# Der Block endet auch am naechsten Repo: dessen Schluessel gehoeren nicht zum Haken.
$next = "repos:`n  - repo: local`n    hooks:`n      - id: process-test`n        files: ^x`n  - repo: local`n    types: [python]`n"
Check 'haken_block_endet_am_repo' ((Get-HookFilter $next) -ceq '^x') (Get-HookFilter $next)
Test-Red 'exclude_fuer_alle_haken' 'laeuft nicht bei' { } -HookFilter (Get-HookFilter "exclude: ^\.claude/`n$precommit")

Test-Red 'unbekanntes_modell' 'unbekanntes Modell' { param($d) $d.roles.check.model = 'gross' }
Test-Red 'unbekannte_denkstufe' 'unbekannte Denkstufe' { param($d) $d.roles.check.effort = 'viel' }
Test-Red 'hoechstzahl_null' 'max_sessions' { param($d) $d.limits.max_sessions = [long]0 }
Test-Red 'unbekannte_phase' 'unbekannte Phase' { param($d) $d.phases[0].id = 'vorspiel' }
Test-Red 'ohne_text' 'ohne Text' { param($d) (Step $d 'work.1').text = ' ' }
Test-Red 'weg_ohne_owner_stufe' 'owner_via ohne Stufe' { param($d) (Step $d 'work.1') | Add-Member owner_via @('card') }
Test-Red 'unbekannte_gruppe' 'unbekannte Gruppe' { param($d) (Skill $d 'build-feature').group = 'sonstiges' }
Test-Red 'on_demand_fehlt' 'on_demand fehlt' { param($d) (Skill $d 'build-feature').PSObject.Properties.Remove('on_demand') }
Test-Red 'retired_ohne_datei' 'retired gibt-es-nicht' { param($d) $d.retired += [pscustomobject]@{ today = 'gibt-es-nicht'; removed_by = 'G1' } }
Test-Red 'exclude_ohne_datei' 'Zone exclude' { param($d) $d.protected_zone.exclude += 'gibt*nicht' }
Test-Red 'announced_ist_da' 'announced entfernen' { param($d) $d.protected_zone.include | Where-Object path -EQ $Announced | Add-Member announced $true } -Files ($tracked + $Announced)
Test-Red 'kein_hook_skript' 'kein Hook-Skript' { } -Settings '{"hooks":{}}'
Test-Red 'knowledge_leer' 'knowledge: Liste' { param($d) $d.knowledge = @() }
Test-Red 'knowledge_ohne_datei' 'knowledge gibt' { param($d) $d.knowledge += 'gibt/**/nicht.md' }
Test-Red 'messung_fehlt' 'sprint_end_measure: Schluessel fehlt' { param($d) $d.PSObject.Properties.Remove('sprint_end_measure') }
Test-Red 'messung_owner_schwelle' 'worse: unbekanntes Feld owner_wait' { param($d) $d.sprint_end_measure.worse | Add-Member owner_wait 1 }
Test-Red 'messung_reihe_im_repo' 'series_file muss unter' { param($d) $d.sprint_end_measure.series_file = 'docs/fn_catalog.md' }
Test-Red 'gate_leer' 'github_gate: Liste' { param($d) $d.github_gate = @() }
Test-Red 'gate_doppelt' 'doppelter Check' { param($d) $d.github_gate += 'prek' }
Test-Red 'app_verbot_erlaubt' 'administration = write steht in allowed und in never' { param($d) $d.app_permissions.allowed.administration = 'write' }
Test-Red 'app_secrets_erlaubt' 'secrets = read steht in allowed und in never' { param($d) $d.app_permissions.allowed | Add-Member secrets 'read' }
Test-Red 'app_ohne_verbote' 'app, allowed und never' { param($d) $d.app_permissions.never = @() }
Test-Red 'app_unbekannte_stufe' 'erlaubt sind read und write' { param($d) $d.app_permissions.allowed.contents = 'admin' }
Test-Red 'ausnahme_dritte' 'statt genau 2' { param($d) $d.github_exceptions.bypass += [pscustomobject]@{ ruleset = 'main: no deletion'; actor = 'DeployKey' } }
Test-Red 'ausnahme_fuer_owner' 'erlaubt ist nur DeployKey' { param($d) $d.github_exceptions.bypass[0].actor = 'RepositoryRole' }
Test-Red 'ausnahme_regel_doppelt' 'Regel doppelt' { param($d) $d.github_exceptions.bypass[1].ruleset = $d.github_exceptions.bypass[0].ruleset }
Test-Red 'ausnahme_ohne_keyzahl' 'deploy_keys' { param($d) $d.github_exceptions.PSObject.Properties.Remove('deploy_keys') }
Test-Red 'policy_name' "Actions-Policy 'Erlaube alles'" { param($d) $d.github_exceptions.actions_policies[0].name = 'Erlaube alles' }
Test-Red 'policy_ziel_fehlt' "Ziel '.github/workflows/gibt-es-nicht.yml' ist kein Ablauf" { param($d) $d.github_exceptions.actions_policies[0].target = '.github/workflows/gibt-es-nicht.yml' }
Test-Red 'policy_ziel_kein_ablauf' "Ziel 'config/process.json' ist kein Ablauf" { param($d) $d.github_exceptions.actions_policies[0].target = 'config/process.json' }
Test-Red 'policy_ohne_ereignis' "Ereignis ''" { param($d) $d.github_exceptions.actions_policies[0].event = '' }
Test-Red 'policy_ohne_pruefweg' 'ohne Pruefweg' { param($d) $d.github_exceptions.actions_policies[0].check = ' ' }
Test-Red 'policy_doppelt' 'Actions-Policy doppelt' { param($d) $d.github_exceptions.actions_policies += $d.github_exceptions.actions_policies[0] }
Test-Red 'umgebung_ohne_refs' 'refs fehlen' { param($d) $d.github_environments[0].refs = @() }
Test-Red 'umgebung_doppelt' 'Umgebung doppelt' { param($d) $d.github_environments[1].name = $d.github_environments[0].name }
Test-Red 'umgebung_ohne_reviewer' 'reviewer fehlt' { param($d) $d.github_environments[0].PSObject.Properties.Remove('reviewer') }
Test-Red 'paket_admin' 'erlaubt sind read und write' { param($d) $d.github_packages[0].actions_access = 'admin' }
Test-Red 'pakete_fehlen' 'github_packages: Liste fehlt' { param($d) $d.PSObject.Properties.Remove('github_packages') }
function Kind($d, [string]$Name) { $d.way.kinds | Where-Object name -EQ $Name }
Test-Red 'oberflaechen_fehlen' 'surfaces: Liste fehlt' { param($d) $d.PSObject.Properties.Remove('surfaces') }
Test-Red 'oberflaeche_ohne_datei' 'keine Datei im Baum' { param($d) $d.surfaces[0].paths = @('gibt/**/nicht.json') }
Test-Red 'oberflaeche_doppelt' 'surfaces karten: doppelter Name' { param($d) $d.surfaces[0].name = 'karten' }
Test-Red 'oberflaeche_state_table_text' 'kein Wahrheitswert' { param($d) $d.surfaces[0].state_table = 'ja' }
Test-Red 'art_ohne_quelle' 'genau eines von paths' { param($d) (Kind $d 'rechnen').PSObject.Properties.Remove('paths') }
Test-Red 'art_zwei_quellen' 'genau eines von paths' { param($d) (Kind $d 'sichtbares') | Add-Member paths @('docs/site/**') -Force }
Test-Red 'art_pfad_ohne_datei' 'way anmeldung gibt' { param($d) (Kind $d 'anmeldung').paths += 'gibt/nicht.sh' }
Test-Red 'art_from_unbekannt' 'erlaubt sind surfaces und protected_zone' { param($d) (Kind $d 'sichtbares').from = 'knowledge' }
Test-Red 'art_from_quelle_fehlt' 'Quelle surfaces fehlt' { param($d) $d.PSObject.Properties.Remove('surfaces') }
Test-Red 'art_doppelt' 'way rechnen: doppelter Name' { param($d) (Kind $d 'datenbank').name = 'rechnen' }
Test-Red 'beleg_when_unbekannt' 'when immer ist weder' { param($d) $d.way.evidence[0].when = @('immer') }
Test-Red 'beleg_doppelt' 'way.evidence code: doppelt' { param($d) $d.way.evidence[1].check = 'code' }
Test-Red 'karte_when_unbekannt' 'way.plan_card: when teuer' { param($d) $d.way.plan_card.when = @('teuer') }
Test-Red 'karte_ohne_zeilen' 'plan_card: lines fehlen' { param($d) $d.way.plan_card.lines = @() }
function PlanEv($d) { $d.way.evidence | Where-Object check -EQ 'plan' }
Test-Red 'plan_nicht_immer' 'when always fehlt' { param($d) (PlanEv $d).when = @('risky') }
Test-Red 'plan_ohne_full_when' 'full_when fehlt' { param($d) (PlanEv $d).PSObject.Properties.Remove('full_when') }
Test-Red 'plan_full_when_unbekannt' 'full_when teuer ist weder' { param($d) (PlanEv $d).full_when = @('teuer') }
Test-Red 'full_when_fremde_pruefung' 'full_when gibt es nur bei der Pruefung plan' { param($d) $d.way.evidence[0] | Add-Member full_when @('risky') -Force }
Test-Red 'plan_zeilen_fehlen' 'way.plan_lines: Liste fehlt' { param($d) $d.way.PSObject.Properties.Remove('plan_lines') }
Test-Red 'plan_zeile_doppelt_in_karte' 'nicht zugleich in plan_card.lines' { param($d) $d.way.plan_lines = @('Kosten') }
Test-Red 'nachschau_punkt_fehlt' 'review_point.work_hours: fehlt' { param($d) $d.PSObject.Properties.Remove('review_point') }
Test-Red 'nachschau_punkt_null' 'review_point.quota_points: fehlt oder ist keine positive' { param($d) $d.review_point.quota_points = 0 }

# --- Tor: jeder Pflicht-Check hat eine Quelle im Baum ------------------------------------------------------------
$wfText = @(Get-ChildItem (Join-Path $Root '.github/workflows') -Filter *.yml | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName, $u8) }) -join "`n"
# Ein Check heisst wie sein Job (Schluessel unter jobs:) oder wie dessen name: (vier Leerzeichen tief, so rules.yml); ein Schritt-Name
# (- name:) ist kein Check.
function Test-GateSource([string]$Text, [string]$Gate) {
    $g = [regex]::Escape($Gate)
    return ($Text -match "(?m)^  $($g):\s*(#.*)?$" -or $Text -match "(?m)^    name:[ \t]*(['""]?)$g\1[ \t]*(#.*)?\r?$")
}
foreach ($g in $def.github_gate) {
    Check "tor_check_hat_quelle $g" (Test-GateSource $wfText $g)
}
# Ein Check-Name nur in Skript-Text (etwa ein PATCH-Koerper) ist keine Quelle: Ohne Job erfuellt ihn nichts.
Check 'tor_quelle_nicht_ueber_skript_text' (-not (Test-GateSource "`$body = @{ name = 'probe-check'; output = @{} }`n" 'probe-check')) $null
Check 'tor_quelle_ueber_job_name' (Test-GateSource "jobs:`n  compute:`n    name: probe-check`n" 'probe-check') $null
Check 'tor_quelle_nicht_ueber_schritt_name' (-not (Test-GateSource "jobs:`n  a:`n    steps:`n      - name: probe-check`n" 'probe-check')) $null
Check 'tor_rule_changes_aus_rules_yml' (Test-GateSource ([System.IO.File]::ReadAllText((Join-Path $Root '.github/workflows/rules.yml'), $u8)) 'rule-changes') $null
# Das Ziel jeder Actions-Policy laeuft auf genau dem Ereignis, das die Policy erlaubt (Schluessel unter on:).
function Test-WorkflowEvent([string]$Text, [string]$Event) { return ($Text -match "(?m)^  $([regex]::Escape($Event)):") }
foreach ($a in @($def.github_exceptions.actions_policies | Where-Object { $_ })) {
    Check "policy_ziel_nutzt_ereignis $($a.name)" (Test-WorkflowEvent ([System.IO.File]::ReadAllText((Join-Path $Root $a.target), $u8)) $a.event) $a
}
Check 'policy_ereignis_fehlt_im_ziel' (-not (Test-WorkflowEvent "on:`n  push:`n    branches: [main]`n" 'pull_request_target')) $null
Check 'work10_ohne_open' (-not (Step $def 'work.10').PSObject.Properties['open']) $null
# Der Weg zur Version steht: kein Schritt darf open C2 oder den Weg 'offen, C2' tragen.
Check 'kein_schritt_offen_c2' (-not @($def.phases.steps | Where-Object { "$($_.open)" -ceq 'C2' -or 'offen, C2' -cin @($_.owner_via) }).Count) $null
Check 'zurueckgehen_per_karte' ((@((Step $def 'fallback.bad_release').owner_via) -join ',') -ceq 'card') (Step $def 'fallback.bad_release')
$envRelease = $def.github_environments | Where-Object name -EQ 'release'
$envSign = $def.github_environments | Where-Object name -EQ 'release-sign'
Check 'umgebung_release_nur_main_mit_owner' ((@($envRelease.refs) -join ',') -ceq 'main' -and (@($envRelease.reviewer) -join ',') -ceq 'owner') $envRelease
Check 'umgebung_release_sign_nur_v' ((@($envSign.refs) -join ',') -ceq 'v*') $envSign
# Jede Umgebung der Liste nutzt ein Ablauf. Ein Job nennt sie einzeilig (environment: x) oder als Block (environment: und in der
# naechsten Zeile name: x, so pages.yml).
function Get-WorkflowEnvironments([string]$Text) {
    @([regex]::Matches($Text, '(?m)^[ \t]+environment:[ \t]*(?:([a-z0-9-]+)|\r?\n[ \t]+name:[ \t]*([a-z0-9-]+))[ \t]*\r?$') | ForEach-Object {
        if ($_.Groups[1].Success) { $_.Groups[1].Value } else { $_.Groups[2].Value }
    })
}
$wfEnvs = Get-WorkflowEnvironments $wfText
Check 'umgebung_in_block_form' (@(Get-WorkflowEnvironments "jobs:`n  deploy:`n    environment:`n      name: probe-block`n      url: x`n  sign:`n    environment: probe-zeile`n") -join ',' -ceq 'probe-block,probe-zeile') $null
Check 'umgebungen_der_liste_in_den_ablaeufen' (-not @($def.github_environments.name | Where-Object { $_ -cnotin $wfEnvs }).Count) $wfEnvs

$tmp = Join-Path ([IO.Path]::GetTempPath()) ('process_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
try {
    foreach ($case in @{ n = 'kaputtes_json'; t = [System.IO.File]::ReadAllText($file, $u8).TrimEnd().TrimEnd('}') }, @{ n = 'leere_datei'; t = '' }) {
        [System.IO.File]::WriteAllText($tmp, $case.t, $u8)
        $threw = $false; try { Get-ProcessDef $tmp | Out-Null } catch { $threw = $true }
        Check "rot $($case.n)" $threw
    }
} finally { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue }

if ($script:failed) { Write-Host "process_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'process_test: gruen' -ForegroundColor Green }
exit ([Math]::Min($script:failed, 255))
