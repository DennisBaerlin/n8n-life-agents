#Requires -Version 7.6
# sprint_end_archive_test.ps1 -- prueft Archiv und Uebergabe-Datei (scripts/dev/sprint_end_archive.ps1) an einem Wegwerf-Ordner
# mit erfundenem Stand, Tagebuch und Backlog: nichts wird ueberschrieben oder geloescht; Plaene, Tagebuch und altes Tagebuch wandern
# ins Archiv und liegen danach nur dort (Verschieben), nie an den echten Ablagen. Ohne Netz und Docker.
# Usage: .\scripts\dev\sprint_end_archive_test.ps1   Exit-Code = Anzahl roter Faelle.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\git_sandbox.ps1')
Clear-GitEnvironment
. (Join-Path $PSScriptRoot '..\lib\journal.ps1')
$script:failed = 0
$u8 = [System.Text.UTF8Encoding]::new($false)
$cli = Join-Path $PSScriptRoot 'sprint_end_archive.ps1'
$pwsh = (Get-Process -Id $PID).Path

function Check([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { Write-Host "  [PASS] $Name" } else { Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red; $script:failed++ }
}
function Set-BoxFile([string]$Rel, [string]$Text) {
    $path = Join-Path $box $Rel
    New-Item -ItemType Directory -Force (Split-Path $path) | Out-Null
    [System.IO.File]::WriteAllText($path, $Text, $u8)
}
function Get-BoxText([string]$Rel) {
    $path = Join-Path $box $Rel
    if (Test-Path -LiteralPath $path) { return [System.IO.File]::ReadAllText($path) }
    return $null
}
function Run([string[]]$More = @()) {
    $out = @(& $pwsh -NoProfile -ExecutionPolicy Bypass -File $cli -MainRoot $box @More)
    return @{ Code = $LASTEXITCODE; Text = ($out -join "`n") }
}
# Zeilen eines Abschnitts der Uebergabe, ohne Ueberschrift.
function Get-Part([string]$Text, [string]$Head) {
    return [regex]::Match($Text, "(?ms)^$([regex]::Escape($Head))[^\n]*\n(.*?)(?=^## |\z)").Groups[1].Value
}

$box = Join-Path ([IO.Path]::GetTempPath()) ('sprint_end_archive_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$boxes = [System.Collections.Generic.List[string]]::new(); $boxes.Add($box)
$stand = "# Stand`nSprint: S99`nSprint-Start: 2030-01-01 10:00`n`n## Sperren (was)`n- erfundene Sperre`n`n## Merge-Reihenfolge`n- erfundener Zweig`n`n## Sessions`n- nicht in die Uebergabe`n- W1 local_w1: bleibt: erfundener Grund`n`n## Wartet auf den Owner`n- erfundene Frage`n"
# Stand mit Kopfzeilen bleibt:/Owner klärt: und Abschnitt Offene Fragen an den Owner, ohne ## Sperren und die anderen Abschnitte.
$standNew = "# Stand`nSprint: S95`nSprint-Start: 2030-02-01 10:00`nbleibt: feat/erfunden-x (erfunden)`nOwner klärt: feat/erfunden-y`n`n## Sprint-Umfang`n- erfunden`n`n## Offene Fragen an den Owner`n- erfundene offene Frage`n"
$arch = '.local\sprint-archive\s99'
$restHead = '## Offener Rest früherer Umfänge (aus dem Backlog)'
try {
    Set-BoxFile '.claude\plans\leitung-stand.md' $stand
    Set-BoxFile '.claude\plans\leitung-journal.md' "erfundenes altes Tagebuch`n"
    Set-BoxFile '.claude\plans\s99\plan-x.md' 'erfundener Plan'
    Set-BoxFile '.claude\plans\s99\plan-x-2.md' 'anderer erfundener Plan'
    Set-BoxFile '.claude\sprint\s99.json' '{ "sprint": "s99", "pakete": [ { "paket": "x", "state": "laeuft" }, { "paket": "y", "state": "fertig" } ] }'
    Set-BoxFile '.local\BACKLOG.md' "- [Fund] 2030-01-02 | test | spaeterer Fund`n- [Story] 2030-01-01 | test | erfundene Story`n- [Fund, eilig] 2030-01-03 | test | eiliger Fund`n- [Fund] 2030-01-04 | Rest s99 | erfundener offener Rest`n- [Story] 2030-01-05 | Rest s98 | erfundene alte Aufgabe Fertig ist es, wenn: erfunden`n- [Story] 2030-01-06 | Rest s97 paket-z | erfundener Rest mit Zusatz Fertig ist es, wenn: erfunden`n"

    Write-Host 'Ohne Zahlen, Vergleich und Aufraeum-Liste keine Uebergabe:'
    $parts = [ordered]@{ 'numbers.txt' = 'sprint_end_numbers.ps1'; 'compare.txt' = 'sprint_end_compare.ps1'; 'cleanup.txt' = 'sprint_end_cleanup_card.ps1' }
    $r = Run
    Check 'keiner da: Exit 2, keine Uebergabe, je Teil der Befehl' ($r.Code -eq 2 -and -not (Get-BoxText '.claude\sprint\handover.md') -and
        @($parts.Values | Where-Object { $r.Text -like "*fehlt im Archiv. Anlegen mit .\scripts\dev\$_*" }).Count -eq 3) "(Exit $($r.Code): $($r.Text))"
    Check 'Teile fehlen: nichts kopiert, nichts verschoben' (-not (Get-BoxText "$arch\leitung-stand.md") -and (Get-BoxText '.claude\plans\s99\plan-x.md') -and (Get-BoxText '.claude\plans\leitung-journal.md'))
    foreach ($gone in $parts.Keys) {
        foreach ($n in $parts.Keys) {
            $f = Join-Path $box "$arch\$n"
            if ($n -eq $gone) { Remove-Item -LiteralPath $f -ErrorAction SilentlyContinue } else { Set-BoxFile "$arch\$n" "erfunden: $n`n" }
        }
        $r = Run
        Check "nur $gone fehlt: Exit 2, keine Uebergabe, nennt $($parts[$gone])" ($r.Code -eq 2 -and -not (Get-BoxText '.claude\sprint\handover.md') -and
            $r.Text -like "*$gone fehlt*$($parts[$gone])*" -and @($parts.Keys | Where-Object { $r.Text -like "*$_ fehlt*" }).Count -eq 1) "(Exit $($r.Code): $($r.Text))"
    }
    Set-BoxFile "$arch\cleanup.txt" "erfunden: cleanup.txt`n"
    Set-BoxFile "$arch\compare~2.txt" "erfunden: neuerer Vergleich`n"

    Write-Host 'Vor G1 ohne neues Tagebuch:'
    $r = Run
    Check 'Exit 0, sagt dass das neue Tagebuch fehlt' ($r.Code -eq 0 -and $r.Text -like '*Tagebuch fehlt*') "(Exit $($r.Code): $($r.Text))"
    Check 'Stand kopiert, Plaene und altes Tagebuch verschoben, Register nicht kopiert' ((Get-BoxText "$arch\leitung-stand.md") -ceq $stand -and (Get-BoxText "$arch\leitung-journal.md") -and (Get-BoxText "$arch\plans\plan-x-2.md") -ceq 'anderer erfundener Plan' -and -not (Get-BoxText "$arch\register.json"))
    Check 'Verschobenes liegt nur noch im Archiv, Stand und Register bleiben an ihrem Platz, der Plan des offenen Pakets x bleibt' ((Get-BoxText '.claude\plans\leitung-stand.md') -ceq $stand -and (Get-BoxText '.claude\sprint\s99.json') -and -not (Get-BoxText '.claude\plans\s99\plan-x-2.md') -and (Get-BoxText '.claude\plans\s99\plan-x.md') -and -not (Get-BoxText "$arch\plans\plan-x.md") -and -not (Get-BoxText '.claude\plans\leitung-journal.md'))
    $u = Get-BoxText '.claude\sprint\handover.md'
    Check 'Uebergabe: Sprint, Archiv-Ort, Sperren, Reihenfolge, Owner-Frage' ($u -like '*S99*' -and $u -like '*sprint-archive*' -and $u -like '*erfundene Sperre*' -and $u -like '*erfundener Zweig*' -and $u -like '*erfundene Frage*' -and $u -notlike '*nicht in die Uebergabe*') "($u)"
    Check 'Funde mit Alter, der eilige zuerst' ($u -and $u.IndexOf('eiliger Fund') -ge 0 -and $u.IndexOf('eiliger Fund') -lt $u.IndexOf('spaeterer Fund') -and $u -match '\d+ Tage')
    Check 'eine Story ist kein Fund' ($u -notlike '*erfundene Story*') "($u)"
    $rest = Get-Part $u $restHead
    $heads = @([regex]::Matches("$u", '(?m)^## .*') | ForEach-Object Value)
    Check 'erster Abschnitt der offene Rest, zweiter die offenen Arbeitspakete' ($heads[0] -ceq $restHead -and $heads[1] -ceq '## Offene Arbeitspakete' -and @($heads -ceq '## Offene Arbeitspakete').Count -eq 1) "($($heads -join ' | '))"
    Check 'Zeilen mit der Marke Rest s<n> stehen dort, Fund wie Story, auch aus frueherem Sprint' ($rest -like '*erfundener offener Rest*' -and $rest -like '*erfundene alte Aufgabe*' -and $rest -match '\d+ Tage') "($rest)"
    Check 'jede Rest-Zeile genau einmal, nicht noch unter den Funden' (@([regex]::Matches("$u", 'erfundener offener Rest')).Count -eq 1 -and @([regex]::Matches("$u", 'erfundene alte Aufgabe')).Count -eq 1) "($u)"
    Check 'eine Zeile ohne Marke steht nicht beim Rest' ($rest -and $rest -notlike '*eiliger Fund*' -and $rest -notlike '*spaeterer Fund*') "($rest)"
    Check 'Marke mit Zusatz in der Quelle zaehlt auch' ($rest -like '*erfundener Rest mit Zusatz*') "($rest)"
    Check 'offenes Paket genannt, fertiges nicht'($u -like '*s99-x: laeuft*' -and $u -notlike '*s99-y*')
    Check 'alle drei da: Zahlen, juengster Vergleich und Aufraeumen stehen in der Uebergabe' ($u -match '(?s)## Zahlen \(numbers\.txt, \d{4}-\d{2}-\d{2} \d{2}:\d{2}\)\nerfunden: numbers\.txt' -and
        $u -match '(?s)## Regel-Abgleich \(compare~2\.txt, [^)]+\)\nerfunden: neuerer Vergleich' -and $u -match '(?s)## Aufräumen \(cleanup\.txt, [^)]+\)\nerfunden: cleanup\.txt') "($u)"
    Check 'Stand mit ## Sperren: bleibt:-Zeile mitten in einem nicht uebernommenen Abschnitt geht mit' ($u -match '(?s)## Bleibt / Owner klärt \(aus dem Stand\)\n- W1 local_w1: bleibt: erfundener Grund') "($u)"
    Check 'Stand ohne offene Fragen: (keine)' ($u -match '(?s)## Offene Fragen an den Owner \(aus dem Stand\)\n\(keine\)') "($u)"
    Check 'ohne Liste: Abschnitt Geschuetzte Zweige sagt es' ($u -match '(?s)## Geschützte Zweige \(aus \.local/protected-branches\.txt\)\nListe fehlt') "($u)"

    Write-Host 'Nichts wird ueberschrieben:'
    Set-BoxFile '.claude\plans\leitung-stand.md' ($stand + "- nachgetragen`n")
    Set-BoxFile "$arch\numbers.txt" "erfundene Zahl: 4`n"
    $r = Run
    Check 'zweiter Lauf: zweite Kopie, erste unveraendert' ($r.Code -eq 0 -and (Get-BoxText "$arch\leitung-stand.md") -ceq $stand -and (Get-BoxText "$arch\leitung-stand~2.md") -like '*nachgetragen*') "(Exit $($r.Code): $($r.Text))"
    $u = Get-BoxText '.claude\sprint\handover.md'
    Check 'Uebergabe nennt die neueste Kopie und die Zahlen' ($u -like '*leitung-stand~2.md*' -and $u -like '*erfundene Zahl: 4*') "($u)"
    $r = Run
    Check 'dritter Lauf ohne Aenderung: keine weitere Kopie' (-not (Test-Path (Join-Path $box "$arch\leitung-stand~3.md")))
    Check 'Plaene mit -2 im Namen bekommen keine Scheinkopie' (-not @(Get-ChildItem (Join-Path $box "$arch\plans") -Filter '*~*').Count)

    Write-Host 'Tagebuch:'
    $null = Add-JournalLine $box 'Gehakt' '-' 'erfunden eins'
    $null = Add-JournalLine $box 'Gehakt' '-' 'erfunden zwei'
    $r = Run
    $live = Get-BoxText '.claude\sprint\tagebuch.md'
    Check 'saubere Kette: Tagebuch im Archiv, das neue beginnt mit der Neubeginn-Zeile' ($r.Code -eq 0 -and (Get-BoxText "$arch\tagebuch.md") -like '*erfunden zwei*' -and @($live -split "`n" | Where-Object { $_ }).Count -eq 1 -and $live -like '*| tagebuch-neu | Neubeginn nach s99;*') "(Exit $($r.Code): $($r.Text) / $live)"
    Check 'das neue Tagebuch hat eine saubere Kette' (@((Test-Journal $box).Findings).Count -eq 0)
    $null = Add-JournalLine $box 'Gehakt' '-' 'erfunden drei'
    $null = Add-JournalLine $box 'Gehakt' '-' 'erfunden vier'
    $diary = Get-BoxText '.claude\sprint\tagebuch.md'
    Set-BoxFile '.claude\sprint\tagebuch.md' ($diary -replace 'erfunden drei', 'geaendert')
    $r = Run @('-Sprint', 's98')
    Check 'kaputte Kette: Exit 1 und kein Archiv' ($r.Code -eq 1 -and -not (Test-Path (Join-Path $box '.local\sprint-archive\s98'))) "(Exit $($r.Code): $($r.Text))"
    Set-BoxFile '.claude\sprint\tagebuch.md' $diary

    Write-Host 'Reihenfolge: Teile juenger als das letzte Einspielen:'
    # Die Teile, die die Uebergabe liest (je juengste Kopie), auf eine Zeit relativ zu jetzt setzen.
    function Set-PartAge([string]$Sprint, [int]$Minutes, [string[]]$Only = @($parts.Keys)) {
        foreach ($n in $Only) {
            $base = [IO.Path]::GetFileNameWithoutExtension($n)
            foreach ($f in @(Get-ChildItem -LiteralPath (Join-Path $box ".local\sprint-archive\$Sprint") -File | Where-Object { $_.Name -like "$base*.txt" })) {
                [IO.File]::SetLastWriteTimeUtc($f.FullName, [DateTime]::UtcNow.AddMinutes($Minutes))
            }
        }
    }
    $null = Add-JournalLine $box 'Einspielen' 's99-x 0123456789ab' 'feat/erfunden (erfunden)'
    Remove-Item -LiteralPath (Join-Path $box '.claude\sprint\handover.md')
    Set-PartAge 's99' -60
    $r = Run
    Check 'alle drei aelter als das Einspielen: Exit 2, keine Uebergabe, je Teil der Befehl' ($r.Code -eq 2 -and -not (Get-BoxText '.claude\sprint\handover.md') -and
        @($parts.Values | Where-Object { $r.Text -like "*fehlt im Archiv. Anlegen mit .\scripts\dev\$_*" }).Count -eq 3 -and $r.Text -like '*vor dem letzten Einspielen im Tagebuch*') "(Exit $($r.Code): $($r.Text))"
    Set-PartAge 's99' 1
    Set-PartAge 's99' -60 @('compare.txt')
    $r = Run
    Check 'nur der Vergleich aelter: Exit 2, nur er genannt' ($r.Code -eq 2 -and -not (Get-BoxText '.claude\sprint\handover.md') -and
        $r.Text -like '*compare.txt fehlt*sprint_end_compare.ps1 -Record*' -and @($parts.Keys | Where-Object { $r.Text -like "*$_ fehlt*" }).Count -eq 1) "(Exit $($r.Code): $($r.Text))"
    Set-PartAge 's99' 1
    $r = Run
    Check 'alle drei juenger: Exit 0, Uebergabe geschrieben' ($r.Code -eq 0 -and (Get-BoxText '.claude\sprint\handover.md') -and $r.Text -notlike '*Reihenfolge nicht*') "(Exit $($r.Code): $($r.Text))"
    Check 'mit Massstab: kein Satz zur Reihenfolge in der Uebergabe' ((Get-BoxText '.claude\sprint\handover.md') -notlike '*Reihenfolge nicht*')

    Write-Host 'Stand ohne ## Sperren:'
    Set-BoxFile '.claude\plans\leitung-stand.md' $standNew
    Set-BoxFile '.local\protected-branches.txt' "# erfundene Liste`nfeat/erfunden-z | erfundener Grund`n"
    foreach ($n in $parts.Keys) { Set-BoxFile ".local\sprint-archive\s95\$n" "erfunden: $n`n" }
    $r = Run
    $u = Get-BoxText '.claude\sprint\handover.md'
    Check 'Exit 0, Uebergabe fuer S95' ($r.Code -eq 0 -and $u -like '*Sprint S95*') "(Exit $($r.Code): $($r.Text))"
    Check 'offene Frage an den Owner steht in der Uebergabe' ($u -match '(?s)## Offene Fragen an den Owner \(aus dem Stand\)\n- erfundene offene Frage') "($u)"
    Check 'Kopfzeilen bleibt: und Owner klärt: stehen in der Uebergabe' ($u -match '(?m)^bleibt: feat/erfunden-x' -and $u -match '(?m)^Owner klärt: feat/erfunden-y') "($u)"
    Check 'Zeilen der privaten Liste stehen in der Uebergabe' ($u -match '(?s)## Geschützte Zweige \(aus \.local/protected-branches\.txt\)\nfeat/erfunden-z \| erfundener Grund') "($u)"
    Check 'alte Abschnitte fehlen ohne Leerzeile' ($u -notlike '*## Sperren*' -and $u -notlike '*kein Eintrag im Stand*') "($u)"
    Set-PartAge 's95' -60
    $r = Run
    Check 'Einspielen eines anderen Sprints zaehlt nicht; ohne Massstab: Hinweis, Exit 0' ($r.Code -eq 0 -and $r.Text -like '*Reihenfolge nicht geprüft*') "(Exit $($r.Code): $($r.Text))"
    Check 'ohne Massstab: der Satz steht in der Uebergabe-Datei' ((Get-BoxText '.claude\sprint\handover.md') -like '*Reihenfolge nicht geprüft: kein Einspielen von s95*') "($(Get-BoxText '.claude\sprint\handover.md'))"
    Set-BoxFile '.claude\plans\leitung-stand.md' $stand

    Write-Host 'Kein Rest eingetragen:'
    Set-BoxFile '.local\BACKLOG.md' "- [Fund] 2030-01-02 | test | spaeterer Fund`n"
    $r = Run
    $rest = Get-Part (Get-BoxText '.claude\sprint\handover.md') $restHead
    Check 'ohne Marke: der Abschnitt sagt nur, dass keine Zeile sie traegt' ($r.Code -eq 0 -and $rest.Trim() -ceq '(keine Zeile mit der Marke Rest s<n> im Backlog)') "(Exit $($r.Code): $rest)"
    Set-BoxFile '.local\BACKLOG.md' "- [Fund] 2030-01-04 | Rest s99 | erfundener offener Rest`n"
    $r = Run
    $finds = Get-Part (Get-BoxText '.claude\sprint\handover.md') '## Offene Funde'
    Check 'kein Fund ausser dem Rest: Offene Funde sagt (keine)' ($r.Code -eq 0 -and $finds.Trim() -ceq '(keine)') "(Exit $($r.Code): $finds)"

    Write-Host 'Fehlendes ist nie gruen:'
    Remove-Item -LiteralPath (Join-Path $box '.local\BACKLOG.md')
    $r = Run
    $u = Get-BoxText '.claude\sprint\handover.md'
    Check 'ohne Backlog: Exit 2, Rest und Funde sagen es' ($r.Code -eq 2 -and (Get-Part $u $restHead) -like '*Backlog nicht lesbar*' -and (Get-Part $u '## Offene Funde') -like '*Backlog nicht lesbar*') "(Exit $($r.Code): $($r.Text))"
    Remove-Item -LiteralPath (Join-Path $box '.claude\sprint\tagebuch.md')
    $r = Run @('-Sprint', 's97')
    Check 'weder neues noch altes Tagebuch: Exit 2, kein Archiv' ($r.Code -eq 2 -and -not (Test-Path (Join-Path $box '.local\sprint-archive\s97'))) "(Exit $($r.Code): $($r.Text))"
    Remove-Item -LiteralPath (Join-Path $box '.claude\plans\leitung-stand.md')
    $r = Run @('-Sprint', 's96')
    Check 'ohne Stand: Exit 2' ($r.Code -eq 2) "(Exit $($r.Code): $($r.Text))"

    # --- Probelauf an einem eigenen Wegwerf-Ordner: Zaehlung, offene Pakete, Abbruch, Wiederholung, Leser des Tagebuchs ---
    function New-Trial([string]$Name) {
        $script:box = Join-Path ([IO.Path]::GetTempPath()) ("sprint_end_archive_${Name}_" + [guid]::NewGuid().ToString('N').Substring(0, 8))
        $script:boxes.Add($script:box)
        Set-BoxFile '.claude\plans\leitung-stand.md' "# Stand`nSprint: S99`nSprint-Start: 2030-01-01 10:00`nbleibt: .claude/plans/s99/zyklus-soll-offen.md (Soll fuer den naechsten Sprint)`n`n## Sperren (was)`n- erfundene Sperre`n"
        foreach ($f in 'plan-a.md', 'plan-b.md', 'plan-c.md', 'brief-a.md', 'tief\notiz.md', 'soll-liste.md', 'zyklus-soll-offen.md', 'plan-x.md') { Set-BoxFile ".claude\plans\s99\$f" "erfunden: $f`n" }
        $briefX = Join-Path $script:box '.claude\plans\s99\brief-x.md'
        $data = [ordered]@{ version = 2; sprint = 's99'; paket = 'x'; role = 'work_mechanic'; model = 'sonnet'; effort = 'high'; lead = 'local_x'
            review_point = [ordered]@{ work_hours = 8; quota_points = 5 }; package_skill = '`/sprint-package`'; way_skill = '`/build-feature`'
            way = @([ordered]@{ id = 'work.1'; text = 'erfundener Schritt' }); addons = @(); wortlaut = 'erfunden'; aufgabe = 'erfunden'; files = @('a.ps1'); protected_files = @()
            start = [ordered]@{ branch = 'main'; commit = ('a' * 40); db_container = 'c'; db_port = 1; n8n_container = 'n'; n8n_port = 2 } }
        Write-SprintBrief $briefX $data
        $reg = [ordered]@{ sprint = 's99'; pakete = @(
                [ordered]@{ paket = 'a'; state = 'fertig'; brief = '.claude/plans/s99/brief-a.md'; start = $null }
                [ordered]@{ paket = 'x'; state = 'belegt'; brief = '.claude/plans/s99/brief-x.md'; start = $data.start; brief_sha256 = (Get-SprintFileSha256 $briefX) }) }
        Set-BoxFile '.claude\sprint\s99.json' (($reg | ConvertTo-Json -Depth 8) + "`n")
        Set-BoxFile '.local\BACKLOG.md' "- [Fund] 2030-01-02 | test | erfundener Fund`n"
        $null = Add-JournalLine $script:box 'Gehakt' '-' 'erfunden eins'
        $ev = '{"check":"code","bis":"' + ('a' * 40) + '","funde":0,"abgelehnt":0,"offen":0}'
        Set-BoxFile ".claude\sprint\belege\s99\a\code-$('a' * 40).json" $ev
        $null = Add-JournalEvidence -Main $script:box -Obj ($ev | ConvertFrom-Json) -Sprint 's99' -Paket 'a' -Sha (Get-SprintFileSha256 (Join-Path $script:box ".claude\sprint\belege\s99\a\code-$('a' * 40).json"))
        $null = Add-JournalLine $script:box 'Einspielen' 's99-a 0123456789ab' 'erfunden'
        Start-Sleep -Seconds 2
        foreach ($n in 'numbers.txt', 'compare.txt', 'cleanup.txt') { Set-BoxFile ".local\sprint-archive\s99\$n" "erfunden: $n`n" }
    }
    function Get-Doubles([string]$Root) {
        $files = @(Get-ChildItem -LiteralPath $Root -Recurse -File)
        return @($files | Group-Object { (Get-FileHash -LiteralPath $_.FullName -Algorithm SHA256).Hash } | Where-Object { $_.Count -ge 2 } |
                ForEach-Object { (@($_.Group | ForEach-Object { [IO.Path]::GetRelativePath($Root, $_.FullName) } | Sort-Object) -join ' = ') })
    }
    function Get-Live([string]$Moved) { return '.claude\plans\s99\' + $Moved.Substring(6) }
    function Test-IsFile([string]$Rel) { return [System.IO.File]::Exists((Join-Path $script:box $Rel)) }
    $moved = 'plans\plan-a.md', 'plans\plan-b.md', 'plans\plan-c.md', 'plans\brief-a.md', 'plans\tief\notiz.md', 'plans\soll-liste.md'
    $keep = '.claude\plans\s99\brief-x.md', '.claude\plans\s99\plan-x.md', '.claude\plans\s99\zyklus-soll-offen.md'

    Write-Host 'Probelauf (Wegwerf-Ordner): jede verschobene Datei liegt an genau einem Ort:'
    $null = New-Trial 'lauf'
    $r = Run
    $u = Get-BoxText '.claude\sprint\handover.md'
    Check 'Exit 0, Uebergabe geschrieben' ($r.Code -eq 0 -and $u) "(Exit $($r.Code): $($r.Text))"
    Check 'alle Plaene und Briefe fertiger Pakete nur im Archiv, Unterordner mit' (@($moved | Where-Object { -not (Test-IsFile "$arch\$_") -or (Test-IsFile (Get-Live $_)) }).Count -eq 0) "($($moved -join ', '))"
    Check 'Tagebuch nur im Archiv, das neue beginnt mit der Neubeginn-Zeile' ((Get-BoxText "$arch\tagebuch.md") -like '*erfunden eins*' -and (Get-BoxText '.claude\sprint\tagebuch.md') -like '*| tagebuch-neu | Neubeginn nach s99;*' -and (Get-BoxText '.claude\sprint\tagebuch.md') -notlike '*erfunden eins*')
    Check 'Brief und Plan des offenen Pakets und die Datei mit bleibt: bleiben liegen, nichts davon im Archiv' (@($keep | Where-Object { -not (Test-IsFile $_) -or (Test-IsFile ($_ -replace '^\.claude\\plans\\s99\\', "$arch\plans\")) }).Count -eq 0)
    Check 'Uebergabe nennt, was liegen bleibt, und die Soll-Datei mit Archiv-Adresse' ($u -match '(?m)^Bleibt liegen: .*brief-x\.md' -and $u -match '(?m)^Bleibt liegen: .*zyklus-soll-offen\.md' -and $u -match '(?m)^Soll im Archiv: .*sprint-archive.*soll-liste\.md') "($u)"
    $doubles = @(Get-Doubles $box)
    Write-Host "         Inhalte an zwei Orten nach dem Probelauf: $($doubles.Count) ($($doubles -join ' | '))"
    Check 'Zaehlung: nur Stand und Uebergabe liegen als Kopie an zwei Orten, sonst keine Datei' ($doubles.Count -eq 2 -and @($doubles | Where-Object { $_ -like '*leitung-stand.md*' }).Count -eq 1 -and @($doubles | Where-Object { $_ -like '*handover.md*' }).Count -eq 1) "($($doubles -join ' | '))"
    $pk = Get-SprintPackage $box 's99' 'x' -Strict
    Check 'Leser: Brief des offenen Pakets wird nach dem Lauf weiter gelesen (Get-SprintPackage -Strict)' ($pk.BriefForm -and $pk.BriefSame -and $pk.Brief.start.commit)

    Write-Host 'Leser des Tagebuchs nach dem Neubeginn:'
    Check 'journal_check: keine Fund, auch kein Beleg ohne Zeile fuer die Belege des archivierten Sprints' (@((Test-Journal $box).Findings).Count -eq 0) "($(@((Test-Journal $box).Findings | ForEach-Object { "$($_.Kind) $($_.Name)" }) -join '; '))"
    Check 'Nachtragen schreibt nichts ins neue Tagebuch' (@(Add-JournalMissing $box).Count -eq 0)
    Remove-Item -LiteralPath (Join-Path $box '.claude\sprint\handover.md')
    $r = Run
    Check 'Wiederholung nach vollem Lauf: Exit 0, Massstab der Reihenfolge aus dem archivierten Tagebuch, nichts doppelt' ($r.Code -eq 0 -and $r.Text -notlike '*Reihenfolge nicht*' -and (Get-BoxText '.claude\sprint\handover.md') -notlike '*Reihenfolge nicht*' -and @(Get-Doubles $box).Count -eq 2 -and -not (Test-IsFile "$arch\tagebuch~2.md")) "(Exit $($r.Code): $($r.Text))"
    Remove-Item -LiteralPath (Join-Path $box '.claude\sprint\tagebuch.md'), (Join-Path $box '.claude\sprint\handover.md')
    $r = Run
    Check 'Abbruch nach dem Verschieben des Tagebuchs, vor dem neuen: Wiederholung legt das neue an' ($r.Code -eq 0 -and (Get-BoxText '.claude\sprint\tagebuch.md') -like '*| tagebuch-neu | Neubeginn nach s99;*' -and -not (Test-IsFile "$arch\tagebuch~2.md") -and (Get-BoxText '.claude\sprint\handover.md')) "(Exit $($r.Code): $($r.Text))"
    Check 'danach: Kette sauber, Leser finden die Belege weiter' (@((Test-Journal $box).Findings).Count -eq 0)

    Write-Host 'Abbruch mittendrin (Hindernis im Archiv-Ziel):'
    $null = New-Trial 'abbruch'
    New-Item -ItemType Directory -Force (Join-Path $box "$arch\plans\plan-b.md\hindernis") | Out-Null
    $r = Run
    $places = @(, @('.claude\sprint\tagebuch.md', "$arch\tagebuch.md")) + @($moved | ForEach-Object { , @((Get-Live $_), "$arch\$_") })
    $lost = @($places | Where-Object { -not (Test-IsFile $_[0]) -and -not (Test-IsFile $_[1]) })
    $both = @($places | Where-Object { (Test-IsFile $_[0]) -and (Test-IsFile $_[1]) })
    Check 'Lauf bricht ab (Exit 2), keine Uebergabe' ($r.Code -eq 2 -and -not (Get-BoxText '.claude\sprint\handover.md')) "(Exit $($r.Code): $($r.Text))"
    Check 'keine Datei an keinem Ort' ($lost.Count -eq 0) "($(@($lost | ForEach-Object { $_[0] }) -join ', '))"
    Check 'keine Datei an beiden Orten' ($both.Count -eq 0) "($(@($both | ForEach-Object { $_[0] }) -join ', '))"
    Check 'das Hindernis-Ziel liegt am alten Ort, die Quelle nicht verloren' ((Test-IsFile '.claude\plans\s99\plan-b.md') -and -not (Test-IsFile "$arch\plans\plan-b.md"))
    Remove-Item -LiteralPath (Join-Path $box "$arch\plans\plan-b.md") -Recurse -Force
    $r = Run
    Check 'Wiederholung ohne Hindernis vollendet: alles verschoben, Zaehlung wie beim vollen Lauf' ($r.Code -eq 0 -and @($moved | Where-Object { -not (Test-IsFile "$arch\$_") -or (Test-IsFile (Get-Live $_)) }).Count -eq 0 -and @(Get-Doubles $box).Count -eq 2) "(Exit $($r.Code): $($r.Text) / $(@(Get-Doubles $box) -join ' | '))"

    Write-Host 'Pruefung scheitert: nichts bewegt sich; anderes Laufwerk:'
    $null = New-Trial 'laufwerk'
    . (Join-Path $PSScriptRoot '..\lib\sprint_end_archive.ps1')
    function Get-SprintCloseVolume([string]$Path) { if ($Path -like '*sprint-archive*') { return 'Z:\' } return 'C:\' }
    $res = Invoke-SprintCloseArchive -MainRoot $box -Sprint 's99'
    $stay = @($moved | Where-Object { -not (Test-IsFile (Get-Live $_)) })
    Check 'Archiv auf anderem Laufwerk: Exit 2, Meldung, nichts verschoben, kein Tagebuch-Neubeginn' ($res.Code -eq 2 -and ($res.Lines -join "`n") -like '*Laufwerk*' -and $stay.Count -eq 0 -and (Get-BoxText '.claude\sprint\tagebuch.md') -like '*erfunden eins*' -and -not (Test-IsFile "$arch\tagebuch.md")) "($($res.Lines -join ' | '))"
    Remove-Item Function:\Get-SprintCloseVolume
    . (Join-Path $PSScriptRoot '..\lib\sprint_end_archive.ps1')

    Write-Host 'Von git verfolgte Datei bleibt liegen (sonst stuende der Ordner danach mit Loeschungen da):'
    $null = New-Trial 'git'
    Initialize-GitSandbox $box
    Invoke-SandboxGit @('add', '-f', '.claude/plans/s99/plan-a.md', '.claude/plans/s99/tief/notiz.md') $box
    Invoke-SandboxGit @('commit', '-q', '-m', 'erfunden') $box
    $r = Run
    $u = Get-BoxText '.claude\sprint\handover.md'
    $status = @(& git -C $box status --porcelain -- .claude/plans 2>$null)
    Check 'verfolgte Dateien liegen noch da, nicht im Archiv, git sieht keine Loeschung' ($r.Code -eq 0 -and (Test-IsFile '.claude\plans\s99\plan-a.md') -and (Test-IsFile '.claude\plans\s99\tief\notiz.md') -and -not (Test-IsFile "$arch\plans\plan-a.md") -and -not (Test-IsFile "$arch\plans\tief\notiz.md") -and @($status | Where-Object { $_ -match '^\s*D' }).Count -eq 0) "(Exit $($r.Code): $($r.Text) / $($status -join ' | '))"
    Check 'die nicht verfolgten Dateien sind verschoben' ((Test-IsFile "$arch\plans\plan-b.md") -and -not (Test-IsFile '.claude\plans\s99\plan-b.md') -and (Test-IsFile "$arch\plans\soll-liste.md"))
    Check 'Ausgabe und Uebergabe nennen die verfolgten Dateien' ($r.Text -match 'Bleibt liegen: \.claude/plans/s99/plan-a\.md \(git verfolgt' -and $u -match '(?m)^Bleibt liegen: \.claude/plans/s99/tief/notiz\.md \(git verfolgt') "($($r.Text))"

    Write-Host 'Neubeginn-Zeile scheitert nach dem Verschieben des Tagebuchs:'
    $null = New-Trial 'neubeginn'
    function Add-JournalLine { throw 'erfundener Schreibfehler' }
    $res = Invoke-SprintCloseArchive -MainRoot $box -Sprint 's99'
    $oneSpot = (Test-IsFile "$arch\tagebuch.md") -and -not (Test-IsFile '.claude\sprint\tagebuch.md')
    Remove-Item Function:\Add-JournalLine
    . (Join-Path $PSScriptRoot '..\lib\journal.ps1')
    $res2 = Invoke-SprintCloseArchive -MainRoot $box -Sprint 's99'
    Check 'Abbruch: Exit 2, Tagebuch nur im Archiv; Wiederholung legt das neue an und schreibt die Uebergabe' ($res.Code -eq 2 -and $oneSpot -and $res2.Code -eq 0 -and (Get-BoxText '.claude\sprint\tagebuch.md') -like '*| tagebuch-neu | Neubeginn nach s99;*' -and -not (Test-IsFile "$arch\tagebuch~2.md") -and (Get-BoxText '.claude\sprint\handover.md')) "($($res.Lines -join ' | ') // $($res2.Lines -join ' | '))"

    Write-Host 'git antwortet nicht, obwohl ein Repo da sein soll: nichts bewegt sich:'
    $null = New-Trial 'gitkaputt'
    New-Item -ItemType Directory -Force (Join-Path $box '.git') | Out-Null
    $r = Run
    $stay = @($moved | Where-Object { -not (Test-IsFile (Get-Live $_)) })
    Check 'Exit 2, Meldung, nichts verschoben, Tagebuch unveraendert' ($r.Code -eq 2 -and $r.Text -like '*ls-files scheiterte*' -and $stay.Count -eq 0 -and (Get-BoxText '.claude\sprint\tagebuch.md') -like '*erfunden eins*') "(Exit $($r.Code): $($r.Text))"

    Write-Host 'Gehaltene Tagebuch-Sperre:'
    $null = New-Trial 'sperre'
    $flag = Join-Path $box 'gehalten.flag'
    $job = Start-Job -ScriptBlock {
        param($Name, $Flag)
        $m = [System.Threading.Mutex]::new($false, $Name); $null = $m.WaitOne()
        [System.IO.File]::WriteAllText($Flag, 'x'); Start-Sleep -Seconds 3; $m.ReleaseMutex()
    } -ArgumentList (Get-SprintLockName (Get-JournalPath $box)), $flag
    for ($i = 0; $i -lt 100 -and -not (Test-Path $flag); $i++) { Start-Sleep -Milliseconds 100 }
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $r = Run
    Check 'der Lauf wartet auf die Sperre, danach Exit 0 und das neue Tagebuch hat eine saubere Kette' ((Test-Path $flag) -and $clock.Elapsed.TotalSeconds -ge 1.5 -and $r.Code -eq 0 -and @((Test-Journal $box).Findings).Count -eq 0) "(Exit $($r.Code), $([math]::Round($clock.Elapsed.TotalSeconds, 1)) s: $($r.Text))"
    Remove-Job $job -Force -ErrorAction SilentlyContinue
} finally {
    foreach ($b in $boxes) { Remove-Item -LiteralPath $b -Recurse -Force -ErrorAction SilentlyContinue }
}
if ($script:failed) { Write-Host "sprint_end_archive_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_end_archive_test: gruen' -ForegroundColor Green }
exit ([Math]::Min($script:failed, 255))
