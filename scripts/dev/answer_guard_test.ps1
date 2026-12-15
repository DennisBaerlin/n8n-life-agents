#Requires -Version 7.6
# answer_guard_test.ps1 -- Antwort-Regeln der Leit-Session (scripts/lib/answer_guard.ps1, Hook scripts/dev/answer_guard.ps1):
# Owner-Befehl ohne eigenen einzeiligen powershell-Block und Vorschau ohne Oeffnen im selben Zug halten an; mit Block bzw.
# Artifact/SendUserFile, ohne Befehl und mit Oeffnen in einem frueheren Zug (Gegenprobe) nicht. Regel 3: Warten angekuendigt oder
# GitHub-Lauf aktiv (Attrappe) ohne lebende Hintergrund-Aufgabe der Session haelt an; mit lebender, auch aus frueherem Zug, nicht;
# erledigte (Notification, TaskStop, abgelaufener Wecker) zaehlt nicht mehr; ein asynchron gestarteter Agent zaehlt auch ohne Flag.
# Regel 4: echter Punkt unter "Wartet auf dich" ohne Karte/PushNotification im Zug haelt an, "nichts" nicht. Regel 5:
# `lifeagents update` als Owner-Block oder unter "Wartet auf dich" haelt an, ein Bericht ueber eigenes Ausfuehren nicht. Regel 6:
# Owner-Befehl, Fenster oder Verweis auf einen Befehl ohne Block im Schlusstext haelt an, auch in der Korrekturrunde (hoechstens zweimal).
# Erfundene Protokolle, kein Netz.
# Usage: .\scripts\dev\answer_guard_test.ps1    Exit-Code = Anzahl Fehlschlaege.
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
. (Join-Path $PSScriptRoot '..\lib\answer_guard.ps1')
$script:fails = 0; $script:passes = 0
function Assert([string]$Name, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:passes++; Write-Host "  [PASS] $Name" -ForegroundColor Green }
    else { $script:fails++; Write-Host "  [FAIL] $Name $Detail" -ForegroundColor Red }
}
function Bad([string]$Text, [object[]]$Tools = @()) { return @(Test-AnswerRules $Text $Tools) }
$f = '```'

Write-Host '(1) Owner-Befehl'
$cmd = "& 'C:\r\scripts\grant_owner_window.ps1'"
Assert 'Befehl nur im Text: angehalten' ((Bad "Bitte oeffne das Fenster mit $cmd im Terminal.").Count -eq 1)
Assert 'Befehl nur inline: angehalten' ((Bad "Bitte ``$cmd`` ausfuehren.").Count -ge 1)
Assert 'Befehl im eigenen powershell-Block: frei' ((Bad "Bitte oeffne das Fenster:`n`n${f}powershell`n$cmd`n$f").Count -eq 0)  # ps-edition: muster
Assert 'Block mit zwei Befehlen zaehlt nicht' ((Bad "Bitte:`n`n${f}powershell`n$cmd`n.\scripts\set_no_push.ps1 -Off`n$f").Count -ge 1)  # ps-edition: muster
Assert 'Block in anderer Sprache zaehlt nicht' ((Bad "Bitte:`n`n${f}bash`n$cmd`n$f").Count -ge 1)
Assert 'Push-Sperre aufheben ohne Block: angehalten' ((Bad 'Dann set_no_push -Off im Terminal.').Count -eq 1)
Assert 'lifeagents-Befehl ohne Block: angehalten' ((Bad 'Auf dem Server lifeagents update starten.').Count -eq 1)
Assert 'zwei Befehle, einer ohne Block: einer gemeldet' ((Bad "Erst:`n`n${f}powershell`n$cmd`n$f`n`nDann lifeagents update.").Count -eq 1)  # ps-edition: muster
Assert 'ohne Befehl: frei' ((Bad 'Alles erledigt, die Tests sind gruen.').Count -eq 0)
$rel = '.\scripts\check_ci_status.ps1'
Assert 'relativer Pfad im Block: angehalten' (@(Bad "Bitte:`n`n${f}powershell`n$rel`n$f" | Where-Object { $_ -match 'relativem Pfad' }).Count -eq 1)  # ps-edition: muster
Assert 'voller Pfad im Block: frei' ((Bad "Bitte:`n`n${f}powershell`n& 'C:\r\scripts\check_ci_status.ps1'`n$f").Count -eq 0)  # ps-edition: muster
Assert 'voller Pfad nur im Text: angehalten' ((Bad "Bitte & 'C:\r\scripts\check_ci_status.ps1' starten.").Count -eq 1)

Write-Host '(6) Der Play-Knopf steht im Schlusstext'
function Bad6([string]$Answer, [string]$AllText = $Answer) { return @(Test-AnswerRules $Answer @(@{ Name = 'PushNotification'; Action = '' }) @() { $false } '' (Get-Date) $AllText | Where-Object { $_ -match 'Schlusstext' }) }
$blk = "${f}powershell`n$cmd`n$f"  # ps-edition: muster
Assert 'Block vor dem letzten Werkzeug, Schluss ohne Block: angehalten' ((Bad6 'Die Messungen kommen von selbst.' "Bitte:`n`n$blk`nDie Messungen kommen von selbst.").Count -eq 1)
Assert 'Block in Zwischentext und Schlusstext: frei' ((Bad6 "Bitte:`n`n$blk").Count -eq 0)
Assert 'Befehl nur erwaehnt im Zwischentext (kein Block): frei' ((Bad6 'Fertig.' "Ich lese $cmd nach.`nFertig.").Count -eq 0)
Assert 'Wartet auf Owner-Fenster ohne Block: angehalten' ((Bad6 'Wartet auf dich: Owner-Fenster fuer den Nachlauf oeffnen.').Count -eq 1)
Assert 'Wartet auf Owner-Fenster mit Block: frei' ((Bad6 "$blk`n`nWartet auf dich: Owner-Fenster fuer den Nachlauf oeffnen.").Count -eq 0)
Assert 'fremder Block ersetzt den Fenster-Block nicht' ((Bad6 "${f}powershell`n& 'C:\r\scripts\check_ci_status.ps1'`n$f`n`nWartet auf dich: Owner-Fenster oeffnen").Count -eq 1)  # ps-edition: muster
Assert 'Wartet auf App-Fenster ohne Block: angehalten' ((Bad6 'Wartet auf dich: App-Fenster oeffnen').Count -eq 1)
Assert 'Wartet auf dich: Befehl starten, ohne Block: angehalten' ((Bad6 'Wartet auf dich: den Befehl am Rechner starten').Count -eq 1)
Assert 'Verweis auf frueheren Befehl ohne Block: angehalten' ((Bad6 'Der Befehl steht in der Nachricht darueber.').Count -eq 1)
Assert 'Verweis von eben ohne Block: angehalten' ((Bad6 'Es gilt weiter der Befehl von eben.').Count -eq 1)
Assert 'Befehl von eben, Block dabei: frei' ((Bad6 "Es gilt der Befehl von eben:`n`n$blk").Count -eq 0)
Assert 'Fenster nur im Bericht, nichts offen: frei' ((Bad6 "Das Owner-Fenster laeuft von selbst ab.`nWartet auf dich: nichts").Count -eq 0)
Assert 'Karte offen, kein Fenster: frei' ((Bad6 'Wartet auf dich: die Karte beantworten').Count -eq 0)

