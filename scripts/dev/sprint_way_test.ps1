#Requires -Version 7.6
# sprint_way_test.ps1 -- prueft den Weg eines Arbeitspakets (scripts/lib/sprint_way.ps1) gegen die echte Ablauf-Datei: Arten,
# Form der Pruefung Plan (kurz/voll), riskant, added nur fuer neue Dateien, Beleg-Pflicht je when, Umfang einer Code-Pruefung, Plan-Zeilen und die
# Aufloesung der Brief-Muster gegen einen Commit (Wegwerf-Repo). Kein Docker, kein Netz.
# Usage: .\scripts\dev\sprint_way_test.ps1 [-ProcessFile <datei>]   Exit-Code = Anzahl roter Faelle.
#        -ProcessFile: Ablauf-Datei statt config/process.json, etwa eine Kopie mit way und surfaces, solange der Stand sie nicht traegt.
param([string]$ProcessFile)
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\sprint_way.ps1')
$def = if ($ProcessFile) { Get-ProcessDef (Resolve-Path -LiteralPath $ProcessFile).Path } else { Get-ProcessDef }

function F([string]$Path, [string]$Status = 'M') { return [pscustomobject]@{ Path = $Path; Status = $Status } }
function Get-W([object[]]$Files) { return (Get-SprintWay $def $Files) }
function Get-KindNames($W) { return (@($W.Kinds | ForEach-Object Name) -join ',') }

