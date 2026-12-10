#Requires -Version 7.6
# process_test.ps1 -- prueft die Ablauf-Datei config/process.json und ihren Leser scripts/lib/process.ps1: Form, eindeutige Kennungen,
# Verweise (Rollen, Skills, Pakete), die geschuetzte Zone gegen den getrackten Baum, gegen die Hook-Eintraege in
# .claude/settings.json und gegen den Dateifilter des Hakens process-test. Gegenfaelle laufen an verdorbenen Kopien.
# Usage: .\scripts\dev\process_test.ps1   Exit-Code = Anzahl roter Faelle. Kein Netz, kein Docker.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$Root = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$u8 = [System.Text.UTF8Encoding]::new($false)
. (Join-Path $Root 'scripts/lib/process.ps1')
$script:failed = 0

function Check([string]$Name, [bool]$Ok, $Detail) {
    if ($Ok) { Write-Host "[PASS] $Name" }
    else { Write-Host "[FAIL] $Name" -ForegroundColor Red; if ($Detail) { Write-Host ($Detail | Out-String) }; $script:failed++ }
}

# Sollwerte: Schritte je Phase und die Pakete, auf die until, open und removed_by zeigen duerfen.
$PhaseCounts = [ordered]@{ sprint_start = 5; work = 10; release = 6; sprint_end = 7; special = 9; fallback = 8 }
$Packages = 'A1', 'A2', 'A3', 'B1', 'C1', 'C2', 'D1', 'D2', 'D3', 'D4', 'E1', 'E2', 'E3', 'E4', 'F1', 'G1', 'H1', 'I1'
$Groups = 'sprint', 'bau', 'prüfung', 'routine', 'besondere'
$Announced = 'config/standing-approvals.md'
$OpenVia = 'offen, C2'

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
            foreach ($v in $s.owner_via) { if ($v -cnotin $Def.owner_via -and $v -cne $OpenVia) { "Schritt $($s.id): unbekannter Weg $v" } }
            if ($s.PSObject.Properties['open'] -and $s.open -cnotin $Packages) { "Schritt $($s.id): open nennt kein Paket: $($s.open)" }
        }
    }

    $inTree = { param($n) ".claude/skills/$n/SKILL.md" -cin $Tracked -or ".claude/agents/$n.md" -cin $Tracked }
    $names = @{}
    foreach ($k in $Def.skills) {
        if ($names.ContainsKey($k.name)) { "Skill $($k.name): doppelter Name" }
        $names[$k.name] = $true
        if ($k.group -cnotin $Groups) { "Skill $($k.name): unbekannte Gruppe $($k.group)" }
        elseif ($k.group -cne 'besondere' -and -not $k.name.StartsWith("$($k.group)-", [StringComparison]::Ordinal)) { "Skill $($k.name): ohne Gruppen-Praefix $($k.group)-" }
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
    foreach ($g in $Def.limit_files) { if (-not (& $anyFile $g)) { "limit_files $g`: keine Datei im Baum" } }

    # Jedes Skript, das ein Hook-Eintrag nennt, gehoert zur Zone: sonst liesse sich eine Sperre ausserhalb davon aendern.
    $hookScripts = @(foreach ($event in ($Settings | ConvertFrom-Json).hooks.PSObject.Properties) {
            foreach ($command in $event.Value.hooks.command) {
                foreach ($m in [regex]::Matches($command, '[^\s"'']+\.(?:ps1|sh|js|py|cmd)\b')) { $m.Value -replace '^\$\{?CLAUDE_PROJECT_DIR\}?/', '' }
            }
        }) | Sort-Object -Unique
    if (-not $hookScripts.Count) { 'settings.json: kein Hook-Skript erkannt' }
    foreach ($h in $hookScripts) { if (-not (Test-ProtectedPath $h $Def)) { "settings.json ruft $h auf, das nicht in der Zone liegt" } }

    # Der Haken muss bei jeder Datei der Zone anlaufen, sonst wirkt die Pruefung beim Commit nicht.
    $mustTrigger = @('config/process.json', 'scripts/lib/process.ps1', 'scripts/dev/process_test.ps1', '.claude/settings.json', $Announced)
    $z = Get-ProtectedRegex $Def
    $mustTrigger += @(@($Tracked -match $z.Include) -notmatch $z.Exclude)
    $mustTrigger += @($Tracked -cmatch (@($Def.limit_files | ForEach-Object { ConvertTo-CiGlobRegex $_ }) -join '|'))
    $missed = @($mustTrigger | Sort-Object -Unique | Where-Object { -not $HookFilter -or $_ -cnotmatch $HookFilter })
    if ($missed.Count) { "Haken process-test laeuft nicht bei: $(($missed | Select-Object -First 5) -join ', ')" }
}

