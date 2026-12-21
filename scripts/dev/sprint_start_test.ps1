#Requires -Version 7.6
# sprint_start_test.ps1 -- prueft die Start-Skripte des Sprints (scripts/dev/sprint_lead.ps1, sprint_lead_release.ps1,
# sprint_brief.ps1, sprint_slot.ps1, Bibliothek scripts/lib/sprint_start.ps1) in einem Wegwerf-Repo mit eigener Ablauf-Datei
# (Hoechstzahl 2). Kein Docker, kein Netz; belegte Ports kommen ueber -InUsePorts.
# Usage: .\scripts\dev\sprint_start_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
. (Join-Path $PSScriptRoot '..\lib\sprint_start.ps1')
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$Exe = (Get-Process -Id $PID).Path
$Lead = 'local_aaaa0001'; $Other = 'local_bbbb0002'

function Invoke-Cli([string]$Name, [string[]]$CliArgs) {
    $out = & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "$Name.ps1") @CliArgs 2>&1 | Out-String
    return @{ Out = $out; Code = $LASTEXITCODE }
}
function Get-Register([string]$S = 's7') { return [IO.File]::ReadAllText((Join-Path $sandbox ".claude\sprint\$S.json"), $Utf8) | ConvertFrom-Json -DateKind String }
function New-OldEntry([string]$P, [string]$S) { return [ordered]@{ paket = $P; state = $S; brief = ''; role = 'work_design'; model = 'opus'; effort = 'high'; session = $null; start = $null; bereit_at = '2030-01-01T00:00:00Z'; belegt_at = $null; laeuft_at = $null; fertig_at = $null } }
function Get-TestPackage([string]$P, [string]$S = 's7') { return @((Get-Register $S).pakete | Where-Object paket -EQ $P)[0] }

