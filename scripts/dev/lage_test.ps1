#Requires -Version 7.6
# lage_test.ps1 -- prueft scripts/dev/lage.ps1 gegen erfundene Stand-Dateien, Befund-Eingaenge, Backlogs und Ersatz-Skripte
# (Lagebild, CI) in Wegwerf-Ordnern. Kein Netz, kein Docker, kein echtes Lagebild. Laeuft unter PowerShell 7.
# Kernvertrag: Das Skript endet immer mit Exit 0 (ein Fehler-Exit bricht das Laden des Skills ab, der es per !`...` einspielt).
# Usage: .\scripts\dev\lage_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
$script:failed = 0
$Script = Join-Path $PSScriptRoot 'lage.ps1'
$Utf8 = New-Object System.Text.UTF8Encoding($false)
$root = Join-Path ([IO.Path]::GetTempPath()) ('lage_test_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $root | Out-Null

function Check([string]$name, [bool]$ok, $detail) {
    if ($ok) { Write-Host "[PASS] $name" }
    else { Write-Host "[FAIL] $name"; if ($detail) { Write-Host ($detail | Out-String) }; $script:failed++ }
}
function Save([string]$name, [string]$text) {
    $p = Join-Path $root $name
    [IO.File]::WriteAllText($p, $text, $Utf8)
    $p
}
# Startet das Skript als eigenen Prozess wie die Skill-Einspielung; liefert Ausgabe und Exit-Code.
function Run-Lage([hashtable]$opt) {
    $exe = (Get-Process -Id $PID).Path
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $Script)
    if ($opt.Lead -and -not $opt.ContainsKey('AuslastungScript')) { $opt.AuslastungScript = $script:fakeAuslastung }
    foreach ($k in $opt.Keys) {
        if ($opt[$k] -is [bool]) { if ($opt[$k]) { $argList += "-$k" } } else { $argList += "-$k"; $argList += "$($opt[$k])" }
    }
    $out = & $exe @argList 2>&1 | Out-String
    @{ out = $out; code = $LASTEXITCODE }
}

$small = @"
# Stand der Leitung (2026-01-01)

## Sperren
- Push-Sperre seit gestern, Owner: "erst nach dem Test"

## Owner-Freigaben
- FREIGABE_NICHT_ZEIGEN

## Merge-Reihenfolge
1. feat/beispiel abc1234 (Dateien: scripts/x.ps1)

## Sessions
- SESSION_NICHT_ZEIGEN
"@
$big = $small + "`n## Wartet auf den Owner`n" + ("- Fuelltext fuer die Groesse`n" * 900)
$befund = @"
# Befund-Eingang

| Datum | Aufgabe | Bericht | Kern | Status |
|---|---|---|---|---|
| 2026-01-01 | routine-a | Lauf x | OFFENER_BEFUND | neu |
| 2026-01-02 | routine-b | Lauf y | ALTER_BEFUND | erledigt |
| 2026-01-03 | routine-c | Lauf z | EILIGER_BEFUND | neu · eilig |
"@
$backlog = @"
# Backlog

- [Fund] 2026-01-01 | routine-a | ALTER_FUND_ZU_VIELE
- [Fund] 2026-01-02 | routine-b | JUNGER_FUND
- [Fund, eilig] 2026-01-01 | routine-c | EILIGER_FUND
- [Story] 2026-01-03 | vorplanung | STORY_NICHT_ZEIGEN Fertig ist es, wenn: x
- FREIE_PROSA_NICHT_ZEIGEN
"@
$watch = Save 'watch.ps1' "Write-Output 'LAGEBILD_TABELLE'; exit 3"
$ci = Save 'ci.ps1' "Write-Output 'CI_ROT_HINWEIS'; exit 1"
$script:fakeAuslastung = Save 'auslastung.ps1' "Write-Output ('AUSLASTUNG_ZEILE ' + (`$args -join ' ')); exit 0"
$boom = Save 'boom.ps1' "throw 'kaputt'"