Write-Host '(7) Satz zum Tippen als Feld zum Kopieren'
function Bad7([string]$Answer) { return @(Test-AnswerRules $Answer @(@{ Name = 'PushNotification'; Action = '' }) @() { $false } '' (Get-Date) $Answer | Where-Object { $_ -match 'Feld zum Kopieren' }) }
$satz = 'Starte die Session fuer die Bank-Buchstaben'
# Die beiden Faelle vom 03./04.12.: Satz nur als Inline-Code, Satz nur "oben".
Assert 'Satz nur als Inline-Code: angehalten' ((Bad7 "Wartet auf dich: den Satz ``$satz`` in den Leitungs-Chat tippen, damit die Session startet.").Count -eq 1)
Assert 'Satz nur "oben" erwaehnt: angehalten' ((Bad7 'Wartet auf dich: den Satz oben in den Leitungs-Chat tippen.').Count -eq 1)
Assert 'Satz im text-Block: frei' ((Bad7 "${f}text`n$satz`n$f`n`nWartet auf dich: den Satz ``$satz`` in den Leitungs-Chat tippen.").Count -eq 0)
Assert 'Satz im Block ohne Sprache: frei' ((Bad7 "${f}`n$satz`n$f`n`nWartet auf dich: den Satz oben tippen.").Count -eq 0)
Assert 'anderer Satz im Block: angehalten' ((Bad7 "${f}text`nStarte etwas anderes`n$f`n`nWartet auf dich: den Satz ``$satz`` tippen.").Count -eq 1)
Assert 'Zitat in Anfuehrungszeichen mit tippen, ohne Block: angehalten' ((Bad7 ('Wartet auf dich: „' + $satz + '“ eintippen.')).Count -eq 1)
Assert 'Start-Text im Feld weiter oben, ohne Block: angehalten' ((Bad7 'Wartet auf dich: die Prozess-Session starten (Text im Feld weiter oben).').Count -eq 1)
Assert 'powershell-Block zaehlt nicht als Text-Feld' ((Bad7 "$blk`n`nWartet auf dich: den Satz oben tippen.").Count -eq 1)
Assert 'Zaun eines powershell-Blocks oeffnet keinen Text-Block' ((Bad7 "$blk`nZwischentext`n${f}text`n$satz`n$f`n`nWartet auf dich: den Satz ``$satz`` tippen.").Count -eq 0)
Assert 'ein Wort schreiben ("gesehen"): frei' ((Bad7 'Wartet auf dich: Beide Vorschauen ansehen und „gesehen“ schreiben.').Count -eq 0)
Assert 'Karte beantworten: frei' ((Bad7 'Wartet auf dich: die Karte beantworten').Count -eq 0)
Assert 'Satz nur im Bericht, nichts offen: frei' ((Bad7 "Der Satz stand im Feld.`nWartet auf dich: nichts").Count -eq 0)
Assert 'ein Wort tippen („start“): frei' ((Bad7 ('Wartet auf dich: „start“ tippen, dann laufen die Pakete los.')).Count -eq 0)
Assert 'Satz und Verb in verschiedenen Punkten: frei' ((Bad7 "Wartet auf dich:`n- zwei Zeilen eintragen, dann „fertig“ schreiben`n- Push mit dem Beispiel-Satz: Sag „pushen“").Count -eq 0)
Assert 'Zitat und tippen in verschiedenen Punkten: frei' ((Bad7 ('Wartet auf dich:' + "`n" + '- „start“ tippen, dann laufen die Pakete los' + "`n" + '- Probe-Bot testen, „Lernen aus Beispielen“ fehlt dort noch')).Count -eq 0)
Assert 'Knopf antippen (Zitat): frei' ((Bad7 'Wartet auf dich: in der App auf `Freigeben` tippen.').Count -eq 0)
Assert 'Satz abnehmen statt tippen: frei' ((Bad7 'Wartet auf dich: Satz 4 der Charta abnehmen').Count -eq 0)
Assert 'Satz schreiben ohne Zitat, ohne Block: angehalten' ((Bad7 'Wartet auf dich: den Satz oben in die neue Session schreiben.').Count -eq 1)
Assert 'eingerueckter text-Block in einer Liste: frei' ((Bad7 "1. Start-Text:`n   ${f}text`n   $satz`n   $f`n`nWartet auf dich: den Satz ``$satz`` tippen.").Count -eq 0)

Write-Host '(1b) Kein Befehl in Karte oder Handy-Nachricht'
Assert 'Befehl in Kartentext: angehalten' (@(Test-NotifyText "Ist das Fenster offen (Befehl: $cmd)?").Count -eq 1)
Assert 'relativer Befehl in Push: angehalten' (@(Test-NotifyText "Bitte $rel am PC starten").Count -eq 1)
Assert 'Karte ohne Befehl: frei' (@(Test-NotifyText 'Fenster offen? Befehl im Chat zum Anklicken.').Count -eq 0)
$hook = Join-Path $PSScriptRoot 'notify_command_guard.ps1'
$jsonBad = (@{ tool_name = 'PushNotification'; tool_input = @{ message = "Bitte $cmd starten" } } | ConvertTo-Json -Compress -Depth 5)
$jsonOk = (@{ tool_name = 'AskUserQuestion'; tool_input = @{ questions = @(@{ question = 'Fenster offen?'; options = @(@{ label = 'Ja'; description = 'Befehl im Chat zum Anklicken' }) }) } } | ConvertTo-Json -Compress -Depth 6)
$outBad = & pwsh -NoProfile -ExecutionPolicy Bypass -File $hook -Json $jsonBad
$outOk = & pwsh -NoProfile -ExecutionPolicy Bypass -File $hook -Json $jsonOk
Assert 'Hook lehnt Push mit Befehl ab' ([string]$outBad -match '"permissionDecision":"deny"')
Assert 'Hook still bei Karte ohne Befehl' (-not [string]$outOk)

Write-Host '(5) Live-Update macht die Leitung selbst'
$push = @(@{ Name = 'PushNotification'; Action = '' })
Assert 'lifeagents update als Owner-Block: angehalten' (@(Bad "Am Server:`n`n${f}powershell`nlifeagents update`n$f" $push | Where-Object { $_ -match 'macht die Leitung selbst' }).Count -eq 1)  # ps-edition: muster
Assert 'Update unter Wartet auf dich: angehalten' (@(Bad "Release ist raus.`nWartet auf dich: lifeagents update auf deinem System starten" $push | Where-Object { $_ -match 'macht die Leitung selbst' }).Count -eq 1)
Assert 'Bericht ueber eigenes Live-Update: frei' (@(Bad 'Ich habe live_update.ps1 -Tag v0.52.0 gestartet, es fuehrt lifeagents update auf dem Server aus.' | Where-Object { $_ -match 'macht die Leitung selbst' }).Count -eq 0)
Assert 'Wartet auf dich ohne Update: frei' (@(Bad 'Wartet auf dich: die Karte beantworten' $push | Where-Object { $_ -match 'macht die Leitung selbst' }).Count -eq 0)

Write-Host '(2) Vorschau'
$link = 'Vorschau: https://claude.ai/code/artifact/abc'
Assert 'Link ohne Oeffnen: angehalten' ((Bad $link).Count -eq 1)
Assert 'mit Artifact open: frei' ((Bad $link @(@{ Name = 'Artifact'; Action = 'open' })).Count -eq 0)
Assert 'mit Artifact publish: frei' ((Bad $link @(@{ Name = 'Artifact'; Action = '' })).Count -eq 0)
Assert 'mit SendUserFile: frei' ((Bad 'Datei vorher_nachher.png anbei' @(@{ Name = 'SendUserFile'; Action = '' })).Count -eq 0)
Assert 'Artifact list zaehlt nicht' ((Bad $link @(@{ Name = 'Artifact'; Action = 'list' })).Count -eq 1)
Assert 'vorschau.html ohne Oeffnen: angehalten' ((Bad 'Siehe vorschau.html im Ordner.').Count -eq 1)