Clear-GitEnvironment
$root = Join-Path ([IO.Path]::GetTempPath()) ('sprint_start_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$sandbox = Join-Path $root 'repo'
New-Item -ItemType Directory -Force $sandbox | Out-Null
try {
    Initialize-GitSandbox $sandbox
    Write-SandboxFile 'README.md' "erfunden`n"
    Write-SandboxFile '.gitignore' ".claude/`n"
    Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'start')
    $mainHead = "$(& git -C $sandbox rev-parse main)".Trim()

    $def = [IO.File]::ReadAllText((Join-Path $PSScriptRoot '..\..\config\process.json'), $Utf8) | ConvertFrom-Json -DateKind String
    $def.limits.max_sessions = 2
    $proc = Join-Path $root 'process.json'
    [IO.File]::WriteAllText($proc, ($def | ConvertTo-Json -Depth 20), $Utf8)
    $common = @('-MainRoot', $sandbox, '-ProcessFile', $proc)

    # Wortlaut mit typografischen Anfuehrungszeichen, Dollar, Backticks und Ueberschrift: muss Byte fuer Byte im Brief stehen.
    $wording = "Start dieser Session, getippt am 01.01.2030:`n" + [char]0x201E + 'Baue das Ding mit $geld und `code`.' + [char]0x201C + "`n## keine Ueberschrift`n"
    $wordingFile = Join-Path $root 'wort.md'; [IO.File]::WriteAllText($wordingFile, $wording.Replace("`n", "`r`n"), $Utf8)
    $taskFile = Join-Path $root 'auf.md'; [IO.File]::WriteAllText($taskFile, "Baue AUFGABE_X.`nFertig, wenn: FERTIG_Y.`n", $Utf8)
    $briefArgs = @('-Rolle', 'work_design', '-WortlautDatei', $wordingFile, '-AufgabeDatei', $taskFile, '-Dateien', 'scripts/dev/neu_*.ps1,CLAUDE.md,scripts/lib/*.ps1', '-Zusatz', 'build-ui', '-Cause', 'task')

    # --- Anmeldung der Sprint-Leitung ---
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'p1', '-SessionId', $Lead) + $briefArgs + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'nicht als Sprint-Leitung angemeldet') '01_ohne_anmeldung_kein_brief'
    $r = Invoke-Cli 'sprint_lead' (@('-Anmelden', '-Sprint', 's7', '-SessionId', $Lead, '-MainRoot', $sandbox))
    Assert-That ($r.Code -eq 0 -and (Get-SprintLead $sandbox).id -eq $Lead) '02_anmeldung'
    $since = (Get-SprintLead $sandbox).since
    $r = Invoke-Cli 'sprint_lead' (@('-Anmelden', '-Sprint', 's7', '-SessionId', $Other, '-MainRoot', $sandbox))
    Assert-That ($r.Code -ne 0 -and $r.Out -match $Lead -and $r.Out -match 'sprint_lead_release') '03_zweite_leitung_abgelehnt'
    $r = Invoke-Cli 'sprint_lead' (@('-Anmelden', '-Sprint', 's7', '-SessionId', $Lead, '-MainRoot', $sandbox))
    Assert-That ($r.Code -eq 0 -and (Get-SprintLead $sandbox).since -eq $since) '04_erneute_anmeldung_gleich'
    $r = Invoke-Cli 'sprint_lead' (@('-Abmelden', '-SessionId', $Other, '-MainRoot', $sandbox))
    Assert-That ($r.Code -ne 0 -and (Get-SprintLead $sandbox).id -eq $Lead) '05_fremdes_abmelden_abgelehnt'
    $r = Invoke-Cli 'sprint_lead' (@('-Anmelden', '-Sprint', 'S 7', '-SessionId', $Lead, '-MainRoot', $sandbox))
    Assert-That ($r.Code -ne 0) '06_sprint_name_ungueltig'
    $r = Invoke-Cli 'sprint_lead' (@('-Anmelden', '-Sprint', 'S7', '-SessionId', $Other, '-MainRoot', $sandbox))
    Assert-That ($r.Code -ne 0 -and (Get-SprintLead $sandbox).id -eq $Lead) '06b_sprint_gross_geschrieben_ungueltig'

    # --- Brief ---
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'p1', '-SessionId', $Other) + $briefArgs + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'nicht als Sprint-Leitung') '07_nicht_leitung_kein_brief'
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'p1', '-SessionId', $Lead) + $briefArgs + $common)
    $briefPath = Join-Path $sandbox '.claude\plans\s7\brief-p1.md'
    Assert-That ($r.Code -eq 0 -and (Test-Path $briefPath)) '08_brief_geschrieben'
    $text = if (Test-Path $briefPath) { [IO.File]::ReadAllText($briefPath, $Utf8) } else { '' }
    $wordingLf = $wording.TrimEnd("`n")
    # Ab version 2 steht Wortlaut, Aufgabe und Weg nur einmal im Brief: im Maschinenteil (der Text verweist darauf).
    $data0 = Read-SprintBrief $briefPath
    $prose = $text.Substring(0, $text.IndexOf('## Maschinenteil'))
    Assert-That ($data0.wortlaut -ceq $wordingLf -and -not $prose.Contains($wordingLf) -and $text -match 'stehen nur im Maschinenteil') '09_wortlaut_unveraendert_einmal_im_maschinenteil'
    Assert-That ($text -match 'Bei Widerspruch gilt die geschützte Zone\.') '10_satz_geschuetzte_zone'
    Assert-That ($text -match 'gehören in diesem Sprint nur diesem Arbeitspaket') '11_satz_besitz'
    Assert-That ($text -match 'Modell opus, Denkstufe high') '12_modell_denkstufe_aus_rolle'
    $steps = @(($def.phases | Where-Object id -EQ 'work').steps)
    Assert-That ($steps.Count -gt 0 -and @($data0.way).Count -eq $steps.Count -and @($steps | Where-Object { @($data0.way.text) -cnotcontains $_.text }).Count -eq 0 -and @($steps | Where-Object { $prose.Contains($_.text) }).Count -eq 0) '13_weg_aus_ablauf_datei_einmal_im_maschinenteil'
    Assert-That ($data0.aufgabe -match 'AUFGABE_X' -and $data0.aufgabe -match 'FERTIG_Y' -and $prose -notmatch 'AUFGABE_X') '14_aufgabe_einmal_im_maschinenteil'
    Assert-That ($text.Contains('`/build-ui`')) '15_zusatz_mit_skill_namen'
    $data = Read-SprintBrief $briefPath
    Assert-That ($data.wortlaut -eq $wordingLf -and $data.model -eq 'opus' -and $data.effort -eq 'high' -and $null -eq $data.start) '16_maschinenteil'
    Assert-That ((@($data.protected_files) -join ',') -eq 'CLAUDE.md') '17_zone_nur_einzeln_genannt'
    Assert-That ((Test-SprintBrief $briefPath) -and (Get-TestPackage 'p1').state -eq 'bereit') '18_brief_intakt_und_bereit'
    # Nachschau-Punkt: Werte aus der Ablauf-Datei im Maschinenteil, Zeile unter Start; Start ist allein laeuft_at.
    $rp = $def.review_point
    Assert-That ([int]$data.review_point.work_hours -eq [int]$rp.work_hours -and [int]$data.review_point.quota_points -eq [int]$rp.quota_points) '18b_nachschau_punkt_im_maschinenteil'
    Assert-That ($text.Contains("- Nachschau-Punkt: $($rp.work_hours) Stunden seit dem Start ohne Warten auf das Ja des Owners zum Plan oder $($rp.quota_points) Prozentpunkte Wochen-Kontingent, was zuerst kommt (Weg, Schritt 11). Start ist der Eintrag der Leitung beim Start.")) '18c_nachschau_punkt_zeile_unter_start'
    # Ein Brief von vor dem Nachschau-Punkt (ohne Feld) bleibt gueltig.
    $old = Read-SprintBrief $briefPath; $old.PSObject.Properties.Remove('review_point')
    $oldPath = Join-Path $root 'alt-brief.md'
    Write-SprintBrief $oldPath $old
    Assert-That ((Test-SprintBrief $oldPath) -and -not ([IO.File]::ReadAllText($oldPath, $Utf8)).Contains('- Nachschau-Punkt:')) '18d_alter_brief_ohne_nachschau_punkt_gueltig'
    # Ablauf-Datei ohne oder mit ungueltigem Nachschau-Punkt: kein Brief, laute Meldung.
    foreach ($case in @(@{ n = '18e_ohne_nachschau_punkt'; v = $null }, @{ n = '18f_nachschau_punkt_null'; v = @{ work_hours = 0; quota_points = 5 } }, @{ n = '18g_nachschau_punkt_text'; v = @{ work_hours = 'acht'; quota_points = 5 } })) {
        $d3 = [IO.File]::ReadAllText($proc, $Utf8) | ConvertFrom-Json -DateKind String
        $d3.PSObject.Properties.Remove('review_point')
        if ($case.v) { $d3 | Add-Member -NotePropertyName review_point -NotePropertyValue ([pscustomobject]$case.v) }
        $proc3 = Join-Path $root 'process-rp.json'; [IO.File]::WriteAllText($proc3, ($d3 | ConvertTo-Json -Depth 20), $Utf8)
        $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'rp', '-SessionId', $Lead) + $briefArgs + @('-MainRoot', $sandbox, '-ProcessFile', $proc3))
        Assert-That ($r.Code -ne 0 -and $r.Out -match 'review_point' -and -not (Test-Path (Join-Path $sandbox '.claude\plans\s7\brief-rp.md'))) $case.n
    }
    # Anlass (Feld cause, Form 3): Die Leitung entscheidet bei jedem Brief; ohne Angabe oder mit fremdem Wert kein Brief.
    Assert-That ("$($data0.cause)" -ceq 'task' -and [int]$data0.version -eq 3 -and $text.Contains('- Anlass laut Leitung: Auftrag (`cause: task`), kein Fehler-Paket.')) '18h_anlass_auftrag_form_3'
    $noCause = @($briefArgs[0..($briefArgs.Count - 3)])
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'cz', '-SessionId', $Lead) + $noCause + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match '-Cause' -and -not (Test-Path (Join-Path $sandbox '.claude\plans\s7\brief-cz.md'))) '18i_ohne_anlass_kein_brief'
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'cz', '-SessionId', $Lead) + $noCause + @('-Cause', 'fehler') + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'bug' -and -not (Test-Path (Join-Path $sandbox '.claude\plans\s7\brief-cz.md'))) '18j_fremder_anlass_kein_brief'
    $bug = Read-SprintBrief $briefPath; $bug.cause = 'bug'
    $bugPath = Join-Path $root 'fehler-brief.md'
    Write-SprintBrief $bugPath $bug
    Assert-That ((Test-SprintBrief $bugPath) -and ([IO.File]::ReadAllText($bugPath, $Utf8)).Contains('- Anlass laut Leitung: Fehler (`cause: bug`). Das Paket kommt nur mit der Zeile Nachstellung weiter (Weg, Schritt 4; `scripts/dev/sprint_evidence.ps1 -Repro`).')) '18k_anlass_fehler_zeile'
    # Uebergang: Ein Brief der Form 2 (vor der Regel, ohne cause) bleibt gueltig und hat keine Anlass-Zeile.
    $f2 = Read-SprintBrief $briefPath; $f2.PSObject.Properties.Remove('cause'); $f2.version = 2
    $f2Path = Join-Path $root 'form2-brief.md'
    Write-SprintBrief $f2Path $f2
    Assert-That ((Test-SprintBrief $f2Path) -and -not ([IO.File]::ReadAllText($f2Path, $Utf8)).Contains('- Anlass')) '18l_form_2_ohne_anlass_gueltig'
    $msg = $null; try { $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket 'cz' -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files @('x.ps1') -ProcessFile $proc -Cause 'Bug' } catch { $msg = "$_" }
    Assert-That ($msg -match 'cause' -and -not (Test-Path (Join-Path $sandbox '.claude\plans\s7\brief-cz.md'))) '18m_bibliothek_anlass_exakt'

    $bad = @(
        @{ n = '19a_ohne_wortlaut'; a = @('-Rolle', 'work_design', '-AufgabeDatei', $taskFile, '-Dateien', 'x.ps1') },
        @{ n = '19b_ohne_aufgabe'; a = @('-Rolle', 'work_design', '-WortlautDatei', $wordingFile, '-Dateien', 'x.ps1') },
        @{ n = '19c_ohne_dateien'; a = @('-Rolle', 'work_design', '-WortlautDatei', $wordingFile, '-AufgabeDatei', $taskFile) },
        @{ n = '19d_rolle_unbekannt'; a = @('-Rolle', 'check', '-WortlautDatei', $wordingFile, '-AufgabeDatei', $taskFile, '-Dateien', 'x.ps1') },
        @{ n = '19e_zusatz_unbekannt'; a = @('-Rolle', 'work_design', '-WortlautDatei', $wordingFile, '-AufgabeDatei', $taskFile, '-Dateien', 'x.ps1', '-Zusatz', 'build-missing') },
        @{ n = '19f_weg_als_zusatz'; a = @('-Rolle', 'work_design', '-WortlautDatei', $wordingFile, '-AufgabeDatei', $taskFile, '-Dateien', 'x.ps1', '-Zusatz', 'build-feature') },
        @{ n = '19g_pfad_ausserhalb'; a = @('-Rolle', 'work_design', '-WortlautDatei', $wordingFile, '-AufgabeDatei', $taskFile, '-Dateien', '../x.ps1') }
    )
    foreach ($b in $bad) {
        $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'q9', '-SessionId', $Lead) + $b.a + @('-Cause', 'task') + $common)
        Assert-That ($r.Code -ne 0 -and -not (Test-Path (Join-Path $sandbox '.claude\plans\s7\brief-q9.md'))) $b.n
    }
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'Q9', '-SessionId', $Lead) + $briefArgs + $common)
    Assert-That ($r.Code -ne 0 -and -not (Test-Path (Join-Path $sandbox '.claude\plans\s7\brief-Q9.md'))) '19h_paket_gross_geschrieben'
    $fenceFile = Join-Path $root 'fence.md'; [IO.File]::WriteAllText($fenceFile, "vorher`n" + $SprintBriefFence + "`nnachher`n", $Utf8)
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'q9', '-SessionId', $Lead, '-Rolle', 'work_design', '-WortlautDatei', $fenceFile, '-AufgabeDatei', $taskFile, '-Dateien', 'x.ps1', '-Cause', 'task') + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'Kopfzeile') '20_wortlaut_mit_kopfzeile_abgelehnt'
    $foreign = Join-Path $sandbox '.claude\plans\s7\brief-hand.md'; [IO.File]::WriteAllText($foreign, "von Hand`n", $Utf8)
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'hand', '-SessionId', $Lead) + $briefArgs + $common)
    Assert-That ($r.Code -ne 0 -and [IO.File]::ReadAllText($foreign, $Utf8) -eq "von Hand`n") '21_fremder_brief_bleibt'

    # Hand-Aenderungen fallen auf.
    $copy = Join-Path $root 'copy.md'
    # Nur die erste Stelle (Text), nicht den Maschinenteil: sonst passen beide wieder zusammen.
    [IO.File]::WriteAllText($copy, $text.Replace('Modell opus', 'Modell sonnet'), $Utf8)
    Assert-That (-not (Test-SprintBrief $copy)) '22_text_geaendert_rot'
    [IO.File]::WriteAllText($copy, $text.Replace('"scripts/dev/neu_*.ps1"', '"scripts/**"'), $Utf8)
    Assert-That (-not (Test-SprintBrief $copy)) '23_maschinenteil_geaendert_rot'

    # --- Platz belegen, Hoechstzahl, Vorschlag ---
    foreach ($p in 'p2', 'p3') { $null = Invoke-Cli 'sprint_brief' (@('-Paket', $p, '-SessionId', $Lead) + $briefArgs + $common) }
    $res = Join-Path $sandbox '.claude\substrate_reservations.txt'
    $regBefore = [IO.File]::ReadAllText((Join-Path $sandbox '.claude\sprint\s7.json'), $Utf8)
    $r = Invoke-Cli 'sprint_slot' (@('-Vorschlag', '-SessionId', $Lead) + $common)
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'Freie Plätze: 2' -and $r.Out -match 'p1' -and $r.Out -match 'p2' -and $r.Out -notmatch 'p3' -and $r.Out -match 'opus' -and $r.Out -match 'high') '24_vorschlag_nennt_plaetze_und_pakete'
    Assert-That ([IO.File]::ReadAllText((Join-Path $sandbox '.claude\sprint\s7.json'), $Utf8) -eq $regBefore) '25_vorschlag_aendert_nichts'

    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p1', '-SessionId', $Lead, '-InUsePorts', '55432,5681') + $common)
    $d1 = Read-SprintBrief $briefPath
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'model: opus' -and $r.Out -match 'effort: high' -and $r.Out -match 'source_branch: main') '26_belegen_nennt_start_werte'
    Assert-That ($r.Out -match '-Laeuft -Paket p1 -Id <[^>]+> -Branch <[^>]+>') '26b_belegen_nennt_laeuft_mit_zweig'
    Assert-That ($d1.start.branch -eq 'main' -and $d1.start.commit -eq $mainHead -and $d1.start.db_port -eq 55433 -and $d1.start.n8n_port -eq 5682 -and (Test-SprintBrief $briefPath)) '27_brief_mit_start_und_intakt'
    Assert-That ((Get-TestPackage 'p1').state -eq 'belegt' -and [IO.File]::ReadAllText($res, $Utf8) -match 'dbport-55433' -and [IO.File]::ReadAllText($res, $Utf8) -match 'n8nport-5682') '28_belegt_und_ports_reserviert'
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'p1', '-SessionId', $Lead) + $briefArgs + $common)
    Assert-That ($r.Code -ne 0) '29_belegter_brief_nicht_neu'
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p2', '-SessionId', $Lead, '-InUsePorts', '') + $common)
    Assert-That ($r.Code -eq 0) '30_zweiter_platz'
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p3', '-SessionId', $Lead, '-InUsePorts', '') + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'Höchstzahl' -and (Get-TestPackage 'p3').state -eq 'bereit') '31_hoechstzahl_lehnt_ab'
    $r = Invoke-Cli 'sprint_slot' (@('-Laeuft', '-Paket', 'p1', '-Id', 'local_cccc0003', '-SessionId', $Lead) + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match '-Branch' -and (Get-TestPackage 'p1').state -eq 'belegt') '32a_laeuft_ohne_zweig_abgelehnt'
    $r = Invoke-Cli 'sprint_slot' (@('-Laeuft', '-Paket', 'p1', '-Id', 'local_cccc0003', '-Branch', 'feat/p1', '-SessionId', $Lead) + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'feat/p1' -and (Get-TestPackage 'p1').state -eq 'belegt' -and -not (Get-TestPackage 'p1').branch) '32b_unbekannter_zweig_abgelehnt'
    Invoke-SandboxGit @('branch', 'feat/p1')
    $r = Invoke-Cli 'sprint_slot' (@('-Laeuft', '-Paket', 'p1', '-Id', 'local_cccc0003', '-Branch', 'Feat/P1', '-SessionId', $Lead) + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'Schreibweise' -and (Get-TestPackage 'p1').state -eq 'belegt' -and -not (Get-TestPackage 'p1').branch) '32d_andere_schreibweise_abgelehnt'
    $r = Invoke-Cli 'sprint_slot' (@('-Laeuft', '-Paket', 'p1', '-Id', 'local_cccc0003', '-Branch', 'feat/p1', '-SessionId', $Lead) + $common)
    # Fall 31 warf innerhalb der Sperre: ein normales Ende, keine tote Sperre.
    Assert-That ($r.Code -eq 0 -and $r.Out -notmatch 'Tote Sperre' -and (Get-TestPackage 'p1').state -eq 'laeuft' -and (Get-TestPackage 'p1').session -eq 'local_cccc0003') '32_laeuft_ohne_falschmeldung'
    Assert-That ((Get-TestPackage 'p1').branch -ceq 'feat/p1') '32c_zweig_im_register'
    $r = Invoke-Cli 'sprint_lead' (@('-Abmelden', '-SessionId', $Lead, '-MainRoot', $sandbox))
    Assert-That ($r.Code -ne 0 -and (Get-SprintLead $sandbox)) '33_abmelden_mit_belegtem_platz_abgelehnt'
    $r = Invoke-Cli 'sprint_slot' (@('-Fertig', '-Paket', 'p1', '-SessionId', $Lead) + $common)
    Assert-That ($r.Code -eq 0 -and (Get-TestPackage 'p1').state -eq 'fertig' -and [IO.File]::ReadAllText($res, $Utf8) -notmatch 'dbport-55433') '34_fertig_gibt_frei'
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p3', '-SessionId', $Lead, '-InUsePorts', '') + $common)
    Assert-That ($r.Code -eq 0) '35_nach_fertig_wieder_platz'
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p1', '-SessionId', $Other, '-InUsePorts', '') + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'nicht als Sprint-Leitung') '36_nicht_leitung_kein_platz'
    $p1 = Get-TestPackage 'p1'
    Assert-That ($p1.bereit_at -and $p1.belegt_at -and $p1.laeuft_at -and $p1.fertig_at) '37_zeitstempel_fuer_d3'

    # --- Abzweig immer main: origin/main, ohne Remote der lokale main; ein anderer Zweig vor main zaehlt nicht ---
    # Nach Ablauf der Frist kann der Port von p3 einer anderen Session gehoeren: -Fertig laesst deren Reservierung stehen.
    [IO.File]::WriteAllText($res, ([IO.File]::ReadAllText($res, $Utf8) -replace 's7-p3-dbtest', 'fremd-dbtest'), $Utf8)
    foreach ($p in 'p2', 'p3') { $null = Invoke-Cli 'sprint_slot' (@('-Fertig', '-Paket', $p, '-SessionId', $Lead) + $common) }
    Assert-That ([IO.File]::ReadAllText($res, $Utf8) -match 'fremd-dbtest' -and (Get-TestPackage 'p3').state -eq 'fertig') '37b_fremde_reservierung_bleibt'
    Invoke-SandboxGit @('branch', 'rel/s7')
    Invoke-SandboxGit @('checkout', '-q', 'rel/s7'); Write-SandboxFile 'a.txt' "a`n"; Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'anderer Zweig')
    Invoke-SandboxGit @('checkout', '-q', 'main')
    $null = Invoke-Cli 'sprint_brief' (@('-Paket', 'p4', '-SessionId', $Lead) + $briefArgs + $common)
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p4', '-SessionId', $Lead, '-InUsePorts', '') + $common)
    $d4 = Read-SprintBrief (Join-Path $sandbox '.claude\plans\s7\brief-p4.md')
    Assert-That ($r.Code -eq 0 -and $r.Out -match 'source_branch: main' -and $d4.start.commit -eq $mainHead) '38_abzweig_main_trotz_anderem_zweig'
    Write-SandboxFile 'b.txt' "b`n"; Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'main weiter')
    # origin/main hinter dem lokalen main: Abzweig ist der Stand bei GitHub (so weit zuletzt geholt), nicht der lokale.
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', $mainHead)
    $null = Invoke-Cli 'sprint_brief' (@('-Paket', 'p5', '-SessionId', $Lead) + $briefArgs + $common)
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p5', '-SessionId', $Lead, '-InUsePorts', '') + $common)
    $d5 = Read-SprintBrief (Join-Path $sandbox '.claude\plans\s7\brief-p5.md')
    Invoke-SandboxGit @('update-ref', '-d', 'refs/remotes/origin/main')
    Assert-That ($r.Code -eq 0 -and $r.Out -match '(?m)source_branch: main\r?$' -and $r.Out -notmatch 'source_branch: origin/' -and $d5.start.branch -ceq 'main' -and $d5.start.commit -eq $mainHead) '39_abzweig_commit_von_origin_main_name_main'
    $r = Invoke-Cli 'sprint_slot' (@('-MoveBase', '-Paket', 'p4', '-SessionId', $Lead) + $common)
    Assert-That ($r.Code -ne 0) '39b_movebase_gibt_es_nicht_mehr'

    # --- Brief erweitern (-Extend): nur offene Pakete, nur Leitung, keine Datei eines anderen offenen Pakets ---
    $diaryFile = Join-Path $sandbox '.claude\sprint\tagebuch.md'
    $ext = { param($P, $Files, $Sid = $Lead) Invoke-Cli 'sprint_brief' (@('-Extend', '-Paket', $P, '-Dateien', $Files, '-SessionId', $Sid) + $common) }
    $b4 = Join-Path $sandbox '.claude\plans\s7\brief-p4.md'; $b5 = Join-Path $sandbox '.claude\plans\s7\brief-p5.md'
    $r = & $ext 'p4' 'docs/neu.md' $Other  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'nicht als Sprint-Leitung' -and @((Read-SprintBrief $b4).files) -notcontains 'docs/neu.md') 'e01_nicht_leitung_abgelehnt'  # lint-ignore: erfundener Pfad
    $r = & $ext 'p4' 'docs/neu.md,config/*.json,.claude/rules/neu.md'
    $d4 = Read-SprintBrief $b4
    Assert-That ($r.Code -eq 0 -and @($d4.files) -contains 'docs/neu.md' -and (Test-SprintBrief $b4) -and (Test-SprintBriefUnchanged -MainRoot $sandbox -Sprint 's7' -Paket 'p4')) 'e02_belegtes_paket_erweitert_brief_und_fingerabdruck'  # lint-ignore: erfundener Pfad
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }
    Assert-That ((@($d4.protected_files) -join ',') -eq 'CLAUDE.md,.claude/rules/neu.md') 'e03_zone_nur_einzeln_genannt'
    $rows = @(if ([IO.File]::Exists($diaryFile)) { [IO.File]::ReadAllLines($diaryFile, $Utf8) })
    Assert-That (@($rows | Where-Object { $_ -cmatch "^- .* \| Extension \| s7-p4 \| ${Lead}: docs/neu\.md, config/\*\.json, \.claude/rules/neu\.md \| [0-9a-f]{12}\z" }).Count -eq 1) 'e04_tagebuch_zeile_erweiterung'
    # Abgeschnittener Aufruf im selben Prozess, -Dateien ohne Anfuehrungszeichen: Brief und Zeile stehen, zwei Dateien bleiben zwei.
    $cmd = "& '$(Join-Path $PSScriptRoot 'sprint_brief.ps1')' -Extend -Paket p4 -Dateien docs/t1.md,docs/t2.md -SessionId $Lead -MainRoot '$sandbox' -ProcessFile '$proc' | Select-Object -First 1"  # lint-ignore: erfundene Pfade
    $null = & $Exe -NoProfile -ExecutionPolicy Bypass -Command $cmd 2>&1
    $files = @((Read-SprintBrief $b4).files)
    Assert-That ($files -contains 'docs/t1.md' -and $files -contains 'docs/t2.md' -and  # lint-ignore: erfundene Pfade
        @([IO.File]::ReadAllLines($diaryFile, $Utf8) | Where-Object { $_ -cmatch '\| Extension \| s7-p4 \| .*docs/t1\.md, docs/t2\.md \|' }).Count -eq 1) 'e04b_abgeschnitten_brief_und_zeile_liste_bleibt_liste'
    $r = & $ext 'p5' 'config/*'
    Assert-That ($r.Code -eq 0 -and @((Read-SprintBrief $b5).files) -contains 'config/*') 'e05_muster_ohne_gemeinsame_datei_in_main_frei'
    $r = & $ext 'p5' 'docs/neu.md'  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'offenen Paket p4') 'e06_pfad_gegen_pfad_abgelehnt'
    $r = & $ext 'p5' 'docs/*.md'
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'offenen Paket p4') 'e07_muster_gegen_woertlichen_pfad_abgelehnt'
    $null = & $ext 'p4' 'b*.txt'
    $r = & $ext 'p5' '*.txt'
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'offenen Paket p4 \(Muster b\*\.txt\)') 'e08_muster_mit_gemeinsamer_datei_in_main_abgelehnt'
    $keep = [IO.File]::ReadAllBytes($b5)
    [IO.File]::WriteAllText($b5, ([regex]'Bei Widerspruch').Replace([IO.File]::ReadAllText($b5, $Utf8), 'Bei Widerspruch nicht', 1), $Utf8)
    $r = & $ext 'p5' 'docs/p5.md'  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'von Hand') 'e09_brief_von_hand_geaendert_abgelehnt'
    [IO.File]::WriteAllBytes($b5, $keep)
    $r = & $ext 'p3' 'docs/p3.md'  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'nicht offen') 'e10_nie_gestartet_ohne_zweig_nicht_offen'
    # p1: fertig, mit Zweig, der eigene Commits hat (nicht in main).
    Invoke-SandboxGit @('checkout', '-q', 'feat/p1'); Write-SandboxFile 'p1.txt' "p1`n"; Invoke-SandboxGit @('add', '-A'); Invoke-SandboxGit @('commit', '-q', '-m', 'p1')
    Invoke-SandboxGit @('checkout', '-q', 'main')
    $p1Head = "$(& git -C $sandbox rev-parse feat/p1)".Trim()
    $r = & $ext 'p1' 'docs/p1.md'  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'nicht offen') 'e11_fertig_ohne_einspielen_zeile_verworfen_nicht_offen'
    . (Join-Path $PSScriptRoot '..\lib\journal.ps1')
    $null = Add-JournalLine $sandbox 'Einspielen' "s7-p1 $($p1Head.Substring(0, 12))" 'Anfrage nach main vorbereitet (erfunden)'
    $null = Add-JournalLine $sandbox 'Einspielen' 's7-p3 0123456789ab' 'Zeile ohne Zweig im Register (erfunden)'
    $r = & $ext 'p3' 'docs/p3.md'  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'nicht offen') 'e12_mit_einspielen_zeile_aber_ohne_zweig_nicht_offen'
    $r = & $ext 'p1' 'docs/p1.md'  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 0 -and @((Read-SprintBrief $briefPath).files) -contains 'docs/p1.md') 'e13_fertig_mit_offener_anfrage_erweiterbar'  # lint-ignore: erfundener Pfad
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }
    $r = & $ext 'p4' 'docs/p1.md'  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'offenen Paket p1') 'e14_datei_eines_fertigen_pakets_mit_offener_anfrage_abgelehnt'
    # Nach dem Neubeginn des Tagebuchs (Sprint-Ende) steht die Einspielen-Zeile im Archiv des Sprints: p1 bleibt offen.
    $arch7 = Join-Path $sandbox '.local\sprint-archive\s7'
    $null = New-Item -ItemType Directory -Force $arch7
    Move-Item -LiteralPath $diaryFile -Destination (Join-Path $arch7 'tagebuch.md')
    $r = & $ext 'p1' 'docs/p1c.md'  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 0 -and @((Read-SprintBrief $briefPath).files) -contains 'docs/p1c.md') 'e14b_offenes_paket_mit_zeile_im_archivierten_tagebuch_erweiterbar'  # lint-ignore: erfundener Pfad
    Remove-Item -LiteralPath $diaryFile -Force -ErrorAction SilentlyContinue
    Move-Item -LiteralPath (Join-Path $arch7 'tagebuch.md') -Destination $diaryFile
    Invoke-SandboxGit @('merge', '-q', '--no-edit', 'feat/p1')
    $r = & $ext 'p1' 'docs/p1b.md'  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'nicht offen') 'e15_eingespielt_nicht_offen'
    $r = & $ext 'p4' 'docs/p1.md'  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -eq 0) 'e16_datei_eines_eingespielten_pakets_wieder_frei'
    # p6 ist nur bereit (Brief geschrieben, nicht belegt): seine Dateien gehoeren ihm schon.
    $p6Args = @('-Rolle', 'work_design', '-WortlautDatei', $wordingFile, '-AufgabeDatei', $taskFile, '-Dateien', 'docs/p6.md', '-Cause', 'task')  # lint-ignore: erfundener Pfad
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'p6', '-SessionId', $Lead) + $p6Args + $common)
    $r = & $ext 'p4' 'docs/p6.md'  # lint-ignore: erfundener Pfad
    Assert-That ((Get-TestPackage 'p6').state -eq 'bereit' -and $r.Code -ne 0 -and $r.Out -match 'offenen Paket p6') 'e17_datei_eines_bereiten_pakets_abgelehnt'
    $b6 = Join-Path $sandbox '.claude\plans\s7\brief-p6.md'; $keep6 = [IO.File]::ReadAllBytes($b6)
    [IO.File]::WriteAllText($b6, 'kaputt', $Utf8)
    $r = & $ext 'p4' 'docs/p4b.md'  # lint-ignore: erfundener Pfad
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'Paket p6 \(bereit\) von Hand' -and @((Read-SprintBrief $b4).files) -notcontains 'docs/p4b.md') 'e18_kaputter_brief_eines_bereiten_pakets_benannt'  # lint-ignore: erfundener Pfad
    [IO.File]::WriteAllBytes($b6, $keep6)

    # --- Sperre des Registers: ein zweiter Prozess haelt den Mutex, lebend und dann beendet ---
    $holdScript = Join-Path $root 'hold.ps1'; $flag = Join-Path $root 'held.txt'
    # Der Halter spielt ein Start-Skript nach, das mitten im Schreiben stirbt: Mutex halten, Merk-Datei mit seiner PID anlegen.
    [IO.File]::WriteAllText($holdScript, 'param($Name, $Flag, $Busy); $m = [Threading.Mutex]::new($false, $Name); [void]$m.WaitOne(); [IO.File]::WriteAllText($Busy, "$PID"); [IO.File]::WriteAllText($Flag, "x"); while ($true) { Start-Sleep -Milliseconds 200 }', $Utf8)
    $psi = [System.Diagnostics.ProcessStartInfo]::new($Exe)
    foreach ($a in @('-NoProfile', '-File', $holdScript, (Get-SprintLockName $sandbox), $flag, (Join-Path $sandbox '.claude\sprint\register.busy'))) { $psi.ArgumentList.Add($a) }
    $psi.UseShellExecute = $false
    $holder = [System.Diagnostics.Process]::Start($psi)
    $until = [datetime]::UtcNow.AddSeconds(30)
    while (-not (Test-Path $flag) -and [datetime]::UtcNow -lt $until) { Start-Sleep -Milliseconds 100 }
    $r = Invoke-Cli 'sprint_slot' (@('-Fertig', '-Paket', 'p4', '-SessionId', $Lead) + $common)
    Assert-That ((Test-Path $flag) -and $r.Code -ne 0 -and $r.Out -match 'Register gesperrt' -and (Get-TestPackage 'p4').state -eq 'belegt') '40_lebende_sperre_blockiert'
    $holder.Kill(); $holder.WaitForExit()
    $r = Invoke-Cli 'sprint_slot' (@('-Fertig', '-Paket', 'p4', '-SessionId', $Lead) + $common)
    Assert-That ($r.Code -eq 0 -and $r.Out -match "Tote Sperre .*PID $($holder.Id)" -and (Get-TestPackage 'p4').state -eq 'fertig') '41_tote_sperre_uebernommen_und_gemeldet'
    $r = Invoke-Cli 'sprint_slot' (@('-Fertig', '-Paket', 'p5', '-SessionId', $Lead) + $common)
    Assert-That ($r.Code -eq 0 -and $r.Out -notmatch 'Tote Sperre' -and (Get-TestPackage 'p5').state -eq 'fertig') '42_danach_wieder_normal'

    # --- Fremde Leitung austragen ---
    $r = Invoke-Cli 'sprint_lead_release' (@('-Id', $Other, '-MainRoot', $sandbox))
    Assert-That ($r.Code -ne 0 -and (Get-SprintLead $sandbox).id -eq $Lead) '43_austragen_falsche_kennung'
    $r = Invoke-Cli 'sprint_lead_release' (@('-Id', $Lead, '-MainRoot', $sandbox))
    Assert-That ($r.Code -eq 0 -and -not (Get-SprintLead $sandbox)) '44_austragen_richtige_kennung'
    $r = Invoke-Cli 'sprint_lead' (@('-Anmelden', '-Sprint', 's7', '-SessionId', $Other, '-MainRoot', $sandbox))
    Assert-That ($r.Code -eq 0 -and (Get-SprintLead $sandbox).id -eq $Other) '45_danach_neue_leitung'
    $r = Invoke-Cli 'sprint_lead' (@('-Abmelden', '-SessionId', $Other, '-MainRoot', $sandbox))
    Assert-That ($r.Code -eq 0 -and -not (Get-SprintLead $sandbox)) '46_eigenes_abmelden'

    # --- Belegte Plaetze eines frueheren Sprints zaehlen mit ---
    $old = [ordered]@{ sprint = 's6'; pakete = @(
            (New-OldEntry 'alt1' 'laeuft'), (New-OldEntry 'alt2' 'belegt')) }
    [IO.File]::WriteAllText((Join-Path $sandbox '.claude\sprint\s6.json'), ($old | ConvertTo-Json -Depth 5), $Utf8)
    $null = Invoke-Cli 'sprint_lead' (@('-Anmelden', '-Sprint', 's8', '-SessionId', $Lead, '-MainRoot', $sandbox))
    $null = Invoke-Cli 'sprint_brief' (@('-Paket', 'p6', '-SessionId', $Lead) + $briefArgs + $common)
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p6', '-SessionId', $Lead, '-InUsePorts', '') + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 's6/alt1') '48_frueherer_sprint_zaehlt_mit'
    $r = Invoke-Cli 'sprint_slot' (@('-Fertig', '-Paket', 'alt1', '-Sprint', 's6', '-SessionId', $Lead) + $common)
    $r2 = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p6', '-SessionId', $Lead, '-InUsePorts', '') + $common)
    Assert-That ($r.Code -eq 0 -and $r2.Code -eq 0) '49_frueheren_platz_freigeben'

    # --- Namen genau, Zeilenenden, Leitungswechsel ---
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'q8', '-SessionId', $Lead, '-Rolle', 'WORK_DESIGN', '-WortlautDatei', $wordingFile, '-AufgabeDatei', $taskFile, '-Dateien', 'x.ps1', '-Cause', 'task') + $common)
    Assert-That ($r.Code -ne 0 -and -not (Test-Path (Join-Path $sandbox '.claude\plans\s8\brief-q8.md'))) '50_rolle_gross_geschrieben'
    $nlOk = $false
    try { $null = New-SprintBrief -MainRoot $sandbox -SessionId $Lead -Paket "q8`n" -Role 'work_design' -WortlautFile $wordingFile -AufgabeFile $taskFile -Files 'x.ps1' -ProcessFile $proc } catch { $nlOk = "$_" -match 'ungueltig' }
    Assert-That $nlOk '51_paket_mit_zeilenende_abgelehnt'
    Assert-That (-not ([IO.File]::ReadAllText((Join-Path $sandbox '.claude\plans\s8\brief-p6.md'), $Utf8).Contains("`r"))) '52_brief_nur_lf'
    $cur = Get-SprintLead $sandbox
    $stale = [pscustomobject]@{ id = $cur.id; sprint = $cur.sprint; since = '2030-01-01T00:00:00Z' }
    $staleOk = $false
    try { Assert-SprintLeadUnchanged $sandbox $stale } catch { $staleOk = "$_" -match 'gewechselt' }
    $curOk = $true
    try { Assert-SprintLeadUnchanged $sandbox $cur } catch { $curOk = $false }
    Assert-That ($staleOk -and $curOk) '53_leitungswechsel_unter_der_sperre'

    # --- Ports: fremde n8n-Reservierung bleibt, ohne n8n-Port faellt der DB-Port zurueck ---
    $null = Invoke-Cli 'sprint_slot' (@('-Fertig', '-Paket', 'alt2', '-Sprint', 's6', '-SessionId', $Lead) + $common)
    $null = Invoke-Cli 'sprint_brief' (@('-Paket', 'p7', '-SessionId', $Lead) + $briefArgs + $common)
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p7', '-SessionId', $Lead, '-InUsePorts', ((5681..5720) -join ',')) + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'Kein freier n8n-Port' -and [IO.File]::ReadAllText($res, $Utf8) -notmatch 's8-p7-dbtest' -and (Get-TestPackage 'p7' 's8').state -eq 'bereit') '54_ohne_n8n_port_db_port_zurueck'
    $now = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    [IO.File]::AppendAllText($res, "n8nport-5681|$now|fremd-n8ntest`n", $Utf8)
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p7', '-SessionId', $Lead, '-InUsePorts', '') + $common)
    $d7 = Read-SprintBrief (Join-Path $sandbox '.claude\plans\s8\brief-p7.md')
    Assert-That ($r.Code -eq 0 -and $d7.start.n8n_port -ne 5681 -and [IO.File]::ReadAllText($res, $Utf8) -match 'n8nport-5681\|[^|]+\|fremd-n8ntest') '55_fremder_n8n_port_bleibt'

    # --- Fingerabdruck beim Belegen: Test-SprintBrief prueft nur Text gegen Maschinenteil ---
    $b7 = Join-Path $sandbox '.claude\plans\s8\brief-p7.md'
    $b7Orig = [IO.File]::ReadAllBytes($b7)
    $fpOk = $false; try { $fpOk = Test-SprintBriefUnchanged -MainRoot $sandbox -Sprint 's8' -Paket 'p7' } catch { $fpOk = $false }
    [IO.File]::WriteAllText($b7, ([regex]'Baue das Ding').Replace([IO.File]::ReadAllText($b7, $Utf8), 'Baue ein Ding', 1), $Utf8)
    $one = $true; try { $one = Test-SprintBriefUnchanged -MainRoot $sandbox -Sprint 's8' -Paket 'p7' } catch { $one = $true }
    Assert-That ($fpOk -and -not $one -and (Get-TestPackage 'p7' 's8').brief_sha256 -match '^[0-9a-f]{64}\z') '56_fingerabdruck_einseitig_geaendert'
    [IO.File]::WriteAllBytes($b7, $b7Orig)
    $d7b = Read-SprintBrief $b7; $d7b.wortlaut = $d7b.wortlaut.Replace('Baue das Ding', 'Baue ein Ding'); Write-SprintBrief $b7 $d7b
    $both = $true; try { $both = Test-SprintBriefUnchanged -MainRoot $sandbox -Sprint 's8' -Paket 'p7' } catch { $both = $true }
    Assert-That ((Test-SprintBrief $b7) -and -not $both) '57_fingerabdruck_beidseitig_geaendert'
    [IO.File]::WriteAllBytes($b7, $b7Orig)
    # Schon zwischen Brief und Belegen: eine beidseitig gleiche Aenderung darf nicht zum Bezug des Fingerabdrucks werden.
    $null = Invoke-Cli 'sprint_slot' (@('-Fertig', '-Paket', 'p6', '-SessionId', $Lead) + $common)
    $null = Invoke-Cli 'sprint_brief' (@('-Paket', 'p8', '-SessionId', $Lead) + $briefArgs + $common)
    $b8 = Join-Path $sandbox '.claude\plans\s8\brief-p8.md'
    $d8 = Read-SprintBrief $b8; $d8.wortlaut = $d8.wortlaut.Replace('Baue das Ding', 'Baue ein Ding'); Write-SprintBrief $b8 $d8
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'p8', '-SessionId', $Lead, '-InUsePorts', '') + $common)
    Assert-That ($r.Code -ne 0 -and $r.Out -match 'Fingerabdruck' -and (Get-TestPackage 'p8' 's8').state -eq 'bereit') '58_vor_dem_belegen_beidseitig_geaendert'
    $noFp = $false
    try { $null = Test-SprintBriefUnchanged -MainRoot $sandbox -Sprint 's8' -Paket 'gibtsnicht' } catch { $noFp = "$_" -match 'kein Fingerabdruck' }
    Assert-That $noFp '59_ohne_fingerabdruck_keine_stille_antwort'

    # --- Rueckgabewerte der Reservierungs-Funktionen ($true/$false) landen nicht im Ergebnis; fremder n8n-Port bleibt ---
    $now = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)
    [IO.File]::AppendAllText($res, "n8nport-5681|$now|fremd-n8ntest`n", $Utf8)
    $pr = Add-SprintPorts $sandbox 's8-r2' @()
    Assert-That ($pr -is [System.Collections.Specialized.OrderedDictionary] -and $pr.db_port -is [int] -and $pr.n8n_port -is [int] -and $pr.n8n_port -ne 5681) '60_ergebnis_nur_ports'
    Assert-That ([IO.File]::ReadAllText($res, $Utf8) -match 'n8nport-5681\|[^|]+\|fremd-n8ntest') '61_fremder_n8n_port_nach_eigener_wahl_unveraendert'
    Remove-SprintPorts $sandbox $pr

    # --- Belegte Ports: leere Liste = nichts lesen, $null = einmal docker ps lesen (Ersatz-Funktion zaehlt die Aufrufe) ---
    $script:hostPortReads = 0
    function Get-DockerHostPorts { $script:hostPortReads++; return @(55433) }
    $pr = Add-SprintPorts $sandbox 's8-r3' @()
    Assert-That ($script:hostPortReads -eq 0 -and $pr.db_port -is [int]) '62_leere_liste_liest_nicht'
    Remove-SprintPorts $sandbox $pr
    $pr = Add-SprintPorts $sandbox 's8-r4' $null
    Assert-That ($script:hostPortReads -eq 1 -and $pr.db_port -is [int] -and $pr.db_port -ne 55433) '63_ohne_liste_liest_einmal'
    Remove-SprintPorts $sandbox $pr
    Remove-Item Function:\Get-DockerHostPorts

    # --- Brief nur einmal (version 2) und alte Briefe (version 1) ---
    # Plaetze frei machen (Hoechstzahl 2), egal in welchem Zustand die Pakete davor enden.
    foreach ($p in 'p1', 'p2', 'p3', 'p4', 'p5', 'p6', 'p7', 'p8') { $null = Invoke-Cli 'sprint_slot' (@('-Fertig', '-Paket', $p, '-SessionId', $Lead) + $common) }
    $r = Invoke-Cli 'sprint_brief' (@('-Paket', 'v2', '-SessionId', $Lead) + $briefArgs + $common)
    if ($r.Code -ne 0) { Write-Host "         $($r.Out)" }
    $v2Path = Join-Path $sandbox '.claude\plans\s8\brief-v2.md'
    $v2 = Read-SprintBrief $v2Path
    $v2Text = [IO.File]::ReadAllText($v2Path, $Utf8)
    # Dieselben Eingaben als Brief alter Form (version 1): der Text traegt Wortlaut, Aufgabe und Weg noch einmal.
    $v1Path = Join-Path $root 'brief-v1.md'
    $v1 = Read-SprintBrief $v2Path; $v1.version = 1
    Write-SprintBrief $v1Path $v1
    $v1Text = [IO.File]::ReadAllText($v1Path, $Utf8)
    $wayBytes = $Utf8.GetByteCount(((@($v2.way) | ForEach-Object { $_.text }) -join "`n"))
    Write-Host "         Brief-Groesse (Byte, LF): version 1 = $($Utf8.GetByteCount($v1Text)), version 2 = $($Utf8.GetByteCount($v2Text))"
    Assert-That ($v2.version -eq 3 -and (Test-SprintBrief $v2Path)) 'v2_60_neuer_brief_ist_version_3_und_intakt'
    Assert-That ($Utf8.GetByteCount($v1Text) - $Utf8.GetByteCount($v2Text) -gt $wayBytes) 'v2_61_neuer_brief_um_mehr_als_den_weg_kuerzer'
    Assert-That ($v1Text.Contains($wordingLf) -and $v1Text.Contains($v2.way[0].text) -and $v1Text -match 'AUFGABE_X' -and (Test-SprintBrief $v1Path)) 'v2_62_version_1_traegt_text_wie_frueher_und_ist_intakt'
    $norm = { param($d) $c = ($d | ConvertTo-Json -Depth 20 | ConvertFrom-Json -DateKind String); $c.PSObject.Properties.Remove('version'); ($c | ConvertTo-Json -Depth 20 -Compress) }
    Assert-That ((& $norm (Read-SprintBrief $v1Path)) -ceq (& $norm $v2)) 'v2_63_maschinenteil_version_1_und_2_gleich_in_jedem_feld'
    Assert-That ((Read-SprintBrief $v1Path).version -eq 1 -and (Test-SprintBrief $v1Path)) 'v2_64_version_1_bleibt_nach_dem_neu_schreiben_version_1'
    # Ein laufendes Paket mit altem Brief: Belegen, Erweitern und die Leser der Pruefung vor der Anfrage lesen ihn weiter.
    $reg = Read-SprintRegister $sandbox 's8'
    $entry = Get-SprintEntry $reg 'v2'
    $oldRel = '.claude/plans/s8/brief-v2.md'
    Copy-Item $v1Path (Join-Path $sandbox '.claude\plans\s8\brief-v2.md') -Force
    $entry | Add-Member -NotePropertyName brief_sha256 -NotePropertyValue (Get-SprintFileSha256 (Join-Path $sandbox $oldRel)) -Force
    Write-SprintRegister $sandbox $reg
    Assert-That ((Test-SprintBrief $v2Path) -and (Test-SprintBriefUnchanged -MainRoot $sandbox -Sprint 's8' -Paket 'v2')) 'v2_65_alter_brief_wird_gelesen'
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'v2', '-SessionId', $Lead, '-InUsePorts', '') + $common)
    $b1 = Read-SprintBrief $v2Path
    Assert-That ($r.Code -eq 0 -and $b1.version -eq 1 -and $b1.start.commit -and (Test-SprintBrief $v2Path) -and ([IO.File]::ReadAllText($v2Path, $Utf8)).Contains($wordingLf)) 'v2_66_belegen_laesst_alten_brief_in_alter_form'
    $r = & $ext 'v2' 'docs/package-contract.md'
    $b2 = Read-SprintBrief $v2Path
    Assert-That ($r.Code -eq 0 -and $b2.version -eq 1 -and @($b2.files) -contains 'docs/package-contract.md' -and (Test-SprintBrief $v2Path) -and (Test-SprintBriefUnchanged -MainRoot $sandbox -Sprint 's8' -Paket 'v2')) 'v2_67_erweitern_laesst_alten_brief_in_alter_form'
    . (Join-Path $PSScriptRoot '..\lib\sprint_evidence.ps1')
    $pk = Get-SprintPackage $sandbox 's8' 'v2' -Strict
    Assert-That ($pk.BriefForm -and $pk.BriefSame -and $pk.Brief.start.commit -and @($pk.Brief.files) -contains 'docs/package-contract.md') 'v2_68_pruefung_vor_der_anfrage_liest_alten_brief'
    $null = Invoke-Cli 'sprint_slot' (@('-Fertig', '-Paket', 'v2', '-SessionId', $Lead) + $common)
    # Neuer Brief durch dieselben Leser.
    $null = Invoke-Cli 'sprint_brief' (@('-Paket', 'v3', '-SessionId', $Lead) + $briefArgs + $common)
    $r = Invoke-Cli 'sprint_slot' (@('-Belegen', '-Paket', 'v3', '-SessionId', $Lead, '-InUsePorts', '') + $common)
    $r2 = & $ext 'v3' 'docs/reference/ui.md'
    $pk3 = Get-SprintPackage $sandbox 's8' 'v3' -Strict
    Assert-That ($r.Code -eq 0 -and $r2.Code -eq 0 -and $pk3.Brief.version -eq 3 -and $pk3.BriefForm -and $pk3.BriefSame -and @($pk3.Brief.files) -contains 'docs/reference/ui.md' -and $pk3.Brief.wortlaut -ceq $wordingLf) 'v2_69_neuer_brief_belegen_erweitern_und_lesen'
    $null = Invoke-Cli 'sprint_slot' (@('-Fertig', '-Paket', 'v3', '-SessionId', $Lead) + $common)
    # Das Weglassen von Wortlaut, Aufgabe und Weg im Text ist kein Verlust: Der Fingerabdruck faengt die Aenderung im Maschinenteil.
    $v2d = Read-SprintBrief (Join-Path $sandbox '.claude\plans\s8\brief-v3.md'); $v2d.wortlaut = 'geaendert'; Write-SprintBrief (Join-Path $sandbox '.claude\plans\s8\brief-v3.md') $v2d
    Assert-That (-not (Test-SprintBriefUnchanged -MainRoot $sandbox -Sprint 's8' -Paket 'v3')) 'v2_70_aenderung_des_wortlauts_im_maschinenteil_faellt_am_fingerabdruck_auf'

    # --- Fremde Kennung nur im Testbetrieb (Get-TestOnlySwitchReason): ohne -MainRoot und gegen diesen Arbeitsordner Exit 2;
    # nur lesende Modi bzw. ohne Pflicht-Angaben, damit eine Fassung ohne die Pruefung nichts ins echte Register schreibt. ---
    $repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
    $own = "$env:CLAUDE_CODE_HOST_SESSION_ID"
    $foreign = if ($own -ceq $Other) { $Lead } else { $Other }
    $calls = @{ sprint_lead = @('-Zeigen'); sprint_slot = @('-Zeigen'); sprint_brief = @() }
    foreach ($n in 'sprint_lead', 'sprint_slot', 'sprint_brief') {
        $r = Invoke-Cli $n ($calls[$n] + @('-SessionId', $foreign))
        Assert-That ($r.Code -eq 2 -and $r.Out -match '-SessionId abgelehnt: Die eigene Kennung kommt aus der Umgebung' -and $r.Out -notmatch 'MainRoot|Temp') "48_${n}_fremde_kennung_ohne_mainroot_exit_2"
        if ($r.Code -ne 2) { Write-Host "         $($r.Out)" }
        $r = Invoke-Cli $n ($calls[$n] + @('-SessionId', $foreign, '-MainRoot', $repoRoot))
        Assert-That ($r.Code -eq 2) "49_${n}_fremde_kennung_gegen_echten_arbeitsordner_exit_2"
    }
    $r = Invoke-Cli 'sprint_lead' @('-Zeigen', '-SessionId', $own)
    Assert-That ($r.Code -eq 0 -and $r.Out -notmatch 'abgelehnt') '50_eigene_kennung_ohne_mainroot_frei'
    $r = Invoke-Cli 'sprint_lead' @('-Zeigen', '-SessionId', $foreign, '-MainRoot', $sandbox)
    Assert-That ($r.Code -eq 0) '51_fremde_kennung_im_wegwerf_repo_frei'

    # --- Register nie im Repo ---
    $null = & git -C $repoRoot check-ignore -q '.claude/sprint/s7.json'
    $ign1 = $LASTEXITCODE -eq 0
    $null = & git -C $repoRoot check-ignore -q '.claude/sprint/lead.json'
    Assert-That ($ign1 -and $LASTEXITCODE -eq 0) '47_register_gitignored'
} finally {
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "$($script:failed) Fall/Faelle rot." -ForegroundColor Red } else { Write-Host 'Alle Faelle gruen.' -ForegroundColor Green }
exit $script:failed