# --- Weg je Art ---
$w = Get-W @((F 'scripts/dev/neu.ps1' 'A'), (F 'docs/reference/scripts.md'))  # lint-ignore: erfundener Pfad
Assert-That (-not $w.Normal -and -not $w.Risky -and ($w.Checks -join ',') -eq 'code,plan' -and -not $w.PlanCard -and $w.PlanForm -ceq 'short') '01_ohne_art_plan_kurz'
$w = Get-W @(F 'packages/finance/db/migrations/R__fn_demo.sql')  # lint-ignore: erfundener Pfad
Assert-That ($w.Normal -and $w.Risky -and (Get-KindNames $w) -eq 'rechnen,datenbank' -and $w.PlanCard -and ($w.Checks -join ',') -eq 'code,plan' -and $w.PlanForm -ceq 'full') '02_rechnen_riskant_plan_voll'
$w = Get-W @(F 'packages/finance/db/migrations/V100__demo.sql' 'A')  # lint-ignore: erfundener Pfad
Assert-That ($w.Risky -and (Get-KindNames $w) -eq 'datenbank') '03_datenbank'
$w = Get-W @(F 'provisioning/templates/Caddyfile.tpl')
Assert-That ($w.Risky -and (Get-KindNames $w) -eq 'anmeldung') '04_anmeldung'
$w = Get-W @(F 'packages/demo/build/workflows/core.demo.ps1')  # lint-ignore: erfundener Pfad
Assert-That ($w.Normal -and -not $w.Risky -and (Get-KindNames $w) -eq 'ablaeufe' -and -not $w.PlanCard) '05_ablaeufe_nicht_riskant'
$w = Get-W @(F 'packages/core/build/workflows/orchestrator/callbacks.ps1')
Assert-That ($w.Risky -and (Get-KindNames $w) -eq 'anmeldung,ablaeufe,dispatcher') '06_knopf_pruefung_riskant'
$w = Get-W @(F 'packages/demo/build/workflows/agent.demo.ps1')  # lint-ignore: erfundener Pfad
Assert-That (-not $w.Risky -and (Get-KindNames $w) -eq 'ablaeufe') '07_agent_geaendert_nicht_neu'
$w = Get-W @(F 'packages/demo/build/workflows/agent.demo.ps1' 'A')  # lint-ignore: erfundener Pfad
Assert-That ($w.Risky -and (Get-KindNames $w) -eq 'ablaeufe,agent') '08_agent_neu_riskant'
$w = Get-W @(F 'packages/demo/build/workflows/tools/neu.ps1' 'A')  # lint-ignore: erfundener Pfad
Assert-That ($w.Risky -and (Get-KindNames $w) -eq 'ablaeufe,werkzeug' -and ($w.Checks -join ',') -eq 'code,plan,paritaet') '09_werkzeug_neu'
$w = Get-W @(F 'packages/demo/manifest.json' 'A')  # lint-ignore: erfundener Pfad
Assert-That (-not $w.Risky -and (Get-KindNames $w) -eq 'paket' -and ($w.Checks -join ',') -eq 'code,plan,paritaet' -and $w.PlanForm -ceq 'short') '10_paket_neu'
$w = Get-W @(F 'packages/demo/manifest.json')  # lint-ignore: erfundener Pfad
Assert-That (-not $w.Normal -and ($w.Checks -join ',') -eq 'code,plan') '11_manifest_geaendert_ohne_art'
$w = Get-W @(F 'packages/core/locales/de.json')
Assert-That ((Get-KindNames $w) -eq 'sichtbares' -and $w.StateTable -and ($w.Checks -join ',') -eq 'code,plan,sicht' -and -not $w.PlanCard -and $w.PlanForm -ceq 'short') '12_textkatalog_zustands_tabelle_kurz'
$w = Get-W @(F 'docs/site/content/seite.md')  # lint-ignore: erfundener Pfad
Assert-That ((Get-KindNames $w) -eq 'sichtbares' -and -not $w.StateTable -and ($w.Checks -join ',') -eq 'code,plan,sicht') '13_doku_seite_ohne_zustands_tabelle'
$w = Get-W @(F 'scripts/dev/answer_guard.ps1')
Assert-That ((Get-KindNames $w) -eq 'regeln,guard' -and $w.Risky -and $w.PlanForm -ceq 'full' -and $w.PlanCard) '14_sperre_aus_zone_riskant'
$w = Get-W @(F 'docs/reference/sessions.md')
Assert-That ((Get-KindNames $w) -eq 'regeln' -and -not $w.Risky) '14f_regel_text_aus_zone_nicht_riskant'
# Text einer Version (steht auf der Update-Karte im Chat): Nutzer-Text mit Beleg Sicht und Laien, ohne Zustands-Tabelle. Maschinen-Datei und Ordner-Beschreibung nicht.
$w = Get-W @(F 'docs/releases/v0.58.0.md')
Assert-That ((Get-KindNames $w) -eq 'sichtbares' -and -not $w.StateTable -and ($w.Checks -join ',') -eq 'code,plan,sicht' -and -not $w.Risky) '14b_versionstext_ist_nutzer_text'
$w = Get-W @(F 'docs/releases/v0.58.0-rc.1.md' 'A')
Assert-That ((Get-KindNames $w) -eq 'sichtbares' -and ($w.Checks -join ',') -eq 'code,plan,sicht') '14c_vorab_version_ist_nutzer_text'
$w = Get-W @((F 'docs/releases/v0.58.0.paid.json'), (F 'docs/releases/README.md'))
Assert-That (-not $w.Normal -and ($w.Checks -join ',') -eq 'code,plan') '14d_maschinen_datei_und_readme_ohne_art'
Assert-That ((Test-SprintCheckFile $def 'sicht' 'docs/releases/v0.58.0.md') -and -not (Test-SprintCheckFile $def 'sicht' 'docs/releases/v0.58.0.paid.json')) '14e_umfang_sicht_nur_der_text'
# Ein Test ausserhalb der Zone, aus der Ablauf-Datei bestimmt: Ein fest genannter wandert sonst mit jeder Zonen-Erweiterung hinein.
$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
$tests = [System.Collections.Generic.List[string]]::new([string[]]@(& git -C $repoRoot ls-files ':(glob)scripts/dev/*_test.ps1'))
$tests.Sort([System.StringComparer]::Ordinal)
$freeTest = $null
foreach ($t in $tests) { if (-not (Test-ProtectedPath $t $def) -and $t -notmatch 'lint') { $freeTest = $t; break } }  # ein Lint-Test ist zugleich checker
Assert-That ([bool]$freeTest) '15_vorbedingung_freier_test_gefunden'
$w = Get-W @(F "$freeTest")
Assert-That ((Get-KindNames $w) -eq 'test-case' -and -not $w.Risky -and $w.PlanForm -ceq 'short') "15_zone_ausnahme_test_ist_fall ($freeTest)"
$zoneTest = $null
foreach ($t in $tests) { if (Test-ProtectedPath $t $def) { $zoneTest = $t; break } }
$w = Get-W @(F "$zoneTest")
Assert-That ($zoneTest -and $w.Risky -and (Get-KindNames $w) -eq 'regeln,guard,test-case') "15b_test_in_der_zone_sperre_und_fall ($zoneTest)"
$w = Get-W @(F 'Packages/Finance/DB/x.sql')  # lint-ignore: erfundener Pfad
Assert-That ($w.Risky -and (Get-KindNames $w) -eq 'datenbank') '16_gross_klein_egal'
$w = Get-W @()
Assert-That (-not $w.Normal -and ($w.Checks -join ',') -eq 'code,plan' -and $w.PlanForm -ceq 'short') '17_leer'
$txt = (Format-SprintWay (Get-W @(F 'packages/finance/db/migrations/R__fn_demo.sql'))) -join "`n"  # lint-ignore: erfundener Pfad
Assert-That ($txt -match 'Plan ablegen' -and $txt -match 'Prüfung Plan: voll' -and $txt -match 'rechnen \(riskant\)' -and $txt -match 'Riskant: ja \(rechnen, datenbank\)') '18_text'
$txt = (Format-SprintWay (Get-W @(F 'docs/reference/scripts.md'))) -join "`n"
Assert-That ($txt -match 'Plan ablegen' -and $txt -match 'Prüfung Plan: kurz' -and $txt -notmatch 'Kleiner Weg') '18b_text_ohne_art_plan_kurz'
$txt = (Format-SprintWay (Get-W @(F 'packages/core/locales/de.json'))) -join "`n"
Assert-That ($txt -match 'Prüfung Plan: kurz' -and $txt -match 'Zustands-Tabelle' -and $txt -notmatch 'Fall-Beleg') '18c_text_kurz_mit_zustands_tabelle'
$txt = (Format-SprintWay (Get-W @(F 'tests/db/demo/test_fn_demo.sql' 'A'))) -join "`n"  # lint-ignore: erfundener Pfad
Assert-That ($txt -match 'Fall-Beleg: ja' -and $txt -match 'sprint_evidence\.ps1 -TestFile') '18d_text_fall_beleg'