Write-Host '(3) Warten ankuendigen (Regel 3 A)'
# Als Wache zaehlt nur eine begrenzte (Regel 3): hier check_ci_status.ps1 -Wait, dessen Frist das Skript auf eigener Uhr durchsetzt.
$live1 = @(@{ Id = 'toolu_x'; Name = 'PowerShell'; TaskIds = @('bx1'); Command = '.\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234' })
# Push im Zug, damit Regel 4 die Owner-Listen dieser Faelle nicht mitbewertet.
function Wait3([string]$Text, [object[]]$Live = @()) { return @(Test-AnswerRules $Text @(@{ Name = 'PushNotification'; Action = '' }) $Live { $false }) }
foreach ($w in @('Ich warte auf den GitHub-Lauf.', 'Der Lauf läuft noch.', 'Der Test laeuft gerade im Hintergrund.', 'Das läuft jetzt auf GitHub.',
        'Sobald der Lauf grün ist, merge ich.', 'Sobald alles durch ist, geht es weiter.', 'Ich melde mich, wenn der Lauf durch ist.',
        'Ich melde mich sobald es steht.', 'Wir warten bis die Pakete fertig sind.', 'Jetzt warte ich noch auf das Ergebnis.')) {
    Assert "Warten angekuendigt ohne Wache: angehalten ($w)" ((Wait3 $w).Count -eq 1)
}
Assert 'Meldung nennt check_ci_status, watch_bounded, ScheduleWakeup und run_in_background' (($m3 = [string](Wait3 'Ich warte auf den Lauf.')) -match 'check_ci_status\.ps1 -Wait' -and $m3 -match 'run_in_background' -and $m3 -match 'watch_bounded\.ps1' -and $m3 -match 'ScheduleWakeup')
foreach ($n in @('Wartet auf dich: nichts', "Alles fertig.`nWartet auf dich: nichts", "Wartet auf dich: Fenster oeffnen, sobald du fertig bist`nDanach alles gruen.",
        'Beide Pakete warten auf dich.', 'Alles erledigt, die Tests sind grün.', 'Der Hook läuft in der Leitung.', 'Sobald du das Fenster öffnest, starte ich.',
        'Der Lauf war grün, ich merge jetzt.', 'Wartet auf dich: die Freigabe')) {
    Assert "kein Warten / Owner-Liste: frei ($n)" ((Wait3 $n).Count -eq 0)
}
Assert 'Owner-Liste und eigenes Warten: angehalten' ((Wait3 "Wartet auf dich: nichts`nIch warte auf den Lauf.").Count -eq 1)
Assert 'Warten mit lebender Wache: frei' ((Wait3 'Ich warte auf den GitHub-Lauf.' $live1).Count -eq 0)

Write-Host '(3b) GitHub-Lauf aktiv (Regel 3 B, Attrappe statt Netz)'
$script:ciCalls = 0
$ciYes = { $script:ciCalls++; $true }
$ciNo = { $script:ciCalls++; $false }
Assert 'Lauf aktiv, Text ohne Warten, keine Wache: angehalten' (@(Test-AnswerRules 'Alles erledigt.' @() @() $ciYes).Count -eq 1)
Assert 'Lauf aktiv mit lebender Wache: frei' (@(Test-AnswerRules 'Alles erledigt.' @() $live1 $ciYes).Count -eq 0)
Assert 'kein Lauf aktiv: frei' (@(Test-AnswerRules 'Alles erledigt.' @() @() $ciNo).Count -eq 0)
$script:ciCalls = 0
[void](Test-AnswerRules 'Ich warte auf den Lauf.' @() @() $ciYes)
[void](Test-AnswerRules 'Alles erledigt.' @() $live1 $ciYes)
Assert 'GitHub wird nur gefragt, wenn Text und Wache nichts entscheiden' ($script:ciCalls -eq 0)
Assert 'ohne Attrappe und Wache: frei (Standard fragt nicht)' (@(Test-AnswerRules 'Alles erledigt.' @()).Count -eq 0)

Write-Host '(3c) Owner wird gebraucht (Regel 4)'
$card = @(@{ Name = 'AskUserQuestion'; Action = '' }); $push = @(@{ Name = 'PushNotification'; Action = '' })
foreach ($a in @("Fertig.`nWartet auf dich: die Freigabe fuer Paket 2", "**Wartet auf dich:** Abnahme der Texte", "Wartet auf dich:`n- Vorschau ansehen`n- Freigabe geben",
        "Wartet auf dich: 1 Frage (siehe oben)")) {
    Assert "echter Punkt ohne Karte/Push: angehalten ($a)" ((Bad $a).Count -eq 1)
    Assert "echter Punkt mit Karte: frei ($a)" ((Bad $a $card).Count -eq 0)
    Assert "echter Punkt mit PushNotification: frei ($a)" ((Bad $a $push).Count -eq 0)
}
foreach ($n in @('Wartet auf dich: nichts', '**Wartet auf dich:** nichts.', 'Wartet auf dich: keine', 'Wartet auf dich: -', "Wartet auf dich:`n`nAlles gruen.", 'Alles erledigt.')) {
    Assert "nichts fuer den Owner: frei ($n)" ((Bad $n).Count -eq 0)
}
Assert 'Meldung nennt den Punkt und den Weg' (([string](Bad 'Wartet auf dich: die Freigabe')) -match "'die Freigabe'" -and ([string](Bad 'Wartet auf dich: die Freigabe')) -match 'PushNotification')
Assert 'Karte aus frueherem Zug zaehlt nicht' ((Bad "Wartet auf dich: die Freigabe" @(@{ Name = 'Bash'; Action = '' })).Count -eq 1)

