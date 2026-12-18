#Requires -Version 7.6
# journal_test.ps1 -- prueft Form, Kette, Hand-Eintrag und gleichzeitiges Schreiben des Tagebuchs (scripts/lib/journal.ps1,
# scripts/dev/journal_add.ps1, journal_check.ps1) mit erfundenen Zeilen in Wegwerf-Ordnern. Kein Netz, kein Docker, kein echtes
# Tagebuch. Beim Nachtragen hier: Sprint-Wahl, fremde und kaputte Dateien, Doppel; Belege und Freigaben der echten Schreiber samt
# ihrem Nachtragen prueft scripts/dev/sprint_evidence_test.ps1.
# Usage: .\scripts\dev\journal_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
# Unter einem Commit-Haken zeigt GIT_DIR aufs echte Repo; ein git-Aufruf der Kette (lib/backlog.ps1 sucht so den Haupt-Checkout) traefe es.
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
$Utf8 = [System.Text.UTF8Encoding]::new($false)
$Exe = (Get-Process -Id $PID).Path
$Add = Join-Path $PSScriptRoot 'journal_add.ps1'
$Check = Join-Path $PSScriptRoot 'journal_check.ps1'
$Nl = [char]10
$Return = [char]0x23CE
# Eigene Muster und eigene Rechnung: Der Test uebernimmt die Form nicht aus der Bibliothek, die er prueft.
$Stamp = '\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}[+-]\d{2}:\d{2}'
function Get-Link([string]$Prev, [string]$Body) {
    $bytes = [System.Security.Cryptography.SHA256]::HashData($Utf8.GetBytes("$Prev$Nl$Body"))
    return [System.Convert]::ToHexString($bytes).ToLowerInvariant().Substring(0, 12)
}

