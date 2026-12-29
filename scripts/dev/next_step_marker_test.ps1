#Requires -Version 7.6
# Selbsttest der Markerzeilen NEXT_STEP und HANDOVER im Direkt-Test (scripts/lib/next_step_marker.ps1). Kein Substrat, keine Kosten.
# Haelt fest: Der Direkt-Test nimmt die Zeile aus dem Agententext und gibt sie als Knopf mit. Dazu die Beschriftung des System-Schritts
# (Get-SystemNextStepLabel), NEXT_STEP_BUTTON im Judge-Prompt (lib/judge_prompt.ps1) und dessen Verdrahtung in n8n_test.ps1.
# Die Abgabe-Regel gibt es in drei Sprachen: PowerShell und SQL (scripts/lib/next_step_marker.ps1), TypeScript (provisioning/kern/src/
# ingress/markers.ts). Eine Fall-Tabelle hier laeuft durch PowerShell und wird nach tests/db/core/test_handover_line_rule.sql geschrieben
# (db_test); markers.test.ts liest dieselbe Datei. Ein veralteter DB-Test ist rot -> -Write.
# Usage:  .\scripts\dev\next_step_marker_test.ps1 [-Write]
# Exit-Code = Anzahl Fehler.
param([switch]$Write)
$ErrorActionPreference = 'Stop'
$repo = git -C $PSScriptRoot rev-parse --show-toplevel
. (Join-Path $repo 'scripts\lib\next_step_marker.ps1')
. (Join-Path $repo 'scripts\lib\judge_prompt.ps1')
$failed = 0
. (Join-Path $PSScriptRoot '..\lib\test_common.ps1')   # Assert-That

Write-Host "Trennen der Markerzeile"
$s = Split-NextStepMarker "Gern! Als Naechstes die Haushalts-Einrichtung.`nNEXT_STEP"
Assert-That ($s.marker -eq $true -and $s.text -eq 'Gern! Als Naechstes die Haushalts-Einrichtung.') 'letzte Zeile NEXT_STEP: aus dem Text, marker = true'
$s = Split-NextStepMarker "Gern!`n  NEXT_STEP  `nOder schreib mir."
Assert-That ($s.marker -eq $true -and $s.text -eq "Gern!`nOder schreib mir.") 'auch mitten im Text und mit Leerzeichen: Zeile weg (wie der Relay)'
$s = Split-NextStepMarker "Gern!`r`nNEXT_STEP`r`n"
Assert-That ($s.marker -eq $true -and $s.text -eq 'Gern!') 'CRLF'
$s = Split-NextStepMarker 'Das Wort NEXT_STEP im Satz oder NEXT_STEP: Wert bleibt stehen.'
Assert-That ($s.marker -eq $false -and $s.text -match 'NEXT_STEP im Satz') 'nur eine ganze Zeile ist der Marker'
$s = Split-NextStepMarker ''
Assert-That ($s.marker -eq $false -and $s.text -eq '') 'leerer Text'