Write-Host '(3d) Gemeldeter Punkt wird gemerkt (Regel 4, Merker je Session)'
$memo = Join-Path ([System.IO.Path]::GetTempPath()) ('agm_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
$t0 = [datetime]::Parse('2030-01-15T10:00:00Z', [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::RoundtripKind)
function Mem([string]$Text, [object[]]$Tools = @(), [int]$Min = 0) { return @(Test-AnswerRules $Text $Tools @() { $false } $memo $t0.AddMinutes($Min)) }
$item = 'Wartet auf dich: die Freigabe fuer Paket 2'
Assert 'erster Punkt ohne Meldung, kein Merker: angehalten' ((Mem $item).Count -eq 1 -and -not (Test-Path $memo))
Assert 'erster Punkt mit Push: frei, Merker geschrieben' ((Mem $item $push).Count -eq 0 -and (Test-Path $memo))
Assert 'derselbe Punkt im Folgezug ohne Meldung: frei' ((Mem $item @() 30).Count -eq 0)
Assert 'derselbe Punkt, andere Schreibweise (fett, Gross/Klein, Leerraum): frei' ((Mem "**Wartet auf dich:**  Die Freigabe fuer   PAKET 2." @() 31).Count -eq 0)
Assert 'Punkt in einer Liste mit gleichem Wortlaut: frei' ((Mem "Wartet auf dich:`n- die Freigabe fuer Paket 2" @() 32).Count -eq 0)
Assert 'geaenderter Punkt ohne Meldung: angehalten' ((Mem 'Wartet auf dich: die Freigabe fuer Paket 3' @() 33).Count -eq 1)
Assert 'zusaetzlicher Punkt ohne Meldung: angehalten' ((Mem "Wartet auf dich:`n- die Freigabe fuer Paket 2`n- Vorschau ansehen" @() 34).Count -eq 1)
Assert 'nach 119 Minuten noch frei' ((Mem $item @() 119).Count -eq 0)
Assert 'nach 121 Minuten wieder angehalten (Zeit zaehlt ab der Meldung)' ((Mem $item @() 121).Count -eq 1)
Assert 'Meldung nach Ablauf erneuert den Merker' ((Mem $item $push 121).Count -eq 0 -and (Mem $item @() 200).Count -eq 0 -and (Mem $item @() 242).Count -eq 1)
Assert 'Merker aus der Zukunft (Uhr zurueck): angehalten' ((Mem $item @() -5).Count -eq 1)
[void](Mem $item $push 0)
Assert 'Punkt wird "nichts": frei und Merker weg' ((Mem 'Wartet auf dich: nichts' @() 10).Count -eq 0 -and -not (Test-Path $memo))
Assert 'derselbe Punkt kommt zurueck: neu, angehalten' ((Mem $item @() 20).Count -eq 1)
[void](Mem $item $push 0)
Assert 'Antwort ohne Owner-Liste laesst den Merker stehen' ((Mem 'Alles erledigt.' @() 10).Count -eq 0 -and (Mem $item @() 20).Count -eq 0)
$wmsg = Mem "Ich warte auf den Lauf.`n$item" @() 20
Assert 'andere Regeln bleiben: Warten ohne Wache trotz Merker angehalten' ($wmsg.Count -eq 1 -and [string]$wmsg -match 'begrenzte Wache')
Assert 'andere Regeln bleiben: Owner-Befehl ohne Block trotz Merker angehalten' ((Mem "Bitte $cmd starten.`n$item" @() 20).Count -eq 1)
[System.IO.File]::WriteAllText($memo, 'kein json {{', [System.Text.UTF8Encoding]::new($false))
Assert 'kaputter Merker (kein JSON): streng, angehalten' ((Mem $item @() 10).Count -eq 1)
[System.IO.File]::WriteAllText($memo, '{"key":"die freigabe fuer paket 2","at":"gestern"}', [System.Text.UTF8Encoding]::new($false))
Assert 'kaputter Merker (Zeit kein Zahlenwert): streng' ((Mem $item @() 10).Count -eq 1)
[System.IO.File]::WriteAllText($memo, '{"key":7,"at":' + ([DateTimeOffset]$t0).ToUnixTimeSeconds() + '}', [System.Text.UTF8Encoding]::new($false))
Assert 'kaputter Merker (Schluessel kein Text): streng' ((Mem $item @() 10).Count -eq 1)
Remove-Item $memo -ErrorAction SilentlyContinue
Assert 'fehlender Merker: streng' ((Mem $item @() 10).Count -eq 1)
Assert 'ohne Merker-Pfad (Standard): streng, nichts geschrieben' (@(Test-AnswerRules $item $push @() { $false }).Count -eq 0 -and @(Test-AnswerRules $item @()).Count -eq 1 -and -not (Test-Path $memo))
Assert 'unbeschreibbarer Merker-Pfad: Meldung zaehlt, naechster Zug streng' (@(Test-AnswerRules $item $push @() { $false } (Join-Path $memo 'x\y.json') $t0).Count -eq 0 -and @(Test-AnswerRules $item @() @() { $false } (Join-Path $memo 'x\y.json') $t0).Count -eq 1)

Write-Host '(4) Lebende Hintergrund-Aufgaben aus dem Protokoll'
function J($o) { return ($o | ConvertTo-Json -Depth 8 -Compress) }
# Standard-Zeitstempel: vor 3 Minuten (eine begrenzte Wache gilt hoechstens 17 Minuten nach dem Start, Get-LiveBackgroundTasks liest die echte Uhr).
$script:NowTs = (Get-Date).ToUniversalTime().AddMinutes(-3).ToString('yyyy-MM-ddTHH:mm:ss.fffZ')
function ToolUse([string]$Id, [string]$Name, [hashtable]$In, [string]$Ts = $script:NowTs, [bool]$Side = $false) {
    return J @{ type = 'assistant'; isSidechain = $Side; timestamp = $Ts; message = @{ content = @(@{ type = 'tool_use'; id = $Id; name = $Name; input = $In }) } }
}
function ToolRes([string]$Id, [string]$Text, [hashtable]$Meta = $null) {
    $e = @{ type = 'user'; message = @{ content = @(@{ type = 'tool_result'; tool_use_id = $Id; content = $Text }) } }
    if ($Meta) { $e.toolUseResult = $Meta }
    return J $e
}
function Notify([string]$Id, [string]$TaskId, [string]$Status) {
    return J @{ type = 'user'; message = @{ role = 'user'; content = "<task-notification>`n<task-id>$TaskId</task-id>`n<tool-use-id>$Id</tool-use-id>`n<status>$Status</status>`n<summary>fertig</summary>`n</task-notification>" } }
}
function Live([string[]]$L, [datetime]$Now = (Get-Date)) { return ,@(Get-LiveBackgroundTasks $L $Now) }
$bgPs = ToolUse 'toolu_a' 'PowerShell' @{ command = '.\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234'; run_in_background = $true }
$bgRes = ToolRes 'toolu_a' 'Command running in background with ID: bx1. Output is being written to: c:\x.output' @{ backgroundTaskId = 'bx1' }
$fg = ToolUse 'toolu_f' 'Bash' @{ command = 'x'; run_in_background = $false }
Assert 'Start mit run_in_background: lebt' ((Live @($bgPs, $bgRes)).Count -eq 1)
Assert 'run_in_background false: keine Aufgabe' ((Live @($fg)).Count -eq 0)
Assert 'Start im Unter-Agent zaehlt nicht' ((Live @((ToolUse 'toolu_s' 'Bash' @{ run_in_background = $true } '2026-11-30T10:00:00.000Z' $true))).Count -eq 0)
Assert 'Notification completed (tool-use-id): erledigt' ((Live @($bgPs, $bgRes, (Notify 'toolu_a' 'bx1' 'completed'))).Count -eq 0)
Assert 'Notification failed: erledigt' ((Live @($bgPs, $bgRes, (Notify 'toolu_a' 'bx1' 'failed'))).Count -eq 0)
Assert 'Notification killed: erledigt' ((Live @($bgPs, $bgRes, (Notify 'toolu_a' 'bx1' 'killed'))).Count -eq 0)
Assert 'Notification nur mit task-id: erledigt' ((Live @($bgPs, $bgRes, (Notify 'toolu_zzz' 'bx1' 'completed'))).Count -eq 0)
Assert 'Notification running: lebt weiter' ((Live @($bgPs, $bgRes, (Notify 'toolu_a' 'bx1' 'running'))).Count -eq 1)
Assert 'Notification einer anderen Aufgabe: lebt weiter' ((Live @($bgPs, $bgRes, (Notify 'toolu_other' 'bq9' 'completed'))).Count -eq 1)
$quoted = J @{ type = 'user'; message = @{ content = 'Bitte lies <task-notification><tool-use-id>toolu_a</tool-use-id><status>completed</status> nach' } }
Assert 'zitierte Notification mitten im Text zaehlt nicht' ((Live @($bgPs, $bgRes, $quoted)).Count -eq 1)
$stop = ToolUse 'toolu_t' 'TaskStop' @{ task_id = 'bx1' }
Assert 'TaskStop mit task_id des Starts: erledigt' ((Live @($bgPs, $bgRes, $stop)).Count -eq 0)
Assert 'TaskStop einer anderen Aufgabe: lebt weiter' ((Live @($bgPs, $bgRes, (ToolUse 'toolu_t' 'TaskStop' @{ task_id = 'bq9' }))).Count -eq 1)
$agent = ToolUse 'toolu_g' 'Agent' @{ prompt = 'x'; run_in_background = $true }
$agentRes = ToolRes 'toolu_g' "Async agent launched successfully.`nagentId: ag77 (internal ID)" @{ isAsync = $true; agentId = 'ag77' }
Assert 'Agent im Hintergrund: lebt, TaskStop ueber agentId beendet' ((Live @($agent, $agentRes)).Count -eq 1 -and (Live @($agent, $agentRes, (ToolUse 'toolu_t' 'TaskStop' @{ task_id = 'ag77' }))).Count -eq 0)
$agentNf = ToolUse 'toolu_h' 'Agent' @{ prompt = 'x' }
$agentNfRes = ToolRes 'toolu_h' "Async agent launched successfully.`nagentId: ag88 (internal ID)" @{ isAsync = $true; agentId = 'ag88' }
Assert 'Agent ohne Flag, asynchron gestartet: lebt' ((Live @($agentNf, $agentNfRes)).Count -eq 1)
Assert 'Agent ohne Flag per Notification erledigt' ((Live @($agentNf, $agentNfRes, (Notify 'toolu_h' 'ag88' 'completed'))).Count -eq 0)
Assert 'Agent ohne Flag, Ergebnis direkt da: keine Aufgabe' ((Live @($agentNf, (ToolRes 'toolu_h' 'Bericht: alles gruen.'))).Count -eq 0)
Assert 'Agent im Unter-Agent zaehlt nicht' ((Live @((ToolUse 'toolu_s2' 'Agent' @{ prompt = 'x' } '2026-11-30T10:00:00.000Z' $true))).Count -eq 0)
Assert 'Monitor ohne Flag: lebt' ((Live @((ToolUse 'toolu_m' 'Monitor' @{ command = 'x' }))).Count -eq 1)
Assert 'Monitor per Notification erledigt' ((Live @((ToolUse 'toolu_m' 'Monitor' @{ command = 'x' }), (Notify 'toolu_m' 'bm1' 'completed'))).Count -eq 0)
$nBody = "<task-notification>`n<task-id>bx1</task-id>`n<tool-use-id>toolu_a</tool-use-id>`n<status>completed</status>`n</task-notification>"
$nQueue = J @{ type = 'queue-operation'; operation = 'enqueue'; content = $nBody }
$nAttach = J @{ type = 'attachment'; attachment = @{ type = 'queued_command'; prompt = $nBody } }
Assert 'Notification als queue-operation: erledigt' ((Live @($bgPs, $bgRes, $nQueue)).Count -eq 0)
Assert 'Notification als queued_command-Anhang: erledigt' ((Live @($bgPs, $bgRes, $nAttach)).Count -eq 0)
$wake = ToolUse 'toolu_w' 'ScheduleWakeup' @{ delaySeconds = 600; prompt = 'x' } '2026-11-30T10:00:00.000Z'
$utc = [System.Globalization.DateTimeStyles]::RoundtripKind
Assert 'ScheduleWakeup vor Ablauf: lebt' ((Live @($wake) ([datetime]::Parse('2026-11-30T10:05:00Z', [cultureinfo]::InvariantCulture, $utc))).Count -eq 1)
Assert 'ScheduleWakeup nach Ablauf: erledigt' ((Live @($wake) ([datetime]::Parse('2026-11-30T10:20:00Z', [cultureinfo]::InvariantCulture, $utc))).Count -eq 0)

Write-Host '(4a) Ende laut Ausgabedatei der Aufgabe (die App schreibt die Meldung verspaetet ins Protokoll)'
$taskDir = Join-Path ([System.IO.Path]::GetTempPath()) ('ag_tasks_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Force $taskDir | Out-Null
try {
    $head = "Wache: hoechstens 12 min auf eigener Uhr`n"
    function OutFile([string]$Name, [string]$Text) { $p = Join-Path $taskDir $Name; [System.IO.File]::WriteAllText($p, $Text, [System.Text.UTF8Encoding]::new($false)); return $p }
    function ResOut([string]$TaskId, [string]$Path) { return ToolRes 'toolu_a' "Command running in background with ID: $TaskId. Output is being written to: $Path" @{ backgroundTaskId = $TaskId; backgroundOutputPath = $Path } }
    function LiveOut([string]$TaskId, [string]$Path) { return (Live @($bgPs, (ResOut $TaskId $Path))).Count }
    Assert 'Ende "[exited with code 0]" ohne Meldung im Protokoll: erledigt' ((LiveOut 'bx1' (OutFile 'bx1.output' "$head`n[exited with code 0]`n")) -eq 0)
    Assert 'Ende "[exited with code 3]" (Frist erreicht): erledigt' ((LiveOut 'bx2' (OutFile 'bx2.output' "$head`n[exited with code 3]")) -eq 0)
    Assert 'Ende "[killed]" (TaskStop): erledigt' ((LiveOut 'bx3' (OutFile 'bx3.output' "$head`n[killed]`n")) -eq 0)
    Assert 'Ausgabe ohne Ende-Zeile: lebt' ((LiveOut 'bx4' (OutFile 'bx4.output' $head)) -eq 1)
    Assert 'Ende-Zeile mitten in der Ausgabe, danach mehr: lebt' ((LiveOut 'bx5' (OutFile 'bx5.output' "[exited with code 0]`nlaeuft weiter`n")) -eq 1)
    Assert 'Ende-Zeile nicht am Zeilenanfang: lebt' ((LiveOut 'bx6' (OutFile 'bx6.output' "text [killed]")) -eq 1)
    Assert 'Datei fehlt: lebt' ((LiveOut 'bx7' (Join-Path $taskDir 'bx7.output')) -eq 1)
    Assert 'Datei einer anderen Aufgabe (Name passt nicht zur ID): lebt' ((LiveOut 'bx8' (OutFile 'bz8.output' "[killed]")) -eq 1)
    $old = OutFile 'bx9.output' "[exited with code 0]"
    (Get-Item $old).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddMinutes(-30)
    Assert 'Datei aelter als der Start (Rest eines frueheren Laufs): lebt' ((LiveOut 'bx9' $old) -eq 1)
    $ended = Live @($bgPs, (ResOut 'bx1' (Join-Path $taskDir 'bx1.output')))
    Assert 'beendete Wache laut Ausgabedatei: "ich warte" wird angehalten' (@(Test-AnswerRules 'Ich warte auf den Lauf.' @(@{ Name = 'PushNotification'; Action = '' }) $ended { $false }).Count -eq 1)
} finally { Remove-Item $taskDir -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host '(4b) Wache aus frueherem Zug'
$u1 = J @{ type = 'user'; message = @{ role = 'user'; content = 'warte auf den Lauf' } }
$u2 = J @{ type = 'user'; message = @{ role = 'user'; content = 'und?' } }
$waitAnswer = J @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = 'Ich warte auf den GitHub-Lauf.' }) } }
$all = @($u1, $bgPs, $bgRes, $u2, $waitAnswer)
$t = Get-AnswerTurn $all
Assert 'Start liegt nicht im letzten Zug' (@($t.Tools).Count -eq 0)
Assert 'Wache aus frueherem Zug gefunden, Antwort frei' ((Live $all).Count -eq 1 -and @(Test-AnswerRules $t.Answer $t.Tools (Live $all) { $false }).Count -eq 0)
$all = @($u1, $bgPs, $bgRes, (Notify 'toolu_a' 'bx1' 'completed'), $u2, $waitAnswer)
Assert 'Wache erledigt, Warten angekuendigt: angehalten' (@(Test-AnswerRules $t.Answer $t.Tools (Live $all) { $false }).Count -eq 1)
$all = @($u1, $waitAnswer)
Assert 'nie eine Wache gestartet: angehalten' (@(Test-AnswerRules $t.Answer $t.Tools (Live $all) { $false }).Count -eq 1)