# --- Verteiler, Gateway, Sperren, Faelle ---
foreach ($p in 'packages/core/build/workflows/agent.orchestrator.ps1', 'packages/core/build/workflows/agent.sub_dispatch_tool.ps1', 'packages/core/build/workflows/core.sub_send_messages.ps1', 'packages/core/workflows/OXCkBEPjtixssZXK-core.sub_send_messages.json') {
    $w = Get-W @(F $p)
    Assert-That ($w.Risky -and (Get-KindNames $w) -eq 'ablaeufe,dispatcher' -and $w.PlanForm -ceq 'full') "27_verteiler_riskant ($p)"
}
$w = Get-W @(F 'packages/core/contexts/orchestrator_agent_instructions.md')
Assert-That ($w.Risky -and (Get-KindNames $w) -eq 'dispatcher') '27b_verteiler_kontext_riskant'
$w = Get-W @(F 'provisioning/llm_gateway/server.js')
Assert-That ($w.Risky -and (Get-KindNames $w) -eq 'gateway' -and $w.PlanCard) '28_gateway_riskant'
foreach ($p in '.claude/hooks/demo_guard.ps1', 'scripts/lib/rule_guards.ps1', '.github/workflows/ci.yml', '.pre-commit-config.yaml') {  # lint-ignore: erfundener Pfad
    $w = Get-W @(F $p)
    Assert-That ($w.Risky -and @($w.RiskyKinds) -ccontains 'guard') "29_sperre_riskant ($p)"
}
$w = Get-W @(F '.claude/skills/demo/SKILL.md' 'A')  # lint-ignore: erfundener Pfad
Assert-That ((Get-KindNames $w) -eq 'regeln' -and -not $w.Risky) '30_skill_nur_regeln'
foreach ($p in 'scripts/lib/demo_lint_rules.ps1', 'scripts/doc_lint.ps1', 'scripts/lib/paid_guard.ps1', 'scripts/pre_push_check.ps1', 'scripts/dev/commit_checked.ps1') {  # lint-ignore: erfundener Pfad
    $w = Get-W @(F $p)
    Assert-That ($w.Risky -and @($w.RiskyKinds) -ccontains 'checker' -and @($w.RiskyKinds) -cnotcontains 'guard') "31_waechter_nach_muster ($p)"
}
foreach ($p in 'tests/db/core/test_fn_demo.sql', 'tests/agent/core/demo_cases.json', 'tests/cards/demo.test.mjs', 'tests/mock_llm/scenarios_demo.json', 'scripts/dev/demo_test_teil.ps1') {  # lint-ignore: erfundener Pfad
    $w = Get-W @(F $p 'A')
    Assert-That ((Get-KindNames $w) -eq 'test-case' -and -not $w.Risky) "32_fall_datei ($p)"
}
foreach ($p in 'tests/fixtures/demo.json', 'tests/mock_llm/server.js', 'tests/util/demo_allowlist.json', 'tests/README.md') {  # lint-ignore: erfundener Pfad
    $w = Get-W @(F $p)
    Assert-That (@($w.Kinds | ForEach-Object Name) -cnotcontains 'test-case') "33_keine_fall_datei ($p)"
}
$w = Get-W @(F 'tests/db/core/test_fn_demo.sql' 'D')  # lint-ignore: erfundener Pfad
Assert-That ((Get-KindNames $w) -eq 'test-case') '34_geloeschte_fall_datei_bleibt_art'
# except greift nur bei Dateien; ein Brief-Muster mit * in der Zone bleibt guard (eine Art zu viel kostet nur eine Pruefung).
$repoKnown0 = [System.Collections.Generic.HashSet[string]]::new([string[]]@(& git -C (Join-Path $PSScriptRoot '..\..') -c core.quotepath=false ls-tree -r --name-only HEAD), [System.StringComparer]::OrdinalIgnoreCase)
$w = Get-W @([pscustomobject]@{ Path = '.claude/skills/**'; Status = 'A'; Glob = $true; Known = $repoKnown0 })
Assert-That ($w.Risky -and @($w.RiskyKinds) -ccontains 'guard') '35_brief_muster_in_der_zone_bleibt_sperre'
$copy = $def | ConvertTo-Json -Depth 30 | ConvertFrom-Json
@($copy.way.kinds | Where-Object name -CEQ 'guard')[0].except = @()
$msg = $null; try { $null = Get-SprintWay $copy @() } catch { $msg = "$_" }
Assert-That ($msg -match 'except') '36_leeres_except_laut'

