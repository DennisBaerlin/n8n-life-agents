#Requires -Version 7.6
# gate: manual (wird mit der Pruefung beim Speichern von Gedaechtnis und Stand verdrahtet, bis dahin nur von Hand; dann entfaellt diese Zeile)
# notes_check_test.ps1 -- prueft scripts/dev/notes_check.ps1 an erfundenen Notizen in einem Wegwerf-Ordner: was rot wird, was gruen
# bleibt, und dass die Ausgabe nie den Inhalt einer Zeile nennt.
#
# Usage: .\scripts\dev\notes_check_test.ps1   Exit-Code = Anzahl roter Faelle. Kein Netz, kein Docker.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$check = Join-Path $PSScriptRoot 'notes_check.ps1'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ('notes_check_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$u8 = [System.Text.UTF8Encoding]::new($false)
$script:failed = 0

function Check([string]$Name, [bool]$Ok, $Detail) {
    if ($Ok) { Write-Host "[OK]   $Name" -ForegroundColor Green }
    else { Write-Host "[FAIL] $Name :: $($Detail -join ' | ')" -ForegroundColor Red; $script:failed++ }
}

function Write-Lines([string]$Path, [string[]]$Lines) {
    [System.IO.File]::WriteAllText($Path, (($Lines -join "`n") + "`n"), $u8)
}

# Liefert Exit-Code und die Fund-Zeilen (ohne Zusammenfassung), sortiert.
function Invoke-Check([string[]]$Arguments) {
    $out = @(& pwsh -NoProfile -ExecutionPolicy Bypass -File $check @Arguments)
    [pscustomobject]@{
        Code  = $LASTEXITCODE
        All   = $out
        Found = @($out | Where-Object { $_ -match '^\S+:\d+ ' } | Sort-Object)
    }
}

function Test-Result([string]$Name, $Result, [string[]]$Expect) {
    $want = @($Expect | Sort-Object)
    $same = ($Result.Found -join "`n") -ceq ($want -join "`n")
    $code = if ($want.Count) { $Result.Code -ne 0 } else { $Result.Code -eq 0 }
    Check $Name ($same -and $code) (@("exit $($Result.Code)") + $Result.All)
}

# --- Gedaechtnis -------------------------------------------------------------------------------------------------
function Test-Memory([string]$Name, [hashtable]$Files, [string[]]$Expect) {
    $dir = Join-Path $tmp "m_$Name"
    New-Item -ItemType Directory -Path $dir | Out-Null
    foreach ($f in $Files.Keys) { Write-Lines (Join-Path $dir $f) $Files[$f] }
    Test-Result "gedaechtnis_$Name" (Invoke-Check @('-MemoryDir', $dir)) $Expect
}

# Kopf einer Notiz: 6 Zeilen, der Text beginnt in Zeile 7.
function New-Note([string]$Type, [string[]]$Body) {
    @('---', 'name: beispiel', 'metadata:', "  type: $Type", '---', '') + $Body
}

$fact = 'Der Beispielrechner heisst box.example.invalid und steht im Beispielregal.'

# --- Stand -------------------------------------------------------------------------------------------------------
$state = @(
    '# Stand der Leitung (Beispiel)'                      # 1
    ''                                                    # 2
    'Sprint: S9'                                          # 3
    'Sprint-Start: 2030-01-01 10:00'                      # 4
    ''                                                    # 5
    '## Sprint-Umfang'                                    # 6
    '- Beispielthema Gartenschlauch.'                     # 7
    ''                                                    # 8
    '## Arbeitspakete'                                    # 9
    '- X1 | Bau | Schlauch aufrollen.'                    # 10
    ''                                                    # 11
    '## Offene Fragen an den Owner'                       # 12
    '1. Darf der Schlauch immer draussen liegen?'         # 13
)
function Test-StateFile([string]$Name, [string[]]$Lines, [string[]]$Expect) {
    $file = Join-Path $tmp "s_$Name.md"
    Write-Lines $file $Lines
    $want = @($Expect | ForEach-Object { "s_$Name.md:$_" })
    Test-Result "stand_$Name" (Invoke-Check @('-StandFile', $file)) $want
}
# Kopie der sauberen Vorlage mit einer ersetzten Zeile (1-basiert).
function Set-Line([int]$Number, [string]$Text) { $copy = @($state); $copy[$Number - 1] = $Text; $copy }

