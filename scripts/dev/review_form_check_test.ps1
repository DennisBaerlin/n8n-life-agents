#Requires -Version 7.6
# review_form_check_test.ps1 -- prueft scripts/dev/review_form_check.ps1 in Wegwerf-Baeumen unter %TEMP% (ohne git, keine Haken
# abgeschaltet) mit der echten Ablauf-Datei: je ein roter Fall ohne jeden der vier Teile, dazu Beleg, Ausfuehrer in beide Richtungen
# und die Ergebnis-Datei (Kopf gegen Zeilen, Form der Endungen). Der echte Baum des Repos muss gruen sein. Kein Docker, kein Netz.
# Usage: .\scripts\dev\review_form_check_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
# Unter einem Commit-Haken zeigt GIT_DIR aufs echte Repo; ein git-Aufruf der Kette (lib/sprint_evidence.ps1, lib/sprint_start.ps1) traefe es.
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Exe = (Get-Process -Id $PID).Path
$Script = Join-Path $PSScriptRoot 'review_form_check.ps1'
$Proc = Join-Path $PSScriptRoot '..\..\config\process.json'
$Temp = Join-Path ([IO.Path]::GetTempPath()) ('review_form_' + [guid]::NewGuid().ToString('N').Substring(0, 8))

# Pruefung -> Skill-Ordner, Ausfuehrer, Beleg. Datenschutz und Recherche liegen wie im Repo unter ihrem heutigen Namen (today).
$Checks = [ordered]@{
    plan        = @{ Skill = 'review-plan'; Agents = @('plan-reviewer'); Beleg = 'plan' }
    code        = @{ Skill = 'review-code'; Agents = @('code-check'); Beleg = 'code'; CodeReview = $true }
    sicht       = @{ Skill = 'review-ui'; Agents = @('ui-review'); Beleg = 'sicht' }
    datenschutz = @{ Skill = 'privacy-review'; Agents = @('privacy-reader'); Stamp = $true }
    paritaet    = @{ Skill = 'review-parity'; Agents = @('parity-check'); Beleg = 'paritaet' }
    recherche   = @{ Skill = 'arch-challenge'; Agents = @('web-research'); Beleg = 'recherche' }
}

function Write-TreeFile([string]$Root, [string]$Rel, [string]$Text) {
    $p = Join-Path $Root $Rel
    New-Item -ItemType Directory -Force (Split-Path $p -Parent) | Out-Null
    [IO.File]::WriteAllText($p, $Text, $Utf8)
}

function Get-SkillText([string]$Name, [string]$Id, $C) {
    $exec = (@($C.Agents | ForEach-Object { "``$_``" }) + @($(if ($C.CodeReview) { '`/code-review`' }))) -join ' und '
    $beleg = if ($C.Stamp) { '`scripts/privacy_review_stamp.ps1` setzt den Stempel.' } else { "``scripts/dev/sprint_evidence.ps1 -Sprint <s> -Paket <p> -Pruefung $($C.Beleg) -Bericht <datei>``." }
    return @"
---
name: $Name
description: Erfundene Pruefung fuer den Test.
---

# Pruefung

## Liest

Ausführer: $exec
Eingabe: ein Pfad.

## Prüfliste

1. Stimmt die Aussage?
2. Fehlt ein Fall?

## Ergebnis

``````text
Stand: <Commit>
Funde: <Zahl>
Abgelehnt: <Zahl>
Meldungen:
- <Meldung>
``````

## Beleg

Zuerst ``scripts/dev/review_form_check.ps1 -Ergebnis <datei> -Pruefung $Id``, dann $beleg
"@
}

function Get-AgentText([string]$Name, [string]$Skill) {
    $body = if ($Name -ceq 'web-research') { 'Prüfliste und Ausgabe-Form kommen im Auftrag.' } else { "Prüfliste und Ausgabe-Form: lies zuerst ``.claude/skills/$Skill/SKILL.md``." }
    return "---`nname: $Name`ndescription: Erfunden.`nmodel: sonnet`ntools: Read, Grep, Glob`n---`n`nDu pruefst.`n`n$body`n"
}