$tracked = @(git -C $Root -c core.quotepath=off ls-files)
if ($LASTEXITCODE -ne 0) { Write-Host '[FAIL] git ls-files nicht lesbar' -ForegroundColor Red; exit 1 }
$settings = [System.IO.File]::ReadAllText((Join-Path $Root '.claude/settings.json'), $u8)
$precommit = [System.IO.File]::ReadAllText((Join-Path $Root '.pre-commit-config.yaml'), $u8)
$block = @([regex]::Split($precommit, '(?m)^(?=\s*- id:)') | Where-Object { $_ -match '^\s*- id:\s*process-test\s' })
$filter = if ($block.Count -eq 1) { [regex]::Match($block[0], '(?m)^\s*files:[ \t]*([^\r\n]+?)\s*$').Groups[1].Value } else { '' }
$file = Join-Path $Root 'config/process.json'

# --- die echte Datei ----------------------------------------------------------------------------------------------
$def = Get-ProcessDef
$problems = @(Get-ProcessProblems $def $tracked $settings $filter)
Check 'datei_ohne_verstoss' (-not $problems.Count) $problems

# --- Lesen: Weg eines Arbeitspakets, Rollen, Hoechstzahl ---------------------------------------------------------
$way = @(($def.phases | Where-Object id -EQ 'work').steps)
Check 'weg_lesbar' ($way.Count -eq 10 -and $way[0].id -eq 'work.1' -and $way[9].id -eq 'work.10') $way.id
Check 'rolle_mit_modell' ((Get-ProcessRole 'sprint_lead').model -eq 'opus' -and (Get-ProcessRole 'sprint_lead').effort -eq 'high') (Get-ProcessRole 'sprint_lead')
$unknown = $false; try { Get-ProcessRole 'gibt_es_nicht' | Out-Null } catch { $unknown = $true }
Check 'unbekannte_rolle_wirft' $unknown
Check 'hoechstzahl' ($def.limits.max_sessions -eq 5) $def.limits
Check 'grenz_dateien' ('scripts/build/size_budget.json' -in (Get-LimitFiles)) (Get-LimitFiles)
Check 'zone_mit_uebergang' (@((Get-ProtectedZone).include | Where-Object until).Count -gt 0) (Get-ProtectedZone).include