Write-Host "Abgabe-Zeile HANDOVER (PowerShell, SQL)"
$bt = [string][char]96
$table = [System.Collections.Generic.List[object]]@()
function Add-HandoverCase([string]$In, [bool]$Hand, [string]$Target, [string]$Out) { $table.Add([ordered]@{ in = $In; hand = $Hand; target = $Target; out = $Out }) }
foreach ($x in @(@('HANDOVER', ''), @('HANDOVER:', ''), @('HANDOVER.', ''), @('HANDOVER: finance_advisor', 'finance_advisor'), @('HANDOVER finance', 'finance'), @('  handover : agent.Monitor.  ', 'monitor'),
        @('**HANDOVER:** finance', 'finance'), @('**HANDOVER: finance_advisor**', 'finance_advisor'), @("${bt}HANDOVER: monitor${bt}", 'monitor'), @('__HANDOVER__', ''), @('Handover erledigt', 'erledigt'), @('HANDOVER: montor', 'montor'))) {
    Add-HandoverCase "Ein Satz.`n$($x[0])" $true $x[1] 'Ein Satz.'
}
Add-HandoverCase "Gern.`n  handover  `n`n" $true '' 'Gern.'
foreach ($x in @('HANDOVERS', 'HANDOVER finance monitor', 'HANDOVER: an die Buchhaltung', 'Jetzt HANDOVER: finance', 'HANDOVER_finance_x y')) { Add-HandoverCase "Ein Satz.`n$x" $false '' "Ein Satz.`n$x" }
Add-HandoverCase 'Das Wort HANDOVER im Satz bleibt.' $false '' 'Das Wort HANDOVER im Satz bleibt.'
Add-HandoverCase '' $false '' ''
# Ueberschrift, unbekanntes Ziel und Kleinschreibung mitten im Text: keine Abgabe, die Zeile bleibt.
foreach ($x in @('**Handover:**', 'Handover', 'HANDOVER', 'HANDOVER:', 'HANDOVER: erledigt', 'handover: finance')) { Add-HandoverCase "Erst das.`n$x`n- Punkt eins" $false '' "Erst das.`n$x`n- Punkt eins" }
# Eindeutige Marke (gross, bekanntes Ziel): ueberall eine Abgabe, sonst ginge der Auftrag verloren.
foreach ($x in @(@('HANDOVER: finance_advisor', 'finance_advisor'), @('**HANDOVER:** agent.monitor', 'monitor'))) { Add-HandoverCase "Erst das.`n$($x[0])`nNoch was." $true $x[1] "Erst das.`nNoch was." }
Add-HandoverCase "Satz.`nHANDOVER: finance`n---" $true 'finance' "Satz.`n---"
Add-HandoverCase "Eins.`nHANDOVER: finance`nZwei.`nHANDOVER: monitor" $true 'monitor' "Eins.`nZwei."
# Das Ziel kommt von der letzten eindeutigen Marke, nicht von einer schwaecheren letzten Zeile; Gross/klein des Ziels ist egal.
Add-HandoverCase "Satz.`nHANDOVER: finance`nDanke.`nHANDOVER" $true 'finance' "Satz.`nDanke."
Add-HandoverCase "Satz.`nHANDOVER: finance`nHandover erledigt" $true 'finance' 'Satz.'
Add-HandoverCase "Satz.`nHANDOVER: Finance`nDanke." $true 'finance' "Satz.`nDanke."
Add-HandoverCase "Satz.`nHANDOVER: Agent.Finance_Advisor`nDanke." $true 'finance_advisor' "Satz.`nDanke."
# Nur die Zeile, dahinter nichts Gesagtes (SQL-Spalte said).
Add-HandoverCase "HANDOVER: finance`n`n" $true 'finance' ''
Add-HandoverCase "HANDOVER: finance`nCHOICES Ja | Nein" $true 'finance' 'CHOICES Ja | Nein'
# System-Zeilen dahinter zaehlen beim Suchen der letzten Zeile nicht; sie entfernt danach der jeweilige Nutzer.
foreach ($x in @('CHOICES Ja | Nein', '**CHOICES** Ja | Nein', 'CHOICES: Ja | Nein', '**CHOICES:** Ja | Nein', '**CHOICES: Ja | Nein**', '**CHOICES:**', 'NEXT_STEP', 'next_step', 'NO_REPLY')) {
    Add-HandoverCase "Satz.`nHANDOVER`n$x" $true '' "Satz.`n$x"
    Add-HandoverCase "Satz.`nhandover: finance`n`n$x`n" $true 'finance' "Satz.`n`n$x"
}
# Uebergabe-Satz (sentence): nur der erste Satz vor der Abgabe. Datum, Betrag, Abkuerzung und Ordnungszahl beenden keinen Satz; im Zweifel
# bleibt lieber mehr stehen (eine Zahl mit Punkt beendet nie einen, auch nicht am echten Satzende).
$cuts = [ordered]@{
    'Das trage ich zum 31.12. ein und melde mich danach.' = $null
    'Ich gebe den Eintrag zum 31.12.2026 weiter. Danach geht es weiter.' = 'Ich gebe den Eintrag zum 31.12.2026 weiter.'
    'Das endet am 31.12. Der Rest bleibt.' = $null
    'Die Rate steigt am 1. Januar auf 8.790,15 Euro. Das gilt ab dann.' = 'Die Rate steigt am 1. Januar auf 8.790,15 Euro.'
    'Das betrifft z. B. Versicherungen bzw. Verträge. Noch mehr.' = 'Das betrifft z. B. Versicherungen bzw. Verträge.'
    'Das sind d. h. insgesamt ca. 640 Euro inkl. Gebühr. Gut so.' = 'Das sind d. h. insgesamt ca. 640 Euro inkl. Gebühr.'
    'Die Muster GmbH & Co. KG bucht Nr. 12 ab. Ende.' = 'Die Muster GmbH & Co. KG bucht Nr. 12 ab.'
    'Wird eingetragen! Danach geht es weiter.' = 'Wird eingetragen!'
    'Soll das so sein? Ja, gern.' = 'Soll das so sein?'
    'Ich gebe das weiter: 735,20 € im Monat' = $null
    "Ich gebe das weiter`n`nNoch ein Absatz." = 'Ich gebe das weiter'
    'Das Ende des Sparplans (735,20 € im Monat) wird jetzt eingetragen. Er läuft nicht weiter.' = 'Das Ende des Sparplans (735,20 € im Monat) wird jetzt eingetragen.'
    'We pass on the rate, e.g. 415 euros, approx. on Dec. 31. Done.' = $null
    'The entry is passed on. It ends soon.' = 'The entry is passed on.'
    '요청하신 내용을 담당자에게 전달합니다. 다음 단계로 진행합니다.' = '요청하신 내용을 담당자에게 전달합니다.'
    'Gern! Das Ende des Sparplans wird eingetragen. Danach ist Schluss.' = 'Gern! Das Ende des Sparplans wird eingetragen.'
    'Alles klar. Das Ende des Sparplans wird eingetragen. Danach ist Schluss.' = 'Alles klar. Das Ende des Sparplans wird eingetragen.'
    'Die Frage "Wie hoch ist die Rate?" beantwortet der Berater. Mehr folgt.' = 'Die Frage "Wie hoch ist die Rate?" beantwortet der Berater.'
    'Das ist (wirklich!) so gewollt. Mehr folgt.' = 'Das ist (wirklich!) so gewollt.'
    'Das sind 46.917 Euro zzgl. MwSt. im Monat. Mehr folgt.' = 'Das sind 46.917 Euro zzgl. MwSt. im Monat.'
    'Das gilt ab 15. Jul. 2026 laut Hr. Muster neu. Mehr folgt.' = 'Das gilt ab 15. Jul. 2026 laut Hr. Muster neu.'
}
foreach ($k in $cuts.Keys) { Add-HandoverCase "$k`nHANDOVER: finance" $true 'finance' $k; $table[-1]['sentence'] = $(if ($null -eq $cuts[$k]) { $k } else { $cuts[$k] }) }
Add-HandoverCase "Das gebe ich jetzt weiter. Satz zwei.`nHANDOVER: finance`nCHOICES Ja | Nein" $true 'finance' "Das gebe ich jetzt weiter. Satz zwei.`nCHOICES Ja | Nein"; $table[-1]['sentence'] = 'Das gebe ich jetzt weiter.'
# Nur HANDOVER in Grossbuchstaben kuerzt: eine Antwort, deren letzte Zeile nur so aussieht, behaelt ihren Text.
Add-HandoverCase "Punkt eins ist erledigt. Punkt zwei auch.`nHandover erledigt" $true 'erledigt' 'Punkt eins ist erledigt. Punkt zwei auch.'; $table[-1]['sentence'] = 'Punkt eins ist erledigt. Punkt zwei auch.'
Add-HandoverCase "Punkt eins ist erledigt. Punkt zwei auch.`nCHOICES Ja | Nein`n**Handover:**" $true '' "Punkt eins ist erledigt. Punkt zwei auch.`nCHOICES Ja | Nein"; $table[-1]['sentence'] = "Punkt eins ist erledigt. Punkt zwei auch.`nCHOICES Ja | Nein"
Add-HandoverCase 'Satz eins. Satz zwei.' $false '' 'Satz eins. Satz zwei.'; $table[-1]['sentence'] = ''
# cut = echte Abgabe (HANDOVER gross oder bekanntes Ziel), rest = ganzer Text, wenn er mehr als den Uebergabe-Satz traegt.
Add-HandoverCase "Das gebe ich jetzt weiter. Satz zwei.`nhandover: finance" $true 'finance' 'Das gebe ich jetzt weiter. Satz zwei.'; $table[-1]['sentence'] = 'Das gebe ich jetzt weiter.'; $table[-1]['cut'] = $true; $table[-1]['rest'] = 'Das gebe ich jetzt weiter. Satz zwei.'
Add-HandoverCase "Das gebe ich jetzt weiter.`nHANDOVER: montor" $true 'montor' 'Das gebe ich jetzt weiter.'; $table[-1]['cut'] = $true; $table[-1]['rest'] = ''
Add-HandoverCase "Punkt eins ist fertig. Punkt zwei auch.`nHandover erledigt" $true 'erledigt' 'Punkt eins ist fertig. Punkt zwei auch.'; $table[-1]['cut'] = $false; $table[-1]['rest'] = ''
# Im Zweifel haengt der Text an: Liste, kurze Saetze, Rueckfrage; eine zweite Abgabe-Zeile gehoert nie dazu.
foreach ($x in @("Deine Konten:`n- Giro 1`n- Tagesgeld 2", 'Punkt eins. Punkt zwei.', 'Welches Konto meinst du?', 'Das endet am 31.12. Der Rest bleibt.')) { Add-HandoverCase "$x`nHANDOVER: montor" $true 'montor' $x; $table[-1]['cut'] = $true; $table[-1]['rest'] = $x }
Add-HandoverCase "Teil eins ist fertig. Teil zwei auch.`nHANDOVER: montor`nHANDOVER: finance" $true 'finance' "Teil eins ist fertig. Teil zwei auch.`nHANDOVER: montor"; $table[-1]['rest'] = 'Teil eins ist fertig. Teil zwei auch.'
foreach ($c in $table) {
    $r = Split-HandoverMarker $c.in
    foreach ($k in 'cut', 'rest') { if ($c.Contains($k)) { Assert-That ("$($r.$k)" -ceq "$($c[$k])") "PowerShell, ${k}: $(ConvertTo-Json -Compress -InputObject $c.in)" } else { $c[$k] = $r.$k } }
    Assert-That ($r.marker -eq $c.hand -and $r.target -ceq $c.target -and $r.text -ceq $c.out) "PowerShell: $(ConvertTo-Json -Compress -InputObject $c.in)"
    if ($c.Contains('sentence')) { Assert-That ("$($r.sentence)" -ceq $c.sentence) "PowerShell, Satz: $(ConvertTo-Json -Compress -InputObject $c.sentence) (got $(ConvertTo-Json -Compress -InputObject "$($r.sentence)"))" }
    else { $c['sentence'] = "$($r.sentence)" }   # uebrige Faelle: SQL und TypeScript muessen wie PowerShell entscheiden
}
# Die SQL-Fassung (agent.fn_previous_specialist) laesst NO_REPLY-Zeilen weg.
$sqlCases = @($table | ForEach-Object { [ordered]@{ in = $_.in; hand = $_.hand; out = ((@($_.out -split "`n") | Where-Object { $_ -notmatch $script:NoReplyMarkerPattern }) -join "`n").Trim()
    said = [bool]@($_.out -split "`n" | Where-Object { $_.Trim() -and $_ -cnotmatch $script:HandoverSkipPattern }); sentence = ((@($_.sentence -split "`n") | Where-Object { $_ -notmatch $script:NoReplyMarkerPattern }) -join "`n").Trim() } })