Write-Host '(4c) Nur eine BEGRENZTE Wache zaehlt (Regel 3, deterministische Hoechstdauer)'
$ts0 = '2030-01-15T10:00:00.000Z'
$utc2 = [System.Globalization.DateTimeStyles]::RoundtripKind
$at = { param($min) [datetime]::Parse('2030-01-15T10:00:00Z', [cultureinfo]::InvariantCulture, $utc2).AddMinutes($min) }
function WaitAnswer([object[]]$Live) { return @(Test-AnswerRules 'Ich warte auf den Lauf.' @(@{ Name = 'PushNotification'; Action = '' }) $Live { $false }) }
function LiveCmd([string]$Cmd, [string]$Name = 'PowerShell', [int]$AtMin = 3) {
    $u = ToolUse 'toolu_w1' $Name @{ command = $Cmd; run_in_background = $true } $ts0
    return ,@(Get-LiveBackgroundTasks @($u, (ToolRes 'toolu_w1' 'Command running in background with ID: bw1.' @{ backgroundTaskId = 'bw1' })) (& $at $AtMin))
}
$wb = "& 'C:\r\scripts\dev\watch_bounded.ps1'"
foreach ($case in @(
        @('gh run watch (ohne Frist)', 'gh run watch 123 --exit-status'),
        @('Schleife mit Start-Sleep und Abfrage (Dauerschleife)', 'foreach ($i in 1..120) { gh run view 5; Start-Sleep 30 }'),
        @('Schleife 12 mal 60 s: die Rechnung im Text zaehlt nie', 'foreach ($i in 1..12) { Start-Sleep 60 }'),
        @('check_ci_status -Wait in einer Schleife', "foreach (`$w in 'ci','free-gates') { .\scripts\check_ci_status.ps1 -Wait `$w -Sha abc1234 }"),
        @('Kette mit Start-Sleep und check_ci_status', 'Start-Sleep 30; .\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234; .\scripts\main_push_guard.ps1'),
        @('check_ci_status -TimeoutMin 90 (alt)', '.\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234 -TimeoutMin 90'),
        @('check_ci_status -MaxMinutes 20', '.\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234 -MaxMinutes 20'),
        @('watch_bounded -MaxMinutes 20', "$wb -MaxMinutes 20 -Command 'gh run watch 5'"),
        @('Start-Sleep 1200 ohne Starter (zu lang)', 'Start-Sleep 1200'),
        @('Starter mit -MaxMinutes 20 und Start-Sleep 1200', "$wb -MaxMinutes 20 -Command 'Start-Sleep 1200'"),
        @('session_watch -Follow zaehlt nie als Wache', '.\scripts\dev\session_watch.ps1 -Follow'),
        @('Arbeit allein (Test-Verbund, Suiten)', '.\scripts\dev\run_free_gates.ps1 -Reset'),
        @('Arbeit allein (git push)', 'git push origin feat/x'))) {
    $lv = LiveCmd $case[1]
    Assert "keine Wache: $($case[0]) -> Warten angehalten" ($lv.Count -eq 1 -and (WaitAnswer $lv).Count -eq 1) "live=$($lv.Count) bad=$((WaitAnswer $lv).Count)"
}
foreach ($case in @(
        @('check_ci_status -Wait mit drei Workflows', '.\scripts\check_ci_status.ps1 -Wait ci,genericity,free-gates -Sha abc1234'),
        @('check_ci_status -Wait -MaxMinutes 12', '.\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234 -MaxMinutes 12'),
        @('check_ci_status -Wait -MaxMinutes 15 (die Decke)', '.\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234 -MaxMinutes 15'),
        @('Set-Location davor', 'Set-Location C:\r; .\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234'),
        @('Standard-Wecker der Leitung (nur schlafen unter der Frist des Starters)', "$wb -MaxMinutes 12 -Command 'Start-Sleep 700'"),
        @('watch_bounded -MaxMinutes 12 mit gh run watch darin', "$wb -MaxMinutes 12 -Command 'gh run watch 5'"),
        @('watch_bounded mit der Kette der Leitung', "$wb -Command 'Start-Sleep 30; .\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234'"))) {
    $lv = LiveCmd $case[1]
    Assert "begrenzte Wache: $($case[0]) -> Warten frei" ($lv.Count -eq 1 -and (WaitAnswer $lv).Count -eq 0) "live=$($lv.Count) bad=$((WaitAnswer $lv) -join ' ')"
}
$bash = LiveCmd 'pwsh -NoProfile -File C:/r/scripts/dev/watch_bounded.ps1 -MaxMinutes 10 -Command "gh run watch 5"' 'Bash'
Assert 'Bash: pwsh -File watch_bounded.ps1 zaehlt als begrenzte Wache' ((WaitAnswer $bash).Count -eq 0) ((WaitAnswer $bash) -join ' ')
$wakeOk = ,@(Get-LiveBackgroundTasks @((ToolUse 'toolu_k' 'ScheduleWakeup' @{ delaySeconds = 600; prompt = 'p' } $ts0), (ToolRes 'toolu_k' 'scheduled')) (& $at 3))
$wakeLong = ,@(Get-LiveBackgroundTasks @((ToolUse 'toolu_k' 'ScheduleWakeup' @{ delaySeconds = 1800; prompt = 'p' } $ts0), (ToolRes 'toolu_k' 'scheduled')) (& $at 3))
Assert 'ScheduleWakeup 600 s: begrenzte Wache, Warten frei' ($wakeOk.Count -eq 1 -and (WaitAnswer $wakeOk).Count -eq 0) ((WaitAnswer $wakeOk) -join ' ')
Assert 'ScheduleWakeup 1800 s: keine Wache (hoechstens 900 s), Warten angehalten' ($wakeLong.Count -eq 1 -and (WaitAnswer $wakeLong).Count -eq 1) ((WaitAnswer $wakeLong) -join ' ')
$wakeEdge = ,@(Get-LiveBackgroundTasks @((ToolUse 'toolu_k' 'ScheduleWakeup' @{ delaySeconds = 900; prompt = 'p' } $ts0), (ToolRes 'toolu_k' 'scheduled')) (& $at 3))
Assert 'ScheduleWakeup 900 s (die Decke selbst): Wache' ((WaitAnswer $wakeEdge).Count -eq 0) ''
$monitor = ,@(Get-LiveBackgroundTasks @((ToolUse 'toolu_m' 'Monitor' @{ description = 'placeholder' } $ts0)) (& $at 3))
Assert 'Monitor zaehlt nie als Wache (Hoechstdauer nicht belegt)' ($monitor.Count -eq 1 -and (WaitAnswer $monitor).Count -eq 1) ''
$agentLive = ,@(Get-LiveBackgroundTasks @((ToolUse 'toolu_g' 'Agent' @{ prompt = 'x'; run_in_background = $true } $ts0), (ToolRes 'toolu_g' "Async agent launched successfully.`nagentId: ag1" @{ isAsync = $true; agentId = 'ag1' })) (& $at 3))
Assert 'ein laufender Unteragent zaehlt nie als Wache' ($agentLive.Count -eq 1 -and (WaitAnswer $agentLive).Count -eq 1) ''
# Arbeit UND begrenzte Wache nebeneinander: frei (e); Arbeit ohne Wache: angehalten, Meldung nennt die Arbeit
$workLive = LiveCmd '.\scripts\dev\run_free_gates.ps1 -Reset'
$both = @($workLive) + @($wakeOk)
Assert 'Arbeitslauf plus begrenzte Wache nebeneinander: Warten frei' ((WaitAnswer $both).Count -eq 0) ((WaitAnswer $both) -join ' ')
$msgWork = [string](WaitAnswer $workLive)
Assert 'Meldung nennt den Standard-Wecker (Start-Sleep 700 im Starter) vor check_ci_status und ScheduleWakeup an letzter Stelle' ($msgWork.IndexOf('Start-Sleep 700') -gt 0 -and $msgWork.IndexOf('Start-Sleep 700') -lt $msgWork.IndexOf('check_ci_status.ps1 -Wait <workflows>') -and $msgWork.IndexOf('check_ci_status.ps1 -Wait <workflows>') -lt $msgWork.IndexOf('ScheduleWakeup bis 900')) $msgWork
Assert 'nur Arbeit: die Meldung sagt, dass nur Arbeit oder eine Wache ohne Frist lebt, und nennt die drei erlaubten Wege' ($msgWork -match 'nur Arbeit' -and $msgWork -match 'check_ci_status\.ps1 -Wait' -and $msgWork -match 'watch_bounded\.ps1' -and $msgWork -match 'ScheduleWakeup bis 900') $msgWork
$sw = LiveCmd '.\scripts\dev\session_watch.ps1 -Follow'
Assert 'session_watch -Follow + Arbeit: kein Warten erlaubt (benannte Ausnahme ersetzt nie die Wache)' ((WaitAnswer (@($sw) + @($workLive))).Count -eq 1) ''
Assert 'session_watch -Follow + begrenzte Wache: frei (die Wache traegt, nicht session_watch)' ((WaitAnswer (@($sw) + @($wakeOk))).Count -eq 0) ''
Assert 'Aufgabe-Record traegt Command und Delay (Grundlage der Einstufung)' ((LiveCmd 'gh run watch 1')[0].Command -eq 'gh run watch 1' -and $wakeOk[0].Delay -eq 600) ''
# eigene Frist: eine begrenzte Wache ohne Notification gilt hoechstens 17 min nach dem Start (ihre Uhr beendet sie nach hoechstens 15 min)
$stale = '.\scripts\check_ci_status.ps1 -Wait ci -Sha abc1234'
Assert 'begrenzte Wache 10 min nach dem Start ohne Notification: lebt' ((LiveCmd $stale 'PowerShell' 10).Count -eq 1 -and (WaitAnswer (LiveCmd $stale 'PowerShell' 10)).Count -eq 0) ''
Assert 'begrenzte Wache 18 min nach dem Start ohne Notification: gilt als beendet, Warten angehalten' ((LiveCmd $stale 'PowerShell' 18).Count -eq 0 -and (WaitAnswer (LiveCmd $stale 'PowerShell' 18)).Count -eq 1) ''
Assert 'GitHub-Lauf aktiv und nur Arbeit lebt: angehalten (CI-Abfrage greift wie bei keiner Aufgabe)' (@(Test-AnswerRules 'Alles erledigt.' @() $workLive $ciYes).Count -eq 1) ''
Assert 'GitHub-Lauf aktiv und begrenzte Wache lebt: frei' (@(Test-AnswerRules 'Alles erledigt.' @() $wakeOk $ciYes).Count -eq 0) ''