# --- Umfang einer Code-Pruefung ---
Assert-That ((Test-SprintCheckFile $def 'code' 'irgendwas.txt') -and (Test-SprintCheckFile $def 'sicht' 'docs/site/x.md') -and -not (Test-SprintCheckFile $def 'sicht' 'scripts/x.ps1')) '19_umfang_code_sicht'  # lint-ignore: erfundener Pfad
Assert-That ((Test-SprintCheckFile $def 'paritaet' 'packages/core/build/workflows/tools/alt.ps1') -and (Test-SprintCheckFile $def 'paritaet' 'packages/x/manifest.json') -and -not (Test-SprintCheckFile $def 'paritaet' 'docs/site/x.md')) '20_umfang_paritaet_auch_bestand'  # lint-ignore: erfundener Pfad
$msg = $null; try { $null = Test-SprintCheckFile $def 'gibtsnicht' 'x' } catch { $msg = "$_" }
Assert-That ($msg -match 'nicht in way.evidence') '21_umfang_unbekannte_pruefung'

# --- Plan-Zeilen ---
$l = Get-SprintPlanLines "# P`nKosten: keine (keine bezahlte Suite)`nAbweichung: etwas anders`n" $def
Assert-That ((Test-SprintPlanLineNone $l['Kosten']) -and -not (Test-SprintPlanLineNone $l['Abweichung'])) '22_zeilen_keine_und_etwas'
$l = Get-SprintPlanLines "# P`nKosten: 2 Euro`nAbweichungen gibt es keine`n" $def
Assert-That (-not (Test-SprintPlanLineNone $l['Kosten']) -and $null -eq $l['Abweichung']) '23_zeile_fehlt_null'
# Jede Form einer Plan-Zeile: eingerueckt, fett, Aufzaehlung, Tabelle.
$fancy = "# P`n  vorhandenes: scripts/lib/x.ps1`n- **Fällt zuerst weg:** Teil 2`n| Kosten | 2 Euro |`n> **Abweichung**: keine`n"
$miss = @(Get-SprintPlanMissing $fancy $def)
$l = Get-SprintPlanLines $fancy $def
Assert-That (-not $miss.Count -and $l['Kosten'] -ceq '2 Euro' -and $l['Abweichung'] -ceq 'keine') "23d_zeilen_in_den_formen_des_hooks ($($miss -join ','); $($l['Kosten']); $($l['Abweichung']))"
# Pflicht-Zeilen beim Ablegen: plan_card.lines und plan_lines; das Ja des Owners haengt nur an plan_card.lines.
$miss = @(Get-SprintPlanMissing "# P`nKosten: keine`nAbweichung: keine`n" $def)
Assert-That (($miss -join ',') -ceq 'Vorhandenes,Fällt zuerst weg') "23b_pflicht_zeilen_fehlen ($($miss -join ','))"
$miss = @(Get-SprintPlanMissing "# P`nVorhandenes: scripts/lib/x.ps1`nFällt zuerst weg: Teil 2`nKosten: keine`nAbweichung: keine`n" $def)
$l = Get-SprintPlanLines "# P`nVorhandenes: scripts/lib/x.ps1`nKosten: keine`nAbweichung: keine`n" $def
Assert-That (-not $miss.Count -and (@($l.Keys) -join ',') -ceq 'Kosten,Abweichung') '23c_pflicht_zeilen_da_karte_nur_kosten_abweichung'