$sql = @"
-- tests/db/core/test_handover_line_rule.sql
-- GENERIERT: scripts/dev/next_step_marker_test.ps1 -Write (Fall-Tabelle dort, Ausdruck Get-HandoverSplitSql in scripts/lib/next_step_marker.ps1).
-- Die SQL-Fassung der Abgabe-Regel (agent.fn_previous_specialist) entscheidet wie PowerShell und TypeScript (markers.ts).
BEGIN;
DO `$t`$
DECLARE c jsonb; r record;
BEGIN
  FOR c IN SELECT value FROM jsonb_array_elements(`$c`$[
$(($sqlCases | ForEach-Object { '    ' + (ConvertTo-Json -Compress -InputObject $_) }) -join ",`n")
  ]`$c`$::jsonb) LOOP
    SELECT l.hand, l.reply, l.said, l.sentence INTO r FROM $(Get-HandoverSplitSql "c->>'in'") l;
    IF r.hand IS DISTINCT FROM (c->>'hand')::boolean OR r.said IS DISTINCT FROM (c->>'said')::boolean OR COALESCE(r.sentence, '') <> c->>'sentence' OR btrim(COALESCE(r.reply, ''), E' \n') <> c->>'out' THEN
      RAISE EXCEPTION 'FAIL: % -> %', c, r;
    END IF;
  END LOOP;
  RAISE NOTICE 'PASS Abgabe-Regel in SQL ($($sqlCases.Count) Faelle)';