function New-Tree([string]$Name) {
    $root = Join-Path $Temp $Name
    Write-TreeFile $root 'config/process.json' ([IO.File]::ReadAllText($Proc, $Utf8))
    Write-TreeFile $root 'scripts/privacy_review_stamp.ps1' "# Platzhalter`n"
    foreach ($k in $Checks.Keys) {
        $c = $Checks[$k]
        Write-TreeFile $root ".claude/skills/$($c.Skill)/SKILL.md" (Get-SkillText $c.Skill $k $c)
        foreach ($a in $c.Agents) { Write-TreeFile $root ".claude/agents/$a.md" (Get-AgentText $a $c.Skill) }
    }
    return $root
}

function Edit-TreeFile([string]$Root, [string]$Rel, [scriptblock]$Change) {
    $p = Join-Path $Root $Rel
    [IO.File]::WriteAllText($p, (& $Change ([IO.File]::ReadAllText($p, $Utf8))), $Utf8)
}

function Invoke-Form([string[]]$CliArgs) {
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File $Script @CliArgs 2>&1 | Out-String
    return @{ Out = $out; Code = $LASTEXITCODE }
}

# Ein Fall: frischer Baum, eine Aenderung, Erwartung an Exit-Code und Ausgabe.
function Test-Tree([string]$Name, [scriptblock]$Change, [bool]$Green, [string]$Pattern) {
    $root = New-Tree $Name
    if ($Change) { & $Change $root }
    $r = Invoke-Form @('-Root', $root)
    $ok = if ($Green) { $r.Code -eq 0 } else { $r.Code -gt 0 -and $r.Code -lt 126 -and $r.Out -match $Pattern }
    Assert-That $ok $Name
    if (-not $ok) { Write-Host "         Exit $($r.Code): $($r.Out.Trim())" }
}

function Remove-Section([string]$Text, [string]$Head) { return ($Text -replace "(?s)## $Head\r?\n.*?(?=\r?\n## |\z)", '') }

function Test-Result([string]$Name, [string]$Text, [bool]$Green, [string]$Pattern, [string]$Pruefung = 'code') {
    $f = Join-Path $Temp "$Name.md"
    [IO.File]::WriteAllText($f, $Text, $Utf8)
    $cli = @('-Ergebnis', $f, '-Pruefung', $Pruefung)
    $r = Invoke-Form $cli
    $ok = if ($Green) { $r.Code -eq 0 -and (-not $Pattern -or $r.Out -match $Pattern) } else { $r.Code -gt 0 -and $r.Out -match $Pattern }
    Assert-That $ok $Name
    if (-not $ok) { Write-Host "         Exit $($r.Code): $($r.Out.Trim())" }
}