# --- Faelle ------------------------------------------------------------------------------------------------------
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    Test-Memory 'sauber' @{
        'MEMORY.md'       = @('# Memory Index', '', '- [Beispiel](beispiel-ort.md) - Testablage')
        'beispiel-ort.md' = New-Note 'reference' @($fact)
    } @()
    Test-Memory 'feedback' @{ 'a.md' = New-Note 'feedback' @($fact) } @('a.md:4 regel')
    Test-Memory 'typ_nur_im_text' @{ 'a.md' = New-Note 'reference' @('type: feedback') } @()
    Test-Memory 'freigabe' @{ 'a.md' = New-Note 'reference' @($fact, 'Die Beispiel-Session darf den Schlauch nehmen.') } @('a.md:8 freigabe')
    Test-Memory 'freigabe_englisch' @{ 'a.md' = New-Note 'reference' @('The example owner allows watering.', 'Cutting the hose needs owner approval.') } @('a.md:7 freigabe', 'a.md:8 freigabe')
    Test-Memory 'owner_wort' @{ 'a.md' = New-Note 'reference' @('Abbauen nur auf Owner-Wort.') } @('a.md:7 freigabe')
    Test-Memory 'umschrieben' @{ 'a.md' = New-Note 'reference' @('Den Schlauch erst nach seinem Wort kappen.', 'Alles giessen nur nach Rückfrage.') } @('a.md:7 freigabe', 'a.md:8 freigabe')
    Test-Memory 'technikbegriffe' @{ 'a.md' = New-Note 'reference' @('Die Anfrage braucht bei GitHub ein Approve.', 'Meldung: Permission denied.') } @()
    Test-Memory 'regel' @{ 'a.md' = New-Note 'reference' @('Nie den Beispielschalter drehen.', '**How to apply:** so.') } @('a.md:7 regel', 'a.md:8 regel')
    $forms = 'The sub session is allowed to water.', 'Die Leitung kann den Hahn freigeben.', 'Sie gibt den Hahn dafuer frei.', 'Wir erlauben das Giessen.',
        "It needs the owner's approval.", 'Der Owner-Wortlaut liegt bei.'
    Test-Memory 'wortformen_freigabe' @{ 'a.md' = New-Note 'reference' $forms } @(7..12 | ForEach-Object { "a.md:$_ freigabe" })
    Test-Memory 'wortformen_regel' @{ 'a.md' = New-Note 'reference' @('Du musst giessen.', 'Ihr müsst giessen.') } @('a.md:7 regel', 'a.md:8 regel')
    Test-Memory 'zwei_arten_eine_zeile'@{ 'a.md' = New-Note 'reference' @('Immer erlaubt.') } @('a.md:7 freigabe', 'a.md:7 regel')
    Test-Memory 'sprint_datei' @{ 'sprint-9-notiz.md' = New-Note 'reference' @($fact) } @('sprint-9-notiz.md:1 sprint')
    Test-Memory 'sprint_text' @{ 'MEMORY.md' = @('# Memory Index', '- Sprint S9 beendet') } @('MEMORY.md:2 sprint')

    Test-StateFile 'sauber' $state @()
    Test-StateFile 'fremder_abschnitt' ($state + @('', '## Sonstiges', '- Text')) @('15 form (Abschnitt unbekannt)')
    Test-StateFile 'abschnitt_doppelt' ($state + @('', '## Sprint-Umfang')) @('15 form (Abschnitt doppelt)')
    Test-StateFile 'abschnitt_fehlt' @($state[0..10]) @('1 form (Abschnitt fehlt: Offene Fragen an den Owner)')
    Test-StateFile 'ohne_sprint' (Set-Line 3 '') @('1 form (Zeile Sprint: S<n> fehlt oder doppelt)')
    Test-StateFile 'sprint_doppelt' (Set-Line 4 'Sprint: S8') @('1 form (Zeile Sprint: S<n> fehlt oder doppelt)')
    Test-StateFile 'kopfzeile_fremd' (Set-Line 5 'Wetter: Regen') @('5 form (Kopfzeile unbekannt)')
    Test-StateFile 'kopftext' (Set-Line 5 'Ein freier Absatz.') @('5 form (Kopfzeile unbekannt)')
    Test-StateFile 'paket_ohne_zustand' (Set-Line 10 '- X1 Schlauch aufrollen.') @('10 form (Paketzeile ohne Zustand)')
    Test-StateFile 'paket_fremder_zustand' (Set-Line 10 '- X1 | halb | Schlauch aufrollen.') @('10 form (Paketzeile ohne Zustand)')
    Test-StateFile 'freigabe' (Set-Line 7 '- Owner-Freigabe: Schlauch holen.') @('7 freigabe')
    Test-StateFile 'regel' (Set-Line 10 '- X1 | Bau | Den Schlauch nie knicken.') @('10 regel')
    Test-StateFile 'aussage_statt_frage' (Set-Line 13 '1. Der Schlauch darf draussen liegen.') @('13 freigabe')
    Test-StateFile 'frage_mit_empfehlung' (Set-Line 13 '1. Darf der Schlauch bis 10.12. draussen liegen? Empfehlung: ja.') @()
    Test-StateFile 'aussage_nach_frage' (Set-Line 13 '1. Liegt er draussen? Er darf das.') @('13 freigabe')
    Test-StateFile 'kopfzeile_leitung' (Set-Line 5 'Leitung S9: local_beispiel') @()
    Test-StateFile 'abschnitt_mit_zusatz' (Set-Line 9 '## Arbeitspakete (Kennung | Zustand | Satz)') @()

    $both = Invoke-Check @('-MemoryDir', (Join-Path $tmp 'm_freigabe'), '-StandFile', (Join-Path $tmp 'gibt-es-nicht.md'))
    Check 'fehlender_stand_behaelt_funde' (($both.Code -ne 0) -and ($both.Found -contains 'a.md:8 freigabe') -and ($both.All -match '^\[FAIL\]')) (@("exit $($both.Code)") + $both.All)

    $secret = Invoke-Check @('-MemoryDir', (Join-Path $tmp 'm_freigabe'))
    Check 'ausgabe_ohne_inhalt' (($secret.Found.Count -gt 0) -and -not ($secret.All -match 'Schlauch|Beispiel')) $secret.All

    New-Item -ItemType Directory -Path (Join-Path $tmp 'leer') | Out-Null
    foreach ($case in @(
            @('leerer_ordner', @('-MemoryDir', (Join-Path $tmp 'leer'))),
            @('ordner_fehlt', @('-MemoryDir', (Join-Path $tmp 'gibt-es-nicht'))),
            @('stand_fehlt', @('-StandFile', (Join-Path $tmp 'gibt-es-nicht.md'))))) {
        $r = Invoke-Check $case[1]
        Check "rot $($case[0])" (($r.Code -ne 0) -and ($r.All -match '^\[FAIL\]')) (@("exit $($r.Code)") + $r.All)
    }
} finally {
    Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
}

if ($script:failed) { Write-Host "notes_check_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'notes_check_test: gruen' -ForegroundColor Green }
exit $script:failed
