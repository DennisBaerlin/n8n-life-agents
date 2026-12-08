#Requires -Version 7.6
# new_brief_test.ps1 -- prueft scripts/dev/new_brief.ps1 mit erfundener Leitungs-Datei, Reservierungsliste und belegten
# Ports. Kein Docker, kein Netz; -Head ersetzt git. Laeuft unter PowerShell 7.
# Usage: .\scripts\dev\new_brief_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$script:failed = 0
$Script = Join-Path $PSScriptRoot 'new_brief.ps1'
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$root = Join-Path ([IO.Path]::GetTempPath()) ('brief_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $root | Out-Null

function Check([string]$name, [bool]$ok, $detail) {
    if ($ok) { Write-Host "[PASS] $name" }
    else { Write-Host "[FAIL] $name"; if ($detail) { Write-Host ($detail | Out-String) }; $script:failed++ }
}
function Run-Brief([string[]]$argList) {
    $exe = (Get-Process -Id $PID).Path
    $out = & $exe -NoProfile -ExecutionPolicy Bypass -File $Script @argList 2>&1 | Out-String
    @{ out = $out; code = $LASTEXITCODE }
}

try {
    $lead = Join-Path $root 'lead.txt'
    [IO.File]::WriteAllText($lead, "local_leit0001`n", $Utf8)
    $res = Join-Path $root 'res.txt'
    $now = [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ')
    [IO.File]::WriteAllText($res, "dbport-55432|$now|andere-dbtest`n", $Utf8)
    $stand9 = Join-Path $root 'stand9.md'; [IO.File]::WriteAllText($stand9, "# Stand`nSprint: S9`nSprint-Start: 2026-12-01 10:00`n", $Utf8)
    $stand10 = Join-Path $root 'stand10.md'; [IO.File]::WriteAllText($stand10, "# Stand`nSprint: S10`nSprint-Start: 2026-12-04 11:56`n", $Utf8)
    $base = @('-LeadFile', $lead, '-ReservationsFile', $res, '-Head', 'abc123def456', '-OwnerWortlaut', 'alle Engpaesse beseitigen OWNER_WORT', '-Art', 'aendert', '-StandFile', $stand9)
    $base10 = $base[0..9] + @('-StandFile', $stand10)

    $r = Run-Brief (@('-Kuerzel', 'xy', '-Aufgabe', 'Baue AUFGABE_TEXT', '-InUsePorts', '55433,5681') + $base)
    Check '01_exit_0' ($r.code -eq 0) $r
    Check '02_ausgangs_commit' ($r.out -match 'abc123def456' -and $r.out -match 'merge --ff-only abc123def456') $r
    Check '03_leitung_id' ($r.out -match 'local_leit0001') $r
    Check '04_container_namen' ($r.out -match 'xy-dbtest' -and $r.out -match 'xy-n8ntest') $r
    Check '05_db_port_frei' ($r.out -match 'DBTEST_PG_PORT=55434') $r
    Check '06_n8n_port_frei' ($r.out -match 'N8NTEST_PORT=5682') $r
    Check '07_skill_verweis' ($r.out -match '/unter-session') $r
    Check '08_aufgabe' ($r.out -match 'AUFGABE_TEXT') $r
    Check '08b_laien_pruefung' ($r.out -match '/ui-task' -and $r.out -match 'Laien-Pruefstempel') $r
    Check '09_reservier_hinweis' ($r.out -match 'reserve_substrate_slot\.ps1 -DbPort 55434 -By xy-dbtest') $r
    Check '10_reservierung_unveraendert' (([IO.File]::ReadAllText($res)) -notmatch 'dbport-55434') $null

    $r = Run-Brief (@('-Kuerzel', 'X Y!') + $base)
    Check '11_kuerzel_ungueltig' ($r.code -ne 0) $r

    $r = Run-Brief (@('-Kuerzel', 'zz', '-InUsePorts', '0', '-LeadFile', (Join-Path $root 'fehlt.txt'), '-ReservationsFile', $res, '-Head', 'abc', '-OwnerWortlaut', 'x', '-Art', 'liest'))
    Check '12_ohne_leitung_platzhalter' ($r.code -eq 0 -and $r.out -match '<Session-ID der Leitung') $r

    $out = Join-Path $root 'brief.md'
    $r = Run-Brief (@('-Kuerzel', 'xy', '-InUsePorts', '0', '-Out', $out) + $base)
    Check '13_datei_geschrieben' ($r.code -eq 0 -and (Test-Path $out) -and ([IO.File]::ReadAllText($out) -match 'xy-dbtest') -and $r.out -match 'reserve_substrate_slot') $r

    $r = Run-Brief (@('-Kuerzel', 'xy', '-InUsePorts', '0', '-Reserve') + $base)
    Check '14_reserve_traegt_ein' ($r.code -eq 0 -and ([IO.File]::ReadAllText($res)) -match 'dbport-55433\|[^|]+\|xy-dbtest' -and ([IO.File]::ReadAllText($res)) -match 'n8nport-5681\|[^|]+\|xy-n8ntest') $r
    $r = Run-Brief (@('-Kuerzel', 'ab', '-InUsePorts', '0') + $base)
    Check '15_zweiter_brief_anderer_n8n_port' ($r.out -match 'N8NTEST_PORT=5682' -and $r.out -match 'DBTEST_PG_PORT=55434') $r
    Check '16_owner_wortlaut_woertlich' ($r.out -match '## Owner-Wortlaut' -and $r.out -match 'alle Engpaesse beseitigen OWNER_WORT') $r

    $before = [IO.File]::ReadAllText($res)
    $r = Run-Brief (@('-Kuerzel', 'cd', '-InUsePorts', '0', '-Reserve', '-LeadFile', $lead, '-ReservationsFile', $res, '-Head', 'abc', '-Art', 'aendert'))
    Check '17_ohne_wortlaut_kein_brief' ($r.code -ne 0 -and $r.out -notmatch '# Brief' -and $r.out -match 'Owner-Wortlaut') $r
    Check '18_ohne_wortlaut_keine_reservierung' (([IO.File]::ReadAllText($res)) -eq $before) $null
    $r = Run-Brief (@('-Kuerzel', 'cd', '-InUsePorts', '0', '-LeadFile', $lead, '-ReservationsFile', $res, '-Head', 'abc', '-OwnerWortlaut', '   ', '-Art', 'aendert'))
    Check '19_leerer_wortlaut_kein_brief' ($r.code -ne 0) $r

    # Leitungs-Start im Auftrag: Abbruch vor jeder Reservierung.
    $before = [IO.File]::ReadAllText($res)
    $r = Run-Brief (@('-Kuerzel', 'pz', '-InUsePorts', '0', '-Reserve', '-Aufgabe', 'Arbeit nach `/leitung` §4 Schritt 6') + $base)
    Check '20_leitungs_start_abgelehnt' ($r.code -ne 0 -and $r.out -match 'Leitungs-Start' -and $r.out -notmatch '# Brief') $r
    Check '21_abgelehnt_ohne_reservierung' (([IO.File]::ReadAllText($res)) -eq $before) $null

    # -Art: "liest nur" oder "aendert etwas"; bei aendert steht der Rahmen /feature fest im Brief.
    $r = Run-Brief (@('-Kuerzel', 'ar', '-InUsePorts', '0', '-Aufgabe', 'Baue AUFGABE_TEXT') + $base)
    Check '22_aendert_feature_fest' ($r.code -eq 0 -and $r.out -match 'Rahmen: `/feature`' -and $r.out -match 'plan-reviewer' -and $r.out -match '/code-review' -and $r.out -match 'aendert Regeln: ja/nein' -and $r.out -match 'AUFGABE_TEXT') $r
    $hookIn = @{ tool_name = 'mcp__ccd_session__start_session'; tool_input = @{ prompt = $r.out; title = 'ar'; model = 'sonnet' } } | ConvertTo-Json -Compress -Depth 4
    # Als Leitung mit demselben Stand: der feste Rahmen passiert beide Sperren (Leitungs-Start und ein Sprint zur Zeit).
    $guard = [string](& (Join-Path $PSScriptRoot 'lead_handover_guard.ps1') -Json $hookIn -LeadId 'local_leit0001' -SelfId 'local_leit0001' -StandFile $stand9)
    Check '23_feature_brief_passiert_sperre' ($guard -notmatch '"permissionDecision":"deny"') $guard
    $liest = @($base | Select-Object -First 8) + @('-Art', 'liest', '-StandFile', $stand9)
    $r = Run-Brief (@('-Kuerzel', 'le', '-InUsePorts', '0') + $liest)
    Check '24_liest_nur' ($r.code -eq 0 -and $r.out -match 'Rahmen: liest nur' -and $r.out -match 'kein Commit' -and $r.out -notmatch '/feature') $r
    $before = [IO.File]::ReadAllText($res)
    $r = Run-Brief (@('-Kuerzel', 'oa', '-InUsePorts', '0', '-Reserve') + @($base | Select-Object -First 8) + @('-StandFile', $stand9))
    Check '24a_ohne_art_kein_brief' ($r.code -ne 0 -and $r.out -match '-Art' -and $r.out -notmatch '# Brief') $r
    Check '24b_ohne_art_keine_reservierung' (([IO.File]::ReadAllText($res)) -eq $before) $null
    $r = Run-Brief (@('-Kuerzel', 'oa', '-InUsePorts', '0') + @($base | Select-Object -First 8) + @('-Art', 'baut', '-StandFile', $stand9))
    Check '24d_art_ungueltig' ($r.code -ne 0 -and $r.out -notmatch '# Brief') $r
    $r = Run-Brief (@('-Kuerzel', 'ps9', '-InUsePorts', '0', '-Prozess', 'S9') + $base)
    Check '24e_prozess_entfallen' ($r.code -ne 0 -and $r.out -notmatch '# Brief') $r
    $r = Run-Brief (@('-Kuerzel', 'pz', '-InUsePorts', '0', '-LeadFile', $lead, '-ReservationsFile', $res, '-Head', 'abc', '-OwnerWortlaut', 'Du bist die Leitung', '-Art', 'aendert'))
    Check '24c_wortlaut_trifft_owner_fragen' ($r.code -ne 0 -and $r.out -match 'Owner-Wortlaut liest sich' -and $r.out -match 'Owner') $r

    # Zweite Linie: eine fremde Reservierung wird nie ueberschrieben, auch wenn der Port in `docker ps` frei ist.
    [IO.File]::WriteAllText($res, "dbport-55432|$now|zins-dbtest`ndbport-55433|$now|wid-dbtest`n", $Utf8)
    $r = Run-Brief (@('-Kuerzel', 'badge', '-InUsePorts', '0', '-Reserve') + $base)
    $after = [IO.File]::ReadAllText($res)
    Check '25_fremde_reservierung_bleibt' ($r.code -eq 0 -and $after -match 'dbport-55432\|[^|]+\|zins-dbtest' -and $after -match 'dbport-55433\|[^|]+\|wid-dbtest' -and $after -match 'dbport-55434\|[^|]+\|badge-dbtest') @($r, $after)

    # Ein Sprint zur Zeit (scripts/lib/sprint_end_order.ps1, dieselbe Erkennung wie der Start-Waechter): Abbruch vor jeder Reservierung.
    $before = [IO.File]::ReadAllText($res)
    $r = Run-Brief (@('-Kuerzel', 's11-k5', '-InUsePorts', '0', '-Reserve') + $base10)
    Check '26_kuerzel_anderer_sprint_abgelehnt' ($r.code -ne 0 -and $r.out -match 'EIN-SPRINT-SPERRE' -and $r.out -match 'S11' -and $r.out -match 'frische Leitung' -and $r.out -notmatch '# Brief') $r
    Check '27_abgelehnt_ohne_reservierung' (([IO.File]::ReadAllText($res)) -eq $before) $null
    $r = Run-Brief (@('-Kuerzel', 's10-abfolge', '-InUsePorts', '0') + $base10)
    Check '28_kuerzel_laufender_sprint_frei' ($r.code -eq 0 -and $r.out -match '# Brief: s10-abfolge') $r
    $r = Run-Brief (@('-Kuerzel', 's10-x', '-InUsePorts', '0') + $base[0..9] + @('-StandFile', (Join-Path $root 'fehlt.md')))
    Check '30_stand_fehlt_abgelehnt' ($r.code -ne 0 -and $r.out -match "Zeile 'Sprint") $r
} finally {
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "$($script:failed) rot" -ForegroundColor Red } else { Write-Host 'alle gruen' -ForegroundColor Green }
exit $script:failed