# --- Test-ProtectedPath -------------------------------------------------------------------------------------------
foreach ($p in 'CLAUDE.md', '.github/workflows/ci.yml', 'scripts/dev/answer_guard.ps1', 'scripts/CLAUDE.md', 'tests/CLAUDE.md', 'scripts\CLAUDE.md', './claude.md', '.claude/./settings.json', 'scripts//lib/process.ps1') {
    Check "geschuetzt $p" (Test-ProtectedPath $p)
}
foreach ($p in 'scripts/dev/process_test.ps1', 'docs/reference/scripts.md', 'tests/mock_llm/server.js', 'README.md') {
    Check "frei $p" (-not (Test-ProtectedPath $p))
}
foreach ($p in (Join-Path $Root 'CLAUDE.md'), 'docs/../CLAUDE.md', 'CLAUDE.md.', 'CLAUDE.md ', '') {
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

# --- Abgleich mit der heutigen Sperre -----------------------------------------------------------------------------
# Solange ratchet_guard eigene Listen fuehrt: Die Zone in config/process.json darf nicht enger sein, die Grenz-Dateien muessen gleich sein. Ausgenommen die Uebergangs-Dateien
# (sessions.md, CLAUDE.md in Unterordnern): die nimmt ihr Paket hier heraus, bevor die Sperre nachzieht.
. (Join-Path $Root 'scripts/lib/ratchet.ps1')
$loose = @($tracked | Where-Object { (Test-RatchetRuleFile $_) -and $_ -cnotmatch '/CLAUDE\.md$|^docs/reference/sessions\.md$' -and -not (Test-ProtectedPath $_ $def) })
Check 'zone_deckt_regel_dateien_der_sperre' (-not $loose.Count) $loose
$guard = [regex]::Match([System.IO.File]::ReadAllText((Join-Path $Root 'scripts/ratchet_guard.ps1'), $u8), '(?m)^\$pattern = ''([^'']+)''').Groups[1].Value
$theirs = if ($guard) { @($tracked -cmatch $guard) } else { @() }
$ours = @($tracked | Where-Object { Test-CiGlob $_ (Get-LimitFiles) })
Check 'grenz_dateien_wie_die_sperre' ($theirs.Count -and ($theirs -join "`n") -ceq ($ours -join "`n")) (Compare-Object $theirs $ours)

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
Test-Red 'schritt_fehlt' '9 Schritte statt 10' { param($d) $w = $d.phases | Where-Object id -EQ 'work'; $w.steps = @($w.steps | Select-Object -Skip 1) }
Test-Red 'phase_fehlt' 'Phase fallback fehlt' { param($d) $d.phases = @($d.phases | Where-Object id -NE 'fallback') }
Test-Red 'modell_ohne_denkstufe' 'nur zusammen' { param($d) $d.roles.check.PSObject.Properties.Remove('effort') }
Test-Red 'open_ohne_paket' 'open nennt kein Paket' { param($d) (Step $d 'work.10').open = 'Z9' }
Test-Red 'skill_ohne_praefix' 'ohne Gruppen-Praefix' { param($d) (Skill $d 'bau-weg').name = 'weg' }
Test-Red 'skill_doppelt' 'doppelter Name' { param($d) (Skill $d 'bau-app').name = 'bau-weg' }
Test-Red 'today_fehlt' 'gibt es nicht im Baum' { param($d) (Skill $d 'bau-weg').today = @('gibt-es-nicht') }
Test-Red 'retired_ohne_paket' 'removed_by nennt kein Paket' { param($d) $d.retired[0].removed_by = 'Z9' }
Test-Red 'zone_ohne_datei' 'keine Datei im Baum' { param($d) $d.protected_zone.include[0].path = 'GIBTESNICHT.md' }
Test-Red 'until_ohne_paket' 'until nennt kein Paket' { param($d) ($d.protected_zone.include | Where-Object until | Select-Object -First 1).until = 'Z9' }
Test-Red 'announced_woanders' 'announced ist nur' { param($d) $d.protected_zone.include[0] | Add-Member announced $true }
Test-Red 'grenz_datei_fehlt' 'limit_files' { param($d) $d.limit_files += 'scripts/build/gibt*nicht.json' }
Test-Red 'hook_ausserhalb_der_zone' 'nicht in der Zone' { param($d) $d.protected_zone.include = @($d.protected_zone.include | Where-Object path -NE 'scripts/dev/answer_guard.ps1') }
Test-Red 'neuer_hook' 'ruft .*unbekannt\.ps1' { } -Settings ($settings -replace 'answer_guard\.ps1', 'unbekannt.ps1')
Test-Red 'haken_filter_zu_eng' 'laeuft nicht bei' { } -HookFilter '^config/process\.json$'
Test-Red 'haken_fehlt' 'laeuft nicht bei' { } -HookFilter ''

Test-Red 'unbekanntes_modell' 'unbekanntes Modell' { param($d) $d.roles.check.model = 'gross' }
Test-Red 'unbekannte_denkstufe' 'unbekannte Denkstufe' { param($d) $d.roles.check.effort = 'viel' }
Test-Red 'hoechstzahl_null' 'max_sessions' { param($d) $d.limits.max_sessions = [long]0 }
Test-Red 'unbekannte_phase' 'unbekannte Phase' { param($d) $d.phases[0].id = 'vorspiel' }
Test-Red 'ohne_text' 'ohne Text' { param($d) (Step $d 'work.1').text = ' ' }
Test-Red 'weg_ohne_owner_stufe' 'owner_via ohne Stufe' { param($d) (Step $d 'work.1') | Add-Member owner_via @('card') }
Test-Red 'unbekannte_gruppe' 'unbekannte Gruppe' { param($d) (Skill $d 'bau-weg').group = 'sonstiges' }
Test-Red 'on_demand_fehlt' 'on_demand fehlt' { param($d) (Skill $d 'bau-weg').PSObject.Properties.Remove('on_demand') }
Test-Red 'retired_ohne_datei' 'retired gibt-es-nicht' { param($d) $d.retired[0].today = 'gibt-es-nicht' }
Test-Red 'exclude_ohne_datei' 'Zone exclude' { param($d) $d.protected_zone.exclude += 'gibt*nicht' }
Test-Red 'announced_ist_da' 'announced entfernen' { } -Files ($tracked + 'config/standing-approvals.md')
Test-Red 'kein_hook_skript' 'kein Hook-Skript' { } -Settings '{"hooks":{}}'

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