try {
    $s = Save 'stand_klein.md' $small
    $k = Save 'backlog.md' $backlog
    $leer = Save 'backlog_leer.md' "# Backlog`n"
    $r = Run-Lage @{ StandFile = $s; BefundFile = (Join-Path $root 'fehlt.md'); BacklogFile = $k }
    Check '01_exit_0' ($r.code -eq 0) $r
    Check '02_sperren_und_reihenfolge' ($r.out -match 'Push-Sperre seit gestern' -and $r.out -match 'feat/beispiel abc1234') $r
    Check '03_andere_abschnitte_nicht' ($r.out -notmatch 'FREIGABE_NICHT_ZEIGEN' -and $r.out -notmatch 'SESSION_NICHT_ZEIGEN') $r
    Check '04_keine_warnung_klein' ($r.out -notmatch 'WARNUNG') $r
    Check '05_ohne_lead_kein_lagebild' ($r.out -notmatch 'Lagebild') $r
    Check '05b_ohne_lead_kein_backlog' ($r.out -notmatch 'EILIGER_FUND') $r

    $b = Save 'stand_gross.md' $big
    $r = Run-Lage @{ StandFile = $b }
    Check '06_warnung_ueber_grenze' ($r.code -eq 0 -and $r.out -match 'WARNUNG' -and $r.out -match 'leitung-journal') $r

    $r = Run-Lage @{ StandFile = (Join-Path $root 'nicht_da.md') }
    Check '07_fehlende_stand_datei' ($r.code -eq 0 -and $r.out -match 'keine Stand-Datei') $r

    $f = Save 'befund.md' $befund
    $r = Run-Lage @{ Lead = $true; StandFile = $s; BefundFile = $f; BacklogFile = (Join-Path $root 'kein_backlog.md'); WatchScript = $watch; CiScript = $ci; GitRoot = $root }
    Check '08_lead_exit_0_trotz_roter_teile' ($r.code -eq 0) $r
    Check '08b_ohne_backlog_eine_zeile' ($r.out -match '\(kein Backlog\)') $r
    Check '09_lead_lagebild_und_ci' ($r.out -match 'LAGEBILD_TABELLE' -and $r.out -match 'CI_ROT_HINWEIS') $r
    Check '09b_sprint_ende_abschnitt_still_ohne_marker' ($r.out -match '### Sprint-Ende' -and $r.out -match 'nicht fällig') $r
    Check '10_befund_nur_offene' ($r.out -match 'OFFENER_BEFUND' -and $r.out -match 'EILIGER_BEFUND' -and $r.out -notmatch 'ALTER_BEFUND') $r
    Check '11_git_nicht_lesbar_bricht_nicht' ($r.out -match 'git') $r

    $r = Run-Lage @{ Lead = $true; StandFile = $s; BefundFile = $f; BacklogFile = $k; WatchScript = $watch; CiScript = $ci; GitRoot = $root; MaxFunde = 1 }
    Check '11b_backlog_funde' ($r.code -eq 0 -and $r.out -match '### Backlog: offene Funde' -and $r.out -match 'EILIGER_FUND' -and $r.out -match 'JUNGER_FUND' -and $r.out -notmatch 'ALTER_FUND_ZU_VIELE' -and $r.out -match 'dazu 1 aeltere') $r
    Check '11c_backlog_ohne_story_und_prosa' ($r.out -notmatch 'STORY_NICHT_ZEIGEN' -and $r.out -notmatch 'FREIE_PROSA_NICHT_ZEIGEN') $r

    $r = Run-Lage @{ Lead = $true; StandFile = $s; WatchScript = $boom; CiScript = $boom; GitRoot = $root; BefundFile = $f; BacklogFile = $leer }
    Check '12_werfende_teile_exit_0' ($r.code -eq 0 -and $r.out -match 'Push-Sperre seit gestern' -and $r.out -match 'OFFENER_BEFUND') $r
    Check '12b_backlog_ohne_funde' ($r.out -match '\(keine offenen Funde\)') $r

    $long = "## Sperren`n" + (1..80 | ForEach-Object { "- Sperre $_`n" }) -join ''
    $l = Save 'stand_lang.md' $long
    $r = Run-Lage @{ StandFile = $l; MaxLines = 10 }
    Check '13_abschnitt_gekappt' ($r.out -match 'Sperre 10' -and $r.out -notmatch 'Sperre 11\b' -and $r.out -match '70 weitere') $r

    $r = Run-Lage @{ Lead = $true; StandFile = $s; WatchScript = $watch; CiScript = $ci; GitRoot = $root; FreeGb = 1.2 }
    Check '15_auslastung_mit_reserve_und_speicher' ($r.code -eq 0 -and $r.out -match '### Auslastung\s+AUSLASTUNG_ZEILE -ReserveGb 2[.,]5 -FreeGb 1[.,]2' -and $r.out -notmatch '### Freier Speicher') $r
    $r = Run-Lage @{ Lead = $true; StandFile = $s; WatchScript = $watch; CiScript = $ci; GitRoot = $root; MinFreeGb = 4 }
    Check '16_auslastung_ohne_testwert_misst_selbst' ($r.out -match 'AUSLASTUNG_ZEILE -ReserveGb 4\s' -and $r.out -notmatch '-FreeGb') $r
    $r = Run-Lage @{ StandFile = $s; FreeGb = 1 }
    Check '17_auslastung_nur_mit_lead' ($r.out -notmatch 'Auslastung') $r
    $bad = Save 'auslastung_kaputt.ps1' "throw 'kaputt'"
    $r = Run-Lage @{ Lead = $true; StandFile = $s; WatchScript = $watch; CiScript = $ci; GitRoot = $root; AuslastungScript = $bad }
    Check '17b_auslastung_kaputt_kein_abbruch' ($r.code -eq 0 -and $r.out -match '### Auslastung' -and $r.out -match 'LAGEBILD_TABELLE') $r

    $sec = Save 'stand_sektionen.md' "## Sperren (was, seit wann)`n- AKTIVE_SPERRE`n## Sperren-Archiv`n- ARCHIV_SPERRE`n## Merge-Reihenfolge`n``````markdown`n## Sperren`n- IM_CODEBLOCK`n```````n- REIHE_EINS`n"
    $r = Run-Lage @{ StandFile = $sec }
    Check '18_ueberschrift_genau' ($r.out -match 'AKTIVE_SPERRE' -and $r.out -notmatch 'ARCHIV_SPERRE' -and $r.out -match 'REIHE_EINS') $r
    $noisy = Save 'watch_laut.ps1' "[Console]::Error.WriteLine('warnung auf stderr'); Write-Output 'TABELLE_NACH_STDERR'; exit 2"
    $r = Run-Lage @{ Lead = $true; StandFile = $s; WatchScript = $noisy; CiScript = $ci; GitRoot = $root; FreeGb = 6 }
    Check '19_stderr_des_kindes_kein_abbruch' ($r.code -eq 0 -and $r.out -match 'TABELLE_NACH_STDERR') $r

    # Prozess-Check: letzter Lauf aus erfundenen App-Session-Dateien (internes Format: scheduledTaskId, createdAt, completedTurns).
    function New-AppRoot([string]$name, [object[]]$runs) {
        $dir = Join-Path $root "$name\a\b"; New-Item -ItemType Directory -Force $dir | Out-Null
        $i = 0
        foreach ($r in $runs) {
            $i++
            $ms = [DateTimeOffset]::new((Get-Date).AddHours(-$r.hoursAgo)).ToUnixTimeMilliseconds()
            $json = '{"sessionId":"local_' + $i + '","scheduledTaskId":"' + $r.task + '","createdAt":' + $ms + ',"completedTurns":' + $r.turns + ',"title":"x"}'
            [IO.File]::WriteAllText((Join-Path $dir "local_$i.json"), $json, $Utf8)
        }
        Join-Path $root $name
    }
    function Run-Pc([string]$app, [string]$taskDir) { Run-Lage @{ Lead = $true; StandFile = $s; WatchScript = $watch; CiScript = $ci; GitRoot = $root; FreeGb = 6; AppRoot = $app; TaskDir = $taskDir } }
    $tdNew = Join-Path $root 'task_neu'; New-Item -ItemType Directory -Force $tdNew | Out-Null
    $tdOld = Join-Path $root 'task_alt'; New-Item -ItemType Directory -Force $tdOld | Out-Null; (Get-Item $tdOld).CreationTime = (Get-Date).AddDays(-30)
    $none = Join-Path $root 'task_fehlt'

    $r = Run-Pc (New-AppRoot 'app_frisch' @(@{ task = 'prozess-check'; hoursAgo = 48; turns = 1 }, @{ task = 'prozess-check'; hoursAgo = 24 * 12; turns = 1 })) $tdNew
    Check '20_pc_frischer_lauf_still' ($r.out -match '### Prozess-Check' -and $r.out -match 'prozess-check lief zuletzt' -and $r.out -notmatch 'WARNUNG: prozess-check') $r
    $r = Run-Pc (New-AppRoot 'app_alt' @(@{ task = 'prozess-check'; hoursAgo = 24 * 10; turns = 1 }, @{ task = 'retro-bundle'; hoursAgo = 5; turns = 1 })) $tdNew
    Check '21_pc_lauf_aelter_als_8_tage_warnt' ($r.out -match 'WARNUNG: prozess-check -- letzter Lauf .* Tage her' -and $r.code -eq 0) $r
    Check '22_pc_andere_aufgabe_zaehlt_nicht' ($r.out -notmatch 'lief zuletzt') $r
    $r = Run-Pc (New-AppRoot 'app_gescheitert' @(@{ task = 'prozess-check'; hoursAgo = 30; turns = 0 })) $tdNew
    Check '23_pc_lauf_ohne_abschluss_warnt' ($r.out -match 'WARNUNG: prozess-check -- der Lauf vom .* kam nie zu Ende') $r
    $r = Run-Pc (New-AppRoot 'app_laeuft' @(@{ task = 'prozess-check'; hoursAgo = 0.2; turns = 0 })) $tdNew
    Check '24_pc_laufender_lauf_keine_warnung' ($r.out -match 'laeuft gerade' -and $r.out -notmatch 'WARNUNG: prozess-check') $r
    $r = Run-Pc (New-AppRoot 'app_ohne_pc' @(@{ task = 'retro-bundle'; hoursAgo = 5; turns = 1 })) $tdOld
    Check '25_pc_nie_gelaufen_alte_aufgabe_warnt' ($r.out -match 'WARNUNG: prozess-check ist seit .* angelegt und lief noch nie') $r
    $r = Run-Pc (Join-Path $root 'app_ohne_pc') $tdNew
    Check '26_pc_neue_aufgabe_noch_kein_lauf_still' ($r.out -match 'noch kein Lauf' -and $r.out -notmatch 'WARNUNG: prozess-check') $r
    $r = Run-Pc (Join-Path $root 'app_ohne_pc') $none
    Check '27_pc_aufgabe_nicht_angelegt_warnt' ($r.out -match 'WARNUNG: die geplante Aufgabe prozess-check ist auf diesem Rechner nicht angelegt') $r
    $r = Run-Pc (Join-Path $root 'app_gibt_es_nicht') $tdNew
    Check '28_pc_quelle_fehlt_wird_gesagt_nie_still_gruen' ($r.out -match 'Quelle fehlt' -and $r.out -notmatch 'lief zuletzt' -and $r.code -eq 0) $r
    $r = Run-Lage @{ StandFile = $s; AppRoot = (Join-Path $root 'app_alt'); TaskDir = $tdNew }
    Check '29_pc_nur_mit_lead' ($r.out -notmatch 'Prozess-Check') $r

    # Wach-Sperre: Fehlerdatei der letzten 24 Stunden wird gemeldet, sonst still (nie ein Dauer-Alarm).
    function Run-Wl([string]$log, [bool]$lead = $true) { $o = @{ StandFile = $s; WatchScript = $watch; CiScript = $ci; GitRoot = $root; FreeGb = 6; WaitLog = $log }; if ($lead) { $o.Lead = $true }; Run-Lage $o }
    $wlog = Save 'wait_guard_frisch.log' "2030-01-15 10:00:00 Waechter ausgefallen: Bibliothek fehlt`n2030-01-15 10:05:00 zweiter Fehler FEHLERZEILE_LETZTE"
    $r = Run-Wl $wlog
    Check '30_wach_sperre_frische_fehlerdatei_warnt_mit_letzter_zeile' ($r.out -match '### Wach-Sperre' -and $r.out -match 'WARNUNG: die Wach-Sperre' -and $r.out -match '2 Zeilen' -and $r.out -match 'FEHLERZEILE_LETZTE' -and $r.code -eq 0) $r
    $wold = Save 'wait_guard_alt.log' '2030-01-10 08:00:00 alter Fehler'; (Get-Item $wold).LastWriteTime = (Get-Date).AddHours(-30)
    $r = Run-Wl $wold
    Check '31_wach_sperre_aelter_als_24_stunden_still' ($r.out -notmatch 'Wach-Sperre') $r
    $r = Run-Wl (Join-Path $root 'wait_guard_fehlt.log')
    Check '32_wach_sperre_ohne_datei_still' ($r.out -notmatch 'Wach-Sperre') $r
    $r = Run-Wl $wlog $false
    Check '33_wach_sperre_nur_mit_lead' ($r.out -notmatch 'Wach-Sperre') $r

    # Gemeinsame git-Konfiguration: ein fremder core.worktree wird rot gemeldet, nie entfernt; Gegenfall sauber, kein Repo bricht nicht ab.
    $repo = Join-Path $root 'repo'; $fremd = Join-Path $root 'fremd'
    New-Item -ItemType Directory -Force $repo, $fremd | Out-Null
    Initialize-GitSandbox $repo
    $cfg = Join-Path $repo '.git\config'
    function Run-Cfg([string]$gitRoot) { Run-Lage @{ Lead = $true; StandFile = $s; WatchScript = $watch; CiScript = $ci; GitRoot = $gitRoot; FreeGb = 6 } }
    $r = Run-Cfg $repo
    Check '34_konfig_sauber_eine_zeile' ($r.code -eq 0 -and $r.out -match '### Gemeinsame git-Konfiguration\s+\(kein fremder core\.worktree\)') $r
    & git config --file $cfg core.worktree $fremd
    try { $r = Run-Cfg $repo; $left = "$(& git config --file $cfg --get core.worktree)".Trim() }
    finally { & git config --file $cfg --unset-all core.worktree }
    Check '35_konfig_fremder_eintrag_rot' ($r.code -eq 0 -and $r.out -match '### Gemeinsame git-Konfiguration\s+ROT: core\.worktree = ' -and $r.out.Contains($fremd) -and $r.out -match 'git_config_guard') $r
    Check '35b_konfig_nur_gemeldet_nicht_entfernt' ($left -eq $fremd) $left
    $r = Run-Cfg $root
    Check '36_konfig_kein_repo_bricht_nicht' ($r.code -eq 0 -and $r.out -match 'Gemeinsame git-Konfiguration nicht lesbar' -and $r.out -match 'LAGEBILD_TABELLE') $r

    # Sperr-Dateien im Haupt-Ordner: jede Datei der Zone, die von HEAD abweicht (geaendert, gestagt, neu, geloescht, umbenannt), wird rot
    # gemeldet, weil die Haken sie so laden, wie sie auf der Platte liegt; Dateien ausserhalb der Zone und Ausnahmen bleiben still.
    $zr = Join-Path $root 'zrepo'
    New-Item -ItemType Directory -Force $zr | Out-Null
    Initialize-GitSandbox $zr
    $zone = '{ "protected_zone": { "include": [ { "path": ".claude/hooks/**" }, { "path": "config/process.json" } ], "exclude": [ "scripts/dev/*_test.ps1" ] } }'
    foreach ($f in @{ 'config/process.json' = $zone; '.claude/hooks/a.ps1' = "# a`n"; '.claude/hooks/b.ps1' = "# b`n"; '.claude/hooks/c.ps1' = "# c`n"; 'README.md' = "# r`n" }.GetEnumerator()) {
        $p = Join-Path $zr $f.Key; New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null; [IO.File]::WriteAllText($p, $f.Value, $Utf8)
    }
    Invoke-SandboxGit @('add', '-A') -Dir $zr; Invoke-SandboxGit @('commit', '-q', '-m', 'basis') -Dir $zr
    $r = Run-Cfg $zr
    Check '37_sperr_dateien_sauber_eine_zeile' ($r.code -eq 0 -and $r.out -match '### Sperr-Dateien im Haupt-Ordner\s+\(keine Sperr-Datei weicht von HEAD ab\)') $r
    [IO.File]::WriteAllText((Join-Path $zr 'README.md'), "# r2`n", $Utf8)
    New-Item -ItemType Directory -Force (Join-Path $zr 'scripts\dev') | Out-Null
    [IO.File]::WriteAllText((Join-Path $zr 'scripts\dev\x_test.ps1'), "# t`n", $Utf8)
    $r = Run-Cfg $zr
    Check '38_ausserhalb_der_zone_und_ausnahme_still' ($r.code -eq 0 -and $r.out -match '### Sperr-Dateien im Haupt-Ordner\s+\(keine Sperr-Datei weicht von HEAD ab\)') $r
    [IO.File]::WriteAllText((Join-Path $zr '.claude\hooks\a.ps1'), "# a2`n", $Utf8)
    [IO.File]::WriteAllText((Join-Path $zr '.claude\hooks\neu.ps1'), "# n`n", $Utf8)
    Invoke-SandboxGit @('mv', '.claude/hooks/b.ps1', '.claude/hooks/b2.ps1') -Dir $zr
    Remove-Item -LiteralPath (Join-Path $zr '.claude\hooks\c.ps1') -Force
    $r = Run-Cfg $zr
    # Nur die Zeile des Abschnitts zaehlt: der Abschnitt git status davor nennt README.md und x_test.ps1 ohnehin.
    $zl = if ($r.out -match '### Sperr-Dateien im Haupt-Ordner\s+(ROT:[^\r\n]*)') { $Matches[1] } else { '' }
    Check '39_zonen_datei_abweichend_rot' ($r.code -eq 0 -and $zl -match '^ROT: 5 Sperr-Datei' -and
        $zl -match '\.claude/hooks/a\.ps1' -and $zl -match '\.claude/hooks/neu\.ps1' -and $zl -match '\.claude/hooks/b2\.ps1' -and
        $zl -match '\.claude/hooks/b\.ps1' -and $zl -match '\.claude/hooks/c\.ps1' -and $zl -notmatch 'README\.md' -and $zl -notmatch 'x_test') $r
    # Die Zone kommt aus der Ablauf-Datei von HEAD: eine geloeschte oder geleerte Datei auf der Platte schaltet die Meldung nicht ab.
    [IO.File]::WriteAllText((Join-Path $zr 'config\process.json'), '{ "protected_zone": { "include": [ { "path": "nichts/**" } ] } }', $Utf8)
    $r = Run-Cfg $zr
    Check '40_zone_aus_head_nicht_von_der_platte' ($r.code -eq 0 -and $r.out -match 'ROT: 6 Sperr-Datei' -and $r.out -match 'config/process\.json') $r
    Remove-Item -LiteralPath (Join-Path $zr 'config\process.json') -Force
    $r = Run-Cfg $zr
    Check '40b_geloeschte_ablauf_datei_rot' ($r.code -eq 0 -and $r.out -match 'ROT: 6 Sperr-Datei' -and $r.out -match 'config/process\.json') $r
    $r = Run-Cfg $repo
    Check '41_ohne_ablauf_datei_in_head_nicht_beurteilt_bricht_nicht' ($r.code -eq 0 -and $r.out -match 'Sperr-Dateien im Haupt-Ordner nicht beurteilbar' -and $r.out -match 'LAGEBILD_TABELLE') $r

    # Abgleich mit origin/main (ohne fetch): eigene Sperr-Aenderungen seit dem gemeinsamen Stand (origin/main...HEAD: lokaler Commit,
    # anderer Zweig) sind rot; was nur auf origin/main neu ist (HEAD...origin/main), ist eine nicht rote Zeile "vorspulen".
    $or = Join-Path $root 'orepo'
    New-Item -ItemType Directory -Force $or | Out-Null
    Initialize-GitSandbox $or
    $put = { param([string]$rel, [string]$text) $p = Join-Path $or $rel; New-Item -ItemType Directory -Force (Split-Path $p) | Out-Null; [IO.File]::WriteAllText($p, $text, $Utf8) }
    $cm = { param([string]$msg) Invoke-SandboxGit @('add', '-A') -Dir $or; Invoke-SandboxGit @('commit', '-q', '-m', $msg) -Dir $or; "$(git -C $or rev-parse HEAD)".Trim() }
    $sec = { param($out) if ($out -match '(?s)### Sperr-Dateien im Haupt-Ordner\r?\n(.*?)\r?\n###') { $Matches[1] } else { '' } }
    # Kopf: zwischen "## Lage (...)" und dem ersten Abschnitt; dort steht die Zeile vorspulen, damit sie nicht untergeht.
    $hd = { param($out) if ($out -match '(?s)## Lage \([^)]*\)\r?\n(.*?)###') { $Matches[1] } else { '' } }
    & $put 'config/process.json' $zone; & $put '.claude/hooks/a.ps1' "# a`n"; & $put '.claude/hooks/b.ps1' "# b`n"; & $put 'README.md' "# r`n"
    $base = & $cm 'basis'
    Invoke-SandboxGit @('checkout', '-q', '-B', 'main') -Dir $or
    $r = Run-Cfg $or; $sx = & $sec $r.out
    Check '42_ohne_origin_main_nicht_beurteilbar_bricht_nicht' ($r.code -eq 0 -and $sx -match 'Abgleich mit origin/main nicht beurteilbar' -and $sx -notmatch 'ROT' -and $r.out -match 'LAGEBILD_TABELLE') $r
    Invoke-SandboxGit @('remote', 'add', 'origin', (Join-Path $root 'kein-remote')) -Dir $or
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', $base) -Dir $or
    Invoke-SandboxGit @('branch', '-q', '--set-upstream-to=origin/main', 'main') -Dir $or
    $r = Run-Cfg $or; $sx = & $sec $r.out
    Check '43_gleich_origin_main_still' ($r.code -eq 0 -and $sx -notmatch 'ROT' -and $sx -notmatch 'vorspulen' -and $sx -match 'keine eigene Sperr-Aenderung gegenueber origin/main') $r
    & $put 'README.md' "# r2`n"; $null = & $cm 'nur readme'
    $r = Run-Cfg $or; $sx = & $sec $r.out
    Check '44_voraus_ohne_zonen_datei_still' ($r.code -eq 0 -and $sx -notmatch 'ROT' -and $sx -notmatch 'vorspulen') $r
    & $put '.claude/hooks/a.ps1' "# a2`n"; $null = & $cm 'lokale sperre'
    $r = Run-Cfg $or; $sx = & $sec $r.out
    Check '45_lokaler_commit_voraus_rot_zuerst' ($r.code -eq 0 -and $sx -match '^ROT: ' -and $sx -match 'nicht auf origin/main' -and $sx -match '\.claude/hooks/a\.ps1' -and
        $sx -match '\bmain\b' -and $sx -notmatch 'README' -and $sx -notmatch 'vorspulen') $r
    Invoke-SandboxGit @('checkout', '-q', '-b', 'nebenzweig', $base) -Dir $or
    & $put '.claude/hooks/b.ps1' "# b-neben`n"; $null = & $cm 'sperre auf nebenzweig'
    $r = Run-Cfg $or; $sx = & $sec $r.out
    Check '46_anderer_zweig_mit_zonen_aenderung_rot' ($r.code -eq 0 -and $sx -match '^ROT: ' -and $sx -match 'nebenzweig' -and $sx -match '\.claude/hooks/b\.ps1' -and $sx -notmatch 'hooks/a\.ps1') $r
    # Nur hinterher: origin/main hat eine neue Sperre, der Haupt-Ordner steht noch auf dem alten Stand.
    Invoke-SandboxGit @('checkout', '-q', 'main') -Dir $or
    Invoke-SandboxGit @('reset', '-q', '--hard', $base) -Dir $or
    & $put '.claude/hooks/b.ps1' "# b-origin`n"; $up = & $cm 'neue sperre auf origin'
    Invoke-SandboxGit @('reset', '-q', '--hard', $base) -Dir $or
    Invoke-SandboxGit @('update-ref', 'refs/remotes/origin/main', $up) -Dir $or
    $r = Run-Cfg $or; $sx = & $sec $r.out; $h = & $hd $r.out
    Check '47_nur_hinterher_vorspulen_im_kopf_nicht_rot' ($r.code -eq 0 -and $sx -notmatch 'ROT' -and $h -notmatch 'ROT' -and
        $h -match '^ACHTUNG: Hauptstand hat neue Sperren, im Haupt-Ordner noch nicht geladen: vorspulen' -and $h -match 'alle Sessions die alten Fassungen' -and
        $h -match '\.claude/hooks/b\.ps1' -and $sx -notmatch 'vorspulen') $r
    # Voraus und hinterher, die Sperr-Aenderung nur auf der origin-Seite: nicht rot, Zeile vorspulen im Kopf, git status nennt beides.
    & $put 'README.md' "# r3`n"; $null = & $cm 'lokal nur readme'
    $r = Run-Cfg $or; $sx = & $sec $r.out; $h = & $hd $r.out
    Check '48_voraus_und_hinterher_sperre_nur_origin_nicht_rot' ($r.code -eq 0 -and $sx -notmatch 'ROT' -and $h -match 'vorspulen' -and
        $h -match '\.claude/hooks/b\.ps1' -and $r.out -match 'ahead 1, behind 1') $r
    # Voraus und hinterher, Sperr-Aenderung auf beiden Seiten: rot im Abschnitt an erster Stelle, vorspulen im Kopf.
    & $put '.claude/hooks/a.ps1' "# a-lokal`n"; $null = & $cm 'lokale sperre 2'
    $r = Run-Cfg $or; $sx = & $sec $r.out; $h = & $hd $r.out
    Check '49_voraus_und_hinterher_beide_rot_hat_vorrang' ($r.code -eq 0 -and $sx -match '^ROT: [^\r\n]*\.claude/hooks/a\.ps1' -and $h -match 'vorspulen[^\r\n]*\.claude/hooks/b\.ps1' -and
        $sx -notmatch 'vorspulen') $r
    # Ohne -Lead keine Pruefung und keine Kopfzeile (die Lage jeder Session bleibt schnell).
    $r = Run-Lage @{ StandFile = $s; WatchScript = $watch; CiScript = $ci; GitRoot = $or; FreeGb = 6 }
    Check '50_ohne_lead_keine_kopfzeile' ($r.code -eq 0 -and $r.out -notmatch 'vorspulen' -and $r.out -notmatch 'Sperr-Dateien') $r

    # 14: nur lesend -- keine schreibenden Befehle im Skript
    $text = [IO.File]::ReadAllText($Script)
    $bad = @('Set-Content', 'Add-Content', 'Out-File', 'WriteAllText', 'Remove-Item', 'New-Item', 'Stop-Process', 'git (commit|push|checkout|reset|stash)')
    $hits = @($bad | Where-Object { $text -match $_ })
    Check '14_nur_lesend' ($hits.Count -eq 0) $hits
} finally {
    Remove-Item -Recurse -Force $root -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "$($script:failed) rot" -ForegroundColor Red } else { Write-Host 'alle gruen' -ForegroundColor Green }
exit $script:failed