Write-Host '(5) Zug aus dem Protokoll'
$userText = J @{ type = 'user'; message = @{ role = 'user'; content = 'mach die Vorschau' } }
$open = J @{ type = 'assistant'; message = @{ content = @(@{ type = 'tool_use'; name = 'Artifact'; input = @{ action = 'open' } }) } }
$result = J @{ type = 'user'; message = @{ content = @(@{ type = 'tool_result'; content = 'ok' }) } }
$answer = J @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = $link }) } }
$side = J @{ type = 'assistant'; isSidechain = $true; message = @{ content = @(@{ type = 'tool_use'; name = 'SendUserFile'; input = @{} }) } }
$t = Get-AnswerTurn @($userText, $open, $result, $answer)
Assert 'Oeffnen im selben Zug erkannt' ($t.Answer -eq $link -and @($t.Tools).Count -eq 1 -and $t.Tools[0].Name -eq 'Artifact' -and $t.Tools[0].Action -eq 'open')
Assert 'Antwort = Text nach dem letzten Tool-Aufruf' ((Get-AnswerTurn @($userText, $answer, $open, $result)).Answer -eq '')
$t = Get-AnswerTurn @($open, $result, $userText, $answer)
Assert 'Oeffnen nur im frueheren Zug: angehalten (Gegenprobe)' (@($t.Tools).Count -eq 0 -and (Bad $t.Answer $t.Tools).Count -eq 1)
$t = Get-AnswerTurn @($userText, $side, $answer)
Assert 'Unter-Agent zaehlt nicht als Oeffnen' (@($t.Tools).Count -eq 0)

