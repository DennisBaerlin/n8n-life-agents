#Requires -Version 7.6
# sprint_end_archive_test.ps1 -- prueft Archiv und Uebergabe-Datei (scripts/dev/sprint_end_archive.ps1) an einem Wegwerf-Ordner
# mit erfundenem Stand, Tagebuch und Backlog: nichts wird ueberschrieben, verschoben oder geloescht. Ohne Netz und Docker.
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
    Check 'Stand, Tagebuch und Register sind trotzdem kopiert' ((Get-BoxText "$arch\leitung-stand.md") -ceq $stand -and (Get-BoxText "$arch\register.json"))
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
    Check 'Kopien gleich' ((Get-BoxText "$arch\leitung-stand.md") -ceq $stand -and (Get-BoxText "$arch\leitung-journal.md") -and (Get-BoxText "$arch\plans\plan-x.md") -ceq 'erfundener Plan' -and (Get-BoxText "$arch\register.json"))
    Check 'Quellen bleiben liegen' ((Get-BoxText '.claude\plans\leitung-stand.md') -ceq $stand -and (Get-BoxText '.claude\plans\s99\plan-x.md'))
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
    Check 'saubere Kette: Tagebuch im Archiv, Datei laeuft weiter' ($r.Code -eq 0 -and (Get-BoxText "$arch\tagebuch.md") -like '*erfunden zwei*' -and (Get-BoxText '.claude\sprint\tagebuch.md')) "(Exit $($r.Code): $($r.Text))"
    $diary = Get-BoxText '.claude\sprint\tagebuch.md'
    Set-BoxFile '.claude\sprint\tagebuch.md' ($diary -replace 'erfunden eins', 'geaendert')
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
    $funde = Get-Part (Get-BoxText '.claude\sprint\handover.md') '## Offene Funde'
    Check 'kein Fund ausser dem Rest: Offene Funde sagt (keine)' ($r.Code -eq 0 -and $funde.Trim() -ceq '(keine)') "(Exit $($r.Code): $funde)"

    Write-Host 'Fehlendes ist nie gruen:'
    Remove-Item -LiteralPath (Join-Path $box '.local\BACKLOG.md')
    $r = Run
    $u = Get-BoxText '.claude\sprint\handover.md'
    Check 'ohne Backlog: Exit 2, Rest und Funde sagen es' ($r.Code -eq 2 -and (Get-Part $u $restHead) -like '*Backlog nicht lesbar*' -and (Get-Part $u '## Offene Funde') -like '*Backlog nicht lesbar*') "(Exit $($r.Code): $($r.Text))"
    Remove-Item -LiteralPath (Join-Path $box '.claude\sprint\tagebuch.md'), (Join-Path $box '.claude\plans\leitung-journal.md')
    $r = Run @('-Sprint', 's97')
    Check 'weder neues noch altes Tagebuch: Exit 2, kein Archiv' ($r.Code -eq 2 -and -not (Test-Path (Join-Path $box '.local\sprint-archive\s97'))) "(Exit $($r.Code): $($r.Text))"
    Remove-Item -LiteralPath (Join-Path $box '.claude\plans\leitung-stand.md')
    $r = Run @('-Sprint', 's96')
    Check 'ohne Stand: Exit 2' ($r.Code -eq 2) "(Exit $($r.Code): $($r.Text))"
} finally {
    Remove-Item -LiteralPath $box -Recurse -Force -ErrorAction SilentlyContinue
}
if ($script:failed) { Write-Host "sprint_end_archive_test: $($script:failed) rot" -ForegroundColor Red } else { Write-Host 'sprint_end_archive_test: gruen' -ForegroundColor Green }
exit ([Math]::Min($script:failed, 255))