# --- Muster, die erst entstehende Dateien meinen ---
$ov = @(
    @('packages/core/build/workflows/tools/*.ps1', 'packages/*/build/workflows/tools/*.ps1', $true), @('packages/core/build/workflows/**', 'packages/*/build/workflows/agent.*.ps1', $true)
    @('packages/**/manifest.json', 'packages/*/manifest.json', $true), @('a/**/b', 'a/b', $true), @('Packages/X/**', 'packages/*/manifest.json', $true)
    @('docs/**', 'packages/*/manifest.json', $false), @('scripts/dev/*.ps1', 'scripts/dev/x/*.ps1', $false), @('scripts/dev/sprint_*.ps1', '.claude/hooks/**', $false)
    @('a/**/b', 'a/xb', $false), @('a/**/b', 'a/x/y/b', $true), @('**/x.md', 'dx.md', $false), @('**/x.md', 'x.md', $true)
)
$bad = @($ov | Where-Object { (Test-SprintGlobOverlap $_[0] $_[1]) -ne $_[2] } | ForEach-Object { "$($_[0]) ~ $($_[1])" })
Assert-That (-not $bad.Count) '26b_muster_ueberlappung'
if ($bad.Count) { Write-Host "         falsch: $($bad -join ', ')" }
# Known wie in Resolve-SprintBriefFiles: die Dateien dieses Stands (vorhandene Werkzeuge und Skripte zaehlen nicht als neu).
$repoKnown = [System.Collections.Generic.HashSet[string]]::new([string[]]@(& git -C (Join-Path $PSScriptRoot '..\..') -c core.quotepath=false ls-tree -r --name-only HEAD), [System.StringComparer]::OrdinalIgnoreCase)
$w = Get-W @([pscustomobject]@{ Path = 'packages/core/build/workflows/tools/*.ps1'; Status = 'A'; Glob = $true; Known = $repoKnown })
Assert-That ($w.Risky -and (Get-KindNames $w) -eq 'ablaeufe,werkzeug') '26c_muster_fuer_neues_werkzeug'
$neuGlob = 'scripts/dev/neu_werkzeug_*.ps1'  # lint-ignore: erfundenes Muster
$zoneHit = @((Get-ProtectedZone $def).include.path | Where-Object { $_ -and (Test-SprintMatch $neuGlob @("$_") $true $repoKnown) })
Assert-That (-not $zoneHit.Count) "26d_vorbedingung_kein_zonen_eintrag ($($zoneHit -join ', '))"
# Ein Muster unter scripts/ kann einen Lint oder Test anlegen: checker und test-case ueberlappen, die Zone nicht.
$w = Get-W @([pscustomobject]@{ Path = $neuGlob; Status = 'A'; Glob = $true; Known = $repoKnown })
Assert-That ((Get-KindNames $w) -ceq 'checker,test-case') "26d_muster_ohne_zone_eintrag_ohne_zonen_art ($(Get-KindNames $w))"
# Ein Muster, das nur schon vorhandene Zonen-Dateien trifft (einzeln genannt), macht keine Zonen-Art: Vorhandenes kennt der Commit.
$w = Get-W @([pscustomobject]@{ Path = 'scripts/dev/docker_*.ps1'; Status = 'A'; Glob = $true; Known = $repoKnown })
Assert-That (@($w.Kinds | ForEach-Object Name | Where-Object { $_ -cin 'regeln', 'guard' }).Count -eq 0) "26f_muster_trifft_nur_vorhandene_zonen_dateien_ohne_zonen_art ($(Get-KindNames $w))"
$known = [System.Collections.Generic.HashSet[string]]::new([string[]]@('scripts/dev/alt_guard.ps1'), [System.StringComparer]::OrdinalIgnoreCase)  # lint-ignore: erfundener Pfad
Assert-That ((Test-SprintMatch 'scripts/dev/*.ps1' @('scripts/dev/neu_guard.ps1') $true $known) -and -not (Test-SprintMatch 'scripts/dev/*.ps1' @('Scripts/dev/alt_guard.ps1') $true $known) -and -not (Test-SprintMatch 'docs/*.md' @('scripts/dev/neu_guard.ps1') $true $known)) '26e_einzelner_pfad_nur_wenn_neu'  # lint-ignore: erfundene Pfade