Write-Host '(6) Hook-Ausgabe'
$tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('ag_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.jsonl')
try {
    [System.IO.File]::WriteAllLines($tmp, [string[]]@($userText, $answer), [System.Text.UTF8Encoding]::new($false))
    $o = & (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $PSScriptRoot 'answer_guard.ps1') -Transcript $tmp -Force | Out-String
    $j = $null; try { $j = $o | ConvertFrom-Json } catch { }
    Assert 'Hook haelt an: decision block mit Grund' ($j -and $j.decision -eq 'block' -and $j.reason -match 'ANTWORT-SPERRE')
    [System.IO.File]::WriteAllLines($tmp, [string[]]@($userText, $open, $result, $answer), [System.Text.UTF8Encoding]::new($false))
    $o = & (Get-Process -Id $PID).Path -NoProfile -File (Join-Path $PSScriptRoot 'answer_guard.ps1') -Transcript $tmp -Force | Out-String
    Assert 'Hook still bei richtiger Antwort' (-not $o.Trim())
    $hook = Join-Path $PSScriptRoot 'answer_guard.ps1'; $ps = (Get-Process -Id $PID).Path
    [System.IO.File]::WriteAllLines($tmp, [string[]]@($u1, $waitAnswer), [System.Text.UTF8Encoding]::new($false))
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force | Out-String
    $j = $null; try { $j = $o | ConvertFrom-Json } catch { }
    Assert 'Hook haelt Warten ohne Wache an (Meldung nennt den Weg)' ($j -and $j.decision -eq 'block' -and $j.reason -match 'check_ci_status')
    [System.IO.File]::WriteAllLines($tmp, [string[]]@($u1, $bgPs, $bgRes, $u2, $waitAnswer), [System.Text.UTF8Encoding]::new($false))
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force | Out-String
    Assert 'Hook still bei Warten mit Wache aus frueherem Zug' (-not $o.Trim())
    [System.IO.File]::WriteAllLines($tmp, [string[]]@($u1, $bgPs, $bgRes, (Notify 'toolu_a' 'bx1' 'completed'), $u2, $waitAnswer), [System.Text.UTF8Encoding]::new($false))
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force | Out-String
    Assert 'Hook haelt an, wenn die Wache erledigt ist' ($o -match 'ANTWORT-SPERRE')
    [System.IO.File]::WriteAllLines($tmp, [string[]]@($userText, (J @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = 'Alles erledigt.' }) } })), [System.Text.UTF8Encoding]::new($false))
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force -Ci yes | Out-String
    Assert 'Hook haelt an bei aktivem GitHub-Lauf ohne Wache (-Ci yes)' ($o -match 'GitHub')
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force -Ci no | Out-String
    Assert 'Hook still ohne aktiven GitHub-Lauf (-Ci no)' (-not $o.Trim())
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force | Out-String
    Assert 'Test-Modus -Force fragt GitHub nicht' (-not $o.Trim())

    # Merker ueber den Hook: Halt -> Korrekturrunde mit Push (stop_hook_active) -> Folgezug ohne Meldung bleibt frei.
    $hm = Join-Path ([System.IO.Path]::GetTempPath()) ('agh_' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.json')
    $ownerAns = J @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = "Fertig.`nWartet auf dich: die Freigabe fuer Paket 2" }) } }
    $pushUse = ToolUse 'toolu_p' 'PushNotification' @{ message = 'Freigabe noetig' }
    $pushRes = ToolRes 'toolu_p' 'gesendet'
    $u3 = J @{ type = 'user'; message = @{ role = 'user'; content = 'weiter' } }
    function Write-Tr([string[]]$L) { [System.IO.File]::WriteAllLines($tmp, $L, [System.Text.UTF8Encoding]::new($false)) }
    Write-Tr @($userText, $ownerAns)
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force -Memo $hm | Out-String
    Assert 'Hook haelt den ersten Punkt ohne Meldung an, Merker bleibt leer' ($o -match 'Wartet auf dich' -and -not (Test-Path $hm))
    Write-Tr @($userText, $pushUse, $pushRes, $ownerAns)
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force -Memo $hm -Active | Out-String
    Assert 'Korrekturrunde mit Push: haelt nicht an, schreibt den Merker' (-not $o.Trim() -and (Test-Path $hm))
    Write-Tr @($userText, $ownerAns, $u3, $ownerAns)
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force -Memo $hm | Out-String
    Assert 'Folgezug, derselbe Punkt ohne Meldung: Hook still' (-not $o.Trim())
    Remove-Item $hm -ErrorAction SilentlyContinue
    Write-Tr @($userText, $ownerAns)
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force -Memo $hm -Active | Out-String
    Assert 'Korrekturrunde ohne Push: kein Merker, haelt nicht an' (-not $o.Trim() -and -not (Test-Path $hm))
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force | Out-String
    Assert 'ohne -Memo (kein Merker-Pfad): streng wie bisher' ($o -match 'Wartet auf dich')
    $nothingAns = J @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = 'Wartet auf dich: nichts' }) } }
    [System.IO.File]::WriteAllText($hm, ('{"key":"x","at":' + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() + '}'), [System.Text.UTF8Encoding]::new($false))
    Write-Tr @($userText, $nothingAns)
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force -Memo $hm -Active | Out-String
    Assert 'Korrekturrunde mit "nichts": Merker geloescht' (-not (Test-Path $hm))
    Remove-Item $hm -ErrorAction SilentlyContinue
    # Regel 6 ueber den Hook: Block vor dem letzten Werkzeug haelt an, die Korrekturrunde auch, aber nie endlos.
    $blkUse = J @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = "Bitte:`n`n$blk" }) } }
    $tail = J @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = 'Wartet auf dich: Owner-Fenster oeffnen' }) } }
    $fb = J @{ type = 'user'; isMeta = $true; message = @{ role = 'user'; content = "Stop hook feedback:`nANTWORT-SPERRE (Owner-Charta 8): x" } }
    $full = J @{ type = 'assistant'; message = @{ content = @(@{ type = 'text'; text = "$blk`n`nWartet auf dich: Owner-Fenster oeffnen" }) } }
    Write-Tr @($userText, $blkUse, $pushUse, $pushRes, $tail)
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force | Out-String
    Assert 'Hook: Block vor der Handy-Nachricht, Schluss ohne Block: angehalten' ($o -match 'Schlusstext')
    Write-Tr @($userText, $blkUse, $pushUse, $pushRes, $tail, $fb, $tail)
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force -Active | Out-String
    Assert 'Korrekturrunde ohne Block: noch einmal angehalten' ($o -match 'Schlusstext')
    Write-Tr @($userText, $blkUse, $pushUse, $pushRes, $tail, $fb, $full)
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force -Active | Out-String
    Assert 'Korrekturrunde mit Block: frei' (-not $o.Trim())
    Write-Tr @($userText, $tail, $fb, $tail, $fb, $tail, $fb, $tail)
    $o = & $ps -NoProfile -File $hook -Transcript $tmp -Force -Active | Out-String
    Assert 'nach drei Halten kein Kreis' (-not $o.Trim())
    Assert 'Halte zaehlen nur im laufenden Zug' ((Get-GuardHaltCount @($fb, $userText, $tail, $fb)) -eq 1)
} finally { Remove-Item $tmp -ErrorAction SilentlyContinue; Remove-Item $memo -ErrorAction SilentlyContinue }

