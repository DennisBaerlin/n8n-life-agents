#Requires -Version 7.6
# routine_check_test.ps1 -- prueft scripts/dev/routine_check.ps1 gegen erfundene Kalender-Ablagen und Skill-Baeume in
# Wegwerf-Ordnern (je Abweichungsart ein roter Fall) und die echte Liste gegen den Skill-Baum (-NurRepo).
# Kein Netz, kein Docker, kein echter Kalender.
# Usage: .\scripts\dev\routine_check_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$script:failed = 0
$Utf8 = [System.Text.UTF8Encoding]::new($false)
$Pwsh = (Get-Process -Id $PID).Path
$Script = Join-Path $PSScriptRoot 'routine_check.ps1'
# GetFullPath wie das gepruefte Skript: Ein kurzer 8.3-Temp-Pfad wuerde sonst den Zeiger-Vergleich verfehlen.
$Tmp = [IO.Path]::GetFullPath((Join-Path ([IO.Path]::GetTempPath()) ('routine_check_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))))
$Pointer = 'Arbeite im Repo {repo}. Fuehre den Skill /{skill} aus. Fehlt die Datei, brich ab und melde es mit -Quelle {taskId}.'

function Check([string]$Name, [bool]$Ok, $Run) {
    if ($Ok) { Write-Host "[PASS] $Name" }
    else { Write-Host "[FAIL] $Name" -ForegroundColor Red; if ($Run) { Write-Host "  Exit $($Run.Code)`n$($Run.Out)" }; $script:failed++ }
}

function Write-Text([string]$Path, [string]$Text) {
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path) | Out-Null
    [System.IO.File]::WriteAllText($Path, $Text, $Utf8)
}

function New-Skill($Case, [string]$Name, [string]$Body = 'Folge /routine-rahmen.') {
    Write-Text (Join-Path $Case.Root ".claude/skills/$Name/SKILL.md") "---`nname: $Name`ndescription: x`n---`n`n$Body`n"
}

function Get-Pointer($Case, [string]$Skill, [string]$TaskId = ($Skill -replace '^routine-', '')) { $Pointer.Replace('{repo}', $Case.Main).Replace('{skill}', $Skill).Replace('{taskId}', $TaskId) }

# Ein Kalender-Eintrag der App: Kennung, Takt, an/aus, Ordner und die SKILL.md mit dem Text.
function New-Entry($Case, [string]$Id, [string]$Cron, [string]$Body, [bool]$Enabled = $true, [string]$Cwd = $Case.Main) {
    $file = Join-Path $Case.Base "tasks/$Id/SKILL.md"
    Write-Text $file "---`nname: $Id`ndescription: Beschreibung`n---`n`n$Body`n"
    return [ordered]@{ id = $Id; cronExpression = $Cron; enabled = $Enabled; filePath = $file; cwd = $Cwd }
}

function Get-DefaultList {
    return [ordered]@{
        pointer  = $Pointer
        routines = @(
            [ordered]@{ name = 'Alpha'; taskId = 'alpha'; skill = 'routine-alpha'; cron = '7 11 * * 1'; rhythm = 'Montag'; result = 'Bericht Alpha' }
            [ordered]@{ name = 'Beta'; taskId = 'beta'; skill = 'routine-beta'; cron = '12 10 1 * *'; rhythm = '1. des Monats'; result = 'Bericht Beta' }
        )
        retired  = @(
            [ordered]@{ taskId = 'alt' }
            [ordered]@{ taskId = 'messung'; pending = 'G1'; note = 'faellt spaeter weg' }
        )
    }
}

# Gruener Ausgangsstand: zwei Routinen, die Liste, die passenden Eintraege. Jeder Test-Red-Fall verdirbt genau eine Stelle.
function New-Case([string]$Name) {
    $base = Join-Path $Tmp $Name
    $case = @{ Base = $base; Root = (Join-Path $base 'tree'); Main = (Join-Path $base 'main' 'projekt-x'); Registry = (Join-Path $base 'app/a/b/scheduled-tasks.json') }
    New-Item -ItemType Directory -Force -Path $case.Main | Out-Null
    New-Skill $case 'routine-rahmen' 'Regeln fuer alle.'
    New-Skill $case 'routine-alpha'
    New-Skill $case 'routine-beta'
    $case.List = Get-DefaultList
    $case.Entries = @(
        (New-Entry $case 'alpha' '7 11 * * 1' (Get-Pointer $case 'routine-alpha'))
        (New-Entry $case 'beta' '12 10 1 * *' (Get-Pointer $case 'routine-beta'))
    )
    return $case
}

function Invoke-Check($Case, [string[]]$More = @(), [string]$Registry) {
    $listText = if ($Case.ContainsKey('ListText')) { $Case.ListText } else { $Case.List | ConvertTo-Json -Depth 5 }
    Write-Text (Join-Path $Case.Root '.claude/skills/routine-rahmen/routinen.json') $listText
    if (-not $Registry) {
        $Registry = $Case.Registry
        Write-Text $Registry (@{ scheduledTasks = @($Case.Entries) } | ConvertTo-Json -Depth 5)
    }
    $out = & $Pwsh -NoProfile -File $Script -Root $Case.Root -MainRoot $Case.Main -Registry $Registry @More | Out-String
    return @{ Code = $LASTEXITCODE; Out = $out }
}

# Rot mit genau einer Abweichung, deren Zeile zum Muster passt.
function Test-Red([string]$Name, [string]$Expect, [scriptblock]$Break, [string[]]$More = @()) {
    $case = New-Case $Name
    & $Break $case
    $run = Invoke-Check $case $More
    Check "rot $Name" ($run.Code -eq 1 -and $run.Out -match "(?m)^ABWEICHUNG\s+$Expect") $run
}

try {
    $case = New-Case 'gruen'
    $run = Invoke-Check $case
    Check 'gruen' ($run.Code -eq 0 -and $run.Out -match '(?m)^ok\s+alpha' -and $run.Out -match '(?m)^ok\s+beta' -and $run.Out -cnotmatch 'ABWEICHUNG') $run
    $case = New-Case 'platzhalter'
    Write-Text $case.Registry (@{ scheduledTasks = @($case.Entries) } | ConvertTo-Json -Depth 5)
    $run = Invoke-Check $case @() (Join-Path $case.Base 'app/*/*/scheduled-tasks.json')
    Check 'ablage_mit_platzhalter' ($run.Code -eq 0 -and $run.Out -match '(?m)^ok\s+beta') $run

    Test-Red 'fehlt_im_kalender' 'beta: fehlt im Kalender' { param($c) $c.Entries = @($c.Entries[0]) }
    Test-Red 'abgeschaltet' 'beta: im Kalender abgeschaltet' { param($c) $c.Entries[1].enabled = $false }
    Test-Red 'unbekannter_eintrag' 'neu: .*weder in der Liste' { param($c) $c.Entries += New-Entry $c 'neu' '1 1 * * *' 'irgendwas' }
    Test-Red 'unbekannter_eintrag_nur_per_pfad' 'neu: .*weder in der Liste' { param($c) $c.Entries += New-Entry $c 'neu' '1 1 * * *' "Arbeite im Repo $($c.Main)." -Cwd $c.Base }
    Test-Red 'weggefallene_noch_an' 'alt: fällt weg und ist noch an' { param($c) $c.Entries += New-Entry $c 'alt' '1 1 * * *' 'alt' }
    Test-Red 'takt' 'alpha: Takt' { param($c) $c.Entries[0].cronExpression = '8 11 * * 1' }
    Test-Red 'zeiger_mit_zusatz' 'alpha: .*nicht der Zeiger' { param($c) $c.Entries[0] = New-Entry $c 'alpha' '7 11 * * 1' ((Get-Pointer $c 'routine-alpha') + ' Und dazu dies.') }
    Test-Red 'zeiger_mit_skill_statt_kennung' 'alpha: .*nicht der Zeiger' { param($c) $c.Entries[0] = New-Entry $c 'alpha' '7 11 * * 1' (Get-Pointer $c 'routine-alpha' 'routine-alpha') }
    Test-Red 'zeiger_auf_anderen_skill' 'alpha: .*nicht der Zeiger' { param($c) $c.Entries[0] = New-Entry $c 'alpha' '7 11 * * 1' (Get-Pointer $c 'routine-beta') }
    Test-Red 'skillmd_des_eintrags_fehlt' 'alpha: .*SKILL.md' { param($c) Remove-Item -LiteralPath $c.Entries[0].filePath }
    Test-Red 'skill_fehlt' 'routine-beta: .*Skill fehlt' { param($c) Remove-Item -Recurse -LiteralPath (Join-Path $c.Root '.claude/skills/routine-beta') }
    Test-Red 'skill_ohne_eintrag' 'routine-gamma: .*nicht in der Liste' { param($c) New-Skill $c 'routine-gamma' }
    Test-Red 'skill_ohne_rahmen' 'routine-alpha: .*routine-rahmen' { param($c) New-Skill $c 'routine-alpha' 'Lies alles.' }
    Test-Red 'liste_doppelt' 'Liste: .*doppelt' { param($c) $c.List.retired += [ordered]@{ taskId = 'alpha' } }
    Test-Red 'liste_ohne_feld' 'Liste: .*rhythm' { param($c) $c.List.routines[0].Remove('rhythm') }
    Test-Red 'liste_kein_json' 'Liste: .*JSON' { param($c) $c.ListText = '{ "routines": [' }
    Test-Red 'zeiger_ohne_platzhalter' 'Liste: pointer' { param($c) $c.List.pointer = 'Arbeite irgendwo.' } @('-NurRepo')

    # --- vor der Umstellung des Kalenders ------------------------------------------------------------------------------
    $case = New-Case 'umstellung'
    $case.Entries[0] = New-Entry $case 'alpha' '7 11 * * 1' 'Der alte lange Text.'
    $case.Entries += New-Entry $case 'alt' '1 1 * * *' 'alt'
    $run = Invoke-Check $case @('-Umstellung')
    Check 'umstellung_erwartet' ($run.Code -eq 0 -and @([regex]::Matches($run.Out, '(?m)^ERWARTET')).Count -eq 2 -and $run.Out -match '(?m)^ERWARTET\s+alpha' -and $run.Out -match '(?m)^ERWARTET\s+alt') $run
    $case.Entries[1].cronExpression = '13 10 1 * *'
    $run = Invoke-Check $case @('-Umstellung')
    Check 'umstellung_laesst_takt_rot' ($run.Code -eq 1 -and $run.Out -match '(?m)^ABWEICHUNG\s+beta: Takt') $run

    # --- faellt spaeter weg: bis dahin in Ordnung, ob an oder aus -------------------------------------------------------
    foreach ($on in $true, $false) {
        $case = New-Case "spaeter_$on"
        $case.Entries += New-Entry $case 'messung' '47 13 * * 3' 'misst' -Enabled $on
        $run = Invoke-Check $case
        Check "faellt_spaeter_weg_an_$on" ($run.Code -eq 0 -and $run.Out -cnotmatch 'ABWEICHUNG|ERWARTET') $run
    }

    # --- nie Texte der Eintraege, von fremden gar nichts ----------------------------------------------------------------
    $case = New-Case 'fremd'
    $case.Entries += New-Entry $case 'kennung-fremd' '1 1 * * *' 'FREMDTEXT nur dort' -Cwd (Join-Path $case.Base 'anderes')
    $case.Entries[0] = New-Entry $case 'alpha' '7 11 * * 1' 'EIGENTEXT bleibt geheim'
    $run = Invoke-Check $case
    Check 'fremder_eintrag_ohne_ausgabe' ($run.Code -eq 1 -and $run.Out -notmatch 'kennung-fremd|FREMDTEXT') $run
    Check 'kalendertext_nie_in_der_ausgabe' ($run.Out -notmatch 'EIGENTEXT|Beschreibung') $run

    $case = New-Case 'einmal'
    $once = New-Entry $case 'einmal-nachsehen' '' 'einmal'
    $once.Remove('cronExpression'); $once.fireAt = '2026-01-01T10:00:00.000Z'
    $case.Entries += $once
    $run = Invoke-Check $case
    Check 'einmal_aufgabe_zaehlt_nicht' ($run.Code -eq 0 -and $run.Out -notmatch 'einmal-nachsehen') $run

    # --- nicht geprueft ist nie gruen ----------------------------------------------------------------------------------
    $case = New-Case 'ohne_ablage'
    $run = Invoke-Check $case @() (Join-Path $case.Base 'gibt/*/nicht.json')
    Check 'ohne_ablage_nicht_geprueft' ($run.Code -eq 255 -and $run.Out -match 'nicht geprüft' -and $run.Out -notmatch '(?m)^ok\s') $run
    foreach ($bad in @{ n = 'kaputte_ablage'; t = '{ "scheduledTasks": [ FREMDTEXT' }, @{ n = 'fremdes_format'; t = '{ "tasks": [ "FREMDTEXT" ] }' }) {
        $case = New-Case $bad.n
        Write-Text $case.Registry $bad.t
        $run = Invoke-Check $case @() $case.Registry
        Check "$($bad.n)_nicht_geprueft" ($run.Code -eq 255 -and $run.Out -match 'nicht geprüft' -and $run.Out -notmatch 'FREMDTEXT') $run
    }
    $case = New-Case 'ohne_an_aus'
    $case.Entries[0].Remove('enabled')
    $run = Invoke-Check $case
    Check 'eintrag_ohne_an_aus_nicht_geprueft' ($run.Code -eq 255 -and $run.Out -match 'nicht geprüft') $run

    # --- nur das Repo ---------------------------------------------------------------------------------------------------
    $case = New-Case 'nur_repo'
    $run = Invoke-Check $case @('-NurRepo') (Join-Path $case.Base 'gibt/nicht.json')
    Check 'nur_repo_gruen_ohne_kalender' ($run.Code -eq 0) $run
    New-Skill $case 'routine-gamma'
    $run = Invoke-Check $case @('-NurRepo') (Join-Path $case.Base 'gibt/nicht.json')
    Check 'nur_repo_rot' ($run.Code -eq 1 -and $run.Out -match '(?m)^ABWEICHUNG\s+routine-gamma') $run

    $out = & $Pwsh -NoProfile -File $Script -NurRepo | Out-String
    Check 'echte_liste_passt_zum_skill_baum' ($LASTEXITCODE -eq 0) @{ Code = $LASTEXITCODE; Out = $out }
} finally {
    Remove-Item -LiteralPath $Tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failed) { Write-Host "routine_check_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'routine_check_test: gruen' -ForegroundColor Green }
exit ([Math]::Min($script:failed, 255))