$root = Join-Path ([IO.Path]::GetTempPath()) ('journal_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $root | Out-Null

function New-Main([string]$Name) {
    $p = Join-Path $root $Name
    New-Item -ItemType Directory -Force (Join-Path $p '.claude\sprint') | Out-Null
    return $p
}
function Get-Diary([string]$Main) { return (Join-Path $Main '.claude\sprint\tagebuch.md') }
function Get-Text([string]$Main) { $f = Get-Diary $Main; if ([IO.File]::Exists($f)) { return [IO.File]::ReadAllText($f, $Utf8) }; return '' }
function Set-Text([string]$Main, [string]$Text) { [IO.File]::WriteAllText((Get-Diary $Main), $Text, $Utf8) }
function Get-Rows([string]$Main) { return @((Get-Text $Main).Split($Nl) | Where-Object { $_ -ne '' }) }
function Invoke-Tool([string]$Script, [string[]]$Arguments) {
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File $Script @Arguments 2>&1 | Out-String
    return @{ Out = $out; Code = $LASTEXITCODE }
}
function Add-Hand([string]$Main, [string[]]$Arguments) { return (Invoke-Tool $Add (@('-MainRoot', $Main) + $Arguments)) }
function Invoke-DiaryCheck([string]$Main) {
    $r = Invoke-Tool $Check @('-MainRoot', $Main)
    $r.Found = @($r.Out -split "`r?`n" | Where-Object { $_ -match '^\S+:\d+ ' })
    return $r
}
function Assert-Found([string]$Main, [string[]]$Expect, [string]$Name) {
    $r = Invoke-DiaryCheck $Main
    $ok = ($r.Found -join '|') -ceq ($Expect -join '|') -and $(if ($Expect.Count) { $r.Code -ne 0 } else { $r.Code -eq 0 })
    Assert-That $ok $Name
    if (-not $ok) { Write-Host "         exit $($r.Code): $($r.Out)" }
}

try {
    # --- eine Zeile in fester Form ---
    $main = New-Main 'form'
    $r = Add-Hand $main @('-Art', 'Gehakt', '-Text', 'Der erfundene Lauf hing.')
    $rows = @(Get-Rows $main)
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 1 -and $rows[0] -cmatch "^- $Stamp \| Gehakt \| - \| Der erfundene Lauf hing\. \| [0-9a-f]{12}\z") 'zeile_form'
    $body = $rows[0].Substring(0, $rows[0].LastIndexOf(' | '))
    Assert-That ($rows[0].EndsWith((Get-Link '' $body))) 'kette_erste_zeile'
    $when = [datetimeoffset]::ParseExact(($rows[0].Substring(2, 25)), 'yyyy-MM-dd HH:mm:sszzz', [cultureinfo]::InvariantCulture)
    Assert-That ([math]::Abs(([datetimeoffset]::Now - $when).TotalMinutes) -lt 5 -and $when.Offset -eq [datetimeoffset]::Now.Offset) 'zeit_ortszeit_mit_abstand'
    $null = Add-Hand $main @('-Art', 'gehakt', '-Bezug', 'PR 12', '-Text', 'Zweite Zeile.')
    $rows = @(Get-Rows $main)
    $body = $rows[1].Substring(0, $rows[1].LastIndexOf(' | '))
    Assert-That ($rows.Count -eq 2 -and $rows[1] -cmatch ' \| Gehakt \| PR 12 \| Zweite Zeile\. \| ' -and $rows[1].EndsWith((Get-Link $rows[0] $body))) 'kette_haengt_an_vorzeile'

    $words = Join-Path $root 'wort.txt'
    # Here-String: Typografische Anfuehrungszeichen beenden sonst das Literal.
    $typed = @'
Sag „ja“ | oder ‚nein‘,  zwei Leerzeichen: nie kürzen.
'@
    [IO.File]::WriteAllText($words, "$typed`r`nZweiter Satz.`r`n", $Utf8)
    $r = Add-Hand $main @('-Art', 'Owner-Wort', '-TextDatei', $words)
    $rows = @(Get-Rows $main)
    Assert-That ($r.Code -eq 0 -and $rows[2].Contains("| Owner-Wort | - | $typed $Return Zweiter Satz. | ")) 'owner_wort_zeichen_fuer_zeichen'
    Assert-Found $main @() 'pruefung_sauber'

    # --- Kette: an einer Kopie von vier Zeilen ---
    $null = Add-Hand $main @('-Art', 'Gehakt', '-Text', 'Vierte Zeile GEHEIM.')
    $good = Get-Text $main
    $rows = @(Get-Rows $main)
    function Set-Rows([string]$Name, [string[]]$Rows, [string]$Eol = "$Nl") {
        $m = New-Main $Name
        Set-Text $m (($Rows -join $Eol) + $Eol)
        return $m
    }
    Assert-Found (Set-Rows 'alt' @($rows[0], $rows[1].Replace('Zweite', 'Zwote'), $rows[2], $rows[3])) @('tagebuch.md:2 kette') 'kette_alte_zeile_geaendert'
    Assert-Found (Set-Rows 'zeit' @($rows[0].Replace('- 2', '- 1'), $rows[1], $rows[2], $rows[3])) @('tagebuch.md:1 kette') 'kette_alte_zeit_geaendert'
    $m = Set-Rows 'letzte' @($rows[0], $rows[1], $rows[2], $rows[3].Replace('Vierte', 'Letzte'))
    Assert-Found $m @('tagebuch.md:4 kette') 'kette_letzte_zeile_geaendert'
    Assert-That (-not (Invoke-DiaryCheck $m).Out.Contains('GEHEIM')) 'pruefung_nennt_keinen_inhalt'
    Assert-Found (Set-Rows 'weg' @($rows[0], $rows[2], $rows[3])) @('tagebuch.md:2 kette') 'kette_zeile_geloescht'
    Assert-Found (Set-Rows 'dazu' @($rows[0], $rows[1], $rows[1], $rows[2], $rows[3])) @('tagebuch.md:3 kette') 'kette_zeile_eingeschoben'
    Assert-Found (Set-Rows 'crlf' $rows "`r`n") @() 'kette_crlf_bleibt_sauber'

    # --- Form ---
    Assert-Found (Set-Rows 'frei' ($rows + 'Ein freier Satz.')) @('tagebuch.md:5 form') 'form_freie_zeile'
    $foreign = "- 2026-01-10 10:00:00+01:00 | Lauf | - | Erfunden."
    Assert-Found (Set-Rows 'art' ($rows + "$foreign | $(Get-Link $rows[3] $foreign)")) @('tagebuch.md:5 form') 'form_fremde_art'
    $m = New-Main 'leerzeile'
    Set-Text $m ($good + $Nl)
    Assert-Found $m @('tagebuch.md:5 form') 'form_leerzeile'
    $r = Invoke-DiaryCheck (New-Main 'ohne')
    Assert-That ($r.Code -ne 0 -and $r.Out -match '\[FAIL\]') 'form_tagebuch_fehlt'

    # --- kaputter Bestand: angeknuepft wird an die rohe letzte Zeile ---
    $m = New-Main 'kaputt'
    Set-Text $m ($good + 'halbe Zei')
    $r = Add-Hand $m @('-Art', 'Gehakt', '-Text', 'Danach.')
    $rows = @(Get-Rows $m)
    $body = if ($rows.Count -eq 6) { $rows[5].Substring(0, $rows[5].LastIndexOf(' | ')) }
    Assert-That ($r.Code -eq 0 -and $rows.Count -eq 6 -and $rows[4] -ceq 'halbe Zei' -and $rows[5].EndsWith((Get-Link 'halbe Zei' $body)) -and (Get-Text $m).StartsWith($good + 'halbe Zei', [StringComparison]::Ordinal)) 'kaputt_neue_zeile_an_roher_letzter'
    Assert-Found $m @('tagebuch.md:5 form') 'kaputt_nur_die_alte_gemeldet'

    # --- Hand-Eintrag: was abgelehnt wird ---
    $m = New-Main 'nein'
    Set-Text $m $good
    $long = Join-Path $root 'lang.txt'
    [IO.File]::WriteAllText($long, ('a' * 2001), $Utf8)
    $empty = Join-Path $root 'leer.txt'
    [IO.File]::WriteAllText($empty, "`n`n", $Utf8)
    $rejected = [ordered]@{
        'technik_art_beleg'    = @{ a = @('-Art', 'Beleg', '-Text', 'x'); rx = 'nur die Technik' }
        'technik_art_freigabe' = @{ a = @('-Art', 'Freigabe', '-Text', 'x'); rx = 'nur die Technik' }
        'technik_art_deferred' = @{ a = @('-Art', 'Deferred', '-Text', 'x'); rx = 'nur die Technik' }
        'fremde_art'           = @{ a = @('-Art', 'Lauf', '-Text', 'x'); rx = 'Gehakt' }
        'ohne_art'             = @{ a = @('-Text', 'x'); rx = 'Gehakt' }
        'ohne_text'            = @{ a = @('-Art', 'Gehakt'); rx = 'Text' }
        'leerer_text'          = @{ a = @('-Art', 'Gehakt', '-TextDatei', $empty); rx = 'leer' }
        'text_und_datei'       = @{ a = @('-Art', 'Gehakt', '-Text', 'x', '-TextDatei', $words); rx = 'entweder' }
        'steuerzeichen'        = @{ a = @('-Art', 'Gehakt', '-Text', "eins$([char]0x1b)zwei"); rx = 'Steuerzeichen' }
        'unicode_trenner'      = @{ a = @('-Art', 'Gehakt', '-Text', "eins$([char]0x2028)zwei"); rx = 'Steuerzeichen' }
        'zu_lang'              = @{ a = @('-Art', 'Gehakt', '-TextDatei', $long); rx = '2000' }
        'bezug_mit_strich'     = @{ a = @('-Art', 'Gehakt', '-Bezug', 'a|b', '-Text', 'x'); rx = 'Bezug' }
        'bezug_umbruch'        = @{ a = @('-Art', 'Gehakt', '-Bezug', "a`nb", '-Text', 'x'); rx = 'Bezug' }
        'nachtragen_mit_text'  = @{ a = @('-Nachtragen', '-Text', 'x'); rx = 'allein' }
    }
    foreach ($name in $rejected.Keys) {
        Set-Text $m $good
        $r = Add-Hand $m $rejected[$name].a
        Assert-That ($r.Code -eq 1 -and $r.Out -match $rejected[$name].rx -and (Get-Text $m) -ceq $good) "abgelehnt_$name"
        if ($r.Code -ne 1 -or $r.Out -notmatch $rejected[$name].rx) { Write-Host "         exit $($r.Code): $($r.Out)" }
    }
    Set-Text $m $good
    [IO.File]::WriteAllText($long, ('a' * 2000), $Utf8)
    $r = Add-Hand $m @('-Art', 'Gehakt', '-TextDatei', $long)
    Assert-That ($r.Code -eq 0 -and @(Get-Rows $m)[-1].Contains('a' * 2000)) 'text_2000_geht'

    # --- Schreiber der Bibliothek (Technik-Arten) ---
    $m = New-Main 'lib'
    $null = Add-JournalLine $m 'Hochladen' 'feat/erfunden@0123456789ab' 'Erfunden hochgeladen.'
    Assert-That (@(Get-Rows $m).Count -eq 1 -and @(Get-Rows $m)[0] -cmatch ' \| Hochladen \| feat/erfunden@0123456789ab \| ') 'lib_technik_art'
    $msg = try { $null = Add-JournalLine $m 'Lauf' '-' 'x'; '' } catch { $_.Exception.Message }
    Assert-That ($msg -match 'Lauf' -and @(Get-Rows $m).Count -eq 1) 'lib_prueft_die_form_beim_schreiben'
    # Red und Green schreibt kein Skript mehr; alte Zeilen dieser Arten bleiben bekannt und lesbar.
    $null = Add-JournalLine $m 'Red' 'alt/s9-erfunden 0123456789ab lokal' 'alte Zeile: Tests rot'
    $null = Add-JournalLine $m 'Extension' 's9-p1' 'local_erfunden: scripts/dev/erfunden.ps1'  # lint-ignore: erfundener Pfad
    $null = Add-JournalLine $m 'Deferred' 's9-p1 0123456789ab finding=2' 'docs/erfunden.md:3: erfundener Grund'  # lint-ignore: erfundener Pfad
    $r = Invoke-DiaryCheck $m
    $diary = @(Get-SprintCloseDiary $m)
    Assert-That ($r.Code -eq 0 -and $diary.Count -eq 4 -and $diary[1].Art -ceq 'Red' -and $diary[1].Known) 'lib_alte_art_red_lesbar'
    Assert-That ($diary[2].Art -ceq 'Extension' -and $diary[2].Known -and $diary[2].Bezug -ceq 's9-p1') 'lib_erweiterung_mit_kette'
    Assert-That ($diary[3].Art -ceq 'Deferred' -and $diary[3].Known -and $diary[3].Bezug -ceq 's9-p1 0123456789ab finding=2') 'lib_auf_der_liste_mit_kette'
    # Eine Zeile in Tagebuch-Form mit unbekannter Art (etwa aus einem neueren Stand) bleibt sichtbar: Objekt mit Known = $false und Warnung.
    $rows = @(Get-Rows $m); $body = '- 2026-01-02 03:04:05+01:00 | Erfunden | - | x'
    Set-Text $m (($rows + "$body | $(Get-Link $rows[-1] $body)") -join $Nl + $Nl)
    $all = @(Get-SprintCloseDiary $m 3>&1)
    $warned = @($all | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }); $diary = @($all | Where-Object { $_ -isnot [System.Management.Automation.WarningRecord] })
    Assert-That ($diary.Count -eq 5 -and $diary[4].Art -ceq 'Erfunden' -and -not $diary[4].Known -and @($warned | Where-Object { "$_" -match "unbekannte Art 'Erfunden'" }).Count -eq 1) 'leser_zeigt_unbekannte_art'
    Assert-That (-not @($diary | Where-Object { $_.Art -ceq 'Einspielen' }).Count -and @($diary | Where-Object Known).Count -eq 4) 'unbekannte_art_zaehlt_nicht_als_bekannte'

    # --- Tab und einzelner Wagenruecklauf im Wortlaut ---
    $m = New-Main 'tab'
    $tab = Join-Path $root 'tab.txt'
    [IO.File]::WriteAllText($tab, "a`tb`rc", $Utf8)
    $r = Add-Hand $m @('-Art', 'Owner-Wort', '-TextDatei', $tab)
    Assert-That ($r.Code -eq 0 -and (Get-Text $m).Contains("| a`tb $Return c | ")) 'owner_wort_mit_tab_und_cr'

    # --- fehlende Zeilen: welche Sprints und welche Dateien (Register und Belege erfunden) ---
    function Add-Evidence([string]$Main, [string]$Sprint, [string]$Paket, [string]$Name, [string]$Content) {
        [IO.File]::WriteAllText((Join-Path $Main ".claude\sprint\$Sprint.json"), "{`"sprint`":`"$Sprint`",`"pakete`":[{`"paket`":`"$Paket`"}]}", $Utf8)
        $dir = Join-Path $Main ".claude\sprint\belege\$Sprint\$Paket"
        $null = New-Item -ItemType Directory -Force $dir
        [IO.File]::WriteAllText((Join-Path $dir "$Name.json"), $Content, $Utf8)
    }
    function New-Code([string]$Hex) { return "{`"check`":`"code`",`"bis`":`"$($Hex * 40)`",`"funde`":0,`"abgelehnt`":0,`"offen`":0}" }

    $m = New-Main 'sprints'
    Add-Evidence $m 's9' 'bb' "code-$('a' * 40)" (New-Code 'a')
    Add-Evidence $m 's10' 'cc' "code-$('b' * 40)" (New-Code 'b')
    $null = Add-Hand $m @('-Nachtragen')
    $rows = @(Get-Rows $m)
    Assert-That ($rows.Count -eq 1 -and $rows[0] -cmatch ' \| s10-cc ') 'nachtragen_ohne_leitung_juengster_sprint'
    Add-Evidence $m 's11' 'dd' "code-$('c' * 40)" (New-Code 'c')
    $r = Invoke-DiaryCheck $m
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'belege/s11/dd/' -and $r.Out -notmatch 'belege/s9/') 'spaeterer_sprint_ohne_leitung_gemeldet'

    $m = New-Main 'datei'
    Add-Evidence $m 's5' 'ee' "code-$('0' * 40)" '{'
    Add-Evidence $m 's5' 'ee' "code-$('d' * 40)" (New-Code 'd')
    Add-Evidence $m 's5' 'ee' 'Kopie von code' (New-Code 'e')
    $r = Add-Hand $m @('-Nachtragen')
    Assert-That ($r.Code -eq 1 -and $r.Out -match "code-$('0' * 40)\.json" -and @(Get-Rows $m).Count -eq 1) 'nachtragen_kaputte_datei_haelt_nicht_auf'
    $r = Invoke-DiaryCheck $m
    Assert-That ($r.Out -match "code-$('0' * 40)\.json" -and $r.Out -notmatch 'Kopie') 'fremde_datei_zaehlt_nicht'

    $m = New-Main 'einmal'
    $obj = (New-Code 'f') | ConvertFrom-Json
    foreach ($n in 1, 2) { $null = Add-JournalEvidence -Main $m -Obj $obj -Sprint 's1' -Paket 'ff' -Sha ('1' * 64) }
    Assert-That (@(Get-Rows $m).Count -eq 1) 'beleg_zeile_nur_einmal'

    $m = New-Main 'zitat'
    $null = Add-Hand $m @('-Art', 'Gehakt', '-Text', "Zitat: | Beleg | s1-ff $('f' * 12) beleg=$('1' * 12) | Ende")
    $null = Add-JournalEvidence -Main $m -Obj $obj -Sprint 's1' -Paket 'ff' -Sha ('1' * 64)
    Assert-That (@(Get-Rows $m).Count -eq 2) 'zitat_im_text_ist_keine_beleg_zeile'

    # Das Tagebuch beginnt je Sprint neu: Die Zeile eines Belegs steht dann im archivierten Tagebuch (Archiv des Sprints); die Leser finden sie dort.
    $m = New-Main 'archiv'
    Add-Evidence $m 's5' 'hh' "code-$('a' * 40)" (New-Code 'a')
    $null = Add-Hand $m @('-Nachtragen')
    Assert-That (@(Get-Rows $m).Count -eq 1) 'archiv_beleg_zeile_vor_dem_neubeginn'
    $archDir = Join-Path $m '.local\sprint-archive\s5'
    $null = New-Item -ItemType Directory -Force $archDir
    Move-Item -LiteralPath (Get-Diary $m) -Destination (Join-Path $archDir 'tagebuch.md')
    $null = Add-Hand $m @('-Art', 'Gehakt', '-Text', 'Neubeginn nach s5')
    Assert-Found $m @() 'archiv_beleg_ohne_zeile_nicht_gemeldet_nach_neubeginn'
    $r = Add-Hand $m @('-Nachtragen')
    Assert-That ($r.Code -eq 0 -and @(Get-Rows $m).Count -eq 1) 'archiv_nachtragen_schreibt_nichts_nach'
    $fromArchive = @(Get-SprintCloseDiary $m (Join-Path $archDir 'tagebuch.md'))
    Assert-That ($fromArchive.Count -eq 1 -and $fromArchive[0].Art -ceq 'Beleg' -and @(Get-SprintCloseDiary $m).Count -eq 1) 'archiv_leser_nimmt_eine_datei_zur_wahl'
    Remove-Item -LiteralPath (Join-Path $archDir 'tagebuch.md')
    $r = Invoke-DiaryCheck $m
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'belege/s5/hh/') 'archiv_ohne_archiviertes_tagebuch_wieder_gemeldet'

    # -NurEinmal: Eine Zeile, die schon im archivierten Tagebuch ihres Sprints steht, wird nach dem Neubeginn nicht noch einmal geschrieben.
    $m = New-Main 'archiv_einmal'
    $null = Add-JournalLine $m 'Einspielen' 's5-hh 0123456789ab' 'erfunden'
    $archDir = Join-Path $m '.local\sprint-archive\s5'
    $null = New-Item -ItemType Directory -Force $archDir
    Move-Item -LiteralPath (Get-Diary $m) -Destination (Join-Path $archDir 'tagebuch.md')
    $r = Add-JournalLine $m 'Einspielen' 's5-hh 0123456789ab' 'erfunden' -NurEinmal
    Assert-That ($null -eq $r -and @(Get-Rows $m).Count -eq 0) 'archiv_nur_einmal_schreibt_archivierte_zeile_nicht_noch_einmal'
    $null = Add-JournalLine $m 'Einspielen' 's5-hh 0123456789ab' 'erfunden'
    $null = Add-JournalLine $m 'Einspielen' 's5-hh ba9876543210' 'erfunden' -NurEinmal
    $null = Add-JournalLine $m 'Einspielen' 's6-hh 0123456789ab' 'erfunden' -NurEinmal
    Assert-That (@(Get-Rows $m).Count -eq 3) 'archiv_nur_einmal_schreibt_andere_zeilen_und_ohne_schalter_immer'

    # Ein Ordner am Ort des Tagebuchs: Ein Schreibfehler trifft jede Datei und bricht beim ersten Mal ab.
    $m = New-Main 'zu'
    Add-Evidence $m 's5' 'gg' "code-$('a' * 40)" (New-Code 'a')
    Add-Evidence $m 's5' 'gg' "code-$('b' * 40)" (New-Code 'b')
    $null = New-Item -ItemType Directory -Force (Get-Diary $m)
    $r = Add-Hand $m @('-Nachtragen')
    Assert-That ($r.Code -eq 1 -and $r.Out -notmatch 'nicht nachgetragen') 'nachtragen_bricht_bei_schreibfehler_ab'

    $m = New-Main 'stand'
    $msg = try { $null = Add-JournalEvidence -Main $m -Obj ([pscustomobject]@{ check = 'code' }) -Sprint 's1' -Paket 'hh' -Sha ('2' * 64); '' } catch { $_.Exception.Message }
    Assert-That ($msg -match 'ohne Stand' -and @(Get-Rows $m).Count -eq 0) 'beleg_ohne_stand_abgelehnt'

    # Die Sperre ist je Thread wiedereintretbar: Aufgeben muss ein zweiter Prozess, hier mit kurzer Wartezeit.
    $m = New-Main 'belegt'
    $short = Join-Path $root 'kurz.ps1'
    [IO.File]::WriteAllText($short, ". '$(Join-Path $PSScriptRoot '..\lib\journal.ps1')'`n`$JournalLockWaitMs = 300`ntry { `$null = Add-JournalLine '$m' 'Gehakt' '-' 'x' } catch { [Console]::Error.WriteLine(`$_.Exception.Message); exit 1 }`n", $Utf8)
    $mutex = [System.Threading.Mutex]::new($false, (Get-SprintLockName (Get-JournalPath $m)))
    $null = $mutex.WaitOne(10000)
    try {
        $r = Invoke-Tool $short @()
        Assert-That ($r.Code -eq 1 -and $r.Out -match 'belegt' -and @(Get-Rows $m).Count -eq 0) 'sperre_belegt_gibt_auf'
    } finally { $mutex.ReleaseMutex(); $mutex.Dispose() }

    # --- zwei Schreiber: Der Test haelt die Sperre selbst, beide muessen davor warten ---
    $m = New-Main 'zwei'
    $null = Add-Hand $m @('-Art', 'Gehakt', '-Text', 'Vorher.')
    $before = Get-Text $m
    $mutex = [System.Threading.Mutex]::new($false, (Get-SprintLockName (Get-JournalPath $m)))
    $null = $mutex.WaitOne(10000)
    $procs = @()
    try {
        foreach ($n in 'eins', 'zwei') {
            $line = "-NoProfile -ExecutionPolicy Bypass -File `"$Add`" -MainRoot `"$m`" -Art Gehakt -Text $n"
            $procs += Start-Process -FilePath $Exe -ArgumentList $line -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $root "$n.out") -RedirectStandardError (Join-Path $root "$n.err")
        }
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        while ($watch.Elapsed.TotalSeconds -lt 6 -and (Get-Text $m) -ceq $before) { Start-Sleep -Milliseconds 200 }
        Assert-That ((Get-Text $m) -ceq $before -and @($procs | Where-Object { $_.HasExited }).Count -eq 0) 'sperre_haelt_schreiber_auf'
    } finally { $mutex.ReleaseMutex(); $mutex.Dispose() }
    foreach ($p in $procs) { $null = $p.WaitForExit(60000) }
    Assert-That (@(Get-Rows $m).Count -eq 3) 'zwei_schreiber_zwei_ganze_zeilen'
    Assert-Found $m @() 'zwei_schreiber_kette_heil'

    $m = New-Main 'acht'
    1..8 | ForEach-Object -ThrottleLimit 8 -Parallel {
        & $using:Exe -NoProfile -ExecutionPolicy Bypass -File $using:Add -MainRoot $using:m -Art Gehakt -Text "Nummer $_" *> $null
    }
    $got = @(Get-Rows $m | Where-Object { $_ -cmatch '\| Nummer [1-8] \|' })
    Assert-That ($got.Count -eq 8) 'acht_gleichzeitig_acht_zeilen'
    Assert-Found $m @() 'acht_gleichzeitig_kette_heil'
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "journal_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'journal_test: gruen' -ForegroundColor Green }
exit $script:failed