END `$t`$;
ROLLBACK;

"@ -replace "`r`n", "`n"
$sqlFile = Join-Path $repo 'tests/db/core/test_handover_line_rule.sql'
if ($Write) { [System.IO.File]::WriteAllText($sqlFile, $sql, [System.Text.UTF8Encoding]::new($false)) }
Assert-That ((Test-Path -LiteralPath $sqlFile) -and ([System.IO.File]::ReadAllText($sqlFile) -replace "`r`n", "`n") -ceq $sql) 'DB-Test test_handover_line_rule.sql ist aktuell (sonst -Write)'
$prevSql = [System.IO.File]::ReadAllText((Join-Path $repo 'packages/core/db/migrations/R__fn_previous_specialist.sql'))
Assert-That ($prevSql.Contains((Get-HandoverSplitSql 'r.txt'))) 'agent.fn_previous_specialist enthaelt die gemeinsame SQL-Fassung Zeichen fuer Zeichen'

Write-Host "Knopf und Judge-Prompt"
$rd = '{ "Household status read": [ { "data": { "main": [ [ { "json": { "step": { "kind": "section", "label": "Kredite" } } } ] ] } } ], "Guide Agent": [ { "data": { "main": [ [ { "json": { "output": "x" } } ] ] } } ] }' | ConvertFrom-Json
Assert-That ((Get-SystemNextStepLabel $rd) -eq 'Kredite') 'Beschriftung des System-Schritts aus dem runData'
Assert-That ((Get-SystemNextStepLabel ('{ "Guide Agent": [ { "data": { "main": [ [ { "json": { "output": "x" } } ] ] } } ] }' | ConvertFrom-Json)) -eq '') 'ohne Schritt-Knoten leer'
$with = [pscustomobject]@{ task = 'x'; actual_output = 'Antwort'; next_step_button = 'Kredite' }
Assert-That ((Format-JudgeUserText $with) -match 'NEXT_STEP_BUTTON[^\n]*\nKredite\n') 'User-Text traegt den Knopf'
Assert-That ((Format-JudgeUserText ([pscustomobject]@{ task = 'x'; actual_output = 'Antwort' })) -notmatch 'NEXT_STEP_BUTTON') 'ohne Knopf kein Abschnitt'
Assert-That ((Get-JudgeSystemText) -match 'NEXT_STEP_BUTTON' -and (Get-JudgeSystemText 'approved') -match 'NEXT_STEP_BUTTON') 'System-Text erklaert das Feld in beiden Fassungen'
$nt = [System.IO.File]::ReadAllText((Join-Path $repo 'scripts\n8n_test.ps1'), (New-Object System.Text.UTF8Encoding($false)))
Assert-That ($nt -match 'Split-NextStepMarker' -and $nt -match 'next_step_button = \$stepLabel') 'n8n_test trennt die Zeile und schreibt next_step_button ins Buendel'

if ($failed -eq 0) { Write-Host "next_step_marker_test: alles gruen." -ForegroundColor Green } else { Write-Host "next_step_marker_test: $failed Fehler." -ForegroundColor Red }
exit $failed