Write-Host '(3e) Welche GitHub-Laeufe die Leitung zum Warten bringen (Test-GitHubRunBusy, Attrappe fuer den Abruf)'
function Get-WorkflowRuns { param([string]$Query) return @($script:fakeRuns) }
function FakeRun([string]$Status, [string]$Branch, [string]$BaseRef = '') {
    return [pscustomobject]@{ status = $Status; head_branch = $Branch; event = $(if ($BaseRef) { 'pull_request' } else { 'push' })
        pull_requests = @($(if ($BaseRef) { [pscustomobject]@{ base = [pscustomobject]@{ ref = $BaseRef } } })) }
}
function Busy([object[]]$Runs) { $script:fakeRuns = $Runs; return (Test-GitHubRunBusy) }
Assert 'laufende Anfrage nach main: beschaeftigt' (Busy @(FakeRun 'in_progress' 'feat/x' 'main'))
Assert 'wartende Anfrage nach main: beschaeftigt' (Busy @(FakeRun 'queued' 'feat/x' 'main'))
Assert 'laufender Lauf auf main: beschaeftigt' (Busy @(FakeRun 'in_progress' 'main'))
Assert 'laufender Lauf auf einem Tag: beschaeftigt' (Busy @(FakeRun 'in_progress' 'v1.2.3'))
Assert 'Arbeits-Zweig ohne Anfrage: nicht beschaeftigt' (-not (Busy @(FakeRun 'in_progress' 'feat/x')))
Assert 'Anfrage mit anderem Ziel: nicht beschaeftigt' (-not (Busy @(FakeRun 'in_progress' 'feat/x' 'feat/y')))
Assert 'fertige Anfrage nach main: nicht beschaeftigt' (-not (Busy @(FakeRun 'completed' 'feat/x' 'main')))
Assert 'ein beschaeftigter unter vielen genuegt' (Busy @((FakeRun 'completed' 'main'), (FakeRun 'in_progress' 'feat/a'), (FakeRun 'in_progress' 'feat/b' 'main')))

Write-Host "answer_guard_test: $($script:passes) bestanden, $($script:fails) fehlgeschlagen."
exit $script:fails