$StateLine = 'Stand: 0123456789abcdef0123'
New-Item -ItemType Directory -Force $Temp | Out-Null
try {
    # --- Form der sechs Pruefungen ---
    Test-Tree 'form_01_gueltiger_baum' $null $true ''
    $r = Invoke-Form @()
    Assert-That ($r.Code -eq 0) 'form_02_echter_baum_gruen'
    if ($r.Code -ne 0) { Write-Host "         Exit $($r.Code): $($r.Out.Trim())" }

    $plan = '.claude/skills/review-plan/SKILL.md'
    foreach ($h in 'Liest', 'Prüfliste', 'Ergebnis', 'Beleg') {
        Test-Tree "form_03_ohne_$h" { param($t) Edit-TreeFile $t $plan { param($x) Remove-Section $x $h } } $false "plan \(review-plan\): Abschnitt '## $h' fehlt"
    }
    Test-Tree 'form_04_abschnitt_leer' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace '(?s)(## Prüfliste\r?\n).*?(?=\r?\n## )', "`$1`n" } } $false "Abschnitt '## Prüfliste' ist leer"
    Test-Tree 'form_05_abschnitt_doppelt' { param($t) Edit-TreeFile $t $plan { param($x) $x + "`n## Liest`n`nNoch einmal.`n" } } $false "Abschnitt '## Liest' steht 2-mal"
    Test-Tree 'form_06_ueberschrift_im_codeblock_zaehlt_nicht' { param($t) Edit-TreeFile $t $plan { param($x) $x + "`n``````text`n## Liest`n``````" } } $true ''
    Test-Tree 'form_07_pruefliste_ohne_nummer' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace '(?m)^\d+\. ', '- ' } } $false 'Prüfliste ohne nummerierten Punkt'
    Test-Tree 'form_08_ergebnis_ohne_abgelehnt' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace 'Abgelehnt: <Zahl>', '' } } $false "Ergebnis nennt 'Abgelehnt:' nicht"
    Test-Tree 'form_09_ergebnis_ohne_meldungen' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace 'Meldungen:', 'Liste:' } } $false "Ergebnis nennt 'Meldungen:' nicht"
    Test-Tree 'form_10_beleg_pruefung_unbekannt' { param($t) Edit-TreeFile $t '.claude/skills/privacy-review/SKILL.md' { param($x) $x -replace '`scripts/privacy_review_stamp\.ps1` setzt den Stempel\.', '`scripts/dev/sprint_evidence.ps1 -Pruefung datenschutz -Bericht <datei>`.' } } $false "Prüfung 'datenschutz' kennt die Technik nicht"
    Test-Tree 'form_11_beleg_fremde_pruefung' { param($t) Edit-TreeFile $t '.claude/skills/review-parity/SKILL.md' { param($x) $x -replace '-Pruefung paritaet', '-Pruefung plan' } } $false 'paritaet \(review-parity\): Beleg nennt'
    Test-Tree 'form_12_beleg_ohne_ergebnis_pruefung' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace 'review_form_check\.ps1 -Ergebnis', 'review_form_check.ps1' } } $false 'Beleg nennt nicht scripts/dev/review_form_check.ps1 -Ergebnis'
    Test-Tree 'form_25_sprint_evidence_fremd_formcheck_richtig' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace 'sprint_evidence\.ps1 (.*?)-Pruefung plan', 'sprint_evidence.ps1 $1-Pruefung code' } } $false 'sprint_evidence.ps1 -Pruefung code; diese Prüfung heißt plan'
    Test-Tree 'form_26_formcheck_ohne_pruefung' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace '-Ergebnis <datei> -Pruefung plan', '-Ergebnis <datei>' } } $false 'Beleg nennt nicht scripts/dev/review_form_check.ps1 -Ergebnis <datei> -Pruefung plan'
    Test-Tree 'form_28_formcheck_pruefung_gross' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace '-Ergebnis <datei> -Pruefung plan', '-Ergebnis <datei> -Pruefung Plan' } } $false 'Beleg nennt nicht scripts/dev/review_form_check.ps1 -Ergebnis <datei> -Pruefung plan'
    Test-Tree 'form_29_ausfuehrer_mit_skill_verweis' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace '(?m)^(Ausführer: .*)$', '$1, Freigabe über `/feature`' } } $true ''
    $root = New-Tree 'form_30_unlesbar_fehlbedienung'
    $lock = [IO.File]::Open((Join-Path $root '.claude/agents/plan-reviewer.md'), 'Open', 'Read', 'None')
    try { $r = Invoke-Form @('-Root', $root) } finally { $lock.Dispose() }
    Assert-That ($r.Code -eq 126) 'form_30_unlesbar_fehlbedienung'
    $r = Invoke-Form @('-Root', (New-Tree 'form_31_gruen_sagt_es'))
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Prüfungen in Ordnung') 'form_31_gruen_sagt_es'
    Test-Tree 'form_27_formcheck_fremde_pruefung' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace '-Ergebnis <datei> -Pruefung plan', '-Ergebnis <datei> -Pruefung sicht' } } $false 'Beleg nennt nicht scripts/dev/review_form_check.ps1 -Ergebnis <datei> -Pruefung plan'
    Test-Tree 'form_13_beleg_stempel_fehlt' { param($t) Remove-Item (Join-Path $t 'scripts/privacy_review_stamp.ps1') } $false 'datenschutz \(privacy-review\): Beleg nennt weder'
    Test-Tree 'form_14_beleg_ohne_befehl' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace '(?s)dann `scripts/dev/sprint_evidence\.ps1.*?`\.', 'dann nichts.' } } $false 'Beleg nennt weder'
    Test-Tree 'form_15_skill_fehlt' { param($t) Remove-Item -Recurse (Join-Path $t '.claude/skills/privacy-review') } $false 'datenschutz: kein Skill'
    Test-Tree 'form_16_name_vor_today' {
        param($t)
        Write-TreeFile $t '.claude/skills/review-privacy/SKILL.md' ((Get-SkillText 'review-privacy' 'datenschutz' $Checks.datenschutz))
        Edit-TreeFile $t '.claude/agents/privacy-reader.md' { param($x) $x -replace 'privacy-review', 'review-privacy' }
        Edit-TreeFile $t '.claude/skills/privacy-review/SKILL.md' { param($x) Remove-Section $x 'Beleg' }
    } $true ''
    Test-Tree 'form_17_ohne_ausfuehrer' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace '(?m)^Ausführer:.*\r?\n', '' } } $false "keine Zeile 'Ausführer:'"
    Test-Tree 'form_18_ausfuehrer_unbekannt' { param($t) Edit-TreeFile $t $plan { param($x) $x -replace '`plan-reviewer`', '`gibtsnicht`' } } $false "Ausführer 'gibtsnicht' ist kein Agent"
    Test-Tree 'form_19_agent_ohne_skillpfad' { param($t) Edit-TreeFile $t '.claude/agents/plan-reviewer.md' { param($x) $x -replace '`\.claude/skills/review-plan/SKILL\.md`', 'dem Skill' } } $false 'Agent plan-reviewer nennt keinen Skill, der ihn als Ausführer führt'
    Test-Tree 'form_20_agent_zeigt_auf_fehlenden_skill' { param($t) Edit-TreeFile $t '.claude/agents/plan-reviewer.md' { param($x) $x -replace 'review-plan', 'review-missing' } } $false 'Agent plan-reviewer zeigt auf \.claude/skills/review-missing/SKILL\.md, den es nicht gibt'
    Test-Tree 'form_21_agent_zeigt_auf_fremden_skill' { param($t) Edit-TreeFile $t '.claude/agents/plan-reviewer.md' { param($x) $x -replace 'review-plan', 'review-code' } } $false 'Agent plan-reviewer nennt keinen Skill, der ihn als Ausführer führt'
    Test-Tree 'form_22_agent_mit_eigener_pruefliste' { param($t) Edit-TreeFile $t '.claude/agents/parity-check.md' { param($x) $x + "`n1. Pruefe alles.`n" } } $false 'Agent parity-check hat eine eigene Prüfliste'
    Test-Tree 'form_23_web_research_ausgenommen' { param($t) Edit-TreeFile $t '.claude/agents/web-research.md' { param($x) $x + "`n1. Suche Belege.`n" } } $true ''
    Test-Tree 'form_24_code_review_als_einziger_ausfuehrer' { param($t) Edit-TreeFile $t '.claude/skills/review-code/SKILL.md' { param($x) $x -replace '`code-check` und ', '' }; Remove-Item (Join-Path $t '.claude/agents/code-check.md') } $true ''
    # Skill-Name (review-ui) und Beleg-Name (sicht) sind verschieden: Der Beleg-Name kommt aus dem Feld check.
    Test-Tree 'form_32_name_aus_feld_check' { param($t) Edit-TreeFile $t 'config/process.json' { param($x) $x -replace '"check": "sicht"', '"check": "optik"' } } $false 'optik \(review-ui\): Beleg nennt'
    Test-Tree 'form_33_feld_check_fehlt' { param($t) Edit-TreeFile $t 'config/process.json' { param($x) $x -replace ', "check": "sicht"', '' } } $false "review-ui: Feld 'check' fehlt"

    # --- Ergebnis-Datei: Kopf gegen Zeilen, Endungen ---
    $ok = "$StateLine`nFunde: 2`nAbgelehnt: 1`nErledigt: 1`nMeldungen:`n- a.ps1:3 · rechnet falsch`n- b.ps1:9 · fehlt -> begründet: steht im Plan`n- c.ps1:1 · alt -> behoben`nNicht geprüft: nichts`n"
    Test-Result 'ergebnis_01_passt' $ok $true 'Funde 2, Abgelehnt 1, Erledigt 1'
    Test-Result 'ergebnis_02_kopf_falsch' ($ok -replace 'Funde: 2', 'Funde: 3') $false 'richtig ist Funde: 2, Abgelehnt: 1, Erledigt: 1'
    Test-Result 'ergebnis_03_erledigt_fehlt' ($ok -replace 'Erledigt: 1\n', '') $false 'Erledigt: 1'
    Test-Result 'ergebnis_04_endung_unbekannt' ($ok -replace '-> behoben', '-> erledigt') $false 'Endung'
    Test-Result 'ergebnis_05_begruendet_ohne_grund' ($ok -replace 'begründet: steht im Plan', 'begründet:') $false 'Endung'
    Test-Result 'ergebnis_06_wahl_ausserhalb_sicht' ($ok -replace '-> begründet: steht im Plan', '-> Wahl: A') $false 'Wahl'
    Test-Result 'ergebnis_07_wahl_in_sicht_bleibt_offen' (($ok -replace '-> begründet: steht im Plan', '-> Wahl: A') -replace 'Abgelehnt: 1', 'Abgelehnt: 0') $true '' 'sicht'
    Test-Result 'ergebnis_08_pfeil_im_text_bleibt_text' "$StateLine`nFunde: 1`nAbgelehnt: 0`nMeldungen:`n- x.ps1:2 · a -> b liefert c`n" $true ''
    Test-Result 'ergebnis_09_pfeil_unicode' ($ok -replace '-> behoben', '→ behoben') $true ''
    Test-Result 'ergebnis_10_ohne_meldungen_zeile' ($ok -replace 'Meldungen:', 'Liste:') $false "Zeile 'Meldungen:' fehlt"
    Test-Result 'ergebnis_11_kopf_doppelt' ("$StateLine`n" + $ok) $false 'Stand'
    Test-Result 'ergebnis_12_keine_meldung' "$StateLine`nFunde: 0`nAbgelehnt: 0`nMeldungen:`nKeine Meldung.`n" $true ''
    $r = Invoke-Form @('-Ergebnis', (Join-Path $Temp 'gibtsnicht.md'), '-Pruefung', 'code')
    Assert-That ($r.Code -eq 126) 'ergebnis_13_datei_fehlt_fehlbedienung'
    $r = Invoke-Form @('-Ergebnis', (Join-Path $Temp 'ergebnis_01_passt.md'))
    Assert-That ($r.Code -eq 126) 'ergebnis_14_ohne_pruefung_fehlbedienung'
    $r = Invoke-Form @('-Ergebnis', (Join-Path $Temp 'ergebnis_01_passt.md'), '-Pruefung', 'planung')
    Assert-That ($r.Code -eq 126) 'ergebnis_15_pruefung_unbekannt_fehlbedienung'
    Test-Result 'ergebnis_16_behoben_im_plan' ($ok -replace 'Erledigt: 1\n', '') $false "'-> behoben' gibt es bei plan nicht" 'plan'
    Test-Result 'ergebnis_17_leerzeile_zaehlt_weiter' "$StateLine`nFunde: 0`nAbgelehnt: 0`nMeldungen:`n`n- a.ps1:3 · rechnet falsch`n" $false 'richtig ist Funde: 1'
    Test-Result 'ergebnis_18_fremde_zeile_im_block' "$StateLine`nFunde: 1`nAbgelehnt: 0`nMeldungen:`nÄnderung`n- a.ps1:3 · rechnet falsch`n" $false 'gehört zu keiner Meldung'
    Test-Result 'ergebnis_19_meldung_nach_schluss' ($ok + "- d.ps1:4 · noch einer`n") $false 'nach dem Schluss'
    Test-Result 'ergebnis_20_pfeil_im_grund' "$StateLine`nFunde: 1`nAbgelehnt: 1`nMeldungen:`n- x.ps1:2 · falsch -> begründet: Pfad a -> b ist Absicht`n" $true ''
    Test-Result 'ergebnis_21_zustandswort_im_text' "$StateLine`nFunde: 1`nAbgelehnt: 0`nMeldungen:`n- x.ps1:2 · Knopf -> Wahl der Kategorie fehlt`n" $true ''
    Test-Result 'ergebnis_22_behoben_in_recherche' $ok $true '' 'recherche'
    Test-Result 'ergebnis_24_zitierte_endung_bleibt_offen' "$StateLine`nFunde: 1`nAbgelehnt: 0`nMeldungen:`n- hoch · plan §2 · Endung '-> begründet: x' fehlt im Beispiel · ergänzen`n" $true '' 'plan'
    Test-Result 'ergebnis_25_leer_ohne_keine_meldung' "$StateLine`nFunde: 0`nAbgelehnt: 0`nMeldungen:`nNicht geprüft: nichts`n" $false 'Keine Meldung'
    Test-Result 'ergebnis_26_schluss_mehrzeilig' "$StateLine`nFunde: 0`nAbgelehnt: 0`nMeldungen:`nKeine Meldung.`nFür den Weg:`n- https://example.org/a`n" $false 'in einer Zeile'
    # Aufruf im selben Prozess nach Set-Location: .NET kennt den Ort nicht, das Skript muss den Pfad selbst aufloesen.
    $rel = Join-Path $Temp 'relativ'
    New-Item -ItemType Directory -Force $rel | Out-Null
    [IO.File]::WriteAllText((Join-Path $rel 'e.md'), "$StateLine`nFunde: 0`nAbgelehnt: 0`nMeldungen:`nKeine Meldung.`n", $Utf8)
    Push-Location $rel
    try { $null = & $Script -Ergebnis 'e.md' -Pruefung 'code'; $code = $LASTEXITCODE } finally { Pop-Location }
    Assert-That ($code -eq 0) 'ergebnis_27_relativer_pfad'
    Test-Result 'ergebnis_28_meldung_ueber_dem_block' "$StateLine`nFunde: 0`nAbgelehnt: 0`n- versteckt · oben`nMeldungen:`nKeine Meldung.`n" $false 'über .Meldungen:.'
    Test-Result 'ergebnis_29_zitat_ueber_den_pfeil' "$StateLine`nFunde: 1`nAbgelehnt: 0`nMeldungen:`n- Skill nennt 'Endung -> begründet: <Grund>' falsch`n- Skill nennt ``Endung -> behoben`` nicht`n" $false 'richtig ist Funde: 2, Abgelehnt: 0, Erledigt: 0'
    Test-Result 'ergebnis_30_begruendet_ohne_doppelpunkt' "$StateLine`nFunde: 1`nAbgelehnt: 1`nMeldungen:`n- x.ps1:2 · falsch -> begründet weil y`n" $false 'Endung'
    Test-Result 'ergebnis_31_code_block' "``````text`n$StateLine`nFunde: 0`nAbgelehnt: 0`nMeldungen:`nKeine Meldung.`n``````n" $false 'ohne Code-Block'
    $r = Invoke-Form @('-Ergebnis', '', '-Pruefung', 'code')
    Assert-That ($r.Code -eq 126) 'ergebnis_32_leeres_ergebnis_fehlbedienung'
    $r = Invoke-Form @('-Pruefung', 'code')
    Assert-That ($r.Code -eq 126) 'ergebnis_33_pruefung_ohne_ergebnis_fehlbedienung'
    Test-Result 'ergebnis_34_beleg_name_nicht_skill_name' "$StateLine`nFunde: 1`nAbgelehnt: 0`nMeldungen:`n- a.ps1:1 · x -> Wahl: y`n" $true '' 'sicht'
    Test-Result 'ergebnis_35_skill_kurzname_unbekannt' $ok $false 'bekannt:' 'ui'
    Test-Result 'ergebnis_23_keine_meldung_neben_meldung' "$StateLine`nFunde: 1`nAbgelehnt: 0`nMeldungen:`nKeine Meldung.`n- a.ps1:3 · rechnet falsch`n" $false 'Keine Meldung'

    # --- Ablehnen aus einer Vorrunde: Verweis <stand12>/<nr> mit eigenem Grund, eigene Zahl im Kopf (Bedingung 1) ---
    $Ref = '0123456789ab/5'
    $vr = "$StateLine`nFunde: 1`nAbgelehnt: 0`nAbgelehnt aus Vorrunde: 2`nMeldungen:`n- a.ps1:3 · neu`n- b.ps1:9 · alt eins -> begründet aus Vorrunde $Ref`: erster Grund`n- c.ps1:1 · alt zwei -> begründet aus Vorrunde 0123456789ab/7: zweiter Grund`n"
    Test-Result 'vorrunde_01_gruen_zaehlt_eigene_zahl' $vr $true 'Funde 1, Abgelehnt 0, Erledigt 0, Abgelehnt aus Vorrunde 2'
    Test-Result 'vorrunde_02_gruen_neben_behoben_und_abgelehnt' ($ok -replace 'Erledigt: 1', "Erledigt: 1`nAbgelehnt aus Vorrunde: 1" -replace "(?m)^- c\.ps1:1 · alt -> behoben", "- c.ps1:1 · alt -> behoben`n- d.ps1:2 · weit -> begründet aus Vorrunde $Ref`: ist Absicht") $true 'Funde 2, Abgelehnt 1, Erledigt 1, Abgelehnt aus Vorrunde 1'
    Test-Result 'vorrunde_03_ohne_grund_rot' ($vr -replace 'erster Grund', '') $false 'Endung'
    Test-Result 'vorrunde_04_zwei_nummern_eine_zeile_rot' ($vr -replace "$Ref`: erster Grund", '0123456789ab/5,7: gemeinsamer Grund') $false 'Endung'
    Test-Result 'vorrunde_05_nummer_fehlt_rot' ($vr -replace "$Ref`: erster Grund", ': erster Grund') $false 'Endung'
    Test-Result 'vorrunde_06_nummer_null_rot' ($vr -replace "$Ref`: erster", '0123456789ab/0: erster') $false 'Endung'
    Test-Result 'vorrunde_07_stand_zu_kurz_rot' ($vr -replace "0123456789ab/5`: erster", '0123456/5: erster') $false 'Endung'
    Test-Result 'vorrunde_08_kopf_ohne_zahl_rot' ($vr -replace "Abgelehnt aus Vorrunde: 2`n", '') $false 'richtig ist Funde: 1, Abgelehnt: 0, Erledigt: 0, Abgelehnt aus Vorrunde: 2 \(Kopf: 1, 0, 0, 0\)'
    Test-Result 'vorrunde_09_kopf_zahl_ohne_zeilen_rot' "$StateLine`nFunde: 0`nAbgelehnt: 0`nAbgelehnt aus Vorrunde: 1`nMeldungen:`nKeine Meldung.`n" $false 'Abgelehnt aus Vorrunde: 0 \(Kopf: 0, 0, 0, 1\)'
    Test-Result 'vorrunde_10_zahl_kein_teil_von_abgelehnt' (($vr -replace 'Funde: 1', 'Funde: 3') -replace 'Abgelehnt: 0', 'Abgelehnt: 2') $false 'richtig ist Funde: 1, Abgelehnt: 0'
    Test-Result 'vorrunde_11_derselbe_verweis_zweimal_rot' ($vr -replace '0123456789ab/7', '0123456789ab/5') $false 'zweimal'
    Test-Result 'vorrunde_12_bei_plan_rot' $vr $false "'-> begründet aus Vorrunde' gibt es bei plan nicht" 'plan'
    Test-Result 'vorrunde_13_zahl_nicht_numerisch_rot' ($vr -replace 'Vorrunde: 2', 'Vorrunde: zwei') $false 'ungueltig'
    Test-Result 'vorrunde_14_nur_vorrunde_ist_keine_leere_liste' "$StateLine`nFunde: 0`nAbgelehnt: 0`nAbgelehnt aus Vorrunde: 1`nMeldungen:`n- b.ps1:9 · alt -> begründet aus Vorrunde $Ref`: nur dieser`n" $true 'Abgelehnt aus Vorrunde 1'
    Test-Result 'vorrunde_15_zahl_doppelt_im_kopf_rot' ($vr -replace "Abgelehnt aus Vorrunde: 2`n", "Abgelehnt aus Vorrunde: 2`nAbgelehnt aus Vorrunde: 2`n") $false 'genau eine Zeile'
} finally {
    Remove-Item -Recurse -Force $Temp -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "review_form_check_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'review_form_check_test: gruen' -ForegroundColor Green }
exit $script:failed