# --- Ablauf-Datei ohne way ---
$copy = $def | ConvertTo-Json -Depth 30 | ConvertFrom-Json
$copy.way.PSObject.Properties.Remove('plan_lines')
$msg = $null; try { $null = Get-SprintWay $copy @() } catch { $msg = "$_" }
Assert-That ($msg -match 'plan_lines') '24b_ohne_plan_lines_laut'
$copy = $def | ConvertTo-Json -Depth 30 | ConvertFrom-Json
$copy.PSObject.Properties.Remove('way')
$msg = $null; try { $null = Get-SprintWay $copy @() } catch { $msg = "$_" }
Assert-That ($msg -match 'ohne way') '24_ohne_way_laut'

# --- Brief-Muster gegen einen Commit ---
Clear-GitEnvironment
$sandbox = Join-Path ([IO.Path]::GetTempPath()) ('sprint_way_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $sandbox | Out-Null
try {
    Initialize-GitSandbox $sandbox
    Write-SandboxFile 'scripts/dev/a.ps1' "a`n"; Write-SandboxFile 'scripts/dev/b.ps1' "b`n"; Write-SandboxFile 'packages/core/build/workflows/tools/alt.ps1' "x`n"  # lint-ignore: erfundener Pfad
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'start')
    $c = "$(& git -C $sandbox rev-parse HEAD)".Trim()
    $r = Resolve-SprintBriefFiles $sandbox $c @('scripts/dev/*.ps1', 'packages/core/build/workflows/tools/neu.ps1', 'packages/core/build/workflows/tools/alt.ps1', 'Scripts/dev/a.ps1')  # lint-ignore: erfundener Pfad
    $show = (@($r | ForEach-Object { "$($_.Status) $($_.Path)" }) -join '|')
    Assert-That ($show -eq 'M scripts/dev/a.ps1|M scripts/dev/b.ps1|A scripts/dev/*.ps1|A packages/core/build/workflows/tools/neu.ps1|M packages/core/build/workflows/tools/alt.ps1|A Scripts/dev/a.ps1') '25_brief_muster_aufgeloest'
    $w = Get-SprintWay $def $r
    $tool = @($w.Kinds | Where-Object Name -EQ 'werkzeug')[0]
    Assert-That ($w.Risky -and $tool -and ($tool.Files -join ',') -eq 'packages/core/build/workflows/tools/neu.ps1') '26_brief_neue_datei_ist_added'  # lint-ignore: erfundener Pfad
} finally { Remove-Item -LiteralPath $sandbox -Recurse -Force -ErrorAction SilentlyContinue }

if ($script:failed) { Write-Host "sprint_way_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_way_test: gruen' -ForegroundColor Green }
exit $script:failed
